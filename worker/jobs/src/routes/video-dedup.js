// video-dedup route — BH-8846: did the fleet pay twice for one video?
//
// GET /api/metrics/video-dedup[?day=YYYY-MM-DD]   (default: yesterday, UTC)
//   200 {day, requests, distinct, ratio, repeated, worst: {unit, requests} | null}
//   400 on a day that is not a calendar day.
// A request is one Deepgram call that was billed: a cost row of stage
// video-transcript with row_source vendor (bin/lib/video-ledger.sh vl_cost_row).
// A long video makes one call per step, so the unit is `media=<key> step=<n>`,
// the note without its billed seconds. ratio = requests / distinct units, null
// on a day with no request. repeated = the units with more than one request.
// The once-ledger cannot answer this: it holds one row per media key.
// Reader: bin/video-dedup-audit.sh (nightly).
//
// The read is one stage and one day through idx_cost_rows_stage_ts, which
// ensureColumns creates (ADDED_INDEXES); test/video-dedup.bh-8846.test.js
// asserts that plan at the seeded volume. Hot store only.

import { json, overloadGuardedRoute } from "../lib/http.js";
import { ensureColumns } from "../lib/core.js";

export const VIDEO_DEDUP_SQL = `SELECT COUNT(*) AS units, SUM(n) AS requests, SUM(n > 1) AS repeated, MAX(n) AS worst_n, unit AS worst
FROM (SELECT substr(note, 1, instr(note || ' billed_s=', ' billed_s=') - 1) AS unit, COUNT(*) AS n
      FROM cost_rows
      WHERE stage = 'video-transcript' AND ts >= ?1 AND ts < ?2 AND row_source = 'vendor'
      GROUP BY unit)`;

const DAY_MS = 86400e3;
const dayOf = (ms) => new Date(ms).toISOString().slice(0, 10);
const isDay = (s) => /^\d{4}-\d{2}-\d{2}$/.test(s) && !Number.isNaN(Date.parse(s)) && dayOf(Date.parse(s)) === s;

export const routes = [
  [
    "GET", "/api/metrics/video-dedup",
    overloadGuardedRoute("cost_rows", async ({ env, url, t }) => {
      const day = url.searchParams.get("day") ?? dayOf(Date.parse(t) - DAY_MS);
      if (!isDay(day)) return json(400, { error: "day must be YYYY-MM-DD" });
      await ensureColumns(env, "cost_rows");
      const r = await env.DB.prepare(VIDEO_DEDUP_SQL)
        .bind(`${day}T00:00:00Z`, `${dayOf(Date.parse(day) + DAY_MS)}T00:00:00Z`).first();
      const distinct = Number(r?.units) || 0;
      const requests = Number(r?.requests) || 0;
      return json(200, {
        day, requests, distinct,
        ratio: distinct ? requests / distinct : null,
        repeated: Number(r?.repeated) || 0,
        worst: distinct ? { unit: r.worst, requests: Number(r.worst_n) } : null,
      });
    }),
  ],
];
