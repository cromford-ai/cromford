// review-plan routes — BH-11928: which specialist lenses a PR head gets, and
// what each one answered (bin/lib/review-specialists.sh is the client).
//
//   GET  /api/review-plan/context  mode, trigger rules, risk tier, code author
//   POST /api/review-plan          store the plan of one head
//   POST /api/review-plan/claim    take one owed lens before the paid call
//   POST /api/review-plan/result   end the claimed run
//   GET  /api/review-plan          the rows of one PR, newest first
//   GET  /api/review-plan/ready    may this head merge, as far as the lenses go
//   GET  /api/review-plan/owed     the lens rows a tick may retry
//
// THE ROWS are review_plan (schema.d/*-bh-11928-review-plan.sql): one per lens
// per head, plus lens='router', the proof that the router ran. "No trigger
// matched" is a done router row; no router row is "the router did not run".
//
// STATES. planned -> running (claim) -> done | failed | planned (transient).
// A plan of a newer head makes the open rows of older heads superseded. A done
// or running row is never overwritten by a plan. A claim is one compare-and-set
// that raises `runs`; a result names the `runs` it ends, so an answer of a run
// that was taken over is refused (409).
//
// Bad input is 400 {error, field}. D1 has no RLS: every route sits behind the
// HARNESS_SECRET bearer (this family is not in OPEN_FAMILIES).
import { json, d1Guarded } from "../lib/http.js";
import { ensureTable } from "../lib/core.js";
import { intSetting } from "./retention.js";
import { REPO_RE, VERDICT_WORDS, blockClassOf, optStr, prOf, shaOf } from "./verdicts.js";

const TABLE = "review_plan";
export const ROUTER = "router";
export const MODES = ["off", "shadow", "enforce"];
const OUTCOMES = ["done", "failed", "transient"];
// The code fallbacks of the settings rows the fragment seeds.
export const KNOB_DEFAULTS = {
  "review.specialists_mode": "shadow",
  "review.specialists.attempts_max": 3,
  "review.specialists.retry_after_s": 1800,
  "review.specialists.owed_window_h": 72,
  "review.specialists.list_max": 200,
};
const KNOB_RANGE = {
  "review.specialists.attempts_max": [1, 20],
  "review.specialists.retry_after_s": [60, 86400],
  "review.specialists.owed_window_h": [1, 720],
  "review.specialists.list_max": [1, 2000],
};
const RULE_PREFIX = "review.specialist.";
const MODE_KEY = "review.specialists_mode";

// Input validation bounds, as TEXT_MAX in unblock-decisions.js.
const LENS_RE = /^[a-z][a-z0-9-]{0,31}$/;
const VENDOR_RE = /^[a-z0-9][a-z0-9_.-]{0,63}$/;
const PROJECT_RE = /^[A-Za-z0-9_.-]{1,100}$/;
const FP_RE = /^[0-9a-f]{64}$/;
const LENSES_MAX = 20;
const REASON_MAX = 500;
const TEXT_MAX = 1000;

// ── SQL. Exported, so test W7 EXPLAINs the text the routes send ─────────────
// Every row of this feature (rules, mode, knobs) is one range of the key.
export const SETTINGS_SQL =
  "SELECT key, value, note FROM settings WHERE key >= 'review.specialist' AND key < 'review.specialisu' ORDER BY key";
export const TIER_SQL = "SELECT tier FROM risk_tiers WHERE repo = ?1 AND pr = ?2 AND head_sha = ?3";
// +ts: keep the planner on the ticket index instead of a walk of idx_cost_rows_ts.
export const AUTHOR_SQL = `SELECT model, runner FROM cost_rows
  WHERE ticket = ?1 AND project = ?2 AND stage = 'execute' AND model <> '' ORDER BY +ts DESC LIMIT 1`;
