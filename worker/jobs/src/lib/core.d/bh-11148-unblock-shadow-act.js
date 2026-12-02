// core.d/bh-11148-unblock-shadow-act.js — BH-11148: the unblock_decisions
// columns that keep the shadow facts of a key an act claim took.
//   shadow_would_at  when shadow recorded its `would` for this key (the old
//                    row's coalesce(acted_at, created_at)); NULL on every row
//                    that an act claim did not take from shadow
//   shadow_prior     JSON of the old shadow row: mode, outcome, created_at,
//                    acted_at, resolved_at, outcome_detail, decision, action,
//                    rule_id, head, evidence (evidence NULL when not valid JSON)
// Both are written only by CLAIM_SQL (routes/unblock-decisions.js), in the same
// statement that claims the key, and read back by GET /api/unblock/decisions.
// No new index: every read of these columns is by decision_key (the UNIQUE
// autoindex) or through an existing list index
// (test/unblock-decisions.bh-7722.test.js W2).
export const ADDED_COLUMNS = {
  unblock_decisions: [
    ["shadow_would_at", "TEXT"], ["shadow_prior", "TEXT"],
  ],
};
