// review-bench gate — BH-10224 (BH-10210.5). PUT /api/model-routes calls this
// after ladder and price validation, before the version checks.
//
// A review role (one whose name starts with a prefix in the settings row
// review_bench.gate.role_prefixes) may route a rung to a NEW model only when
// review_bench_results holds a complete=1 row for that exact model id with
// run_at inside the last review_bench.gate.fresh_days days. A "new" model is
// one at a position where the EFFECTIVE ladder (resolveModelLadder: the
// project override, else the hub) is absent or names another model, so a
// confirm of an unchanged ladder, or a project override created equal to the
// hub, is not gated. A trimmed non-empty bench_override_reason passes the
// write and comes back as "bench-override: <text>" for the audit rows.
// Otherwise the answer is 422 with the bin/review-bench.sh command to run, on
// the bench lane that benchLaneFor maps the role to.
// review_bench.gate.enabled other than 1 turns the gate off.
//
// The read is BENCH_FRESH_SQL (src/routes/review-bench.js), served by
// idx_review_bench_results_model_run_at (EXPLAIN in
// test/review-bench-results.bh-10224.test.js EX1). One read per new model;
// a ladder has at most MAX_LADDER rungs.
import { json } from "./http.js";
import { settingsRows } from "./settings-cache.js";
import { intSetting } from "../routes/retention.js";
import { BENCH_FRESH_SQL } from "../routes/review-bench.js";

// Knobs: settings rows seeded by schema.d/202612190120-bh-10224-review-bench-results.sql.
// Each literal is the documented fallback of its row.
const ENABLED_KEY = "review_bench.gate.enabled"; // fallback 1
const ENABLED_DEF = 1;
const PREFIXES_KEY = "review_bench.gate.role_prefixes"; // fallback below
const PREFIXES_DEF = "build.review review. review- lead";
const FRESH_DAYS_KEY = "review_bench.gate.fresh_days"; // fallback 30
const FRESH_DAYS_DEF = 30;
const FRESH_DAYS_MAX = 3650;
// bin/review-bench.sh composes a prompt for these lanes only
// (bin/lib/review-bench-prompt.sh rb_prompt). A gated role maps to one of them
// for the 422 command: the role itself when it is a bench lane, else the first
// "<role prefix>=<lane>" pair of review_bench.gate.lane_map that matches, else
// LANE_DEF. A pair that names another lane is ignored.
const BENCH_LANES = new Set(["review.trivial", "review-intent"]);
const LANE_MAP_KEY = "review_bench.gate.lane_map"; // fallback below
const LANE_MAP_DEF = "lead=review-intent review-=review-intent";
const LANE_DEF = "review.trivial";
const REASON_MAX = 512;

export function benchLaneFor(byKey, role) {
  if (BENCH_LANES.has(role)) return role;
  const row = byKey.get(LANE_MAP_KEY);
  const raw = row && String(row.value).trim() ? String(row.value) : LANE_MAP_DEF;
  for (const pair of raw.split(/\s+/).filter(Boolean)) {
    const eq = pair.indexOf("=");
    if (eq <= 0) continue;
    const prefix = pair.slice(0, eq);
    const lane = pair.slice(eq + 1);
    if (BENCH_LANES.has(lane) && role.startsWith(prefix)) return lane;
  }
  return LANE_DEF;
}

const iso = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, "Z");

export async function reviewBenchGate(env, role, beforeLadder, newLadder, overrideReason, t) {
  const { byKey } = await settingsRows(env);
  if (intSetting(byKey, ENABLED_KEY, ENABLED_DEF, 0, 1) !== 1) return { ok: true, reason: null };

  const prefRow = byKey.get(PREFIXES_KEY);
  const prefRaw = prefRow && String(prefRow.value).trim() ? String(prefRow.value) : PREFIXES_DEF;
  const prefixes = prefRaw.split(/\s+/).filter(Boolean);
  if (!prefixes.some((p) => role.startsWith(p))) return { ok: true, reason: null };

  const before = Array.isArray(beforeLadder) ? beforeLadder : [];
  const newRungs = [];
  newLadder.forEach((rung, i) => {
    const was = before[i];
    if (!was || was.model !== rung.model) newRungs.push(rung);
  });
  if (newRungs.length === 0) return { ok: true, reason: null };

  const days = intSetting(byKey, FRESH_DAYS_KEY, FRESH_DAYS_DEF, 1, FRESH_DAYS_MAX);
  const nowMs = Date.parse(t);
  const since = iso((Number.isNaN(nowMs) ? Date.now() : nowMs) - days * 86400e3);

  const missing = [];
  const seen = new Set();
  for (const rung of newRungs) {
    if (seen.has(rung.model)) continue;
    seen.add(rung.model);
    const hit = await env.DB.prepare(BENCH_FRESH_SQL).bind(rung.model, since).first();
    if (!hit) missing.push(rung);
  }
  if (missing.length === 0) return { ok: true, reason: null };

  const text = typeof overrideReason === "string" ? overrideReason.trim() : "";
  if (text) return { ok: true, reason: `bench-override: ${text}`.slice(0, REASON_MAX) };

  const models = missing.map((r) => r.model);
  const command = `bin/review-bench.sh ${missing.map((r) => `--model ${r.model}@${r.runner}`).join(" ")} --lane ${benchLaneFor(byKey, role)}`;
  return {
    ok: false,
    response: json(422, {
      error: `no review-bench result in the last ${days} days for ${models.join(", ")}`,
      models,
      command,
      hint: "run the command, or send bench_override_reason to pass with a recorded reason",
    }),
  };
}
