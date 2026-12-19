-- sql/daily/late_bars_list.sql
SELECT GROUP_CONCAT(s.ticker ORDER BY s.ticker SEPARATOR ' ')
FROM stocks s
LEFT JOIN extract_daily e ON e.ticker = s.ticker AND e.date = s.date
WHERE s.date = '{{MAX}}' AND e.date IS NULL;
