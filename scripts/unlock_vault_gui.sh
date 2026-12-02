#!/usr/bin/env bash
set -euo pipefail

PROD_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
set -a
# shellcheck source=/dev/null
source "$PROD_DIR/.env"
set +a

gui_err() {
  local msg="$1"
  echo "ERROR: $msg" >&2
  if command -v zenity >/dev/null 2>&1; then
    zenity --error --title="Locked Photos Vault" --text="$msg" >/dev/null 2>&1 || true
  fi
}

if [[ -n "${MOUNT_POINT:-}" ]] && ! mountpoint -q "$MOUNT_POINT"; then
  gui_err "$MOUNT_POINT is not mounted. Connect and mount the backup drive first."
  exit 1
fi

for cmd in gocryptfs zenity xdg-open; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    gui_err "Required command '$cmd' is not installed."
    exit 1
  fi
done

APPARMOR_LABEL="$(cat /proc/self/attr/current 2>/dev/null || true)"
if [[ "$APPARMOR_LABEL" == snap.* ]]; then
  gui_err "Detected snap AppArmor confinement ($APPARMOR_LABEL).\nUbuntu's fusermount3 AppArmor profile blocks FUSE mounts from snap apps."
  exit 1
fi

if [[ ! -r /dev/fuse || ! -w /dev/fuse ]]; then
  if [[ "${FUSE_SG_REEXEC:-0}" -eq 0 ]] && id -nG "${USER:-$(id -un)}" 2>/dev/null | grep -qw fuse && command -v sg >/dev/null 2>&1; then
    export FUSE_SG_REEXEC=1
    cmd_str="$(printf '%q ' "$0" "$@")"
    exec sg fuse -c "$cmd_str"
  fi
  gui_err "No read/write access to /dev/fuse (groups: $(id -nG)).\nEnsure your user is in the 'fuse' group and log out/in."
  exit 1
fi

SPECIAL_DIR="$ARCHIVE_DIR/Special Folders"
CIPHER_DIR="$SPECIAL_DIR/Locked_Vault.enc"
MOUNT_DIR="$SPECIAL_DIR/Locked_Unlocked"

if [[ ! -d "$CIPHER_DIR" ]]; then
  gui_err "Encrypted vault not found at:\n$CIPHER_DIR\n\nRun $PROD_DIR/scripts/migrate_locked_to_vault.sh first."
  exit 1
fi

mkdir -p "$MOUNT_DIR"
chmod 700 "$CIPHER_DIR" "$MOUNT_DIR"

if mountpoint -q "$MOUNT_DIR"; then
  xdg-open "$MOUNT_DIR" >/dev/null 2>&1 &
  exit 0
fi

PASS="$(zenity --password --title="Unlock Locked Photos Vault" 2>/dev/null)" || exit 0
if [[ -z "$PASS" ]]; then
  exit 0
fi

EXTRA_OPTS=()
if [[ "${FUSE_SG_REEXEC:-0}" -eq 1 ]]; then
  EXTRA_OPTS+=(-allow_other)
fi

set +e
ERR="$(printf '%s\n' "$PASS" | gocryptfs -q -passfile /dev/stdin "${EXTRA_OPTS[@]}" -idle 15m "$CIPHER_DIR" "$MOUNT_DIR" 2>&1)"
RC=$?
set -e
unset PASS

if [[ "$RC" -ne 0 ]]; then
  gui_err "Failed to unlock vault:\n\n$ERR"
  exit 1
fi

xdg-open "$MOUNT_DIR" >/dev/null 2>&1 &
