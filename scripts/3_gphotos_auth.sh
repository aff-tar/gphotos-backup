#!/usr/bin/env bash
set -euo pipefail

POC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$POC_DIR"

set -a
# shellcheck source=/dev/null
source "$POC_DIR/.env"
set +a

mkdir -p "$POC_DIR/cdp-profile"
chmod 700 "$POC_DIR/cdp-profile"

if command -v google-chrome >/dev/null 2>&1; then
  CHROME_BIN="google-chrome"
elif command -v chromium >/dev/null 2>&1; then
  CHROME_BIN="chromium"
elif command -v chromium-browser >/dev/null 2>&1; then
  CHROME_BIN="chromium-browser"
else
  CHROME_BIN=""
fi

if [[ -n "$CHROME_BIN" ]]; then
  echo "Launching host $CHROME_BIN with persistent profile: $POC_DIR/cdp-profile"
  echo "1. Sign into your Google account and wait until https://photos.google.com/ loads."
  echo "2. Close the browser window when done."
  "$CHROME_BIN" \
    --user-data-dir="$POC_DIR/cdp-profile" \
    --no-first-run \
    --password-store=basic \
    --use-mock-keychain \
    https://photos.google.com/
else
  echo "No host Chrome/Chromium found; starting containerized Chromium auth session..."
  docker compose --profile auth up -d gphotos-auth
  echo -n "Waiting for Chromium web UI on https://127.0.0.1:3001 "
  for _ in $(seq 1 30); do
    if curl -skf https://127.0.0.1:3001 >/dev/null 2>&1; then
      echo "ready!"
      break
    fi
    echo -n "."
    sleep 1
  done
  echo ""
  echo "=================================================================="
  echo "1. Open https://127.0.0.1:3001 in Firefox (click Advanced -> Accept the Risk for local cert)."
  echo "2. Sign into Google and wait until https://photos.google.com/ loads."
  echo "3. Press [ENTER] here when your photos are visible to stop the auth browser."
  echo "=================================================================="
  read -r _
  docker compose --profile auth rm -sf gphotos-auth
fi

if [[ -e "$POC_DIR/cdp-profile/Default/Cookies" ]]; then
  echo "OK: Chrome session profile saved in $POC_DIR/cdp-profile"
else
  echo "WARNING: $POC_DIR/cdp-profile/Default/Cookies was not found. Re-run this script if headless sync fails." >&2
fi
