// harness-jobs — the hosted Board API's shared parts (BH-8918): the SQL of
// every hot read, the token check, the knobs, the Idempotency-Key store and the
// row-to-contract shape. The routes are ../routes/hosted-board.js (OPEN family)
// and ../routes/hosted-board-admin.js (gated). The SQL constants are exported so
// test/hosted-board-explain.bh-8918.test.js runs EXPLAIN QUERY PLAN on the same
// strings. Each names its index in schema.d/*-bh-8918-hosted-board.sql.
//
// THE CONTRACT is docs/BOARD-API-CONTRACT.md. Doc: docs/HOSTED-BOARD.md.

import { json, nowIso } from "./http.js";

// ── SQL ─────────────────────────────────────────────────────────────────────
export const TOKEN_SQL = "SELECT project, role, actor_name, revoked_at FROM hosted_board_tokens WHERE token_hash=?1";
// SELECT *: the mirror_* columns (BH-8922) are added on the first intake
// request, so naming one here would fail on a database without them.
export const BOARDS_SQL = "SELECT * FROM hosted_board_boards WHERE project=?1 AND archived_at IS NULL ORDER BY id";
export const BOARD_SQL = "SELECT * FROM hosted_board_boards WHERE project=?1 AND id=?2 AND archived_at IS NULL";
const LIST_COLS = `id, number, key, title, status, waiting_on, triage_verdict, type, priority, labels, assignee_kind,
  assignee_id, parent_id, depends_on, source, external_id, external_url, comment_count, reporter_id, reporter_name,
  last_activity_at, turn_changed_at, created_at, updated_at`;
export const LIST_SQL = `SELECT ${LIST_COLS} FROM hosted_board_tickets
  WHERE project=?1 AND board_id=?2 AND archived_at IS NULL ORDER BY updated_at DESC, id DESC LIMIT ?3`;
// The page after a cursor row (?3 its updated_at, ?4 its id), in the same order.
export const LIST_AFTER_SQL = `SELECT ${LIST_COLS} FROM hosted_board_tickets
  WHERE project=?1 AND board_id=?2 AND archived_at IS NULL AND (updated_at < ?3 OR (updated_at = ?3 AND id < ?4))
  ORDER BY updated_at DESC, id DESC LIMIT ?5`;
export const CURSOR_SQL = "SELECT updated_at FROM hosted_board_tickets WHERE id=?1 AND project=?2 AND board_id=?3";
export const TICKET_BY_ID_SQL = "SELECT * FROM hosted_board_tickets WHERE id=?1 AND project=?2 AND archived_at IS NULL";
export const TICKET_BY_KEY_SQL = "SELECT * FROM hosted_board_tickets WHERE project=?1 AND key=?2 AND archived_at IS NULL";
export const DEPS_SQL = "SELECT id, key, status FROM hosted_board_tickets WHERE project=?1 AND id IN (SELECT value FROM json_each(?2))";
export const CHILDREN_SQL = `SELECT parent_id, id, key, status FROM hosted_board_tickets
  WHERE project=?1 AND parent_id IN (SELECT value FROM json_each(?2)) AND archived_at IS NULL ORDER BY number`;
export const COMMENTS_SQL = `SELECT id, author_id, author_name, body, is_internal, created_at FROM hosted_board_comments
  WHERE project=?1 AND ticket_id=?2 AND archived_at IS NULL ORDER BY created_at, id`;
// The internal comments of one page of tickets (?2 a JSON array of ticket ids),
// one grouped read. Index: idx_hosted_board_comments_ticket.
export const HIDDEN_COUNT_SQL = `SELECT ticket_id, COUNT(*) AS n FROM hosted_board_comments
  WHERE project=?1 AND ticket_id IN (SELECT value FROM json_each(?2)) AND is_internal=1 AND archived_at IS NULL
  GROUP BY ticket_id`;
export const MAX_NUMBER_SQL = "SELECT COALESCE(MAX(number), 0) AS n FROM hosted_board_tickets WHERE project=?1 AND board_id=?2";
export const IDEM_READ_SQL = "SELECT request_hash, status, response_body FROM hosted_board_idem WHERE project=?1 AND idem_key=?2";
export const IDEM_INSERT_SQL = `INSERT INTO hosted_board_idem (project, idem_key, method, path, request_hash, status, response_body, created_at)
  VALUES (?1,?2,?3,?4,?5,?6,?7,?8)`;
export const EVENT_INSERT_SQL = "INSERT INTO hosted_board_events (project, ticket_id, kind, actor, payload, at) VALUES (?1,?2,?3,?4,?5,?6)";

