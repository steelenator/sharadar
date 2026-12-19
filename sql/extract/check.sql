-- sql/extract/check.sql
-- check mode: run the checks against extract_daily only.
{{PREPARE}}
{{CHECKS}}
DROP TABLE extract_tickermap_new;
{{FAIL_IF_BAD}}
