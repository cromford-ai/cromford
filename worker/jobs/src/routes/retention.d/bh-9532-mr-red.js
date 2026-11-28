export default [
  // BH-9543 (BH-9532.4): an mr_red_actions row (one Mr Red audit row) whose
  // created_at is older than retention.mr_red_actions.days (fallback 365) is
  // deleted, but only in a terminal state: a started or dispatched row is a
  // lever still at work and stays. The rows are an audit, not money, so no
  // archive. The BH-6750 job counts first (retention.dry_run=1, the seed) and
  // writes one retention_runs row per rule per run. The id read uses
  // ix_mr_red_actions_created (time order, no temp B-tree); the delete finds
  // rows by the PRIMARY KEY and re-checks the state.
  {
    rule: "mr_red_actions.age", table: "mr_red_actions", key: "retention.mr_red_actions.days", def: 365,
    ids: `SELECT id FROM mr_red_actions WHERE created_at < ?1 AND state NOT IN ('started','dispatched')
          ORDER BY created_at LIMIT ?2`,
    del: `DELETE FROM mr_red_actions WHERE id IN (SELECT value FROM json_each(?1)) AND state NOT IN ('started','dispatched')`,
  },
];
