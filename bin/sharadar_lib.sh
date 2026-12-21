# sharadar_lib.sh
# shellcheck shell=bash
# Shared helpers for the sharadar scripts.  Source it, don't run it:
#   . "$(dirname "${BASH_SOURCE[0]}")/sharadar_lib.sh"
# Connection details come from ~/.my.cnf (the mysql client reads it).

# Strict mode: a value that does not fit its column (too long, not ASCII
# in an ascii column, not a number in a DOUBLE column) is an error, not a
# silent truncation.  LOAD DATA LOCAL still turns those errors into
# warnings (the server cannot stop the client sending the file), so every
# load below also checks @@warning_count and rolls back if it is not 0.
SHARADAR_SQL_MODE="STRICT_ALL_TABLES,NO_ZERO_DATE,NO_ZERO_IN_DATE"
SHARADAR_SQL_MODE="$SHARADAR_SQL_MODE,ERROR_FOR_DIVISION_BY_ZERO,NO_ENGINE_SUBSTITUTION"

# Bulk files label tickers rows with the old table codes; the v1.0 API
# uses table names.  Both loaders store the API names, so one security
# has one tickers row per table.  Verified against the live tickers table
# on 2026-11-17: the API sent 'stocks', 'fundamentals', 'funds' and
# 'insiders' for SEP, SF1, SFP and SF2 tickers (same permatickers).  SF3B
# (the 13F tables) has not come through the API yet; 'holdings' is a
# guess.
SHARADAR_TABLE_CODE_SQL="CASE @table
    WHEN 'SEP'  THEN 'stocks'
    WHEN 'SF1'  THEN 'fundamentals'
    WHEN 'SF2'  THEN 'insiders'
    WHEN 'SF3B' THEN 'holdings'
    WHEN 'SFP'  THEN 'funds'
    ELSE @table END"
# shellcheck disable=SC2034  # read by the daily update
SHARADAR_TABLE_NAMES="stocks fundamentals insiders holdings funds"

# Every Sharadar table this repo knows (schemas/upstream has them all).
SHARADAR_ALL_TABLES="descriptions tickers fundamentals daily actions events sp500 stocks"
SHARADAR_ALL_TABLES="$SHARADAR_ALL_TABLES funds metrics"
SHARADAR_ALL_TABLES="$SHARADAR_ALL_TABLES insiders holdings holdings_ticker"
SHARADAR_ALL_TABLES="$SHARADAR_ALL_TABLES holdings_investor"

# The tables that are downloaded, created, loaded and updated by default:
# the ones the extract and downstream jobs read (descriptions is tiny and documents
# the columns), plus fundamentals (SF1).  Any other table is opt-in:
# TABLES="... insiders" (a space-separated list that replaces this one).
SHARADAR_DEFAULT_TABLES="tickers actions daily stocks descriptions fundamentals"

# selected_tables: prints ${TABLES:-$SHARADAR_DEFAULT_TABLES}, one per line;
# returns 1 (after logging) if a name is not a Sharadar table.
selected_tables() {
  local t bad=0
  for t in ${TABLES:-$SHARADAR_DEFAULT_TABLES}; do
    if [[ " $SHARADAR_ALL_TABLES " != *" $t "* ]]; then
      log "ERROR: unknown table '$t' in TABLES (known: $SHARADAR_ALL_TABLES)"
      bad=1
    fi
  done
  [[ $bad -eq 0 ]] || return 1
  for t in ${TABLES:-$SHARADAR_DEFAULT_TABLES}; do
    printf '%s\n' "$t"
  done
}

log() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')" "$*" >&2; }
#
# Columns of a table, comma separated, in table order.
table_columns() {
  local table="$1"
  mysql -N -B "$MYSQL_DB" -e "
    SELECT GROUP_CONCAT(COLUMN_NAME ORDER BY ORDINAL_POSITION SEPARATOR ',')
    FROM INFORMATION_SCHEMA.COLUMNS
    WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = '$table';"
}

# CSV header must equal the table's column list.
check_columns() {
  local table="$1" csv="$2"
  local header dbcols
  header=$(head -1 "$csv" | tr -d '\r' | tr '[:upper:]' '[:lower:]')
  dbcols=$(table_columns "$table" | tr '[:upper:]' '[:lower:]')
  if [[ -z "$dbcols" ]]; then
    log "  $table: table does not exist in $MYSQL_DB"
    return 1
  fi
  if [[ "$header" != "$dbcols" ]]; then
    log "  $table: CSV columns do not match table"
    log "    csv: $header"
    log "    db:  $dbcols"
    return 1
  fi
  return 0
}

# Column list and SET clause for LOAD DATA: every field goes through a
# user variable; empty fields become NULL in numeric and date columns
# (sql_mode='' used to store 0 and 0000-00-00), and tickers.`table` is
# mapped from bulk codes to API names.
load_columns_clause() {
  local table="$1"
  mysql -N -B "$MYSQL_DB" -e "
    SELECT CONCAT(
      '(', GROUP_CONCAT(CONCAT('@', COLUMN_NAME)
                        ORDER BY ORDINAL_POSITION SEPARATOR ', '), ')',
      ' SET ',
      GROUP_CONCAT(
        CONCAT('\`', COLUMN_NAME, '\` = ',
          CASE
            WHEN TABLE_NAME = 'tickers' AND COLUMN_NAME = 'table'
              THEN '@@TABLE_CODE_SQL@@'
            WHEN DATA_TYPE IN ('char', 'varchar', 'text', 'mediumtext', 'longtext',
                               'tinytext')
              THEN CONCAT('@', COLUMN_NAME)
            ELSE CONCAT('NULLIF(@', COLUMN_NAME, ', '''')')
          END)
        ORDER BY ORDINAL_POSITION SEPARATOR ', '))
    FROM INFORMATION_SCHEMA.COLUMNS
    WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = '$table';" \
  | { code_sql=$(printf '%s' "$SHARADAR_TABLE_CODE_SQL" | tr '\n' ' ' |
      sed 's/[&/\]/\\&/g')
    sed "s/@@TABLE_CODE_SQL@@/$code_sql/"; }
}
#
# SQL that aborts the session (and so rolls back an open transaction)
# when the previous statements left warnings.  Expects @warnings set.
abort_on_warnings_sql() {
  local what="$1"
  cat <<EOF
SHOW WARNINGS LIMIT 20;
DELIMITER //
BEGIN NOT ATOMIC
  IF @warnings > 0 THEN
    SIGNAL SQLSTATE '45000'
      SET MESSAGE_TEXT = '$what: load produced warnings (see above); rolled back';
  END IF;
END//
DELIMITER ;
EOF
}
