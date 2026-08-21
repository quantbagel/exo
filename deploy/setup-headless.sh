#!/usr/bin/env bash
# Headless install of the always-on exo Slack agent.
#
# Run ON THE SERVER as the exo user, after cloud-init finished and after
# copying a filled-in .env (from deploy/exo.env.example) to the repo root:
#
#   /home/exo/exo/deploy/setup-headless.sh
#
# Idempotent: safe to re-run after fixing .env or a failed step.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DEV_CLONE="${EXO_DEV_CLONE:-$HOME/exo-dev}"
cd "$ROOT_DIR"

die() {
  echo "error: $*" >&2
  exit 1
}

step() {
  echo
  echo "==> $*"
}

[[ -f "$ROOT_DIR/.env" ]] || die "missing $ROOT_DIR/.env — copy deploy/exo.env.example, fill it in, scp it here"
chmod 600 "$ROOT_DIR/.env"
set -a
# shellcheck disable=SC1091
source "$ROOT_DIR/.env"
set +a

for var in MODEL_API_KEY EXO_MODEL_ID SLACK_BOT_TOKEN SLACK_SIGNING_SECRET \
  SLACK_PROGRESS_MODE SLACK_BOT_LABEL AGENT_GITHUB_TOKEN AGENT_GIT_REMOTE \
  AGENT_GIT_NAME AGENT_GIT_EMAIL EXO_DOMAIN EXO_MAX_TOOL_ROUND_TRIPS \
  EXO_MAX_OUTPUT_TOKENS; do
  [[ -n "${!var:-}" ]] || die ".env is missing a value for $var"
done

command -v docker >/dev/null 2>&1 || die "docker is not installed (cloud-init should have installed it)"
docker info >/dev/null 2>&1 || die "docker is not usable by this user; re-login so the docker group applies, then re-run"
[[ -d "$DEV_CLONE/.git" ]] || die "agent dev clone missing at $DEV_CLONE (cloud-init should have cloned it)"

AGENT_SLUG="${EXO_AGENT:-exo-agent}"
CONVERSATION_SLUG="${EXO_CONVERSATION:-ops}"
MODEL_BINDING="exo-model"
DEPLOY_BRANCH="$(git -C "$ROOT_DIR" rev-parse --abbrev-ref HEAD)"

step "Toolchain (mise: pinned node/pnpm/rust)"
if ! command -v mise >/dev/null 2>&1 && [[ ! -x "$HOME/.local/bin/mise" ]]; then
  curl -fsSL https://mise.run | sh
fi
export PATH="$HOME/.local/share/mise/shims:$HOME/.local/bin:$PATH"
mise trust "$ROOT_DIR/mise.toml"
mise install -y

step "Build (JS deps + exo CLI + scheduler runner)"
mise exec -- pnpm install --frozen-lockfile
"$ROOT_DIR/exo/scripts/exo-service-guardian" build

exo_cli() {
  "$ROOT_DIR/target/debug/exo" --env-file-if-exists "$ROOT_DIR/.env" "$@"
}

step "Model binding ($MODEL_BINDING -> $EXO_MODEL_ID${MODEL_BASE_URL:+ @ $MODEL_BASE_URL})"
EXO_MODEL="$MODEL_BINDING" EXO_UPSTREAM_MODEL="$EXO_MODEL_ID" EXO_SKIP_BUILD=true \
  "$ROOT_DIR/exo.sh" register-model --secret-name model-api --secret-env MODEL_API_KEY \
  ${MODEL_BASE_URL:+--base-url "$MODEL_BASE_URL"}

step "Slack secrets (encrypted secret store)"
exo_cli secret set slack-bot-token --env SLACK_BOT_TOKEN
exo_cli secret set slack-signing-secret --env SLACK_SIGNING_SECRET

step "Sandbox image"
docker pull ubuntu:24.04

step "Agent + conversation (read-only self mount)"
EXO_TEMPLATE=minimal \
EXO_PROVIDER=docker \
EXO_SELF_REPO_MOUNT_MODE=ro \
EXO_MODEL="$MODEL_BINDING" \
EXO_AGENT="$AGENT_SLUG" \
EXO_AGENT_NAME="${EXO_AGENT_NAME:-Exo}" \
EXO_CONVERSATION="$CONVERSATION_SLUG" \
EXO_CONVERSATION_NAME="${EXO_CONVERSATION_NAME:-Ops}" \
EXO_SKIP_BUILD=true \
  "$ROOT_DIR/exo.sh" setup-agent

step "Spend caps (round trips: $EXO_MAX_TOOL_ROUND_TRIPS, output tokens: $EXO_MAX_OUTPUT_TOKENS)"
exo_cli --harness exo agent update "$AGENT_SLUG" \
  --max-tool-round-trips "$EXO_MAX_TOOL_ROUND_TRIPS" \
  --max-output-tokens "$EXO_MAX_OUTPUT_TOKENS"

