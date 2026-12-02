#!/usr/bin/env bash
# Option 2 helper: Download Google Takeout archives from Google Drive via rclone.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

REMOTE=""
OUT_DIR=""
TRANSFERS=2
PARALLEL_UNPACK=0
UNPACK_INTERVAL=120
INCLUDE_GLOB="takeout-*.zip"

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Downloads Google Takeout .zip archives exported to Google Drive ("Add to Drive")
using rclone, with optional incremental verify+unpack in parallel.

Options:
  --remote REMOTE        rclone source path (default: \${TAKEOUT_GDRIVE_REMOTE:-gdrive:Takeout})
  --output-dir DIR       Destination directory for .zip files (default: \$STAGING_DIR/zips)
  --transfers N          Concurrent rclone transfers (default: 2)
  --include PATTERN      Filename glob filter (default: takeout-*.zip)
  --parallel-unpack      Periodically run unpack_ready_zips.sh while downloads run
  --unpack-interval SEC  Seconds between background unpack passes (default: 120)
  -h, --help             Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --remote) REMOTE="$2"; shift 2 ;;
    --output-dir) OUT_DIR="$2"; shift 2 ;;
    --transfers) TRANSFERS="$2"; shift 2 ;;
    --include) INCLUDE_GLOB="$2"; shift 2 ;;
    --parallel-unpack) PARALLEL_UNPACK=1; shift ;;
    --unpack-interval) UNPACK_INTERVAL="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ ! -f "$REPO_DIR/.env" ]]; then
  echo "ERROR: $REPO_DIR/.env not found. Create it from .env.example first." >&2
  exit 1
fi
set -a
# shellcheck source=/dev/null
source "$REPO_DIR/.env"
set +a

REMOTE="${REMOTE:-${TAKEOUT_GDRIVE_REMOTE:-gdrive:Takeout}}"
OUT_DIR="${OUT_DIR:-$STAGING_DIR/zips}"

if [[ -n "${MOUNT_POINT:-}" ]] && ! mountpoint -q "$MOUNT_POINT"; then
  echo "ERROR: $MOUNT_POINT is not mounted. Aborting to protect internal disk." >&2
  exit 1
fi

if ! command -v rclone >/dev/null 2>&1; then
  echo "ERROR: rclone is required on PATH. Install from https://rclone.org/install/ and configure 'gdrive:'." >&2
  exit 1
fi

if ! [[ "$TRANSFERS" =~ ^[1-9][0-9]*$ ]]; then
  echo "ERROR: --transfers must be a positive integer (got: '$TRANSFERS')" >&2
  exit 2
fi

mkdir -p "$OUT_DIR" "$REPO_DIR/logs"
LOG_FILE="$REPO_DIR/logs/rclone-takeout-$(date +%Y%m%d-%H%M%S).log"

UNPACK_PID=""
cleanup() {
  if [[ -n "$UNPACK_PID" ]] && kill -0 "$UNPACK_PID" 2>/dev/null; then
    kill "$UNPACK_PID" 2>/dev/null || true
    wait "$UNPACK_PID" 2>/dev/null || true
  fi
}
trap cleanup EXIT

if [[ "$PARALLEL_UNPACK" -eq 1 ]]; then
  echo "Starting background incremental unpack watcher (every ${UNPACK_INTERVAL}s)..."
  (
    while true; do
      "$REPO_DIR/scripts/unpack_ready_zips.sh" >> "$REPO_DIR/logs/unpack-takeout.log" 2>&1 || true
      sleep "$UNPACK_INTERVAL"
    done
  ) &
  UNPACK_PID=$!
fi

echo "Downloading Takeout archives from '$REMOTE' -> '$OUT_DIR' (transfers=$TRANSFERS)..."
echo "Logging rclone output to: $LOG_FILE"

rclone copy "$REMOTE" "$OUT_DIR" \
  --include "$INCLUDE_GLOB" \
  --transfers "$TRANSFERS" \
  --retries 10 \
  --low-level-retries 10 \
  --stats 30s \
  --log-file "$LOG_FILE" \
  --log-level INFO

if [[ -n "$UNPACK_PID" ]]; then
  kill "$UNPACK_PID" 2>/dev/null || true
  wait "$UNPACK_PID" 2>/dev/null || true
  UNPACK_PID=""
  echo "Running final verify+unpack pass..."
  "$REPO_DIR/scripts/unpack_ready_zips.sh" | tee -a "$REPO_DIR/logs/unpack-takeout.log"
fi

echo "Done: Google Drive Takeout download finished cleanly."
