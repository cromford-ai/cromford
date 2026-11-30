-- ── BH-10702: the post-merge-sweeps lane's knobs ────────────────────────────
-- No table is created here, so no index or RLS applies.
-- lane.post-merge-sweeps.post_merge_sweeps_{builds,closeout,stale_review}: one
--   kill flag per sweep kind (1 = on, 0 = off). Reader: bin/post-merge-sweeps.sh
--   pms_flag (fallback 1; any value other than 0 or 1 reads as 1).
-- lane.post-merge-sweeps.post_merge_sweeps_timeout_s: the wall-clock limit of
--   one sweep in seconds. Reader: bin/post-merge-sweeps.sh (fallback 900;
--   3 serial sweeps x 900 s stay inside the 1-hour cadence).
-- INSERT OR IGNORE: an operator's row survives a re-apply.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('lane.post-merge-sweeps.post_merge_sweeps_builds','1','BH-10702: 1 = the hourly post-merge-sweeps lane runs bin/builds-merged-sweep.sh --apply; 0 = off. Reader: bin/post-merge-sweeps.sh (fallback 1).','seed','2026-11-28T14:45:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('lane.post-merge-sweeps.post_merge_sweeps_closeout','1','BH-10702: 1 = the hourly post-merge-sweeps lane runs bin/merged-build-closeout.sh --apply (it retries a failed ticket close); 0 = off. Reader: bin/post-merge-sweeps.sh (fallback 1).','seed','2026-11-28T14:45:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('lane.post-merge-sweeps.post_merge_sweeps_stale_review','1','BH-10702: 1 = the hourly post-merge-sweeps lane runs bin/lead-stale-review-sweep.sh over each fleet repo; 0 = off. Reader: bin/post-merge-sweeps.sh (fallback 1).','seed','2026-11-28T14:45:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('lane.post-merge-sweeps.post_merge_sweeps_timeout_s','900','BH-10702: seconds one sweep of the post-merge-sweeps lane may run before timeout stops it (rc 124, one alert). Reader: bin/post-merge-sweeps.sh (fallback 900; valid 60..3300).','seed','2026-11-28T14:45:00Z');