const KEY_WHERE = "repo = ?1 AND pr = ?2 AND head_sha = ?3 AND lens = ?4";
export const KEY_SQL = `SELECT * FROM review_plan WHERE ${KEY_WHERE}`;
export const READY_SQL = "SELECT * FROM review_plan WHERE repo = ?1 AND head_sha = ?2 AND (?3 IS NULL OR pr = ?3) ORDER BY id";
export const LIST_SQL =
  "SELECT * FROM review_plan WHERE repo = ?1 AND pr = ?2 AND (?3 IS NULL OR head_sha = ?3) ORDER BY id DESC LIMIT ?4";
export const CARRY_SQL = `SELECT * FROM review_plan
  WHERE repo = ?1 AND pr = ?2 AND diff_fp = ?3 AND head_sha <> ?4 AND status = 'done' AND verdict IS NOT NULL
  ORDER BY id DESC LIMIT ?5`;
// A failed row stays failed when it is planned again (it keeps its attempts); a
// superseded one is open again, because its head is the live one again.
export const UPSERT_SQL = `INSERT INTO review_plan (repo, pr, head_sha, lens, reason, trigger_rule, requested_at, status,
    verdict, verdict_ref, reviewer_model, reviewer_runner, reviewer_vendor, author_vendor, vendor_required, block_class,
    cost_usd, diff_fp, mode, project, detail, updated_at)
  VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,?17,?18,?19,?20,?21,?7)
  ON CONFLICT(repo, head_sha, lens, pr) DO UPDATE SET
    reason = excluded.reason, trigger_rule = excluded.trigger_rule,
    requested_at = CASE WHEN status = 'superseded' THEN excluded.requested_at ELSE requested_at END,
    status = CASE WHEN status = 'failed' AND excluded.status = 'planned' THEN 'failed' ELSE excluded.status END,
    verdict = excluded.verdict, verdict_ref = excluded.verdict_ref, reviewer_model = excluded.reviewer_model,
    reviewer_runner = excluded.reviewer_runner, reviewer_vendor = excluded.reviewer_vendor,
    author_vendor = excluded.author_vendor, vendor_required = MAX(vendor_required, excluded.vendor_required),
    block_class = excluded.block_class, cost_usd = COALESCE(cost_usd, excluded.cost_usd), diff_fp = excluded.diff_fp,
    mode = excluded.mode, project = excluded.project, detail = COALESCE(excluded.detail, detail), updated_at = excluded.updated_at
  WHERE review_plan.status NOT IN ('running', 'done')`;
// The one thing a later plan may change on a running or done row: the risk tier
// of a head can be stored after its first plan, and it must still bind the head.
export const RAISE_SQL = `UPDATE review_plan SET vendor_required = 1, author_vendor = COALESCE(author_vendor, ?4)
  WHERE repo = ?1 AND pr = ?2 AND head_sha = ?3 AND lens IN (SELECT value FROM json_each(?5))
    AND status IN ('running', 'done') AND vendor_required = 0`;
// "Older" is a lower id than this head's first row: a late plan of an old head
// never closes the rows of the live one.
export const SUPERSEDE_SQL = `UPDATE review_plan SET status = 'superseded', updated_at = ?4
  WHERE repo = ?1 AND pr = ?2 AND head_sha <> ?3 AND status IN ('planned', 'running', 'failed')
    AND id < (SELECT MIN(id) FROM review_plan WHERE repo = ?1 AND head_sha = ?3 AND pr = ?2)`;
export const CLAIM_SQL = `UPDATE review_plan SET status = 'running', runs = runs + 1, attempts = attempts + 1, updated_at = ?5
  WHERE ${KEY_WHERE} AND attempts < ?6 AND (status IN ('planned', 'failed') OR (status = 'running' AND updated_at <= ?7))
  RETURNING *`;
