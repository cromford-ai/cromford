// roadmap-waves routes — BH-7243.3 (BH-7266): flesh out a roadmap wave. A
// person ticks 1..roadmap.wave_max_ideas ideas on the roadmap board, this
// family stores one `requested` wave, and the hub lane bin/roadmap-shape.sh
// claims it, makes at most ONE model call and posts the draft back. Tables:
// schema.d/202610182038-bh-7243-roadmap-ideas.sql (roadmap_waves,
// roadmap_ideas, roadmap_decisions); knobs:
// schema.d/202612110558-bh-7243-roadmap-waves.sql. Route list:
// test/route-table.d/bh-7243-roadmap-waves.txt. The console writes the start
// only (console-ui/functions/_lib/coord-writes.d/7243-roadmap-waves.js);
// claim, release and result are lane-only, so the proxy answers 405.
//
// THE STATUS FLOW. requested -claim-> shaping -result-> draft | empty | failed.
// shaping -release-> requested (the lane spent nothing). A shaping wave whose
// updated_at is older than roadmap.wave_shape_stale_min is claimable again.
// draft onward belongs to roadmap-wave-file.js. Every move is a CAS on status.
//
// THE FINGERPRINT. input_fp is the sha256 hex of the sorted "<id>:<version>\n"
// lines (X) while the wave is requested or shaping, and "X:<spec_fp>" after a
// result. When another row of the project already holds that value, the
// result stores "X:<spec_fp>:<wave id>" (the unique index allows one).
//
// POST /api/roadmap/waves {project, idea_ids, actor}
//   400 on a bad project; idea_ids not 1..max distinct ids (the answer carries
//   max_ideas); an id that is not an idea of THIS project; a discarded idea.
//   A row of this project at X (or X:...) in any status but rejected or
//   failed answers 200 {wave, reused:true}. Else one requested row:
//   201 {wave, reused:false}.
// POST /api/roadmap/waves/claim {box}
//   200 {wave:null} when nothing is claimable or another box won the CAS.
//   Else 200 {wave:{id, project, input_fp, idea_ids, claimed_at}, ideas,
//   decisions, decisions_max_updated_at, decisions_truncated, repo}. repo is
//   null when the project has no projects row.
// POST /api/roadmap/waves/release {id, box}
//   shaping, held by this box -> requested. 200 {released:1}; 404; 409 {wave}.
// POST /api/roadmap/waves/result {id, box, status, draft?, model?, cost_usd?, spec_fp, error?}
//   status draft | empty | failed, written only from shaping and only by the
//   box that holds the claim. 200 {wave}; 404; 409 {error, wave} (nothing is
//   overwritten). cost_usd absent or null is unknown and stored NULL.
// GET /api/roadmap/waves?project=&input_fp=&limit=
//   With input_fp (<64 hex> or <64 hex>:<64 hex>): up to roadmap.wave_fp_limit
//   rows at that value or under it (value:...), newest first, draft included.
//   Else the newest `limit` rows (0..50, default roadmap.wave_list_limit)
//   without the draft, with slice_count. Both carry max_ideas; limit=0 reads
//   no table.
// GET /api/roadmap/waves/:id?project=
//   200 {wave, ideas:[{id, title, lane}], poll:{ms, max}}; 404 when no wave
//   has this id in this project.
import { d1Guarded, json } from "../lib/http.js";
import { laneName } from "../lib/core.js";
import { settingsRows } from "../lib/settings-cache.js";
import { intSetting } from "./retention.js";
import { ensureRoadmapTables } from "./roadmap-ideas.js";

