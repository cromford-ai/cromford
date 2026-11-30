-- ── BH-9595: GitHub REST budget per lane, fleet-wide spend per hour ─────────
-- bin/lib/gh-lane-budget.sh counts each box's GitHub REST calls per lane and
-- per UTC hour in a local file, and pushes the deltas every 10 minutes through
-- POST /api/gh-lane-budget/spend (src/routes/gh-lane-budget.js). The upsert
-- ADDS each delta to the stored count, so N boxes that post for the same
-- (hour, lane) give the fleet sum. GET /api/gh-lane-budget?hour= answers the
-- hour's rows plus each lane's share_pct; the gate refuses a non-essential
-- lane past its share. Doc: docs/STATE-STORES.md (gh_lane_budget_spend).
--
-- INDEXES. Each read and the index that serves it:
--   the hour rows                     WHERE hour=? ORDER BY lane
--                                     the primary key (hour, lane)
--                                     sqlite_autoindex_gh_lane_budget_spend_1
--   the upsert of one delta           ON CONFLICT (hour, lane)
--                                     the primary key
--   retention ids                     WHERE hour < ? ORDER BY hour LIMIT ?
--                                     the primary key (hour prefix)
-- EXPLAIN QUERY PLAN at 50,000 rows (70 lanes x ~715 hours),
-- test/gh-lane-budget.bh-10958.test.js E1:
--   hour rows:     SEARCH gh_lane_budget_spend USING INDEX
--                  sqlite_autoindex_gh_lane_budget_spend_1 (hour=?)
--   upsert:        no query plan row (an INSERT); its bytecode probes the
--                  conflict with NoConflict on
--                  sqlite_autoindex_gh_lane_budget_spend_1
--   retention ids: SEARCH gh_lane_budget_spend USING COVERING INDEX
--                  sqlite_autoindex_gh_lane_budget_spend_1 (hour<?)
--   No plan has a bare SCAN gh_lane_budget_spend.
--
-- ROW COUNT: about 60 lanes x 24 hours x 30 days = 43,200 rows under
-- retention (below 100k).
--
-- RETENTION (retention.d/bh-10958-gh-lane-budget.js, the hourly
-- bin/d1-retention.sh lane; retention.dry_run applies): a row whose hour is
-- older than retention.gh_lane_budget_spend.days (30) is deleted. The rows are
-- a budget counter, not money or history: the per-call record stays in
-- gh_ledger.
-- D1 is SQLite, not Supabase: RLS does not apply. Only IF NOT EXISTS and
-- INSERT OR IGNORE, so a re-apply through bin/harness-sync.sh is a no-op.
-- no-index: gh_lane_budget_spend the primary key (hour, lane) serves every read
CREATE TABLE IF NOT EXISTS gh_lane_budget_spend (
  hour TEXT NOT NULL,
  lane TEXT NOT NULL,
  calls INTEGER NOT NULL DEFAULT 0,
  updated_at TEXT NOT NULL,
  PRIMARY KEY (hour, lane)
);

INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('retention.gh_lane_budget_spend.days','30','BH-9595: days a gh_lane_budget_spend row is kept (retention.d/bh-10958-gh-lane-budget.js, def 30).','seed','2026-11-28T10:24:00Z'),
  ('gh.lane_budget.reserve_pct','35','BH-9595: percent of the hourly ceiling kept for essential lanes only. The ticket said 20; tests/gh-quota-sim.bh-10958-test.sh showed 435 essential reads answered 403 at 20 (about 28 is the least that passes), so 35. Code fallback 35 in bin/lib/gh-lane-budget.sh.','seed','2026-11-28T10:24:00Z'),
  ('gh.lane_budget.max_rows','500','BH-9595: most rows one POST /api/gh-lane-budget/spend may carry (ceiling 2000). Code fallback 500 in bin/lib/gh-lane-budget.sh and src/routes/gh-lane-budget.js.','seed','2026-11-28T10:24:00Z'),
  ('gh.lane_budget.local_keep_h','48','BH-9595: hours a box keeps its local per-lane spend file lines. Code fallback 48 in bin/lib/gh-lane-budget.sh.','seed','2026-11-28T10:24:00Z'),
  ('gh.lane_budget.merge-conductor.share_pct','25','BH-9595: percent of the hourly ceiling lane merge-conductor may spend. Code fallback 10 (any lane with no row) in bin/lib/gh-lane-budget.sh and src/routes/gh-lane-budget.js.','seed','2026-11-28T10:24:00Z'),
  ('gh.lane_budget.pipeline-health.share_pct','15','BH-9595: percent of the hourly ceiling lane pipeline-health may spend. Code fallback 10 in bin/lib/gh-lane-budget.sh and src/routes/gh-lane-budget.js.','seed','2026-11-28T10:24:00Z'),
  ('gh.lane_budget.pr-owner-sweep.share_pct','15','BH-9595: percent of the hourly ceiling lane pr-owner-sweep may spend. Code fallback 10 in bin/lib/gh-lane-budget.sh and src/routes/gh-lane-budget.js.','seed','2026-11-28T10:24:00Z'),
  ('gh.lane_budget.stranded-watch.share_pct','12','BH-9595: percent of the hourly ceiling lane stranded-watch may spend. Code fallback 10 in bin/lib/gh-lane-budget.sh and src/routes/gh-lane-budget.js.','seed','2026-11-28T10:24:00Z'),
  ('gh.lane_budget.run-triage.share_pct','10','BH-9595: percent of the hourly ceiling lane run-triage may spend. Code fallback 10 in bin/lib/gh-lane-budget.sh and src/routes/gh-lane-budget.js.','seed','2026-11-28T10:24:00Z'),
  ('gh.lane_budget.review-prs.share_pct','10','BH-9595: percent of the hourly ceiling lane review-prs may spend. Code fallback 10 in bin/lib/gh-lane-budget.sh and src/routes/gh-lane-budget.js.','seed','2026-11-28T10:24:00Z'),
  ('gh.lane_budget.box-console-commands.share_pct','5','BH-9595: percent of the hourly ceiling lane box-console-commands may spend. Code fallback 10 in bin/lib/gh-lane-budget.sh and src/routes/gh-lane-budget.js.','seed','2026-11-28T10:24:00Z'),
  ('gh.lane_budget.merge-conductor.essential','1','BH-9595: 1 = lane merge-conductor is essential: never refused by its share, may use the reserve. Code fallback 0 (no row) in bin/lib/gh-lane-budget.sh.','seed','2026-11-28T10:24:00Z'),
  ('gh.lane_budget.merge-conductor-backstop.essential','1','BH-9595: 1 = lane merge-conductor-backstop is essential. Code fallback 0 (no row) in bin/lib/gh-lane-budget.sh.','seed','2026-11-28T10:24:00Z'),
  ('gh.lane_budget.blocked-resolver.essential','1','BH-9595: 1 = lane blocked-resolver is essential. Code fallback 0 (no row) in bin/lib/gh-lane-budget.sh.','seed','2026-11-28T10:24:00Z'),
  ('gh.lane_budget.repair-on-push.essential','1','BH-9595: 1 = lane repair-on-push is essential. Code fallback 0 (no row) in bin/lib/gh-lane-budget.sh.','seed','2026-11-28T10:24:00Z'),
  ('lib.gh-budget.gh_lane_budget','1','BH-9595: kill row of the per-lane GitHub budget (env GH_LANE_BUDGET). 0 = the gate acts as before BH-9595. Code fallback 1 in bin/lib/gh-lane-budget.sh.','seed','2026-11-28T10:24:00Z'),
  ('lib.gh-budget.gh_hourly_ceiling','0','BH-9595: fleet GitHub REST calls per hour the lane shares divide (env GH_HOURLY_CEILING). 0 = the cached bucket limit. Code fallback 0 in bin/lib/gh-lane-budget.sh.','seed','2026-11-28T10:24:00Z');
