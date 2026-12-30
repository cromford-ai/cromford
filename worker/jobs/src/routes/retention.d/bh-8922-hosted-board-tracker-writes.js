export default [
  // BH-8922: the writes people made on mirrored tickets. A finished one (done,
  // failed) is a send log and is deleted after its window (90 days, the
  // settings row). An open one is never deleted. The ids read uses
  // idx_hosted_board_tracker_writes_created (schema.d/*-bh-8922-hosted-board-intake.sql).
  {
    rule: "hosted_board_tracker_writes.age", table: "hosted_board_tracker_writes", key: "retention.hosted_board_tracker_writes.days", def: 90,
    ids: "SELECT id FROM hosted_board_tracker_writes WHERE created_at < ?1 AND status IN ('done','failed') ORDER BY created_at LIMIT ?2",
    del: "DELETE FROM hosted_board_tracker_writes WHERE id IN (SELECT value FROM json_each(?1))",
  },
];
