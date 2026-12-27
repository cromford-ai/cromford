// hosted-board-webhooks routes — BH-8923 (BH-7913.6): the outgoing webhooks of
// the hosted board. GATED: these rows sit in ROUTES behind the main bearer
// (fragment test/route-table.d/bh-8923-hosted-board-webhooks.txt), so only
// HARNESS_SECRET reaches them; a hosted-board token never does (A9). The
// operator entry point is `bin/jobs-client.sh hosted-board-webhook`, and the
// hub lane bin/hosted-board-deliver.sh calls the drain every minute.
// The SQL, the knobs, the send and the drain live in ../lib/hosted-board-webhooks.js.
// Doc: docs/HOSTED-BOARD-WEBHOOKS.md.
//
// GET  /api/hosted-board-webhooks/p/<project>
//   200 {webhooks:[{id,url,events,createdAt,revokedAt}]}, no secret: every
//   live row, then the newest revoked rows, at most
//   hosted_board.webhooks_per_project_max of those.
// POST /api/hosted-board-webhooks/p/<project> {url, events?}
//   400 {error:url|events}: not https, longer than hosted_board.webhook_url_max_chars,
//   user info, an IP-literal or localhost host; an event name not in EVENTS,
//   or "*" beside another name. 404 when the project has no board. 409 at
//   hosted_board.webhooks_per_project_max live rows. 201 {id, secret}: the only
//   answer that holds the secret.
// POST .../<id>/revoke  one batch: revoked_at (once) + cancel its pending rows.
//   200 {id, revokedAt, cancelled}; 404 for an id of another project.
// POST .../<id>/test    one signed `ping` send (sendOne), final either way:
//   the row is written once with status delivered or failed, so the drain never
//   sees it (A8). 200 {deliveryId, status, httpStatus}; 409 on a revoked hook.
// GET  .../<id>/deliveries?limit=  newest first, limit capped at
//   hosted_board.deliveries_list_max; no payload.
// POST /api/hosted-board-webhooks/drain  drainDue(env, t):
//   200 {due, claimed, delivered, retried, dead:[{id,project,webhookId,host,attempts}]}.
//   `dead` lists every dead row until its alert is confirmed.
// POST /api/hosted-board-webhooks/dead-alerted {ids:[...]}  the lane wrote the
//   alert of these dead rows. 200 {confirmed}; 400 {error:ids} when ids is not
//   a list of 1 to hosted_board.webhook_drain_max strings.

import { json } from "../lib/http.js";
import {
  CANCEL_PENDING_SQL, DELIVERIES_LIST_SQL, WEBHOOKS_LIVE_LIST_SQL, WEBHOOKS_REVOKED_LIST_SQL,
  confirmDeadAlerts, drainDue, sendOne, webhookKnobs,
} from "../lib/hosted-board-webhooks.js";

// The event kinds a subscription may name (the kinds hosted_board_events holds).
export const EVENTS = new Set(["created", "commented", "moved", "turned", "assigned", "pr_linked"]);
const HOOK_ID_RE = /^[A-Za-z0-9_-]{1,64}$/;
const P = "\\/api\\/hosted-board-webhooks\\/p\\/([a-z0-9][a-z0-9-]{0,62})";

// The subscription of a project by id. ?1 id, ?2 project. The PK.
const HOOK_SQL = "SELECT id, project, url, events, secret, revoked_at FROM hosted_board_webhooks WHERE id = ?1 AND project = ?2";
const BOARD_EXISTS_SQL = "SELECT 1 AS ok FROM hosted_board_boards WHERE project = ?1 LIMIT 1";
// The add, with the per-project cap and the board check in the same
// statement, so two concurrent adds cannot pass the cap together.
// ?1 id, ?2 project, ?3 url, ?4 events, ?5 secret, ?6 now, ?7 cap.
// The live count reads idx_hosted_board_webhooks_project.
const ADD_SQL =
  "INSERT INTO hosted_board_webhooks (id, project, url, events, secret, created_by, created_at) " +
  "SELECT ?1, ?2, ?3, ?4, ?5, 'operator', ?6 " +
  "WHERE EXISTS (SELECT 1 FROM hosted_board_boards WHERE project = ?2) " +
  "AND (SELECT COUNT(*) FROM hosted_board_webhooks WHERE project = ?2 AND revoked_at IS NULL) < ?7";
const PING_INSERT_SQL =
  "INSERT INTO hosted_board_deliveries (id, project, webhook_id, event_id, kind, payload, status, attempts, next_at, " +
  "last_status, last_error, created_at, updated_at, done_at) VALUES (?1, ?2, ?3, NULL, 'ping', ?4, ?5, 1, ?6, ?7, ?8, ?6, ?6, ?6)";

const hex = (n) => [...crypto.getRandomValues(new Uint8Array(n))].map((b) => b.toString(16).padStart(2, "0")).join("");

// null when the url is acceptable, else the reason (the answer is always
// {error:"url"}; the reason goes in `detail`).
export function urlProblem(url, maxChars) {
  if (typeof url !== "string" || url === "") return "missing";
  if (url.length > maxChars) return "too long";
  let u;
  try { u = new URL(url); } catch { return "not a URL"; }
  if (u.protocol !== "https:") return "not https";
  if (u.username || u.password) return "user info";
  const host = u.hostname.toLowerCase();
  if (host === "") return "no host";
  if (host.startsWith("[") || /^\d{1,3}(\.\d{1,3}){3}$/.test(host)) return "IP literal";
  if (host === "localhost" || host.endsWith(".localhost") || host === "localhost.") return "localhost";
  return null;
}

