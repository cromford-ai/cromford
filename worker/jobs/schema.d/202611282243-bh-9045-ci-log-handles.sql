-- ── BH-9045 (C0): CI repair rounds read a verified log summary + a file handle ─
-- Reader: bin/blocked-resolver.d/bh-9045-ci-log-handle.sh (cilh_*), called from
-- the ci-red block of br_fix_round in bin/blocked-resolver.sh. With the knob
-- on, one no-tools call on route ci.log-reader reads the failed-job logs; the
-- harness checks each quoted value against the logs (grep -F) and gives the
-- fix round the summary + the log file paths. Any failure gives today's raw
-- excerpt.
--   ci_log_handles.enabled            exactly 1 = on, for every project with no
--                            project row. Seeded 0. Code fallback 0.
--   ci_log_handles.<project>.enabled  NOT seeded. When the row reads, it decides
--                            for that project (exactly 1 = on). The pilot is
--                            ci_log_handles.cromford.enabled = 1, set by an operator.
--   ci_log_handles.summary_max_bytes  200..20000; code fallback 2000.
--   ci_log_handles.file_max_bytes     the last bytes of each log kept as a file, 20000..50000000; fallback 2000000.
--   ci_log_handles.reader_input_bytes log bytes in the cheap prompt (split over the runs), 4000..400000; fallback 60000.
--   ci_log_handles.call_budget_usd    the budget of one cheap call, > 0 and <= 1; fallback 0.05.
--   ci_log_handles.call_timeout_s     30..600; fallback 120.
-- D1 is SQLite, not Supabase: RLS does not apply. No new table, so no index and
-- no retention rule. INSERT OR IGNORE seeds only: a re-apply through
-- bin/harness-sync.sh keeps an operator's value.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('ci_log_handles.enabled','0','BH-9045: 1 = a ci-red fix round gets a cheap-model summary of the failed-job logs (each quote checked against the log) plus the log file paths, instead of the raw tail. A ci_log_handles.<project>.enabled row wins for its project. Any other value is off (code fallback 0)','seed','2026-11-28T19:16:00Z'),
  ('ci_log_handles.summary_max_bytes','2000','BH-9045: a verified summary longer than this is rejected and the round gets the raw excerpt (200..20000; code fallback 2000)','seed','2026-11-28T19:16:00Z'),
  ('ci_log_handles.file_max_bytes','2000000','BH-9045: the last this-many bytes of each failed-job log are kept as a file in the round worktree git dir (20000..50000000; code fallback 2000000)','seed','2026-11-28T19:16:00Z'),
  ('ci_log_handles.reader_input_bytes','60000','BH-9045: at most this many log bytes go into the cheap log-reader prompt, split evenly over the failed runs (4000..400000; code fallback 60000)','seed','2026-11-28T19:16:00Z'),
  ('ci_log_handles.call_budget_usd','0.05','BH-9045: the budget of one ci-log-reader call, USD (> 0, <= 1; code fallback 0.05)','seed','2026-11-28T19:16:00Z'),
  ('ci_log_handles.call_timeout_s','120','BH-9045: the timeout of one ci-log-reader call, seconds (30..600; code fallback 120)','seed','2026-11-28T19:16:00Z');
-- ci.log-reader: the cheap call's route (AGENT_CALL_ROLE). A copy of
-- review.trivial rung 0 on the claude runner (a Haiku-class model), so no model
-- literal enters. The NOT EXISTS guards keep an operator's edit or delete.
INSERT OR IGNORE INTO model_routes (scope, project, role, position, model, runner, updated_by, updated_at)
  SELECT 'hub', NULL, 'ci.log-reader', 0, m.model, m.runner, 'seed', '2026-11-28T19:16:00Z'
  FROM model_routes m
  WHERE m.project IS NULL AND m.role = 'review.trivial' AND m.position = 0 AND m.runner = 'claude'
    AND NOT EXISTS (SELECT 1 FROM model_routes x WHERE x.project IS NULL AND x.role = 'ci.log-reader')
    AND NOT EXISTS (SELECT 1 FROM model_route_changes c WHERE c.project IS NULL AND c.role = 'ci.log-reader');
-- stage.ci-log-reader: the BH-2536 rule (every agent-call stage has a rung-0
-- stage route). The same copy; the call walks ci.log-reader, this row names the stage.
INSERT OR IGNORE INTO model_routes (scope, project, role, position, model, runner, updated_by, updated_at)
  SELECT 'hub', NULL, 'stage.ci-log-reader', 0, m.model, m.runner, 'seed', '2026-11-28T19:16:00Z'
  FROM model_routes m
  WHERE m.project IS NULL AND m.role = 'review.trivial' AND m.position = 0 AND m.runner = 'claude'
    AND NOT EXISTS (SELECT 1 FROM model_routes x WHERE x.project IS NULL AND x.role = 'stage.ci-log-reader')
    AND NOT EXISTS (SELECT 1 FROM model_route_changes c WHERE c.project IS NULL AND c.role = 'stage.ci-log-reader');
