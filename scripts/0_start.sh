#!/usr/bin/env bash
# Unified onboarding / bootstrap entrypoint offering 3 starting options:
#   1) Manual Takeout download (browser zips, --from-curl, or --urls/--cookies) -> GPTH ingest
#   2) Automated Takeout download from Google Drive (rclone) -> GPTH ingest
#   3) No Takeout at all (optional rclone Drive media import + gphotos-cdp from day 1)
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

MODE=""
SKIP_INGEST=0

# Option 1 flags
FROM_CURL=""
PARTS=""
URLS_FILE=""
COOKIES_FILE=""
ALREADY_DOWNLOADED=0

# Option 2 flags
TAKEOUT_REMOTE=""
TRANSFERS=2
PARALLEL_UNPACK=0

# Option 3 flags
GDRIVE_MEDIA=""
SKIP_AUTH=0
AUTH_ONLY=0
RESET_CHECKPOINT=0

usage() {
  cat <<EOF
Usage: $(basename "$0") [--mode MODE] [OPTIONS]

Unified bootstrap for Google Photos Continuous Local Backup.
Run with no --mode for an interactive menu, or specify one of 3 starting options:

  1) manual-takeout   Use manually downloaded Takeout zips (or fetch via --from-curl / --urls),
                      verify & unpack, then run GPTH Neo ingest (2_ingest_takeout.sh).
  2) gdrive-takeout   Pull Takeout .zip parts automatically from Google Drive via rclone
                      (1b_download_takeout_gdrive.sh), unpack, then run GPTH Neo ingest.
  3) no-takeout       Skip Takeout completely: optionally import a Google Drive media folder
                      via rclone and start gphotos-cdp from day 1 (1c_bootstrap_no_takeout.sh).

Common options:
  --mode MODE            manual-takeout | gdrive-takeout | no-takeout (or 1 | 2 | 3)
  --skip-ingest          Stop after downloading & unpacking zips (Options 1 & 2)
  -h, --help             Show this help

Option 1 (manual-takeout) options:
  --already-downloaded   Use .zip files already placed in \$STAGING_DIR/zips
  --from-curl FILE       Chrome "Copy as cURL (bash)" file for 1_download_takeout.sh
  --parts N              Number of Takeout zip parts (used with --from-curl)
  --urls FILE            Takeout URL list file (used with --cookies)
  --cookies FILE         Netscape cookies.txt file (used with --urls)

Option 2 (gdrive-takeout) options:
  --remote REMOTE        rclone source path (default: \${TAKEOUT_GDRIVE_REMOTE:-gdrive:Takeout})
  --transfers N          Concurrent rclone transfers (default: 2)
  --parallel-unpack      Verify & unpack completed zips in background during download

Option 3 (no-takeout) options:
  --gdrive-media REMOTE  Optional rclone media folder to import first (e.g. "gdrive:Photos")
  --transfers N          Concurrent rclone transfers for --gdrive-media (default: 2)
  --skip-auth            Skip 3_gphotos_auth.sh
  --auth-only            Finish Drive seed + login without running sync yet
  --reset-checkpoint     Clear cdp-state/.lastdone before crawling from oldest item
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode) MODE="$2"; shift 2 ;;
    --skip-ingest) SKIP_INGEST=1; shift ;;
    --already-downloaded) ALREADY_DOWNLOADED=1; shift ;;
    --from-curl) FROM_CURL="$2"; shift 2 ;;
    --parts) PARTS="$2"; shift 2 ;;
    --urls) URLS_FILE="$2"; shift 2 ;;
    --cookies) COOKIES_FILE="$2"; shift 2 ;;
    --remote) TAKEOUT_REMOTE="$2"; shift 2 ;;
    --transfers) TRANSFERS="$2"; shift 2 ;;
    --parallel-unpack) PARALLEL_UNPACK=1; shift ;;
    --gdrive-media) GDRIVE_MEDIA="$2"; shift 2 ;;
    --skip-auth) SKIP_AUTH=1; shift ;;
    --auth-only) AUTH_ONLY=1; shift ;;
    --reset-checkpoint) RESET_CHECKPOINT=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ ! -f "$REPO_DIR/.env" ]]; then
  echo "ERROR: $REPO_DIR/.env not found. Create it first:" >&2
  echo "  cp $REPO_DIR/.env.example $REPO_DIR/.env" >&2
  exit 1
fi

set -a
# shellcheck source=/dev/null
source "$REPO_DIR/.env"
set +a

