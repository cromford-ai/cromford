export default [
  // BH-10224: a review_bench_results row is one bench measurement (no money).
  // The bench gate reads only the last review_bench.gate.fresh_days (30) days,
  // so a row inserted more than retention.review_bench_results.days (180) ago
  // has no reader left: deleted, not archived. 0 = off; retention.dry_run and
  // the retention_runs audit row come from the shared sweep.
  // Index: idx_review_bench_results_inserted_at (EXPLAIN in
  // test/review-bench-results.bh-10224.test.js EX1).
  {
    rule: "review_bench_results.age", table: "review_bench_results", key: "retention.review_bench_results.days", def: 180,
    ids: "SELECT id FROM review_bench_results WHERE inserted_at < ?1 ORDER BY inserted_at LIMIT ?2",
    del: "DELETE FROM review_bench_results WHERE id IN (SELECT value FROM json_each(?1))",
  },
];
