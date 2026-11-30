-- ── BH-10512 (rest of BH-9554, item 12): the custodian's return_todo rung ────
-- bin/custodian.sh tick reads the three rows below once per tick (setting_get):
-- the kill flag of the return_todo action (1 = on, 0 = skip; any other value
-- = 1), the retry window in minutes (1..43200, else 60) and the most returns
-- one tick may start (>= 1, else 20; over it one alert, the rest wait).
-- No table is created here, so no index or RLS applies.
-- INSERT OR IGNORE: an operator's row survives a re-apply.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('custody.kill.return_todo','1','BH-10512: 1 = the custodian (bin/custodian.sh) runs return_todo; 0 = it skips the action, records the skip in custody_actions and raises one alert. Any other value = 1 (the code fallback).','seed','2026-11-28T08:15:00Z'),
  ('custody.return_todo.retry_min','60','BH-10512: minutes before a failed or skipped return_todo is due again (whole number 1..43200; any other value = the code fallback 60).','seed','2026-11-28T08:15:00Z'),
  ('custody.return_todo.max_per_tick','20','BH-10512: return_todo actions one custodian tick may start; above it one alert custodian-return-cap and the rest wait for the next tick (whole number >= 1; any other value = the code fallback 20).','seed','2026-11-28T08:15:00Z');
