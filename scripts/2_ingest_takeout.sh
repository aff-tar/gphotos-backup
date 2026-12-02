#!/usr/bin/env bash
set -euo pipefail

POC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
set -a
# shellcheck source=/dev/null
source "$POC_DIR/.env"
set +a

INPUT_ZIPS="$STAGING_DIR/zips"
EXTRACTED_DIR="$STAGING_DIR/extracted"
OUTPUT_DIR="$ARCHIVE_DIR"
GPTH_BIN="$POC_DIR/bin/gpth"
CLEAN_EXTRACTED=1
SKIP_EXTRACT=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --input-zips)
      INPUT_ZIPS="$2"
      shift 2
      ;;
    --extracted-dir)
      EXTRACTED_DIR="$2"
      shift 2
      ;;
    --output)
      OUTPUT_DIR="$2"
      shift 2
      ;;
    --keep-extracted)
      CLEAN_EXTRACTED=0
      shift
      ;;
    --skip-extract)
      SKIP_EXTRACT=1
      shift
      ;;
    -h|--help)
      echo "Usage: $0 [--input-zips DIR] [--extracted-dir DIR] [--output DIR] [--keep-extracted] [--skip-extract]"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

if [[ -n "${MOUNT_POINT:-}" ]] && ! mountpoint -q "$MOUNT_POINT"; then
  echo "ERROR: $MOUNT_POINT is not mounted. Aborting to protect internal disk." >&2
  exit 1
fi

if [[ ! -x "$GPTH_BIN" ]]; then
  echo "ERROR: GPTH binary not found or not executable at $GPTH_BIN" >&2
  exit 1
fi

if ! command -v exiftool >/dev/null 2>&1; then
  echo "ERROR: exiftool is required on PATH" >&2
  exit 1
fi

if [[ "$SKIP_EXTRACT" -eq 0 ]]; then
  shopt -s nullglob
  ZIPS=("$INPUT_ZIPS"/*.zip)
  if [[ "${#ZIPS[@]}" -eq 0 ]]; then
    echo "ERROR: No .zip files found in $INPUT_ZIPS" >&2
    exit 1
  fi

  echo "Found ${#ZIPS[@]} Takeout zip(s) in $INPUT_ZIPS. Verifying..."
  for z in "${ZIPS[@]}"; do
    unzip -tq "$z" >/dev/null
  done

  if [[ "$CLEAN_EXTRACTED" -eq 1 ]]; then
    rm -rf "$EXTRACTED_DIR"
  fi
  mkdir -p "$EXTRACTED_DIR" "$OUTPUT_DIR"

  echo "Extracting Takeout archive(s) into $EXTRACTED_DIR ..."
  for z in "${ZIPS[@]}"; do
    echo "  Unzipping $(basename "$z") ..."
    unzip -q -o "$z" -d "$EXTRACTED_DIR"
  done
else
  if [[ ! -d "$EXTRACTED_DIR" ]] || [[ -z "$(ls -A "$EXTRACTED_DIR" 2>/dev/null)" ]]; then
    echo "ERROR: --skip-extract set, but $EXTRACTED_DIR is missing or empty." >&2
    exit 1
  fi
  mkdir -p "$OUTPUT_DIR"
  echo "Skipping extraction (--skip-extract); using pre-extracted $EXTRACTED_DIR"
fi

# GPTH expects the folder containing Takeout/Google Photos (or the Google Photos dir itself)
GPTH_INPUT="$EXTRACTED_DIR"
if [[ -d "$EXTRACTED_DIR/Takeout/Google Photos" ]]; then
  GPTH_INPUT="$EXTRACTED_DIR/Takeout/Google Photos"
elif [[ -d "$EXTRACTED_DIR/Takeout" ]]; then
  GPTH_INPUT="$EXTRACTED_DIR/Takeout"
fi

echo "Running GPTH Neo ($GPTH_BIN)..."
echo "  Input:  $GPTH_INPUT"
echo "  Output: $OUTPUT_DIR"

# GPTH --no-interactive refuses to run if output dir contains any subfolder (even an empty ALL_PHOTOS)
rmdir "$OUTPUT_DIR/ALL_PHOTOS" 2>/dev/null || true

"$GPTH_BIN" \
  --no-interactive \
  --input "$GPTH_INPUT" \
  --output "$OUTPUT_DIR" \
  --albums shortcut \
  --divide-to-dates 2 \
  --write-exif \
  --guess-from-name \
  --no-resume

MEDIA_COUNT=$(find "$OUTPUT_DIR/ALL_PHOTOS" -type f 2>/dev/null | wc -l || echo 0)
ALBUM_SYMLINK_COUNT=$(find "$OUTPUT_DIR/Albums" -type l 2>/dev/null | wc -l || echo 0)
ALBUM_DIR_COUNT=$(find "$OUTPUT_DIR/Albums" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l || echo 0)

echo "Ingest complete:"
echo "  Canonical media files in ALL_PHOTOS/: $MEDIA_COUNT"
echo "  Named album folders:                  $ALBUM_DIR_COUNT"
echo "  Album symlinks created:               $ALBUM_SYMLINK_COUNT"
echo "  Original zips kept untouched in:      $INPUT_ZIPS"
