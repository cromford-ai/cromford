// hosted-board-intake routes — BH-8922 (BH-7913.5): the steps of one tick of
// the board-intake lane (bin/hosted-board-intake.sh), which copies a project's
// connected tracker into the hosted board. GATED: only HARNESS_SECRET reaches
// them; a hosted-board token never does. The lane reads the tracker, this
// worker never calls one. SQL and settings: ../lib/hosted-board-intake.js.
// Doc: docs/HOSTED-BOARD.md.
//
// POST /api/hosted-board-intake/<project>/<step>, a JSON body, answers 200 or
// {error, reason?}: 400 with the name of the bad field, 409 as below.
//
//   begin {source, keyPrefix, box?}   takes the lease of the project's tick.
//     200 {lease, watermark, overlapS, failCount, writes}: failCount is the
//     failed ticks in a row before this one, writes every open write, oldest
//     first. 409 mirror_off | adopted | no_key_prefix | board_archived |
//     source_changed | lease_held | has_hosted_tickets.
//   diff {lease, rows: [{externalId, updatedAt, commentCount}]}
//     200 {read: [external ids]}: the listed tickets that are new or changed,
//     then open tickets that are half stored (a tick died between two applies)
//     or were not read for hosted_board.intake_stale_hours.
//   apply {lease, ticket, comments, more?}   stores one ticket read.
//     ticket {externalId, title, body, status, externalStatus, waitingOn,
//     triageVerdict, labels, url, updatedAt}: status is a board status,
//     externalStatus the tracker's own name, updatedAt null keeps the stored one.
//     comments [{id, author, body, createdAt, internal}]. A long thread goes in
//     several applies; each but the last says more: true.
//     200 {ticketsInserted, ticketsUpdated, commentsInserted, commentsUpdated}.
//     409 key_taken when a ticket of the board has that key or number already.
//   write {lease, id, to, error?}   one state change of a recorded write:
//     pending > sending > sent > done, sending > done, sending > failed.
//     200 {ok}; 409 state, with the status the write has (null: no such write).
//   end {lease, ok, watermark?, error?}   frees the lease, stores the result.
//     200 {open, failCount}: the open writes, the failed ticks in a row.
//
// Every step but begin is 409 lease_lost, and writes nothing, when the lease is
// not this tick's any more. apply and write extend it.
//
// POST /api/hosted-board/<project>/adopt is here too, as `adoptRoutes`. It is
// NOT gated by HARNESS_SECRET: ./hosted-board.js spreads it into its open
// family, where only an operator token opens it. See adopt below.

import { json } from "../lib/http.js";
import { ensureColumns } from "../lib/core.js";
import { invalidateSettings } from "../lib/settings-cache.js";
import { STATUSES, authed, forbidden } from "../lib/hosted-board.js";
import {
  MIRROR_BOARD, WRITE_FROM, intakeSettings, intakeSettingsStmt,
  MIRROR_BOARD_SQL, BOARD_CREATE_SQL, ADOPTED_SQL, LEASE_CLAIM_SQL, LEASE_EXTEND_SQL, LEASE_END_SQL,
  OPEN_WRITES_SQL, OPEN_WRITES_COUNT_SQL, TICKETS_BY_EXTERNAL_SQL, STALE_TICKETS_SQL, OLDEST_READ_SQL,
  TICKET_INSERT_SQL, TICKET_UPDATE_SQL, COMMENTS_INSERT_SQL, COMMENTS_UPDATE_SQL, TICKET_READ_SQL,
  WRITE_STEP_SQL, WRITE_STATUS_SQL,
  ADOPT_CLAIM_SQL, ADOPT_TICKETS_SQL, ADOPT_EVENT_SQL, ADOPT_SWITCH_SQL, adoptState, adoptRemaining,
} from "../lib/hosted-board-intake.js";
import { MIRROR_SOURCES } from "../lib/tracker-mirror-sources.js";

const KEY_PREFIX_RE = /^[A-Z][A-Z0-9]{0,9}$/;
const BOX_RE = /^[A-Za-z0-9._-]{1,63}$/;
const idOk = (source, id) => MIRROR_SOURCES.get(source).externalId.test(id);

