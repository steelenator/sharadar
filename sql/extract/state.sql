-- sql/extract/state.sql
REPLACE INTO extract_state (name, value, updated) VALUES
  ('stocks_lastupdated', @new_stocks_lu, NOW()),
  ('daily_lastupdated',  @new_daily_lu,  NOW()),
  ('actions_date',       @new_actions_date, NOW()),
  ('last_mode',          '{{MODE}}', NOW());
