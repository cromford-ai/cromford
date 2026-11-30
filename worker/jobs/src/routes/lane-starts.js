// lane-starts routes — BH-10421: one row per lane start, event or timer. The
// table is lane_starts (schema.d/202611292141-bh-10421-lane-starts.sql).
//
//   POST /api/lane-starts          record one start (bin/lib/lane-starts.sh ls_record)
//   GET  /api/lane-starts/report   the event share and missed count of one UTC day
//
// POST {project, lane, source, box?, missed?}. lane ^[a-z0-9._-]{1,64}$;
// project the same, or '-' for a fleet lane; source event|timer; box absent,
// null or ^[A-Za-z0-9._-]{1,128}$; missed absent, null, 0 or 1. An event start
// stores missed NULL (absent) or 0: only a timer start can be a missed event.
// A bad field is 400 {error:<field>} and writes nothing. 1 INSERT, stamped with
// the worker clock. 200 {ok:true}.
//
// GET ?day=YYYY-MM-DD[&project=p]. day defaults to the worker clock's UTC day.
// ONE aggregate over [day, day+1) grouped by (project, lane, source), with the
// project filter (idx_lane_starts_proj_at) or without it (idx_lane_starts_at),
// both covering. The cap is the settings row lane_starts.report_rows_max, read
// from the per-isolate settings snapshot (lib/settings-cache.js), so the
// report is one D1 statement on a warm isolate. 200 {day, project, lanes:[{project,
// lane, starts, event, timer, event_share, missed}], totals:{starts, event,
// timer, event_share, missed}, truncated, as_of}. event_share is event/starts
// (4 decimals), null with 0 starts. missed is the count of rows with missed=1,
// null when no row of the lane has a known value.
// A missing table is 503 schema not applied (d1Guarded). D1 has no RLS. Both
// routes sit behind the HARNESS_SECRET bearer (not in OPEN_FAMILIES).

import { json, d1Guarded } from "../lib/http.js";
import { settingsRows } from "../lib/settings-cache.js";

const TABLE = "lane_starts";
const LANE_RE = /^[a-z0-9._-]{1,64}$/;
const BOX_RE = /^[A-Za-z0-9._-]{1,128}$/;
const DAY_RE = /^\d{4}-\d{2}-\d{2}$/;
const SOURCES = new Set(["event", "timer"]);
// Fallback only: the row is lane_starts.report_rows_max (the schema fragment
// above seeds it). The range a row value must be in to count.
const ROWS_MAX_DEF = 2000;
const ROWS_MAX_MIN = 1, ROWS_MAX_MAX = 100000;

export const INSERT_SQL =
  "INSERT INTO lane_starts (project, lane, source, box, missed, started_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6)";
const AGG = "SELECT project, lane, source, COUNT(*) AS n, SUM(missed) AS missed, COUNT(missed) AS known FROM lane_starts";
const GROUP = "GROUP BY project, lane, source ORDER BY project, lane, source";
// ?1 project ?2 day start ?3 next day start ?4 row limit
export const PROJECT_REPORT_SQL = `${AGG} WHERE project = ?1 AND started_at >= ?2 AND started_at < ?3 ${GROUP} LIMIT ?4`;
// ?1 day start ?2 next day start ?3 row limit
// INDEXED BY: with ANALYZE stats the planner can pick a skip-scan of
// idx_lane_starts_proj_at (one seek per project); the started_at index is one
// range seek, and the plan stays the same with or without stats.
export const FLEET_REPORT_SQL = `${AGG} INDEXED BY idx_lane_starts_at WHERE started_at >= ?1 AND started_at < ?2 ${GROUP} LIMIT ?3`;

const bad = (field) => json(400, { error: field });
const isObj = (v) => v !== null && typeof v === "object" && !Array.isArray(v);
const projectOk = (p) => typeof p === "string" && (p === "-" || LANE_RE.test(p));

// settingInt(env, key, def, min, max) — the row's integer, else def.
async function settingInt(env, key, def, min, max) {
  const snap = await settingsRows(env);
  const row = snap.byKey.get(key);
  const v = row && row.value !== null && row.value !== undefined ? String(row.value) : "";
  if (!/^\d{1,9}$/.test(v)) return def;
  const n = Number(v);
  return n >= min && n <= max ? n : def;
}

