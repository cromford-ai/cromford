// ticket created to merge, for GET /api/metrics/dora?ticket_to_merge=1
// (BH-11921). The span starts at jobs.issue_created_at (the ticket's own stamp,
// written by GitHub-Issues builds only) and ends at the merge row of the ledger.
//
// The attribution is computeDora's: a review or review-verdict job built
// nothing and is skipped, and the EARLIEST job on a PR names its ticket. The
// stamp is the earliest one of any job of that ticket.
import { doraMs, doraStats } from "./core.js";

export const TICKET_TO_MERGE_BASIS = "issue created → PR merged (jobs.issue_created_at → ledgers(kind='merge').created_at)";
export const TICKET_TO_MERGE_EVIDENCE = "ledgers(kind='merge', status='merged') → job_artifacts(artifact_kind='pr_url') → jobs.issue_created_at (earliest of the ticket's jobs)";

// One row per merged PR since `since`; a merge no job carries has null in
// project, ticket_id and issue_created_at. LEFT JOIN fixes the read order (the
// outer table first): the merge window through idx_ledgers_kind_status_created,
// then idx_artifacts_ref, the jobs key, and idx_jobs_project_ticket. The unary +
// keeps it on that window: with a plain GROUP BY l.key SQLite walks every merge
// row through the (kind, key) key to skip the sort. SQLite fills project and ticket_id from the row that holds MIN(j.created_at).
//
// `source` is the merge rows the read starts from, `where` what is left to filter.
const ticketToMergeSql = (source, where) => `WITH att AS MATERIALIZED (
       SELECT l.key AS key, l.created_at AS merged_at, j.project AS project,
              j.ticket_id AS ticket_id, MIN(j.created_at) AS first_job_at
         FROM ${source} l
         LEFT JOIN job_artifacts a ON a.artifact_kind='pr_url' AND a.artifact_ref=l.key
         LEFT JOIN jobs j ON j.id=a.job_id AND j.kind NOT IN ('review','review-verdict')
        ${where}GROUP BY +l.key)
     SELECT att.key AS key, att.merged_at AS merged_at, att.project AS project,
            att.ticket_id AS ticket_id, MIN(t.issue_created_at) AS issue_created_at
       FROM att LEFT JOIN jobs t ON t.project=att.project AND t.ticket_id=att.ticket_id
      GROUP BY att.key`;

const SINCE_SQL = ticketToMergeSql("ledgers", `WHERE l.kind='merge' AND l.status='merged' AND l.created_at>=?1
        `);
// A closed period [?1, ?2): the merges are cut to the newest ?3 BEFORE the
// joins, so a capped read keeps whole merges and drops the oldest ones.
const RANGE_SQL = ticketToMergeSql(`(SELECT key, created_at FROM ledgers
                WHERE kind='merge' AND status='merged' AND created_at>=?1 AND created_at<?2
                ORDER BY created_at DESC LIMIT ?3)`, "");

// With no third argument: every merge since `since`. With {until, limit}: the
// newest `limit` merges in [since, until).
export async function readTicketToMerge(db, since, { until = null, limit = null } = {}) {
  const st = until === null ? db.prepare(SINCE_SQL).bind(since) : db.prepare(RANGE_SQL).bind(since, until, limit);
  const r = await st.all();
  return r.results || [];
}

// Pure: { by_project: Map(project -> stats), total: stats }. A merge with no
// job, no stamp, a bad stamp or a negative span is counted in unmeasured_n and
// never in p50_s / p90_s. A merge with no job belongs to no project, so only
// the total counts it.
export function ticketToMerge(rows) {
  const groups = new Map();
  const all = { secs: [], unmeasured: 0 };
  for (const r of rows || []) {
    const issued = doraMs(r.issue_created_at);
    const merged = doraMs(r.merged_at);
    const secs = issued === null || merged === null || merged < issued ? null : Math.round((merged - issued) / 1000);
    const into = [all];
    if (r.project) {
      if (!groups.has(r.project)) groups.set(r.project, { secs: [], unmeasured: 0 });
      into.push(groups.get(r.project));
    }
    for (const g of into) {
      if (secs === null) g.unmeasured += 1;
      else g.secs.push(secs);
    }
  }
  const stats = (g) => ({
    ...doraStats(g.secs), unmeasured_n: g.unmeasured,
    basis: TICKET_TO_MERGE_BASIS, evidence: TICKET_TO_MERGE_EVIDENCE,
  });
  return { by_project: new Map([...groups].map(([p, g]) => [p, stats(g)])), none: stats({ secs: [], unmeasured: 0 }), total: stats(all) };
}
