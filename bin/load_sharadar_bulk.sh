#!/usr/bin/env bash
# load_sharadar_bulk.sh
# Loads the selected tables' *_full.zip from BULK_DIR into MYSQL_DB.
# Selected = the arguments, else TABLES, else SHARADAR_DEFAULT_TABLES in
# bin/sharadar_lib.sh (tickers actions daily stocks descriptions fundamentals); other
# zips in BULK_DIR are ignored.
# Creates missing tables from schemas/local (see bin/make_local_schemas.sh).
# Processes zips smallest-first.
# Refuses to touch tables that already contain data (no truncate or overwrite).
# Loads in strict mode inside one transaction per table and rolls the table
# back if MariaDB reports any warning (truncated, non-ASCII or malformed
# value, duplicate key).
# Maps tickers.`table` from the bulk codes (SEP, SF1, ...) to the API names
# (stocks, fundamentals, ...) so bulk and daily rows share one label.
# Skips tables whose marker is newer than the zip (previous successful load).
# Compares CSV header to live table columns before loading.
# Logs the number of rows loaded and compares it to the CSV line count.
# Connection details are taken from ~/.my.cnf.
#
# Usage:
#   ./load_sharadar_bulk.sh [table ...]      # default: $TABLES or the default list
#
# Environment variables (optional):
#   MYSQL_DB   (default: sharadar)    created if it does not exist
#   TABLES     (default: SHARADAR_DEFAULT_TABLES) used when no arguments
#   BULK_DIR   (default: ~/bulk_data)
#   UNZIP_DIR  (default: BULK_DIR)    where each CSV is unpacked, one at a time
#   SCHEMA_DIR (default: schemas/local next to this script's bin/)

set -euo pipefail

here="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd -P)"  # follows symlinks
# shellcheck source-path=SCRIPTDIR source=sharadar_lib.sh
. "$here/sharadar_lib.sh"

BULK_DIR="${BULK_DIR:-${HOME}/bulk_data}"
UNZIP_DIR="${UNZIP_DIR:-$BULK_DIR}"
MYSQL_DB="${MYSQL_DB:-sharadar}"
SCHEMA_DIR="${SCHEMA_DIR:-$(cd "$here/.." && pwd -P)/schemas/local}"

if [[ $# -gt 0 ]]; then
  # shellcheck disable=SC2034  # read by selected_tables in sharadar_lib.sh
  TABLES="$*"
fi
selected=" $(selected_tables | tr '\n' ' ')" || exit 1
for t in $selected; do
  [[ -f "$BULK_DIR/${t}_full.zip" ]] || { log "ERROR: $BULK_DIR/${t}_full.zip not found"; exit 1; }
done

if [[ ! -d "$BULK_DIR" ]]; then
  log "ERROR: $BULK_DIR does not exist"
  exit 1
fi
if [[ ! -d "$SCHEMA_DIR" ]]; then
  log "ERROR: $SCHEMA_DIR does not exist (run bin/make_local_schemas.sh)"
  exit 1
fi

mysql -D information_schema -e "CREATE DATABASE IF NOT EXISTS \`$MYSQL_DB\`
                                 DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"

tmpdir=$(mktemp -d "${UNZIP_DIR%/}/load_sharadar_bulk.XXXXXX")
trap 'rm -rf "$tmpdir"' EXIT

log "Loading bulk data from $BULK_DIR into $MYSQL_DB:$selected"

# Process zips smallest first
mapfile -t zips < <(find "$BULK_DIR" -maxdepth 1 -name '*_full.zip' -printf '%s\t%p\n' |
                    sort -n | cut -f2-)
#
failed=0
for zip in "${zips[@]}"; do
  [[ -f "$zip" ]] || continue
  table=$(basename "$zip" _full.zip)
  if [[ "$selected " != *" $table "* ]]; then
    continue
  fi
  # Markers are per database, so a trial load into a scratch database
  # does not mark the real one as loaded.
  marker="$BULK_DIR/.loaded_${MYSQL_DB}_${table}"

  # Skip if marker exists and is newer than the zip
  if [[ -f "$marker" && "$marker" -nt "$zip" ]]; then
    log "  $table: already loaded (skipping)"
    continue
  fi

  log "  $table ($(du -h "$zip" | cut -f1))"

  schema="$SCHEMA_DIR/${table}.sql"
  if [[ ! -f "$schema" ]]; then
    log "    ERROR: no local schema $schema"
    failed=1
    continue
  fi
  mysql "$MYSQL_DB" < "$schema"

  # Extract the single CSV inside the zip
  csv=$(unzip -Z1 "$zip" | head -1)
  unzip -qo "$zip" "$csv" -d "$tmpdir"
  csvpath="$tmpdir/$csv"

  if [[ ! -f "$csvpath" ]]; then
    log "    ERROR: no CSV found in $zip"
    failed=1
    continue
  fi

  if ! check_columns "$table" "$csvpath"; then
    rm -f "$csvpath"
    failed=1
    continue
  fi

  # Refuse to touch tables that already contain data
  rowcount=$(mysql -N -B "$MYSQL_DB" -e "SELECT COUNT(*) FROM \`$table\`;")
  if [[ "$rowcount" -gt 0 ]]; then
    log "    refused: table already contains $rowcount rows"
    rm -f "$csvpath"
    failed=1
    continue
  fi

  csvrows=$(( $(wc -l < "$csvpath") - 1 ))
  clause=$(load_columns_clause "$table")
#
  # One transaction: a warning rolls the whole table back.
  if ! out=$(mysql --local-infile=1 -N -B "$MYSQL_DB" 2>&1 <<EOF
SET SESSION sql_mode = '$SHARADAR_SQL_MODE';
SET SESSION unique_checks = 0;
SET SESSION foreign_key_checks = 0;
START TRANSACTION;
LOAD DATA LOCAL INFILE '$csvpath'
INTO TABLE \`$table\`
CHARACTER SET utf8mb4
FIELDS TERMINATED BY ','
OPTIONALLY ENCLOSED BY '"'
ESCAPED BY ''
LINES TERMINATED BY '\n'
IGNORE 1 LINES
$clause;
SET @rows = ROW_COUNT(), @warnings = @@warning_count;
$(abort_on_warnings_sql "$table")
COMMIT;
SET SESSION unique_checks = 1;
SET SESSION foreign_key_checks = 1;
SELECT @rows;
EOF
  ); then
    log "    ERROR: load failed, $table rolled back:"
    printf '%s\n' "$out" | sed 's/^/      /' >&2
    rm -f "$csvpath"
    failed=1
    continue
  fi

  rows=$(printf '%s\n' "$out" | tail -1)
  if [[ "$rows" != "$csvrows" ]]; then
    log "    WARNING: loaded $rows rows but the CSV has $csvrows data lines (quoted newlines?)"
  fi

  if [[ "$table" == tickers ]]; then
    labels=$(mysql -N -B "$MYSQL_DB" -e "SELECT GROUP_CONCAT(CONCAT(\`table\`, '=', n)
                                              SEPARATOR ' ')
                                         FROM (SELECT \`table\`, COUNT(*) n
                                               FROM tickers GROUP BY \`table\`) x;")
    log "    tickers labels: $labels"
  fi

  # Mark success
  touch "$marker"
  log "    loaded $rows rows"
  rm -f "$csvpath"
done

if [[ $failed -ne 0 ]]; then
  log "Done, with errors."
  exit 1
fi
log "Done."
