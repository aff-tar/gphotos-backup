#!/usr/bin/env bash
set -euo pipefail

GPHOTOS_CDP_ARGS_OVERRIDE=""
USE_OVERRIDE=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --cdp-args)
      GPHOTOS_CDP_ARGS_OVERRIDE="$2"
      USE_OVERRIDE=1
      shift 2
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

POC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$POC_DIR"

set -a
# shellcheck source=/dev/null
source "$POC_DIR/.env"
set +a

if [[ "$USE_OVERRIDE" -eq 1 ]]; then
  export GPHOTOS_CDP_ARGS="$GPHOTOS_CDP_ARGS_OVERRIDE"
fi

if [[ -n "${MOUNT_POINT:-}" ]] && ! mountpoint -q "$MOUNT_POINT"; then
  echo "ERROR: $MOUNT_POINT is not mounted. Aborting to protect internal disk." >&2
  exit 1
fi

mkdir -p "$POC_DIR/logs" "$POC_DIR/cdp-state" "$ARCHIVE_DIR/ALL_PHOTOS"

if [[ ! -e "$POC_DIR/cdp-profile/Default/Cookies" ]]; then
  echo "ERROR: Authenticated Chrome profile not found in $POC_DIR/cdp-profile" >&2
  echo "Run $POC_DIR/scripts/3_gphotos_auth.sh first." >&2
  exit 1
fi

LOCK_FILE="/tmp/gphotos-cdp-prod.lock"
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  echo "Another gphotos-cdp sync is already running (lock: $LOCK_FILE). Exiting."
  exit 0
fi

LOG_FILE="$POC_DIR/logs/sync-$(date +%Y%m%d-%H%M%S).log"
echo "Starting gphotos-cdp incremental sync (args: '${GPHOTOS_CDP_ARGS:-<none>}')..."
echo "Logging to: $LOG_FILE"

set +e
docker compose up --abort-on-container-exit --remove-orphans gphotos-cdp 2>&1 | tee "$LOG_FILE"
RC=${PIPESTATUS[0]}
set -e

if grep -qi "Authentication not possible in -headless mode" "$LOG_FILE"; then
  echo "ERROR: Google session expired. Re-run $POC_DIR/scripts/3_gphotos_auth.sh to refresh login." >&2
  exit 1
fi

exit "$RC"