const bad = (field) => json(400, { error: field });
const refuse = (error, reason) => json(409, { error, reason });
const leaseLost = () => refuse("lease_lost", "Another tick holds the lease of this project, or it ended. Nothing was written.");
const blank = (s) => typeof s !== "string" || s.trim() === "";
const textOrNull = (v) => v === undefined || v === null || typeof v === "string";
const changes = (r) => Number(r && r.meta && r.meta.changes) || 0;
const plus = (t, seconds) => iso(new Date(Date.parse(t) + seconds * 1000).toISOString());

// A tracker time as UTC with no fraction, or null when it is not one.
function iso(v) {
  if (typeof v !== "string" || !/^\d{4}-\d{2}-\d{2}T/.test(v)) return null;
  const ms = Date.parse(v);
  return Number.isNaN(ms) ? null : new Date(ms).toISOString().replace(/\.\d{3}Z$/, "Z");
}

// The board row and the settings of the project, one batch.
async function readTick(env, project) {
  const [b, s] = await env.DB.batch([
    env.DB.prepare(MIRROR_BOARD_SQL).bind(project, MIRROR_BOARD),
    intakeSettingsStmt(env, project),
  ]);
  return { board: (b.results || [])[0] || null, k: intakeSettings(project, s.results) };
}

const holds = (board, lease, t) => !!board && board.mirror_lease_id === lease && board.mirror_lease_until > t;

// ── begin ───────────────────────────────────────────────────────────────────
const adoptedRefusal = (project) => refuse("adopted", `${project} was adopted: the board owns its tickets and the mirror is over.`);

async function begin({ env, project, body, t }) {
  const { source, keyPrefix } = body;
  const box = body.box ?? "unknown";
  if (!MIRROR_SOURCES.has(source)) return bad("source");
  if (typeof box !== "string" || !BOX_RE.test(box)) return bad("box");
  const { board, k } = await readTick(env, project);
  if (k.state === "adopted") return adoptedRefusal(project);
  if (k.state !== "on") return refuse("mirror_off", `The settings row tracker_mirror.${project} is not 1.`);
  if (!board && !(typeof keyPrefix === "string" && KEY_PREFIX_RE.test(keyPrefix))) {
    return refuse("no_key_prefix", `${project} has no board and no usable key prefix. Set ticket_key_prefix in the project registry.`);
  }
  const lease = `${box}.${crypto.randomUUID()}`;
  const out = await env.DB.batch([
    ...(board ? [] : [env.DB.prepare(BOARD_CREATE_SQL).bind(project, MIRROR_BOARD, keyPrefix, t)]),
    env.DB.prepare(LEASE_CLAIM_SQL).bind(project, MIRROR_BOARD, source, lease, plus(t, k.leaseS), t),
    env.DB.prepare(MIRROR_BOARD_SQL).bind(project, MIRROR_BOARD),
    env.DB.prepare(OPEN_WRITES_SQL).bind(project),
    env.DB.prepare(ADOPTED_SQL).bind(project),
  ]);
  const [claimed, after, open, adopted] = out.slice(-4);
  const row = (after.results || [])[0];
  if (changes(claimed) === 0) return beginRefusal(project, source, row, adopted.results[0].adopted === 1, t);
  return json(200, {
    lease,
    watermark: row.mirror_watermark ?? null,
    overlapS: k.overlapS,
    failCount: Number(row.mirror_fail_count) || 0,
    writes: (open.results || []).map((w) => ({
      id: w.id, ticketId: w.ticket_id, externalId: w.external_id, verb: w.verb, payload: JSON.parse(w.payload),
      actorName: w.actor_name, status: w.status,
    })),
  });
}

// Why LEASE_CLAIM_SQL took nothing, from the reads of the same batch.
function beginRefusal(project, source, row, adopted, t) {
  if (row.archived_at) return refuse("board_archived", `The board of ${project} is archived.`);
  if (row.mirror_source && row.mirror_source !== source) {
    return refuse("source_changed", `The board of ${project} is a mirror of ${row.mirror_source}. It cannot also hold the tickets of ${source}.`);
  }
  if (row.mirror_lease_id && row.mirror_lease_until > t) {
    const holder = row.mirror_lease_id.slice(0, row.mirror_lease_id.lastIndexOf("."));
    return refuse("lease_held", `A tick on ${holder} holds the lease until ${row.mirror_lease_until}.`);
  }
  if (!row.mirror_source) return refuse("has_hosted_tickets", `${project} has tickets of its own on this board, so it cannot become a mirror.`);
  if (adopted) return adoptedRefusal(project);
  return refuse("mirror_off", `The settings row tracker_mirror.${project} is not 1.`);
}