// The first 400 field of a POST body, or null.
export function badField(b) {
  if (typeof b.lane !== "string" || !LANE_RE.test(b.lane)) return "lane";
  if (!projectOk(b.project)) return "project";
  if (!SOURCES.has(b.source)) return "source";
  if (b.box !== undefined && b.box !== null && (typeof b.box !== "string" || !BOX_RE.test(b.box))) return "box";
  if (b.missed !== undefined && b.missed !== null && b.missed !== 0 && b.missed !== 1) return "missed";
  return null;
}

// The stored missed: NULL when unknown; an event start is never a miss.
export function missedOf(source, missed) {
  if (missed === undefined || missed === null) return null;
  return source === "event" ? 0 : missed;
}

// A day that is a real calendar date -> [start, next day start], else null.
export function dayRange(day) {
  if (typeof day !== "string" || !DAY_RE.test(day)) return null;
  const ms = Date.parse(`${day}T00:00:00Z`);
  if (!Number.isFinite(ms)) return null;
  const iso = (x) => new Date(x).toISOString().replace(/\.\d{3}Z$/, "Z");
  const start = iso(ms);
  if (start.slice(0, 10) !== day) return null;
  return [start, iso(ms + 86400000)];
}

const shareOf = (event, starts) => (starts > 0 ? Math.round((event / starts) * 10000) / 10000 : null);

// rows (grouped by project, lane, source, in that order) -> {lanes, totals,
// truncated}. cap is the most (project, lane) rows kept.
export function summarize(rows, cap) {
  const byLane = new Map();
  for (const r of rows) {
    const k = `${r.project}\u0000${r.lane}`;
    let l = byLane.get(k);
    if (!l) {
      l = { project: r.project, lane: r.lane, starts: 0, event: 0, timer: 0, missedSum: 0, known: 0 };
      byLane.set(k, l);
    }
    const n = Number(r.n) || 0;
    l.starts += n;
    if (r.source === "event") l.event += n; else l.timer += n;
    l.missedSum += Number(r.missed) || 0;
    l.known += Number(r.known) || 0;
  }
  const all = [...byLane.values()];
  const truncated = all.length > cap;
  const kept = all.slice(0, cap);
  const t = { starts: 0, event: 0, timer: 0, missedSum: 0, known: 0 };
  const lanes = kept.map((l) => {
    for (const f of Object.keys(t)) t[f] += l[f];
    return {
      project: l.project, lane: l.lane, starts: l.starts, event: l.event, timer: l.timer,
      event_share: shareOf(l.event, l.starts), missed: l.known > 0 ? l.missedSum : null,
    };
  });
  return {
    lanes,
    totals: { starts: t.starts, event: t.event, timer: t.timer, event_share: shareOf(t.event, t.starts), missed: t.known > 0 ? t.missedSum : null },
    truncated,
  };
}

export const routes = [
  // ── POST /api/lane-starts — record one lane start ─────────────────────────
  [
    "POST", "/api/lane-starts",
    async ({ env, t, body }) => {
      const b = isObj(body) ? body : {};
      const why = badField(b);
      if (why) return bad(why);
      return d1Guarded(TABLE, async () => {
        await env.DB.prepare(INSERT_SQL)
          .bind(b.project, b.lane, b.source, b.box ?? null, missedOf(b.source, b.missed), t).run();
        return json(200, { ok: true });
      });
    },
  ],

  // ── GET /api/lane-starts/report — one UTC day ─────────────────────────────
  [
    "GET", "/api/lane-starts/report",
    async ({ env, t, url }) => {
      const q = url.searchParams;
      const day = q.has("day") ? q.get("day") : t.slice(0, 10);
      const range = dayRange(day);
      if (!range) return bad("day");
      const project = q.has("project") ? q.get("project") : null;
      if (project !== null && !projectOk(project)) return bad("project");
      return d1Guarded(TABLE, async () => {
        const cap = await settingInt(env, "lane_starts.report_rows_max", ROWS_MAX_DEF, ROWS_MAX_MIN, ROWS_MAX_MAX);
        // Each (project, lane) is at most 2 rows (event, timer): cap*2+1 rows
        // always hold cap+1 lanes when there are more than cap.
        const limit = cap * 2 + 1;
        const stmt = project !== null
          ? env.DB.prepare(PROJECT_REPORT_SQL).bind(project, range[0], range[1], limit)
          : env.DB.prepare(FLEET_REPORT_SQL).bind(range[0], range[1], limit);
        const res = await stmt.all();
        const s = summarize((res && res.results) || [], cap);
        return json(200, { day, project, lanes: s.lanes, totals: s.totals, truncated: s.truncated, as_of: t });
      });
    },
  ],
];
