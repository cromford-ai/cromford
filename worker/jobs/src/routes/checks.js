// checks routes — one ad-hoc command run once on a pool box (BH-8961). The MCP
// tools run_check and check_result reach the first two through the console's
// /api/coord proxy; the box lane bin/run-check.sh claims, beats and answers
// with the rest. Contract and knobs: docs/notes/2026-11-02-BH-8961-run-check.md.
//
// POST /api/checks {project, ref, command, cpus?, timeout_s?, actor}
//   Validates every field (a 400 writes nothing), then ONE batch: an INSERT
//   that does nothing on the (project, ref, sha256(command)) key, and the read
//   of the row under that key. 201 {check_id, status:"queued", deduped:false}
//   for a new row, 200 {check_id, status, deduped:true} for an existing one.
//   cpus and timeout_s of a resend do not change the stored row: first wins.
// GET /api/checks/:id
//   {check_id, project, ref, sha, status, rc, started_at, finished_at, box,
//   log_tail, artifact, detail, attempts}. artifact is the fetch_artifact
//   triple {project, build_id:"CHECK-<id>", name} once the box posted one.
//   A queued row with no detail says "waiting for a free box".
// POST /api/checks/claim {claimer, box, projects:[1..50]}
//   ONE batch sweeps the running rows whose lease_until passed: attempts+1,
//   back to queued while attempts+1 < checks.max_attempts, else failed with
//   rc NULL and detail "lost ...". Then ONE compare-and-swap takes the oldest
//   queued row of the listed projects and leases it for checks.lease_s.
//   200 {check: row | null, limits: {log_tail_lines, log_tail_max_bytes}}.
// POST /api/checks/:id/heartbeat {claimer}
//   lease_until = t + checks.lease_s, only while running and claimed by
//   claimer. Else 409 {error:"lost"} (404 for an unknown id).
// POST /api/checks/:id/requeue {claimer, detail}
//   running -> queued with that detail, only for the claimer (a budget
//   refusal, a lost box lease). attempts does not move. Else 409.
// POST /api/checks/:id/result {claimer, status, rc, sha, log_tail, artifact, detail}
//   Only the claimer, only while running: else 409 not_claimed_by_you (404
//   for an unknown id). The tail is capped here too.
//
// The clock is the worker's `t`; a box never sends a time.
import { d1Guarded, json } from "../lib/http.js";
import { laneName } from "../lib/core.js";

// The settings rows and their documented code fallbacks (schema fragment
// schema.d/202612151005-bh-8961-checks.sql seeds each row).
export const KNOBS = {
  leaseS: { key: "checks.lease_s", def: 300, min: 60, max: 1800 },
  maxAttempts: { key: "checks.max_attempts", def: 2, min: 1, max: 5 },
  cpusDefault: { key: "checks.cpus_default", def: 4, min: 1, max: 64 },
  cpusMax: { key: "checks.cpus_max", def: 8, min: 1, max: 64 },
  timeoutDefault: { key: "checks.timeout_default_s", def: 1500, min: 1, max: 86400 },
  timeoutMin: { key: "checks.timeout_min_s", def: 60, min: 1, max: 86400 },
  timeoutMax: { key: "checks.timeout_max_s", def: 3600, min: 1, max: 86400 },
  tailLines: { key: "checks.log_tail_lines", def: 80, min: 1, max: 1000 },
  tailBytes: { key: "checks.log_tail_max_bytes", def: 16000, min: 100, max: 1000000 },
};
const KNOB_KEYS = Object.values(KNOBS).map((k) => k.key);
const KNOBS_SQL = `SELECT key, value FROM settings WHERE key IN (${KNOB_KEYS.map((_, i) => `?${i + 1}`).join(",")})`;
// Field bounds that are the request contract the ticket fixes, not tuning:
// the MCP schema holds the same numbers (mcp/tools/checks.mjs).
const REF_MAX = 200;
const COMMAND_MAX = 2000;
const DETAIL_MAX = 500;
const PROJECTS_MAX = 50;
const QUEUED_DETAIL = "waiting for a free box";

// Exported so test/checks-explain.bh-8961.test.js explains the exact statements.
// ?1 project ?2 ref ?3 cmd_sha ?4 command ?5 cpus ?6 timeout_s ?7 actor ?8 t
export const UPSERT_SQL = `INSERT INTO checks (project, ref, cmd_sha, command, cpus, timeout_s, status, attempts, requested_by, created_at)
 VALUES (?1, ?2, ?3, ?4, ?5, ?6, 'queued', 0, ?7, ?8)
 ON CONFLICT(project, ref, cmd_sha) DO NOTHING`;
