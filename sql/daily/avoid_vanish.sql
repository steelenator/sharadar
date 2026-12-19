-- sql/daily/avoid_vanish.sql
-- An active avoid whose permaticker (or ticker, if no permaticker) has
-- no stocks row on the latest stocks date.
SELECT a.ticker, IFNULL(CAST(a.permaticker AS CHAR), '-'), a.reason, a.from_date
FROM avoid a
WHERE a.until_date IS NULL AND a.source <> 'ignore'
  AND NOT EXISTS (
    SELECT 1 FROM stocks s
    WHERE s.date = (SELECT MAX(date) FROM stocks)
      AND (
        (a.permaticker IS NOT NULL AND s.ticker IN (
           SELECT t.ticker FROM tickers t
           WHERE t.permaticker = a.permaticker AND t.`table` = 'stocks'
        ))
        OR (a.permaticker IS NULL AND s.ticker = a.ticker)
      )
  )
ORDER BY a.ticker, a.id;
