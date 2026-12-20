#!/bin/bash
# Creates the private repository in Gitea, pushes this project, and creates a read-only
# token for Argo CD (saved in .env). Safe to run again.
# Needs: GITEA_URL, and GITEA_ADMIN_USER / GITEA_ADMIN_PASSWORD from .env
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="$PROJECT_DIR/.env"
set -a
# shellcheck source=/dev/null
source "$ENV_FILE"
set +a
: "${GITEA_URL:?GITEA_URL is not set}"
REPO="edge-platform"

# The password goes to curl on stdin, so it never shows up in the process list
api() { curl -s -K - "$@" <<<"user = \"$GITEA_ADMIN_USER:$GITEA_ADMIN_PASSWORD\""; }

echo "Waiting for Gitea..."
for i in $(seq 1 60); do
    curl -sf "$GITEA_URL/api/healthz" >/dev/null && break
    [[ $i == 60 ]] && { echo "Gitea is not reachable at $GITEA_URL"; exit 1; }
    sleep 3
done

# 1. Private repository
code="$(api -o /dev/null -w '%{http_code}' "$GITEA_URL/api/v1/repos/$GITEA_ADMIN_USER/$REPO")"
if [[ "$code" == "404" ]]; then
    api -f -o /dev/null -H 'Content-Type: application/json' \
        -d "{\"name\":\"$REPO\",\"private\":true,\"default_branch\":\"main\"}" "$GITEA_URL/api/v1/user/repos"
elif [[ "$code" != "200" ]]; then
    echo "Gitea API returned $code. Wrong password in .env?"; exit 1
fi

# 2. Push the project (first commit only if there is none yet)
cd "$PROJECT_DIR"
[[ -d .git ]] || git init -q -b main
if ! git rev-parse -q --verify HEAD >/dev/null; then
    git add -A
    git -c user.name="$GITEA_ADMIN_USER" -c user.email="$GITEA_ADMIN_USER@example.local" commit -qm "Initial commit"
fi
git remote remove gitea 2>/dev/null || true
git remote add gitea "$GITEA_URL/$GITEA_ADMIN_USER/$REPO.git"
auth="$(printf '%s:%s' "$GITEA_ADMIN_USER" "$GITEA_ADMIN_PASSWORD" | base64 -w0)"
# Not forced: if Jenkins already added commits, they are kept
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.extraHeader GIT_CONFIG_VALUE_0="Authorization: Basic $auth" \
    git push -q gitea HEAD:main || echo "Push skipped: run 'git pull gitea main' first."

# 3. Read-only token for Argo CD (created once, then reused from .env)
if [[ -z "${ARGOCD_REPO_TOKEN:-}" ]] || ! curl -sf -o /dev/null -K - \
        "$GITEA_URL/api/v1/repos/$GITEA_ADMIN_USER/$REPO" <<<"header = \"Authorization: token $ARGOCD_REPO_TOKEN\""; then
    token="$(api -f -H 'Content-Type: application/json' \
        -d "{\"name\":\"argocd-$(date +%s)\",\"scopes\":[\"read:repository\"]}" \
        "$GITEA_URL/api/v1/users/$GITEA_ADMIN_USER/tokens" | sed -n 's/.*"sha1":"\([^"]*\)".*/\1/p')"
    [[ -n "$token" ]] || { echo "Could not create the token"; exit 1; }
    sed -i '/^ARGOCD_REPO_TOKEN=/d' "$ENV_FILE"
    echo "ARGOCD_REPO_TOKEN=$token" >> "$ENV_FILE"
fi
echo "Gitea ready: $GITEA_URL/$GITEA_ADMIN_USER/$REPO"