export const KEY_READ_SQL = "SELECT id, status FROM checks WHERE project=?1 AND ref=?2 AND cmd_sha=?3";
export const GET_SQL = "SELECT * FROM checks WHERE id=?1";
// ?1 t ?2 max_attempts. Disjoint on attempts, so the order does not matter.
// Running rows are at most one per box (bin/run-check.sh holds the box's
// project lease), so the sweep is bounded by the fleet size.
export const SWEEP_REQUEUE_SQL = `UPDATE checks SET status='queued', attempts=attempts+1, claimed_by=NULL, started_at=NULL, lease_until=NULL,
   detail='lost: lease expired on ' || COALESCE(box, '?'), box=NULL
 WHERE status='running' AND lease_until < ?1 AND attempts + 1 < ?2`;
export const SWEEP_FAIL_SQL = `UPDATE checks SET status='failed', attempts=attempts+1, rc=NULL, finished_at=?1, lease_until=NULL,
   detail='lost: lease expired on ' || COALESCE(box, '?') || ', no attempts left'
 WHERE status='running' AND lease_until < ?1 AND attempts + 1 >= ?2`;
// ?1 claimer ?2 box ?3 t ?4 lease_s ?5 JSON project list. The CAS: the row
// must still be queued when the UPDATE runs, so two claims of one row give
// one winner (meta.changes / RETURNING). MIN(id) over ix_checks_claim is the
// oldest queued row of the listed projects with no sort.
export const CLAIM_SQL = `UPDATE checks SET status='running', claimed_by=?1, box=?2, started_at=?3, finished_at=NULL, rc=NULL, detail=NULL,
   lease_until=strftime('%Y-%m-%dT%H:%M:%SZ', ?3, '+' || ?4 || ' seconds')
 WHERE id=(SELECT MIN(id) FROM checks WHERE status='queued' AND project IN (SELECT value FROM json_each(?5)))
   AND status='queued'
 RETURNING id, project, ref, command, cpus, timeout_s, attempts, started_at, lease_until`;
// ?1 t ?2 lease_s ?3 id ?4 claimer
export const HEARTBEAT_SQL = `UPDATE checks SET lease_until=strftime('%Y-%m-%dT%H:%M:%SZ', ?1, '+' || ?2 || ' seconds')
 WHERE id=?3 AND status='running' AND claimed_by=?4
 RETURNING lease_until`;
// ?1 detail ?2 id ?3 claimer
export const REQUEUE_SQL = `UPDATE checks SET status='queued', detail=?1, claimed_by=NULL, box=NULL, started_at=NULL, lease_until=NULL
 WHERE id=?2 AND status='running' AND claimed_by=?3`;
// ?1 status ?2 rc ?3 sha ?4 log_tail ?5 artifact ?6 detail ?7 t ?8 id ?9 claimer
export const RESULT_SQL = `UPDATE checks SET status=?1, rc=?2, sha=?3, log_tail=?4, artifact=?5, detail=?6, finished_at=?7, lease_until=NULL
 WHERE id=?8 AND status='running' AND claimed_by=?9`;
const EXISTS_SQL = "SELECT id FROM checks WHERE id=?1";

const changes = (r) => Number((r && r.meta && r.meta.changes) || 0);
const isObj = (v) => v && typeof v === "object" && !Array.isArray(v);

// A settings integer in [min, max], else the fallback. Same rule as
// routes/project-leases.js.
function knob(byKey, { key, def, min, max }) {
  const v = byKey.get(key);
  const s = v === undefined || v === null ? "" : String(v).trim();
  const n = /^\d+$/.test(s) ? Number(s) : NaN;
  return n >= min && n <= max ? n : def;
}
const byKeyOf = (rows) => new Map((rows || []).map((r) => [r.key, r.value]));
const knobsStmt = (env) => env.DB.prepare(KNOBS_SQL).bind(...KNOB_KEYS);
async function knobs(env) {
  return byKeyOf((await knobsStmt(env).all()).results);
}

// A git ref that reaches `git fetch origin -- <ref>` as one argument: no
// leading dash, no `..`, no space or shell metacharacter.
export function validRef(v) {
  return typeof v === "string" && v.length >= 1 && v.length <= REF_MAX
    && /^[A-Za-z0-9._/-]+$/.test(v) && !v.includes("..") && !v.startsWith("-");
}
export function validCommand(v) {
  return typeof v === "string" && v.length >= 1 && v.length <= COMMAND_MAX && v.trim() !== "" && !/[\r\n\0]/.test(v);
}
// An integer field: absent -> the default, a non-integer -> null (a 400).
function intField(v, def) {
  if (v === undefined || v === null) return def;
  return typeof v === "number" && Number.isInteger(v) ? v : null;
}