// A run that ends after its head moved: `done` is stored, any other end leaves
// the row superseded and closes the claim (runs + 1), so a retried post is 409
// and its cost is not added twice.
export const RESULT_SQL = `UPDATE review_plan SET
    status = CASE WHEN status = 'superseded' AND ?6 <> 'done' THEN 'superseded' ELSE ?6 END,
    runs = CASE WHEN status = 'superseded' AND ?6 <> 'done' THEN runs + 1 ELSE runs END,
    attempts = CASE WHEN ?6 = 'planned' THEN MAX(attempts - 1, 0) ELSE attempts END,
    verdict = ?7, block_class = ?8, verdict_ref = ?9, reviewer_model = ?10, reviewer_runner = ?11, reviewer_vendor = ?12,
    cost_usd = CASE WHEN ?13 IS NULL THEN cost_usd ELSE COALESCE(cost_usd, 0) + ?13 END,
    detail = COALESCE(?14, detail), updated_at = ?15
  WHERE ${KEY_WHERE} AND runs = ?5 AND status IN ('running', 'superseded')
  RETURNING *`;
// +requested_at: seek the open rows by status and repo, not every row of the window.
export const OWED_SQL = `SELECT * FROM review_plan
  WHERE status IN ('planned', 'failed', 'running') AND repo = ?1 AND requested_at >= ?2 AND lens <> 'router'
    AND (status <> 'running' OR updated_at <= ?3)
  ORDER BY +requested_at, id LIMIT ?4`;
export const REQUESTS_SQL = `SELECT id, pr, head_sha, status, updated_at FROM lead_review_requests
  WHERE repo = ?1 AND pr IN (SELECT value FROM json_each(?2)) AND head_sha IN (SELECT value FROM json_each(?3))`;

// ── input ───────────────────────────────────────────────────────────────────
const bad = (field, why) => json(400, { error: `${field} ${why}`, field });
const isObj = (v) => v !== null && typeof v === "object" && !Array.isArray(v);
const absent = (v) => v === undefined || v === null || v === "";
const nonEmpty = (v, max) => typeof v === "string" && v.trim() !== "" && v.length <= max;
const isoOf = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, "Z");

// {err: Response} or {repo, pr, head, project}. `need` names the required ones;
// a named field that is present must always be good.
function keyOf(src, need) {
  const repo = typeof src.repo === "string" ? src.repo.trim() : "";
  if (!REPO_RE.test(repo)) return { err: bad("repo", "must be owner/name") };
  const out = { repo, pr: null, head: null, project: null };
  if (need.includes("pr") || !absent(src.pr)) {
    out.pr = prOf(src.pr);
    if (out.pr === null) return { err: bad("pr", "must be a positive integer") };
  }
  if (need.includes("head_sha") || !absent(src.head_sha)) {
    out.head = shaOf(src.head_sha);
    if (!out.head) return { err: bad("head_sha", "must be a full 40-hex commit sha") };
  }
  if (!absent(src.project)) {
    if (typeof src.project !== "string" || !PROJECT_RE.test(src.project)) return { err: bad("project", "must be a project name") };
    out.project = src.project;
  }
  return out;
}

const queryOf = (url) => {
  const q = (k) => url.searchParams.get(k);
  return { repo: q("repo"), pr: q("pr"), head_sha: q("head"), project: q("project") };
};

function vendorOf(src, key) {
  if (absent(src[key])) return { v: null };
  return typeof src[key] === "string" && VENDOR_RE.test(src[key]) ? { v: src[key] } : { err: bad(key, "must be a lowercase vendor name") };
}

