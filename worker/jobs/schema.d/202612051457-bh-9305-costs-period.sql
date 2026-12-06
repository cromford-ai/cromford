-- ── BH-9305: the page size of the COSTS period table ───────────────────────
-- worker/jobs/src/routes/costs-period.js reads mc.costs.period_page_rows: the
-- rows per page of GET /api/costs/period and the console COSTS period table,
-- and the largest limit= a caller may ask for. A value outside 1..500, junk or
-- no row uses the code fallback 100.
-- No table is created here, so no index or RLS applies. The route's statements
-- use idx_cost_rows_ts and idx_cost_rows_project_ts (EXPLAIN in test E1).
-- INSERT OR IGNORE: an operator's row survives a re-apply.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('mc.costs.period_page_rows','100','BH-9305: rows per page of the COSTS period table and of GET /api/costs/period (1..500). Fallback 100.','seed','2026-12-05T14:57:00Z');
