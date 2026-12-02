// BH-11227 (BH-9452.1): the `cache` wake. A GitHub delivery of a watched event
// that wakes no lane (githubWakeOf returns null) can still change an answer the
// gh shim cached: a PR title edit, a label, a deleted comment, a new check run.
// The receiver records ONE `wakes` row of kind `cache` for it, keyed like the
// event's own object (the PR or issue number, or the head sha). The gh shim
// reads it through GET /api/wakes?since= and expires the object's entries
// (bin/lib/gh-cache-scope.sh ghc_wake_drop: the whole object and the repo
// lists, whatever the kind). POST /api/wakes/claim never returns a `cache`
// row, so bin/wake-loop.sh wakes no lane for it.
//
// Its own module, not a case in wakeOf (src/lib/core.js is a registry file,
// catalog/list-files.tsv; the wake-of-repository.js precedent). The receiver
// calls wakeOfCache only when githubWakeOf returned null, so a delivery that
// writes a lane row writes no `cache` row. Pure; never throws.
//
// The row's `event` is stored, but the shim never narrows the drop on it: the
// minute dedupe (idx_wakes_dedupe on repo, kind, key, minute) keeps only the
// first event of a minute for one object, so a drop picked from that event
// would leave the entries of a coalesced second event cached.

export const WAKE_CACHE_EVENTS = Object.freeze([
  "pull_request", "pull_request_review", "issue_comment", "issues",
  "check_run", "check_suite", "status", "workflow_run",
]);

const obj = (v) => (v && typeof v === "object" ? v : {});
// The same key rules as wakeOf (core.js): an integer 1..1e9-1, a 7-64 hex sha.
const num = (v) => {
  const n = Number(v);
  return Number.isInteger(n) && n > 0 && n < 1e9 ? String(n) : "";
};
const sha = (v) => {
  const s = String(v || "").toLowerCase();
  return /^[0-9a-f]{7,64}$/.test(s) ? s : "";
};

function keyOf(event, p) {
  switch (event) {
    case "pull_request": return num(p.number || obj(p.pull_request).number);
    case "pull_request_review": return num(obj(p.pull_request).number);
    case "issue_comment":
    case "issues": return num(obj(p.issue).number);
    case "check_run": return sha(obj(p.check_run).head_sha);
    case "check_suite": return sha(obj(p.check_suite).head_sha);
    case "status": return sha(p.sha);
    case "workflow_run": return sha(obj(p.workflow_run).head_sha);
    default: return "";
  }
}

// wakeOfCache(event, payload) — {kind: "cache", key} for a watched event that
// names a valid object, else null.
export function wakeOfCache(event, payload) {
  try {
    if (!WAKE_CACHE_EVENTS.includes(event)) return null;
    if (!payload || typeof payload !== "object" || Array.isArray(payload)) return null;
    const key = keyOf(event, payload);
    return key ? { kind: "cache", key } : null;
  } catch {
    return null;
  }
}

// The INSERT, with the same minute dedupe as every other wake row.
export function cacheWakeStmt(env, t, repo, w, ev) {
  return env.DB.prepare(
    `INSERT INTO wakes (repo, kind, key, event, minute, at) VALUES (?1,?2,?3,?4,?5,?6)
       ON CONFLICT(repo, kind, key, minute) DO NOTHING`
  ).bind(repo, w.kind, w.key, ev, t.slice(0, 16) + ":00Z", t);
}

// recordCacheWake — best effort. true when a row was inserted, false on a
// minute duplicate or a throw. A throw logs one line and never fails the
// delivery: the shim's staleness stays bounded by GH_CACHE_EVENT_MAX_S, as
// before this row existed.
export async function recordCacheWake(env, t, repo, w, ev) {
  try {
    const r = await cacheWakeStmt(env, t, repo, w, ev).run();
    return ((r && r.meta && r.meta.changes) || 0) > 0;
  } catch (e) {
    console.warn("[webhooks] cache wake not recorded", repo, w.key, ev, String((e && e.message) || e).slice(0, 200));
    return false;
  }
}
