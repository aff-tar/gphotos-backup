#!/usr/bin/env bash
set -euo pipefail

POC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
set -a
# shellcheck source=/dev/null
source "$POC_DIR/.env"
set +a

URLS_FILE="$STAGING_DIR/urls.txt"
COOKIES_FILE="$STAGING_DIR/cookies.txt"
FROM_CURL_FILE=""
URL_OVERRIDE=""
USER_INDEX="0"
PARTS=1
OUT_DIR="$STAGING_DIR/zips"

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS] [URLS_FILE] [COOKIES_FILE]

Modes:
  1) Single paste from Chrome/Firefox DevTools ("Copy as cURL (bash)"):
     $(basename "$0") --from-curl staging/curl.txt [--parts N] [--output-dir DIR]

  2) URL list + Netscape cookies.txt:
     $(basename "$0") [--urls staging/urls.txt] [--cookies staging/cookies.txt] [--output-dir DIR]

Options:
  --from-curl FILE    File containing a Chrome/Firefox "Copy as cURL (bash)" command
  --parts N           Number of Takeout zip parts to generate from the URL (default: 1)
  --user-index N      Google account index for synthesized archive URLs (default: 0)
  --url URL           Explicitly override the Takeout download URL
  --urls FILE         File with Google Takeout download URLs (default: \$STAGING_DIR/urls.txt)
  --cookies FILE      Netscape cookies.txt exported from browser (default: \$STAGING_DIR/cookies.txt)
  --output-dir DIR    Destination directory for .zip files (default: \$STAGING_DIR/zips)
  -h, --help          Show this help
EOF
}

POS_ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --from-curl)
      FROM_CURL_FILE="$2"
      shift 2
      ;;
    --parts)
      PARTS="$2"
      shift 2
      ;;
    --user-index)
      USER_INDEX="$2"
      shift 2
      ;;
    --url)
      URL_OVERRIDE="$2"
      shift 2
      ;;
    --urls)
      URLS_FILE="$2"
      shift 2
      ;;
    --cookies)
      COOKIES_FILE="$2"
      shift 2
      ;;
    --output-dir)
      OUT_DIR="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo "ERROR: Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      POS_ARGS+=("$1")
      shift
      ;;
  esac
done

if [[ "${#POS_ARGS[@]}" -ge 1 ]]; then
  URLS_FILE="${POS_ARGS[0]}"
fi
if [[ "${#POS_ARGS[@]}" -ge 2 ]]; then
  COOKIES_FILE="${POS_ARGS[1]}"
fi

if ! [[ "$PARTS" =~ ^[1-9][0-9]*$ ]]; then
  echo "ERROR: --parts must be a positive integer (got: '$PARTS')" >&2
  exit 2
fi

if ! [[ "$USER_INDEX" =~ ^[0-9]+$ ]]; then
  echo "ERROR: --user-index must be a non-negative integer (got: '$USER_INDEX')" >&2
  exit 2
fi

mkdir -p "$OUT_DIR"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

URLS=()
CURL_AUTH_ARGS=()
AUTH_SOURCE_DESC=""

check_secret_perms() {
  local path="$1"
  local perms
  perms="$(stat -c '%a' "$path" 2>/dev/null || echo '600')"
  if [[ "$((10#$perms % 100))" -ne 0 ]]; then
    echo "WARNING: $path has permissions $perms. Recommend running: chmod 600 $path" >&2
  fi
}

