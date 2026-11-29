// break-it-daily — BH-10593 (BH-10211 scope 3): the pure half of GET
// /api/metrics/break-it. The day check, the one SELECT, the fold. No clock:
// the route passes its `t` in.
//
// The count: the lead verdict rows (verdicts.source='lead', written by
// bin/lead-review-land.sh through bin/lead-verdict.sh) created on one UTC day,
// by their break_it word (BREAK_IT_RE in routes/verdicts.js):
//   clean          -> clean
//   failed:<k>     -> failed (k summed into failed_cases)
//   could-not-run  -> could_not_run
//   NULL           -> none (break-it skipped, off, or the lane never ran)
// tiered_none = the `none` rows whose review_tier is medium or high: the rows
// break-it should have run on and recorded nothing. That is the silent-lane number.
// Note: docs/notes/2026-11-28-BH-10593-break-it-shadow.md.

import { dayWindow } from "./daily-digest/shape.js";

// {win} or {error}. A bad day is an error before any read.
export function parseDay(q, nowIso) {
  const win = dayWindow(q.get("day"), nowIso);
  if (!win) return { error: "day must be YYYY-MM-DD, a real date, not after today UTC" };
  return { win };
}

// One statement: a range on idx_verdicts_created (created_at), grouped by tier and kind.
export function breakItDailySql() {
  return `SELECT COALESCE(review_tier, 'none') AS tier,
       CASE WHEN break_it IS NULL THEN 'none'
            WHEN break_it LIKE 'failed:%' THEN 'failed'
            ELSE break_it END AS kind,
       COUNT(*) AS n,
       SUM(CASE WHEN break_it LIKE 'failed:%' THEN CAST(substr(break_it, 8) AS INTEGER) ELSE 0 END) AS cases
  FROM verdicts
 WHERE created_at >= ?1 AND created_at < ?2 AND source = 'lead'
 GROUP BY 1, 2`;
}

const KIND_KEY = { clean: "clean", failed: "failed", "could-not-run": "could_not_run", none: "none" };

export function foldBreakIt(rows) {
  const kinds = { clean: 0, failed: 0, could_not_run: 0, none: 0 };
  let lead_rows = 0, failed_cases = 0, tiered_none = 0;
  for (const r of rows || []) {
    const n = Number(r.n) || 0;
    lead_rows += n;
    // A word outside the set cannot be written (verdicts.js refuses it); count it as none.
    const k = KIND_KEY[r.kind] || "none";
    kinds[k] += n;
    if (k === "failed") failed_cases += Number(r.cases) || 0;
    if (k === "none" && (r.tier === "medium" || r.tier === "high")) tiered_none += n;
  }
  return { lead_rows, kinds, failed_cases, tiered_none };
}
