-- ── BH-10454 (BH-9594.4): the per-project box failover order ────────────────
-- bin/box-for.sh prints the fleet.conf box of a project. With 2+ rows here, it
-- skips a box whose box_cred_health counter (schema.d/...-bh-9594-box-read-
-- failures.sql) reached BOX_FAILOVER_N for a credential class and prints the
-- next box in rank order. The lane box-failover-refresh
-- (bin/box-failover-refresh.sh, bin/lib/box-failover.sh bf_refresh) reads the
-- list form each minute and writes state/box-failover.json; box-for.sh reads
-- that file.
-- Writer: PUT /api/box-failover (src/routes/box-failover.js), registry admin
-- token, one batch that replaces the project's rows. Readers: GET
-- /api/box-failover (one project, or the list form).
-- Doc: docs/ACCOUNT-ROUTING.md (Box failover), docs/STATE-STORES.md.
--
-- INDEXES. Each read and the index that serves it:
--   the order of a project            WHERE project=? ORDER BY rank
--                                     uq_project_box_order_project_rank
--   the boxes of a project (the IN    WHERE project=?
--   list of the health read)          uq_project_box_order_project_rank
--   the PUT's replace                 DELETE ... WHERE project=?
--                                     uq_project_box_order_project_rank
--   box_cred_health rows of the boxes WHERE box IN (...)  its primary key
--   the list form, every order       ORDER BY project, rank
--                                     uq_project_box_order_project_rank
--   the list form, the boxes of all   SELECT DISTINCT box
--   orders (the health IN list)       idx_project_box_order_box (covering)
--
-- no-retention: project_box_order a handful of rows per project (at most
-- box_failover.order_max); a PUT replaces the project's rows, nothing accumulates.
-- D1 is SQLite, not Supabase: RLS does not apply. Only IF NOT EXISTS and
-- INSERT OR IGNORE, so a re-apply through bin/harness-sync.sh is a no-op.
CREATE TABLE IF NOT EXISTS project_box_order (
  project TEXT NOT NULL,
  rank INTEGER NOT NULL,
  box TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS uq_project_box_order_project_rank ON project_box_order (project, rank);
CREATE INDEX IF NOT EXISTS idx_project_box_order_box ON project_box_order (box);

INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('lib.box-failover.box_failover','1','BH-10454: kill row of bin/lib/box-failover.sh bf_refresh (lane box-failover-refresh, env BOX_FAILOVER). 0 = an empty state/box-failover.json and no GET, so bin/box-for.sh prints the fleet.conf box.','seed','2026-11-28T00:00:00Z'),
  ('lib.box-failover.box_failover_n','3','BH-10454: consecutive could-not-read records (box_cred_health.consecutive) of one credential class that make bf_refresh skip a box (env BOX_FAILOVER_N).','seed','2026-11-28T00:00:00Z'),
  ('lib.box-failover.box_failover_cache_s','60','BH-10454: least seconds between two GET /api/box-failover of the refresh lane on one box (env BOX_FAILOVER_CACHE_S). 0 = one GET per run.','seed','2026-11-28T00:00:00Z'),
  ('lib.box-failover.box_failover_max_age_s','180','BH-10454: seconds bin/box-for.sh trusts state/box-failover.json after a refresh wrote it; past it, the fleet.conf box (env BOX_FAILOVER_MAX_AGE_S).','seed','2026-11-28T00:00:00Z'),
  ('box_failover.order_max','8','BH-10454: the most boxes PUT /api/box-failover accepts in one project order.','seed','2026-11-28T00:00:00Z');