// ── member SQL (BH-8920) ────────────────────────────────────────────────────
// Each names its index in schema.d/*-bh-8920-hosted-board-members.sql;
// test/hosted-board-members-explain.bh-8920.test.js runs EXPLAIN on these strings.
// The `hbm` cookie check: ONE statement, both primary keys. A session is live
// when it is not revoked, not expired (?3 = now), its member is not revoked,
// and both rows belong to the path project (?2).
export const MEMBER_SESSION_SQL = `SELECT s.id AS session_id, s.expires_at, m.id AS member_id, m.kind, m.email,
  m.display_name, m.role FROM hosted_board_sessions s JOIN hosted_board_members m ON m.id = s.member_id
  WHERE s.token_hash=?1 AND s.project=?2 AND s.revoked_at IS NULL AND s.expires_at > ?3
  AND m.project=?2 AND m.revoked_at IS NULL`;
const MEMBER_COLS = "id, kind, email, display_name, role, invited_by, invited_at, accepted_at, revoked_at, updated_at";
export const MEMBERS_LIST_SQL = `SELECT ${MEMBER_COLS} FROM hosted_board_members WHERE project=?1 ORDER BY invited_at, id LIMIT ?2`;
export const MEMBER_BY_EMAIL_SQL = `SELECT ${MEMBER_COLS} FROM hosted_board_members WHERE project=?1 AND email=?2`;
export const MEMBER_BY_ID_SQL = `SELECT ${MEMBER_COLS} FROM hosted_board_members WHERE id=?1 AND project=?2`;
// The pending invites of one page of members (?2 a JSON array of member ids).
export const PENDING_INVITES_SQL = `SELECT id, member_id, role, created_at, expires_at, mail_status FROM hosted_board_invites
  WHERE project=?1 AND member_id IN (SELECT value FROM json_each(?2)) AND accepted_at IS NULL AND revoked_at IS NULL`;
export const INVITE_BY_ID_SQL = `SELECT id, project, member_id, role, created_at, expires_at, accepted_at, session_id, revoked_at
  FROM hosted_board_invites WHERE id=?1 AND project=?2`;
// Revoke: every pending invite of one member (?3 = now).
export const INVITES_REVOKE_SQL = `UPDATE hosted_board_invites SET revoked_at=?3
  WHERE project=?1 AND member_id=?2 AND accepted_at IS NULL AND revoked_at IS NULL`;
// The re-invite batch of an existing member. (a) inserts the new invite (?1)
// only while the member row (?8 accepted_at, ?9 revoked_at) and its pending
// invite (?10 its id, or NULL for none) are still as the request read them.
// (b) supersedes the older invites, (c) resets the member and (d) writes the
// event only when (a) did. So of two concurrent re-invites one wins, and a
// person who joined in between is not set back to invited.
export const REINVITE_SQL = `INSERT INTO hosted_board_invites (id, project, member_id, role, invited_by, created_at, expires_at, mail_status)
  SELECT ?1, m.project, m.id, ?4, ?5, ?6, ?7, 'pending' FROM hosted_board_members m
  WHERE m.id=?3 AND m.project=?2 AND m.accepted_at IS ?8 AND m.revoked_at IS ?9
  AND NOT EXISTS (SELECT 1 FROM hosted_board_invites i WHERE i.project=?2 AND i.member_id=?3
    AND i.accepted_at IS NULL AND i.revoked_at IS NULL AND i.id IS NOT ?10)`;
export const SUPERSEDE_SQL = `UPDATE hosted_board_invites SET revoked_at=?3
  WHERE project=?1 AND member_id=?2 AND accepted_at IS NULL AND revoked_at IS NULL AND id<>?4
  AND EXISTS (SELECT 1 FROM hosted_board_invites WHERE id=?4)`;
export const REINVITE_MEMBER_SQL = `UPDATE hosted_board_members SET role=?3, display_name=?4, invited_by=?5, invited_at=?6,
  accepted_at=NULL, revoked_at=NULL, updated_at=?6 WHERE id=?1 AND project=?2
  AND EXISTS (SELECT 1 FROM hosted_board_invites WHERE id=?7)`;
export const REINVITE_EVENT_SQL = `INSERT INTO hosted_board_events (project, ticket_id, kind, actor, payload, at)
  SELECT ?1, '', 'member_invited', ?2, ?3, ?4 WHERE EXISTS (SELECT 1 FROM hosted_board_invites WHERE id=?5)`;
