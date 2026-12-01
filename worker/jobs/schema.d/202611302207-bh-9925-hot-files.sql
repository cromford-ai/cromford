-- BH-9925 (slice C0): the hot-files lane's store. bin/hot-files-fleet.sh runs
-- bin/hot-files.sh --kinds daily against each project checkout its box owns
-- and PUTs the list to PUT /api/hot-files (routes/hot-files.js). The console
-- HOT FILES section on /p/<project> reads it with GET /api/hot-files; the
-- daily digest line and the 3-day split-ticket filer (BH-9925 C1) read it too.
--
-- hot_files: the CURRENT list, one row per (project, kind, name). kind is
-- `file` or `function` (the route validates it: no CHECK list). An ok PUT
-- replaces the project's rows in ONE batch, so a failed batch leaves the old
-- list whole. first_seen_day is carried over when the same (kind, name) was on
-- the list today or yesterday (UTC), so "on the list N days in a row" needs no
-- history table.
--   Reads: GET  WHERE project = ? ORDER BY changed_prs DESC, kind, name LIMIT ?
--               -> idx_hot_files_rank
--          GET  COUNT(*) WHERE project = ?  -> idx_hot_files_rank (prefix)
--          PUT  WHERE project = ? (the old rows, for first_seen_day) -> the PK prefix
-- hot_file_runs: one row per project, so "never measured" (no row), "measured,
-- nothing hot" (status ok, no rows) and "the latest run failed" (status not
-- ok, last good list kept, last_ok_at) differ.
-- Growth and retention: neither table grows. hot_files holds at most 500 rows
-- per project (the route refuses more; about 15 projects = 7,500 rows), and
-- each ok run replaces them; hot_file_runs is one row per project. So there is
-- no retention job.
-- no-retention: hot_files holds the current list only, at most 500 rows per project (the route refuses more), and each ok PUT replaces the project's rows, so it does not grow
-- no-retention: hot_file_runs holds one row per project (about 15 rows); each run overwrites its row, so the table does not grow
-- NO RLS STEP: Cloudflare D1 behind the bearer-authed worker, like every table here.
CREATE TABLE IF NOT EXISTS hot_files (
  project TEXT NOT NULL,
  kind TEXT NOT NULL,
  name TEXT NOT NULL,
  changed_prs INTEGER NOT NULL,
  pr_merges INTEGER NOT NULL,
  share_pct INTEGER NOT NULL,
  window_days INTEGER NOT NULL,
  since TEXT NOT NULL,
  until TEXT NOT NULL,
  ref_sha TEXT,
  first_seen_day TEXT NOT NULL,
  last_seen_day TEXT NOT NULL,
  run_at TEXT NOT NULL,
  PRIMARY KEY (project, kind, name)
);
CREATE INDEX IF NOT EXISTS idx_hot_files_rank ON hot_files(project, changed_prs DESC, kind, name);
-- no-index: hot_file_runs one row per project, read by its primary key
CREATE TABLE IF NOT EXISTS hot_file_runs (
  project TEXT PRIMARY KEY,
  repo TEXT,
  box TEXT,
  status TEXT NOT NULL,
  detail TEXT,
  window_days INTEGER,
  share_pct INTEGER,
  since TEXT,
  until TEXT,
  ref_sha TEXT,
  pr_merges INTEGER,
  other_commits INTEGER,
  files_total INTEGER,
  functions_total INTEGER,
  excluded_paths INTEGER,
  rows_stored INTEGER,
  run_at TEXT NOT NULL,
  last_ok_at TEXT
);
