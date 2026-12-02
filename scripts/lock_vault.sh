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

MOUNT_DIR="$ARCHIVE_DIR/Special Folders/Locked_Unlocked"

if mountpoint -q "$MOUNT_DIR"; then
  fusermount -u "$MOUNT_DIR" 2>/dev/null || fusermount3 -u "$MOUNT_DIR"
  echo "Vault locked and unmounted: $MOUNT_DIR"
else
  echo "Vault is already locked."
fi
