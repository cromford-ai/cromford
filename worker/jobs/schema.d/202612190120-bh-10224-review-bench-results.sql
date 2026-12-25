-- ── BH-10224 (BH-10210.5): review_bench_results ────────────────────────────
-- One row per (bench run, model, runner, lane): the scores bin/review-bench.sh
-- computed for one model on one review lane over the fixed case set in
-- catalog/fixtures/review-bench/. Writer: POST /api/review-bench/results (the
-- box-side rb_post_results in bin/lib/review-bench-post.sh, after a real run).
-- Readers: the bench gate on PUT /api/model-routes (src/lib/review-bench-gate.js:
-- a review role may move onto a model only with a complete row for that model
-- in the last review_bench.gate.fresh_days days, or an operator override) and
-- GET /api/review-bench/results. Routes: src/routes/review-bench.js.
-- complete = 1 for a run over every case, 0 for a --case run (the gate ignores
-- 0). Rates are NULL on a zero denominator, never 0. Natural key
-- (run_id, model, runner, lane): a re-post is a no-op (ON CONFLICT DO NOTHING).
-- Expected rows in 12 months: under 2,000 (a few models x 2 lanes x a few runs
-- a month). Note: docs/notes/2026-11-26-BH-10210-review-bench-gate.md.
--
-- INDEXES. Each query and the index that serves it:
--   POST insert dedup  ON CONFLICT(run_id, model, runner, lane)
--         ux_review_bench_results_key (run_id, model, runner, lane), UNIQUE.
--   gate read  WHERE model=?1 AND complete=1 AND run_at >= ?2 LIMIT 1
--         idx_review_bench_results_model_run_at (model, run_at).
--   GET by model  WHERE model=?1 ORDER BY run_at DESC LIMIT ?2
--         idx_review_bench_results_model_run_at (model, run_at).
--   GET newest  ORDER BY inserted_at DESC LIMIT ?1
--         idx_review_bench_results_inserted_at (inserted_at).
--   retention id read  WHERE inserted_at < ?1 ORDER BY inserted_at LIMIT ?2
--         idx_review_bench_results_inserted_at (inserted_at).
--
-- EXPLAIN QUERY PLAN at 5,000 seeded rows (node:sqlite, this file applied;
-- 50 models x 100 runs; worker/jobs/test/review-bench-results.bh-10224.test.js
-- EX1 asserts the same plans):
--   gate read      SEARCH review_bench_results USING INDEX idx_review_bench_results_model_run_at (model=? AND run_at>?)
--   GET by model   SEARCH review_bench_results USING INDEX idx_review_bench_results_model_run_at (model=?)
--   GET newest     SCAN review_bench_results USING INDEX idx_review_bench_results_inserted_at
--   retention ids  SEARCH review_bench_results USING COVERING INDEX idx_review_bench_results_inserted_at (inserted_at<?)
-- (GET newest is "SCAN ... USING INDEX": it walks the index in order and stops
-- at LIMIT. It is no full table scan and needs no temp b-tree for the sort.)
--
-- RETENTION (src/routes/retention.d/bh-10224-review-bench.js rule
-- review_bench_results.age, the hourly bin/d1-retention.sh lane). A row is a
-- measurement with no money in it; the gate reads only the last 30 days. Rows
-- inserted more than retention.review_bench_results.days (180) ago are
-- deleted; 0 = off. retention.dry_run and the retention_runs audit row come
-- from the shared sweep.
-- D1 is SQLite, not Supabase: RLS does not apply. Only IF NOT EXISTS and
-- INSERT OR IGNORE, so a re-apply through bin/harness-sync.sh is a no-op.
CREATE TABLE IF NOT EXISTS review_bench_results (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  run_id TEXT NOT NULL,
  model TEXT NOT NULL,
  runner TEXT NOT NULL,
  lane TEXT NOT NULL,
  complete INTEGER NOT NULL CHECK (complete IN (0,1)),
  cases INTEGER NOT NULL,
  defect_cases INTEGER NOT NULL,
  clean_cases INTEGER NOT NULL,
  null_cells INTEGER NOT NULL,
  recall REAL,
  false_block_rate REAL,
  precision REAL,
  f1 REAL,
  usd_per_review REAL,
  s_per_review REAL,
  timeouts INTEGER,
  host TEXT,
  run_at TEXT NOT NULL,
  inserted_at TEXT NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS ux_review_bench_results_key ON review_bench_results(run_id, model, runner, lane);
CREATE INDEX IF NOT EXISTS idx_review_bench_results_model_run_at ON review_bench_results(model, run_at);
CREATE INDEX IF NOT EXISTS idx_review_bench_results_inserted_at ON review_bench_results(inserted_at);
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('review_bench.gate.enabled','1','BH-10224: 1 = PUT /api/model-routes refuses (422) to move a review role onto a model with no complete review-bench result in the last review_bench.gate.fresh_days days, unless the body carries bench_override_reason. 0 = the gate is off (the code default is 1).','seed','2026-12-19T01:20:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('review_bench.gate.role_prefixes','build.review review. review- lead','BH-10224: space-separated role prefixes the bench gate covers. A role is gated when it starts with one of them (the code default is this list).','seed','2026-12-19T01:20:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('review_bench.gate.fresh_days','30','BH-10224: days a complete review_bench_results row for a model stays fresh enough to open the bench gate (1..365; the code default is 30).','seed','2026-12-19T01:20:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('review_bench.gate.lane_map','lead=review-intent review-=review-intent','BH-10224: space-separated <role prefix>=<bench lane> pairs. The bench gate 422 names bin/review-bench.sh --lane <bench lane> for a gated role: the role itself when it is review.trivial or review-intent, else the first matching pair, else review.trivial (the code default is this list).','seed','2026-12-19T01:20:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('review_bench.results.get_limit_default','50','BH-10224: rows GET /api/review-bench/results returns with no limit parameter (the code default is 50).','seed','2026-12-19T01:20:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('review_bench.results.get_limit_max','200','BH-10224: the most rows GET /api/review-bench/results returns; a larger limit is cut to this (the code default is 200).','seed','2026-12-19T01:20:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('review_bench.results.post_rows_max','20','BH-10224: the most rows one POST /api/review-bench/results may carry; more is a 400 and nothing is written (the code default is 20).','seed','2026-12-19T01:20:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES ('retention.review_bench_results.days','180','BH-10224: days a review_bench_results row is kept after it was inserted (rule review_bench_results.age). 0 = off (the code default is 180).','seed','2026-12-19T01:20:00Z');
