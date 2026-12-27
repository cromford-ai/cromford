// prepush-red routes — BH-11803: how many heads a build pushed while its local
// pre-push gate was still red at the fix-round bound.
//
// NEW family (test/route-table.d/bh-11803-prepush-red.txt), behind the main
// bearer like every jobs route. bin/pipeline-health.sh reads it once an hour
// (block `# >>> prepush red pushed (BH-11803)`) and writes one measurement line.
//
//   GET /api/prepush-red/count?days=<n>
//     -> 200 {days, since, projects:[{project, count, last_at}]}
//        days must be a positive integer (^[1-9][0-9]*$); anything else, or a
//        window older than the clock can express, is 400 (refused, never
//        clamped). No upper cap: the read is bounded by the index range on
//        stage_events(stage, created_at), not by the window.
//
// THE WRITER. `# >>> prepush gate` in bin/lib/rb/pr.sh, at the bound with
// prepush.at_bound=push, emits `LIVE prepush-red PREPUSH_RED_PUSHED <detail>`:
// one stage_events row (stage 'prepush-red') on the build's job. A build with
// no job is not counted, so a count is a floor, never a full census.
//
// ONE statement, served by idx_events_stage_created (stage, created_at), with
// the jobs row joined on its primary key. Grouped in SQL: the rows that come
// back are one per project, not one per event. Deterministic, no model.

import { d1Guarded, json } from "../lib/http.js";

export const PREPUSH_RED_STAGE = "prepush-red";

// Exported so the test EXPLAINs the statement that ships. ?1 = since.
export const PREPUSH_RED_COUNT_SQL = `SELECT j.project AS project, COUNT(*) AS n, MAX(e.created_at) AS last_at
  FROM stage_events e JOIN jobs j ON j.id = e.job_id
  WHERE e.stage = '${PREPUSH_RED_STAGE}' AND e.created_at >= ?1
  GROUP BY j.project ORDER BY j.project`;

const DAY_MS = 86400e3;

export const routes = [
  [
    "GET", "/api/prepush-red/count",
    async ({ env, url, t }) => {
      const raw = url.searchParams.get("days");
      if (raw === null || !/^[1-9][0-9]*$/.test(raw)) {
        return json(400, { error: "days must be a positive integer" });
      }
      const days = Number(raw);
      const sinceMs = Date.parse(t) - days * DAY_MS;
      const sinceDate = new Date(sinceMs);
      if (!Number.isFinite(sinceMs) || Number.isNaN(sinceDate.getTime())) {
        return json(400, { error: "days is past the oldest date the clock can express" });
      }
      const since = sinceDate.toISOString().replace(/\.\d{3}Z$/, "Z");
      return d1Guarded("jobs", async () => {
        const r = await env.DB.prepare(PREPUSH_RED_COUNT_SQL).bind(since).all();
        const projects = (r.results || []).map((row) => ({
          project: row.project, count: Number(row.n), last_at: row.last_at,
        }));
        return json(200, { days, since, projects });
      });
    },
  ],
];
