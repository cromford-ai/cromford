-- ── BH-9723: overlap holds become stacked builds (Part B of BH-9582) ────────
-- One row per (repo, key): the build of <key> overlapped <blocker_key>'s work.
--   stacked     the blocker had an open same-repo PR and depth < max: the
--               re-offered build adopts the row and builds on blocker_branch
--               (bin/lib/rb/gates.d/build-stack-adopt.sh)
--   held        it could not stack: today's After: hold, plus a deadline
--               (hold_deadline_at, STACK_WAIT_CAP_H) and a re-check time
--               (recheck_at, rechecks: the BH-9283 _dfs_gap ladder)
--   retargeted  the blocker merged; the child PR was moved to the base
--   replanned   the blocker closed unmerged (the child PR was closed for a
--               fresh build on main), or a held build went on main
-- status is a validated text column (src/routes/build-stacks.js STATUSES), not a
-- CHECK list: a new status is a route change, not a table rebuild (BH-9929).
-- Writers and readers: bin/lib/build-stack.sh through the jobs-client verbs
-- build-stacks-put / -get / -held-due (src/routes/build-stacks.js).
--
-- INDEXES. Each read and the index that serves it:
--   upsert, and one row by key        WHERE repo=? AND key=?
--                                     uq_build_stacks_key
--   the rows of one blocker PR        WHERE repo=? AND blocker_pr=?
--                                     [AND status=?] ORDER BY id
--                                     idx_build_stacks_blocker
--   due held rows (the wake sweep)    WHERE status='held' AND recheck_at<=?
--                                     ORDER BY recheck_at
--                                     idx_build_stacks_hold
--   retention ids                     WHERE status IN ('retargeted','replanned')
--                                     AND updated_at < ?
--                                     idx_build_stacks_done
--
-- RETENTION (retention.d/bh-9723-build-stacks.js, the hourly
-- bin/d1-retention.sh lane; retention.dry_run applies): a retargeted or
-- replanned row older than build_stacks.retention_days (30) is deleted. A
-- stacked or held row never goes. The rows are operational: no money or
-- history value past the window, so there is no archive.
-- D1 is SQLite, not Supabase: RLS does not apply. Only IF NOT EXISTS and
-- INSERT OR IGNORE, so a re-apply through bin/harness-sync.sh is a no-op.
CREATE TABLE IF NOT EXISTS build_stacks (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  repo TEXT NOT NULL,
  key TEXT NOT NULL,
  ticket_id TEXT,
  blocker_key TEXT NOT NULL,
  blocker_pr INTEGER,
  blocker_branch TEXT NOT NULL DEFAULT '',
  depth INTEGER NOT NULL DEFAULT 0,
  status TEXT NOT NULL,
  hold_deadline_at TEXT,
  recheck_at TEXT,
  rechecks INTEGER NOT NULL DEFAULT 0,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS uq_build_stacks_key ON build_stacks(repo, key);
CREATE INDEX IF NOT EXISTS idx_build_stacks_blocker ON build_stacks(repo, blocker_pr, status);
CREATE INDEX IF NOT EXISTS idx_build_stacks_hold ON build_stacks(status, recheck_at);
CREATE INDEX IF NOT EXISTS idx_build_stacks_done ON build_stacks(status, updated_at);

-- Knobs. Readers: bin/lib/build-stack.sh (enabled, max_depth,
-- recheck_per_drain), src/routes/build-stacks.js (list_max) and
-- retention.d/bh-9723-build-stacks.js (retention_days, 0 = rule off).
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('build_stack.enabled','1','BH-9723: 0 turns overlap stacking off; an overlap then defers as before. Reader: bin/lib/build-stack.sh bs_on (fallback 1).','seed','2026-12-04T12:51:00Z'),
  ('build_stack.max_depth','2','BH-9723: a build stacks on a blocker only when the blocker''s own stack depth is below this. Reader: bin/lib/build-stack.sh bs_try (0-20, fallback 2).','seed','2026-12-04T12:51:00Z'),
  ('build_stacks.retention_days','30','BH-9723: days a retargeted or replanned build_stacks row is kept. Reader: retention.d/bh-9723-build-stacks.js (0 = rule off, fallback 30).','seed','2026-12-04T12:51:00Z'),
  ('build_stacks.list_max','200','BH-9723: most rows one GET /api/build-stacks or /held-due returns; more rows set truncated, which the client treats as unreadable. Reader: src/routes/build-stacks.js (1-100000, fallback 200).','seed','2026-12-04T12:51:00Z'),
  ('build_stack.recheck_per_drain','5','BH-9723: most due held build_stacks rows the wake class re-checks in one drain. Reader: bin/lib/wake-class-stack.sh (0-50, fallback 5).','seed','2026-12-04T12:51:00Z');
