# sharadar

Load Sharadar (Nasdaq Data Link) US equity data into MariaDB or MySQL,
keep it current with a daily incremental update, and maintain
`extract_daily`, one row per security (permaticker) and trading date
with split-adjusted and as-traded prices, the split factor, dividends,
valuation fields and delisting flags.

## Layout

- `bin/download_sharadar_bulk.sh`, `bin/load_sharadar_bulk.sh`: download
  and load the bulk "Full History" files for an initial build.
- `bin/download_sharadar_schemas.sh`, `bin/make_local_schemas.sh`:
  fetch Sharadar's table schemas and adapt them (keys, indexes,
  collations) into `schemas/local`.
- `bin/update-sharadar-daily` (R): the daily update. It pulls new and
  changed rows from the Sharadar API, upserts them, checks splits, and
  then updates the extract.
- `bin/update-sharadar-extract` (R): maintain `extract_daily` (`full`,
  `incremental`, `check`).
- `bin/reload_sharadar.sh`: runbook for a full rebuild from the bulk
  files. It prepares and trial-loads without touching the live
  database, then prints the destructive steps to run by hand.
- `lib/`: the R code; `sql/`: the SQL it runs; `schemas/`: table
  definitions (`upstream`, `local`, and `derived` for `extract_daily`
  and `avoid`); `tests/test-daily.R`: offline tests.

## Prerequisites

- MariaDB or MySQL, and the `mysql` client.
- R with the packages `robr` (published alongside this repo),
  `docopt`, `DBI` and `RMariaDB`.
- bash, `curl`, `perl`, `zip`/`unzip`, and `mail` for status mail.
- A Sharadar subscription and API key.

## Setup

1. Put the Sharadar API key in `~/.sharadar` (first non-comment line)
   and restrict it: `chmod 600 ~/.sharadar`.
2. Put the database credentials in `~/.my.cnf`, for example:

   ```ini
   [client]
   user = sharadar
   password = ...
   host = localhost
   ```

3. Download the bulk files and load them. The loader creates the
   `sharadar` database (`MYSQL_DB`) and any missing tables from
   `schemas/local`:

   ```sh
   bin/download_sharadar_bulk.sh
   bin/load_sharadar_bulk.sh
   bin/update-sharadar-extract full
   ```

4. Create the quarantine table: `mysql sharadar < schemas/derived/avoid.sql`.

### calendar.holiday

The daily update finds the previous NYSE trading day from a
`calendar.holiday` table (`sql/daily/prev_trading_day.sql`): market
holidays, one row per closed date, in a column named `Date`. The
database user needs `SELECT` on it. A minimal version:

```sql
CREATE DATABASE IF NOT EXISTS calendar;
CREATE TABLE IF NOT EXISTS calendar.holiday (
  Date DATE NOT NULL PRIMARY KEY
);
-- one row per NYSE full-day closure, e.g.
INSERT IGNORE INTO calendar.holiday VALUES ('2026-11-26'), ('2026-12-25');
```

## Daily update

`bin/update-sharadar-daily` is meant to run from cron before anything
reads the data; `etc/crontab` shows an example (06:15, Monday to
Saturday, assuming `~/bin` links to the repo's `bin`). Tables with a
`lastupdated` column are pulled incrementally; the others over a short
lookback. Because Sharadar re-sends a security's whole history after a
split, stocks and daily are pulled in year-long windows.

Status mail goes to `MAIL_TO` (default: the current user) on failures
and on conditions that need attention; set `MAIL_ON_SUCCESS=1` to also
get a summary when all is well. Run with `--help` for all options.

## Extract, split check and sharadar.avoid

`extract_daily` joins stocks, daily, actions and tickers into one table
that downstream jobs can read directly. After each update the extract
checks look for split problems, such as history that Sharadar has not
yet re-sent split-adjusted. A security that fails is quarantined in
`sharadar.avoid` (source `auto`) instead of blocking the extract, and
is cleared automatically once its data is fixed. Rows can be added by
hand (source `manual`) or marked `ignore`. Avoids that stay open for
`AVOID_MAX_DAYS` (default 7) are escalated by mail once.

## Tests

```sh
Rscript tests/test-daily.R
```

The tests are offline: no database, API or mail.

## License

MIT. See `LICENSE`. The data itself is Sharadar's and is not included;
its use is governed by your Sharadar subscription.
