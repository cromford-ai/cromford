// box failover routes — BH-10454 (BH-9594.4): the per-project failover order
// (schema.d/202611282043-bh-10454-box-failover.sql). The lane
// box-failover-refresh (bin/box-failover-refresh.sh) reads the list form each
// minute and writes state/box-failover.json, which bin/box-for.sh reads. With
// 2+ rows, a project skips a box whose box_cred_health counter
// (routes/box-read-failures.js, the BH-9594 contract) reached BOX_FAILOVER_N.
// Doc: docs/ACCOUNT-ROUTING.md.
//
// GET /api/box-failover?project=<p>
//   -> {project, order:[{rank, box, updated_at, health:[{cred_class,
//   consecutive, last_status, last_failure_at, last_ok_at}]}]}
//   Two reads in parallel, no settings read: 2 statements. A project with no
//   order answers order []. An empty or bad project is a 400.
// GET /api/box-failover (no project parameter): the list form
//   -> {projects:[{project, order:[{rank, box, health:[...]}]}]}, every project
//   with 2+ rows, by project name. Two reads in parallel: 2 statements. The
//   table is bounded (projects x box_failover.order_max), so the list is too.
// PUT /api/box-failover {project, boxes:[<box>...]}
//   The registry admin token (x-registry-admin-token) first, as for every
//   registry write: else 403. Then 400 {error:<field>} on a bad project, boxes
//   not a non-empty array of distinct box names, or more boxes than the
//   settings row box_failover.order_max. ONE batch deletes the project's rows
//   and inserts the new order (rank = position + 1), so a reader never sees a
//   half order. -> 200 {ok:true, project, order:[{rank, box}]}

import { json, d1Guarded } from "../lib/http.js";
import { settingsRows } from "../lib/settings-cache.js";
import { registryAdminOk } from "./registry.js";

// The same name rule as BOX_RE in routes/box-read-failures.js (not exported
// there): no dot, so a host address is never stored.
const BOX_RE = /^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$/;
// Fallback of the settings row box_failover.order_max (seeded 8).
const ORDER_MAX_DEFAULT = 8;
// The ceiling a bad row can never pass.
const ORDER_MAX_CEIL = 64;

const bad = (field) => json(400, { error: field });
const nameOf = (v) => (typeof v === "string" && BOX_RE.test(v) ? v : null);

// The statements the GET and the PUT run, exported for the EXPLAIN test.
export const SQL = {
  order: `SELECT rank, box, updated_at FROM project_box_order WHERE project=?1 ORDER BY rank`,
  health: `SELECT box, cred_class, consecutive, last_status, last_failure_at, last_ok_at
            FROM box_cred_health
            WHERE box IN (SELECT box FROM project_box_order WHERE project=?1)
            ORDER BY box, cred_class`,
  listOrder: `SELECT project, rank, box FROM project_box_order ORDER BY project, rank`,
  listHealth: `SELECT box, cred_class, consecutive, last_status, last_failure_at, last_ok_at
            FROM box_cred_health
            WHERE box IN (SELECT DISTINCT box FROM project_box_order)`,
  del: `DELETE FROM project_box_order WHERE project=?1`,
  insert: `INSERT INTO project_box_order (project, rank, box, updated_at) VALUES (?1, ?2, ?3, ?4)`,
};

const orderMax = (byKey) => {
  const r = byKey.get("box_failover.order_max");
  const v = r ? String(r.value) : "";
  return /^\d+$/.test(v) && Number(v) >= 1 ? Math.min(Number(v), ORDER_MAX_CEIL) : ORDER_MAX_DEFAULT;
};

// healthByBox <D1 result> — box -> [health row without box], in class order.
const healthByBox = (health) => {
  const byBox = new Map();
  const rows = [...(health.results || [])].sort((a, b) => String(a.cred_class).localeCompare(String(b.cred_class)));
  for (const h of rows) {
    const { box, ...rest } = h;
    if (!byBox.has(box)) byBox.set(box, []);
    byBox.get(box).push(rest);
  }
  return byBox;
};

// listForm — every project with 2+ rows, each box with its health rows.
const listForm = (env) => d1Guarded("project_box_order", async () => {
  const [order, health] = await Promise.all([
    env.DB.prepare(SQL.listOrder).all(),
    env.DB.prepare(SQL.listHealth).all(),
  ]);
  const byBox = healthByBox(health);
  const byProject = new Map();
  for (const o of order.results || []) {
    if (!byProject.has(o.project)) byProject.set(o.project, []);
    byProject.get(o.project).push({ rank: Number(o.rank), box: o.box, health: byBox.get(o.box) || [] });
  }
  const projects = [];
  for (const [project, rows] of byProject) if (rows.length >= 2) projects.push({ project, order: rows });
  return json(200, { projects });
});

export const routes = [
  // ── GET /api/box-failover — the order of a project and each box's counters ─
  [
    "GET", "/api/box-failover",
    async ({ env, url }) => {
      if (!url.searchParams.has("project")) return listForm(env);
      const project = nameOf(url.searchParams.get("project"));
      if (project === null) return bad("project");
      return d1Guarded("project_box_order", async () => {
        const [order, health] = await Promise.all([
          env.DB.prepare(SQL.order).bind(project).all(),
          env.DB.prepare(SQL.health).bind(project).all(),
        ]);
        const byBox = healthByBox(health);
        const out = (order.results || []).map((o) => ({
          rank: Number(o.rank), box: o.box, updated_at: o.updated_at, health: byBox.get(o.box) || [],
        }));
        return json(200, { project, order: out });
      });
    },
  ],

  // ── PUT /api/box-failover — replace a project's order (admin token) ───────
  [
    "PUT", "/api/box-failover",
    async ({ req, env, t, body }) => {
      if (!registryAdminOk(req, env)) {
        return json(403, { error: "box-failover writes need the registry admin token (x-registry-admin-token)" });
      }
      const b = body && typeof body === "object" ? body : {};
      const project = nameOf(b.project);
      if (project === null) return bad("project");
      if (!Array.isArray(b.boxes) || b.boxes.length === 0) return bad("boxes");
      const boxes = b.boxes.map(nameOf);
      if (boxes.some((x) => x === null) || new Set(boxes).size !== boxes.length) return bad("boxes");

      return d1Guarded("project_box_order", async () => {
        const { byKey } = await settingsRows(env);
        if (boxes.length > orderMax(byKey)) return bad("boxes");
        await env.DB.batch([
          env.DB.prepare(SQL.del).bind(project),
          ...boxes.map((box, i) => env.DB.prepare(SQL.insert).bind(project, i + 1, box, t)),
        ]);
        return json(200, { ok: true, project, order: boxes.map((box, i) => ({ rank: i + 1, box })) });
      });
    },
  ],
];
