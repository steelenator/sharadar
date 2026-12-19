-- sql/daily/new_splits.sql
-- Splits dated after extract_daily's last date.
SELECT CONCAT(ticker, ' ', date, ' ', value)
FROM actions
WHERE action IN ('split','adrratiosplit')
  AND date > IFNULL((SELECT MAX(date) FROM extract_daily), '0000-00-00')
ORDER BY date, ticker;
