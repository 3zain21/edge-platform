#!/bin/bash
# Removes everything install.sh created. Gitea, Jenkins and the registry live inside the VMs,
# so deleting the VMs removes them and all their data.
# Usage:  ./uninstall.sh          # asks first
#         ./uninstall.sh --yes    # no question
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ASSUME_YES=false
for arg in "$@"; do
    case "$arg" in
        --yes) ASSUME_YES=true ;;
        *) echo "Unknown option: $arg"; exit 1 ;;
    esac
done

echo "This deletes the 3 VMs with everything in them (Kubernetes, Harbor images, Gitea repositories,"
echo "Jenkins settings), plus the local SSH key and the .env passwords."
if ! $ASSUME_YES; then
    read -rp "Type 'yes' to continue: " answer
    [[ "$answer" == "yes" ]] || { echo "Cancelled."; exit 0; }
fi

echo "[1/2] Destroying VMs..."
(cd "$PROJECT_DIR/vagrant" && vagrant destroy -f)

echo "[2/2] Removing local files..."
rm -rf "$PROJECT_DIR/.ssh" "$PROJECT_DIR/.env" "$PROJECT_DIR/vagrant/.vagrant"
# The 'gitea' remote points at a server that no longer exists
git -C "$PROJECT_DIR" remote remove gitea 2>/dev/null || true

echo "Done."