// ── diff ────────────────────────────────────────────────────────────────────
// A tracker count below the stored one is a comment deleted there: the copy
// stays, so there is nothing to read.
async function diff({ env, project, body, t }) {
  const { lease, rows } = body;
  const { board, k } = await readTick(env, project);
  if (!holds(board, lease, t)) return leaseLost();
  const source = board.mirror_source;
  if (!Array.isArray(rows) || rows.some((r) => !r || !idOk(source, String(r.externalId ?? "")))) return bad("rows");
  const ids = [...new Set(rows.map((r) => String(r.externalId)))];
  const [known, stale, oldest] = await env.DB.batch([
    env.DB.prepare(TICKETS_BY_EXTERNAL_SQL).bind(project, source, JSON.stringify(ids)),
    env.DB.prepare(STALE_TICKETS_SQL).bind(project, source, plus(t, -k.staleHours * 3600), k.staleReadsMax),
    env.DB.prepare(OLDEST_READ_SQL).bind(project, source),
  ]);
  const have = new Map((known.results || []).map((r) => [r.external_id, r]));
  const read = new Set();
  for (const r of rows) {
    const id = String(r.externalId);
    const h = have.get(id);
    const updatedAt = iso(r.updatedAt);
    if (!h || !h.external_read_at || updatedAt !== h.updated_at
      || (Number.isInteger(r.commentCount) && r.commentCount > Number(h.comment_count))
      // A change in the second of the last read can be missing from that read.
      || updatedAt > plus(h.external_read_at, -k.overlapS)) read.add(id);
  }
  for (const r of stale.results || []) read.add(r.external_id);
  // The first copy lists open tickets only, and can take more than one tick. A
  // ticket that closed after its read is in no such list, so the first watermark
  // may not be newer than the oldest read.
  const first = board.mirror_watermark ? null : oldest.results?.[0]?.external_read_at ?? null;
  return json(200, { read: [...read], oldestRead: first });
}

// ── apply ───────────────────────────────────────────────────────────────────
// The key and number of a mirrored ticket: the tracker's own key, or the
// board's prefix for a tracker that has numbers only. number is null for a key with
// another prefix (TICKET_INSERT_SQL gives it one below zero).
function keyOf(source, externalId, prefix) {
  if (!MIRROR_SOURCES.get(source).ownKeys) return { key: `${prefix}-${externalId}`, number: Number(externalId) };
  const i = externalId.lastIndexOf("-");
  return { key: externalId, number: externalId.slice(0, i) === prefix ? Number(externalId.slice(i + 1)) : null };
}

// The checked comments as COMMENTS_INSERT_SQL reads them, or null. Two copies
// of one id in a page are one comment, the last one.
function commentPage(comments, t) {
  if (!Array.isArray(comments)) return null;
  const out = new Map();
  for (const c of comments) {
    if (!c || blank(c.id) || typeof c.body !== "string" || !textOrNull(c.author)) return null;
    if (c.internal !== undefined && typeof c.internal !== "boolean") return null;
    out.set(c.id, { n: crypto.randomUUID(), x: c.id, a: c.author || null, b: c.body, i: c.internal === true ? 1 : 0, c: iso(c.createdAt) ?? t });
  }
  return [...out.values()];
}

