#!/usr/bin/env bash
# Provision a Hetzner Cloud VM for the exo Slack agent.
#
# Run this LOCALLY. Requires the hcloud CLI with an active context
# (create one with: hcloud context create exo).
#
# Usage:
#   deploy/provision.sh --ssh-key-file ~/.ssh/id_ed25519.pub \
#     [--name exo-agent] [--type cpx31] [--location ash] \
#     [--repo https://github.com/quantbagel/exo.git] [--branch <current>]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

NAME="exo-agent"
TYPE="cpx31"
LOCATION="ash"
IMAGE="ubuntu-24.04"
REPO_URL="$(git -C "$ROOT_DIR" remote get-url origin)"
REPO_BRANCH="$(git -C "$ROOT_DIR" rev-parse --abbrev-ref HEAD)"
SSH_KEY_FILE=""

die() {
  echo "error: $*" >&2
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --name) NAME="${2:?}"; shift 2 ;;
    --type) TYPE="${2:?}"; shift 2 ;;
    --location) LOCATION="${2:?}"; shift 2 ;;
    --repo) REPO_URL="${2:?}"; shift 2 ;;
    --branch) REPO_BRANCH="${2:?}"; shift 2 ;;
    --ssh-key-file) SSH_KEY_FILE="${2:?}"; shift 2 ;;
    *) die "unknown argument: $1" ;;
  esac
done

[[ -n "$SSH_KEY_FILE" ]] || die "--ssh-key-file is required (a .pub file)"
[[ -f "$SSH_KEY_FILE" ]] || die "ssh key file not found: $SSH_KEY_FILE"
command -v hcloud >/dev/null 2>&1 || die "hcloud CLI is required (brew install hcloud)"
hcloud context active >/dev/null 2>&1 || die "no active hcloud context; run: hcloud context create exo"

SSH_PUBLIC_KEY="$(<"$SSH_KEY_FILE")"
SSH_PUBLIC_KEY="${SSH_PUBLIC_KEY//&/\\&}"

USER_DATA_FILE="$(mktemp)"
trap 'rm -f "$USER_DATA_FILE"' EXIT
sed \
  -e "s|@SSH_PUBLIC_KEY@|${SSH_PUBLIC_KEY}|" \
  -e "s|@REPO_URL@|${REPO_URL}|" \
  -e "s|@REPO_BRANCH@|${REPO_BRANCH}|" \
  "$SCRIPT_DIR/cloud-init.yaml" >"$USER_DATA_FILE"

echo "Creating server $NAME ($TYPE, $IMAGE, $LOCATION) from $REPO_URL@$REPO_BRANCH..."
hcloud server create \
  --name "$NAME" \
  --type "$TYPE" \
  --image "$IMAGE" \
  --location "$LOCATION" \
  --user-data-from-file "$USER_DATA_FILE"

IP="$(hcloud server ip "$NAME")"

cat <<EOF

Server created: $NAME ($IP)

Next steps:
  1. DNS: point your EXO_DOMAIN A record at $IP and wait for it to resolve.
  2. Wait for cloud-init (a few minutes):
       ssh exo@$IP 'until [ -f ~/.cloud-init-done ]; do sleep 5; done; echo ready'
  3. Configure:
       cp deploy/exo.env.example .env   # fill in every value
       scp .env exo@$IP:/home/exo/exo/.env
  4. Install and start everything:
       ssh exo@$IP '/home/exo/exo/deploy/setup-headless.sh'
  5. Point your Slack app's Event Subscriptions Request URL at:
       https://<EXO_DOMAIN>/slack/events
EOF
