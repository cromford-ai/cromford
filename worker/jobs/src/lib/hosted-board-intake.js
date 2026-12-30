// harness-jobs — the tracker intake of the hosted board (BH-8922): its SQL, its
// settings, and the rules of a write on a mirrored ticket. The routes are
// ../routes/hosted-board-intake.js (gated, the box lane) and
// ../routes/hosted-board.js (the people who write).
//
// Each read names its index in schema.d/*-bh-8922-hosted-board-intake.sql or
// core.d/bh-8922-hosted-board-intake.js, and
// test/hosted-board-intake-schema.bh-8922.test.js runs EXPLAIN QUERY PLAN on
// these strings. A partial index is used only when the query repeats its
// WHERE terms, so those terms stay as they are.
//
// THE LEASE. One tick of one project holds the lease on its board row
// (mirror_lease_id, mirror_lease_until). Every mirror write of a tick repeats
// `live` in its own WHERE, so a tick that lost its lease writes nothing.

import { BOARD_SQL, EVENT_INSERT_SQL } from "./hosted-board.js";
import { MIRROR_SOURCES } from "./tracker-mirror-sources.js";

// The mirrored tickets of a list (?3 a JSON array of external ids).
// ux_hosted_board_tickets_external.
export const TICKETS_BY_EXTERNAL_SQL = `SELECT id, external_id, updated_at, comment_count, external_read_at FROM hosted_board_tickets
  WHERE project=?1 AND source=?2 AND external_id IS NOT NULL AND external_id IN (SELECT value FROM json_each(?3))`;
// Open mirrored tickets last read before ?3, oldest first. First come those with
// no read time: a tick died between two pages of the thread, and the tracker's
// next list may not name the ticket again (it was closed, or lost its label).
// Two arms, because one OR would sort. idx_hosted_board_tickets_external_read.
const STALE_ARM = (read) => `SELECT external_id, external_read_at FROM hosted_board_tickets
  WHERE project=?1 AND source=?2 AND external_id IS NOT NULL AND status NOT IN ('done','closed') AND external_read_at ${read}`;
export const STALE_TICKETS_SQL = `${STALE_ARM("IS NULL")} UNION ALL ${STALE_ARM("< ?3")} ORDER BY external_read_at LIMIT ?4`;
// The oldest read of the open mirrored tickets. idx_hosted_board_tickets_external_read.
export const OLDEST_READ_SQL = `${STALE_ARM("IS NOT NULL")} ORDER BY external_read_at LIMIT 1`;
// The mirrored comments of one ticket read (?3 a JSON array of external ids).
// ux_hosted_board_comments_external.
export const COMMENTS_BY_EXTERNAL_SQL = `SELECT id, external_id FROM hosted_board_comments
  WHERE project=?1 AND source=?2 AND external_id IS NOT NULL AND external_id IN (SELECT value FROM json_each(?3))`;
// idx_hosted_board_comments_ticket.
export const COMMENT_COUNT_SQL = "SELECT COUNT(*) AS n FROM hosted_board_comments WHERE project=?1 AND ticket_id=?2 AND archived_at IS NULL";
// Every open write of a project, oldest first. idx_hosted_board_tracker_writes_open.
export const OPEN_WRITES_SQL = `SELECT id, ticket_id, external_id, verb, payload, actor_name, status FROM hosted_board_tracker_writes
  WHERE project=?1 AND status IN ('pending','sending','sent') ORDER BY created_at, rowid`;
export const OPEN_WRITES_COUNT_SQL = `SELECT COUNT(*) AS n FROM hosted_board_tracker_writes
  WHERE project=?1 AND status IN ('pending','sending','sent')`;
// The newest writes of one ticket, with no payload (it holds the comment text).
// The settings row hosted_board.tracker_writes_shown is the limit, ?3 its
// fallback, so the ticket page makes one statement for both.
// idx_hosted_board_tracker_writes_ticket.
export const TICKET_WRITES_SQL = `SELECT id, verb, status, error, created_at FROM hosted_board_tracker_writes
  WHERE project=?1 AND ticket_id=?2 ORDER BY created_at DESC, rowid DESC
  LIMIT COALESCE((SELECT CAST(value AS INTEGER) FROM settings WHERE key='hosted_board.tracker_writes_shown'
    AND value GLOB '[1-9]*' AND value NOT GLOB '*[^0-9]*'), ?3)`;
