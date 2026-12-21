-- sql/daily/load_columns_clause.sql
-- Column list and SET clause for LOAD DATA into TABLE: every field goes
-- through a user variable; empty fields become NULL in numeric and date
-- columns, and tickers.`table` is mapped from bulk codes to API names
-- (lib/daily.R replaces @@TABLE_CODE_SQL@@ with SHARADAR_TABLE_CODE_SQL).
SELECT CONCAT(
  '(', GROUP_CONCAT(CONCAT('@', COLUMN_NAME)
                    ORDER BY ORDINAL_POSITION SEPARATOR ', '), ')',
  ' SET ',
  GROUP_CONCAT(
    CONCAT('`', COLUMN_NAME, '` = ',
      CASE
        WHEN TABLE_NAME = 'tickers' AND COLUMN_NAME = 'table' THEN '@@TABLE_CODE_SQL@@'
        WHEN DATA_TYPE IN ('char', 'varchar', 'text', 'mediumtext', 'longtext',
                           'tinytext')
          THEN CONCAT('@', COLUMN_NAME)
        ELSE CONCAT('NULLIF(@', COLUMN_NAME, ', '''')')
      END)
    ORDER BY ORDINAL_POSITION SEPARATOR ', '))
FROM INFORMATION_SCHEMA.COLUMNS
WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = '{{TABLE}}';