export const RESULT_STATUSES = ["draft", "empty", "failed"];
const ID_RE = /^[A-Za-z0-9._:-]{1,80}$/;
const BOX_RE = /^[A-Za-z0-9._-]{1,64}$/;
const HEX64 = /^[0-9a-f]{64}$/;
const FP_RE = /^[0-9a-f]{64}(:[0-9a-f]{64})?$/;
const ACTOR_MAX = 120;
const MODEL_MAX = 120;
const ERROR_MAX = 500;
// The settings rows of this family (schema.d/202612110558-bh-7243-roadmap-waves.sql).
// Each fallback below is used only when its row is absent or out of range.
const MAX_IDEAS = ["roadmap.wave_max_ideas", 8, 1, 50];
const STALE_MIN = ["roadmap.wave_shape_stale_min", 60, 1, 1440];
// A stale window under 30 minutes is raised to 30: the lane's call timeout is
// at most 1500 s (ROADMAP_SHAPE_TIMEOUT_S), so a live call is never re-claimed.
const STALE_FLOOR_MIN = 30;
const DECISIONS_MAX = ["roadmap.wave_decisions_max", 100, 1, 500];
const LIST_LIMIT = ["roadmap.wave_list_limit", 20, 1, 50];
const FP_LIMIT = ["roadmap.wave_fp_limit", 5, 1, 50];
const POLL_S = ["roadmap.wave_view_poll_s", 10, 5, 300];
const POLL_MAX = ["roadmap.wave_view_poll_max", 120, 1, 1000];
// ?limit= on the list: 0..the wave_list_limit row's own ceiling.
const LIST_CEIL = LIST_LIMIT[3];
const knob = (byKey, [key, def, min, max]) => intSetting(byKey, key, def, min, max);

// The draft format limits. These are the contract's format, not operator
// knobs: validateDraft refuses past them and never cuts.
const SLICES_MAX = 20;
const TITLE_MAX = 200;
const BODY_MAX = 8000;
const LIST_ITEMS_MAX = 30;
const ITEM_MAX = 300;
const NOTES_MAX = 4000;
const LIST_KEYS = ["acceptance_tests", "spec_refs", "files", "seam_files"];

// The SQL texts, exported so the EXPLAIN test reads exactly what runs.
// The start's idea read: the roadmap_ideas primary key. ?2 is widened to one
// placeholder per id.
export const IDEAS_FOR_WAVE_SQL = "SELECT id, version, lane FROM roadmap_ideas WHERE project = ?1 AND id IN (?2)";
// A row at ?2 or under it (?2:<x>): ux_roadmap_waves_fp (project, input_fp).
// ':' is followed by ';' in ASCII, so the range (?2:, ?2;) holds every ?2:<x>
// and nothing else that starts with ?2.
const FP_RANGE = "project = ?1 AND (input_fp = ?2 OR (input_fp > ?2 || ':' AND input_fp < ?2 || ';'))";
const WAVE_COLS = "id, project, status, input_fp, idea_ids, spec_fp, draft, model, cost_usd, error, requested_by, claimed_by, claimed_at, created_at, updated_at";
// sql-ident-ok: WAVE_COLS and FP_RANGE are module constants
export const REUSE_SQL = `SELECT ${WAVE_COLS} FROM roadmap_waves WHERE ${FP_RANGE}
    AND status NOT IN ('rejected', 'failed') ORDER BY created_at DESC LIMIT 1`;
// ?3 is roadmap.wave_fp_limit.
// sql-ident-ok: WAVE_COLS and FP_RANGE are module constants
export const FP_SQL = `SELECT ${WAVE_COLS} FROM roadmap_waves WHERE ${FP_RANGE} ORDER BY created_at DESC LIMIT ?3`;
// The claim read: idx_roadmap_waves_status (status, updated_at).
export const CLAIM_SQL = `SELECT id, project, status, updated_at FROM roadmap_waves
  WHERE status IN ('requested', 'shaping') AND (status = 'requested' OR updated_at < ?1)
  ORDER BY updated_at LIMIT 1`;
// The claim's decisions: idx_roadmap_decisions_project. ?2 is the cap.
export const DECISIONS_SQL = `SELECT kind, title, body, status, updated_at FROM roadmap_decisions
  WHERE project = ?1 ORDER BY kind, updated_at DESC LIMIT ?2`;
