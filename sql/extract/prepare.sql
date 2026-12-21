-- sql/extract/prepare.sql
-- Helper tables, rebuilt on every extract run (all small).

-- Ticker intervals: which permaticker owns a stocks row (ticker, date).
-- A fresh bulk load has one tickers row per ticker, but incremental loads
-- add rows when a ticker changes hands (NORD, SUPN, LEDRU...).  Each
-- candidate tickers row covers its security's price dates: firstpricedate
-- to lastpricedate if delisted, else to 2099.  Each ticker's calendar is cut
-- at every candidate's boundaries, and each piece goes to the most recently
-- updated candidate that covers it (or, if none does, the most recently
-- updated candidate).  curticker is the ticker of the permaticker's most
-- recently updated row.
CREATE OR REPLACE TABLE extract_cand ENGINE=InnoDB AS
SELECT ticker, permaticker,
  COALESCE(firstpricedate, DATE '1900-01-01') AS a,
  IF(isdelisted = 'Y', COALESCE(lastpricedate, DATE '2099-12-31'),
     DATE '2099-12-31') AS b,
  lastupdated, isdelisted, lastpricedate, exchange, category, currency, sector, industry,
  scalemarketcap,
  FIRST_VALUE(ticker) OVER (PARTITION BY permaticker
    ORDER BY lastupdated DESC, COALESCE(lastpricedate, DATE '2099-12-31') DESC,
    ticker) AS curticker
FROM tickers WHERE `table` = 'stocks';
ALTER TABLE extract_cand ADD KEY (ticker);

CREATE OR REPLACE TABLE extract_segs ENGINE=InnoDB AS
SELECT ticker, p AS d0,
  COALESCE(LEAD(p) OVER (PARTITION BY ticker ORDER BY p) - INTERVAL 1 DAY,
           DATE '2099-12-31') AS d1
FROM (
  SELECT ticker, DATE '1900-01-01' AS p FROM extract_cand
  UNION SELECT ticker, a FROM extract_cand
  UNION SELECT ticker, b + INTERVAL 1 DAY FROM extract_cand WHERE b < DATE '2099-12-31'
) pts;

CREATE OR REPLACE TABLE extract_tickermap_new LIKE extract_tickermap;
INSERT INTO extract_tickermap_new
  (ticker, d0, d1, permaticker, curticker, isdelisted, lastpricedate,
   exchange, category, currency, sector, industry, scalemarketcap)
SELECT ticker, d0, d1, permaticker, curticker, isdelisted, lastpricedate,
   exchange, category, currency, sector, industry, scalemarketcap
FROM (
  SELECT g.ticker, g.d0, g.d1, c.permaticker, c.curticker, c.isdelisted, c.lastpricedate,
    c.exchange, c.category, c.currency, c.sector, c.industry, c.scalemarketcap,
    ROW_NUMBER() OVER (PARTITION BY g.ticker, g.d0
      ORDER BY (g.d0 BETWEEN c.a AND c.b) DESC, c.lastupdated DESC,
        c.permaticker DESC) AS rn
  FROM extract_segs g JOIN extract_cand c ON c.ticker = g.ticker
) w
WHERE rn = 1;
DROP TABLE extract_cand, extract_segs;

-- Split days per permaticker (actions are keyed by ticker).  After a ticker
-- change Sharadar may list the same split under the old and the new ticker;
-- it is one split, so take one ratio per permaticker and date.
CREATE OR REPLACE TABLE extract_splitdays (
  permaticker BIGINT NOT NULL, date DATE NOT NULL, value DOUBLE NOT NULL,
  PRIMARY KEY (permaticker, date)) ENGINE=InnoDB;
INSERT INTO extract_splitdays
SELECT m.permaticker, a.date, MAX(a.value)
FROM actions a
JOIN extract_tickermap_new m ON m.ticker = a.ticker AND a.date BETWEEN m.d0 AND m.d1
WHERE a.action = 'split' AND a.value > 0
  -- An announced split is not in the prices until its date has a price.
  AND a.date <= (SELECT MAX(date) FROM stocks)
GROUP BY m.permaticker, a.date;
-- 
-- Split factor segments: rows dated in [d0, d1) have k = the product of
-- the ratios of every split on or after d1.  Rows after a permaticker's
-- last split match no segment (k = 1).
CREATE OR REPLACE TABLE extract_splits (
  permaticker BIGINT NOT NULL, d0 DATE NOT NULL, d1 DATE NOT NULL, k DOUBLE NOT NULL,
  PRIMARY KEY (permaticker, d0)) ENGINE=InnoDB;
INSERT INTO extract_splits
SELECT permaticker,
  COALESCE(LAG(date) OVER (PARTITION BY permaticker ORDER BY date), '1900-01-01'),
  date,
  EXP(SUM(LN(value)) OVER (PARTITION BY permaticker ORDER BY date DESC
                           ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW))
FROM extract_splitdays;

-- Cash dividends by ticker and ex-date (split-adjusted, as in actions).
CREATE OR REPLACE TABLE extract_divs (
  ticker VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  date DATE NOT NULL, divadj DOUBLE,
  PRIMARY KEY (ticker, date)) ENGINE=InnoDB;
INSERT INTO extract_divs
SELECT ticker, date, SUM(value) FROM actions
WHERE action = 'dividend' AND value IS NOT NULL
GROUP BY ticker, date;