async function apply({ env, project, body, t }) {
  const { lease, ticket, more } = body;
  if (!ticket || typeof ticket !== "object") return bad("ticket");
  if (typeof ticket.title !== "string") return bad("title");
  if (!textOrNull(ticket.body)) return bad("body");
  if (!STATUSES.has(ticket.status)) return bad("status");
  if (!textOrNull(ticket.externalStatus)) return bad("externalStatus");
  if (!textOrNull(ticket.waitingOn)) return bad("waitingOn");
  if (!textOrNull(ticket.triageVerdict)) return bad("triageVerdict");
  if (!Array.isArray(ticket.labels) || ticket.labels.some((l) => typeof l !== "string")) return bad("labels");
  if (more !== undefined && typeof more !== "boolean") return bad("more");
  const comments = commentPage(body.comments, t);
  if (!comments) return bad("comments");
  const { board, k } = await readTick(env, project);
  if (!holds(board, lease, t)) return leaseLost();
  const source = board.mirror_source;
  const ext = ticket.externalId;
  if (typeof ext !== "string" || !idOk(source, ext)) return bad("externalId");

  const { key, number } = keyOf(source, ext, board.key_prefix);
  const updatedAt = iso(ticket.updatedAt);
  const fields = [
    blank(ticket.title) ? key : ticket.title.trim(), ticket.body ?? null, ticket.status, ticket.externalStatus ?? null,
    String(ticket.waitingOn ?? "").trim().toLowerCase() === "client" ? "client" : "team", ticket.triageVerdict || null,
    JSON.stringify(ticket.labels), typeof ticket.url === "string" && ticket.url.startsWith("https://") ? ticket.url : null, updatedAt,
  ];
  // No adapter gives the creation time. The earliest time in the read is the
  // closest known one.
  const createdAt = [updatedAt ?? t, ...comments.map((c) => c.c)].sort()[0];
  const tick = [project, MIRROR_BOARD, lease, t];
  const page = JSON.stringify(comments);
  let out;
  try {
    out = await env.DB.batch([
      env.DB.prepare(LEASE_EXTEND_SQL).bind(...tick, plus(t, k.leaseS)),
      env.DB.prepare(TICKET_INSERT_SQL).bind(...tick, source, ext, crypto.randomUUID(), key, number, ...fields, createdAt),
      env.DB.prepare(TICKET_UPDATE_SQL).bind(...tick, source, ext, ...fields),
      env.DB.prepare(COMMENTS_INSERT_SQL).bind(...tick, source, ext, page),
      env.DB.prepare(COMMENTS_UPDATE_SQL).bind(...tick, source, page),
      env.DB.prepare(TICKET_READ_SQL).bind(...tick, source, ext, more === true ? 1 : 0),
    ]);
  } catch (e) {
    if (!/UNIQUE constraint failed: hosted_board_tickets\./.test(String(e && e.message))) throw e;
    return refuse("key_taken", `Another ticket of this board has the key or the number of ${key}.`);
  }
  if (changes(out[0]) === 0) return leaseLost();
  return json(200, {
    ticketsInserted: changes(out[1]), ticketsUpdated: changes(out[2]), commentsInserted: changes(out[3]), commentsUpdated: changes(out[4]),
  });
}

// ── write ───────────────────────────────────────────────────────────────────
async function write({ env, project, body, t }) {
  const { lease, id, to, error } = body;
  if (blank(id)) return bad("id");
  if (typeof to !== "string" || !Object.prototype.hasOwnProperty.call(WRITE_FROM, to)) return bad("to");
  if (to === "failed" ? blank(error) : !textOrNull(error)) return bad("error");
  const { board, k } = await readTick(env, project);
  if (!holds(board, lease, t)) return leaseLost();
  const tick = [project, MIRROR_BOARD, lease, t];
  const [extended, stepped, now] = await env.DB.batch([
    env.DB.prepare(LEASE_EXTEND_SQL).bind(...tick, plus(t, k.leaseS)),
    env.DB.prepare(WRITE_STEP_SQL).bind(...tick, id, to, to === "failed" ? error.slice(0, k.errorMax) : null, JSON.stringify(WRITE_FROM[to])),
    env.DB.prepare(WRITE_STATUS_SQL).bind(id, project),
  ]);
  if (changes(extended) === 0) return leaseLost();
  if (changes(stepped) === 1) return json(200, { ok: true });
  const status = (now.results || [])[0]?.status ?? null;
  return json(409, { error: "state", status, reason: status === null ? "No such write in this project." : `The write is ${status}, so it cannot become ${to}.` });
}

// ── end ─────────────────────────────────────────────────────────────────────
async function end({ env, project, body, t }) {
  const { lease, ok, error } = body;
  if (typeof ok !== "boolean") return bad("ok");
  if (!ok && blank(error)) return bad("error");
  const given = body.watermark ?? null;
  const watermark = iso(given);
  if (given !== null && watermark === null) return bad("watermark");
  const { k } = await readTick(env, project);
  const [ended, after, open] = await env.DB.batch([
    env.DB.prepare(LEASE_END_SQL).bind(project, MIRROR_BOARD, lease, t, ok ? 1 : 0, watermark, ok ? null : error.slice(0, k.errorMax)),
    env.DB.prepare(MIRROR_BOARD_SQL).bind(project, MIRROR_BOARD),
    env.DB.prepare(OPEN_WRITES_COUNT_SQL).bind(project),
  ]);
  if (changes(ended) === 0) return leaseLost();
  return json(200, { open: Number(open.results[0].n), failCount: Number(after.results[0].mirror_fail_count) });
}