step "Agent dev clone (writable mount at /workspace/dev, PR-only credentials)"
REMOTE_NO_SCHEME="${AGENT_GIT_REMOTE#https://}"
git -C "$DEV_CLONE" remote set-url origin "https://x-access-token:${AGENT_GITHUB_TOKEN}@${REMOTE_NO_SCHEME}"
git -C "$DEV_CLONE" config user.name "$AGENT_GIT_NAME"
git -C "$DEV_CLONE" config user.email "$AGENT_GIT_EMAIL"
exo_cli agent mount add "$AGENT_SLUG" "$DEV_CLONE" /workspace/dev --rw

step "Identity profile (.exo/exo-profile.md)"
mkdir -p "$ROOT_DIR/.exo"
# shellcheck disable=SC2016
envsubst '$AGENT_GIT_REMOTE $EXO_DOMAIN' \
  <"$SCRIPT_DIR/prompts/exo-profile.md" >"$ROOT_DIR/.exo/exo-profile.md"
chmod 600 "$ROOT_DIR/.exo/exo-profile.md"

step "Guardian config (pull --ff-only from origin/$DEPLOY_BRANCH before rebuilds)"
EXO_GUARDIAN_PULL_BEFORE_BUILD=true \
EXO_GUARDIAN_PULL_REMOTE=origin \
EXO_GUARDIAN_PULL_BRANCH="$DEPLOY_BRANCH" \
  "$ROOT_DIR/exo/scripts/exo-service-guardian" configure \
    --env-file "$ROOT_DIR/.env" \
    --exo-bin "$ROOT_DIR/target/debug/exo" \
    --scheduler-bin "$ROOT_DIR/target/debug/exo-scheduler-runner"

step "Caddy (TLS for https://$EXO_DOMAIN/slack/events)"
# shellcheck disable=SC2016
envsubst '$EXO_DOMAIN' <"$SCRIPT_DIR/Caddyfile" | sudo tee /etc/caddy/Caddyfile >/dev/null
sudo systemctl enable --now caddy
sudo systemctl reload caddy

step "systemd units (guardian + watchdog + nightly backup)"
sudo cp "$SCRIPT_DIR/systemd/exo-guardian.service" \
  "$SCRIPT_DIR/systemd/exo-guardian-watchdog.service" \
  "$SCRIPT_DIR/systemd/exo-guardian-watchdog.timer" \
  "$SCRIPT_DIR/systemd/exo-backup.service" \
  "$SCRIPT_DIR/systemd/exo-backup.timer" \
  /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now exo-guardian.service
sudo systemctl enable --now exo-guardian-watchdog.timer
sudo systemctl enable --now exo-backup.timer

step "Slack adapter (created by the agent in one headless turn)"
if [[ -n "${SLACK_ALLOWED_CHANNELS:-}" ]]; then
  ALLOWED_CHANNELS_JSON="[$(echo "$SLACK_ALLOWED_CHANNELS" | sed 's/[[:space:]]//g; s/\([^,]*\)/"\1"/g')]"
else
  ALLOWED_CHANNELS_JSON="null"
fi
export ALLOWED_CHANNELS_JSON
ADAPTER_PROMPT_FILE="$(mktemp)"
trap 'rm -f "$ADAPTER_PROMPT_FILE"' EXIT
# shellcheck disable=SC2016
envsubst '$SLACK_PROGRESS_MODE $SLACK_BOT_LABEL $ALLOWED_CHANNELS_JSON' \
  <"$SCRIPT_DIR/prompts/create-slack-adapter.md" >"$ADAPTER_PROMPT_FILE"
exo_cli conversation send "$AGENT_SLUG" "$CONVERSATION_SLUG" "$(<"$ADAPTER_PROMPT_FILE")"

step "Verify"
"$ROOT_DIR/exo/scripts/exo-service-guardian" status
exo_cli --harness exo adapters list
HTTP_CODE="$(curl -sS -o /dev/null -w '%{http_code}' "https://$EXO_DOMAIN/slack/events" || true)"
echo "GET https://$EXO_DOMAIN/slack/events -> HTTP $HTTP_CODE (405 = adapter worker is up behind Caddy; it may take one adapter-runner poll cycle after setup)"

cat <<EOF

Done. Remaining manual steps (once):
  1. In your Slack app: Event Subscriptions -> Request URL:
       https://$EXO_DOMAIN/slack/events
     Subscribe to bot events: app_mention, message.channels, message.im
  2. Protect the "$DEPLOY_BRANCH" branch on $AGENT_GIT_REMOTE
     (require pull requests; the agent's token must not push to it directly).
  3. /invite the bot to a channel and mention it.
EOF
