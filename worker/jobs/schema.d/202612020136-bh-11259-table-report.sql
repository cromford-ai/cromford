-- BH-11259 (BH-9925 slice C2): the weekly table report of each fleet project.
-- bin/table-report.sh runs once a week inside the hot-files lane
-- (bin/hot-files-fleet.sh, knob TABLE_REPORT_WEEKDAY) against the project's
-- own read-only database query and PUTs the result to PUT /api/table-report
-- (routes/table-report.js). Readers: the console TABLE REPORT section on
-- /p/<project> (GET /api/table-report) and the daily digest block
-- (GET /api/table-report/summary, bin/lib/daily-digest-table-report.sh).
--
-- table_report_rows: one row per (project, section, name).
--   section empty-table | wide-table | idle-cron | dry-run-retention: one hit
--     (a table or a job name). value = columns / runs / days since release.
--   section status: one row per measured section (name = that section), with
--     state (ok, not-configured, no-dsn, no-driver, no-checkout, timeout,
--     error), value = the true hit count of an ok read, last_ok_at = when the
--     section last stored ok. A section that is not ok keeps its last good
--     hit rows; only its status row changes.
-- The route validates section and state (no CHECK list).
--   Reads: GET status   WHERE project = ? AND section = 'status'           -> PK prefix
--          GET page     WHERE project = ? AND section <> 'status'
--                       ORDER BY section, name LIMIT ?                     -> PK prefix + order
--          GET count    WHERE project = ? AND section <> 'status'          -> PK prefix
--          summary      WHERE section = 'status' AND run_at >= ?           -> idx_table_report_rows_recent
--          PUT old      WHERE project = ? AND section = 'status'           -> PK prefix
--          PUT replace  DELETE WHERE project = ? AND section = ?           -> PK prefix
-- EXPLAIN QUERY PLAN on 30,000 seeded rows (15 projects x 4 sections x 500),
-- worker/jobs/test/table-report-route.bh-11259.test.js R5:
--   SEARCH table_report_rows USING INDEX sqlite_autoindex_table_report_rows_1 (project=? AND section=?)
--   SEARCH table_report_rows USING INDEX sqlite_autoindex_table_report_rows_1 (project=?)
--   SEARCH table_report_rows USING INDEX idx_table_report_rows_recent (section=? AND run_at>?)
-- Growth and retention: the table does not grow with time. Each ok section
-- replaces its rows; a section stores at most TABLE_REPORT_PUT_ROWS_MAX (500)
-- rows; 4 sections + 4 status rows per project, about 15 projects = at most
-- ~30,000 rows, the 12-month count too.
-- no-retention: table_report_rows holds the current report only, at most 500 rows per section per project (the route refuses more), and each ok section replaces its rows, so it does not grow
-- NO RLS STEP: Cloudflare D1 behind the bearer-authed worker, like every table here.
CREATE TABLE IF NOT EXISTS table_report_rows (
  project TEXT NOT NULL,
  section TEXT NOT NULL,
  name TEXT NOT NULL,
  value INTEGER,
  age_days INTEGER,
  detail TEXT,
  state TEXT,
  box TEXT,
  run_at TEXT NOT NULL,
  last_ok_at TEXT,
  PRIMARY KEY (project, section, name)
);
CREATE INDEX IF NOT EXISTS idx_table_report_rows_recent ON table_report_rows(section, run_at);
