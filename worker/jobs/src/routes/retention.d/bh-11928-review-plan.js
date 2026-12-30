export default [
  // BH-11928: which lenses each head got and what they answered. Kept over a
  // year for the audit, then deleted. The spend itself is in cost_rows.
  // The ids read uses idx_review_plan_requested.
  {
    rule: "review_plan.age", table: "review_plan", key: "retention.review_plan.days", def: 400,
    ids: "SELECT id FROM review_plan WHERE requested_at < ?1 ORDER BY requested_at LIMIT ?2",
    del: "DELETE FROM review_plan WHERE id IN (SELECT value FROM json_each(?1))",
  },
];