// The lowest ticket number of a board. ux_hosted_board_tickets_number.
export const MIN_NUMBER_SQL = "SELECT COALESCE(MIN(number), 0) AS n FROM hosted_board_tickets WHERE project=?1 AND board_id=?2";

// ── settings ────────────────────────────────────────────────────────────────
// Each fallback is the seed of the settings row it names
// (schema.d/*-bh-8922-hosted-board-intake.sql).
export const INTAKE_KNOB_DEFAULTS = {
  "hosted_board.intake_lease_s": 300,           // row hosted_board.intake_lease_s
  "hosted_board.intake_overlap_s": 60,          // row hosted_board.intake_overlap_s
  "hosted_board.intake_stale_hours": 24,        // row hosted_board.intake_stale_hours
  "hosted_board.intake_stale_reads_max": 10,    // row hosted_board.intake_stale_reads_max
  "hosted_board.tracker_error_max_chars": 300,  // row hosted_board.tracker_error_max_chars
};
export const TRACKER_WRITES_SHOWN = 10; // fallback of row hosted_board.tracker_writes_shown
const INTAKE_KNOB_KEYS = Object.keys(INTAKE_KNOB_DEFAULTS);
const SETTINGS_SQL = "SELECT key, value FROM settings WHERE key IN (SELECT value FROM json_each(?1))";

export const mirrorKey = (project) => `tracker_mirror.${project}`;
// The mirror switch: "1" is on, "adopted" is one-way over, anything else is off.
export function mirrorState(value) {
  const v = String(value ?? "").trim();
  return v === "1" ? "on" : v === "adopted" ? "adopted" : "off";
}

// One statement: the mirror switch of `project` and the intake knobs. The
// result goes to intakeSettings. A knob that is not an integer >= 1 is its
// fallback.
export const intakeSettingsStmt = (env, project) =>
  env.DB.prepare(SETTINGS_SQL).bind(JSON.stringify([mirrorKey(project), ...INTAKE_KNOB_KEYS]));
export function intakeSettings(project, results) {
  const k = { ...INTAKE_KNOB_DEFAULTS };
  let state = "off";
  for (const r of results || []) {
    const v = String(r.value ?? "").trim();
    if (r.key === mirrorKey(project)) state = mirrorState(v);
    else if (/^\d+$/.test(v) && Number(v) >= 1) k[r.key] = Number(v);
  }
  return {
    state,
    leaseS: k["hosted_board.intake_lease_s"],
    overlapS: k["hosted_board.intake_overlap_s"],
    staleHours: k["hosted_board.intake_stale_hours"],
    staleReadsMax: k["hosted_board.intake_stale_reads_max"],
    errorMax: k["hosted_board.tracker_error_max_chars"],
  };
}

// An adopted board stays adopted when the row is changed or deleted later.
export async function mirrorStateOf(env, project) {
  const [row, own] = await env.DB.batch([
    env.DB.prepare("SELECT value FROM settings WHERE key=?1").bind(mirrorKey(project)),
    env.DB.prepare(ADOPTED_SQL).bind(project),
  ]);
  return Number(own.results?.[0]?.adopted) === 1 ? "adopted" : mirrorState(row.results?.[0]?.value);
}

// ── the lease and the tick ──────────────────────────────────────────────────
export const MIRROR_BOARD = "product-board";

// ?1 project, ?2 board id, ?3 lease id, ?4 now: ux_hosted_board_boards_key.
const LIVE = `EXISTS (SELECT 1 FROM hosted_board_boards b WHERE b.project=?1 AND b.id=?2 AND b.mirror_lease_id=?3 AND b.mirror_lease_until > ?4)`;

export const MIRROR_BOARD_SQL = "SELECT * FROM hosted_board_boards WHERE project=?1 AND id=?2";
export const BOARD_CREATE_SQL = `INSERT OR IGNORE INTO hosted_board_boards (project, id, name, key_prefix, created_at)
  VALUES (?1,?2,'Product Board',?3,?4)`;
