-- sql/extract/watermarks.sql
SET @new_stocks_lu    = (SELECT MAX(lastupdated) FROM stocks);
SET @new_daily_lu     = (SELECT MAX(lastupdated) FROM daily);
SET @new_actions_date = (SELECT MAX(date) FROM actions WHERE date <= CURDATE());
