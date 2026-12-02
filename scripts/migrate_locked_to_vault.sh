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

if ! command -v gocryptfs >/dev/null 2>&1; then
  echo "gocryptfs is not installed. Install it first:" >&2
  echo "  sudo apt update && sudo apt install -y gocryptfs" >&2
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
PLAIN_DIR="$SPECIAL_DIR/Locked folder"
CIPHER_DIR="$SPECIAL_DIR/Locked_Vault.enc"
MOUNT_DIR="$SPECIAL_DIR/Locked_Unlocked"

if [[ ! -d "$PLAIN_DIR" ]]; then
  echo "ERROR: Plaintext Locked folder not found at: $PLAIN_DIR" >&2
  exit 1
fi

SKIP_INIT=0
if [[ -e "$CIPHER_DIR" && -n "$(ls -A "$CIPHER_DIR" 2>/dev/null)" ]]; then
  other_files="$(find "$CIPHER_DIR" -mindepth 1 ! -name 'gocryptfs.conf' ! -name 'gocryptfs.diriv' -print -quit)"
  if [[ -f "$CIPHER_DIR/gocryptfs.conf" && -z "$other_files" ]]; then
    SKIP_INIT=1
    echo "Existing initialized empty vault found at $CIPHER_DIR; skipping gocryptfs -init and reusing your saved passphrase & Master Key."
  else
    echo "ERROR: Vault directory already exists and contains unexpected files: $CIPHER_DIR" >&2
    exit 1
  fi
fi

mkdir -p "$CIPHER_DIR" "$MOUNT_DIR"
chmod 700 "$PLAIN_DIR" "$CIPHER_DIR" "$MOUNT_DIR"

if [[ "$SKIP_INIT" -eq 0 ]]; then
  echo "=== Step 1: Initialize Encrypted Vault (gocryptfs) ==="
  echo "You will be prompted to create a strong passphrase."
  echo "IMPORTANT: Save the printed Master Key in your password manager!"
  gocryptfs -init "$CIPHER_DIR"
fi

echo ""
echo "=== Step 2: Mounting Vault & Copying Files ==="
gocryptfs -idle 15m "$CIPHER_DIR" "$MOUNT_DIR"
cleanup_mount() {
  if mountpoint -q "$MOUNT_DIR"; then
    fusermount -u "$MOUNT_DIR" || fusermount3 -u "$MOUNT_DIR" || true
  fi
}
trap cleanup_mount EXIT

rsync -a --info=progress2 "$PLAIN_DIR"/ "$MOUNT_DIR"/

echo ""
echo "=== Step 3: Verifying File Count & SHA-256 Parity ==="
PLAIN_COUNT="$(find "$PLAIN_DIR" -type f | wc -l)"
VAULT_COUNT="$(find "$MOUNT_DIR" -type f | wc -l)"
if [[ "$PLAIN_COUNT" -ne "$VAULT_COUNT" ]]; then
  echo "ERROR: File count mismatch! plain=$PLAIN_COUNT vs vault=$VAULT_COUNT" >&2
  exit 1
fi

(cd "$PLAIN_DIR" && find . -type f -print0 | sort -z | xargs -0 sha256sum) > /tmp/locked-plain.sha256
(cd "$MOUNT_DIR" && find . -type f -print0 | sort -z | xargs -0 sha256sum) > /tmp/locked-vault.sha256

if ! diff -u /tmp/locked-plain.sha256 /tmp/locked-vault.sha256; then
  echo "ERROR: SHA-256 mismatch detected! Plaintext folder left untouched." >&2
  rm -f /tmp/locked-plain.sha256 /tmp/locked-vault.sha256
  exit 1
fi
rm -f /tmp/locked-plain.sha256 /tmp/locked-vault.sha256
echo "OK: All $VAULT_COUNT files verified bit-for-bit inside the encrypted vault."

cleanup_mount
trap - EXIT

echo ""
echo "=== Step 4: Remove Plaintext Copy ==="
read -r -p "Type YES to permanently delete the unencrypted '$PLAIN_DIR' folder: " ans
if [[ "$ans" == "YES" ]]; then
  rm -rf "$PLAIN_DIR"
  echo "Plaintext Locked folder removed. Encrypted vault remains at: $CIPHER_DIR"
else
  echo "Kept plaintext folder intact at: $PLAIN_DIR (vault is ready at $CIPHER_DIR)."
fi
echo ""
echo "REMINDER: Unencrypted copies also still exist inside $STAGING_DIR/zips until you delete those Takeout zips."
