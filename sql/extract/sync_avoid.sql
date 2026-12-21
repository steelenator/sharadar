-- sql/extract/sync_avoid.sql
-- Quarantine check_splits failures into avoid and auto-clear active auto
-- unadjusted_split entries that now pass.  Run only after fail_if_bad
-- passes (and inside the incremental transaction).  IGNORE_AVOID is
-- empty or the SPLIT_CHECK_IGNORE filter built by lib/extract.R.
SELECT CONCAT('avoid cleared: ', a.ticker, ' (', a.reason, ' ', IFNULL(a.event_date, ''),
              ', since ', a.from_date, ')')
FROM avoid a
LEFT JOIN check_splits cs
  ON cs.permaticker = a.permaticker AND cs.splitdate = a.event_date
WHERE a.source = 'auto'
  AND a.reason = 'unadjusted_split'
  AND a.until_date IS NULL
  AND cs.permaticker IS NULL
  {{IGNORE_AVOID}}
ORDER BY a.ticker, a.event_date;

UPDATE avoid a
LEFT JOIN check_splits cs
  ON cs.permaticker = a.permaticker AND cs.splitdate = a.event_date
SET a.until_date = CURDATE(),
    a.resolved_at = NOW()
WHERE a.source = 'auto'
  AND a.reason = 'unadjusted_split'
  AND a.until_date IS NULL
  AND cs.permaticker IS NULL
  {{IGNORE_AVOID}};

UPDATE avoid a
JOIN check_splits cs
  ON cs.permaticker = a.permaticker AND cs.splitdate = a.event_date
SET a.ticker = cs.ticker,
    a.last_seen_at = NOW(),
    a.note = LEFT(CONCAT('split ', cs.ratio, ' on ', cs.splitdate, ': ', cs.badrows,
                         ' of ', cs.rows_before,
                         ' earlier rows unadjusted (', cs.badrecent, ' in last 30d) ',
                         cs.firstbad, '..', cs.lastbad), 512)
WHERE a.source = 'auto'
  AND a.reason = 'unadjusted_split'
  AND a.until_date IS NULL;

SELECT CONCAT('avoid added: ', cs.ticker, ' (unadjusted_split ', cs.splitdate, ')')
FROM check_splits cs
WHERE NOT EXISTS (
  SELECT 1 FROM avoid a
  WHERE a.permaticker = cs.permaticker
    AND a.reason = 'unadjusted_split'
    AND a.event_date = cs.splitdate
    AND a.until_date IS NULL
)
ORDER BY cs.ticker, cs.splitdate;
-- 
INSERT INTO avoid (permaticker, ticker, reason, event_date, from_date, until_date, source,
                   added_at, last_seen_at, note)
SELECT cs.permaticker, cs.ticker, 'unadjusted_split', cs.splitdate, CURDATE(), NULL,
       'auto',
       NOW(), NOW(),
       LEFT(CONCAT('split ', cs.ratio, ' on ', cs.splitdate, ': ', cs.badrows,
                   ' of ', cs.rows_before,
                   ' earlier rows unadjusted (', cs.badrecent, ' in last 30d) ',
                   cs.firstbad, '..', cs.lastbad), 512)
FROM check_splits cs
WHERE NOT EXISTS (
  SELECT 1 FROM avoid a
  WHERE a.permaticker = cs.permaticker
    AND a.reason = 'unadjusted_split'
    AND a.event_date = cs.splitdate
    AND a.until_date IS NULL
);