async function sha256Hex(s) {
  const buf = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s));
  return [...new Uint8Array(buf)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

// The last `lines` lines of `s`, then the last `bytes` UTF-8 bytes, never a
// split character.
export function capTail(s, lines, bytes) {
  const out = String(s).split("\n").slice(-lines).join("\n");
  const enc = new TextEncoder().encode(out);
  if (enc.length <= bytes) return out;
  let start = enc.length - bytes;
  while (start < enc.length && (enc[start] & 0xc0) === 0x80) start++;
  return new TextDecoder().decode(enc.slice(start));
}

function shape(r) {
  return {
    check_id: Number(r.id), project: r.project, ref: r.ref, sha: r.sha ?? null, status: r.status,
    rc: r.rc === null || r.rc === undefined ? null : Number(r.rc),
    started_at: r.started_at ?? null, finished_at: r.finished_at ?? null, box: r.box ?? null,
    log_tail: r.log_tail ?? null,
    artifact: r.artifact ? { project: r.project, build_id: `CHECK-${r.id}`, name: r.artifact } : null,
    detail: r.detail ?? (r.status === "queued" ? QUEUED_DETAIL : null),
    attempts: Number(r.attempts),
  };
}

const bad = (error) => json(400, { error });
const claimerOf = (b) => laneName(b.claimer);

async function enqueue({ env, t, body }) {
  const b = isObj(body) ? body : {};
  const project = laneName(b.project);
  if (!project || project !== b.project) return bad("project is required and must match [A-Za-z0-9._-]{1,64}");
  if (!validRef(b.ref)) return bad("ref must be 1..200 chars of [A-Za-z0-9._/-], with no '..' and no leading '-'");
  if (!validCommand(b.command)) return bad("command must be one line of 1..2000 chars");
  const [k, p] = await env.DB.batch([
    knobsStmt(env),
    env.DB.prepare("SELECT project FROM projects WHERE project=?1").bind(project),
  ]);
  if (!((p && p.results) || []).length) return bad(`unknown_project: ${project}`);
  const byKey = byKeyOf(k && k.results);
  const cpusMax = knob(byKey, KNOBS.cpusMax);
  const cpus = intField(b.cpus, Math.min(knob(byKey, KNOBS.cpusDefault), cpusMax));
  if (cpus === null || cpus < 1 || cpus > cpusMax) return bad(`cpus must be an integer in [1, ${cpusMax}]`);
  const tMin = knob(byKey, KNOBS.timeoutMin), tMax = knob(byKey, KNOBS.timeoutMax);
  const timeout = intField(b.timeout_s, knob(byKey, KNOBS.timeoutDefault));
  if (timeout === null || timeout < tMin || timeout > tMax) return bad(`timeout_s must be an integer in [${tMin}, ${tMax}]`);
  const actor = typeof b.actor === "string" && b.actor.trim() ? b.actor.slice(0, 128) : null;
  const sha = await sha256Hex(b.command);
  const [ins, rd] = await env.DB.batch([
    env.DB.prepare(UPSERT_SQL).bind(project, b.ref, sha, b.command, cpus, timeout, actor, t),
    env.DB.prepare(KEY_READ_SQL).bind(project, b.ref, sha),
  ]);
  const row = ((rd && rd.results) || [])[0];
  if (!row) return json(500, { error: "check row missing after insert" });
  const fresh = changes(ins) === 1;
  return json(fresh ? 201 : 200, { check_id: Number(row.id), status: row.status, deduped: !fresh });
}

async function claim({ env, t, body }) {
  const b = isObj(body) ? body : {};
  const claimer = claimerOf(b);
  const box = laneName(b.box);
  if (!claimer || !box) return bad("claimer and box are required and must match [A-Za-z0-9._-]{1,64}");
  const list = Array.isArray(b.projects) ? b.projects : null;
  if (!list || list.length < 1 || list.length > PROJECTS_MAX || list.some((x) => typeof x !== "string" || laneName(x) !== x)) {
    return bad(`projects must be a list of 1..${PROJECTS_MAX} names matching [A-Za-z0-9._-]{1,64}`);
  }
  const byKey = await knobs(env);
  const max = knob(byKey, KNOBS.maxAttempts);
  await env.DB.batch([
    env.DB.prepare(SWEEP_FAIL_SQL).bind(t, max),
    env.DB.prepare(SWEEP_REQUEUE_SQL).bind(t, max),
  ]);
  const row = await env.DB.prepare(CLAIM_SQL).bind(claimer, box, t, knob(byKey, KNOBS.leaseS), JSON.stringify(list)).first();
  // The tail limits ride on the answer, so the box cuts its tail by the same
  // rows the result route caps it by.
  const limits = { log_tail_lines: knob(byKey, KNOBS.tailLines), log_tail_max_bytes: knob(byKey, KNOBS.tailBytes) };
  return json(200, { check: row ? { ...row, id: Number(row.id) } : null, limits, as_of: t });
}

// 404 for an unknown id, else the 409 the caller names.
async function notYours(env, id, error) {
  const row = await env.DB.prepare(EXISTS_SQL).bind(id).first();
  return row ? json(409, { error, check_id: id }) : json(404, { error: "no_such_check", check_id: id });
}

async function heartbeat({ env, t, body, m }) {
  const id = Number(m[1]);
  const claimer = claimerOf(isObj(body) ? body : {});
  if (!claimer) return bad("claimer is required");
  const byKey = await knobs(env);
  const row = await env.DB.prepare(HEARTBEAT_SQL).bind(t, knob(byKey, KNOBS.leaseS), id, claimer).first();
  return row ? json(200, { check_id: id, lease_until: row.lease_until, as_of: t }) : notYours(env, id, "lost");
}

async function requeue({ env, t, body, m }) {
  const id = Number(m[1]);
  const b = isObj(body) ? body : {};
  const claimer = claimerOf(b);
  if (!claimer) return bad("claimer is required");
  if (!(typeof b.detail === "string" && b.detail.trim() && b.detail.length <= DETAIL_MAX)) {
    return bad(`detail must be a string of 1..${DETAIL_MAX} chars`);
  }
  const r = await env.DB.prepare(REQUEUE_SQL).bind(b.detail, id, claimer).run();
  return changes(r) === 1 ? json(200, { check_id: id, status: "queued", as_of: t }) : notYours(env, id, "not_claimed_by_you");
}

async function result({ env, t, body, m }) {
  const id = Number(m[1]);
  const b = isObj(body) ? body : {};
  const claimer = claimerOf(b);
  if (!claimer) return bad("claimer is required");
  if (!["ok", "failed", "timeout"].includes(b.status)) return bad("status must be ok, failed or timeout");
  if (!(b.rc === null || b.rc === undefined || (typeof b.rc === "number" && Number.isInteger(b.rc)))) return bad("rc must be an integer or null");
  const sha = b.sha === undefined || b.sha === null || b.sha === "" ? null : b.sha;
  if (sha !== null && !(typeof sha === "string" && /^[0-9a-f]{7,64}$/.test(sha))) return bad("sha must be 7..64 hex chars");
  const artifact = b.artifact === undefined || b.artifact === null || b.artifact === "" ? null : b.artifact;
  if (artifact !== null && !(typeof artifact === "string" && /^[a-z_]{1,32}$/.test(artifact))) return bad("artifact must be an artifact name");
  if (!(b.detail === undefined || b.detail === null || (typeof b.detail === "string" && b.detail.length <= DETAIL_MAX))) {
    return bad(`detail must be a string of at most ${DETAIL_MAX} chars`);
  }
  if (!(b.log_tail === undefined || b.log_tail === null || typeof b.log_tail === "string")) return bad("log_tail must be a string");
  const byKey = await knobs(env);
  const tail = b.log_tail ? capTail(b.log_tail, knob(byKey, KNOBS.tailLines), knob(byKey, KNOBS.tailBytes)) : null;
  const rc = b.rc === undefined ? null : b.rc;
  const r = await env.DB.prepare(RESULT_SQL).bind(b.status, rc, sha, tail, artifact, b.detail || null, t, id, claimer).run();
  if (changes(r) === 1) return json(200, { check_id: id, status: b.status, as_of: t });
  return notYours(env, id, "not_claimed_by_you");
}

export const routes = [
  ["POST", "/api/checks", (c) => d1Guarded("checks", () => enqueue(c))],
  [
    "GET", /^\/api\/checks\/(\d+)$/,
    ({ env, m }) => d1Guarded("checks", async () => {
      const r = await env.DB.prepare(GET_SQL).bind(Number(m[1])).first();
      return r ? json(200, shape(r)) : json(404, { error: "no_such_check", check_id: Number(m[1]) });
    }),
  ],
  ["POST", "/api/checks/claim", (c) => d1Guarded("checks", () => claim(c))],
  ["POST", /^\/api\/checks\/(\d+)\/heartbeat$/, (c) => d1Guarded("checks", () => heartbeat(c))],
  ["POST", /^\/api\/checks\/(\d+)\/requeue$/, (c) => d1Guarded("checks", () => requeue(c))],
  ["POST", /^\/api\/checks\/(\d+)\/result$/, (c) => d1Guarded("checks", () => result(c))],
];
