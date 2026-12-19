-- sql/daily/late_bars_count.sql
-- stocks rows on MAX (MAX(stocks.date)) not yet in extract_daily.
SELECT COUNT(*) FROM stocks s
LEFT JOIN extract_daily e ON e.ticker = s.ticker AND e.date = s.date
WHERE s.date = '{{MAX}}' AND e.date IS NULL;
