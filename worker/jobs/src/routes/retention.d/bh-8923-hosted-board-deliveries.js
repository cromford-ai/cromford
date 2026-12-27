export default [
  // BH-8923: the outgoing webhook send log of the hosted board. A delivery is
  // not money: it is deleted after its window (30 days, the settings row).
  // Subscriptions (hosted_board_webhooks) have no rule: a handful of rows per
  // project, kept as the record of where events went. The ids read uses
  // idx_hosted_board_deliveries_created (schema.d/*-bh-8923-hosted-board-webhooks.sql).
  {
    rule: "hosted_board_deliveries.age", table: "hosted_board_deliveries", key: "retention.hosted_board_deliveries.days", def: 30,
    ids: "SELECT id FROM hosted_board_deliveries WHERE created_at < ?1 ORDER BY created_at LIMIT ?2",
    del: "DELETE FROM hosted_board_deliveries WHERE id IN (SELECT value FROM json_each(?1))",
  },
];
