-- ── BH-11665: a soft env miss of the builder gate opens the PR ─────────────
-- Read by bin/lib/prepr-verify.sh pv_block (pv_knob_on soft_cnr_to_ci) through
-- setting_get. A per-project row run_build.verify.soft_cnr_to_ci.<project> is
-- read first. 1 = on (the default; a row that cannot be read is on too): a
-- suite record whose last line is `HARNESS_EXIT: could-not-run: <ENV>[, ...]
-- (suite rc N)` (bin/lib/suite-preflight.sh sp_build_post: the build box lacks
-- an env var such as DATABASE_URL that repo CI has) gets no clean-state retry
-- and no gate-only retry: the PR opens with a could-not-run section and repo
-- CI runs the suite. 0, off, false or no = the BH-9434 / BH-11583 path as
-- before (retry, then CAPPED stage=gate on a pool machine, else BUILD_DEFERRED).
-- ROLLBACK: UPDATE settings SET value='0' WHERE key='run_build.verify.soft_cnr_to_ci';
-- D1 is SQLite, not Supabase: RLS does not apply. No new table, so no new
-- index and no retention rule. INSERT OR IGNORE seeds only, so a re-apply keeps
-- an operator's value.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('run_build.verify.soft_cnr_to_ci','1','BH-11665: 1 = a builder gate that could not run only because the box lacks an env var (could-not-run: DATABASE_URL (suite rc N)) opens the PR and repo CI runs the suite, after 1 run; 0 = retry, then the gate-only retry or BUILD_DEFERRED as before. Per project: run_build.verify.soft_cnr_to_ci.<project>','seed','2026-12-11T01:39:00Z');