// A project was adopted when a ticket of the board has an external id: only an
// adopt makes one, and it needs a complete first copy. The switch row can be
// changed after an adopt; this fact stays. ux_hosted_board_tickets_external.
const ADOPTED = `EXISTS (SELECT 1 FROM hosted_board_tickets a WHERE a.project=?1 AND a.source='hosted' AND a.external_id IS NOT NULL)`;
export const ADOPTED_SQL = `SELECT ${ADOPTED} AS adopted`;
// Takes the lease (?3 the source, ?4 the lease id, ?5 its end, ?6 now) while no
// other tick holds it. A first begin also needs a project with no ticket of its
// own. The switch is read again here, so a begin that crosses an adopt fails.
// An adopted project never gets a lease again, whatever its switch says.
export const LEASE_CLAIM_SQL = `UPDATE hosted_board_boards SET mirror_source=?3, mirror_lease_id=?4, mirror_lease_until=?5
  WHERE project=?1 AND id=?2 AND archived_at IS NULL
  AND (mirror_lease_id IS NULL OR mirror_lease_until <= ?6)
  AND (mirror_source=?3 OR (mirror_source IS NULL
    AND NOT EXISTS (SELECT 1 FROM hosted_board_tickets k WHERE k.project=?1 AND k.source='hosted')))
  AND NOT ${ADOPTED}
  AND EXISTS (SELECT 1 FROM settings s WHERE s.key='tracker_mirror.' || ?1 AND TRIM(s.value)='1')`;
export const LEASE_EXTEND_SQL = `UPDATE hosted_board_boards SET mirror_lease_until=?5
  WHERE project=?1 AND id=?2 AND mirror_lease_id=?3 AND mirror_lease_until > ?4`;
// Ends the tick that holds lease ?3, also when its time is over but no other
// tick took it: its result is still the last one. ?5 1 when the tick was good.
export const LEASE_END_SQL = `UPDATE hosted_board_boards SET mirror_lease_id=NULL, mirror_lease_until=NULL,
  mirror_watermark=COALESCE(?6, mirror_watermark), mirror_ok_at=CASE WHEN ?5=1 THEN ?4 ELSE mirror_ok_at END,
  mirror_error=?7, mirror_fail_count=CASE WHEN ?5=1 THEN 0 ELSE mirror_fail_count+1 END
  WHERE project=?1 AND id=?2 AND mirror_lease_id=?3`;

// One ticket, ?5 its source and ?6 its external id. The number (?9) of a key
// with another prefix is NULL here and goes below every number so far, so it
// never moves the MAX(number)+1 of a create.
export const TICKET_INSERT_SQL = `INSERT INTO hosted_board_tickets (id, project, board_id, number, key, title, description, status,
    external_status, waiting_on, triage_verdict, labels, external_url, source, external_id, last_activity_at, created_at, updated_at)
  SELECT ?7, ?1, ?2, COALESCE(?9, MIN(0, (${MIN_NUMBER_SQL})) - 1), ?8, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?5, ?6,
    COALESCE(?18, ?4), ?19, COALESCE(?18, ?4)
  WHERE ${LIVE}
  ON CONFLICT(project, source, external_id) WHERE external_id IS NOT NULL DO NOTHING`;
export const TICKET_UPDATE_SQL = `UPDATE hosted_board_tickets SET title=?7, description=?8, status=?9, external_status=?10,
    turn_changed_at=CASE WHEN waiting_on IS NOT ?11 THEN ?4 ELSE turn_changed_at END, waiting_on=?11, triage_verdict=?12,
    labels=?13, external_url=?14, updated_at=COALESCE(?15, updated_at), last_activity_at=COALESCE(?15, last_activity_at)
  WHERE project=?1 AND source=?5 AND external_id=?6 AND external_id IS NOT NULL
  AND (title IS NOT ?7 OR description IS NOT ?8 OR status IS NOT ?9 OR external_status IS NOT ?10 OR waiting_on IS NOT ?11
    OR triage_verdict IS NOT ?12 OR labels IS NOT ?13 OR external_url IS NOT ?14 OR updated_at IS NOT COALESCE(?15, updated_at))
  AND ${LIVE}`;
