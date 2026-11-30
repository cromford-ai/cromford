// cg pending refusal routes — BH-10452 (BH-9555.2): a call-guard refusal while
// ready work was pending is a failure, and each one is a counter row
// (schema.d/202611301115-bh-10452-cg-pending-refusals.sql). The writer is
// bin/lib/cg-pending.sh cg_pending_refused; doc docs/STATE-STORES.md.
//
// POST /api/cg-pending-refusals {project, key?, gate?, fp?, box?}
//   project matches PROJECT_RE, key matches KEY_RE or is absent; gate, fp and
//   box are cut to cg_pending_refusals.text_max (120) characters. Else 400
//   {error:<field>}. The settings read, then ONE INSERT. -> 200 {ok:true, id}
// GET /api/cg-pending-refusals?project=<p>[&hours=<h>]
//   -> {project, hours, count, recent:[{key, gate, fp, box, at}]}
//   hours defaults to 24 (1..cg_pending_refusals.hours_max, 720). recent is
//   the newest cg_pending_refusals.recent_max (50) rows. The settings read
//   comes first (it sets the hours bound and the LIMIT); the count and the
//   rows run in parallel. 3 statements.
//
// SETTINGS ROWS (schema.d/202611301115-bh-10452-cg-pending-refusals.sql). Each
// is a positive integer; a missing or bad row is the code fallback below, and
// a row above its ceiling is the ceiling. The ceilings are the bounds of
// those knobs, not knobs: they keep a bad row from widening a scan or a row.
//   cg_pending_refusals.recent_max  50   ceiling RECENT_MAX_CEIL 500
//   cg_pending_refusals.hours_max   720  ceiling HOURS_MAX_CEIL 8760 (a year)
//   cg_pending_refusals.text_max    120  ceiling TEXT_MAX_CEIL 1000

import { json, d1Guarded } from "../lib/http.js";
import { settingsRows } from "../lib/settings-cache.js";

const PROJECT_RE = /^[a-z][a-z0-9-]{0,63}$/;
const KEY_RE = /^[A-Z]+-[0-9]+$/;
// Fallbacks of the settings rows (seeded with the same values), and the
// ceiling each row can never pass. See SETTINGS ROWS above.
const RECENT_MAX_DEFAULT = 50;
const RECENT_MAX_CEIL = 500;
const HOURS_MAX_DEFAULT = 720;
const HOURS_MAX_CEIL = 8760;
const TEXT_MAX_DEFAULT = 120;
const TEXT_MAX_CEIL = 1000;
const HOURS_DEFAULT = 24;

const bad = (field) => json(400, { error: field });
const textOf = (v, max) => (typeof v === "string" ? v.slice(0, max) : null);
const optText = (v) => v === undefined || v === null || typeof v === "string";

// knob(byKey, key, fallback, ceil): the row as a positive integer capped at
// ceil, else the fallback.
const knob = (byKey, key, fallback, ceil) => {
  const r = byKey.get(key);
  const v = r ? String(r.value) : "";
  return /^\d+$/.test(v) && Number(v) >= 1 ? Math.min(Number(v), ceil) : fallback;
};

// The statements the routes run, exported for the EXPLAIN test.
export const SQL = {
  insert: `INSERT INTO cg_pending_refusals (project, key, gate, fp, box, at) VALUES (?1, ?2, ?3, ?4, ?5, ?6)`,
  count: `SELECT count(*) AS n FROM cg_pending_refusals WHERE project=?1 AND at >= ?2`,
  recent: `SELECT key, gate, fp, box, at FROM cg_pending_refusals
            WHERE project=?1 AND at >= ?2 ORDER BY at DESC LIMIT ?3`,
};

export const routes = [
  // ── POST /api/cg-pending-refusals — one refusal with work pending ─────────
  [
    "POST", "/api/cg-pending-refusals",
    async ({ env, t, body }) => {
      const b = body && typeof body === "object" ? body : {};
      if (typeof b.project !== "string" || !PROJECT_RE.test(b.project)) return bad("project");
      if (!(b.key === undefined || b.key === null || (typeof b.key === "string" && KEY_RE.test(b.key)))) return bad("key");
      for (const f of ["gate", "fp", "box"]) if (!optText(b[f])) return bad(f);
      return d1Guarded("cg_pending_refusals", async () => {
        const { byKey } = await settingsRows(env);
        const tmax = knob(byKey, "cg_pending_refusals.text_max", TEXT_MAX_DEFAULT, TEXT_MAX_CEIL);
        const r = await env.DB.prepare(SQL.insert)
          .bind(b.project, b.key || null, textOf(b.gate, tmax), textOf(b.fp, tmax), textOf(b.box, tmax), t).run();
        const id = r && r.meta && r.meta.last_row_id !== undefined ? Number(r.meta.last_row_id) : null;
        return json(200, { ok: true, id });
      });
    },
  ],

  // ── GET /api/cg-pending-refusals — a project's recent refusals ───────────
  [
    "GET", "/api/cg-pending-refusals",
    async ({ env, url }) => {
      const project = url.searchParams.get("project");
      if (typeof project !== "string" || !PROJECT_RE.test(project)) return bad("project");
      const hq = url.searchParams.get("hours");
      if (hq !== null && (!/^\d+$/.test(hq) || Number(hq) < 1)) return bad("hours");
      return d1Guarded("cg_pending_refusals", async () => {
        const { byKey } = await settingsRows(env);
        const hmax = knob(byKey, "cg_pending_refusals.hours_max", HOURS_MAX_DEFAULT, HOURS_MAX_CEIL);
        if (hq !== null && Number(hq) > hmax) return bad("hours");
        const hours = hq === null ? Math.min(HOURS_DEFAULT, hmax) : Number(hq);
        const since = new Date(Date.now() - hours * 3600 * 1000).toISOString().replace(/\.\d{3}Z$/, "Z");
        const max = knob(byKey, "cg_pending_refusals.recent_max", RECENT_MAX_DEFAULT, RECENT_MAX_CEIL);
        const [cnt, recent] = await Promise.all([
          env.DB.prepare(SQL.count).bind(project, since).first(),
          env.DB.prepare(SQL.recent).bind(project, since, max).all(),
        ]);
        return json(200, { project, hours, count: cnt ? Number(cnt.n) : 0, recent: recent.results || [] });
      });
    },
  ],
];
