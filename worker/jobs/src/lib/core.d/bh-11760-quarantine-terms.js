// core.d/bh-11760-quarantine-terms.js — BH-11760 (BH-11757.1): the terms of a
// quarantine. Every active flaky_quarantine row carries an owner and a deadline.
//   owner     the login or lane that owns the fix (the PUT uses the actor
//             when no owner is sent)
//   deadline  YYYY-MM-DDTHH:MM:SSZ; default now + settings row
//             ci.quarantine.max_days (fallback 7), and capped there
// The columns come through ensureColumns, not schema.d: D1 has no
// ADD COLUMN IF NOT EXISTS and schema.d re-applies on every deploy.
//
// idx_flaky_quarantine_deadline serves the two reads of
// GET /api/metrics/flakes/quarantine/expired (routes/flakes-expired.js):
//   WHERE active=1 AND deadline IS NOT NULL AND deadline < ?1 AND (?3 IS NULL OR repo=?3)
//     ORDER BY deadline, repo, test LIMIT ?2
//   WHERE active=1 AND deadline IS NULL AND updated_at < ?1 AND (?3 IS NULL OR repo=?3)
//     ORDER BY updated_at, repo, test LIMIT ?2
// EXPLAIN QUERY PLAN on 10,000 seeded rows (case E-EXPLAIN of
// test/flaky-quarantine-terms.bh-11760.test.js, node:sqlite after ANALYZE),
// all repos:
//   SEARCH flaky_quarantine USING INDEX idx_flaky_quarantine_deadline (active=? AND deadline>? AND deadline<?)
//   SEARCH flaky_quarantine USING INDEX idx_flaky_quarantine_deadline (active=? AND deadline=?)
// With repo set, SQLite may pick sqlite_autoindex_flaky_quarantine_1 (repo=?):
// a SEARCH bounded by one repo's rows. Neither read does SCAN flaky_quarantine.
// It is not a left prefix of another index on the table, and not a
// single-column status index.
// Retention: none needed; the table is one row per (repo, test)
// (schema.d/202611070341-bh-9076-no-retention.sql).
export const ADDED_COLUMNS = {
  flaky_quarantine: [["owner", "TEXT"], ["deadline", "TEXT"]],
};
export const ADDED_INDEXES = {
  flaky_quarantine: [
    "CREATE INDEX IF NOT EXISTS idx_flaky_quarantine_deadline ON flaky_quarantine(active, deadline)",
  ],
};
