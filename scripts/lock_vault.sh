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
  echo "Ubuntu's fusermount3 AppArmor profile blocks FUSE unmounts from snap-confined terminals." >&2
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

MOUNT_DIR="$ARCHIVE_DIR/Special Folders/Locked_Unlocked"

if mountpoint -q "$MOUNT_DIR"; then
  fusermount -u "$MOUNT_DIR" 2>/dev/null || fusermount3 -u "$MOUNT_DIR"
  echo "Vault locked and unmounted: $MOUNT_DIR"
else
  echo "Vault is already locked."
fi
