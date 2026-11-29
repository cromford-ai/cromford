// human verdict auth daily route — BH-10595 (BH-10211 scope 6): the human
// verdict rows of one UTC day, counted by the auth the worker recorded. Read by
// bin/daily-digest.sh (step 7g) into the digest's "Human verdicts on <day>"
// line, so a human row written with only the lead token shows with its writer.
//
// NEW family (test/route-table.d/bh-10595-human-verdict-auth-daily.txt).
//   GET /api/metrics/human-verdict-auth?day=YYYY-MM-DD
//     -> 200 {ok:true, day, from, to, human_rows,
//             auth:{human_token, lead_token, other},
//             lead_token_by_reviewer:[{reviewer, repo, n}]}
//     -> 400 {error} on a bad day, before any read.
// Read-only. auth is an added column (lib/core.d/0000-added-columns.js), so
// ensureTable + ensureColumns run before the read. A thrown read is not caught
// into a 200. The SQL is in lib/human-verdict-auth-daily.js.

import { json, overloadGuardedRoute } from "../lib/http.js";
import { ensureColumns, ensureTable } from "../lib/core.js";
import { parseDay, humanVerdictAuthSql, foldHumanVerdictAuth } from "../lib/human-verdict-auth-daily.js";

export const routes = [
  [
    "GET", "/api/metrics/human-verdict-auth",
    overloadGuardedRoute("verdicts", async ({ env, url, t }) => {
      const p = parseDay(url.searchParams, t);
      if (p.error) return json(400, { error: p.error });
      await ensureTable(env, "verdicts");
      await ensureColumns(env, "verdicts");
      const res = await env.DB.prepare(humanVerdictAuthSql()).bind(p.win.from, p.win.to).all();
      return json(200, { ok: true, day: p.win.day, from: p.win.from, to: p.win.to, ...foldHumanVerdictAuth(res.results || []) });
    }),
  ],
];
