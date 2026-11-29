export default [
  // BH-9395: a closed state row is the history of a finding (the STATE
  // HISTORY section of /staff/finding/<id>). It is kept as long as the
  // finding's own done rows (365 d). An open row is never removed here. The
  // WHERE is the partial index's own, so the read uses
  // idx_staff_finding_states_closed.
  {
    rule: "staff_finding_states.closed", table: "staff_finding_states",
    key: "retention.staff_finding_states.closed_days", def: 365,
    ids: `SELECT id FROM staff_finding_states WHERE closed_at IS NOT NULL AND closed_at < ?1
           ORDER BY closed_at LIMIT ?2`,
    del: "DELETE FROM staff_finding_states WHERE id IN (SELECT value FROM json_each(?1))",
  },
  // An open state row lives and dies with its finding: once staff_findings.done
  // has removed the finding, the open row goes. A row with a finding never
  // goes. The same shape as staff_finding_seen.orphan (BH-9187).
  {
    rule: "staff_finding_states.orphan", table: "staff_finding_states",
    key: "retention.staff_finding_states.orphan_days", def: 1,
    ids: `SELECT s.id FROM staff_finding_states s LEFT JOIN staff_findings f ON f.fingerprint = s.fingerprint
           WHERE s.closed_at IS NULL AND s.last_checked_at < ?1 AND f.id IS NULL ORDER BY s.last_checked_at LIMIT ?2`,
    del: "DELETE FROM staff_finding_states WHERE id IN (SELECT value FROM json_each(?1))",
  },
];
