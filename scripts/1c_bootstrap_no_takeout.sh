#!/usr/bin/env bash
# Option 3 helper: Bootstrap backup without Google Takeout.
# Optionally imports a Google Drive media folder via rclone, then crawls Google Photos
# from the very beginning via gphotos-cdp (required because Google removed the
# photoslibrary.readonly API scope in March 2025).
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

GDRIVE_MEDIA_REMOTE=""
SKIP_AUTH=0
RUN_SYNC=1
RESET_CHECKPOINT=0
RCLONE_TRANSFERS=2

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Bootstraps a local Google Photos backup WITHOUT Google Takeout:
  1) (Optional) Imports a Google Drive media folder via rclone into ALL_PHOTOS/YYYY/MM/
     using save.sh (EXIF/filename date sorting + SHA-256 deduplication).
  2) Authenticates a persistent Chromium profile if needed (3_gphotos_auth.sh).
  3) Runs gphotos-cdp from the beginning of your library (no -start anchor) via
     4_gphotos_incremental.sh.

Note: Official rclone 'googlephotos' remotes can no longer read full existing libraries
since Google removed photoslibrary.readonly on March 31, 2025. Using gphotos-cdp from
day 1 avoids Takeout completely (though named Album folders are only exported by Takeout).

Options:
  --gdrive-media REMOTE  Optional rclone remote/path to import first (e.g. "gdrive:Photos")
  --transfers N          rclone concurrent transfers for --gdrive-media (default: 2)
  --skip-auth            Do not launch 3_gphotos_auth.sh even if interactive check desired
  --auth-only            Complete Drive seed + Chrome auth, but do not start sync yet
  --reset-checkpoint     Clear cdp-state/.lastdone before crawling from oldest item
  -h, --help             Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --gdrive-media) GDRIVE_MEDIA_REMOTE="$2"; shift 2 ;;
    --transfers) RCLONE_TRANSFERS="$2"; shift 2 ;;
    --skip-auth) SKIP_AUTH=1; shift ;;
    --auth-only) RUN_SYNC=0; shift ;;
    --reset-checkpoint) RESET_CHECKPOINT=1; shift ;;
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

GDRIVE_MEDIA_REMOTE="${GDRIVE_MEDIA_REMOTE:-${GPHOTOS_SEED_GDRIVE_REMOTE:-}}"

if [[ -n "${MOUNT_POINT:-}" ]] && ! mountpoint -q "$MOUNT_POINT"; then
  echo "ERROR: $MOUNT_POINT is not mounted. Aborting to protect internal disk." >&2
  exit 1
fi

mkdir -p "$ARCHIVE_DIR/ALL_PHOTOS" "$STAGING_DIR" "$REPO_DIR/cdp-state" "$REPO_DIR/logs"

if [[ -n "$GDRIVE_MEDIA_REMOTE" ]]; then
  if ! command -v rclone >/dev/null 2>&1; then
    echo "ERROR: rclone is required for --gdrive-media." >&2
    exit 1
  fi
  SEED_DIR="$STAGING_DIR/gdrive_seed"
  mkdir -p "$SEED_DIR"
  RCLONE_LOG="$REPO_DIR/logs/rclone-seed-$(date +%Y%m%d-%H%M%S).log"

  echo "Step 1: Importing Google Drive folder '$GDRIVE_MEDIA_REMOTE' via rclone -> '$SEED_DIR'..."
  rclone copy "$GDRIVE_MEDIA_REMOTE" "$SEED_DIR" \
    --transfers "$RCLONE_TRANSFERS" \
    --tpslimit 10 \
    --retries 10 \
    --stats 30s \
    --log-file "$RCLONE_LOG" \
    --log-level INFO

  echo "Sorting & SHA-256 deduplicating Drive media into '$ARCHIVE_DIR/ALL_PHOTOS/YYYY/MM/'..."
  imported=0
  while IFS= read -r -d '' f; do
    DEST_DIR="$ARCHIVE_DIR" IGNORE_REGEX="${IGNORE_REGEX:-}" \
      bash "$REPO_DIR/scripts/save.sh" "$f" >/dev/null
    imported=$((imported + 1))
  done < <(find "$SEED_DIR" -type f -print0)

  find "$SEED_DIR" -type d -empty -delete 2>/dev/null || true
  echo "Imported/processed $imported file(s) from '$GDRIVE_MEDIA_REMOTE'."
fi

if [[ "$RESET_CHECKPOINT" -eq 1 && -f "$REPO_DIR/cdp-state/.lastdone" ]]; then
  cp "$REPO_DIR/cdp-state/.lastdone" "$REPO_DIR/cdp-state/.lastdone.bak.$(date +%Y%m%d-%H%M%S)"
  rm -f "$REPO_DIR/cdp-state/.lastdone"
  echo "Cleared previous cdp-state/.lastdone (backup saved)."
fi

if [[ -f "$REPO_DIR/cdp-state/.lastdone" ]]; then
  echo "Existing checkpoint found at $REPO_DIR/cdp-state/.lastdone; sync will resume from there."
  echo "(Use --reset-checkpoint to restart crawl from your oldest Google Photos item.)"
fi

if [[ "$SKIP_AUTH" -eq 0 && ! -e "$REPO_DIR/cdp-profile/Default/Cookies" ]]; then
  echo "Step 2: Launching interactive Chrome login (3_gphotos_auth.sh)..."
  "$REPO_DIR/scripts/3_gphotos_auth.sh"
fi

if [[ "$RUN_SYNC" -eq 1 ]]; then
  echo "Step 3: Starting full gphotos-cdp timeline crawl from oldest available item..."
  echo "Progress is checkpointed in cdp-state/.lastdone; re-running 4_gphotos_incremental.sh resumes safely."
  exec "$REPO_DIR/scripts/4_gphotos_incremental.sh" --cdp-args ""
else
  echo "Bootstrap setup complete (--auth-only). Run ./scripts/4_gphotos_incremental.sh when ready."
fi