const DECISIONS_STAT_SQL = "SELECT MAX(updated_at) AS m, COUNT(*) AS n FROM roadmap_decisions WHERE project = ?1";
// The list: idx_roadmap_waves_project (project, created_at).
export const LIST_SQL = `SELECT id, status, input_fp, idea_ids, model, cost_usd, error, requested_by, created_at, updated_at, draft
  FROM roadmap_waves WHERE project = ?1 ORDER BY created_at DESC LIMIT ?2`;
// The ideas of one wave: json_each over that ONE row's idea_ids, each id a
// primary-key probe of roadmap_ideas. ?1 project, ?2 wave id.
const WAVE_IDEAS_SQL = `SELECT id, title, lane FROM roadmap_ideas WHERE project = ?1
  AND id IN (SELECT value FROM json_each((SELECT idea_ids FROM roadmap_waves WHERE id = ?2 AND project = ?1)))`;
const CLAIM_IDEAS_SQL = `SELECT id, title, note, link, lane, version FROM roadmap_ideas WHERE project = ?1
  AND id IN (SELECT value FROM json_each((SELECT idea_ids FROM roadmap_waves WHERE id = ?2 AND project = ?1)))`;
// The result write. The EXISTS is one probe of ux_roadmap_waves_fp for this
// one row (the WHERE is the primary key), never a per-row scan.
const RESULT_SQL = `UPDATE roadmap_waves SET status = ?2, draft = ?3, model = ?4, cost_usd = ?5, error = ?6, spec_fp = ?7,
    input_fp = CASE WHEN EXISTS (SELECT 1 FROM roadmap_waves o WHERE o.project = roadmap_waves.project
                                   AND o.input_fp = roadmap_waves.input_fp || ':' || ?7)
                    THEN input_fp || ':' || ?7 || ':' || id ELSE input_fp || ':' || ?7 END,
    updated_at = ?8
  WHERE id = ?1 AND status = 'shaping' AND claimed_by = ?9`;
// sql-ident-ok: WAVE_COLS is a module constant
const BY_ID_SQL = `SELECT ${WAVE_COLS} FROM roadmap_waves WHERE id = ?1`;
// sql-ident-ok: WAVE_COLS is a module constant
const BY_ID_PROJECT_SQL = `SELECT ${WAVE_COLS} FROM roadmap_waves WHERE id = ?1 AND project = ?2`;
// sql-ident-ok: WAVE_COLS is a module constant
const BY_FP_SQL = `SELECT ${WAVE_COLS} FROM roadmap_waves WHERE project = ?1 AND input_fp = ?2`;

const parse = (s) => { try { return JSON.parse(s); } catch { return null; } };
const ideaIds = (text) => {
  const v = typeof text === "string" ? parse(text) : null;
  return Array.isArray(v) ? v.filter((x) => typeof x === "string" && x !== "") : [];
};
const draftOf = (text) => {
  const d = typeof text === "string" ? parse(text) : null;
  return d && typeof d === "object" && !Array.isArray(d) ? d : null;
};
const sliceCount = (text) => {
  const d = draftOf(text);
  return d && Array.isArray(d.slices) ? d.slices.length : 0;
};
const minutesBefore = (t, min) => new Date(Date.parse(t) - min * 60e3).toISOString().replace(/\.\d{3}Z$/, "Z");
const isStrList = (v) => Array.isArray(v) && v.length <= LIST_ITEMS_MAX && v.every((s) => typeof s === "string" && s.length <= ITEM_MAX);
const idOf = (v) => (typeof v === "string" && ID_RE.test(v) ? v : "");
const boxOf = (v) => (typeof v === "string" && BOX_RE.test(v) ? v : "");
const ID_ERR = { error: "id must match ^[A-Za-z0-9._:-]{1,80}$", field: "id" };
const BOX_ERR = { error: "box must match ^[A-Za-z0-9._-]{1,64}$", field: "box" };
const PROJECT_ERR = { error: "project must match ^[A-Za-z0-9._-]{1,64}$", field: "project" };

