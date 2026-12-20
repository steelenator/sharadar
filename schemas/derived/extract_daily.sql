-- schemas/derived/extract_daily.sql
-- Not a Sharadar table: derived from stocks, daily, tickers and actions by
-- the extract update, one row per security (permaticker) and
-- trading date.  Written by hand; make_local_schemas.sh does not touch it.
--
-- Prices follow Sharadar's SEP conventions:
--   open/high/low/close/volume  split-adjusted (as in stocks)
--   closeadj                    split- and dividend-adjusted (as in stocks)
--   closeunadj                  as traded (as in stocks)
--   openunadj                   as traded: open * k
--   k                           as-traded price / split-adjusted price on this
--                               date: the product of every later split ratio in
--                               actions, used when it agrees with
--                               closeunadj/close within the tolerance (ksnapped = 1);
--                               otherwise closeunadj/close (ksnapped = 0)
--   splitratio                  split ratio taking effect on this date (actions)
--   divadj                      cash dividends per share with ex-date on this
--                               date, on the split-adjusted basis of close
--                               (Sharadar's actions values)
--   div                         the same dividends as traded: divadj * k
--   dollarvolume                close * volume (the same as traded)
-- Universe fields come from the tickers row of the ticker the price was
-- quoted under (current values, not point in time); marketcap, ev, ... from
-- daily.  islastday = 1 on a delisted security's last price date, and
-- delistaction lists the delisting/acquisition actions dated within 30 days
-- after it.

CREATE TABLE IF NOT EXISTS `extract_daily` (
  `date` DATE NOT NULL,
  `permaticker` BIGINT NOT NULL,
  `ticker` VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  `curticker` VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  `open` DOUBLE,
  `high` DOUBLE,
  `low` DOUBLE,
  `close` DOUBLE,
  `volume` DOUBLE,
  `closeadj` DOUBLE,
  `openunadj` DOUBLE,
  `closeunadj` DOUBLE,
  `k` DOUBLE,
  `ksnapped` TINYINT NOT NULL,
  `splitratio` DOUBLE,
  `divadj` DOUBLE,
  `div` DOUBLE,
  `dollarvolume` DOUBLE,
  `marketcap` DOUBLE,
  `ev` DOUBLE,
  `evebit` DOUBLE,
  `evebitda` DOUBLE,
  `pb` DOUBLE,
  `pe` DOUBLE,
  `ps` DOUBLE,
  `exchange` VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin,
  `category` VARCHAR(255),
  `currency` VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin,
  `sector` VARCHAR(255),
  `industry` VARCHAR(255),
  `scalemarketcap` VARCHAR(255),
  `isdelisted` VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin,
  `islastday` TINYINT NOT NULL,
  `delistaction` VARCHAR(255) CHARACTER SET ascii COLLATE ascii_bin,
  `lastupdated` DATE,
  PRIMARY KEY (`date`, `permaticker`),
  KEY `extract_daily_permaticker_date_idx` (`permaticker`, `date`),
  KEY `extract_daily_ticker_date_idx` (`ticker`, `date`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
-- 
-- Ticker intervals: which permaticker a stocks row (ticker, date) belongs
-- to.  Rebuilt on every run from tickers rows with `table` = 'stocks'.
CREATE TABLE IF NOT EXISTS `extract_tickermap` (
  `ticker` VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  `d0` DATE NOT NULL,
  `d1` DATE NOT NULL,
  `permaticker` BIGINT NOT NULL,
  `curticker` VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  `isdelisted` VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin,
  `lastpricedate` DATE,
  `exchange` VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin,
  `category` VARCHAR(255),
  `currency` VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin,
  `sector` VARCHAR(255),
  `industry` VARCHAR(255),
  `scalemarketcap` VARCHAR(255),
  PRIMARY KEY (`ticker`, `d0`),
  KEY `extract_tickermap_permaticker_idx` (`permaticker`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- Watermarks of the last successful run.
CREATE TABLE IF NOT EXISTS `extract_state` (
  `name` VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  `value` VARCHAR(64) NOT NULL,
  `updated` DATETIME NOT NULL,
  PRIMARY KEY (`name`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