// The plan body as {head fields, router, lenses}, or {err}.
function planOf(b) {
  const k = keyOf(b, ["pr", "head_sha"]);
  if (k.err) return k;
  if (!MODES.includes(b.mode)) return { err: bad("mode", `must be one of ${MODES.join(", ")}`) };
  if (!absent(b.diff_fp) && !(typeof b.diff_fp === "string" && FP_RE.test(b.diff_fp))) return { err: bad("diff_fp", "must be 64 hex chars or empty") };
  const author = vendorOf(b, "author_vendor");
  if (author.err) return author;
  const need = b.vendor_required ?? 0;
  if (![0, 1, true, false].includes(need)) return { err: bad("vendor_required", "must be 0 or 1") };
  const r = b.router;
  if (!isObj(r) || !["done", "failed"].includes(r.status) || !nonEmpty(r.reason, REASON_MAX)) {
    return { err: bad("router", `must be {status: done|failed, reason: 1..${REASON_MAX} chars}`) };
  }
  const lenses = b.lenses ?? [];
  if (!Array.isArray(lenses) || lenses.length > LENSES_MAX) return { err: bad("lenses", `must be an array of at most ${LENSES_MAX} items`) };
  for (const l of lenses) {
    if (!isObj(l) || typeof l.lens !== "string" || !LENS_RE.test(l.lens) || l.lens === ROUTER || !nonEmpty(l.reason, REASON_MAX)
      || !(absent(l.trigger_rule) || nonEmpty(l.trigger_rule, 64))) {
      return { err: bad("lenses", `items must be {lens: a name other than ${ROUTER}, reason: 1..${REASON_MAX} chars, trigger_rule}`) };
    }
  }
  if (new Set(lenses.map((l) => l.lens)).size !== lenses.length) return { err: bad("lenses", "names a lens twice") };
  const detail = optStr(b, "detail", TEXT_MAX);
  if (!detail.ok) return { err: bad("detail", `must be a string, <= ${TEXT_MAX} chars`) };
  return {
    ...k, mode: b.mode, fp: b.diff_fp || null, author: author.v, need: need ? 1 : 0, router: r, lenses, detail: detail.v,
  };
}

// ── settings ────────────────────────────────────────────────────────────────
async function settingsOf(env) {
  const { results } = await env.DB.prepare(SETTINGS_SQL).all();
  return new Map((results || []).map((r) => [r.key, r]));
}
const knob = (byKey, name) => {
  const key = `review.specialists.${name}`;
  return intSetting(byKey, key, KNOB_DEFAULTS[key], ...KNOB_RANGE[key]);
};
// review.specialists_mode.<project>, then review.specialists_mode, then the
// fallback. A word that is not a mode is skipped, so a typo never enforces.
export function modeOf(byKey, project) {
  for (const key of [project && `${MODE_KEY}.${project.toLowerCase()}`, MODE_KEY]) {
    const v = key && byKey.has(key) ? String(byKey.get(key).value).trim().toLowerCase() : "";
    if (MODES.includes(v)) return v;
  }
  return KNOB_DEFAULTS[MODE_KEY];
}
function rulesOf(byKey) {
  const out = [];
  for (const [key, r] of byKey) {
    if (!key.startsWith(RULE_PREFIX)) continue;
    const m = /^([a-z][a-z0-9-]*)\.(.+)$/.exec(key.slice(RULE_PREFIX.length));
    if (m) out.push({ lens: m[1], rule: m[2], value: r.value, note: r.note });
  }
  return out;
}

// ── the standing rule ───────────────────────────────────────────────────────
const otherVendor = (r) => Boolean(r.reviewer_vendor && r.author_vendor && r.reviewer_vendor !== r.author_vendor);

// owedOf(rows) — what a head still owes, from its own rows: [] = every planned
// lens stands. A superseded lens is owed too: its head is the live one again and
// nobody read it, so it must not count as "not planned".
export function owedOf(rows) {
  const router = rows.filter((r) => r.lens === ROUTER);
  if (!router.length) return [{ lens: ROUTER, status: null, verdict: null, why: "plan missing" }];
  const owed = router.filter((r) => r.status !== "done")
    .map((r) => ({ lens: ROUTER, status: r.status, verdict: null, why: `plan ${r.status}: ${r.reason}` }));
  const lenses = rows.filter((r) => r.lens !== ROUTER);
  for (const r of lenses) {
    if (r.status !== "done") owed.push({ lens: r.lens, status: r.status, verdict: null, why: `${r.lens} ${r.status}` });
    else if (r.verdict !== "MERGE" && r.verdict !== "MERGE-WITH-NOTES") {
      owed.push({ lens: r.lens, status: r.status, verdict: r.verdict, why: `${r.lens} ${r.verdict || "has no verdict"}` });
    }
  }
  const need = lenses.filter((r) => r.vendor_required === 1);
  if (need.length && need.every((r) => r.status === "done") && !lenses.some((r) => r.status === "done" && otherVendor(r))) {
    owed.push({ lens: need[0].lens, status: "done", verdict: need[0].verdict, why: "same-vendor: a high-risk head needs a lens of another vendor than its author" });
  }
  return owed;
}

