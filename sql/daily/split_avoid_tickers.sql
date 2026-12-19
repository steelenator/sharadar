-- sql/daily/split_avoid_tickers.sql
-- Tickers quarantined for an unadjusted split (re-pulled every run).
SELECT DISTINCT ticker FROM avoid
WHERE until_date IS NULL AND source = 'auto' AND reason = 'unadjusted_split';
