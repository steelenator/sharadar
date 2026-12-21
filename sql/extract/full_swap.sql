-- sql/extract/full_swap.sql
-- Last session of a full rebuild: check extract_daily_new, sync avoid, and
-- swap it in with one atomic RENAME.  A failed check keeps the old table.
SET @new_stocks_lu = '{{WM_STOCKS}}', @new_daily_lu = '{{WM_DAILY}}',
    @new_actions_date = '{{WM_ACTIONS}}';
{{CHECKS}}
{{FAIL_IF_BAD}}
{{SYNC_AVOID}}
SELECT CONCAT('rows: ', (SELECT COUNT(*) FROM extract_daily_new),
              ' in extract_daily_new, ',
              (SELECT COUNT(*) FROM stocks), ' in stocks');
DELIMITER //
BEGIN NOT ATOMIC
  IF EXISTS (SELECT 1 FROM information_schema.tables
             WHERE table_schema = DATABASE() AND table_name = 'extract_daily') THEN
    DROP TABLE IF EXISTS extract_daily_old, extract_tickermap_old;
    RENAME TABLE extract_daily TO extract_daily_old,
                 extract_daily_new TO extract_daily,
                 extract_tickermap TO extract_tickermap_old,
                 extract_tickermap_new TO extract_tickermap;
    DROP TABLE extract_daily_old, extract_tickermap_old;
  ELSE
    DROP TABLE IF EXISTS extract_tickermap;
    RENAME TABLE extract_daily_new TO extract_daily,
                 extract_tickermap_new TO extract_tickermap;
  END IF;
END//
DELIMITER ;
{{STATE}}
