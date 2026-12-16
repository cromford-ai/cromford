-- ── BH-8961: checks ─────────────────────────────────────────────────────────
-- One row per ad-hoc check: one shell command run once on a pool box at one
-- ref of one project (MCP run_check, read back by check_result). The natural
-- key is (project, ref, sha256(command)): a resent command returns the row it
-- already has and never buys a second run. status = queued | running | ok |
-- failed | timeout. The box that owns the project claims the oldest queued
-- row, runs it under docker, beats while it runs and posts the result.
-- Routes: worker/jobs/src/routes/checks.js. Box lane: bin/run-check.sh.
-- Note: docs/notes/2026-11-02-BH-8961-run-check.md.
--
-- INDEXES. Each query and the index that serves it:
--   enqueue upsert and the dedup read  WHERE project=? AND ref=? AND cmd_sha=?
--         ux_checks_key (project, ref, cmd_sha), UNIQUE.
--   claim  WHERE status='queued' AND project IN (json_each) ORDER BY id LIMIT 1
--         ix_checks_claim (status, project, id).
--   lost-run sweep  WHERE status='running' AND lease_until < ?
--         ix_checks_lease (status, lease_until).
--   retention id read  WHERE created_at < ? AND status IN (...) ORDER BY created_at
--         ix_checks_created (created_at).
--   GET, heartbeat, requeue, result  WHERE id=?  the INTEGER PRIMARY KEY.
--
-- RETENTION (src/routes/retention.d/bh-8961-checks.js rule checks.age, the
-- hourly bin/d1-retention.sh lane). A finished check is a test result with no
-- money in it (its spend record is the jobs row kind=check, which keeps its
-- own rule). Finished rows created more than retention.checks.days (30) ago
-- are deleted; queued and running rows never are. retention.dry_run applies.
-- D1 is SQLite, not Supabase: RLS does not apply. Only IF NOT EXISTS and
-- INSERT OR IGNORE, so a re-apply through bin/harness-sync.sh is a no-op.
CREATE TABLE IF NOT EXISTS checks (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  project TEXT NOT NULL,
  ref TEXT NOT NULL,
  cmd_sha TEXT NOT NULL,
  command TEXT NOT NULL,
  cpus INTEGER NOT NULL,
  timeout_s INTEGER NOT NULL,
  status TEXT NOT NULL CHECK (status IN ('queued','running','ok','failed','timeout')),
  rc INTEGER,
  sha TEXT,
  box TEXT,
  claimed_by TEXT,
  lease_until TEXT,
  attempts INTEGER NOT NULL DEFAULT 0,
  detail TEXT,
  log_tail TEXT,
  artifact TEXT,
  requested_by TEXT,
  created_at TEXT NOT NULL,
  started_at TEXT,
  finished_at TEXT
);
CREATE UNIQUE INDEX IF NOT EXISTS ux_checks_key ON checks(project, ref, cmd_sha);
CREATE INDEX IF NOT EXISTS ix_checks_claim ON checks(status, project, id);
CREATE INDEX IF NOT EXISTS ix_checks_lease ON checks(status, lease_until);
CREATE INDEX IF NOT EXISTS ix_checks_created ON checks(created_at);
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('checks.lease_s','300','BH-8961: seconds a claimed check stays leased to its box without a heartbeat (60..1800; the code default is 300). The box beats every RUN_CHECK_BEAT_S; a check whose lease ran out is lost and the next claim sweeps it.','seed','2026-11-02T20:35:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('checks.max_attempts','2','BH-8961: lost runs (lease ran out while running) before the sweep fails a check with detail lost instead of re-queueing it (1..5; the code default is 2).','seed','2026-11-02T20:35:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('checks.cpus_default','4','BH-8961: --cpus of a check sent without cpus (1..checks.cpus_max; the code default is 4).','seed','2026-11-02T20:35:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('checks.cpus_max','8','BH-8961: the most cpus one check may ask for (1..64; the code default is 8). A larger request is a 400.','seed','2026-11-02T20:35:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('checks.timeout_default_s','1500','BH-8961: timeout in seconds of a check sent without timeout_s (the code default is 1500).','seed','2026-11-02T20:35:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('checks.timeout_min_s','60','BH-8961: the shortest timeout_s a check may ask for (1..86400; the code default is 60). A shorter request is a 400.','seed','2026-11-02T20:35:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('checks.timeout_max_s','3600','BH-8961: the longest timeout_s a check may ask for (1..86400; the code default is 3600). A longer request is a 400.','seed','2026-11-02T20:35:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('checks.log_tail_lines','80','BH-8961: lines of the log tail a check result keeps (1..1000; the code default is 80).','seed','2026-11-02T20:35:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('checks.log_tail_max_bytes','16000','BH-8961: bytes of the log tail a check result keeps (100..1000000; the code default is 16000).','seed','2026-11-02T20:35:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('retention.checks.days','30','BH-8961: days a finished check row is kept after it was created (0 = off).','seed','2026-11-02T20:35:00Z');
