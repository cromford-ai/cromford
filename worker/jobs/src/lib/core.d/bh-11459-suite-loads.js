// core.d/bh-11459-suite-loads.js — BH-11459 (C0): the files each suite really
// loaded, recorded by the nightly on its own suite ledger row (no new table).
// loads is NULL until PUT /api/suite-results/loads (routes/suite-loads.js)
// writes it; the format is in bin/suite-loads.sh's header.
//
// idx_suite_results_loads serves both statements of POST
// /api/suite-results/loads/hits (routes/suite-loads.js): HITS_SQL seeks repo,
// ctx, each asked suite and a range on updated_at; TOTAL_SQL seeks the
// (repo, ctx) prefix. Partial on loads IS NOT NULL, so it holds only the
// recorded rows. It is not a left prefix of idx_suite_results_key
// (repo, ctx, suite, fingerprint). EXPLAIN QUERY PLAN at 54,600 rows (3,900
// suites x 14 nights, each suite with loads on 7; ANALYZE; 1,000 asked suites;
// test/suite-loads.bh-11459.test.js X1 asserts it):
//   HITS_SQL   SEARCH suite_results USING INDEX idx_suite_results_loads (repo=? AND ctx=? AND suite=? AND updated_at>?)
//              LIST SUBQUERY 1
//              SCAN json_each VIRTUAL TABLE INDEX 1:
//   TOTAL_SQL  SEARCH suite_results USING INDEX idx_suite_results_loads (repo=? AND ctx=?)
// Here, not in schema.d, because test/suite-results-schema.bh-5366.test.js pins
// the schema's column and index lists for this table (the bh-9063 precedent),
// and both routes run ensureColumns first. Retention: the rows ride the rule
// suite_results.age (routes/retention.d/bh-9063-suite-ledger.js, 14 days).
export const ADDED_COLUMNS = {
  suite_results: [["loads", "TEXT"]],
};
export const ADDED_INDEXES = {
  suite_results: ["CREATE INDEX IF NOT EXISTS idx_suite_results_loads ON suite_results(repo, ctx, suite, updated_at) WHERE loads IS NOT NULL"],
};
