export default [
  // BH-8920: the hosted board's member sessions and invites. A session row is
  // deleted when its expires_at is older than the window (a revoked session
  // has an expires_at too). An invite row is deleted when its created_at is
  // older than the window: a 7-day invite has no use after that, and the
  // member row keeps accepted_at. Neither is money. Members have no rule (a
  // member is revoked, never deleted). The ids reads use
  // idx_hosted_board_sessions_expires and idx_hosted_board_invites_created
  // (schema.d/*-bh-8920-hosted-board-members.sql).
  {
    rule: "hosted_board_sessions.age", table: "hosted_board_sessions", key: "retention.hosted_board_sessions.days", def: 30,
    ids: "SELECT token_hash AS id FROM hosted_board_sessions WHERE expires_at < ?1 ORDER BY expires_at LIMIT ?2",
    del: "DELETE FROM hosted_board_sessions WHERE token_hash IN (SELECT value FROM json_each(?1))",
  },
  {
    rule: "hosted_board_invites.age", table: "hosted_board_invites", key: "retention.hosted_board_invites.days", def: 30,
    ids: "SELECT id FROM hosted_board_invites WHERE created_at < ?1 ORDER BY created_at LIMIT ?2",
    del: "DELETE FROM hosted_board_invites WHERE id IN (SELECT value FROM json_each(?1))",
  },
];