// The stored filter: a JSON array of names, or ["*"]. null when invalid.
export function eventsOf(events) {
  if (events === undefined || events === null) return '["*"]';
  if (!Array.isArray(events) || events.length === 0) return null;
  if (events.length === 1 && events[0] === "*") return '["*"]';
  if (!events.every((e) => typeof e === "string" && EVENTS.has(e))) return null;
  return JSON.stringify([...new Set(events)]);
}

const parseEvents = (s) => {
  try { return JSON.parse(s); } catch { return []; }
};

async function hookOf(env, m) {
  const [, project, id] = m;
  if (!HOOK_ID_RE.test(id)) return null;
  return env.DB.prepare(HOOK_SQL).bind(id, project).first();
}

export const routes = [
  [
    "GET", new RegExp(`^${P}$`),
    async ({ env, m }) => {
      const k = await webhookKnobs(env);
      // One batch: a revoke between the two reads cannot list a hook twice or not at all.
      const reads = await env.DB.batch([
        env.DB.prepare(WEBHOOKS_LIVE_LIST_SQL).bind(m[1]),
        env.DB.prepare(WEBHOOKS_REVOKED_LIST_SQL).bind(m[1], k.hooksPerProjectMax),
      ]);
      const rows = reads.flatMap((r) => r.results || []);
      return json(200, {
        webhooks: rows.map((r) => ({ id: r.id, url: r.url, events: parseEvents(r.events), createdAt: r.created_at, revokedAt: r.revoked_at })),
      });
    },
  ],
  [
    "POST", new RegExp(`^${P}$`),
    async ({ env, body, m, t }) => {
      const project = m[1];
      const k = await webhookKnobs(env);
      const problem = urlProblem(body.url, k.urlMaxChars);
      if (problem) return json(400, { error: "url", detail: problem });
      const events = eventsOf(body.events);
      if (!events) return json(400, { error: "events", allowed: ["*", ...EVENTS] });
      const id = `wh_${hex(12)}`;
      const secret = hex(32);
      const r = await env.DB.prepare(ADD_SQL).bind(id, project, body.url, events, secret, t, k.hooksPerProjectMax).run();
      if (Number(r?.meta?.changes) !== 1) {
        const board = await env.DB.prepare(BOARD_EXISTS_SQL).bind(project).first();
        if (!board) return json(404, { error: "no hosted board for this project" });
        return json(409, { error: "webhook limit", max: k.hooksPerProjectMax });
      }
      return json(201, { id, secret, events: JSON.parse(events) });
    },
  ],
  [
    "POST", new RegExp(`^${P}\\/([^/]+)\\/revoke$`),
    async ({ env, m, t }) => {
      const hook = await hookOf(env, m);
      if (!hook) return json(404, { error: "no such webhook" });
      const [, cancel] = await env.DB.batch([
        env.DB.prepare("UPDATE hosted_board_webhooks SET revoked_at = ?1 WHERE id = ?2 AND project = ?3 AND revoked_at IS NULL")
          .bind(t, hook.id, hook.project),
        env.DB.prepare(CANCEL_PENDING_SQL).bind(hook.id, t),
      ]);
      return json(200, { id: hook.id, revokedAt: hook.revoked_at ?? t, cancelled: Number(cancel?.meta?.changes) || 0 });
    },
  ],
  [
    "POST", new RegExp(`^${P}\\/([^/]+)\\/test$`),
    async ({ env, m, t }) => {
      const hook = await hookOf(env, m);
      if (!hook) return json(404, { error: "no such webhook" });
      if (hook.revoked_at) return json(409, { error: "webhook revoked" });
      const k = await webhookKnobs(env);
      const deliveryId = `${hook.id}:ping:${crypto.randomUUID()}`;
      const payload = JSON.stringify({ id: deliveryId, event: "ping", project: hook.project, ticketId: null, ticketKey: null, at: t, data: {} });
      const r = await sendOne({ id: deliveryId, kind: "ping", payload, url: hook.url, secret: hook.secret }, t,
        { timeoutMs: k.timeoutMs, errorMaxChars: k.errorMaxChars });
      const status = r.ok ? "delivered" : "failed";
      await env.DB.prepare(PING_INSERT_SQL).bind(deliveryId, hook.project, hook.id, payload, status, t, r.status, r.error).run();
      return json(200, { deliveryId, status, httpStatus: r.status });
    },
  ],
  [
    "GET", new RegExp(`^${P}\\/([^/]+)\\/deliveries$`),
    async ({ env, m, url }) => {
      const hook = await hookOf(env, m);
      if (!hook) return json(404, { error: "no such webhook" });
      const k = await webhookKnobs(env);
      const asked = Number(url.searchParams.get("limit"));
      const limit = Number.isInteger(asked) && asked >= 1 ? Math.min(asked, k.deliveriesListMax) : k.deliveriesListMax;
      const rows = (await env.DB.prepare(DELIVERIES_LIST_SQL).bind(hook.id, limit).all()).results || [];
      return json(200, {
        deliveries: rows.map((r) => ({
          id: r.id, kind: r.kind, status: r.status, attempts: r.attempts, nextAt: r.next_at,
          lastStatus: r.last_status, createdAt: r.created_at,
        })),
      });
    },
  ],
  [
    "POST", "/api/hosted-board-webhooks/drain",
    async ({ env, t }) => json(200, await drainDue(env, t)),
  ],
  [
    "POST", "/api/hosted-board-webhooks/dead-alerted",
    async ({ env, body, t }) => {
      const { ids } = body;
      const k = await webhookKnobs(env);
      if (!Array.isArray(ids) || ids.length < 1 || ids.length > k.drainMax || !ids.every((i) => typeof i === "string")) {
        return json(400, { error: "ids", max: k.drainMax });
      }
      return json(200, { confirmed: await confirmDeadAlerts(env, t, ids) });
    },
  ],
];