const waveOut = (w, { withDraft = true } = {}) => {
  const o = {
    id: w.id, project: w.project, status: w.status, input_fp: w.input_fp, idea_ids: ideaIds(w.idea_ids),
    spec_fp: w.spec_fp ?? null, model: w.model ?? null, cost_usd: w.cost_usd ?? null, error: w.error ?? null,
    requested_by: w.requested_by ?? null, created_at: w.created_at, updated_at: w.updated_at,
  };
  if (withDraft) o.draft = draftOf(w.draft);
  else o.slice_count = sliceCount(w.draft);
  return o;
};

async function sha256hex(s) {
  const d = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s)));
  return [...d].map((b) => b.toString(16).padStart(2, "0")).join("");
}

// Settings and the five roadmap tables, read and ensured in parallel.
async function prep(env) {
  const [{ byKey }] = await Promise.all([settingsRows(env), ensureRoadmapTables(env)]);
  return byKey;
}

// validateDraft(raw, status) -> {draft} or {error, field}. A draft needs
// 1..20 slices, an empty result 0. Only the contract keys are kept, so the
// stored JSON is the contract format exactly: {slices:[{title, body,
// acceptance_tests[], spec_refs[], files[], seam_files[], blocked_by[]}],
// notes}. blocked_by holds 1-based positions of EARLIER slices.
export function validateDraft(raw, status) {
  const bad = (field, error) => ({ error: `${field} ${error}`, field });
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return bad("draft", "must be an object");
  const list = raw.slices === undefined && status === "empty" ? [] : raw.slices;
  if (!Array.isArray(list)) return bad("draft.slices", "must be an array");
  const n = list.length;
  if (status === "draft" && (n < 1 || n > SLICES_MAX)) return bad("draft.slices", `must hold 1..${SLICES_MAX} slices for a draft`);
  if (status === "empty" && n !== 0) return bad("draft.slices", "must be empty for an empty result");
  const slices = [];
  for (let i = 0; i < n; i++) {
    const s = list[i];
    const at = `draft.slices[${i}]`;
    if (!s || typeof s !== "object" || Array.isArray(s)) return bad(at, "must be an object");
    if (typeof s.title !== "string" || !s.title.trim() || s.title.length > TITLE_MAX) return bad(`${at}.title`, `must be a string of 1..${TITLE_MAX} characters`);
    const body = s.body === undefined || s.body === null ? "" : s.body;
    if (typeof body !== "string" || body.length > BODY_MAX) return bad(`${at}.body`, `must be a string of at most ${BODY_MAX} characters`);
    const out = { title: s.title, body };
    for (const k of LIST_KEYS) {
      const v = s[k] === undefined || s[k] === null ? [] : s[k];
      if (!isStrList(v)) return bad(`${at}.${k}`, `must be an array of at most ${LIST_ITEMS_MAX} strings of at most ${ITEM_MAX} characters`);
      out[k] = v;
    }
    const b = s.blocked_by === undefined || s.blocked_by === null ? [] : s.blocked_by;
    if (!Array.isArray(b) || !b.every((p) => Number.isInteger(p) && p >= 1 && p <= i)) {
      return bad(`${at}.blocked_by`, `must be an array of earlier slice positions (1..${i})`);
    }
    out.blocked_by = b;
    slices.push(out);
  }
  const notes = raw.notes === undefined || raw.notes === null ? "" : raw.notes;
  if (typeof notes !== "string" || notes.length > NOTES_MAX) return bad("draft.notes", `must be a string of at most ${NOTES_MAX} characters`);
  return { draft: { slices, notes } };
}

