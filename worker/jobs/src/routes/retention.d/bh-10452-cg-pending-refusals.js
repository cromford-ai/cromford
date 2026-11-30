export default [
  // BH-10452: a cg_pending_refusals row is a diagnostic counter (which project
  // refused a paid call with work pending, when); 30 days. Not money, not history.
  {
    rule: "cg_pending_refusals.age", table: "cg_pending_refusals", key: "retention.cg_pending_refusals.days", def: 30,
    ids: "SELECT id FROM cg_pending_refusals WHERE at < ?1 ORDER BY at LIMIT ?2",
    del: "DELETE FROM cg_pending_refusals WHERE id IN (SELECT value FROM json_each(?1))",
  },
];
