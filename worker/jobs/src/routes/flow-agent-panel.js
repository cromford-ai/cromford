// flow-agent panel routes — BH-9924.10 (#9958): the two reads behind the
// console FLOW panel on the Project page. Read only. Registered by
// test/route-table.d/bh-9924-flow-agent-panel.txt, behind the HARNESS_SECRET
// bearer (a gated family).
//
//   GET /api/flow-agent/panel    ?project=
//     ONE statement (PANEL_SQL): the waiting rows of the project, oldest wait
//     first, LIMIT flow_agent.panel_limit + 1 (so `truncated` is known), each
//     with its newest flow_actions row. The newest-row lookup runs once per
//     waiting row, and the waiting rows are bounded by the LIMIT (at most
//     panel_limit + 1, default 201): each lookup is one SEARCH on
//     idx_flow_actions_ticket_created with LIMIT 1, never a scan.
//     Answer {project, rows, limit, truncated, as_of}.
//   GET /api/flow-agent/actions  ?project=&ticket=
//     ONE statement (ACTIONS_SQL): the action log of one ticket, newest first,
//     LIMIT flow_agent.actions_limit. Answer {project, ticket, rows, limit}.
//
// Indexes (schema.d/202611242152-bh-9924-flow-agent.sql):
//   PANEL_SQL    idx_flow_waiting_project_since (project, since), and
//                idx_flow_actions_ticket_created (project, ticket_key, created_at)
//   ACTIONS_SQL  idx_flow_actions_ticket_created
//
// saved_min_est: when the last action is `done`, the settings row
// flow_agent.saved_min.<code>, else flow_agent.saved_min_default; otherwise
// null. Settings come from the memoized settingsRows(env).
//
// Answers: 400 {error, field} on a bad input, before any statement; a D1
// failure is the d1Guarded 503 that names the table, never an empty 200.
import { json, d1Guarded } from "../lib/http.js";
import { settingsRows } from "../lib/settings-cache.js";

export const PANEL_LIMIT_DEFAULT = 200;   // settings row flow_agent.panel_limit
export const ACTIONS_LIMIT_DEFAULT = 50;  // settings row flow_agent.actions_limit
export const SAVED_MIN_DEFAULT = 60;      // settings row flow_agent.saved_min_default
const LIMIT_CEIL = 1000;                  // a format bound on the two knobs, as the {0,63} of PROJECT_RE

const PROJECT_RE = /^[a-z0-9][a-z0-9._-]{0,63}$/;   // as routes/flow-agent.js
const KEY_RE = /^[A-Za-z0-9._#-]{1,64}$/;           // as routes/flow-agent.js

export const PANEL_SQL =
  `WITH w AS (SELECT project, ticket_key, cause_code, since, episode, evidence, seen_at
              FROM flow_waiting WHERE project = ?1 ORDER BY since LIMIT ?2)
   SELECT w.*, a.action AS last_action, a.outcome AS last_outcome, a.created_at AS last_at, a.code AS last_code
   FROM w LEFT JOIN flow_actions a ON a.id = (SELECT x.id FROM flow_actions x
        WHERE x.project = w.project AND x.ticket_key = w.ticket_key ORDER BY x.created_at DESC, x.id DESC LIMIT 1)
   ORDER BY w.since, w.ticket_key`;
export const ACTIONS_SQL =
  `SELECT id, code, action, outcome, before_state, after_state, detail, created_at, updated_at FROM flow_actions
    WHERE project = ?1 AND ticket_key = ?2 ORDER BY created_at DESC, id DESC LIMIT ?3`;

// A whole-number settings row in [lo, hi], or `def` when absent or junk.
const intSettingOr = (byKey, key, def, lo, hi) => {
  const row = byKey.get(key);
  const v = row ? String(row.value).trim() : "";
  if (!/^\d+$/.test(v)) return def;
  const n = Number(v);
  return n >= lo && n <= hi ? n : def;
};
const bad = (field) => json(400, { error: "bad_request", field });
const resultsOf = (r) => (r && Array.isArray(r.results) ? r.results : []);

// The minutes a done action of `code` is counted as saving: the per-code row,
// else the default row, else SAVED_MIN_DEFAULT.
export function savedMinOf(byKey, code) {
  const def = intSettingOr(byKey, "flow_agent.saved_min_default", SAVED_MIN_DEFAULT, 0, 100000);
  return intSettingOr(byKey, `flow_agent.saved_min.${code}`, def, 0, 100000);
}

export const routes = [ // owner: BH-9924.10 (#9958)
  [
    "GET", "/api/flow-agent/panel",
    async ({ env, t, url }) => {
      const project = url.searchParams.get("project");
      if (typeof project !== "string" || !PROJECT_RE.test(project)) return bad("project");
      return d1Guarded("flow_waiting/flow_actions", async () => {
        const { byKey } = await settingsRows(env);
        const limit = intSettingOr(byKey, "flow_agent.panel_limit", PANEL_LIMIT_DEFAULT, 1, LIMIT_CEIL);
        const got = resultsOf(await env.DB.prepare(PANEL_SQL).bind(project, limit + 1).all());
        const rows = got.slice(0, limit).map((r) => ({
          project: r.project, ticket_key: r.ticket_key, cause_code: r.cause_code, since: r.since,
          episode: r.episode, evidence: r.evidence ?? null, seen_at: r.seen_at,
          last_action: r.last_action ?? null, last_outcome: r.last_outcome ?? null,
          last_at: r.last_at ?? null, last_code: r.last_code ?? null,
          saved_min_est: r.last_outcome === "done" ? savedMinOf(byKey, r.last_code) : null,
        }));
        return json(200, { project, rows, limit, truncated: got.length > limit, as_of: t });
      });
    },
  ],
  [
    "GET", "/api/flow-agent/actions",
    async ({ env, url }) => {
      const project = url.searchParams.get("project");
      const ticket = url.searchParams.get("ticket");
      if (typeof project !== "string" || !PROJECT_RE.test(project)) return bad("project");
      if (typeof ticket !== "string" || !KEY_RE.test(ticket)) return bad("ticket");
      return d1Guarded("flow_actions", async () => {
        const { byKey } = await settingsRows(env);
        const limit = intSettingOr(byKey, "flow_agent.actions_limit", ACTIONS_LIMIT_DEFAULT, 1, LIMIT_CEIL);
        const rows = resultsOf(await env.DB.prepare(ACTIONS_SQL).bind(project, ticket, limit).all());
        return json(200, { project, ticket, rows, limit });
      });
    },
  ],
];
