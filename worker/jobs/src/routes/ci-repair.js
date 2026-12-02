// ci-repair route — BH-11124 (slice C1 of BH-9045): the cost per CI repair
// round and the repair success rate, per project.
//
// GET /api/metrics/ci-repair?since=<iso>&until=<iso>
// Reader: bin/ci-repair-measure.sh (daily hub lane; the stop rule).
//
// COST. One grouped read over cost_rows in [since, until). The execute call of
// every ci-red fix round carries the note tag cilh=off|handle|raw.<why>
// (bin/blocked-resolver.d/bh-9045-ci-log-handle.sh cilh_note), and the cheap
// log reader's own call is stage ci-log-reader. Each row goes to one tag:
// reader, handle, raw or off.
//
// SUCCESS. One read of the br_attempt ledger rows (bra_put in
// bin/blocked-resolver.d/bh-7801-br-attempts.sh) whose reason is a ci-red
// rung, in [since, min(until + settle, now)). classifyRounds decides each
// fix-round row in [since, until):
//   failed   the detail does not start with "pushed <sha>" (no fix pushed);
//   red      a later row of the same record ran on the pushed head (another
//            ci-red rung was needed on it);
//   pending  pushed, and younger than settle_hours at the time of the read;
//   green    pushed, older than settle_hours, and no such later row.
// success_rate = green / (green + red + failed) * 100, or null with no decided round.
//
// NOTHING THE CALLER SENDS IS INTERPOLATED INTO SQL. since, until and the
// limits are binds. COST is served by idx_cost_rows_ts
// (schema.d/202610141900-bh-6727-d1-read-indexes.sql), ATTEMPTS by
// idx_ledgers_kind_updated (schema.d/202610150259-bh-5566-ledgers-kind-updated-index.sql);
// test/ci-repair.bh-11124.test.js X1/X2 assert both plans on seeded rows.
// Hot store only: the window cap (a knob, at most 31 days) keeps the cost_rows
// read inside the hot store's days.

import { json, overloadGuardedRoute } from "../lib/http.js";
import { str, ensureColumns, strictInt } from "../lib/core.js";

const ISO_RE = /^\d{4}-\d{2}-\d{2}T[0-9:.]+Z$/;

// Knobs (settings rows, seeded by
// worker/jobs/schema.d/202612020407-bh-11124-ci-repair-knobs.sql), read with
// one statement per request. Each constant below is ONLY the documented code
// fallback for its row, used when the row is missing or not an integer inside
// its bounds.
// Fallback for settings metrics.ci_repair.max_window_days: the longest window one read covers.
export const CI_REPAIR_MAX_WINDOW_DAYS = 15;
// Fallback for settings metrics.ci_repair.settle_hours: a pushed round younger than this is pending.
export const CI_REPAIR_SETTLE_HOURS = 24;
// Fallback for settings metrics.ci_repair.attempt_cap: the most br_attempt rows one read takes.
export const CI_REPAIR_ATTEMPT_CAP = 20000;
// Fallback for settings metrics.ci_repair.group_cap: the most cost groups one read takes.
export const CI_REPAIR_GROUP_CAP = 500;

// key -> [field, fallback, min, max]
const KNOBS = {
  "metrics.ci_repair.max_window_days": ["maxWindowDays", CI_REPAIR_MAX_WINDOW_DAYS, 1, 31],
  "metrics.ci_repair.settle_hours": ["settleHours", CI_REPAIR_SETTLE_HOURS, 1, 168],
  "metrics.ci_repair.attempt_cap": ["attemptCap", CI_REPAIR_ATTEMPT_CAP, 100, 100000],
  "metrics.ci_repair.group_cap": ["groupCap", CI_REPAIR_GROUP_CAP, 1, 5000],
};
const KNOB_SQL = `SELECT key, value FROM settings WHERE key IN (${Object.keys(KNOBS).map(() => "?").join(",")})`;

export const CI_REPAIR_KNOB_FALLBACKS = Object.freeze(
  Object.fromEntries(Object.values(KNOBS).map(([f, d]) => [f, d])));