export const SESSIONS_REVOKE_SQL = `UPDATE hosted_board_sessions SET revoked_at=?3
  WHERE project=?1 AND member_id=?2 AND revoked_at IS NULL`;
// The accept batch (single use under a race). (a) claims the invite: only one
// request's UPDATE matches accepted_at IS NULL. (b) inserts the session only
// for the request whose session id (?3) the invite now holds, and only while
// the member is live. (c) marks the member joined. (d) writes the join event
// only when (b) did. (e) reads the member's role back. All primary keys.
export const ACCEPT_CLAIM_SQL = `UPDATE hosted_board_invites SET accepted_at=?3, session_id=?4
  WHERE id=?1 AND project=?2 AND accepted_at IS NULL AND revoked_at IS NULL`;
export const ACCEPT_SESSION_SQL = `INSERT INTO hosted_board_sessions (token_hash, id, project, member_id, created_at, expires_at)
  SELECT ?1, ?2, i.project, i.member_id, ?3, ?4 FROM hosted_board_invites i JOIN hosted_board_members m ON m.id = i.member_id
  WHERE i.id=?5 AND i.project=?6 AND i.session_id=?2 AND m.project=?6 AND m.revoked_at IS NULL`;
export const ACCEPT_MEMBER_SQL = `UPDATE hosted_board_members SET accepted_at=COALESCE(accepted_at, ?3), updated_at=?3
  WHERE id=?1 AND project=?2 AND revoked_at IS NULL
  AND EXISTS (SELECT 1 FROM hosted_board_sessions WHERE token_hash=?4)`;
export const ACCEPT_EVENT_SQL = `INSERT INTO hosted_board_events (project, ticket_id, kind, actor, payload, at)
  SELECT ?1, '', 'member_joined', ?2, ?3, ?4 WHERE EXISTS (SELECT 1 FROM hosted_board_sessions WHERE token_hash=?5)`;
export const SESSION_SIGN_OUT_SQL = `UPDATE hosted_board_sessions SET revoked_at=?3
  WHERE token_hash=?1 AND project=?2 AND revoked_at IS NULL`;

export const PROJECT_RE = /^[a-z0-9][a-z0-9-]{0,62}$/;
export const STATUSES = new Set(["todo", "in_progress", "review", "done", "closed"]);
export const TURNS = new Set(["team", "client"]);
export const ASSIGNEE_KINDS = new Set(["person", "agent"]);

// ── knobs (BH-7945) ─────────────────────────────────────────────────────────
// Each fallback is the seed of the settings row it names
// (schema.d/202611040340-bh-8918-hosted-board.sql).
export const KNOB_DEFAULTS = {
  "hosted_board.list_page_max": 500,          // row hosted_board.list_page_max
  "hosted_board.title_max_chars": 300,        // row hosted_board.title_max_chars
  "hosted_board.description_max_chars": 20000, // row hosted_board.description_max_chars
  "hosted_board.comment_max_chars": 5000,     // row hosted_board.comment_max_chars
  "hosted_board.depends_on_max": 50,          // row hosted_board.depends_on_max
  "hosted_board.create_retries": 3,           // row hosted_board.create_retries
};
const KNOB_KEYS = Object.keys(KNOB_DEFAULTS);
const KNOBS_SQL = `SELECT key, value FROM settings WHERE key IN (${KNOB_KEYS.map((_, i) => `?${i + 1}`).join(",")})`;

// One read of the six rows. A value that is not an integer >= 1 is the
// fallback. Each handler calls this once, so it is one statement per request.
export async function knobs(env) {
  const rows = (await env.DB.prepare(KNOBS_SQL).bind(...KNOB_KEYS).all()).results || [];
  const out = { ...KNOB_DEFAULTS };
  for (const r of rows) {
    const v = String(r.value ?? "").trim();
    if (/^\d+$/.test(v) && Number(v) >= 1) out[r.key] = Number(v);
  }
  return {
    listPageMax: out["hosted_board.list_page_max"],
    titleMax: out["hosted_board.title_max_chars"],
    descriptionMax: out["hosted_board.description_max_chars"],
    commentMax: out["hosted_board.comment_max_chars"],
    dependsOnMax: out["hosted_board.depends_on_max"],
    createRetries: out["hosted_board.create_retries"],
  };
}

