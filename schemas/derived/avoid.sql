-- schemas/derived/avoid.sql
-- Migration: create sharadar.avoid for routine quarantine of securities
-- with upstream Sharadar data-quality issues (e.g. unadjusted splits)
-- plus optional manual entries.  Downstream jobs can exclude any non-ignored
-- row whose [from_date, until_date) interval covers the trade date.

CREATE TABLE IF NOT EXISTS `avoid` (
  `id` BIGINT NOT NULL AUTO_INCREMENT,
  `permaticker` BIGINT NULL,
  `ticker` VARCHAR(32) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  `reason` VARCHAR(64) CHARACTER SET ascii COLLATE ascii_bin NOT NULL,
  `event_date` DATE NULL,
  `from_date` DATE NOT NULL,
  `until_date` DATE NULL,
  `source` ENUM('auto', 'manual', 'ignore') NOT NULL DEFAULT 'auto',
  `added_at` DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
  `last_seen_at` DATETIME NULL,
  `resolved_at` DATETIME NULL,
  `note` VARCHAR(512) NULL,
  PRIMARY KEY (`id`),
  KEY `avoid_active_idx` (`until_date`, `from_date`),
  KEY `avoid_permaticker_idx` (`permaticker`, `until_date`),
  KEY `avoid_ticker_idx` (`ticker`, `until_date`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- One-time seed, run once after CREATE TABLE.  The daily extract does not
-- apply this (it only runs the CREATE).  LICN's 2026-11-20 1-for-100 split
-- already has adjusted open/close; only closeunadj is 3-decimal and misses
-- K_TOL=0.02 (e.g. 0.015/1.55 = 0.009677 vs 0.01).  Benign rounding, not
-- missing split-adjusted history.
-- INSERT INTO avoid (permaticker, ticker, reason, event_date, from_date, until_date,
--                    source, added_at, last_seen_at, resolved_at, note)
-- VALUES (639468, 'LICN', 'unadjusted_split', '2026-11-20', CURDATE(), CURDATE(),
--         'ignore', NOW(), NOW(), NOW(),
--   'LICN 2026-11-20 1-for-100 split: open/close already adjusted; closeunadj is
--   3-decimal
--   and misses K_TOL=0.02 (e.g. 0.015/1.55 = 0.009677 vs 0.01). Benign rounding, not
--   missing split-adjusted history.');
