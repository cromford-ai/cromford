-- ── BH-9434: no PR on an unverified head; its stops are settings rows ────────
-- Read by bin/lib/prepr-verify.sh (pv_knob_on, pv_int) from the
-- `pre-pr verify (BH-9434)`, `rebase verify` and `self-check stop (BH-9434)`
-- spans of bin/lib/rb/pr.sh through setting_get. A per-project row
-- run_build.verify.<name>.<project> is read first. Each code fallback names its
-- row here.
-- The three stops (1 = on, the default; 0, off, false or no = off; a row that
-- cannot be read, or any other value, is on):
--   stop_on_red                 the builder gate is red on the head about to be
--                               pushed: fix rounds, then REVIEW_BLOCKED
--                               prepr-verify (exit 6), no PR.
--   stop_on_could_not_run       the builder gate or the rebase typecheck could
--                               not run: a retry on a clean state, then
--                               BUILD_DEFERRED prepr-verify (exit 3), 1 alert.
--   stop_on_self_check_refusal  bin/pr-self-check.sh still refuses in the open
--                               phase: REVIEW_BLOCKED pr-self-check (exit 6).
-- The limits (a value out of range or not a number is the fallback):
--   fix_rounds     0..3,     fallback 1
--   fix_timeout_s  60..7200, fallback 1800
--   cnr_retries    0..3,     fallback 1
-- ROLLBACK: UPDATE settings SET value='0' WHERE key='run_build.verify.<stop>';
-- D1 is SQLite, not Supabase: RLS does not apply. No new table, so no new
-- index and no retention rule. INSERT OR IGNORE seeds only, so a re-apply keeps
-- an operator's value.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('run_build.verify.stop_on_red','1','BH-9434: 1 = a builder gate red before the PR gets fix rounds, then REVIEW_BLOCKED prepr-verify, no PR; 0 = the PR opens as before. Per project: run_build.verify.stop_on_red.<project>','seed','2026-11-28T19:18:00Z'),
  ('run_build.verify.stop_on_could_not_run','1','BH-9434: 1 = a builder gate or rebase typecheck that could not run is retried on a clean state, then BUILD_DEFERRED prepr-verify with 1 BOX FAULT alert, no PR; 0 = the PR opens as before','seed','2026-11-28T19:18:00Z'),
  ('run_build.verify.stop_on_self_check_refusal','1','BH-9434: 1 = a pr self-check still refused in the open phase ends the build REVIEW_BLOCKED pr-self-check, no PR; 0 = the PR opens with the findings, as before','seed','2026-11-28T19:18:00Z'),
  ('run_build.verify.fix_rounds','1','BH-9434: fix rounds on the build box for a builder gate red before the PR (0..3)','seed','2026-11-28T19:18:00Z'),
  ('run_build.verify.fix_timeout_s','1800','BH-9434: timeout in seconds of one pre-PR verify fix round (60..7200)','seed','2026-11-28T19:18:00Z'),
  ('run_build.verify.cnr_retries','1','BH-9434: retries on a clean state of a builder gate or rebase typecheck that could not run (0..3)','seed','2026-11-28T19:18:00Z');
