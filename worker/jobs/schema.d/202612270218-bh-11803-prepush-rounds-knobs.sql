-- ── BH-11803: the knobs of the bounded pre-push fix rounds ───────────────────
-- Reader: bin/lib/prepush-rounds.sh (pprd_rounds, pprd_at_bound, pprd_budget_s),
-- through the jobs client setting-get. Each key also has a per-project form,
-- <key>.<project>, which wins over the global row when it exists.
-- prepush.fix_rounds is the number of same-session fix rounds on a red gate
-- (0..3, code fallback 1). prepush.at_bound says what happens when the gate is
-- still red at the bound: push (push and name the red check in a PR comment) or
-- block (code fallback, the behavior before BH-11803). prepush.time_budget_s is
-- the time the gate runs may add to a build (1..3600, code fallback 300); over
-- the budget is a NOTE line only.
-- D1 is SQLite. No table is created here, so no index or RLS applies.
-- INSERT OR IGNORE: a re-apply changes nothing and an operator's value stays.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('prepush.fix_rounds', '1', 'BH-11803: same-session fix rounds on a red pre-push gate, 0..3. Reader bin/lib/prepush-rounds.sh pprd_rounds; fallback 1; per project prepush.fix_rounds.<project>.', 'seed', '2026-12-15T17:15:00Z'),
  ('prepush.at_bound', 'push', 'BH-11803: push or block when the pre-push gate is still red at the round bound. Reader bin/lib/prepush-rounds.sh pprd_at_bound; fallback block; per project prepush.at_bound.<project>.', 'seed', '2026-12-15T17:15:00Z'),
  ('prepush.time_budget_s', '300', 'BH-11803: seconds the pre-push gate runs may add to a build, 1..3600 (over is a NOTE). Reader bin/lib/prepush-rounds.sh pprd_budget_s; fallback 300; per project prepush.time_budget_s.<project>.', 'seed', '2026-12-15T17:15:00Z');
