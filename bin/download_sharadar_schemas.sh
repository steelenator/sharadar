#!/usr/bin/env bash
# download_sharadar_schemas.sh
# Downloads Sharadar's MySQL schemas into schemas/upstream (verbatim, never
# edited by hand) and warns loudly when one differs from the copy in git.
# The tables are created from schemas/local, which bin/make_local_schemas.sh
# generates from schemas/upstream: after a change, review the diff
# (git diff schemas/upstream), rerun make_local_schemas.sh, and decide
# whether the live tables need the same change.
#
# Usage:
#   ./download_sharadar_schemas.sh
#
# Environment variables (optional):
#   SCHEMA_DIR   (default: <repo>/schemas/upstream)
#
# Exit status: 0 = all downloaded (changed or not), 1 = a download failed.

set -uo pipefail

here="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd -P)"  # follows symlinks
BASE_URL="https://api.sharadar.com/v1.0/schema"
SCHEMA_DIR="${SCHEMA_DIR:-$(cd "$here/.." && pwd -P)/schemas/upstream}"

TABLES=(
  descriptions
  tickers
  fundamentals
  daily
  actions
  events
  sp500
  stocks
  funds
  metrics
  insiders
  holdings
  holdings_ticker
  holdings_investor
)

log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }

mkdir -p "$SCHEMA_DIR"
log "Downloading schemas into $SCHEMA_DIR"

changed=()
failed=()
for table in "${TABLES[@]}"; do
  out="$SCHEMA_DIR/${table}.sql"
  tmp=$(mktemp)
  # Always fetch: the files are small, and -z (If-Modified-Since) would
  # trust the server's dates.
  if curl -fsSL --retry 3 --retry-delay 5 -o "$tmp" "${BASE_URL}/${table}?format=mysql" \
      && [[ -s "$tmp" ]] && grep -q "CREATE TABLE" "$tmp"; then
    if [[ ! -f "$out" ]]; then
      mv "$tmp" "$out"
      log "  $table: downloaded (new)"
      changed+=("$table")
    elif cmp -s "$tmp" "$out"; then
      rm -f "$tmp"
      log "  $table: unchanged"
    else
      log "  $table: WARNING: Sharadar changed this schema:"
      diff "$out" "$tmp" | sed 's/^/      /' >&2
      mv "$tmp" "$out"
      changed+=("$table")
    fi
  else
    rm -f "$tmp"
    log "  $table: ERROR: download failed or not a schema"
    failed+=("$table")
  fi
done
#
if [[ ${#changed[@]} -gt 0 ]]; then
  log "WARNING: schema(s) changed: ${changed[*]}"
  log "  Review: git -C $SCHEMA_DIR diff ."
  log "  Then run bin/make_local_schemas.sh and check whether the live tables"
  log "  need the same change (new or renamed columns make the loads fail)."
fi
if [[ ${#failed[@]} -gt 0 ]]; then
  log "ERROR: failed: ${failed[*]}"
  exit 1
fi
log "Done"
exit 0