const TICKET_ID = `(SELECT k.id FROM hosted_board_tickets k WHERE k.project=?1 AND k.source=?5 AND k.external_id=?6 AND k.external_id IS NOT NULL)`;
// The comments of one page, ?7 a JSON array of {n: new row id, x: external id,
// a: author, b: body, i: internal 0|1, c: created}.
export const COMMENTS_INSERT_SQL = `INSERT INTO hosted_board_comments (id, project, ticket_id, author_kind, author_id, author_name,
    body, is_internal, created_at, source, external_id)
  SELECT json_extract(j.value,'$.n'), ?1, ${TICKET_ID}, 'person', COALESCE(json_extract(j.value,'$.a'), 'unknown'),
    json_extract(j.value,'$.a'), json_extract(j.value,'$.b'), json_extract(j.value,'$.i'), json_extract(j.value,'$.c'), ?5,
    json_extract(j.value,'$.x')
  FROM json_each(?7) j WHERE ${LIVE}
  ON CONFLICT(project, source, external_id) WHERE external_id IS NOT NULL DO NOTHING`;
// ?6 the same page. The external id names one comment of the source.
export const COMMENTS_UPDATE_SQL = `UPDATE hosted_board_comments SET body=json_extract(j.value,'$.b'),
    author_id=COALESCE(json_extract(j.value,'$.a'), 'unknown'), author_name=json_extract(j.value,'$.a'),
    is_internal=json_extract(j.value,'$.i')
  FROM json_each(?6) j
  WHERE hosted_board_comments.project=?1 AND hosted_board_comments.source=?5
  AND hosted_board_comments.external_id=json_extract(j.value,'$.x') AND hosted_board_comments.external_id IS NOT NULL
  AND (hosted_board_comments.body IS NOT json_extract(j.value,'$.b') OR hosted_board_comments.author_name IS NOT json_extract(j.value,'$.a')
    OR hosted_board_comments.is_internal IS NOT json_extract(j.value,'$.i'))
  AND ${LIVE}`;
// ?7 1 when more pages of this thread follow. The read time stays NULL until
// the last page, so a tick that dies in between reads the ticket again.
export const TICKET_READ_SQL = `UPDATE hosted_board_tickets SET external_read_at=CASE WHEN ?7=1 THEN NULL ELSE ?4 END,
    comment_count=(SELECT COUNT(*) FROM hosted_board_comments c WHERE c.project=?1 AND c.ticket_id=hosted_board_tickets.id AND c.archived_at IS NULL)
  WHERE project=?1 AND source=?5 AND external_id=?6 AND external_id IS NOT NULL AND ${LIVE}`;

// ── the state of a recorded write ───────────────────────────────────────────
// The states a write may leave for each new state. None goes back to pending,
// so one row is at most one call to the tracker.
export const WRITE_FROM = Object.freeze({
  sending: Object.freeze(["pending"]),
  sent: Object.freeze(["sending"]),
  done: Object.freeze(["sending", "sent"]),
  failed: Object.freeze(["sending"]),
});
export const WRITE_STEP_SQL = `UPDATE hosted_board_tracker_writes SET status=?6, error=?7,
    claimed_at=CASE WHEN ?6='sending' THEN ?4 ELSE claimed_at END,
    finished_at=CASE WHEN ?6 IN ('done','failed') THEN ?4 ELSE finished_at END
  WHERE id=?5 AND project=?1 AND status IN (SELECT value FROM json_each(?8)) AND ${LIVE}`;
export const WRITE_STATUS_SQL = "SELECT status FROM hosted_board_tracker_writes WHERE id=?1 AND project=?2";

// ── a write on a mirrored ticket ────────────────────────────────────────────
// The tracker owns a mirrored ticket. A write is one row for the lane, or it
// is refused with a reason.
//
// The source column is read from the ticket inside the batch: a ticket that was
// adopted since the request read it gives NULL there, and NOT NULL fails the
// batch (writeRaced).
const WRITE_INSERT_SQL = `INSERT INTO hosted_board_tracker_writes (id, project, ticket_id, source, external_id, verb, payload,
    actor_id, actor_name, status, created_at)
  VALUES (?1, ?2, ?3, (SELECT source FROM hosted_board_tickets WHERE id=?3 AND project=?2 AND source=?4), ?5, ?6, ?7, ?8, ?9, 'pending', ?10)`;
export const WAKE_KIND = "board-intake";
// The write id is the wake key, so two writes in one minute are two wakes. A
// project with no registry row rings none; the lane's poll sends its writes.
const WAKE_SQL = `INSERT INTO wakes (repo, kind, key, event, minute, at)
  SELECT repo, '${WAKE_KIND}', ?2, 'hosted-board.write', ?3, ?4 FROM projects WHERE project=?1
  ON CONFLICT(repo, kind, key, minute) DO NOTHING`;