TAKEOUT_REMOTE="${TAKEOUT_REMOTE:-${TAKEOUT_GDRIVE_REMOTE:-gdrive:Takeout}}"
GDRIVE_MEDIA="${GDRIVE_MEDIA:-${GPHOTOS_SEED_GDRIVE_REMOTE:-}}"

if [[ -n "${MOUNT_POINT:-}" ]] && ! mountpoint -q "$MOUNT_POINT"; then
  echo "ERROR: $MOUNT_POINT is not mounted. Aborting to protect internal disk." >&2
  exit 1
fi

if [[ -z "$MODE" ]]; then
  echo "=== Google Photos Local Backup — Choose Starting Option ==="
  echo "  1) Manual Takeout download (browser zips, --from-curl, or --urls/--cookies)"
  echo "  2) Automated Takeout download from Google Drive (rclone)"
  echo "  3) No Takeout at all (optional rclone Drive media import + gphotos-cdp from day 1)"
  echo ""
  read -r -p "Select option [1/2/3]: " choice
  case "$choice" in
    1) MODE="manual-takeout" ;;
    2) MODE="gdrive-takeout" ;;
    3) MODE="no-takeout" ;;
    *) echo "Invalid selection: '$choice'" >&2; exit 2 ;;
  esac
fi

case "$MODE" in
  1|manual-takeout) MODE="manual-takeout" ;;
  2|gdrive-takeout) MODE="gdrive-takeout" ;;
  3|no-takeout) MODE="no-takeout" ;;
  *) echo "ERROR: Invalid --mode '$MODE'. Use manual-takeout, gdrive-takeout, or no-takeout." >&2; exit 2 ;;
esac

print_takeout_next_steps() {
  cat <<'EOF'

=== Phase 1 Complete! Next: Phase 2 Cutover & Continuous Sync ===
1. Save your initial archive snapshot (for future album/deletion reconciliation):
     ./scripts/5_reconcile_changes.sh --snapshot-save
2. Log into Google Photos once:
     ./scripts/3_gphotos_auth.sh
3. Anchor gphotos-cdp to a photo near your Takeout cutoff date (avoid re-crawling everything):
     # Set GPHOTOS_CDP_ARGS="-start https://photos.google.com/photo/<PHOTO_ID>" in .env
     ./scripts/4_gphotos_incremental.sh
     # Then clear GPHOTOS_CDP_ARGS="" in .env
4. Enable the systemd user timer for daily/weekly incremental syncs (see docs/USER_GUIDE.md).
EOF
}

