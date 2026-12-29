// hosted-board-members routes — BH-8920 (BH-7913.3): members and roles for the
// hosted product board. Doc: docs/HOSTED-BOARD-MEMBERS.md.
//
// MOUNT. ./hosted-board.js imports `routes` and spreads it BEFORE its catch-all
// row, so these are rows of the `hosted-board` OPEN family under the same
// prefix /api/hosted-board/<project>/ (test/route-table.d/bh-8918-hosted-board.txt).
// The main bearer check never runs here: each route checks its own credential.
//
//   GET  /me                    any actor that opens the project (action read)
//   GET  /members               members.read (owner, member, viewer, operator)
//   POST /members/invite        members.manage (owner, operator)
//   POST /members/:id/role      members.manage
//   POST /members/:id/revoke    members.manage; revokes its sessions and pending invites
//   POST /invites/accept        no credential: the signed token is the credential
//   POST /session/sign-out      a member session
//   POST /test-session          TEST ONLY: flag AND non-production AND secret,
//                               else the catch-all 404 body (see testSession)
//
// INVITE TOKEN. v1.<inviteId>.<expiresEpoch>.<sig>, sig = base64url
// HMAC-SHA256 over "v1.<project>.<inviteId>.<expiresEpoch>" with the key
// HMAC-SHA256(HARNESS_SECRET, "hosted-board-invite-v1"). The token is never
// stored; a HARNESS_SECRET rotation voids every pending invite (400).
// Accept order: parse, signature (400 invite), expiry (410 expired), then the
// row (410 used | superseded | revoked).
//
// INVITE ORDER. The member row and the invite row are written FIRST (one
// batch), then the mail goes through the one mail seam (../lib/mail-seam.js),
// then its result is written to the invite row. Dedup before the spend: a live
// pending invite with the same role answers 409 invite_pending and sends no
// mail; the vendor Idempotency-Key is the invite id. A mail that is not `sent`
// answers inviteUrl so the owner can send the link by hand.
//
// Invites never go through hosted_board_idem: an answer may hold inviteUrl,
// a credential.

import { json } from "../lib/http.js";
import {
  authed, authHostedBoard, unauthorized, reservedName, memberKnobs, sha256Hex, memberCookie, MEMBER_COOKIE,
  MEMBERS_LIST_SQL, MEMBER_BY_EMAIL_SQL, MEMBER_BY_ID_SQL, PENDING_INVITES_SQL, INVITE_BY_ID_SQL,
  INVITES_REVOKE_SQL, REINVITE_SQL, SUPERSEDE_SQL, REINVITE_MEMBER_SQL, REINVITE_EVENT_SQL,
  SESSIONS_REVOKE_SQL, EVENT_INSERT_SQL, ACCEPT_CLAIM_SQL, ACCEPT_SESSION_SQL,
  ACCEPT_MEMBER_SQL, ACCEPT_EVENT_SQL, SESSION_SIGN_OUT_SQL,
} from "../lib/hosted-board.js";
import { mailSeam } from "../lib/mail-seam.js";
import { agentsOf } from "../lib/hosted-board-agents.js";

const P = "^\\/api\\/hosted-board\\/([a-z0-9][a-z0-9-]{0,62})";
const SEG = "([^/]+)";
const re = (tail) => new RegExp(`${P}${tail}$`);

// Roles an invite or a role change may set. `system` is the lane token's role
// and no request can set it.
export const MEMBER_ROLES = new Set(["owner", "member", "viewer"]);
const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
const EMAIL_MAX = 254; // RFC 5321 path limit: a format rule, not a tunable limit

const bad = (field) => json(400, { error: field });
const gone = (why) => json(410, { error: why });
const noMember = () => json(404, { error: "no such member" });
// BH-8921: an agent member changes only through settings row hosted_board_agents.<project>.
const agentManaged = (project) => json(409, {
  error: "managed_by_settings",
  reason: `Agent members come from the settings row hosted_board_agents.${project}. Change that row.`,
});

