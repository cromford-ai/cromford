export default [
  // BH-8961: a finished check is a test result with no money in it (its spend
  // record is the jobs row kind=check, which keeps its own rule). A queued or
  // running row is never a candidate, on the read and on the delete.
  {
    rule: "checks.age", table: "checks", key: "retention.checks.days", def: 30,
    ids: "SELECT id FROM checks WHERE created_at < ?1 AND status IN ('ok','failed','timeout') ORDER BY created_at LIMIT ?2",
    del: "DELETE FROM checks WHERE id IN (SELECT value FROM json_each(?1)) AND status IN ('ok','failed','timeout')",
  },
];
