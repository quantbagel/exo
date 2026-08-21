#!/usr/bin/env bash
# Back up everything needed to fully restore this exo agent:
#   - .exo/            (event log, conversations, adapters, secrets, bindings)
#   - .env             (launch configuration)
#   - master.key       (secret-store encryption key, lives OUTSIDE .exo)
#   - the git commit the running checkout is at
#
# Sandbox docker-save snapshots (payload.bin) are excluded — they are large
# and the sandbox rebuilds from its base image.
#
# The archive contains key material and API tokens. Local copies are 0600 and
# any remote destination must be private.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BACKUP_DIR="${EXO_BACKUP_DIR:-$HOME/backups}"
KEEP="${EXO_BACKUP_KEEP:-7}"
MASTER_KEY="${EXO_MASTER_KEY_PATH:-${XDG_CONFIG_HOME:-$HOME/.config}/exo/master.key}"

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
ARCHIVE="$BACKUP_DIR/exo-state-$STAMP.tar.gz"

[[ -d "$ROOT_DIR/.exo" ]] || { echo "error: no .exo state at $ROOT_DIR" >&2; exit 1; }
[[ -f "$MASTER_KEY" ]] || { echo "error: master key not found at $MASTER_KEY" >&2; exit 1; }

mkdir -p "$BACKUP_DIR"
git -C "$ROOT_DIR" rev-parse HEAD >"$ROOT_DIR/.exo/backup-git-head"

tar czf "$ARCHIVE" \
  --exclude='*/snapshots/*/payload.bin' \
  -C "$(dirname "$ROOT_DIR")" \
    "$(basename "$ROOT_DIR")/.exo" \
    "$(basename "$ROOT_DIR")/.env" \
  -C "$(dirname "$(dirname "$MASTER_KEY")")" \
    "$(basename "$(dirname "$MASTER_KEY")")/$(basename "$MASTER_KEY")"
chmod 600 "$ARCHIVE"
echo "Wrote $ARCHIVE ($(du -h "$ARCHIVE" | cut -f1))"

# Prune local archives beyond the retention count.
ls -1t "$BACKUP_DIR"/exo-state-*.tar.gz | tail -n +"$((KEEP + 1))" | while read -r old; do
  rm -f "$old"
  echo "Pruned $old"
done

if [[ -n "${BACKUP_RCLONE_REMOTE:-}" ]]; then
  command -v rclone >/dev/null 2>&1 || { echo "error: BACKUP_RCLONE_REMOTE is set but rclone is not installed" >&2; exit 1; }
  rclone copyto "$ARCHIVE" "$BACKUP_RCLONE_REMOTE/$(basename "$ARCHIVE")"
  echo "Uploaded to $BACKUP_RCLONE_REMOTE/$(basename "$ARCHIVE")"
fi
