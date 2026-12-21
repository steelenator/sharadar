-- sql/extract/select_rows.sql
-- The extract_daily rows for one mode.  FROM must bind s (stocks) and
-- m (map); EXTRA (", expr") is appended to the select list.  K,
-- SNAPPED, LASTDAY and DELIST_ACTIONS come from lib/extract.R.
SELECT s.date, m.permaticker, s.ticker, m.curticker,
  s.open, s.high, s.low, s.close, s.volume, s.closeadj,
  s.open * {{K}}, s.closeunadj, {{K}}, IF({{SNAPPED}}, 1, 0), sr.value, dv.divadj,
  dv.divadj * {{K}},
  s.close * s.volume,
  d.marketcap, d.ev, d.evebit, d.evebitda, d.pb, d.pe, d.ps,
  m.exchange, m.category, m.currency, m.sector, m.industry, m.scalemarketcap,
  m.isdelisted,
  IF({{LASTDAY}}, 1, 0),
  CASE WHEN {{LASTDAY}} THEN
    (SELECT LEFT(GROUP_CONCAT(DISTINCT a.action ORDER BY a.action), 255)
     FROM actions a
     WHERE a.ticker = s.ticker AND a.date BETWEEN s.date AND s.date + INTERVAL 30 DAY
       AND a.action IN ({{DELIST_ACTIONS}}))
  END,
  s.lastupdated{{EXTRA}}
{{FROM}}
LEFT JOIN extract_splits sp
  ON sp.permaticker = m.permaticker AND s.date >= sp.d0 AND s.date < sp.d1
LEFT JOIN extract_splitdays sr ON sr.permaticker = m.permaticker AND sr.date = s.date
LEFT JOIN extract_divs dv ON dv.ticker = s.ticker AND dv.date = s.date
LEFT JOIN daily d ON d.ticker = s.ticker AND d.date = s.date
{{WHERE}}
