// mr-red-charges routes — BH-9543 (BH-9532.4, C5 of #9532): the outcome
// judge's reads of mr_red_actions (schema.d/202611111407-bh-9532-mr-red.sql;
// indexes in schema.d/202611111411-bh-9532-4-mr-red-judge.sql).
//
// GET /api/mr-red/charges?days=1..90 (default 30)
//   the judge's charges per UTC day, newest day first: {ok, days: [{day,
//   minutes, rows, returned, lessons}]}. Only rows with charged_minutes > 0
//   count. One statement (ix_mr_red_actions_charged).
// GET /api/mr-red/table?sort=time|repo|lever|state|charge&dir=asc|desc
//   &cursor=&limit=1..100 (default 25)
//   the Actions panel of /staff/mr-red (console-ui/src/screens/staff/
//   agent-mr-red.js): the rows in the server order the header click picked,
//   keyset paged. ORDER BY <col> <dir>, created_at <dir>, id <dir> (sort=time
//   is created_at, id). cursor = base64url of JSON [value, created_at, id] of
//   the last row; a cursor whose value type is not the sort's is 400 cursor.
//   Each action is the C0 row minus evidence_json, plus evidence reduced to
//   the drawer's keys (EVIDENCE_KEYS), each string clipped to CLIP_CHARS,
//   each array to CLIP_ITEMS entries, and the row to ROW_EVIDENCE_MAX
//   serialized characters (evidence.clipped = true when anything was cut).
//   GET /api/mr-red/actions (C0) still returns the whole row.
// Note: docs/notes/2026-11-28-BH-9543-mr-red-judge.md.

import { json, d1Guarded } from "../lib/http.js";

const TIME_RE = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/;
// Request- and response-shape bounds, as PAGE_MAX in mr-red.js: not operating
// limits. DAYS_MAX is what the panel's CHARGES list shows at most; the clip
// sizes keep one 25-row page under the 300 KB payload budget whatever a lever
// wrote (16 KB evidence a row, the C0 EVIDENCE_MAX).
const DAYS_DEFAULT = 30;
const DAYS_MAX = 90;
const PAGE_DEFAULT = 25;
const PAGE_MAX = 100;
const CLIP_CHARS = 2000;
const CLIP_ITEMS = 20;
const ROW_EVIDENCE_MAX = 8000;
const EVIDENCE_KEYS = ["statements", "row_counts", "verification_query", "test_changes", "run_url", "pr_url", "why",
  "returned", "lesson"];
// sort -> [column, value check]. The column text comes from this map, never
// from the request. time has no column of its own: created_at is the key.
const SORTS = {
  time: [null, (v) => typeof v === "string" && TIME_RE.test(v)],
  repo: ["repo", (v) => typeof v === "string" && /^[A-Za-z0-9_.-]{1,100}\/[A-Za-z0-9_.-]{1,100}$/.test(v)],
  lever: ["lever", (v) => typeof v === "string" && /^[a-z][a-z0-9_-]{0,39}$/.test(v)],
  state: ["state", (v) => typeof v === "string" && /^[a-z][a-z-]{0,39}$/.test(v)],
  charge: ["charged_minutes", (v) => Number.isInteger(v) && v >= 0],
};
const COLS = `id, action_key, fingerprint, project, repo, target_kind, target, lever, approach, dry_run, red_check,
  evidence_json, state, verified_red_at, verified_green_at, green_since, cleared_at, returned_at, charged_minutes,
  created_at, updated_at`;

const bad = (field) => json(400, { error: field });

export const SQL = {
  charges: `SELECT substr(created_at, 1, 10) AS day, SUM(charged_minutes) AS minutes, COUNT(*) AS rows,
              SUM(returned_at IS NOT NULL) AS returned,
              SUM(json_extract(evidence_json, '$.lesson') IS NOT NULL) AS lessons
            FROM mr_red_actions WHERE charged_minutes > 0 AND created_at >= ?1
            GROUP BY day ORDER BY day DESC`,
};

// tableQuery(sort, dir, cursor, n) -> { sql, binds }: one SELECT of n rows in
// the sort's order, after the cursor row when one is given.
export function tableQuery(sort, dir, cursor, n) {
  const col = SORTS[sort][0];
  const d = dir === "asc" ? "ASC" : "DESC";
  const keys = col ? [col, "created_at", "id"] : ["created_at", "id"];
  const binds = [];
  let where = "";
  if (cursor) {
    const vals = col ? cursor : cursor.slice(1);
    binds.push(...vals);
    where = ` WHERE (${keys.join(", ")}) ${d === "ASC" ? ">" : "<"} (${keys.map((_, i) => `?${i + 1}`).join(", ")})`;
  }
  binds.push(n);
  // sql-ident-ok: keys and d come from SORTS and a two-value switch, never the request
  const sql = `SELECT ${COLS} FROM mr_red_actions${where} ORDER BY ${keys.map((k) => `${k} ${d}`).join(", ")}
    LIMIT ?${binds.length}`;
  return { sql, binds };
}

