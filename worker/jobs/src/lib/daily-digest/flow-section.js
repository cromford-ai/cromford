// daily-digest flow section — BH-9924.11 (#9958): what the flow agent
// unblocked in the digest day, by project and cause code. Read-only D1.
//
//   FLOW_SQL  flow_actions rows with outcome 'done' and created_at in
//             [win.from, win.to), counted by project and code (aliased
//             cause_code). Index: idx_flow_actions_created (created_at). Only
//             'done' counts: a would, failed, refused, escalated or claimed row
//             did not unblock a ticket. A done row whose detail starts
//             `marker-found` is not counted either: another round or an older
//             flow-agent comment already existed, so this pass changed nothing.
//
// Answer: {flow: {ok:true, rows:[{project, cause_code, n}], lines:[...]}}, one
// line per project, `flow: <project> unblocked <n> (<code> <n>, ...)`, projects
// by name, codes by n desc then name. No row: the one line
// `flow: no tickets unblocked`. A throw is left to the route's
// guardSections(["flow"], ...), so it marks this section only.
export const FLOW_SQL =
  `SELECT project, code AS cause_code, COUNT(*) AS n FROM flow_actions
    WHERE created_at >= ?1 AND created_at < ?2 AND outcome = 'done'
      AND (detail IS NULL OR detail NOT LIKE 'marker-found%')
    GROUP BY project, code`;

const cmp = (a, b) => (a < b ? -1 : a > b ? 1 : 0);

export function flowLines(rows) {
  if (rows.length === 0) return ["flow: no tickets unblocked"];
  const byProject = new Map();
  for (const r of rows) {
    if (!byProject.has(r.project)) byProject.set(r.project, []);
    byProject.get(r.project).push(r);
  }
  return [...byProject.keys()].sort(cmp).map((p) => {
    const codes = byProject.get(p);
    const total = codes.reduce((s, r) => s + r.n, 0);
    return `flow: ${p} unblocked ${total} (${codes.map((r) => `${r.cause_code} ${r.n}`).join(", ")})`;
  });
}

export async function readFlowSection(db, win) {
  const r = await db.prepare(FLOW_SQL).bind(win.from, win.to).all();
  const rows = ((r && r.results) || [])
    .map((x) => ({ project: String(x.project), cause_code: String(x.cause_code), n: Number(x.n) }))
    .sort((a, b) => cmp(a.project, b.project) || b.n - a.n || cmp(a.cause_code, b.cause_code));
  return { flow: { ok: true, rows, lines: flowLines(rows) } };
}