if [[ "$MODE" == "manual-takeout" ]]; then
  echo "=== Option 1: Manual Takeout Download + GPTH Ingest ==="
  mkdir -p "$STAGING_DIR/zips"

  if [[ -n "$FROM_CURL" ]]; then
    dl_args=(--from-curl "$FROM_CURL" --output-dir "$STAGING_DIR/zips")
    [[ -n "$PARTS" ]] && dl_args+=(--parts "$PARTS")
    "$REPO_DIR/scripts/1_download_takeout.sh" "${dl_args[@]}"
  elif [[ -n "$URLS_FILE" || -n "$COOKIES_FILE" ]]; then
    dl_args=(--output-dir "$STAGING_DIR/zips")
    [[ -n "$URLS_FILE" ]] && dl_args+=(--urls "$URLS_FILE")
    [[ -n "$COOKIES_FILE" ]] && dl_args+=(--cookies "$COOKIES_FILE")
    "$REPO_DIR/scripts/1_download_takeout.sh" "${dl_args[@]}"
  else
    shopt -s nullglob
    zips=("$STAGING_DIR/zips"/*.zip)
    shopt -u nullglob
    if [[ "${#zips[@]}" -eq 0 && "$ALREADY_DOWNLOADED" -eq 0 ]]; then
      echo ""
      echo "No .zip files found in $STAGING_DIR/zips yet. Choose download method:"
      echo "  1) Chrome 'Copy as cURL (bash)' file (--from-curl)"
      echo "  2) URL list + Netscape cookies.txt (--urls / --cookies)"
      echo "  3) I am placing/downloading .zip files manually into $STAGING_DIR/zips"
      read -r -p "Select method [1/2/3]: " dl_choice
      case "$dl_choice" in
        1)
          read -r -p "Path to curl.txt [$STAGING_DIR/curl.txt]: " in_curl || true
          in_curl="${in_curl:-$STAGING_DIR/curl.txt}"
          read -r -p "Number of Takeout zip parts [1]: " in_parts || true
          in_parts="${in_parts:-1}"
          "$REPO_DIR/scripts/1_download_takeout.sh" --from-curl "$in_curl" --parts "$in_parts" --output-dir "$STAGING_DIR/zips"
          ;;
        2)
          read -r -p "Path to urls.txt [$STAGING_DIR/urls.txt]: " in_urls || true
          in_urls="${in_urls:-$STAGING_DIR/urls.txt}"
          read -r -p "Path to cookies.txt [$STAGING_DIR/cookies.txt]: " in_cookies || true
          in_cookies="${in_cookies:-$STAGING_DIR/cookies.txt}"
          "$REPO_DIR/scripts/1_download_takeout.sh" --urls "$in_urls" --cookies "$in_cookies" --output-dir "$STAGING_DIR/zips"
          ;;
        3)
          read -r -p "Press [ENTER] once your .zip files are in $STAGING_DIR/zips (or Ctrl+C to cancel): " _
          ;;
        *)
          echo "Invalid selection: '$dl_choice'" >&2
          exit 2
          ;;
      esac
      shopt -s nullglob
      zips=("$STAGING_DIR/zips"/*.zip)
      shopt -u nullglob
    fi
    if [[ "${#zips[@]}" -eq 0 ]]; then
      echo "ERROR: Still no .zip files found in $STAGING_DIR/zips." >&2
      exit 1
    fi
    echo "Found ${#zips[@]} Takeout .zip file(s) ready in $STAGING_DIR/zips."
  fi

  "$REPO_DIR/scripts/unpack_ready_zips.sh"
  if [[ "$SKIP_INGEST" -eq 0 ]]; then
    "$REPO_DIR/scripts/2_ingest_takeout.sh" --skip-extract
    print_takeout_next_steps
  else
    echo "Unpack finished (--skip-ingest set). Run ./scripts/2_ingest_takeout.sh --skip-extract when ready."
  fi

elif [[ "$MODE" == "gdrive-takeout" ]]; then
  echo "=== Option 2: Automated Google Drive Takeout Download (rclone) + GPTH Ingest ==="
  if [[ -t 0 && "$TAKEOUT_REMOTE" == "gdrive:Takeout" ]]; then
    read -r -p "rclone Takeout path [$TAKEOUT_REMOTE]: " input_remote || true
    [[ -n "${input_remote:-}" ]] && TAKEOUT_REMOTE="$input_remote"
  fi

  dl_args=(--remote "$TAKEOUT_REMOTE" --transfers "$TRANSFERS")
  [[ "$PARALLEL_UNPACK" -eq 1 ]] && dl_args+=(--parallel-unpack)
  "$REPO_DIR/scripts/1b_download_takeout_gdrive.sh" "${dl_args[@]}"

  if [[ "$PARALLEL_UNPACK" -eq 0 ]]; then
    "$REPO_DIR/scripts/unpack_ready_zips.sh"
  fi

  if [[ "$SKIP_INGEST" -eq 0 ]]; then
    "$REPO_DIR/scripts/2_ingest_takeout.sh" --skip-extract
    print_takeout_next_steps
  else
    echo "Download/unpack finished (--skip-ingest set). Run ./scripts/2_ingest_takeout.sh --skip-extract when ready."
  fi

elif [[ "$MODE" == "no-takeout" ]]; then
  echo "=== Option 3: No Takeout (rclone Drive Seed + gphotos-cdp From Day 1) ==="
  if [[ -t 0 && -z "$GDRIVE_MEDIA" ]]; then
    read -r -p "Optional Google Drive media folder to import first via rclone (leave blank to skip): " input_media || true
    GDRIVE_MEDIA="${input_media:-}"
  fi

  boot_args=(--transfers "$TRANSFERS")
  [[ -n "$GDRIVE_MEDIA" ]] && boot_args+=(--gdrive-media "$GDRIVE_MEDIA")
  [[ "$SKIP_AUTH" -eq 1 ]] && boot_args+=(--skip-auth)
  [[ "$AUTH_ONLY" -eq 1 ]] && boot_args+=(--auth-only)
  [[ "$RESET_CHECKPOINT" -eq 1 ]] && boot_args+=(--reset-checkpoint)

  exec "$REPO_DIR/scripts/1c_bootstrap_no_takeout.sh" "${boot_args[@]}"
fi
