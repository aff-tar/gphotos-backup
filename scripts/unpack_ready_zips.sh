#!/usr/bin/env bash
set -euo pipefail

POC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
set -a
# shellcheck source=/dev/null
source "$POC_DIR/.env"
set +a

ZIPS_DIR="$STAGING_DIR/zips"
EXTRACTED_DIR="$STAGING_DIR/extracted"
MANIFEST="$STAGING_DIR/.extracted.manifest"

if [[ -n "${MOUNT_POINT:-}" ]] && ! mountpoint -q "$MOUNT_POINT"; then
  echo "ERROR: $MOUNT_POINT is not mounted. Aborting." >&2
  exit 1
fi

LOCK_FILE="/tmp/unpack-takeout.lock"
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  echo "Another unpack_ready_zips.sh is already running (lock: $LOCK_FILE)." >&2
  exit 1
fi

mkdir -p "$EXTRACTED_DIR"
touch "$MANIFEST"

shopt -s nullglob
ZIPS=("$ZIPS_DIR"/*.zip)
if [[ "${#ZIPS[@]}" -eq 0 ]]; then
  echo "No finalized .zip files found in $ZIPS_DIR."
  exit 0
fi

echo "=== Unpack pass started at $(date) (${#ZIPS[@]} finalized zips on disk) ==="

for z in "${ZIPS[@]}"; do
  base="$(basename "$z")"
  size="$(stat -c '%s' "$z")"
  entry="${base}"$'\t'"${size}"

  if grep -qxF "$entry" "$MANIFEST"; then
    continue
  fi

  echo "[$(date +%H:%M:%S)] Verifying $base ($size bytes)..."
  ionice -c 3 nice -n 19 unzip -tq "$z" >/dev/null

  echo "[$(date +%H:%M:%S)] Extracting $base..."
  ionice -c 3 nice -n 19 unzip -q -o "$z" -d "$EXTRACTED_DIR"

  printf '%s\n' "$entry" >> "$MANIFEST"
  echo "[$(date +%H:%M:%S)] Done: $base"
done

echo "=== Unpack pass finished at $(date) (manifest entries: $(wc -l < "$MANIFEST")) ==="
