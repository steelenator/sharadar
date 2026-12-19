-- sql/daily/avoid_active.sql
-- Active (not ignored) avoid entries, oldest first.
SELECT ticker, reason, IFNULL(event_date, '-'), from_date,
       DATEDIFF(CURDATE(), from_date), source, IFNULL(NULLIF(note, ''), '-')
FROM avoid
WHERE until_date IS NULL AND source <> 'ignore'
ORDER BY from_date, ticker, id;