// clip(v, budget) -> [value, used, cut]: v with each string cut to CLIP_CHARS
// and to what is left of the row budget, each array to CLIP_ITEMS.
function clip(v, left) {
  if (typeof v === "string") {
    let s = v.slice(0, Math.min(CLIP_CHARS, Math.max(0, left)));
    while (s.length && JSON.stringify(s).length > left) s = s.slice(0, Math.floor(s.length / 2));
    return [s, JSON.stringify(s).length, s.length < v.length];
  }
  if (Array.isArray(v)) {
    const out = []; let used = 2; let cut = v.length > CLIP_ITEMS;
    for (const x of v.slice(0, CLIP_ITEMS)) {
      const [c, u, k] = clip(x, left - used);
      out.push(c); used += u + 1; cut = cut || k;
    }
    return [out, used, cut];
  }
  if (v !== null && typeof v === "object") {
    const out = {}; let used = 2; let cut = false;
    for (const [k, x] of Object.entries(v)) {
      const [c, u, kk] = clip(x, left - used - k.length - 4);
      out[k] = c; used += u + k.length + 4; cut = cut || kk;
    }
    return [out, used, cut];
  }
  return [v, JSON.stringify(v ?? null).length, false];
}

export function reduceEvidence(text) {
  let e;
  try { e = JSON.parse(text); } catch { e = {}; }
  if (e === null || typeof e !== "object" || Array.isArray(e)) e = {};
  const picked = {};
  for (const k of EVIDENCE_KEYS) if (e[k] !== undefined) picked[k] = e[k];
  const [out, , cut] = clip(picked, ROW_EVIDENCE_MAX);
  if (cut) out.clipped = true;
  return out;
}

const rowOut = (r) => {
  const { evidence_json: e, ...rest } = r;
  return { ...rest, evidence: reduceEvidence(e) };
};

function decodeCursor(s, sort) {
  let v;
  try {
    if (!/^[A-Za-z0-9_-]{1,600}$/.test(s)) return null;
    v = JSON.parse(new TextDecoder().decode(Uint8Array.from(atob(s.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0))));
  } catch { return null; }
  if (!Array.isArray(v) || v.length !== 3) return null;
  if (!SORTS[sort][1](v[0]) || typeof v[1] !== "string" || !TIME_RE.test(v[1]) || !Number.isInteger(v[2])) return null;
  return v;
}
function encodeCursor(r, sort) {
  const col = SORTS[sort][0];
  const raw = JSON.stringify([col ? r[col] : r.created_at, r.created_at, r.id]);
  return btoa(String.fromCharCode(...new TextEncoder().encode(raw))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

export const routes = [
  // ── GET /api/mr-red/charges — the judge's charges per UTC day ──────────────
  [
    "GET", "/api/mr-red/charges",
    async ({ env, t, url }) => {
      const dq = url.searchParams.get("days");
      if (dq !== null && !/^\d{1,3}$/.test(dq)) return bad("days");
      const days = dq === null ? DAYS_DEFAULT : Number(dq);
      if (days < 1 || days > DAYS_MAX) return bad("days");
      const since = `${new Date(Date.parse(`${t.slice(0, 10)}T00:00:00Z`) - (days - 1) * 86400e3).toISOString().slice(0, 10)}T00:00:00Z`;
      return d1Guarded("mr_red_actions", async () => {
        const { results } = await env.DB.prepare(SQL.charges).bind(since).all();
        const out = (results || []).map((r) => ({
          day: r.day, minutes: Number(r.minutes), rows: Number(r.rows), returned: Number(r.returned),
          lessons: Number(r.lessons),
        }));
        return json(200, { ok: true, days: out, since });
      });
    },
  ],

  // ── GET /api/mr-red/table — the Actions panel: server sort, keyset cursor ──
  [
    "GET", "/api/mr-red/table",
    async ({ env, url }) => {
      const q = (k) => url.searchParams.get(k);
      const sort = q("sort") ?? "time";
      if (!Object.hasOwn(SORTS, sort)) return bad("sort");
      const dir = q("dir") ?? "desc";
      if (dir !== "asc" && dir !== "desc") return bad("dir");
      const lq = q("limit");
      if (lq !== null && !/^\d{1,3}$/.test(lq)) return bad("limit");
      const limit = lq === null ? PAGE_DEFAULT : Number(lq);
      if (limit < 1 || limit > PAGE_MAX) return bad("limit");
      const cq = q("cursor");
      let cursor = null;
      if (cq !== null) {
        cursor = decodeCursor(cq, sort);
        if (cursor === null) return bad("cursor");
      }
      return d1Guarded("mr_red_actions", async () => {
        const { sql, binds } = tableQuery(sort, dir, cursor, limit + 1);
        const { results } = await env.DB.prepare(sql).bind(...binds).all();
        const rows = (results || []).slice(0, limit);
        const more = (results || []).length > limit;
        const tail = rows[rows.length - 1];
        return json(200, {
          ok: true, actions: rows.map(rowOut), next_cursor: more && tail ? encodeCursor(tail, sort) : null, sort, dir,
        });
      });
    },
  ],
];
