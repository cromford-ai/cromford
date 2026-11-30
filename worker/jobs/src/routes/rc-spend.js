// rc-spend route — BH-10764: what the fleet spent on calls that ended badly.
//
// GET /api/metrics/rc-spend?since=<iso>&until=<iso>[&rc=<int>]
// One grouped read over cost_rows: the rows with a non-zero rc in
// [since, until), grouped by project, stage, rc and the `end=` reason the
// cost row's note carries (bin/agent-call.sh appends `end=<reason>` from
// bin/lib/cli-end-reason.sh as the last note field on a claude row with a
// non-zero rc). A note with no `end=` groups under reason null.
// Reader: bin/rc1-spend-alert.sh (daily, rc=1).
//
// NOTHING THE CALLER SENDS IS INTERPOLATED INTO SQL. The SQL text is two
// literals; since, until, rc, the reason length and the limit are binds. The ts range is served
// by idx_cost_rows_ts (schema.d/202610141900-bh-6727-d1-read-indexes.sql);
// test/rc-spend.bh-10764.test.js asserts that plan on 70,000 seeded rows.
// Hot store only: the window cap (a knob) keeps the read inside the hot
// store's days.

import { json, overloadGuardedRoute } from "../lib/http.js";
import { str, ensureColumns, strictInt } from "../lib/core.js";

const ISO_RE = /^\d{4}-\d{2}-\d{2}T[0-9:.]+Z$/;
const INT_RE = /^-?\d{1,9}$/;

// Knobs (settings rows, seeded by
// worker/jobs/schema.d/202611291200-bh-10764-rc-spend-knobs.sql), read with
// one statement per request. Each constant below is ONLY the documented code
// fallback for its row, used when the row is missing or not a positive
// integer inside its bounds.
// Fallback for settings metrics.rc_spend.group_cap: the most groups one answer
// carries. The read fetches one more, so `truncated` is measured, not guessed.
export const RC_SPEND_GROUP_CAP = 200;
// Fallback for settings metrics.rc_spend.max_window_days: the longest window
// one read may cover, so the ts range stays selective.
export const RC_SPEND_MAX_WINDOW_DAYS = 8;
export const RC_SPEND_MAX_WINDOW_MS = RC_SPEND_MAX_WINDOW_DAYS * 86400e3;
// Fallback for settings metrics.rc_spend.reason_max_chars: the most characters
// of the `end=` reason one group key keeps.
export const RC_SPEND_REASON_MAX_CHARS = 160;

// key -> [fallback, min, max]
const KNOBS = {
  "metrics.rc_spend.group_cap": [RC_SPEND_GROUP_CAP, 1, 5000],
  "metrics.rc_spend.max_window_days": [RC_SPEND_MAX_WINDOW_DAYS, 1, 31],
  "metrics.rc_spend.reason_max_chars": [RC_SPEND_REASON_MAX_CHARS, 8, 2000],
};
const KNOB_SQL = `SELECT key, value FROM settings WHERE key IN (${Object.keys(KNOBS).map(() => "?").join(",")})`;

export const RC_SPEND_KNOB_FALLBACKS = Object.freeze({
  groupCap: RC_SPEND_GROUP_CAP,
  maxWindowDays: RC_SPEND_MAX_WINDOW_DAYS,
  reasonMaxChars: RC_SPEND_REASON_MAX_CHARS,
});

// rcSpendKnobs(env) — ONE settings statement. A missing, non-integer or
// out-of-bounds row uses its fallback. An unreadable settings table uses all
// fallbacks (the read limits stay bounded either way).
export async function rcSpendKnobs(env) {
  const v = {};
  try {
    const { results } = await env.DB.prepare(KNOB_SQL).bind(...Object.keys(KNOBS)).all();
    for (const r of results || []) v[r.key] = r.value;
  } catch { /* fallbacks below */ }
  const pick = (k) => {
    const [d, lo, hi] = KNOBS[k];
    const n = strictInt(v[k]);
    return n !== null && n >= lo && n <= hi ? n : d;
  };
  return {
    groupCap: pick("metrics.rc_spend.group_cap"),
    maxWindowDays: pick("metrics.rc_spend.max_window_days"),
    reasonMaxChars: pick("metrics.rc_spend.reason_max_chars"),
  };
}

const BASE_SQL = "SELECT project, stage, CAST(rc AS INTEGER) AS rc, CASE WHEN instr(note,'end=')>0 THEN substr(note, instr(note,'end=')+4, ?) ELSE NULL END AS reason, COUNT(*) AS calls, SUM(COALESCE(cost_usd,0)) AS usd FROM cost_rows WHERE ts >= ? AND ts < ? AND CAST(rc AS INTEGER) <> 0";
const TAIL_SQL = " GROUP BY 1,2,3,4 ORDER BY usd DESC LIMIT ?";

// rcSpendStatement(since, until, rc, knobs) — the one read and its binds. rc
// is a number or null (no rc filter). knobs defaults to the code fallbacks.
// The test EXPLAINs exactly this.
export function rcSpendStatement(since, until, rc, knobs = RC_SPEND_KNOB_FALLBACKS) {
  const { groupCap, reasonMaxChars } = knobs;
  if (rc === null) {
    return { sql: BASE_SQL + TAIL_SQL, binds: [reasonMaxChars, since, until, groupCap + 1] };
  }
  return { sql: BASE_SQL + " AND CAST(rc AS INTEGER) = ?" + TAIL_SQL, binds: [reasonMaxChars, since, until, rc, groupCap + 1] };
}

const isoOk = (s) => typeof s === "string" && ISO_RE.test(s) && !Number.isNaN(Date.parse(s));

export const routes = [
  [
    "GET", "/api/metrics/rc-spend",
    overloadGuardedRoute("cost_rows", async ({ env, url }) => {
      const q = url.searchParams;
      const since = str(q.get("since"), 64);
      const until = str(q.get("until"), 64);
      if (!isoOk(since)) return json(400, { error: "since must be an ISO UTC timestamp" });
      if (!isoOk(until)) return json(400, { error: "until must be an ISO UTC timestamp" });
      const span = Date.parse(until) - Date.parse(since);
      if (span <= 0) return json(400, { error: "until must be after since" });
      const knobs = await rcSpendKnobs(env);
      if (span > knobs.maxWindowDays * 86400e3) {
        return json(400, { error: `the window must be ${knobs.maxWindowDays} days or less` });
      }

      let rc = null;
      if (q.has("rc")) {
        const raw = String(q.get("rc")).trim();
        if (!INT_RE.test(raw)) return json(400, { error: "rc must be an integer" });
        rc = Number(raw);
      }

      await ensureColumns(env, "cost_rows");
      const st = rcSpendStatement(since, until, rc, knobs);
      const r = await env.DB.prepare(st.sql).bind(...st.binds).all();
      const rows = (r && r.results) || [];
      const groups = rows.slice(0, knobs.groupCap).map((g) => ({
        project: g.project ?? null,
        stage: g.stage ?? null,
        rc: g.rc === null || g.rc === undefined ? null : Number(g.rc),
        reason: g.reason ?? null,
        calls: Number(g.calls) || 0,
        usd: Number(g.usd) || 0,
      }));
      return json(200, { since, until, rc, groups, truncated: rows.length > knobs.groupCap });
    }),
  ],
];
