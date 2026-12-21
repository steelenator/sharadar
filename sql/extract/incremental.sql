-- sql/extract/incremental.sql
-- One session: rebuild only what changed since the last run (see
-- lib/extract.R), in one transaction that a failed check rolls back.
{{WATERMARKS}}
SELECT value INTO @stocks_lu  FROM extract_state WHERE name = 'stocks_lastupdated';
SELECT value INTO @daily_lu   FROM extract_state WHERE name = 'daily_lastupdated';
SELECT value INTO @actions_dt FROM extract_state WHERE name = 'actions_date';
{{PREPARE}}

-- Permatickers whose whole history is rebuilt.
CREATE OR REPLACE TABLE extract_dirtyperm (
  permaticker BIGINT NOT NULL PRIMARY KEY) ENGINE=InnoDB;
-- Any changed map piece dirties the old and the new owner.
CREATE OR REPLACE TABLE extract_mapdiff ENGINE=InnoDB AS
SELECT n.permaticker AS newperm, o.permaticker AS oldperm
FROM extract_tickermap_new n
LEFT JOIN extract_tickermap o ON o.ticker = n.ticker AND o.d0 = n.d0
WHERE o.ticker IS NULL
   OR NOT (o.permaticker <=> n.permaticker AND o.d1 <=> n.d1 AND
           o.curticker <=> n.curticker
           AND o.isdelisted <=> n.isdelisted
           AND (n.isdelisted <> 'Y' OR o.lastpricedate <=> n.lastpricedate)
           AND o.exchange <=> n.exchange AND o.category <=> n.category
           AND o.currency <=> n.currency AND o.sector <=> n.sector
           AND o.industry <=> n.industry AND o.scalemarketcap <=> n.scalemarketcap)
UNION ALL
SELECT NULL, o.permaticker FROM extract_tickermap o
LEFT JOIN extract_tickermap_new n ON n.ticker = o.ticker AND n.d0 = o.d0
WHERE n.ticker IS NULL;
INSERT IGNORE INTO extract_dirtyperm
SELECT newperm FROM extract_mapdiff WHERE newperm IS NOT NULL;
INSERT IGNORE INTO extract_dirtyperm
SELECT oldperm FROM extract_mapdiff WHERE oldperm IS NOT NULL;
DROP TABLE extract_mapdiff;
INSERT IGNORE INTO extract_dirtyperm
SELECT DISTINCT m.permaticker FROM actions a
JOIN extract_tickermap_new m ON m.ticker = a.ticker
WHERE a.date >= @actions_dt - INTERVAL {{LOOKBACK}} DAY
  AND a.action IN ({{REBUILD_ACTIONS}});
-- Always rebuild currently quarantined auto permatickers in full so any
-- re-sent history (even > LOOKBACK days after the split) is picked up.
INSERT IGNORE INTO extract_dirtyperm
SELECT DISTINCT permaticker FROM avoid
WHERE until_date IS NULL AND permaticker IS NOT NULL AND source = 'auto';

-- Single rows to rebuild.
CREATE OR REPLACE TABLE extract_dirty (
  permaticker BIGINT NOT NULL, date DATE NOT NULL,
  PRIMARY KEY (permaticker, date)) ENGINE=InnoDB;
INSERT IGNORE INTO extract_dirty
SELECT m.permaticker, s.date FROM stocks s
JOIN extract_tickermap_new m ON m.ticker = s.ticker AND s.date BETWEEN m.d0 AND m.d1
WHERE s.lastupdated >= @stocks_lu - INTERVAL 1 DAY;
INSERT IGNORE INTO extract_dirty
SELECT m.permaticker, d.date FROM daily d
JOIN extract_tickermap_new m ON m.ticker = d.ticker AND d.date BETWEEN m.d0 AND m.d1
WHERE d.lastupdated >= @daily_lu - INTERVAL 1 DAY;
INSERT IGNORE INTO extract_dirty
SELECT m.permaticker, a.date FROM actions a
JOIN extract_tickermap_new m ON m.ticker = a.ticker AND a.date BETWEEN m.d0 AND m.d1
WHERE a.action = 'dividend' AND a.date >= @actions_dt - INTERVAL {{LOOKBACK}} DAY;
DELETE k FROM extract_dirty k JOIN extract_dirtyperm p ON p.permaticker = k.permaticker;

SELECT CONCAT('rebuilding ', (SELECT COUNT(*) FROM extract_dirtyperm),
              ' permatickers in full and ',
              (SELECT COUNT(*) FROM extract_dirty), ' other rows');
-- 
START TRANSACTION;
DELETE e FROM extract_daily e JOIN extract_dirtyperm p ON p.permaticker = e.permaticker;
DELETE e FROM extract_daily e JOIN extract_dirty k
  ON k.permaticker = e.permaticker AND k.date = e.date;
INSERT INTO extract_daily ({{COLS}})
{{SELECT_DIRTYPERM}}
{{ON_DUP}};
INSERT INTO extract_daily ({{COLS}})
{{SELECT_DIRTY}}
{{ON_DUP}};
{{CHECKS}}
{{FAIL_IF_BAD}}
{{SYNC_AVOID}}
COMMIT;
DROP TABLE IF EXISTS extract_tickermap_old;
RENAME TABLE extract_tickermap TO extract_tickermap_old,
             extract_tickermap_new TO extract_tickermap;
DROP TABLE extract_tickermap_old;
{{STATE}}
DROP TABLE extract_dirty, extract_dirtyperm;