// ciRepairKnobs(env) — ONE settings statement. A missing, non-integer or
// out-of-bounds row uses its fallback. An unreadable settings table uses all
// fallbacks (the read limits stay bounded either way).
export async function ciRepairKnobs(env) {
  const v = {};
  try {
    const { results } = await env.DB.prepare(KNOB_SQL).bind(...Object.keys(KNOBS)).all();
    for (const r of results || []) v[r.key] = r.value;
  } catch { /* fallbacks below */ }
  const out = {};
  for (const [k, [f, d, lo, hi]] of Object.entries(KNOBS)) {
    const n = strictInt(v[k]);
    out[f] = n !== null && n >= lo && n <= hi ? n : d;
  }
  return out;
}

// The reasons of a ci-red rung: br_ladder_class in bin/lib/br/ladder.sh.
export const CI_RED_REASONS = Object.freeze(
  ["red-ci-twice", "red-twice", "queue-ejected-twice", "provenance-ci-red", "queue-dequeued"]);
const REASON_IN = CI_RED_REASONS.map((r) => `'${r}'`).join(",");

const COST_SQL =
  "SELECT project, CASE WHEN stage='ci-log-reader' THEN 'reader' WHEN instr(note,'cilh=handle')>0 THEN 'handle' " +
  "WHEN instr(note,'cilh=raw.')>0 THEN 'raw' ELSE 'off' END AS tag, COUNT(*) AS calls, SUM(COALESCE(cost_usd,0)) AS usd " +
  "FROM cost_rows WHERE ts >= ? AND ts < ? AND (stage='ci-log-reader' OR (stage='execute' AND instr(note,'cilh=')>0)) " +
  "GROUP BY 1,2 ORDER BY 1,2 LIMIT ?";

// The CASE keeps json_extract off a detail that is not JSON (the worker cuts a
// detail at 4000 characters); json_extract on it would abort the whole read.
const ATTEMPTS_SQL =
  "SELECT key, status, detail, updated_at FROM ledgers WHERE kind='br_attempt' AND updated_at >= ? AND updated_at < ? " +
  `AND (CASE WHEN json_valid(detail) THEN json_extract(detail,'$.reason') END) IN (${REASON_IN}) ` +
  "ORDER BY updated_at, key LIMIT ?";

// ciRepairCostStatement(since, until, knobs) — the COST read and its binds.
export function ciRepairCostStatement(since, until, knobs = CI_REPAIR_KNOB_FALLBACKS) {
  return { sql: COST_SQL, binds: [since, until, knobs.groupCap + 1] };
}

// ciRepairAttemptStatement(since, readUntil, knobs) — the ATTEMPTS read and its binds.
export function ciRepairAttemptStatement(since, readUntil, knobs = CI_REPAIR_KNOB_FALLBACKS) {
  return { sql: ATTEMPTS_SQL, binds: [since, readUntil, knobs.attemptCap + 1] };
}

const PUSHED_RE = /^pushed ([0-9a-f]{7,40})\b/;
// The rungs that end a PR after its CI repair rounds ran out, with no head:
// bin/lib/br/opt/cirepair.sh (ci-replan, ci-parked, ci-park-superseded) and
// br_abandon in bin/blocked-resolver.sh (abandoned). Not resolved-merged:
// that one means the PR merged, so the round is green.
export const CI_EXHAUSTION_STATUSES = Object.freeze(["ci-replan", "ci-parked", "ci-park-superseded", "abandoned"]);
const emptyCounts = (project) => ({ project, rounds: 0, green: 0, red: 0, failed: 0, pending: 0, decided: 0, success_rate: null });