const STEPS = { begin, diff, apply, write, end };

export const routes = [
  [
    "POST", /^\/api\/hosted-board-intake\/([a-z0-9][a-z0-9-]{0,62})\/(begin|diff|apply|write|end)$/,
    async ({ env, body, t, m }) => {
      const b = body && typeof body === "object" ? body : {};
      if (m[2] !== "begin" && blank(b.lease)) return bad("lease");
      await Promise.all(["hosted_board_boards", "hosted_board_tickets", "hosted_board_comments"].map((table) => ensureColumns(env, table)));
      return STEPS[m[2]]({ env, project: m[1], body: b, t });
    },
  ],
];

// ── adopt ───────────────────────────────────────────────────────────────────
// One way: the board owns the project's tickets and the mirror is over. The
// tracker is not changed. The body is not read.
//   200 {adopted, tickets, remaining}: the tickets that changed owner, and the
//     connection rows [{where, row, value}] that are still to be set
//   200 {adopted, already, remaining} when it was adopted before; no write
//   403 for anyone but the operator, an owner included
//   409 {error, reason}: adopt_disabled | not_mirrored | mid_tick (with
//     `until`, the end of the lease) | writes_open | first_copy
function adoptAnswer(project, s, t) {
  if (!s.enabled) return refuse("adopt_disabled", "Adopt is off. Set the settings row hosted_board.adopt_enabled to 1 first.");
  if (!s.board || !s.board.mirror_source) return refuse("not_mirrored", `${project} is not mirrored from a tracker, so there is nothing to adopt.`);
  if (s.mirror === "adopted") return json(200, { adopted: true, already: true, remaining: adoptRemaining(project, s) });
  const { mirror_lease_id: lease, mirror_lease_until: until } = s.board;
  if (lease && until > t) {
    return json(409, { error: "mid_tick", until, reason: `A tick is copying ${project} now. Its lease ends at ${until} at the latest. Try again after it.` });
  }
  if (s.openWrites > 0) {
    return refuse("writes_open", `${s.openWrites} write${s.openWrites === 1 ? " is" : "s are"} not finished in ${s.board.mirror_source}, and an adopt would lose them. `
      + `The lane sends them while tracker_mirror.${project} is 1.`);
  }
  // The watermark is set when every ticket of the list is stored. Before that
  // the board misses tickets, and after an adopt no tick can bring them.
  if (!s.board.mirror_watermark) return refuse("first_copy", `The first copy of ${project} from ${s.board.mirror_source} is not complete, so tickets would be missing.`);
  return null;
}

async function adopt({ env, project, actor, t }) {
  if (actor.role !== "operator") return forbidden(actor, "adopt");
  const s = await adoptState(env, project);
  const answer = adoptAnswer(project, s, t);
  if (answer) return answer;
  const on = [project, MIRROR_BOARD, s.board.mirror_source, t];
  const [claimed, tickets] = await env.DB.batch([
    env.DB.prepare(ADOPT_CLAIM_SQL).bind(...on),
    env.DB.prepare(ADOPT_TICKETS_SQL).bind(...on),
    env.DB.prepare(ADOPT_EVENT_SQL).bind(...on, actor.actorId),
    env.DB.prepare(ADOPT_SWITCH_SQL).bind(...on, actor.actorId),
  ]);
  if (changes(claimed) === 0) {
    // Something landed since the read. The new state says what; a tick that
    // came and went in between is mid_tick too.
    return adoptAnswer(project, await adoptState(env, project), t)
      ?? refuse("mid_tick", `A tick copied ${project} while this request ran. Try again.`);
  }
  invalidateSettings(env);
  return json(200, { adopted: true, tickets: changes(tickets), remaining: adoptRemaining(project, s) });
}

// "read" only lets each valid credential in; adopt itself decides on the role.
// It is no row of ROLE_RULES, because an owner has every right the operator has there.
export const adoptRoutes = [
  ["POST", /^\/api\/hosted-board\/([a-z0-9][a-z0-9-]{0,62})\/adopt$/, authed("read", adopt)],
];