// The start's idea_ids check: 1..max distinct ids. A duplicate is refused,
// never deduped (D11). Returns {ids} sorted, or {refuse}.
function ideaIdsCheck(v, max) {
  const why = `idea_ids must be an array of 1..${max} distinct idea ids`;
  if (!Array.isArray(v) || v.length < 1 || v.length > max) return { refuse: why };
  if (!v.every((s) => typeof s === "string" && ID_RE.test(s))) return { refuse: why };
  if (new Set(v).size !== v.length) return { refuse: `${why}: a duplicate id` };
  return { ids: [...v].sort() };
}

const start = ({ env, t, body }) => d1Guarded("roadmap_waves", async () => {
  const b = body && typeof body === "object" ? body : {};
  const project = typeof b.project === "string" ? laneName(b.project) : "";
  if (!project) return json(400, PROJECT_ERR);
  const byKey = await prep(env);
  const max = knob(byKey, MAX_IDEAS);
  const chk = ideaIdsCheck(b.idea_ids, max);
  if (chk.refuse) return json(400, { error: chk.refuse, field: "idea_ids", max_ideas: max });
  const { ids } = chk;
  const actorRaw = typeof b.actor === "string" ? b.actor.trim() : "";
  if (actorRaw.length > ACTOR_MAX) return json(400, { error: `actor must be at most ${ACTOR_MAX} characters`, field: "actor" });
  const actor = actorRaw || "console";

  const marks = ids.map((_, i) => `?${i + 2}`).join(", ");
  // sql-ident-ok: marks is built from numbered placeholders only
  const { results } = await env.DB.prepare(IDEAS_FOR_WAVE_SQL.replace("?2", marks)).bind(project, ...ids).all();
  const found = new Map((results || []).map((r) => [r.id, r]));
  const unknown = ids.filter((id) => !found.has(id));
  if (unknown.length) return json(400, { error: "unknown idea: not an idea of this project", field: "idea_ids", ids: unknown });
  const discarded = ids.filter((id) => found.get(id).lane === "discarded");
  if (discarded.length) return json(400, { error: "discarded idea: restore it before a wave", field: "idea_ids", ids: discarded });

  const fp = await sha256hex(ids.map((id) => `${id}:${found.get(id).version}\n`).join(""));
  const hit = await env.DB.prepare(REUSE_SQL).bind(project, fp).first();
  if (hit) return json(200, { wave: waveOut(hit), reused: true });
  const id = `w-${crypto.randomUUID()}`;
  const res = await env.DB.prepare(
    `INSERT INTO roadmap_waves (id, project, status, input_fp, idea_ids, requested_by, created_at, updated_at)
      VALUES (?1, ?2, 'requested', ?3, ?4, ?5, ?6, ?6) ON CONFLICT (project, input_fp) DO NOTHING`
  ).bind(id, project, fp, JSON.stringify(ids), actor, t).run();
  const w = await env.DB.prepare(BY_FP_SQL).bind(project, fp).first();
  if (!w) return json(500, { error: "the wave was not stored" });
  const created = Number(res.meta.changes) === 1;
  return json(created ? 201 : 200, { wave: waveOut(w), reused: !created });
});