// classifyRounds(rows, {since, until, nowMs, settleMs}) — pure. rows are
// ledgers rows {key, status, detail, updated_at} of kind br_attempt. Prints
// one counts object per project that has a round, sorted by project.
export function classifyRounds(rows, { since, until, nowMs, settleMs }) {
  const parsed = [];
  for (const r of rows || []) {
    let d = null;
    try { d = JSON.parse(r.detail); } catch { d = null; }
    if (!d || typeof d !== "object") continue;
    const key = String(r.key || "");
    const slash = key.indexOf("/");
    const hash = key.indexOf("#");
    if (slash <= 0 || hash <= slash) continue;
    parsed.push({
      key, project: key.slice(0, slash), record: key.slice(0, hash), status: r.status,
      reason: d.reason, detail: typeof d.detail === "string" ? d.detail : "",
      head: typeof d.head === "string" ? d.head.toLowerCase() : "",
      at: String(r.updated_at || ""),
    });
  }
  const byRecord = new Map();
  for (const p of parsed) {
    if (!byRecord.has(p.record)) byRecord.set(p.record, []);
    byRecord.get(p.record).push(p);
  }
  const out = new Map();
  for (const p of parsed) {
    if (p.status !== "fix-round" || !CI_RED_REASONS.includes(p.reason)) continue;
    if (!(p.at >= since && p.at < until)) continue;
    if (!out.has(p.project)) out.set(p.project, emptyCounts(p.project));
    const c = out.get(p.project);
    c.rounds++;
    const m = PUSHED_RE.exec(p.detail);
    if (!m) { c.failed++; continue; }
    const sha = m[1];
    const rec = byRecord.get(p.record);
    const later = rec.some((q) => q.key > p.key && q.head !== "" && q.head.startsWith(sha));
    // A CI-exhaustion terminal (park, re-plan, supersede, abandon) writes no
    // head, so it names no sha. It ends the LAST pushed round before it red:
    // the PR stopped because CI stayed red on that head.
    const ended = !later && rec.some((q) => q.key > p.key && CI_EXHAUSTION_STATUSES.includes(q.status)
      && CI_RED_REASONS.includes(q.reason)
      && !rec.some((x) => x.key > p.key && x.key < q.key && x.status === "fix-round" && PUSHED_RE.test(x.detail)));
    if (later || ended) c.red++;
    else if (Date.parse(p.at) > nowMs - settleMs) c.pending++;
    else c.green++;
  }
  for (const c of out.values()) {
    c.decided = c.green + c.red + c.failed;
    c.success_rate = c.decided ? Math.round((c.green / c.decided) * 1000) / 10 : null;
  }
  return [...out.values()].sort((a, b) => (a.project < b.project ? -1 : a.project > b.project ? 1 : 0));
}

const isoOk = (s) => typeof s === "string" && ISO_RE.test(s) && !Number.isNaN(Date.parse(s));
const isoAt = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, "Z");
const TAGS = ["off", "handle", "raw", "reader"];

export const routes = [
  [
    "GET", "/api/metrics/ci-repair",
    overloadGuardedRoute("cost_rows", async ({ env, url }) => {
      const q = url.searchParams;
      const since = str(q.get("since"), 64);
      const until = str(q.get("until"), 64);
      if (!isoOk(since)) return json(400, { error: "since must be an ISO UTC timestamp" });
      if (!isoOk(until)) return json(400, { error: "until must be an ISO UTC timestamp" });
      const span = Date.parse(until) - Date.parse(since);
      if (span <= 0) return json(400, { error: "until must be after since" });
      const knobs = await ciRepairKnobs(env);
      if (span > knobs.maxWindowDays * 86400e3) {
        return json(400, { error: `the window must be ${knobs.maxWindowDays} days or less` });
      }
      const nowMs = Date.now();
      const settleMs = knobs.settleHours * 3600e3;
      const readUntil = isoAt(Math.min(Date.parse(until) + settleMs, nowMs));

      await ensureColumns(env, "cost_rows");
      const cs = ciRepairCostStatement(since, until, knobs);
      const as = ciRepairAttemptStatement(since, readUntil, knobs);
      const [cr, ar] = await Promise.all([
        env.DB.prepare(cs.sql).bind(...cs.binds).all(),
        env.DB.prepare(as.sql).bind(...as.binds).all(),
      ]);
      const costRows = (cr && cr.results) || [];
      const attRows = (ar && ar.results) || [];

      const projects = new Map();
      const row = (p) => {
        if (!projects.has(p)) {
          projects.set(p, { ...emptyCounts(p), cost: Object.fromEntries(TAGS.map((t) => [t, { calls: 0, usd: 0 }])) });
        }
        return projects.get(p);
      };
      for (const g of costRows.slice(0, knobs.groupCap)) {
        const p = row(g.project ?? "");
        if (!TAGS.includes(g.tag)) continue;
        p.cost[g.tag] = { calls: Number(g.calls) || 0, usd: Number(g.usd) || 0 };
      }
      for (const c of classifyRounds(attRows.slice(0, knobs.attemptCap), { since, until, nowMs, settleMs })) {
        Object.assign(row(c.project), c);
      }
      const list = [...projects.values()].sort((a, b) => (a.project < b.project ? -1 : a.project > b.project ? 1 : 0));
      return json(200, {
        since, until, settle_hours: knobs.settleHours, projects: list,
        truncated_attempts: attRows.length > knobs.attemptCap,
        truncated_cost: costRows.length > knobs.groupCap,
      });
    }),
  ],
];
