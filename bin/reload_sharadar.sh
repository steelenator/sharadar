#!/usr/bin/env bash
# reload_sharadar.sh
# Runbook for rebuilding the sharadar database from the bulk files with the
# schemas in schemas/local.  It never drops or changes the live database:
#
#   reload_sharadar.sh prepare   (default)
#     1. checks disk space,
#     2. downloads the bulk zips of the selected tables (TABLES, default
#        SHARADAR_DEFAULT_TABLES in bin/sharadar_lib.sh) into BULK_DIR
#        (default /tmp/sharadar_bulk),
#     3. downloads the upstream schemas and regenerates schemas/local,
#     4. trial-loads actions and tickers into TRIAL_DB (default
#        sharadar_trial), runs the checks below on it, then drops TRIAL_DB,
#     5. prints the commands for the destructive steps, to run by hand.
#
#   reload_sharadar.sh verify [DB]
#     Read-only checks on DB (default sharadar) after the reload: row
#     counts, tickers labels, extract checks, and spot checks of ARAY, NVDA,
#     KALA and CELH around their splits.
#
#   reload_sharadar.sh commands
#     Prints the commands of step 5 again.
#
# Environment variables (optional):
#   BULK_DIR       (default: /tmp/sharadar_bulk)
#   TRIAL_DB       (default: sharadar_trial)  must not exist yet
#   LIVE_DB        (default: sharadar)  read-only, compared with the trial
#   SKIP_DOWNLOAD  (default: 0)  1 reuses the zips already in BULK_DIR
#   SHARADAR_CRON_USER (default: sharadar)  account that owns the sharadar crontab
#   DOWNSTREAM_CRON_USER (default: empty)   optional account whose crontab runs jobs
#                                     that read the sharadar tables; when set, the
#                                     printed steps also pause and restore it

set -euo pipefail

# Follows symlinks.
here="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd -P)"
repo="$(cd "$here/.." && pwd -P)"
# shellcheck source-path=SCRIPTDIR source=sharadar_lib.sh
. "$here/sharadar_lib.sh"

BULK_DIR="${BULK_DIR:-/tmp/sharadar_bulk}"
TRIAL_DB="${TRIAL_DB:-sharadar_trial}"
LIVE_DB="${LIVE_DB:-sharadar}"   # only read, for the trial's row-count comparison
SKIP_DOWNLOAD="${SKIP_DOWNLOAD:-0}"
SHARADAR_CRON_USER="${SHARADAR_CRON_USER:-sharadar}"
DOWNSTREAM_CRON_USER="${DOWNSTREAM_CRON_USER:-}"
LOG_DIR="${LOG_DIR:-${HOME}/log}"
#
SPOT_TICKERS="'ARAY','NVDA','KALA','CELH'"
print_commands() {
  local ds_pause="" ds_resume="" owner_note=""

  if [[ -n "$DOWNSTREAM_CRON_USER" ]]; then
    owner_note="(lines marked \"as root\" change another account's crontab, so run
those from a root shell).  "
    ds_pause="#   as root: pause cron for jobs that read the sharadar tables.
crontab -u ${DOWNSTREAM_CRON_USER} -l \\
  > /root/crontab.${DOWNSTREAM_CRON_USER}.before-reload
sed 's/^\([^#[:space:]]\)/#RELOAD# \1/' \\
  /root/crontab.${DOWNSTREAM_CRON_USER}.before-reload |
  crontab -u ${DOWNSTREAM_CRON_USER} -
crontab -u ${DOWNSTREAM_CRON_USER} -l             # those lines now start with #RELOAD#
"
    ds_resume="#   as root:
crontab -u ${DOWNSTREAM_CRON_USER} /root/crontab.${DOWNSTREAM_CRON_USER}.before-reload
"
  fi

  cat <<CMDS
#
==========================================================================
Destructive steps: run these yourself, in order, as ${SHARADAR_CRON_USER}.
${owner_note}Only the default tables are loaded
(${TABLES:-$SHARADAR_DEFAULT_TABLES}); the load takes about 1 hour
(daily 29 min, stocks 33 min on 2026-11-17) plus fundamentals.
==========================================================================

# 0. Nothing running?
pgrep -fa 'update-sharadar|load_sharadar_bulk' || echo "nothing running"

# 1. Pause cron for sharadar (saves the current crontab first), and for any
#    downstream jobs that read the sharadar tables.
crontab -l > ~/crontab.before-reload
sed 's/^\([^#[:space:]]\)/#RELOAD# \1/' ~/crontab.before-reload | crontab -
crontab -l                                            # job line now starts with #RELOAD#
${ds_pause}
# 2. Drop and recreate the database.  -D information_schema: if ~/.my.cnf
#    names sharadar as the default database, a plain mysql call cannot
#    connect once it is gone (ERROR 1049).
mysql -D information_schema -e "DROP DATABASE sharadar; CREATE DATABASE sharadar
    DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"

