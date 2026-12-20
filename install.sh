#!/bin/bash
# Builds everything from nothing:
#   host tools -> 3 VMs -> Kubernetes -> Harbor, Gitea, Jenkins, Argo CD -> this repo in Gitea -> first build -> apps running.
#
# Usage:  ./install.sh                       # host-only network, 192.168.56.x (default)
#         NET_MODE=bridged ./install.sh      # your LAN, 192.168.1.x
#
# Safe to run again if a step fails: every step checks what already exists.
set -Eeuo pipefail

# ----------------------------------------------------------------------------------------------
# Settings
# ----------------------------------------------------------------------------------------------
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SSH_DIR="$PROJECT_DIR/.ssh"
ENV_FILE="$PROJECT_DIR/.env"
VMS=(controlplane node01 node02)
TOTAL_STEPS=9
ARGOCD_APPS_EXPECTED=3                   # root, edge, monitoring
WAIT_FOR_APPS_SECONDS=900

NET_MODE="${NET_MODE:-hostonly}"
NET_PREFIX="${NET_PREFIX:-}"

# ----------------------------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------------------------
step_number=0
step() { step_number=$((step_number + 1)); printf '\n[%d/%d] %s\n' "$step_number" "$TOTAL_STEPS" "$*"; }
die()  { echo "ERROR: $*" >&2; exit 1; }
warn() { echo "WARNING: $*" >&2; }

trap 'echo "install.sh stopped at line $LINENO. Fix the problem and run ./install.sh again." >&2' ERR

# Run kubectl on the control plane VM
kube() { (cd "$PROJECT_DIR/vagrant" && vagrant ssh controlplane -c "kubectl $*" </dev/null) 2>/dev/null; }

# Export every variable of .env, so Ansible and the scripts can read it
# shellcheck source=/dev/null
load_env() { set -a; source "$ENV_FILE"; set +a; }

# Add a variable to .env only if it is missing (existing passwords are never changed)
add_var() { grep -q "^$1=" "$ENV_FILE" || echo "$1=$2" >> "$ENV_FILE"; }

random_secret() { openssl rand -hex 16; }

# ----------------------------------------------------------------------------------------------
# Steps
# ----------------------------------------------------------------------------------------------
# Ubuntu / Debian only. Hardware requirements are in REQUIREMENTS.md.
install_missing_tools() {
    command -v apt-get >/dev/null || die "Not Ubuntu/Debian: install VirtualBox, Vagrant, Ansible, git, curl, openssl, python3 yourself"

    local tool need_apt=no
    for tool in git curl openssl python3 ansible-playbook VBoxManage; do
        command -v "$tool" >/dev/null || need_apt=yes
    done
    if [[ "$need_apt" == yes ]]; then
        sudo apt-get update -qq
        sudo apt-get install -y git curl openssl python3 ansible virtualbox gpg wget
    fi

    if ! command -v vagrant >/dev/null; then       # Vagrant is not in Ubuntu's repository: use HashiCorp's
        wget -qO- https://apt.releases.hashicorp.com/gpg | sudo gpg --dearmor --yes -o /usr/share/keyrings/hashicorp.gpg
        echo "deb [signed-by=/usr/share/keyrings/hashicorp.gpg] https://apt.releases.hashicorp.com $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}") main" \
            | sudo tee /etc/apt/sources.list.d/hashicorp.list >/dev/null
        sudo apt-get update -qq
        sudo apt-get install -y vagrant
    fi
}

check_requirements() {
    step "Installing the host tools that are missing"
    case "$NET_MODE" in
        hostonly|bridged) ;;
        *) die "NET_MODE must be 'hostonly' or 'bridged' (got '$NET_MODE')" ;;
    esac
    install_missing_tools

    # Same default prefixes as the Vagrantfile
    if [[ -z "$NET_PREFIX" ]]; then
        if [[ "$NET_MODE" == "bridged" ]]; then NET_PREFIX="192.168.1"; else NET_PREFIX="192.168.56"; fi
    fi
    export NET_MODE NET_PREFIX
    CONTROL_PLANE_IP="${NET_PREFIX}.30"
    export GITEA_URL="http://${CONTROL_PLANE_IP}:30080"
    export JENKINS_URL="http://${CONTROL_PLANE_IP}:30090"
    echo "Network mode: $NET_MODE ($NET_PREFIX.x), control plane: $CONTROL_PLANE_IP"
}

