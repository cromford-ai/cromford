export default [
  // BH-9595: a gh_lane_budget_spend row is a per-lane budget counter for one
  // UTC hour ('YYYY-MM-DDTHH'). The gate reads only the current hour; 30 days
  // covers a spend investigation. Not money, not history: the per-call record
  // stays in gh_ledger. The cutoff is a full ISO time; an hour string sorts
  // before it when that hour starts before the cutoff's hour ends.
  {
    rule: "gh_lane_budget_spend.age", table: "gh_lane_budget_spend", key: "retention.gh_lane_budget_spend.days", def: 30,
    ids: "SELECT rowid AS id FROM gh_lane_budget_spend WHERE hour < ?1 ORDER BY hour LIMIT ?2",
    del: "DELETE FROM gh_lane_budget_spend WHERE rowid IN (SELECT value FROM json_each(?1))",
  },
];
