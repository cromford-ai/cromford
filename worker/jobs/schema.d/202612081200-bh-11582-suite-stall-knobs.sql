-- ── BH-11582: the builder suite runs while it makes progress ─────────────────
-- Read by bin/lib/suite-progress.sh (sgp_int) from HARNESS_SUITE_RUN and
-- HARNESS_IMPACT_GATE_RUN (bin/lib/rb/gates.sh) through setting_get. A
-- per-project row run_build.verify.<name>.<project> is read first. Each code
-- fallback names its row here. These rows replace the fixed `timeout 1500`
-- around the suite run and the impact gate. No row sets a total limit.
--   suite_stall_s      1..86400, fallback 600. The run is stopped when it shows
--                      no progress for this many seconds. Progress is a new
--                      result line (a completed test file, a TAP result, an
--                      `impact-gate: done` line) or CPU work (the next row).
--   suite_stall_cpu_s  0..86400, fallback 60. CPU seconds that the run's
--                      process tree must use inside the last suite_stall_s
--                      seconds to count as progress (a sliding window). A
--                      reporter that prints only failed files (project-6-os:
--                      vitest --reporter=agent) prints nothing while a green
--                      suite runs. WHY 60: with the 600 s window it is 10% of
--                      one core. A working test run uses a full core or more;
--                      an idle event loop with timers, GC or a waiting tsc or
--                      esbuild service stays far under 10%. 0 = CPU work is
--                      not counted: only result lines are progress.
--   suite_stall_cpu_only_s  0..86400, fallback 1800. CPU work is weak
--                      evidence: a test in an endless synchronous loop uses CPU,
--                      prints nothing, and the runner's per-test timeout cannot
--                      fire. CPU work keeps a run alive only while the time
--                      since the last real progress (a result line, or a line
--                      in the side file HARNESS_SUITE_PROGRESS_FILE; the run's
--                      start is the first) is under this value. Not a total
--                      limit: a run that keeps completing test files has none.
--                      0 = CPU work never counts.
--   suite_stall_cpu_only_s.project-6-os  7200, INTERIM: `npm test --workspaces`
--                      in project-6-os writes no side-file line yet and its
--                      green suite is silent. Remove the row when it does.
-- A value out of range or not a number is the fallback.
-- ROLLBACK: there is no switch back to a total limit. To stop a silent run
-- sooner: UPDATE settings SET value='<seconds>' WHERE key='run_build.verify.suite_stall_s';
-- D1 is SQLite, not Supabase: RLS does not apply. No new table, so no new
-- index and no retention rule. INSERT OR IGNORE seeds only, so a re-apply keeps
-- an operator's value.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('run_build.verify.suite_stall_s','600','BH-11582: seconds with no progress (no new result line, no CPU work) after which the builder suite or the impact gate is stopped could-not-run (1..86400). There is no total limit. Per project: run_build.verify.suite_stall_s.<project>','seed','2026-12-08T12:00:00Z'),
  ('run_build.verify.suite_stall_cpu_s','60','BH-11582: CPU seconds that the suite''s process tree must use inside the last suite_stall_s seconds to count as progress (0..86400; 0 = only result lines count). 60 per 600 s is 10% of one core: a working test run is far over it, an idle event loop is far under it. Per project: run_build.verify.suite_stall_cpu_s.<project>','seed','2026-12-08T12:00:00Z'),
  ('run_build.verify.suite_stall_cpu_only_s','1800','BH-11582: the longest time that CPU work alone keeps the builder suite alive, in seconds since the last real progress (a result line or a line in HARNESS_SUITE_PROGRESS_FILE; 0..86400; 0 = CPU work never counts). Not a total limit. Per project: run_build.verify.suite_stall_cpu_only_s.<project>','seed','2026-12-08T12:00:00Z'),
  ('run_build.verify.suite_stall_cpu_only_s.project-6-os','7200','BH-11582: interim until project-6-os writes HARNESS_SUITE_PROGRESS_FILE for its whole suite; remove then. Its green suite prints nothing, so only CPU work shows that it runs.','seed','2026-12-08T12:00:00Z');
