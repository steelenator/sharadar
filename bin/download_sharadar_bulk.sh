#!/usr/bin/env bash
# download_sharadar_bulk.sh
# Downloads Sharadar "Full History" bulk CSVs into DEST.
# Skips any table whose local zip is already up to date.
# Reads the API key from KEY_FILE (first non-comment, non-empty line).
#
# Usage:
#   ./download_sharadar_bulk.sh [table ...]
#   Default: $TABLES, else SHARADAR_DEFAULT_TABLES in bin/sharadar_lib.sh.
#
# Environment variables (optional):
#   DEST       (default: ~/bulk_data)  e.g. /tmp/sharadar_bulk for a reload
#   KEY_FILE   (default: ~/.sharadar)

set -euo pipefail

DEST="${DEST:-${HOME}/bulk_data}"
KEY_FILE="${KEY_FILE:-${HOME}/.sharadar}"
BASE="https://api.sharadar.com/v1.0/data"

here="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd -P)"  # follows symlinks
# shellcheck source-path=SCRIPTDIR source=sharadar_lib.sh
. "$here/sharadar_lib.sh"
if [[ $# -gt 0 ]]; then
  TABLES="$*"
fi
list=$(selected_tables) || exit 1
mapfile -t TABLES <<< "$list"


# --- load API key ---
if [[ ! -f "$KEY_FILE" ]]; then
  log "ERROR: $KEY_FILE not found"
  exit 1
fi

API_KEY=$(grep -v '^[[:space:]]*#' "$KEY_FILE" | grep -v '^[[:space:]]*$' | head -1 |
          tr -d '[:space:]')
if [[ -z "$API_KEY" ]]; then
  log "ERROR: no API key found in $KEY_FILE"
  exit 1
fi

mkdir -p "$DEST"
log "Downloading full-history bulk data into $DEST"
failures=0

for table in "${TABLES[@]}"; do
  out="$DEST/${table}_full.zip"
  url="${BASE}/${table}?years=full&api_key=${API_KEY}"

  log "  $table"
#
  if [[ -f "$out" && -s "$out" ]]; then
    # Conditional download: only fetch if remote is newer than local file
    tmp=$(mktemp)
    if curl -fSL --retry 3 --retry-delay 5 -z "$out" -o "$tmp" "$url"; then
      if [[ -s "$tmp" ]] && ! cmp -s "$tmp" "$out"; then
        mv "$tmp" "$out"
        log "    updated ($(du -h "$out" | cut -f1))"
      else
        rm -f "$tmp"
        log "    unchanged"
      fi
    else
      rm -f "$tmp"
      log "    FAILED (may not be available on your subscription)"
      failures=$((failures + 1))
    fi
  else
    # No local copy (or empty)
    if curl -fSL --retry 3 --retry-delay 5 -o "$out" "$url" && [[ -s "$out" ]]; then
      log "    downloaded ($(du -h "$out" | cut -f1))"
    else
      rm -f "$out"
      log "    FAILED (may not be available on your subscription)"
      failures=$((failures + 1))
    fi
  fi
done

log "Done. Files are in $DEST"
if [[ $failures -gt 0 ]]; then
  log "ERROR: $failures table(s) failed"
  exit 1
fi
