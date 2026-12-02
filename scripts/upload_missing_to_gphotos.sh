#!/usr/bin/env bash
# Upload staged Drive missing media & albums ($STAGING_DIR/upload_to_gphotos) to Google Photos.
set -euo pipefail

PROD_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ -f "$PROD_DIR/.env" ]]; then
  set -a
  # shellcheck source=/dev/null
  source "$PROD_DIR/.env"
  set +a
fi

if [[ -n "${MOUNT_POINT:-}" ]] && ! mountpoint -q "$MOUNT_POINT"; then
  echo "ERROR: $MOUNT_POINT is not mounted. Aborting." >&2
  exit 1
fi

STAGE_DIR="${STAGING_DIR:-$PROD_DIR/staging}/upload_to_gphotos"
DRY_RUN=0

usage() {
  cat <<EOF
Usage: $(basename "$0") [--stage-dir DIR] [--dry-run]

Uploads the album-organized staging directory (\$STAGE_DIR/upload_to_gphotos)
to Google Photos via an rclone 'gphotos:' remote, or prints Chrome drag-and-drop instructions.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --stage-dir) STAGE_DIR="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ ! -d "$STAGE_DIR" ]]; then
  echo "ERROR: Staging directory not found: $STAGE_DIR" >&2
  echo "Run: python3 $PROD_DIR/scripts/triage_gdrive_media.py --merge-missing" >&2
  exit 1
fi

TOTAL_FILES="$(find "$STAGE_DIR" -type f | wc -l)"
ALBUM_DIRS="$(find "$STAGE_DIR" -mindepth 1 -maxdepth 1 -type d ! -name '_NO_ALBUM' | sort)"

echo "Staged for Google Photos upload: $TOTAL_FILES files under $STAGE_DIR"

if command -v rclone >/dev/null 2>&1 && rclone listremotes 2>/dev/null | grep -qx 'gphotos:'; then
  mkdir -p "$PROD_DIR/logs"
  LOG_FILE="$PROD_DIR/logs/rclone-upload-gphotos.log"
  RCLONE_ARGS=(--transfers 4 --retries 5 --stats 30s --log-file "$LOG_FILE" --log-level INFO)
  [[ "$DRY_RUN" -eq 1 ]] && RCLONE_ARGS+=(--dry-run)

  if [[ -d "$STAGE_DIR/_NO_ALBUM" ]]; then
    echo "Uploading loose/non-album items -> gphotos:upload (flat, --max-depth 1)..."
    rclone copy "$STAGE_DIR/_NO_ALBUM" "gphotos:upload" --max-depth 1 "${RCLONE_ARGS[@]}"
    while IFS= read -r subdir; do
      [[ -z "$subdir" ]] && continue
      echo "  -> $(basename "$subdir") -> gphotos:upload ..."
      rclone copy "$subdir" "gphotos:upload" --max-depth 1 "${RCLONE_ARGS[@]}"
    done < <(find "$STAGE_DIR/_NO_ALBUM" -mindepth 1 -maxdepth 1 -type d | sort)
  fi

  while IFS= read -r alb_path; do
    [[ -z "$alb_path" ]] && continue
    alb_name="$(basename "$alb_path")"
    echo "Uploading album '$alb_name' -> gphotos:album/$alb_name ..."
    rclone copy "$alb_path" "gphotos:album/$alb_name" --max-depth 1 "${RCLONE_ARGS[@]}"
  done <<< "$ALBUM_DIRS"

  echo "Upload pass complete (log: $LOG_FILE)."
else
  cat <<EOF

No rclone 'gphotos:' remote is currently configured.
You can upload the staged folders via either option below:

Option A — Drag & Drop in Chrome (Preserves Albums Directly):
  1. Open https://photos.google.com/ in Google Chrome.
  2. Upload each album folder under $STAGE_DIR one at a time
     (exclude _NO_ALBUM), and click "Add to album" when the upload completes:
EOF
  while IFS= read -r alb_path; do
    [[ -z "$alb_path" ]] && continue
    cnt="$(find "$alb_path" -type f | wc -l)"
    echo "       - $(basename "$alb_path") ($cnt files)"
  done <<< "$ALBUM_DIRS"
  if [[ -d "$STAGE_DIR/_NO_ALBUM" ]]; then
    no_cnt="$(find "$STAGE_DIR/_NO_ALBUM" -type f | wc -l)"
    echo "  3. Drag & drop $STAGE_DIR/_NO_ALBUM ($no_cnt files) into https://photos.google.com/"
    echo "     (dates are already embedded in EXIF/metadata & file mtime)."
  fi
  cat <<EOF

Option B — Configure rclone 'gphotos:' remote with your own OAuth Client ID:
  1. Run: rclone config create gphotos "google photos" read_only=false
  2. Re-run: $PROD_DIR/scripts/upload_missing_to_gphotos.sh
EOF
fi