if [[ -n "$FROM_CURL_FILE" ]]; then
  if [[ ! -f "$FROM_CURL_FILE" ]]; then
    echo "ERROR: cURL file not found at: $FROM_CURL_FILE" >&2
    exit 1
  fi
  check_secret_perms "$FROM_CURL_FILE"
  AUTH_SOURCE_DESC="$FROM_CURL_FILE"

  CURL_CFG="$TMP_DIR/curl_auth.cfg"
  umask 077
  mapfile -t URLS < <(python3 - "$FROM_CURL_FILE" "$PARTS" "$CURL_CFG" "$USER_INDEX" "$URL_OVERRIDE" <<'PY'
import re, shlex, sys, urllib.parse

curl_path, parts_str, cfg_path, user_idx, url_override = sys.argv[1:6]
parts = int(parts_str)

with open(curl_path, "r", encoding="utf-8") as f:
    raw = f.read()

# Collapse bash line continuations
cleaned = re.sub(r"\\\r?\n", " ", raw)
tokens = shlex.split(cleaned)

url = ""
cookie = ""
ua = ""
referer = ""

i = 0
while i < len(tokens):
    tok = tokens[i]
    if tok in ("-b", "--cookie") and i + 1 < len(tokens):
        cookie = tokens[i + 1]
        i += 2
        continue
    if tok.startswith("--cookie="):
        cookie = tok.split("=", 1)[1]
        i += 1
        continue
    if tok in ("-A", "--user-agent") and i + 1 < len(tokens):
        ua = tokens[i + 1]
        i += 2
        continue
    if tok.startswith("--user-agent="):
        ua = tok.split("=", 1)[1]
        i += 1
        continue
    if tok in ("-H", "--header") and i + 1 < len(tokens):
        hdr = tokens[i + 1]
        i += 2
        if ":" in hdr:
            k, v = hdr.split(":", 1)
            kl = k.strip().lower()
            if kl == "cookie" and not cookie:
                cookie = v.strip()
            elif kl == "user-agent" and not ua:
                ua = v.strip()
            elif kl == "referer" and not referer:
                referer = v.strip()
        continue
    if tok == "--url" and i + 1 < len(tokens):
        url = tokens[i + 1]
        i += 2
        continue
    if not tok.startswith("-") and (tok.startswith("http://") or tok.startswith("https://")) and not url:
        url = tok
    i += 1

if url_override:
    url = url_override
elif "/takeout/download" not in url:
    for candidate in (url, referer):
        m = re.search(r"/manage/archive/([0-9a-fA-F-]+)", candidate)
        if m:
            archive_id = m.group(1)
            url = f"https://takeout.google.com/takeout/download?j={archive_id}&i=0&user={user_idx}"
            sys.stderr.write(f"Derived Takeout download URL from archive ID {archive_id}\n")
            break

if not url:
    sys.stderr.write(f"ERROR: Could not find an http(s) URL inside {curl_path}\n")
    sys.exit(1)
if not cookie:
    sys.stderr.write(f"ERROR: Could not find Cookie header (-b or -H 'Cookie: ...') inside {curl_path}\n")
    sys.exit(1)

def curl_escape(val: str) -> str:
    return val.replace("\\", "\\\\").replace('"', '\\"')

with open(cfg_path, "w", encoding="utf-8") as cfg:
    cfg.write(f'header = "Cookie: {curl_escape(cookie)}"\n')
    if ua:
        cfg.write(f'user-agent = "{curl_escape(ua)}"\n')

if parts == 1:
    print(url)
else:
    parsed = urllib.parse.urlsplit(url)
    qs = urllib.parse.parse_qs(parsed.query, keep_blank_values=True)
    if "i" not in qs:
        sys.stderr.write("ERROR: --parts > 1 requires an 'i=' query parameter in the Takeout URL.\n")
        sys.exit(1)
    for part_idx in range(parts):
        new_qs = dict(qs)
        new_qs["i"] = [str(part_idx)]
        new_query = urllib.parse.urlencode(new_qs, doseq=True)
        print(urllib.parse.urlunsplit((parsed.scheme, parsed.netloc, parsed.path, new_query, parsed.fragment)))
PY
)
  chmod 600 "$CURL_CFG"
  CURL_AUTH_ARGS=(-K "$CURL_CFG")
else
  if [[ ! -f "$URLS_FILE" ]]; then
    echo "ERROR: URL list not found at: $URLS_FILE" >&2
    echo "Tip: Use Chrome 'Copy as cURL (bash)' -> save to staging/curl.txt -> run with --from-curl staging/curl.txt" >&2
    exit 1
  fi
  if [[ ! -f "$COOKIES_FILE" ]]; then
    echo "ERROR: Netscape cookies file not found at: $COOKIES_FILE" >&2
    echo "Export Google cookies to $COOKIES_FILE, or use --from-curl staging/curl.txt." >&2
    exit 1
  fi
  check_secret_perms "$COOKIES_FILE"
  AUTH_SOURCE_DESC="$COOKIES_FILE"

  mapfile -t URLS < <(grep -Ev '^\s*(#|$)' "$URLS_FILE" || true)
  if [[ "${#URLS[@]}" -eq 0 ]]; then
    echo "ERROR: No URLs found in $URLS_FILE" >&2
    exit 1
  fi
  CURL_AUTH_ARGS=(--cookie "$COOKIES_FILE")
fi