export const mirroredReason = (row, why) => `${row.key} is mirrored from ${row.source}. ${why}`;

// Whether the mirror sends writes of `row` now, and whether its turn field is
// set. One batch of two reads.
export async function mirrorOfTicket(env, project, row) {
  const turnKey = MIRROR_SOURCES.get(row.source)?.turnKey?.(project) ?? null;
  const [b, s] = await env.DB.batch([
    env.DB.prepare(BOARD_SQL).bind(project, row.board_id),
    env.DB.prepare(SETTINGS_SQL).bind(JSON.stringify([mirrorKey(project), ...(turnKey ? [turnKey] : [])])),
  ]);
  const board = (b.results || [])[0];
  const by = new Map((s.results || []).map((r) => [r.key, String(r.value ?? "").trim()]));
  return {
    on: !!board && board.mirror_source === row.source && mirrorState(by.get(mirrorKey(project))) === "on",
    turnKey,
    turnField: (by.get(turnKey) || "") !== "",
  };
}

// The decision for one checked body: { refuse: why }, { same: true } when there
// is nothing to change, or { payload } to record.
export function mirrorDecision(row, verb, body, mirror) {
  if (!mirror.on) return { refuse: `The mirror from ${row.source} is not on for this project, so the write cannot be sent.` };
  const { moves } = MIRROR_SOURCES.get(row.source);
  if (verb === "comment") {
    if (body.isInternal === true) return { refuse: `A comment sent to ${row.source} is public there, so an internal comment is not sent.` };
    return { payload: { body: body.body } };
  }
  if (verb === "move") {
    if (body.toStatus === row.status) return { same: true };
    if (moves && !moves.has(body.toStatus)) return { refuse: `A ticket there can only move to ${[...moves].join(" or ")}.` };
    return { payload: { from: row.status, to: body.toStatus } };
  }
  if (verb === "turn" && mirror.turnKey) {
    if (!mirror.turnField) return { refuse: `The project has no waiting_on_field setting, so the turn cannot be set in ${row.source}.` };
    return { payload: { from: row.waiting_on, to: body.to } };
  }
  return { refuse: verb === "turn" ? `The turn of a ticket cannot be set in ${row.source}.` : `Assign it in ${row.source}.` };
}

// The batch of a recorded write, without its idem row: the write, its event
// (never the text of a comment) and the wake of the lane.
export function writeStmts(env, { project, row, verb, payload, actor, id, t }) {
  return [
    env.DB.prepare(WRITE_INSERT_SQL).bind(id, project, row.id, row.source, row.external_id, verb, JSON.stringify(payload),
      actor.actorId, actor.actorName, t),
    env.DB.prepare(EVENT_INSERT_SQL).bind(project, row.id, "write_requested", actor.actorId, JSON.stringify({ writeId: id, verb }), t),
    env.DB.prepare(WAKE_SQL).bind(project, id, t.slice(0, 16), t),
  ];
}

// Why a write batch failed: "pending" (an open move or turn on this ticket,
// ux_hosted_board_tracker_writes_one), "changed" (the ticket is not mirrored
// from that source any more), or null.
export function writeRaced(e) {
  const m = String(e && e.message);
  if (/UNIQUE constraint failed: hosted_board_tracker_writes\.ticket_id/.test(m)) return "pending";
  if (/NOT NULL constraint failed: hosted_board_tracker_writes\.source/.test(m)) return "changed";
  return null;
}

// ── adopt ───────────────────────────────────────────────────────────────────
// The board becomes the owner of a mirrored project, one way. One batch: the
// claim of the board row, the tickets, the event, then the switch.
//
// ?1 project, ?2 board id, ?3 the mirror's source, ?4 now. Each statement
// repeats this WHERE, so a tick, a recorded write or a twin that landed since
// the check makes all four change nothing. No statement changes the answer for
// the next one: that is why the switch is the last.
const ADOPTABLE = `EXISTS (SELECT 1 FROM hosted_board_boards b WHERE b.project=?1 AND b.id=?2 AND b.mirror_source=?3
    AND b.mirror_watermark IS NOT NULL AND (b.mirror_lease_id IS NULL OR b.mirror_lease_until <= ?4))
  AND NOT EXISTS (SELECT 1 FROM hosted_board_tracker_writes w WHERE w.project=?1 AND w.status IN ('pending','sending','sent'))
  AND NOT EXISTS (SELECT 1 FROM settings s WHERE s.key='tracker_mirror.' || ?1 AND TRIM(s.value)='adopted')`;