create_keys_and_passwords() {
    step "Creating the SSH key and the passwords"
    mkdir -p "$SSH_DIR"
    [[ -f "$SSH_DIR/id_rsa" ]] || ssh-keygen -t rsa -b 4096 -f "$SSH_DIR/id_rsa" -N "" -q

    # .env is git-ignored. It is created once and holds every password of the platform.
    touch "$ENV_FILE"; chmod 600 "$ENV_FILE"
    add_var GITEA_ADMIN_USER        devops
    add_var GITEA_ADMIN_PASSWORD    "$(random_secret)"
    add_var GITEA_DB_PASSWORD       "$(random_secret)"
    add_var JENKINS_ADMIN_USER      admin
    add_var JENKINS_ADMIN_PASSWORD  "$(random_secret)"
    add_var HARBOR_ADMIN_PASSWORD   "$(random_secret)"
    add_var HARBOR_DB_PASSWORD      "$(random_secret)"
    add_var HARBOR_REGISTRY_PASSWORD "$(random_secret)"
    add_var HARBOR_SECRET_KEY       "$(openssl rand -hex 8)"      # Harbor needs exactly 16 characters
    add_var EDGE_DB_PASSWORD        "$(random_secret)"
    add_var GRAFANA_ADMIN_PASSWORD  "$(random_secret)"
    load_env
}

start_vms() {
    step "Starting the 3 VMs (Vagrant)"
    (cd "$PROJECT_DIR/vagrant" && vagrant up)
}

wait_for_ssh() {
    step "Waiting for SSH on every VM"
    local vm
    for vm in "${VMS[@]}"; do
        until (cd "$PROJECT_DIR/vagrant" && vagrant ssh "$vm" -c "exit" </dev/null) >/dev/null 2>&1; do
            echo "  $vm is not ready yet, retrying in 5 seconds..."
            sleep 5
        done
        echo "  $vm: ready"
    done
}

install_platform() {
    step "Kubernetes, Harbor, Gitea, Jenkins and Argo CD (Ansible, takes a while)"
    (cd "$PROJECT_DIR/ansible" && ansible-playbook site.yml)
}

push_repository_to_gitea() {
    step "Pushing this repository to Gitea"
    "$PROJECT_DIR/scripts/setup-gitea.sh"
    load_env                              # picks up the Argo CD token the script wrote to .env
}

connect_argocd() {
    step "Connecting Argo CD to Gitea (it now deploys the apps and the monitoring from Git)"
    (cd "$PROJECT_DIR/ansible" && ansible-playbook gitops.yml)
}

run_first_build() {
    step "Building the first images with Jenkins (producer and consumer -> Harbor)"
    if "$PROJECT_DIR/scripts/trigger-build.sh"; then
        # Do not wait for Argo CD's 3-minute poll: tell it to look at Git now
        kube -n argocd annotate app edge argocd.argoproj.io/refresh=hard --overwrite >/dev/null || true
    else
        warn "The first build failed. Open the Jenkins console, fix the cause, then press 'Build Now' in Jenkins."
    fi
}

wait_for_apps() {
    step "Waiting for the applications to become Healthy (Argo CD)"
    local deadline=$((SECONDS + WAIT_FOR_APPS_SECONDS)) apps
    while (( SECONDS < deadline )); do
        apps="$(kube -n argocd get app --no-headers || true)"
        # columns: NAME  SYNC STATUS  HEALTH STATUS
        if [[ "$(wc -l <<<"$apps")" -ge "$ARGOCD_APPS_EXPECTED" ]] \
           && ! awk '$2 != "Synced" || $3 != "Healthy" { bad = 1 } END { exit !bad }' <<<"$apps"; then
            echo "$apps"
            return
        fi
        sleep 15
    done
    echo "$apps"
    warn "Not everything is Healthy yet. Images are still downloading; check again in a few minutes:"
    warn "  vagrant ssh controlplane -c 'kubectl -n argocd get app'"
}

print_summary() {
    cat <<SUMMARY

Done. Logins and passwords are in .env.

  Gitea         $GITEA_URL
  Jenkins       $JENKINS_URL
  Harbor        http://${CONTROL_PLANE_IP}:30002        (user admin)
  Argo CD       https://${CONTROL_PLANE_IP}:30443       (user admin, see README)
  Grafana       http://${CONTROL_PLANE_IP}:30300        (user admin)
  Prometheus    http://${CONTROL_PLANE_IP}:30900
  Alertmanager  http://${CONTROL_PLANE_IP}:30093
SUMMARY
}

# ----------------------------------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------------------------------
check_requirements
create_keys_and_passwords
start_vms
wait_for_ssh
install_platform
push_repository_to_gitea
connect_argocd
run_first_build
wait_for_apps
print_summary
