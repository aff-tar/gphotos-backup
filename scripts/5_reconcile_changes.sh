#!/usr/bin/env bash
set -euo pipefail

PROD_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
set -a
# shellcheck source=/dev/null
source "$PROD_DIR/.env"
set +a

if [[ -n "${MOUNT_POINT:-}" ]] && ! mountpoint -q "$MOUNT_POINT"; then
  echo "ERROR: $MOUNT_POINT is not mounted. Aborting." >&2
  exit 1
fi

exec python3 "$PROD_DIR/scripts/reconcile_archive.py" \
  --archive-dir "$ARCHIVE_DIR" \
  --manifest "$PROD_DIR/state/archive-manifest.json" \
  --log-dir "$PROD_DIR/logs" \
  "$@"
