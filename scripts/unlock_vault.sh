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

APPARMOR_LABEL="$(cat /proc/self/attr/current 2>/dev/null || true)"
if [[ "$APPARMOR_LABEL" == snap.* ]]; then
  echo "ERROR: Detected snap AppArmor confinement ($APPARMOR_LABEL)." >&2
  echo "Ubuntu's fusermount3 AppArmor profile blocks FUSE mounts from snap-confined terminals." >&2
  echo "Run this script from a standard non-snap terminal (e.g., GNOME Terminal, TTY, or SSH)." >&2
  exit 1
fi

if [[ ! -r /dev/fuse || ! -w /dev/fuse ]]; then
  if [[ "${FUSE_SG_REEXEC:-0}" -eq 0 ]] && id -nG "${USER:-$(id -un)}" 2>/dev/null | grep -qw fuse && command -v sg >/dev/null 2>&1; then
    echo "Activating 'fuse' group for this run (log out and back in to make it permanent)..."
    export FUSE_SG_REEXEC=1
    cmd="$(printf '%q ' "$0" "$@")"
    exec sg fuse -c "$cmd"
  fi
  echo "ERROR: No read/write access to /dev/fuse (current groups: $(id -nG))." >&2
  echo "Add yourself to the 'fuse' group (sudo usermod -aG fuse \"\$USER\") and log out/in, or run under 'newgrp fuse'." >&2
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
chmod 700 "$CIPHER_DIR" "$MOUNT_DIR"

if mountpoint -q "$MOUNT_DIR"; then
  echo "Vault is already unlocked at: $MOUNT_DIR"
  exit 0
fi

EXTRA_OPTS=()
if [[ "${FUSE_SG_REEXEC:-0}" -eq 1 ]]; then
  EXTRA_OPTS+=(-allow_other)
fi

# Auto-locks after 15 minutes of inactivity
gocryptfs "${EXTRA_OPTS[@]}" -idle 15m "$CIPHER_DIR" "$MOUNT_DIR"
echo "Unlocked at: $MOUNT_DIR (auto-locks after 15m idle, or run lock_vault.sh)"