// Takes the lease from a dead tick, so its late steps are lease_lost.
export const ADOPT_CLAIM_SQL = `UPDATE hosted_board_boards SET mirror_lease_id=NULL, mirror_lease_until=NULL
  WHERE project=?1 AND id=?2 AND ${ADOPTABLE}`;
// external_id and external_url stay. ux_hosted_board_tickets_external.
export const ADOPT_TICKETS_SQL = `UPDATE hosted_board_tickets SET source='hosted'
  WHERE project=?1 AND source=?3 AND external_id IS NOT NULL AND ${ADOPTABLE}`;
export const ADOPT_EVENT_SQL = `INSERT INTO hosted_board_events (project, ticket_id, kind, actor, payload, at)
  SELECT ?1, '', 'adopted', ?5, json_object('source', ?3), ?4 WHERE ${ADOPTABLE}`;
export const ADOPT_SWITCH_SQL = `INSERT INTO settings (key, value, note, actor, updated_at)
  SELECT 'tracker_mirror.' || ?1, 'adopted', 'BH-8922: adopted, one way: the board owns the tickets', ?5, ?4 WHERE ${ADOPTABLE}
  ON CONFLICT(key) DO UPDATE SET value=excluded.value, note=excluded.note, actor=excluded.actor, updated_at=excluded.updated_at`;
// A live lane token of the project. ux_hosted_board_tokens_id.
export const LANE_TOKEN_SQL = "SELECT 1 AS ok FROM hosted_board_tokens WHERE project=?1 AND role='system' AND revoked_at IS NULL LIMIT 1";
const REGISTRY_PREFIX_SQL = "SELECT board_api_prefix FROM projects WHERE project=?1";
const ADOPT_ENABLED = "hosted_board.adopt_enabled"; // settings row; no row, or not "1", is off

// What an adopt decides on. One batch of five reads.
export async function adoptState(env, project) {
  const adapterKey = `tracker_adapter.${project}`;
  const [b, s, w, p, k] = await env.DB.batch([
    env.DB.prepare(MIRROR_BOARD_SQL).bind(project, MIRROR_BOARD),
    env.DB.prepare(SETTINGS_SQL).bind(JSON.stringify([mirrorKey(project), ADOPT_ENABLED, adapterKey])),
    env.DB.prepare(OPEN_WRITES_COUNT_SQL).bind(project),
    env.DB.prepare(REGISTRY_PREFIX_SQL).bind(project),
    env.DB.prepare(LANE_TOKEN_SQL).bind(project),
  ]);
  const by = new Map((s.results || []).map((r) => [r.key, String(r.value ?? "")]));
  return {
    board: (b.results || [])[0] || null,
    enabled: (by.get(ADOPT_ENABLED) || "").trim() === "1",
    mirror: mirrorState(by.get(mirrorKey(project))),
    openWrites: Number(w.results[0].n),
    adapter: by.get(adapterKey) ?? null,
    prefix: (p.results || [])[0]?.board_api_prefix ?? null,
    laneToken: (k.results || []).length > 0,
  };
}

// The rows of docs/HOSTED-BOARD.md "Connect a project" that are not set. The
// worker cannot read a box's env file, so the token row is "set" when the
// project has a live lane token.
export function adoptRemaining(project, s) {
  const prefix = `/api/hosted-board/${project}`;
  const env = project.toUpperCase().replaceAll("-", "_");
  return [
    s.adapter !== "board" && { where: "settings", row: `tracker_adapter.${project}`, value: "board" },
    s.prefix !== prefix && { where: "project registry", row: "board_api_prefix", value: prefix },
    !s.laneToken && {
      where: `env/${project}.env`, row: `${env}_API_BASE and ${env}_INTERNAL_API_TOKEN`,
      value: `bin/jobs-client.sh hosted-board-token issue ${project} ${s.board.key_prefix}`,
    },
  ].filter(Boolean);
}
