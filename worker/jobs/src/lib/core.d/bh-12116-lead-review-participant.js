// core.d/bh-12116-lead-review-participant.js — BH-12116: the index of the reads
// by holder. Each review on a pool machine stores its own `machine:<24 hex>` in
// lead_review_requests.participant and keeps it, so the column is no longer
// almost always NULL.
// idx_lead_review_requests_participant serves, in routes/participants.js:
//   LAST_RESULT_SQL  WHERE participant = ? AND verdict IS NOT NULL
//                    ORDER BY updated_at DESC, id DESC LIMIT 1, once per listed name
//   the detail read  WHERE participant = ?1 ORDER BY updated_at DESC, id LIMIT 51
// EXPLAIN QUERY PLAN of LAST_RESULT_SQL at 20,000 machine rows
// (test/participants-scale.bh-12116.test.js S2 asserts it):
//   SEARCH x USING INDEX idx_lead_review_requests_participant (participant=?)
// Here, not in schema.d: `participant` is an ADDED column, and schema.sql is
// applied before the worker that adds it (core.d/0000-added-indexes.js).
// Retention: lead_review_requests is a claim table
// (schema.d/202611070341-bh-9076-no-retention.sql).
export const ADDED_INDEXES = {
  lead_review_requests: ["CREATE INDEX IF NOT EXISTS idx_lead_review_requests_participant ON lead_review_requests(participant, updated_at)"],
};
