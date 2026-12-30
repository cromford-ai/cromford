-- ── BH-12034: two lanes go back to the hub; the rc 66 alert knobs ───────────
-- Settings rows only: no table, no index. One statement per row
-- (bin/harness-sync.sh applies the file statement by statement, BH-1000).
--
-- pr-url-reconcile and review-rescue were set to fly on 2026-10-17 with no
-- snapshot publisher, so every run ended rc 66 before the lane started. Neither
-- can run from a snapshot today (docs/notes/2026-12-29-BH-12034-lane-publisher-list.md).
-- Each upsert moves ONLY a fly row older than this fragment: the schema is
-- applied again on every sync, and a later operator fly must stay. The live
-- actor is a box name, so an actor guard would match nothing. It stays
-- INSERT OR IGNORE (tests/schema-additive.bh-1000-test.sh), the
-- 202611280237-bh-9557 precedent.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('lane_placement.pr-url-reconcile','hub','BH-12034: back on the hub; see lane_placement.pr-url-reconcile.hub_only','seed','2026-12-29T10:45:00Z')
  ON CONFLICT(key) DO UPDATE SET value = excluded.value, note = excluded.note, actor = excluded.actor, updated_at = excluded.updated_at
  WHERE settings.value = 'fly' AND settings.updated_at < '2026-12-29T10:45:00Z';
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('lane_placement.review-rescue','hub','BH-12034: back on the hub; see lane_placement.review-rescue.hub_only','seed','2026-12-29T10:45:00Z')
  ON CONFLICT(key) DO UPDATE SET value = excluded.value, note = excluded.note, actor = excluded.actor, updated_at = excluded.updated_at
  WHERE settings.value = 'fly' AND settings.updated_at < '2026-12-29T10:45:00Z';
-- Read by lp_decide (bin/lib/lane-placement.sh) and bin/lane-move.sh g2: the
-- lane stays on the hub whatever its placement row says.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('lane_placement.pr-url-reconcile.hub_only','appends its alerts to the local logs/ALERTS.log, which no write-back carries, while the alerted marker is carried: the hub would never page','BH-12034: one-line reason this lane stays on the hub','seed','2026-12-29T10:45:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('lane_placement.review-rescue.hub_only','needs the clone in /root/repos/<p> and the hub build-key lock; without the clone a pushed branch reads as no branch and the build is retired','BH-12034: one-line reason this lane stays on the hub','seed','2026-12-29T10:45:00Z');
-- Read by POST /api/lane-runs/wait-tick (worker/jobs/src/routes/lane-runs-metrics.js).
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('lane_run.input_fail_runs','20','BH-12034: a lane alerts when its last N finished Fly runs all ended rc 66 (1..200); the code default is 20','seed','2026-12-29T10:45:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('lane_run.input_fail_window_s','7200','BH-12034: seconds; the newest of those runs must be younger, else the alert resolves (600..86400); the code default is 7200','seed','2026-12-29T10:45:00Z');