const claim = ({ env, t, body }) => d1Guarded("roadmap_waves", async () => {
  const b = body && typeof body === "object" ? body : {};
  const box = boxOf(b.box);
  if (!box) return json(400, BOX_ERR);
  const byKey = await prep(env);
  const cutoff = minutesBefore(t, Math.max(STALE_FLOOR_MIN, knob(byKey, STALE_MIN)));
  const decMax = knob(byKey, DECISIONS_MAX);
  const cand = await env.DB.prepare(CLAIM_SQL).bind(cutoff).first();
  if (!cand) return json(200, { wave: null });
  const res = await env.DB.prepare(
    `UPDATE roadmap_waves SET status = 'shaping', claimed_by = ?2, claimed_at = ?3, updated_at = ?3
      WHERE id = ?1 AND status = ?4 AND updated_at = ?5`
  ).bind(cand.id, box, t, cand.status, cand.updated_at).run();
  if (Number(res.meta.changes) !== 1) return json(200, { wave: null });
  const [wr, ir, dr, sr, pr] = await env.DB.batch([
    env.DB.prepare(BY_ID_SQL).bind(cand.id),
    env.DB.prepare(CLAIM_IDEAS_SQL).bind(cand.project, cand.id),
    env.DB.prepare(DECISIONS_SQL).bind(cand.project, decMax),
    env.DB.prepare(DECISIONS_STAT_SQL).bind(cand.project),
    env.DB.prepare("SELECT repo FROM projects WHERE project = ?1").bind(cand.project),
  ]);
  const w = (wr.results || [])[0];
  if (!w) return json(200, { wave: null });
  const stat = (sr.results || [])[0] || {};
  return json(200, {
    wave: { id: w.id, project: w.project, input_fp: w.input_fp, idea_ids: ideaIds(w.idea_ids), claimed_at: t },
    ideas: ir.results || [],
    decisions: dr.results || [],
    decisions_max_updated_at: stat.m ?? null,
    decisions_truncated: Number(stat.n || 0) > decMax,
    repo: ((pr.results || [])[0] || {}).repo ?? null,
  });
});

const release = ({ env, t, body }) => d1Guarded("roadmap_waves", async () => {
  const b = body && typeof body === "object" ? body : {};
  const id = idOf(b.id);
  if (!id) return json(400, ID_ERR);
  const box = boxOf(b.box);
  if (!box) return json(400, BOX_ERR);
  await ensureRoadmapTables(env);
  const res = await env.DB.prepare(
    `UPDATE roadmap_waves SET status = 'requested', claimed_by = NULL, claimed_at = NULL, updated_at = ?3
      WHERE id = ?1 AND status = 'shaping' AND claimed_by = ?2`
  ).bind(id, box, t).run();
  if (Number(res.meta.changes) === 1) return json(200, { released: 1 });
  const w = await env.DB.prepare(BY_ID_SQL).bind(id).first();
  if (!w) return json(404, { error: "no such wave" });
  const why = w.status === "shaping" ? `wave is held by ${w.claimed_by}, not ${box}` : `wave is ${w.status}, not shaping`;
  return json(409, { error: why, wave: waveOut(w) });
});

const result = ({ env, t, body }) => d1Guarded("roadmap_waves", async () => {
  const b = body && typeof body === "object" ? body : {};
  const id = idOf(b.id);
  if (!id) return json(400, ID_ERR);
  const box = boxOf(b.box);
  if (!box) return json(400, BOX_ERR);
  const status = b.status;
  if (!RESULT_STATUSES.includes(status)) return json(400, { error: `status must be one of ${RESULT_STATUSES.join("|")}`, field: "status" });
  if (typeof b.spec_fp !== "string" || !HEX64.test(b.spec_fp)) return json(400, { error: "spec_fp must be 64 lowercase hex", field: "spec_fp" });
  // Absent or null is unknown and stored NULL, never 0 (D11).
  const cost = b.cost_usd === undefined || b.cost_usd === null ? null : b.cost_usd;
  if (cost !== null && (typeof cost !== "number" || !Number.isFinite(cost) || cost < 0)) {
    return json(400, { error: "cost_usd must be a finite number of 0 or more, or absent", field: "cost_usd" });
  }
  const model = b.model === undefined || b.model === null ? null : b.model;
  if ((status !== "failed" || model !== null) && (typeof model !== "string" || model.length < 1 || model.length > MODEL_MAX)) {
    return json(400, { error: `model must be a string of 1..${MODEL_MAX} characters`, field: "model" });
  }
  const err = b.error === undefined || b.error === null ? null : b.error;
  if (err !== null && (typeof err !== "string" || err.length > ERROR_MAX)) return json(400, { error: `error must be a string of at most ${ERROR_MAX} characters`, field: "error" });
  if (status === "failed" && !(err && err.trim())) return json(400, { error: "error is required with failed", field: "error" });
  let draft = null;
  if (status === "failed") {
    if (b.draft !== undefined && b.draft !== null) return json(400, { error: "draft must be absent with failed", field: "draft" });
  } else if (status === "draft" || (b.draft !== undefined && b.draft !== null)) {
    const v = validateDraft(b.draft, status);
    if (v.error) return json(400, v);
    draft = JSON.stringify(v.draft);
  }
  await ensureRoadmapTables(env);
  const res = await env.DB.prepare(RESULT_SQL).bind(id, status, draft, model, cost, err, b.spec_fp, t, box).run();
  const w = await env.DB.prepare(BY_ID_SQL).bind(id).first();
  if (!w) return json(404, { error: "no such wave" });
  if (Number(res.meta.changes) !== 1) {
    const why = w.status === "shaping" ? `wave is held by ${w.claimed_by}, not ${box}` : `wave is ${w.status}, not shaping`;
    return json(409, { error: why, wave: waveOut(w) });
  }
  return json(200, { wave: waveOut(w) });
});

