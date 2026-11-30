export default [
  // BH-10421: a lane_starts row is one lane start (event or timer). The daily
  // report reads one day; a row past retention.lane_starts.days (14) has no
  // use left. The rows are counts with no money or history value, so they are
  // deleted, not archived. About 140,000 rows at steady state.
  {
    rule: "lane_starts.age", table: "lane_starts", key: "retention.lane_starts.days", def: 14,
    ids: "SELECT id FROM lane_starts WHERE started_at < ?1 ORDER BY started_at LIMIT ?2",
    del: "DELETE FROM lane_starts WHERE id IN (SELECT value FROM json_each(?1))",
  },
];
