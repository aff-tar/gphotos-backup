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

SPECIAL_DIR="$ARCHIVE_DIR/Special Folders"
CIPHER_DIR="$SPECIAL_DIR/Locked_Vault.enc"
MOUNT_DIR="$SPECIAL_DIR/Locked_Unlocked"

if [[ ! -d "$CIPHER_DIR" ]]; then
  echo "ERROR: Encrypted vault not found at: $CIPHER_DIR" >&2
  echo "Run $PROD_DIR/scripts/migrate_locked_to_vault.sh first." >&2
  exit 1
fi

mkdir -p "$MOUNT_DIR"
chmod 700 "$MOUNT_DIR"

if mountpoint -q "$MOUNT_DIR"; then
  echo "Vault is already unlocked at: $MOUNT_DIR"
  exit 0
fi

# Auto-locks after 15 minutes of inactivity
gocryptfs -idle 15m "$CIPHER_DIR" "$MOUNT_DIR"
echo "Unlocked at: $MOUNT_DIR (auto-locks after 15m idle, or run lock_vault.sh)"