extract_filename() {
  local hdr_file="$1"
  local fallback="$2"
  local cd_line=""
  local fname=""

  cd_line="$(grep -i '^content-disposition:' "$hdr_file" | tr -d '\r' | tail -n 1 || true)"
  if [[ -n "$cd_line" ]]; then
    if [[ "$cd_line" =~ filename\*=[Uu][Tt][Ff]-8\'\'([^;\"]+) ]]; then
      fname="${BASH_REMATCH[1]}"
      fname="${fname//%20/ }"
    elif [[ "$cd_line" =~ filename=\"([^\"]+)\" ]]; then
      fname="${BASH_REMATCH[1]}"
    elif [[ "$cd_line" =~ filename=([^[:space:]\;]+) ]]; then
      fname="${BASH_REMATCH[1]}"
    fi
  fi

  fname="$(basename "${fname:-$fallback}")"
  if [[ -z "$fname" || "$fname" == "." || "$fname" == ".." ]]; then
    fname="$fallback"
  fi
  printf '%s' "$fname"
}

extract_total_size() {
  local hdr_file="$1"
  local http_code="$2"
  local cr_line=""
  local cl_line=""

  if [[ "$http_code" == "206" ]]; then
    cr_line="$(grep -i '^content-range:' "$hdr_file" | tr -d '\r' | tail -n 1 || true)"
    if [[ "$cr_line" =~ bytes[[:space:]]+[0-9]+-[0-9]+/([0-9]+) ]]; then
      printf '%s' "${BASH_REMATCH[1]}"
      return 0
    fi
  fi

  cl_line="$(grep -i '^content-length:' "$hdr_file" | tr -d '\r' | tail -n 1 || true)"
  if [[ "$cl_line" =~ :[[:space:]]*([0-9]+) ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
    return 0
  fi

  printf ''
}

echo "Processing ${#URLS[@]} Takeout URL(s) into $OUT_DIR ..."

idx=0
verified_count=0
for url in "${URLS[@]}"; do
  idx=$((idx + 1))
  hdr_file="$TMP_DIR/headers-${idx}.txt"

  echo "[$idx/${#URLS[@]}] Probing download target..."
  if ! probe_out="$(curl -sSL -r 0-0 --retry 3 --retry-delay 2 "${CURL_AUTH_ARGS[@]}" -D "$hdr_file" -o /dev/null -w '%{http_code}\n%{url_effective}\n%{content_type}\n' "$url")"; then
    echo "ERROR: Network request failed while probing URL #$idx." >&2
    exit 1
  fi

  http_code="$(printf '%s\n' "$probe_out" | sed -n '1p')"
  effective_url="$(printf '%s\n' "$probe_out" | sed -n '2p')"
  content_type="$(printf '%s\n' "$probe_out" | sed -n '3p' | tr '[:upper:]' '[:lower:]')"

  if [[ "$effective_url" == *"accounts.google.com"* || "$content_type" == *"text/html"* ]]; then
    echo "ERROR: URL #$idx redirected to a login/HTML page ($effective_url, Content-Type: ${content_type:-unknown})." >&2
    echo "Your Google cookies in $AUTH_SOURCE_DESC are missing, invalid, or expired. Re-export/re-copy from Chrome and retry." >&2
    exit 1
  fi

  if [[ "$http_code" != "200" && "$http_code" != "206" ]]; then
    echo "ERROR: Unexpected HTTP status $http_code for URL #$idx ($effective_url)." >&2
    exit 1
  fi

  filename="$(extract_filename "$hdr_file" "takeout-part-${idx}.zip")"
  total_size="$(extract_total_size "$hdr_file" "$http_code")"
  dest_path="$OUT_DIR/$filename"

  if [[ -f "$dest_path" && -n "$total_size" ]]; then
    local_size="$(stat -c '%s' "$dest_path")"
    if [[ "$local_size" -eq "$total_size" ]]; then
      if unzip -tq "$dest_path" >/dev/null 2>&1; then
        echo "  Already downloaded and verified: $filename ($local_size bytes)"
        verified_count=$((verified_count + 1))
        continue
      else
        echo "  Existing $filename matches size ($local_size bytes) but failed zip check; re-downloading..."
        rm -f "$dest_path"
      fi
    fi
  fi

  echo "  Downloading $filename${total_size:+ ($total_size bytes)}..."
  if [[ "$http_code" == "206" ]]; then
    curl -fL -C - --retry 5 --retry-delay 5 "${CURL_AUTH_ARGS[@]}" -o "$dest_path" "$url"
  else
    rm -f "$dest_path"
    curl -fL --retry 5 --retry-delay 5 "${CURL_AUTH_ARGS[@]}" -o "$dest_path" "$url"
  fi

  echo "  Verifying zip integrity: $filename ..."
  unzip -tq "$dest_path" >/dev/null
  verified_count=$((verified_count + 1))
done

echo "Done: $verified_count/${#URLS[@]} Takeout archive(s) verified in $OUT_DIR."
