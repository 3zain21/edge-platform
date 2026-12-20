#!/bin/bash
# Starts the Jenkins pipeline and waits for it to finish. install.sh runs this once, after the repository
# has been pushed to Gitea: Jenkins creates its job (and an automatic first build) BEFORE the push,
# and that first build fails with "Repository not found". A build started here always finds the repo.
# Exit code: 0 = SUCCESS, 1 = anything else.
# Needs: JENKINS_URL, JENKINS_ADMIN_USER / JENKINS_ADMIN_PASSWORD (from .env)
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
set -a
# shellcheck source=/dev/null
source "$PROJECT_DIR/.env"
set +a
: "${JENKINS_URL:?JENKINS_URL is not set}"
JOB="edge-platform"
TIMEOUT_SECONDS=900

# The password goes to curl on stdin, so it never shows up in the process list
jenkins() { curl -s -K - "$@" <<<"user = \"$JENKINS_ADMIN_USER:$JENKINS_ADMIN_PASSWORD\""; }
json_field() { python3 -c 'import json,sys; print(json.load(sys.stdin).get(sys.argv[1], ""))' "$1"; }

echo "Waiting for the Jenkins job '$JOB'..."
for i in $(seq 1 60); do
    jenkins -f -o /dev/null "$JENKINS_URL/job/$JOB/api/json" && break
    [[ $i == 60 ]] && { echo "Job '$JOB' not found at $JENKINS_URL"; exit 1; }
    sleep 5
done

next_build="$(jenkins "$JENKINS_URL/job/$JOB/api/json" | json_field nextBuildNumber)"

# Jenkins rejects POST requests without a "crumb", which is tied to a session cookie
cookies="$(mktemp)"; trap 'rm -f "$cookies"' EXIT
crumb="$(jenkins -c "$cookies" "$JENKINS_URL/crumbIssuer/api/json" | python3 -c \
    'import json,sys; d=json.load(sys.stdin); print(d["crumbRequestField"] + ":" + d["crumb"])')"

code="$(jenkins -b "$cookies" -H "$crumb" -X POST -o /dev/null -w '%{http_code}' "$JENKINS_URL/job/$JOB/build")"
[[ "$code" == "201" ]] || { echo "Jenkins refused the build request (HTTP $code)"; exit 1; }
echo "Build #$next_build started. Waiting for it (about 3-6 minutes)..."

deadline=$((SECONDS + TIMEOUT_SECONDS))
while (( SECONDS < deadline )); do
    info="$(jenkins "$JENKINS_URL/job/$JOB/$next_build/api/json" 2>/dev/null || true)"
    if [[ "$info" == "{"* ]] && [[ "$(json_field building <<<"$info")" == "False" ]]; then
        result="$(json_field result <<<"$info")"
        echo "Build #$next_build finished: $result"
        [[ "$result" == "SUCCESS" ]] && exit 0
        echo "Details: $JENKINS_URL/job/$JOB/$next_build/console"
        exit 1
    fi
    sleep 10
done
echo "Build #$next_build did not finish within $((TIMEOUT_SECONDS / 60)) minutes: $JENKINS_URL/job/$JOB/$next_build/console"
exit 1
