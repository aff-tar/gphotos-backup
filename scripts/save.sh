#!/usr/bin/env bash
# Custom save.sh hook for davidecavestro/gphotos-cdp.
# Stores downloaded media under $DEST_DIR/ALL_PHOTOS/YYYY/MM/ to match GPTH Neo's
# plain-folder layout and deduplicates identical files using SHA-256 checksums.
set -euo pipefail

FILE="${1:?Usage: save.sh <downloaded_file>}"
DEST_DIR="${DEST_DIR:?DEST_DIR must be set}"
IGNORE_REGEX="${IGNORE_REGEX:-}"
PUID="${PUID:-}"
PGID="${PGID:-}"

if [[ ! -d "$DEST_DIR" ]]; then
  echo "ERROR: DEST_DIR does not exist: $DEST_DIR" >&2
  exit 2
fi

if [[ ! -f "$FILE" ]]; then
  echo "ERROR: Source file does not exist: $FILE" >&2
  exit 2
fi

PARENT_DIR="$(dirname "$FILE")"
FILENAME="$(basename "$FILE")"

cleanup_parent() {
  # gphotos-cdp downloads each item into /download/<item_id>/<filename>
  # Only remove PARENT_DIR if it is a subdirectory inside /download.
  if [[ "$PARENT_DIR" == /download/* && "$PARENT_DIR" != "/download" ]]; then
    rm -rf "$PARENT_DIR"
  fi
}

if [[ -n "$IGNORE_REGEX" && "$FILENAME" =~ $IGNORE_REGEX ]]; then
  echo "Ignoring $FILENAME (matched IGNORE_REGEX)"
  rm -f "$FILE"
  cleanup_parent
  exit 0
fi

# Extract YYYY and MM from EXIF/QuickTime metadata first, then filename, then mtime.
YEAR=""
MONTH=""

if command -v exiftool >/dev/null 2>&1; then
  YM="$(exiftool -s3 -d "%Y %m" -DateTimeOriginal -CreateDate -MediaCreateDate -TrackCreateDate "$FILE" 2>/dev/null | head -n 1 || true)"
  if [[ "$YM" =~ ^([0-9]{4})[[:space:]]+([0-9]{2})$ ]]; then
    YEAR="${BASH_REMATCH[1]}"
    MONTH="${BASH_REMATCH[2]}"
  fi
fi

if [[ -z "$YEAR" || "$YEAR" == "0000" ]]; then
  if [[ "$FILENAME" =~ (^|[^0-9])(19[0-9]{2}|20[0-3][0-9])[-_]?(0[1-9]|1[0-2])[-_]?(0[1-9]|[12][0-9]|3[01])([^0-9]|$) ]]; then
    YEAR="${BASH_REMATCH[2]}"
    MONTH="${BASH_REMATCH[3]}"
  elif [[ "$FILENAME" =~ (^|[^0-9])(1[0-9]{9})[0-9]{3}([^0-9]|$) ]]; then
    read -r YEAR MONTH < <(date -d "@${BASH_REMATCH[2]}" +"%Y %m" 2>/dev/null || true)
  fi
fi

if [[ -z "$YEAR" || "$YEAR" == "0000" ]]; then
  YEAR="$(date -r "$FILE" +"%Y")"
  MONTH="$(date -r "$FILE" +"%m")"
fi

TARGET_DIR="$DEST_DIR/ALL_PHOTOS/$YEAR/$MONTH"
mkdir -p "$TARGET_DIR"

SRC_HASH="$(sha256sum "$FILE" | awk '{print $1}')"
DEST_PATH="$TARGET_DIR/$FILENAME"

if [[ -e "$DEST_PATH" ]]; then
  DST_HASH="$(sha256sum "$DEST_PATH" | awk '{print $1}')"
  if [[ "$SRC_HASH" == "$DST_HASH" ]]; then
    echo "Skipping duplicate (identical SHA-256): $TARGET_DIR/$FILENAME"
    rm -f "$FILE"
    cleanup_parent
    exit 0
  fi

  # Different file with same name: preserve both by appending short hash
  if [[ "$FILENAME" == *.* ]]; then
    STEM="${FILENAME%.*}"
    EXT="${FILENAME##*.}"
    DEST_PATH="$TARGET_DIR/${STEM}_${SRC_HASH:0:8}.${EXT}"
  else
    DEST_PATH="$TARGET_DIR/${FILENAME}_${SRC_HASH:0:8}"
  fi
fi

mv "$FILE" "$DEST_PATH"
echo "Saved: $DEST_PATH"

if [[ "$(id -u)" -eq 0 && -n "$PUID" && -n "$PGID" ]]; then
  chown "$PUID:$PGID" "$DEST_DIR/ALL_PHOTOS" "$DEST_DIR/ALL_PHOTOS/$YEAR" "$TARGET_DIR" "$DEST_PATH" 2>/dev/null || true
fi

cleanup_parent
