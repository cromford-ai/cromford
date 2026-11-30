// GitHub lane budget routes — BH-9595: each box pushes its per-lane GitHub
// REST call deltas per UTC hour; the gate in bin/lib/gh-lane-budget.sh reads
// the fleet sum back (schema.d/202611300442-bh-10958-gh-lane-budget.sql).
//
// POST /api/gh-lane-budget/spend {box, rows:[{hour, lane, calls}]}
//   box matches BOX_RE (no dot: a host address is never stored); each hour is
//   YYYY-MM-DDTHH, each lane LANE_RE, each calls an integer 1..CALLS_MAX. Any
//   bad row is a 400 {error:<field>} and nothing is written. An empty rows
//   array is 200 {ok:true, rows:0} with no statement. More rows than the
//   settings row gh.lane_budget.max_rows (fallback 500, ceiling 2000) is a 400
//   {error:'rows'}. Else ONE batch of upserts that ADD each delta to the
//   stored count, so two boxes that post for one (hour, lane) give the sum.
//   -> 200 {ok:true, rows:n}
// GET /api/gh-lane-budget[?hour=YYYY-MM-DDTHH]   (default: the current UTC hour)
//   -> {hour, total, lanes:[{lane, calls, share_pct}], as_of}
//   The hour rows and the settings rows are read in parallel: 2 statements.
//   share_pct is the row gh.lane_budget.<lane>.share_pct when it is an
//   integer 0..100, else SHARE_DEFAULT.

import { json, d1Guarded } from "../lib/http.js";
import { settingsRows } from "../lib/settings-cache.js";

const BOX_RE = /^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$/;
const HOUR_RE = /^\d{4}-\d{2}-\d{2}T\d{2}$/;
const LANE_RE = /^[A-Za-z0-9._-]{1,64}$/;
const CALLS_MAX = 100000;
// Fallback of the settings row gh.lane_budget.max_rows (seeded 500).
const MAX_ROWS_DEFAULT = 500;
// The ceiling a bad row can never pass.
const MAX_ROWS_CEIL = 2000;
// Fallback of the rows gh.lane_budget.<lane>.share_pct (a lane with no row).
const SHARE_DEFAULT = 10;

const bad = (field) => json(400, { error: field });

// The statements the GET and the POST run, exported for the EXPLAIN test.
export const SQL = {
  hour: `SELECT lane, calls FROM gh_lane_budget_spend WHERE hour=?1 ORDER BY lane`,
  upsert: `INSERT INTO gh_lane_budget_spend (hour, lane, calls, updated_at) VALUES (?1, ?2, ?3, ?4)
            ON CONFLICT(hour, lane) DO UPDATE SET calls = gh_lane_budget_spend.calls + excluded.calls,
              updated_at = excluded.updated_at`,
};

const maxRows = (byKey) => {
  const r = byKey.get("gh.lane_budget.max_rows");
  const v = r ? String(r.value).trim() : "";
  return /^\d+$/.test(v) && Number(v) >= 1 ? Math.min(Number(v), MAX_ROWS_CEIL) : MAX_ROWS_DEFAULT;
};

const shareOf = (byKey, lane) => {
  const r = byKey.get(`gh.lane_budget.${lane}.share_pct`);
  const v = r ? String(r.value).trim() : "";
  return /^\d+$/.test(v) && Number(v) <= 100 ? Number(v) : SHARE_DEFAULT;
};

// The first bad field of one row, or null.
const badRow = (r) => {
  if (!r || typeof r !== "object") return "rows";
  if (typeof r.hour !== "string" || !HOUR_RE.test(r.hour)) return "hour";
  if (typeof r.lane !== "string" || !LANE_RE.test(r.lane)) return "lane";
  if (!Number.isInteger(r.calls) || r.calls < 1 || r.calls > CALLS_MAX) return "calls";
  return null;
};

export const routes = [
  // ── POST /api/gh-lane-budget/spend — one box's per-lane deltas ────────────
  [
    "POST", "/api/gh-lane-budget/spend",
    async ({ env, t, body }) => {
      const b = body && typeof body === "object" ? body : {};
      if (typeof b.box !== "string" || !BOX_RE.test(b.box)) return bad("box");
      if (!Array.isArray(b.rows)) return bad("rows");
      for (const r of b.rows) { const f = badRow(r); if (f) return bad(f); }
      if (b.rows.length === 0) return json(200, { ok: true, rows: 0 });

      return d1Guarded("gh_lane_budget_spend", async () => {
        const { byKey } = await settingsRows(env);
        if (b.rows.length > maxRows(byKey)) return bad("rows");
        await env.DB.batch(b.rows.map((r) => env.DB.prepare(SQL.upsert).bind(r.hour, r.lane, r.calls, t)));
        return json(200, { ok: true, rows: b.rows.length });
      });
    },
  ],

  // ── GET /api/gh-lane-budget — the fleet spend of one hour per lane ────────
  [
    "GET", "/api/gh-lane-budget",
    async ({ env, t, url }) => {
      const q = url.searchParams.get("hour");
      const hour = q === null ? String(t).slice(0, 13) : q;
      if (!HOUR_RE.test(hour)) return bad("hour");

      return d1Guarded("gh_lane_budget_spend", async () => {
        const [rows, { byKey }] = await Promise.all([
          env.DB.prepare(SQL.hour).bind(hour).all(),
          settingsRows(env),
        ]);
        let total = 0;
        const lanes = (rows.results || []).map((r) => {
          const calls = Number(r.calls);
          total += calls;
          return { lane: r.lane, calls, share_pct: shareOf(byKey, r.lane) };
        });
        return json(200, { hour, total, lanes, as_of: t });
      });
    },
  ],
];