function seg(s) {
  try {
    return decodeURIComponent(s);
  } catch {
    return null;
  }
}

async function readBody(req) {
  try {
    const raw = await req.text();
    const v = JSON.parse(raw === "" ? "{}" : raw);
    return v && typeof v === "object" && !Array.isArray(v) ? v : null;
  } catch {
    return null;
  }
}

const isoOf = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, "Z");
const msOf = (iso) => Date.parse(iso);

// The path is the project's own API prefix: a session opens one project, so a
// browser holds one cookie per board and a second accept replaces no other.
function cookieHeader(project, value, maxAge) {
  return `${MEMBER_COOKIE}=${value}; Path=/api/hosted-board/${project}; HttpOnly; Secure; SameSite=Lax; Max-Age=${maxAge}`;
}

function withCookie(status, body, cookie) {
  const res = json(status, body);
  res.headers.set("set-cookie", cookie);
  return res;
}

function event(env, project, kind, actor, payload, t) {
  return env.DB.prepare(EVENT_INSERT_SQL).bind(project, "", kind, actor, JSON.stringify(payload), t);
}

// ── the invite token ────────────────────────────────────────────────────────
const enc = new TextEncoder();

function b64url(buf) {
  let s = "";
  for (const b of new Uint8Array(buf)) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function unb64url(s) {
  if (!/^[A-Za-z0-9_-]+$/.test(s)) return null;
  try {
    const bin = atob(s.replace(/-/g, "+").replace(/_/g, "/") + "=".repeat((4 - (s.length % 4)) % 4));
    return Uint8Array.from(bin, (c) => c.charCodeAt(0));
  } catch {
    return null;
  }
}

// The HMAC key of the invite tokens, derived from HARNESS_SECRET. null when the
// worker has no secret (then no token verifies).
async function inviteKey(env) {
  if (typeof env.HARNESS_SECRET !== "string" || env.HARNESS_SECRET === "") return null;
  const root = await crypto.subtle.importKey("raw", enc.encode(env.HARNESS_SECRET), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const derived = await crypto.subtle.sign("HMAC", root, enc.encode("hosted-board-invite-v1"));
  return crypto.subtle.importKey("raw", derived, { name: "HMAC", hash: "SHA-256" }, false, ["sign", "verify"]);
}

const signed = (project, inviteId, exp) => enc.encode(`v1.${project}.${inviteId}.${exp}`);

export async function signInvite(env, project, inviteId, expiresEpoch) {
  const key = await inviteKey(env);
  if (!key) throw new Error("hosted-board invite: HARNESS_SECRET is not set");
  const sig = await crypto.subtle.sign("HMAC", key, signed(project, inviteId, expiresEpoch));
  return `v1.${inviteId}.${expiresEpoch}.${b64url(sig)}`;
}

// -> { inviteId, exp } when the token is well formed and its signature is
// good for this project, else null. crypto.subtle.verify compares in constant time.
async function verifyInvite(env, project, token) {
  if (typeof token !== "string" || token.length > 512) return null;
  const m = /^v1\.([A-Za-z0-9-]{1,64})\.(\d{1,12})\.([A-Za-z0-9_-]{1,128})$/.exec(token);
  if (!m) return null;
  const sig = unb64url(m[3]);
  const key = await inviteKey(env);
  if (!sig || !key) return null;
  const ok = await crypto.subtle.verify("HMAC", key, sig, signed(project, m[1], m[2]));
  return ok ? { inviteId: m[1], exp: Number(m[2]) } : null;
}

// ── shapes ──────────────────────────────────────────────────────────────────
// status: revoked | active | invited (a pending invite not yet expired) |
// invite_expired (a pending invite past its expiry, or none).
function memberOut(row, pending, t) {
  const inv = pending || null;
  let status;
  if (row.revoked_at) status = "revoked";
  else if (row.accepted_at) status = "active";
  else if (inv && inv.expires_at > t) status = "invited";
  else status = "invite_expired";
  return {
    id: row.id, kind: row.kind, email: row.email, displayName: row.display_name, role: row.role, status,
    invitedBy: row.invited_by, invitedAt: row.invited_at, acceptedAt: row.accepted_at, revokedAt: row.revoked_at,
    invite: inv && !row.revoked_at && !row.accepted_at
      ? { id: inv.id, role: inv.role, createdAt: inv.created_at, expiresAt: inv.expires_at, mailStatus: inv.mail_status }
      : null,
  };
}

// The newest pending invite of each member id.
function newestPending(rows) {
  const by = new Map();
  for (const r of rows) {
    const cur = by.get(r.member_id);
    if (!cur || r.created_at > cur.created_at) by.set(r.member_id, r);
  }
  return by;
}

async function pendingOf(env, project, ids) {
  if (!ids.length) return new Map();
  const rows = (await env.DB.prepare(PENDING_INVITES_SQL).bind(project, JSON.stringify(ids)).all()).results || [];
  return newestPending(rows);
}

// ── handlers ────────────────────────────────────────────────────────────────
async function me({ actor }) {
  return json(200, {
    role: actor.role,
    member: actor.memberId
      ? { id: actor.memberId, kind: actor.kind, displayName: actor.actorName, email: actor.email ?? null }
      : null,
  });
}

async function list({ env, project, t }) {
  const [k] = await Promise.all([memberKnobs(env), agentsOf(env, project, t)]);
  const rows = (await env.DB.prepare(MEMBERS_LIST_SQL).bind(project, k.membersPageMax + 1).all()).results || [];
  const truncated = rows.length > k.membersPageMax;
  const page = truncated ? rows.slice(0, k.membersPageMax) : rows;
  const pending = await pendingOf(env, project, page.map((r) => r.id));
  return json(200, { members: page.map((r) => memberOut(r, pending.get(r.id), t)), truncated });
}

async function invite({ req, env, project, actor, t }) {
  const body = await readBody(req);
  if (!body) return bad("body");
  const k = await memberKnobs(env);
  const email = typeof body.email === "string" ? body.email.trim().toLowerCase() : "";
  if (!email || email.length > EMAIL_MAX || !EMAIL_RE.test(email)) return bad("email");
  if (typeof body.role !== "string" || !MEMBER_ROLES.has(body.role)) return bad("role");
  const role = body.role;
  let displayName = email;
  if (body.displayName !== undefined && body.displayName !== null) {
    if (typeof body.displayName !== "string" || body.displayName.trim() === "" || body.displayName.trim().length > k.displayNameMax) return bad("displayName");
    if (reservedName(body.displayName)) return bad("displayName"); // BH-11901: a name the gates read as the harness
    displayName = body.displayName.trim();
  }

  const existing = await env.DB.prepare(MEMBER_BY_EMAIL_SQL).bind(project, email).first();
  if (existing && !existing.revoked_at && existing.accepted_at) return json(409, { error: "already_member" });
  let seenInvite = null; // the pending invite this request read, if any
  if (existing && !existing.revoked_at) {
    // A live pending invite with the same role: no second mail (dedup before
    // the spend). Another role supersedes it with a new invite.
    const live = (await pendingOf(env, project, [existing.id])).get(existing.id);
    seenInvite = live ? live.id : null;
    if (live && live.expires_at > t && live.role === role) return json(409, { error: "invite_pending", expiresAt: live.expires_at });
  }

  const memberId = existing ? existing.id : crypto.randomUUID();
  const inviteId = crypto.randomUUID();
  const exp = Math.floor(msOf(t) / 1000) + k.inviteExpiryDays * 86400;
  const expiresAt = isoOf(exp * 1000);
  const stmts = [];
  const payload = { memberId, inviteId, role };
  if (existing) {
    // A re-invite of a pending or a revoked member: the same row, the new role,
    // not revoked and not yet joined. Its older invites are superseded. The
    // first statement writes only when the member and its pending invite are
    // still as read above; the others only when the first one did.
    stmts.push(env.DB.prepare(REINVITE_SQL).bind(inviteId, project, memberId, role, actor.actorId, t, expiresAt,
      existing.accepted_at, existing.revoked_at, seenInvite));
    stmts.push(env.DB.prepare(SUPERSEDE_SQL).bind(project, memberId, t, inviteId));
    stmts.push(env.DB.prepare(REINVITE_MEMBER_SQL).bind(memberId, project, role, displayName, actor.actorId, t, inviteId));
    stmts.push(env.DB.prepare(REINVITE_EVENT_SQL).bind(project, actor.actorId, JSON.stringify(payload), t, inviteId));
  } else {
    stmts.push(env.DB.prepare(`INSERT INTO hosted_board_members (id, project, kind, email, display_name, role, invited_by,
      invited_at, updated_at) VALUES (?1,?2,'person',?3,?4,?5,?6,?7,?7)`)
      .bind(memberId, project, email, displayName, role, actor.actorId, t));
    stmts.push(env.DB.prepare(`INSERT INTO hosted_board_invites (id, project, member_id, role, invited_by, created_at, expires_at, mail_status)
      VALUES (?1,?2,?3,?4,?5,?6,?7,'pending')`).bind(inviteId, project, memberId, role, actor.actorId, t, expiresAt));
    stmts.push(event(env, project, "member_invited", actor.actorId, payload, t));
  }
  let out;
  try {
    out = await env.DB.batch(stmts);
  } catch (e) {
    // A concurrent invite of the same email won the unique (project, email).
    if (/UNIQUE constraint failed: hosted_board_members/.test(String(e && e.message))) return json(409, { error: "invite_pending" });
    throw e;
  }
  if (existing && Number(out[0] && out[0].meta && out[0].meta.changes) !== 1) {
    // The row changed after the read: the person joined, or another invite won. No mail.
    const now = await env.DB.prepare(MEMBER_BY_ID_SQL).bind(memberId, project).first();
    return json(409, { error: now && now.accepted_at && !now.revoked_at ? "already_member" : "invite_pending" });
  }

  const inviteUrl = `${k.consoleOrigin}/board/${project}/accept#invite=${await signInvite(env, project, inviteId, exp)}`;
  const mail = await mailSeam(env).send({
    to: email,
    from: k.mailFrom,
    subject: `You are invited to the ${project} product board`,
    text: `${actor.actorName || "The board owner"} invited you to the ${project} product board as ${role}.\n\n`
      + `Open this link to join. It works once and expires on ${expiresAt}.\n\n${inviteUrl}\n`,
    idempotencyKey: `hosted-board-invite-${inviteId}`,
    timeoutMs: k.mailTimeoutMs,
  });
  const status = mail && ["sent", "failed", "not-configured"].includes(mail.status) ? mail.status : "failed";
  await env.DB.prepare("UPDATE hosted_board_invites SET mail_status=?3, mail_id=?4 WHERE id=?1 AND project=?2")
    .bind(inviteId, project, status, status === "sent" ? mail.id : null).run();
  const answer = { memberId, inviteId, expiresAt, mail: status };
  if (status !== "sent") answer.inviteUrl = inviteUrl;
  return json(201, answer);
}

async function setRole({ req, env, project, actor, t, m }) {
  const body = await readBody(req);
  if (!body) return bad("body");
  if (typeof body.role !== "string" || !MEMBER_ROLES.has(body.role)) return bad("role");
  const id = seg(m[2]);
  const row = id === null ? null : await env.DB.prepare(MEMBER_BY_ID_SQL).bind(id, project).first();
  if (!row) return noMember();
  if (row.kind === "agent") return agentManaged(project);
  if (row.revoked_at) return json(409, { error: "revoked" });
  await env.DB.batch([
    env.DB.prepare("UPDATE hosted_board_members SET role=?3, updated_at=?4 WHERE id=?1 AND project=?2").bind(row.id, project, body.role, t),
    event(env, project, "member_role", actor.actorId, { memberId: row.id, from: row.role, to: body.role }, t),
  ]);
  const pending = await pendingOf(env, project, [row.id]);
  return json(200, memberOut({ ...row, role: body.role, updated_at: t }, pending.get(row.id), t));
}

async function revoke({ env, project, actor, t, m }) {
  const id = seg(m[2]);
  const row = id === null ? null : await env.DB.prepare(MEMBER_BY_ID_SQL).bind(id, project).first();
  if (!row) return noMember();
  if (row.kind === "agent") return agentManaged(project);
  if (row.revoked_at) return json(200, memberOut(row, null, t));
  await env.DB.batch([
    env.DB.prepare("UPDATE hosted_board_members SET revoked_at=?3, updated_at=?3 WHERE id=?1 AND project=?2 AND revoked_at IS NULL")
      .bind(row.id, project, t),
    env.DB.prepare(SESSIONS_REVOKE_SQL).bind(project, row.id, t),
    env.DB.prepare(INVITES_REVOKE_SQL).bind(project, row.id, t),
    event(env, project, "member_revoked", actor.actorId, { memberId: row.id }, t),
  ]);
  return json(200, memberOut({ ...row, revoked_at: t, updated_at: t }, null, t));
}

// No credential: the signed token is the credential. 3 statements: the knobs,
// the invite row, the accept batch.
async function acceptInvite({ req, env, t, m }) {
  const project = m[1];
  const body = await readBody(req);
  if (!body) return bad("body");
  const v = await verifyInvite(env, project, body.token);
  if (!v) return bad("invite");
  if (v.exp * 1000 <= msOf(t)) return gone("expired");
  const [k, inv] = await Promise.all([
    memberKnobs(env),
    env.DB.prepare(INVITE_BY_ID_SQL).bind(v.inviteId, project).first(),
  ]);
  if (!inv) return gone("expired"); // a signed invite whose row retention removed
  if (inv.accepted_at) return gone("used");
  if (inv.revoked_at) {
    const member = await env.DB.prepare(MEMBER_BY_ID_SQL).bind(inv.member_id, project).first();
    return gone(!member || member.revoked_at ? "revoked" : "superseded");
  }
  if (inv.expires_at <= t) return gone("expired");

  const value = [...crypto.getRandomValues(new Uint8Array(32))].map((b) => b.toString(16).padStart(2, "0")).join("");
  const hash = await sha256Hex(value);
  const sid = crypto.randomUUID();
  const maxAge = k.sessionDays * 86400;
  const expiresAt = isoOf(msOf(t) + maxAge * 1000);
  const out = await env.DB.batch([
    env.DB.prepare(ACCEPT_CLAIM_SQL).bind(inv.id, project, t, sid),
    env.DB.prepare(ACCEPT_SESSION_SQL).bind(hash, sid, t, expiresAt, inv.id, project),
    env.DB.prepare(ACCEPT_MEMBER_SQL).bind(inv.member_id, project, t, hash),
    env.DB.prepare(ACCEPT_EVENT_SQL).bind(project, inv.member_id, JSON.stringify({ memberId: inv.member_id, inviteId: inv.id }), t, hash),
    env.DB.prepare(MEMBER_BY_ID_SQL).bind(inv.member_id, project),
  ]);
  const inserted = Number(out[1] && out[1].meta && out[1].meta.changes) === 1;
  if (!inserted) return gone("used");
  const member = (out[4] && out[4].results && out[4].results[0]) || { role: inv.role };
  return withCookie(200, { project, role: member.role, memberId: inv.member_id }, cookieHeader(project, value, maxAge));
}

// A member session only: revokes this session and clears the cookie.
async function signOut({ req, env, t, m }) {
  const project = m[1];
  const actor = await authHostedBoard(req, env, project, t);
  if (!actor) return unauthorized();
  const value = memberCookie(req);
  if (!actor.sessionId || value === null) return bad("session");
  await env.DB.prepare(SESSION_SIGN_OUT_SQL).bind(await sha256Hex(value), project, t).run();
  return withCookie(200, { ok: true }, cookieHeader(project, "", 0));
}

// TEST ONLY. Opens a session for a live member of the path project, so a test
// signs in without the invite mail. It answers only when ALL three hold:
//   1. env.HOSTED_BOARD_TEST_SESSION === "1";
//   2. env.HARNESS_ENV is set and is not "production" (unset = production);
//   3. header x-hosted-board-test-secret equals a non-empty
//      env.HOSTED_BOARD_TEST_SECRET (constant-time compare).
// Every other case answers the catch-all body, so production shows no route.
// The production wrangler.jsonc sets none of the three.
const notFound = () => json(404, { error: "unknown endpoint", worker: "harness-jobs" });

async function sameSecret(given, want) {
  // Compare the SHA-256 of each side: equal length, so the XOR loop runs the
  // same time whatever the input.
  const [a, b] = await Promise.all([sha256Hex(given), sha256Hex(want)]);
  let diff = 0;
  for (let i = 0; i < a.length; i += 1) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

export async function testSessionOpen(req, env) {
  if (env.HOSTED_BOARD_TEST_SESSION !== "1") return false;
  const stage = typeof env.HARNESS_ENV === "string" ? env.HARNESS_ENV.trim() : "";
  if (stage === "" || stage === "production") return false;
  const want = typeof env.HOSTED_BOARD_TEST_SECRET === "string" ? env.HOSTED_BOARD_TEST_SECRET.trim() : "";
  if (want === "") return false;
  const given = req.headers.get("x-hosted-board-test-secret");
  if (given === null || given === "") return false;
  return sameSecret(given.trim(), want);
}

async function testSession({ req, env, t, m }) {
  if (!(await testSessionOpen(req, env))) return notFound();
  const project = m[1];
  const body = await readBody(req);
  if (!body || typeof body.memberId !== "string" || body.memberId === "") return bad("memberId");
  const [k, row] = await Promise.all([
    memberKnobs(env),
    env.DB.prepare(MEMBER_BY_ID_SQL).bind(body.memberId, project).first(),
  ]);
  if (!row || row.revoked_at) return noMember();
  const value = [...crypto.getRandomValues(new Uint8Array(32))].map((b) => b.toString(16).padStart(2, "0")).join("");
  const maxAge = k.sessionDays * 86400;
  await env.DB.prepare(`INSERT INTO hosted_board_sessions (token_hash, id, project, member_id, created_at, expires_at)
    VALUES (?1,?2,?3,?4,?5,?6)`).bind(await sha256Hex(value), crypto.randomUUID(), project, row.id, t, isoOf(msOf(t) + maxAge * 1000)).run();
  return withCookie(200, { project, role: row.role, memberId: row.id }, cookieHeader(project, value, maxAge));
}

// ── routes ──────────────────────────────────────────────────────────────────
// Spread by ./hosted-board.js before its catch-all row, in this order.
export const routes = [
  ["GET", re("\\/me"), authed("read", me)],
  ["GET", re("\\/members"), authed("members.read", list)],
  ["POST", re("\\/members\\/invite"), authed("members.manage", invite)],
  ["POST", re(`\\/members\\/${SEG}\\/role`), authed("members.manage", setRole)],
  ["POST", re(`\\/members\\/${SEG}\\/revoke`), authed("members.manage", revoke)],
  ["POST", re("\\/invites\\/accept"), acceptInvite],
  ["POST", re("\\/session\\/sign-out"), signOut],
  ["POST", re("\\/test-session"), testSession],
];
