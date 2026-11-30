-- ── BH-10421: lane starts (event or timer) ──────────────────────────────────
-- One row per lane start that the lane gate let run. source is event (the
-- wake loop or the pool wake poll started it) or timer (a cron tick claimed
-- it). project is the gate's project, '-' for a fleet lane. missed: NULL =
-- unknown (the lane has no lane-wake gate); for a timer start 1 = the
-- lane-wake gate found a webhook row past its watermark that no event start
-- used, else 0; an event start is never 1. started_at is the worker clock.
-- Writer: POST /api/lane-starts (src/routes/lane-starts.js), called by
-- bin/lib/lane-starts.sh ls_record from bin/lib/lane-gate.sh.
-- Reader: GET /api/lane-starts/report (bin/lane-starts-report.sh, the console
-- LANE STARTS panel on /p/<project>).
-- The index for each query:
--   the project report  WHERE project=? AND started_at>=? AND started_at<?
--                       GROUP BY project, lane, source       idx_lane_starts_proj_at (covering)
--   the fleet report    WHERE started_at>=? AND started_at<?  idx_lane_starts_at (covering)
--   the retention read  WHERE started_at<? ORDER BY started_at idx_lane_starts_at (covering)
-- Proof: worker/jobs/test/lane-starts.bh-10421.test.js L9, EXPLAIN QUERY PLAN
-- on 20,000 seeded rows, with and without ANALYZE:
--   project report  SEARCH lane_starts USING COVERING INDEX idx_lane_starts_proj_at (project=? AND started_at>? AND started_at<?)
--   fleet report    SEARCH lane_starts USING COVERING INDEX idx_lane_starts_at (started_at>? AND started_at<?)
--                   (the SQL says INDEXED BY idx_lane_starts_at: with ANALYZE stats
--                   the planner otherwise picks a skip-scan of idx_lane_starts_proj_at)
--   retention ids   SEARCH lane_starts USING COVERING INDEX idx_lane_starts_at (started_at<?)
-- Both reports add USE TEMP B-TREE FOR GROUP BY (one day of rows). No SCAN
-- lane_starts on any of the three.
-- Rows: about 10,000 a day (the lanes of the knob LANE_STARTS_LANES plus the
-- catalog/lane-wakes.d lanes), about 140,000 at steady state, bounded by
-- retention.lane_starts.days (14, src/routes/retention.d/bh-10421-lane-starts.js).
-- The rows are counts, with no money and no history value after the report
-- day, so they are deleted, not archived.
-- D1 (SQLite), not Supabase: no RLS applies.
CREATE TABLE IF NOT EXISTS lane_starts (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  project TEXT NOT NULL,
  lane TEXT NOT NULL,
  source TEXT NOT NULL CHECK (source IN ('event','timer')),
  box TEXT,
  missed INTEGER,
  started_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_lane_starts_proj_at ON lane_starts(project, started_at, lane, source, missed);
CREATE INDEX IF NOT EXISTS idx_lane_starts_at ON lane_starts(started_at, project, lane, source, missed);
-- INSERT OR IGNORE: an operator's row survives a re-apply.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('retention.lane_starts.days','14','BH-10421: days a lane_starts row is kept (0 = off); the report reads one day, 14 leaves room for a re-run','seed','2026-11-27T18:00:00Z'),
  ('lane_starts.report_rows_max','2000','BH-10421: the most (project, lane) rows one GET /api/lane-starts/report returns; more sets truncated:true','seed','2026-11-27T18:00:00Z'),
  ('webhook.board.max_age_s','300','BH-10421: seconds the sent_at of a POST /webhooks/board delivery may be off the worker clock; more is 401 stale','seed','2026-11-27T18:00:00Z');
