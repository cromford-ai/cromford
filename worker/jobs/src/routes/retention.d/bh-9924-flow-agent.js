export default [
  // BH-9924.12 (#9958): the flow agent's action log is history: a row older
  // than retention.flow_actions.days is copied to the archive D1, then
  // deleted, never only deleted (an unbound archive moves nothing). A
  // `claimed` row stays: it is the dedup proof of an arm whose record was
  // lost, so both the ids read and the delete skip it. The ids read uses
  // idx_flow_actions_created.
  {
    rule: "flow_actions.age", table: "flow_actions", key: "retention.flow_actions.days", def: 180,
    archive: "flow_actions", quietUnbound: true,
    ids: "SELECT id FROM flow_actions WHERE created_at < ?1 AND outcome <> 'claimed' ORDER BY created_at LIMIT ?2",
    sel: "SELECT * FROM flow_actions WHERE id IN (SELECT value FROM json_each(?1))",
    del: "DELETE FROM flow_actions WHERE id IN (SELECT value FROM json_each(?1)) AND outcome <> 'claimed'",
  },
  // BH-9924.12 (#9958): flow_waiting is a per-project snapshot that each pass
  // replaces. A row no pass has seen for retention.flow_waiting.days belongs
  // to a project the lane no longer runs. Not history: deleted by rowid. The
  // ids read uses idx_flow_waiting_seen.
  {
    rule: "flow_waiting.age", table: "flow_waiting", key: "retention.flow_waiting.days", def: 7,
    ids: "SELECT rowid AS id FROM flow_waiting WHERE seen_at < ?1 ORDER BY seen_at LIMIT ?2",
    del: "DELETE FROM flow_waiting WHERE rowid IN (SELECT value FROM json_each(?1))",
  },
];
