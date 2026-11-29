// break-it daily route — BH-10593 (BH-10211 scope 3): the lead verdict rows of
// one UTC day, counted by break-it result kind. Read by bin/daily-digest.sh
// (step 7f) into the digest's "Break-it on <day>" line, so a silent lane shows.
//
// NEW family (test/route-table.d/bh-10593-break-it-daily.txt).
//   GET /api/metrics/break-it?day=YYYY-MM-DD
//     -> 200 {ok:true, day, from, to, lead_rows,
//             kinds:{clean, failed, could_not_run, none}, failed_cases, tiered_none}
//     -> 400 {error} on a bad day, before any read.
// Read-only. review_tier and break_it are added columns
// (lib/core.d/0000-added-columns.js), so ensureTable + ensureColumns run before
// the read. A thrown read is not caught into a 200. The SQL is in lib/break-it-daily.js.

import { json, overloadGuardedRoute } from "../lib/http.js";
import { ensureColumns, ensureTable } from "../lib/core.js";
import { parseDay, breakItDailySql, foldBreakIt } from "../lib/break-it-daily.js";

export const routes = [
  [
    "GET", "/api/metrics/break-it",
    overloadGuardedRoute("verdicts", async ({ env, url, t }) => {
      const p = parseDay(url.searchParams, t);
      if (p.error) return json(400, { error: p.error });
      await ensureTable(env, "verdicts");
      await ensureColumns(env, "verdicts");
      const res = await env.DB.prepare(breakItDailySql()).bind(p.win.from, p.win.to).all();
      return json(200, { ok: true, day: p.win.day, from: p.win.from, to: p.win.to, ...foldBreakIt(res.results || []) });
    }),
  ],
];