const guarded = (fn) => (ctx) => d1Guarded(TABLE, async () => {
  await ensureTable(ctx.env, TABLE);
  return fn(ctx);
});

export const routes = [
  // ── GET /api/review-plan/context?repo=&pr=&head=[&project=&ticket=] ────────
  [
    "GET", "/api/review-plan/context",
    guarded(async ({ env, url }) => {
      const k = keyOf(queryOf(url), ["pr", "head_sha"]);
      if (k.err) return k.err;
      const ticket = url.searchParams.get("ticket") || "";
      if (ticket.length > 64) return bad("ticket", "must be <= 64 chars");
      await Promise.all([ensureTable(env, "risk_tiers"), ensureTable(env, "cost_rows")]);
      const [byKey, tier, author] = await Promise.all([
        settingsOf(env),
        env.DB.prepare(TIER_SQL).bind(k.repo, k.pr, k.head).first(),
        ticket && k.project ? env.DB.prepare(AUTHOR_SQL).bind(ticket, k.project).first() : null,
      ]);
      return json(200, {
        mode: modeOf(byKey, k.project), rules: rulesOf(byKey), tier: tier?.tier ?? null,
        author: author ? { model: author.model, runner: author.runner } : null,
      });
    }),
  ],

  // ── GET /api/review-plan/ready?repo=&head=[&pr=&project=] ──────────────────
  // `lenses` = each planned lens and whether the high tier asked for it, `at` =
  // the time of the newest row (null = no row). Both are for the merge record.
  [
    "GET", "/api/review-plan/ready",
    guarded(async ({ env, url }) => {
      const k = keyOf(queryOf(url), ["head_sha"]);
      if (k.err) return k.err;
      const [byKey, res] = await Promise.all([
        settingsOf(env), env.DB.prepare(READY_SQL).bind(k.repo, k.head, k.pr).all(),
      ]);
      const rows = res.results || [];
      const mode = modeOf(byKey, k.project || rows.find((r) => r.project)?.project);
      const owed = owedOf(rows);
      return json(200, {
        mode, ready: mode !== "enforce" || owed.length === 0, why: owed.map((o) => o.why).join("; "), owed,
        lenses: rows.filter((r) => r.lens !== ROUTER).map((r) => ({ lens: r.lens, vendor_required: r.vendor_required })),
        at: rows.reduce((max, r) => (max === null || r.updated_at > max ? r.updated_at : max), null),
      });
    }),
  ],

  // ── GET /api/review-plan/owed?repo=[&project=] ─────────────────────────────
  // owed: planned, failed or abandoned runs, oldest first, each with its lead
  // review request (null = none). exhausted: rows with no attempt left, for one
  // alert. A head whose request is queued or running is in neither: that review
  // runs the lens. A head whose request moved less than retry_after_s ago is not
  // owed yet, so a head that cannot run (a closed PR, the day cap) does not take
  // every tick's places from the ones after it.
  [
    "GET", "/api/review-plan/owed",
    guarded(async ({ env, url }) => {
      const k = keyOf(queryOf(url), []);
      if (k.err) return k.err;
      const byKey = await settingsOf(env);
      const now = Date.now();
      const { results } = await env.DB.prepare(OWED_SQL).bind(
        k.repo, isoOf(now - knob(byKey, "owed_window_h") * 3600e3), isoOf(now - knob(byKey, "retry_after_s") * 1000), knob(byKey, "list_max"),
      ).all();
      const rows = results || [];
      const byHead = new Map();
      if (rows.length) {
        await ensureTable(env, "lead_review_requests");
        const uniq = (f) => JSON.stringify([...new Set(rows.map((r) => r[f]))]);
        const q = await env.DB.prepare(REQUESTS_SQL).bind(k.repo, uniq("pr"), uniq("head_sha")).all();
        for (const r of q.results || []) byHead.set(`${r.pr} ${r.head_sha}`, { id: r.id, status: r.status, updated_at: r.updated_at });
      }
      const max = knob(byKey, "attempts_max");
      const quiet = isoOf(now - knob(byKey, "retry_after_s") * 1000);
      const open = rows.map((r) => ({ ...r, request: byHead.get(`${r.pr} ${r.head_sha}`) ?? null }))
        .filter((r) => !["requested", "running"].includes(r.request?.status));
      return json(200, {
        mode: modeOf(byKey, k.project),
        owed: open.filter((r) => r.attempts < max && !(r.request && r.request.updated_at > quiet)),
        exhausted: open.filter((r) => r.attempts >= max),
      });
    }),
  ],

  // ── POST /api/review-plan/claim {repo, pr, head_sha, lens} ─────────────────
  // 200 {claimed:true,row} to exactly one caller; 409 {claimed:false,why,row}.
  [
    "POST", "/api/review-plan/claim",
    guarded(async ({ env, t, body }) => {
      const b = isObj(body) ? body : {};
      const k = keyOf(b, ["pr", "head_sha"]);
      if (k.err) return k.err;
      if (typeof b.lens !== "string" || !LENS_RE.test(b.lens) || b.lens === ROUTER) return bad("lens", "must be a lens name");
      const byKey = await settingsOf(env);
      const max = knob(byKey, "attempts_max");
      const key = [k.repo, k.pr, k.head, b.lens];
      const row = await env.DB.prepare(CLAIM_SQL).bind(...key, t, max, isoOf(Date.now() - knob(byKey, "retry_after_s") * 1000)).first();
      if (row) return json(200, { claimed: true, row });
      const cur = await env.DB.prepare(KEY_SQL).bind(...key).first();
      if (!cur) return json(404, { error: "no such plan row", claimed: false });
      const spent = cur.attempts >= max && ["planned", "failed", "running"].includes(cur.status);
      return json(409, { claimed: false, why: spent ? `attempts used: ${cur.attempts} of ${max}` : `the row is ${cur.status}`, row: cur });
    }),
  ],

  // ── POST /api/review-plan/result {repo, pr, head_sha, lens, runs, outcome} ─
  // outcome done needs a verdict. failed keeps the attempt, transient gives it
  // back. The same result again is 200 existing:true; another one is 409.
  [
    "POST", "/api/review-plan/result",
    guarded(async ({ env, t, body }) => {
      const b = isObj(body) ? body : {};
      const k = keyOf(b, ["pr", "head_sha"]);
      if (k.err) return k.err;
      if (typeof b.lens !== "string" || !LENS_RE.test(b.lens) || b.lens === ROUTER) return bad("lens", "must be a lens name");
      if (!(Number.isSafeInteger(b.runs) && b.runs >= 1)) return bad("runs", "must be the runs value of the claim");
      if (!OUTCOMES.includes(b.outcome)) return bad("outcome", `must be one of ${OUTCOMES.join(", ")}`);
      const done = b.outcome === "done";
      if (done ? !VERDICT_WORDS.includes(b.verdict) : !absent(b.verdict)) {
        return bad("verdict", `must be one of ${VERDICT_WORDS.join(", ")} on done, and absent on ${OUTCOMES.slice(1).join(" or ")}`);
      }
      const cls = blockClassOf(b);
      if (!cls.ok) return json(400, { error: cls.err, field: "block_class" });
      const vendor = vendorOf(b, "reviewer_vendor");
      if (vendor.err) return vendor.err;
      const cost = b.cost_usd ?? null;
      if (cost !== null && !(typeof cost === "number" && Number.isFinite(cost) && cost >= 0)) return bad("cost_usd", "must be a number >= 0 or null");
      const text = {};
      for (const [f, max] of [["verdict_ref", TEXT_MAX], ["reviewer_model", 128], ["reviewer_runner", 64], ["detail", TEXT_MAX]]) {
        const s = optStr(b, f, max);
        if (!s.ok) return bad(f, `must be a string, <= ${max} chars`);
        text[f] = s.v;
      }
      const key = [k.repo, k.pr, k.head, b.lens];
      const status = b.outcome === "transient" ? "planned" : b.outcome;
      const row = await env.DB.prepare(RESULT_SQL).bind(...key, b.runs, status, done ? b.verdict : null, cls.v, text.verdict_ref,
        text.reviewer_model, text.reviewer_runner, vendor.v, cost, text.detail, t).first();
      if (row) return json(200, { row, existing: false });
      const cur = await env.DB.prepare(KEY_SQL).bind(...key).first();
      if (!cur) return json(404, { error: "no such plan row" });
      if (cur.runs === b.runs && cur.status === status && (!done || cur.verdict === b.verdict)) return json(200, { row: cur, existing: true });
      return json(409, { error: `run ${b.runs} is not open: the row is ${cur.status} at run ${cur.runs}`, row: cur });
    }),
  ],

  // ── POST /api/review-plan — store the plan of one head ─────────────────────
  [
    "POST", "/api/review-plan",
    guarded(async ({ env, t, body }) => {
      const p = planOf(isObj(body) ? body : {});
      if (p.err) return p.err;
      const byKey = await settingsOf(env);
      const max = knob(byKey, "list_max");
      const past = p.fp && p.lenses.length
        ? (await env.DB.prepare(CARRY_SQL).bind(p.repo, p.pr, p.fp, p.head, max).all()).results || [] : [];
      const upsert = (lens, reason, rule, status, need, c) => env.DB.prepare(UPSERT_SQL).bind(
        p.repo, p.pr, p.head, lens, reason, rule, t, status, c?.verdict ?? null,
        c ? (/^carried:/.test(c.verdict_ref || "") ? c.verdict_ref : `carried:${c.head_sha.slice(0, 12)}`) : null,
        c?.reviewer_model ?? null, c?.reviewer_runner ?? null, c?.reviewer_vendor ?? null, p.author, need, c?.block_class ?? null,
        c ? 0 : null, p.fp, p.mode, p.project, p.detail,
      );
      const stmts = [upsert(ROUTER, p.router.reason, null, p.router.status, 0, null)];
      for (const l of p.lenses) {
        // The same diff was read on another head of this PR: its answer stands
        // here too, unless this head needs another vendor than the one that read it.
        const c = past.find((r) => r.lens === l.lens && (!p.need || otherVendor({ ...r, author_vendor: p.author })));
        stmts.push(upsert(l.lens, l.reason, l.trigger_rule || null, c ? "done" : "planned", p.need, c));
      }
      if (p.need && p.lenses.length) {
        stmts.push(env.DB.prepare(RAISE_SQL).bind(p.repo, p.pr, p.head, p.author, JSON.stringify(p.lenses.map((l) => l.lens))));
      }
      stmts.push(env.DB.prepare(SUPERSEDE_SQL).bind(p.repo, p.pr, p.head, t));
      stmts.push(env.DB.prepare(READY_SQL).bind(p.repo, p.head, p.pr));
      const out = await env.DB.batch(stmts);
      return json(200, { ok: true, rows: out[out.length - 1].results || [] });
    }),
  ],

  // ── GET /api/review-plan?repo=&pr=[&head=&limit=] ──────────────────────────
  [
    "GET", "/api/review-plan",
    guarded(async ({ env, url }) => {
      const k = keyOf(queryOf(url), ["pr"]);
      if (k.err) return k.err;
      const max = knob(await settingsOf(env), "list_max");
      const raw = url.searchParams.get("limit");
      const limit = raw === null ? max : /^\d+$/.test(raw) ? Number(raw) : NaN;
      if (!(limit >= 1 && limit <= max)) return bad("limit", `must be an integer 1..${max}`);
      const { results } = await env.DB.prepare(LIST_SQL).bind(k.repo, k.pr, k.head, limit).all();
      return json(200, { rows: results || [], limit });
    }),
  ],
];