# 3. Load the default tables (about 1 hour plus fundamentals; nohup keeps it
#    running if the ssh session drops), then build the extract.
mkdir -p ${LOG_DIR}
nohup env ${TABLES:+TABLES=\"$TABLES\" }BULK_DIR=${BULK_DIR} MYSQL_DB=sharadar \
  ${here}/load_sharadar_bulk.sh >> ${LOG_DIR}/reload.log 2>&1 &
#    Wait for "Done." (Ctrl-C stops only tail); errors: stop.
tail -f ${LOG_DIR}/reload.log
#    The extract build takes roughly 30-60 minutes (estimate, 2026-11-17).
MYSQL_DB=sharadar ${here}/update-sharadar-extract full 2>&1 | tee -a ${LOG_DIR}/reload.log

# 4. Catch up to today (pulls everything updated since the bulk files were
#    made, then updates the extract incrementally).
${TABLES:+TABLES=\"$TABLES\" }MYSQL_DB=sharadar \
  ${here}/update-sharadar-daily 2>&1 | tee -a ${LOG_DIR}/reload.log

# 5. Verify (read-only).
${here}/reload_sharadar.sh verify sharadar 2>&1 | tee -a ${LOG_DIR}/reload.log
#
# 6. Re-enable cron for sharadar and any downstream jobs paused in step 1.
crontab ~/crontab.before-reload
${ds_resume}
# 7. Afterwards: the zips in ${BULK_DIR} can go; ~/bulk_data holds the
#    previous full set.  Another table later (opt-in), e.g. insiders:
#      DEST=${BULK_DIR} TABLES=insiders ${here}/download_sharadar_bulk.sh
#      BULK_DIR=${BULK_DIR} ${here}/load_sharadar_bulk.sh insiders
#    and add it to TABLES in the crontab line so the daily update keeps it
#    current.
CMDS
}

verify() {
  local db="${1:-sharadar}"
  log "Read-only checks on $db"
  mysql -t "$db" <<SQL
SELECT 'row counts' AS '';
SELECT table_name, table_rows AS approx_rows,
       ROUND((data_length + index_length) / POW(1024, 3), 2) AS gb
FROM information_schema.tables WHERE table_schema = DATABASE()
ORDER BY data_length + index_length DESC;
SELECT 'tickers labels (expect only stocks, fundamentals, funds,'
       ' insiders, holdings)' AS '';
SELECT \`table\`, COUNT(*) AS n, MAX(lastupdated) AS max_lastupdated
FROM tickers GROUP BY 1;
SELECT 'latest data' AS '';
SELECT 'stocks' AS t, MAX(date) AS max_date, MAX(lastupdated) AS max_lastupdated
FROM stocks
UNION ALL SELECT 'daily', MAX(date), MAX(lastupdated) FROM daily
UNION ALL SELECT 'actions', MAX(date), NULL FROM actions;
SELECT 'stocks indexes (expect PRIMARY, stocks_date_idx,'
       ' stocks_lastupdated_idx only)' AS '';
SELECT DISTINCT index_name FROM information_schema.statistics
WHERE table_schema = DATABASE() AND table_name = 'stocks';
SELECT 'mixed-case tickers in tickers (expect 0 today; ascii_bin keeps them apart)' AS '';
SELECT COUNT(*) AS n FROM tickers WHERE ticker <> UPPER(ticker);
SQL
  if mysql -N -B "$db" -e "SELECT 1 FROM extract_daily LIMIT 1" >/dev/null 2>&1; then
    mysql -t "$db" <<SQL
SELECT 'extract_daily: duplicates per (date, permaticker) and unsnapped k' AS '';
SELECT (SELECT COUNT(*) FROM (SELECT 1 FROM extract_daily GROUP BY date, permaticker
                               HAVING COUNT(*) > 1) d) AS duplicates,
       (SELECT COUNT(*) FROM extract_daily) AS extract_rows,
       (SELECT COUNT(*) FROM stocks) AS stocks_rows,
       (SELECT COUNT(*) FROM extract_daily WHERE ksnapped = 0) AS unsnapped_rows;
SELECT 'spot checks: last two extract rows before and the first on each split' AS '';
SELECT a.ticker AS split_ticker, a.date AS split_date, a.value AS ratio,
       e.date, e.ticker, e.curticker, e.close, e.closeunadj,
       ROUND(e.k, 6) AS k, e.ksnapped, e.splitratio
FROM actions a
JOIN extract_daily e ON e.ticker = a.ticker
 AND e.date BETWEEN a.date - INTERVAL 4 DAY AND a.date
WHERE a.action = 'split' AND a.ticker IN ($SPOT_TICKERS)
ORDER BY a.ticker, a.date, e.date;
SELECT 'spot checks: first and last rows per security' AS '';
SELECT curticker, permaticker, MIN(date), MAX(date), COUNT(*) AS days,
       ROUND(MIN(k), 8) AS min_k, ROUND(MAX(k), 6) AS max_k, MAX(isdelisted) AS isdelisted
FROM extract_daily WHERE curticker IN ($SPOT_TICKERS) OR ticker IN ($SPOT_TICKERS)
GROUP BY curticker, permaticker;
SQL
    MYSQL_DB="$db" "$here/update_sharadar_extract.sh" check
  else
    log "  no extract_daily in $db yet"
  fi
}

prepare() {
  log "Reload preparation (nothing live is changed)"
#
  local datadir
  datadir=$(mysql -D information_schema -N -B -e "SELECT @@datadir")
  log "Disk: tickers, actions, daily, stocks and descriptions need about 25 GB,"
  log "      extract_daily about 14 GB, plus room for fundamentals (SF1, in the"
  log "      default list since 2026-12-01);"
  log "      a full rebuild needs about 13 GB more for staging plus a second copy"
  log "      of extract_daily until the swap; dropping sharadar frees about 55 GB;"
  log "      the zips need about 2 GB in $BULK_DIR plus room to unpack the largest"
  log "      CSV, about 5 GB:"
  df -h "$datadir" "$(dirname "$BULK_DIR")" >&2 || true
  mysql -D information_schema -t -e "SELECT table_schema,
    ROUND(SUM(data_length + index_length) / POW(1024, 3), 1) AS gb
               FROM information_schema.tables GROUP BY 1 ORDER BY 2 DESC;" >&2

  if [[ "$SKIP_DOWNLOAD" != 1 ]]; then
    log "Downloading bulk files into $BULK_DIR"
    DEST="$BULK_DIR" "$here/download_sharadar_bulk.sh"
  fi
  ls -l "$BULK_DIR"/*_full.zip >&2
  log "Downloading schemas"
  if ! "$here/download_sharadar_schemas.sh"; then
    log "ERROR: schema download failed"
    exit 1
  fi
  "$here/make_local_schemas.sh"
  changed=$(git -C "$repo" status --porcelain schemas/upstream schemas/local 2>/dev/null)
  if [[ -n "$changed" ]]; then
    log "WARNING: schemas differ from git; review before the reload:"
    git -C "$repo" status --short schemas >&2
  fi

  log "Trial load of actions and tickers into $TRIAL_DB"
  if [[ "$TRIAL_DB" == sharadar ]]; then
    log "ERROR: TRIAL_DB must not be sharadar"
    exit 1
  fi
  if [[ -n "$(mysql -D information_schema -N -B \
      -e "SHOW DATABASES LIKE '$TRIAL_DB'")" ]]; then
    log "ERROR: $TRIAL_DB already exists; drop it or set TRIAL_DB"
    exit 1
  fi
  rm -f "$BULK_DIR/.loaded_${TRIAL_DB}_"*
  if ! MYSQL_DB="$TRIAL_DB" BULK_DIR="$BULK_DIR" \
      "$here/load_sharadar_bulk.sh" actions tickers; then
    log "ERROR: trial load failed; $TRIAL_DB kept for inspection"
    exit 1
  fi
#
  mysql -t "$TRIAL_DB" <<SQL
SELECT 'trial vs live row counts' AS '';
SELECT 'actions' AS t, (SELECT COUNT(*) FROM actions) AS trial,
       (SELECT COUNT(*) FROM \`$LIVE_DB\`.actions) AS live
UNION ALL SELECT 'tickers', (SELECT COUNT(*) FROM tickers),
       (SELECT COUNT(*) FROM \`$LIVE_DB\`.tickers);
SELECT 'trial tickers labels (expect API names only)' AS '';
SELECT \`table\`, COUNT(*) FROM tickers GROUP BY 1;
SELECT 'trial NULLs where the old loader stored 0 / 0000-00-00' AS '';
SELECT SUM(lastupdated IS NULL) AS null_lastupdated, SUM(siccode IS NULL) AS null_siccode,
       SUM(firstpricedate IS NULL) AS null_firstpricedate FROM tickers;
SELECT 'trial column collations (code columns should be ascii_bin)' AS '';
SELECT table_name, column_name, column_type, collation_name
FROM information_schema.columns
WHERE table_schema = DATABASE() AND collation_name = 'ascii_bin' ORDER BY 1, 2;
SELECT 'trial spot check: splits' AS '';
SELECT date, ticker, value FROM actions
WHERE action = 'split' AND ticker IN ($SPOT_TICKERS) ORDER BY ticker, date;
SQL
  local bad
  bad=$(mysql -N -B "$TRIAL_DB" -e "SELECT COUNT(*) FROM tickers
    WHERE \`table\` NOT IN ('stocks','fundamentals','funds','insiders','holdings')")
  if [[ "$bad" -ne 0 ]]; then
    log "ERROR: $bad tickers rows with unmapped labels; $TRIAL_DB kept for inspection"
    exit 1
  fi
  mysql -D information_schema -e "DROP DATABASE \`$TRIAL_DB\`;"
  rm -f "$BULK_DIR/.loaded_${TRIAL_DB}_"*
  log "Trial load passed; $TRIAL_DB dropped"

  print_commands
}

case "${1:-prepare}" in
  prepare)  prepare ;;
  verify)   verify "${2:-sharadar}" ;;
  commands) print_commands ;;
  *) echo "usage: $0 [prepare|verify [DB]|commands]" >&2; exit 2 ;;
esac
