-- sql/daily/avoid_cleared.sql
-- Auto entries cleared today.
SELECT ticker, reason, IFNULL(event_date, '-'), from_date, until_date
FROM avoid
WHERE until_date = CURDATE() AND source = 'auto'
ORDER BY ticker, id;