// The member knobs (BH-8920), one read. Each fallback is the seed of the
// settings row it names (schema.d/202612270406-bh-8920-hosted-board-members.sql).
// An integer knob that is not an integer >= 1 is its fallback. mail_from may be
// empty (mail not configured); console_origin must be an https origin.
export const MEMBER_KNOB_DEFAULTS = {
  "hosted_board.invite_expiry_days": 7,        // row hosted_board.invite_expiry_days
  "hosted_board.member_session_days": 30,      // row hosted_board.member_session_days
  "hosted_board.members_page_max": 500,        // row hosted_board.members_page_max
  "hosted_board.display_name_max_chars": 120,  // row hosted_board.display_name_max_chars
  "hosted_board.mail_timeout_ms": 10000,       // row hosted_board.mail_timeout_ms
  "hosted_board.mail_from": "",                // row hosted_board.mail_from
  "hosted_board.console_origin": "https://console.example.pages.dev", // row hosted_board.console_origin
};
const MEMBER_KNOB_KEYS = Object.keys(MEMBER_KNOB_DEFAULTS);
const MEMBER_KNOBS_SQL = `SELECT key, value FROM settings WHERE key IN (${MEMBER_KNOB_KEYS.map((_, i) => `?${i + 1}`).join(",")})`;

export async function memberKnobs(env) {
  const rows = (await env.DB.prepare(MEMBER_KNOBS_SQL).bind(...MEMBER_KNOB_KEYS).all()).results || [];
  const out = { ...MEMBER_KNOB_DEFAULTS };
  for (const r of rows) {
    const v = String(r.value ?? "").trim();
    const d = MEMBER_KNOB_DEFAULTS[r.key];
    if (typeof d === "number") {
      if (/^\d+$/.test(v) && Number(v) >= 1) out[r.key] = Number(v);
    } else if (r.key === "hosted_board.console_origin") {
      if (/^https:\/\/[A-Za-z0-9.-]+(:\d+)?$/.test(v)) out[r.key] = v;
    } else {
      out[r.key] = v;
    }
  }
  return {
    inviteExpiryDays: out["hosted_board.invite_expiry_days"],
    sessionDays: out["hosted_board.member_session_days"],
    membersPageMax: out["hosted_board.members_page_max"],
    displayNameMax: out["hosted_board.display_name_max_chars"],
    mailTimeoutMs: out["hosted_board.mail_timeout_ms"],
    mailFrom: out["hosted_board.mail_from"],
    consoleOrigin: out["hosted_board.console_origin"],
  };
}