const list = ({ env, url }) => d1Guarded("roadmap_waves", async () => {
  const q = url.searchParams;
  const project = laneName(q.get("project"));
  if (!project) return json(400, PROJECT_ERR);
  const fp = q.get("input_fp");
  if (fp !== null && !FP_RE.test(fp)) return json(400, { error: "input_fp must be <64 hex> or <64 hex>:<64 hex>", field: "input_fp" });
  const raw = q.get("limit");
  if (raw !== null && (!/^\d+$/.test(raw) || Number(raw) > LIST_CEIL)) return json(400, { error: `limit must be an integer of 0..${LIST_CEIL}`, field: "limit" });
  const byKey = await prep(env);
  const max_ideas = knob(byKey, MAX_IDEAS);
  if (fp !== null) {
    const { results } = await env.DB.prepare(FP_SQL).bind(project, fp, knob(byKey, FP_LIMIT)).all();
    return json(200, { waves: (results || []).map((w) => waveOut(w)), max_ideas });
  }
  const n = raw === null ? knob(byKey, LIST_LIMIT) : Number(raw);
  if (n === 0) return json(200, { waves: [], max_ideas });
  const { results } = await env.DB.prepare(LIST_SQL).bind(project, n).all();
  return json(200, { waves: (results || []).map((w) => waveOut({ ...w, project }, { withDraft: false })), max_ideas });
});

const one = ({ env, url, m }) => d1Guarded("roadmap_waves", async () => {
  let id = "";
  try { id = decodeURIComponent(m[1]); } catch { id = ""; }
  if (!ID_RE.test(id)) return json(400, ID_ERR);
  const project = laneName(url.searchParams.get("project"));
  if (!project) return json(400, PROJECT_ERR);
  const byKey = await prep(env);
  const [wr, ir] = await env.DB.batch([
    env.DB.prepare(BY_ID_PROJECT_SQL).bind(id, project),
    env.DB.prepare(WAVE_IDEAS_SQL).bind(project, id),
  ]);
  const w = (wr.results || [])[0];
  if (!w) return json(404, { error: "no such wave" });
  return json(200, {
    wave: waveOut(w),
    ideas: ir.results || [],
    poll: { ms: knob(byKey, POLL_S) * 1000, max: knob(byKey, POLL_MAX) },
  });
});

export const routes = [
  ["POST", "/api/roadmap/waves", start],
  ["POST", "/api/roadmap/waves/claim", claim],
  ["POST", "/api/roadmap/waves/release", release],
  ["POST", "/api/roadmap/waves/result", result],
  ["GET", "/api/roadmap/waves", list],
  ["GET", /^\/api\/roadmap\/waves\/([^/]+)$/, one],
];
