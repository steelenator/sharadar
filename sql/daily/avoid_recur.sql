-- sql/daily/avoid_recur.sql
-- A previously cleared auto entry coming back today (same permaticker or
-- ticker, reason, and event_date).
SELECT a.ticker, a.reason, IFNULL(a.event_date, '-'), a.from_date, MAX(old.until_date)
FROM avoid a
JOIN avoid old
  ON old.id <> a.id
 AND old.source = 'auto' AND a.source = 'auto'
 AND old.reason = a.reason
 AND old.event_date <=> a.event_date
 AND old.until_date IS NOT NULL
 AND ((old.permaticker IS NOT NULL AND old.permaticker = a.permaticker)
      OR (old.permaticker IS NULL AND old.ticker = a.ticker))
WHERE a.until_date IS NULL AND a.from_date = CURDATE()
GROUP BY a.ticker, a.reason, a.event_date, a.from_date
ORDER BY a.ticker;