// ── hashing ─────────────────────────────────────────────────────────────────
export async function sha256Hex(text) {
  const buf = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  return [...new Uint8Array(buf)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

// ── auth ────────────────────────────────────────────────────────────────────
// -> { role, actorId, actorName, kind, memberId } or null.
// (1) A bearer, as wave 1: matched exactly, no trim, no case fold (D17).
//     HARNESS_SECRET is refused BEFORE any read, so a row that holds its hash
//     opens nothing. Allowed: a live system token on its own project, or a live
//     operator token (project '*') on any project. A request that sends an
//     Authorization header that fails NEVER falls back to the cookie.
// (2) No Authorization header: the member session cookie `hbm` (BH-8920). Its
//     sha256 is looked up with ONE statement (MEMBER_SESSION_SQL), bound to the
//     path project, so a session of another project opens nothing. The `dash`
//     operator cookie is never read here.
// `t` is the request clock (nowIso shape); a session whose expires_at is not
// after it is dead.
export async function authHostedBoard(req, env, project, t) {
  const header = req.headers.get("authorization");
  if (header !== null) {
    const m = /^Bearer (.+)$/.exec(header);
    if (!m) return null;
    const token = m[1];
    if (typeof env.HARNESS_SECRET === "string" && env.HARNESS_SECRET !== "" && token === env.HARNESS_SECRET) return null;
    const row = await env.DB.prepare(TOKEN_SQL).bind(await sha256Hex(token)).first();
    if (!row || row.revoked_at !== null) return null;
    const ok = (row.role === "system" && row.project === project) || (row.role === "operator" && row.project === "*");
    if (!ok) return null;
    return { role: row.role, actorId: row.role, actorName: row.actor_name, kind: row.role, memberId: null };
  }
  const value = memberCookie(req);
  if (value === null) return null;
  const s = await env.DB.prepare(MEMBER_SESSION_SQL).bind(await sha256Hex(value), project, t || nowIso()).first();
  if (!s) return null;
  return { role: s.role, actorId: s.member_id, actorName: s.display_name, kind: "person", memberId: s.member_id, sessionId: s.session_id, email: s.email };
}

// The member session cookie: 32 random bytes as 64 lowercase hex. Any other
// shape is no cookie, and costs no read.
export const MEMBER_COOKIE = "hbm";
export function memberCookie(req) {
  for (const part of (req.headers.get("cookie") || "").split(";")) {
    const i = part.indexOf("=");
    if (i < 0 || part.slice(0, i).trim() !== MEMBER_COOKIE) continue;
    const v = part.slice(i + 1).trim();
    return /^[0-9a-f]{64}$/.test(v) ? v : null;
  }
  return null;
}

// ── roles (BH-8920) ─────────────────────────────────────────────────────────
// Action -> the roles that may do it. The operator token acts as owner on every
// project (it is the Mission Control operator). `system` (the lane token) keeps
// exactly what the wave-1 contract gave it and gets nothing of the members
// routes. A role is matched exactly: "Owner" is no role.
export const ROLE_RULES = Object.freeze({
  read: Object.freeze(["owner", "member", "viewer", "system"]),
  create: Object.freeze(["owner", "member", "system"]),
  comment: Object.freeze(["owner", "member", "system"]),
  turn: Object.freeze(["owner", "member", "system"]),
  move: Object.freeze(["owner", "system"]),
  assign: Object.freeze(["owner", "system"]),
  "members.read": Object.freeze(["owner", "member", "viewer"]),
  "members.manage": Object.freeze(["owner"]),
});

export function roleAllows(actor, action) {
  if (!actor || typeof actor.role !== "string") return false;
  if (!Object.prototype.hasOwnProperty.call(ROLE_RULES, action)) return false;
  const role = actor.role === "operator" ? "owner" : actor.role;
  return ROLE_RULES[action].includes(role);
}

// Who may write, read and count internal comments: a token actor only. No
// member role does, owner included (to give owners that right, add a named
// action to ROLE_RULES). Only a token has exactly null here, so an actor with
// no memberId field reads as a member and sees less, not more.
export const seesInternal = (actor) => actor.memberId === null;

// Display names a member may not carry, because lanes read them as the
// harness's own writes: the single words are SELF_ACTORS in bin/triage-gate.sh
// (compared in lowercase), the full name is SELF_NAME in
// bin/merged-ticket-advance.sh. The whole name must match: "Pat System" is fine.
const RESERVED_NAMES = new Set(["system", "harness", "system harness"]);
export const reservedName = (name) => RESERVED_NAMES.has(name.trim().replace(/\s+/g, " ").toLowerCase());

export const forbidden = (actor, action) => json(403, { error: "forbidden", role: actor.role, need: action });

export const unauthorized = () => json(401, { error: "unauthorized" });

// Wraps a route handler with the credential check and the role check for
// `action` (a key of ROLE_RULES). The handler gets { ...ctx, project, actor }.
// 401 when no credential opens the path project; 403 when the actor's role may
// not do `action`. Both answer before the body is read and before any write.
// It lives here, not in ../routes/hosted-board.js, so the member routes
// (../routes/hosted-board-members.js, which that file imports) share it.
export function authed(action, handler) {
  return async (ctx) => {
    const project = ctx.m[1];
    const actor = await authHostedBoard(ctx.req, ctx.env, project, ctx.t);
    if (!actor) return unauthorized();
    if (!roleAllows(actor, action)) return forbidden(actor, action);
    return handler({ ...ctx, project, actor });
  };
}

// ── Idempotency-Key ─────────────────────────────────────────────────────────
// idemBegin -> { replay: Response } when the key answered before with the same
// request, { conflict: Response } when it answered a different one, or
// { hash } when the caller must write (idemStatement first in its batch).
export async function idemBegin(env, project, key, method, path, rawBody) {
  const hash = await sha256Hex(`${method}\n${path}\n${rawBody}`);
  const row = await env.DB.prepare(IDEM_READ_SQL).bind(project, key).first();
  if (!row) return { hash };
  if (row.request_hash !== hash) return { conflict: json(409, { error: "idempotency_key_reused" }) };
  return { replay: storedResponse(row) };
}

function storedResponse(row) {
  return new Response(row.response_body, { status: Number(row.status), headers: { "content-type": "application/json" } });
}

export function idemStatement(env, project, key, method, path, hash, status, body, t) {
  return env.DB.prepare(IDEM_INSERT_SQL).bind(project, key, method, path, hash, status, JSON.stringify(body), t);
}

// A batch whose idem row lost the race to a twin: re-read and replay (same
// request) or 409 (another request). null when the error is not that.
export async function idemRaceAnswer(env, project, key, hash, err) {
  if (!key || !/UNIQUE constraint failed: hosted_board_idem/.test(String(err && err.message))) return null;
  const row = await env.DB.prepare(IDEM_READ_SQL).bind(project, key).first();
  if (!row) return null;
  if (row.request_hash !== hash) return json(409, { error: "idempotency_key_reused" });
  return storedResponse(row);
}

// ── shapes ──────────────────────────────────────────────────────────────────
function parseArray(text) {
  try {
    const v = JSON.parse(text);
    return Array.isArray(v) ? v : [];
  } catch {
    return [];
  }
}

// The ids every row's dependsOn and the row ids, for the two batch reads.
export function depIdsOf(rows) {
  const ids = new Set();
  for (const r of rows) for (const d of parseArray(r.depends_on)) ids.add(String(d));
  return [...ids];
}

// Reads the dependsOn targets and the children of `rows` in ONE batch (two
// statements), never per row. -> { deps: Map id->row, children: Map parent->[rows] }
export async function relations(env, project, rows) {
  const depIds = depIdsOf(rows);
  const parentIds = rows.map((r) => r.id);
  if (rows.length === 0) return { deps: new Map(), children: new Map() };
  const [d, c] = await env.DB.batch([
    env.DB.prepare(DEPS_SQL).bind(project, JSON.stringify(depIds)),
    env.DB.prepare(CHILDREN_SQL).bind(project, JSON.stringify(parentIds)),
  ]);
  const deps = new Map((d.results || []).map((r) => [r.id, r]));
  const children = new Map();
  for (const r of c.results || []) {
    if (!children.has(r.parent_id)) children.set(r.parent_id, []);
    children.get(r.parent_id).push({ id: r.id, key: r.key, status: r.status });
  }
  return { deps, children };
}

// A ticket row whose count leaves out `n` internal comments. Never below 0: a
// comment can land between the ticket read and the comments read.
export const withoutHidden = (row, n) => ({ ...row, comment_count: Math.max(0, Number(row.comment_count) - n) });

// `rows` as `actor` may count them: unchanged, with no read, for a token actor;
// for a member each count leaves out the internal comments (one statement for
// the whole page).
export async function forActor(env, project, actor, rows) {
  if (seesInternal(actor) || rows.length === 0) return rows;
  const hidden = (await env.DB.prepare(HIDDEN_COUNT_SQL).bind(project, JSON.stringify(rows.map((r) => r.id))).all()).results || [];
  const by = new Map(hidden.map((r) => [r.ticket_id, Number(r.n)]));
  return rows.map((r) => withoutHidden(r, by.get(r.id) || 0));
}

// The contract shape of one ticket row. `full` adds the description. blocked is
// true when any dependsOn entry is not `done` or no longer resolves.
export function ticketOut(row, rel, full = false) {
  const dependsOn = parseArray(row.depends_on).map((id) => {
    const d = rel.deps.get(String(id));
    return d ? { id: d.id, key: d.key, status: d.status } : { id: String(id), key: null, status: null };
  });
  const out = {
    id: row.id,
    key: row.key,
    number: Number(row.number),
    title: row.title,
  };
  if (full) out.description = row.description ?? null;
  Object.assign(out, {
    status: row.status,
    waitingOn: row.waiting_on,
    triageVerdict: row.triage_verdict === "" || row.triage_verdict === undefined ? null : row.triage_verdict,
    commentCount: Number(row.comment_count),
    priority: row.priority,
    type: row.type,
    labels: parseArray(row.labels),
    createdAt: row.created_at,
    updatedAt: row.updated_at,
    lastActivityAt: row.last_activity_at,
    turnChangedAt: row.turn_changed_at ?? null,
    reporter: { userId: row.reporter_id ?? null, name: row.reporter_name ?? null },
    assignee: row.assignee_kind ? { kind: row.assignee_kind, id: row.assignee_id } : null,
    source: row.source,
    externalId: row.external_id ?? null,
    externalUrl: row.external_url ?? null,
    parentId: row.parent_id === "" || row.parent_id === undefined ? null : row.parent_id,
    dependsOn,
    children: rel.children.get(row.id) || [],
    blocked: dependsOn.some((d) => d.status !== "done"),
  });
  return out;
}

export function commentOut(row) {
  return {
    id: row.id,
    author: { userId: row.author_id, name: row.author_name },
    body: row.body,
    createdAt: row.created_at,
    isInternal: Number(row.is_internal) === 1,
  };
}
