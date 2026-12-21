-- sql/extract/checks.sql
-- Sets @bad and prints details.  Run inside the session that may roll back.
-- TABLE is extract_daily or extract_daily_new; IGNORE is empty or
-- the SPLIT_CHECK_IGNORE filter built by lib/extract.R.
SET @maxdate = (SELECT MAX(date) FROM stocks);
SET @bad = 0;

-- 1. Map intervals must not overlap.
SELECT COUNT(*) INTO @overlaps FROM (
  SELECT d0, LAG(d1) OVER (PARTITION BY ticker ORDER BY d0, d1) AS prevd1
  FROM extract_tickermap_new WHERE d1 >= d0) x
WHERE d0 <= prevd1;
SELECT CONCAT('check map overlaps: ', @overlaps);
SET @bad = @bad + @overlaps;

-- 2. Splits without re-sent history: any unadjusted row in the 30 days
-- before the split, or more than SPLIT_UNSNAPPED_MAX_PCT percent of the
-- whole pre-split history unadjusted (isolated old quirks are tolerated).
-- Also re-checks any split still open in avoid even past CHECK_DAYS.
-- Up to SPLIT_QUARANTINE_MAX failures are quarantined in avoid instead of
-- failing the run.
CREATE OR REPLACE TEMPORARY TABLE check_splits AS
SELECT sd.permaticker, MAX(e.curticker) AS ticker, sd.date AS splitdate,
       sd.value AS ratio,
       COUNT(*) AS rows_before,
       SUM(e.ksnapped = 0) AS badrows,
       SUM(e.ksnapped = 0 AND e.date >= sd.date - INTERVAL 30 DAY) AS badrecent,
       MIN(IF(e.ksnapped = 0, e.date, NULL)) AS firstbad,
       MAX(IF(e.ksnapped = 0, e.date, NULL)) AS lastbad
FROM extract_splitdays sd
JOIN `{{TABLE}}` e ON e.permaticker = sd.permaticker AND e.date < sd.date
WHERE (
    sd.date BETWEEN @maxdate - INTERVAL {{CHECK_DAYS}} DAY AND @maxdate
    OR EXISTS (
      SELECT 1 FROM avoid a
      WHERE a.permaticker = sd.permaticker
        AND a.event_date = sd.date
        AND a.reason = 'unadjusted_split'
        AND a.source = 'auto'
        AND a.until_date IS NULL
    )
  )
  AND NOT EXISTS (
    SELECT 1 FROM avoid ig
    WHERE ig.permaticker = sd.permaticker
      AND ig.event_date = sd.date
      AND ig.reason = 'unadjusted_split'
      AND ig.source = 'ignore'
  )
  {{IGNORE}}
GROUP BY sd.permaticker, sd.date, sd.value
HAVING badrecent > 0 OR badrows * 100 > rows_before * {{SPLIT_UNSNAPPED_MAX_PCT}};
SET @split_problems = (SELECT COUNT(*) FROM check_splits);
SELECT CONCAT('check splits without re-sent history: ', @split_problems);
SELECT CONCAT('  ', ticker, ' split ', ratio, ' on ', splitdate, ': ', badrows,
              ' of ', rows_before,
              ' earlier rows unadjusted (', badrecent, ' in the last 30 days) ',
              firstbad, '..', lastbad)
FROM check_splits
ORDER BY ticker, splitdate;
SET @bad = @bad + IF(@split_problems > {{SPLIT_QUARANTINE_MAX}}, @split_problems, 0);
-- 
-- 3. Latest date coverage.
SELECT COUNT(*) INTO @stockrows FROM stocks WHERE date = @maxdate;
SELECT COUNT(*) INTO @unmapped FROM stocks s
WHERE s.date = @maxdate
  AND NOT EXISTS (SELECT 1 FROM extract_tickermap_new m
                  WHERE m.ticker = s.ticker AND s.date BETWEEN m.d0 AND m.d1);
SELECT COUNT(*) INTO @extractrows FROM `{{TABLE}}` WHERE date = @maxdate;
SELECT CONCAT('check coverage on ', @maxdate, ': ', @stockrows, ' stocks rows, ',
              @extractrows, ' extract rows, ', @unmapped, ' without a tickers row');
SET @expected = IFNULL(@stockrows, 0) - IFNULL(@unmapped, 0);
SET @shortfall = IF(IFNULL(@extractrows, 0) < @expected,
                    @expected - IFNULL(@extractrows, 0), 0);
SELECT CONCAT('  shortfall: ', @shortfall, ' mapped stocks missing from extract')
  FROM DUAL WHERE @shortfall > 0;
SET @bad = @bad + IF(@unmapped > @stockrows * {{UNMAPPED_MAX_PCT}} / 100, 1, 0);
SET @bad = @bad + IF(@shortfall > 0, 1, 0);
SELECT CONCAT('  unmapped: ', GROUP_CONCAT(ticker ORDER BY ticker SEPARATOR ' ')) FROM (
  SELECT s.ticker FROM stocks s WHERE s.date = @maxdate
    AND NOT EXISTS (SELECT 1 FROM extract_tickermap_new m
                    WHERE m.ticker = s.ticker AND s.date BETWEEN m.d0 AND m.d1)
  LIMIT 50) u HAVING COUNT(*) > 0;

-- 4. Warning only: recent rows whose closeunadj/close matched no split product.
SELECT COUNT(*), GROUP_CONCAT(DISTINCT ticker ORDER BY ticker SEPARATOR ' ')
  INTO @unsnapped, @unsnapped_tickers
FROM `{{TABLE}}` WHERE date > @maxdate - INTERVAL {{CHECK_DAYS}} DAY AND ksnapped = 0;
SELECT CONCAT('warning: ', @unsnapped, ' rows in the last {{CHECK_DAYS}} days ',
              'with k matching no split (kept raw): ',
              LEFT(@unsnapped_tickers, 300)) FROM DUAL WHERE @unsnapped > 0;
