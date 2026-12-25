// review-bench routes — BH-10224 (BH-10210.5): the review-bench results table.
//
// POST /api/review-bench/results {rows:[...]}: the box-side rb_post_results
// (bin/lib/review-bench-post.sh) records the scores one bin/review-bench.sh run
// computed, one row per (run_id, model, runner, lane). 1..post_rows_max rows.
// Every row is validated first: one bad row is a 400 that names the row and
// the field, and nothing is written. Then ONE batch of single-row INSERTs with
// ON CONFLICT(run_id, model, runner, lane) DO NOTHING (D1 allows 100 binds per
// statement, and a row has 19), so a re-post is a no-op. 200 {inserted, deduped}.
//
// GET /api/review-bench/results?model=&limit=: explicit columns, newest first,
// limit default and max from settings rows. With model: by run_at
// (idx_review_bench_results_model_run_at); without: by inserted_at
// (idx_review_bench_results_inserted_at).
//
// Both routes sit behind the main bearer (test/route-table.d/bh-10224-review-bench.txt).
// BENCH_FRESH_SQL is the bench gate's read (src/lib/review-bench-gate.js); it
// lives here with the other statements on this table so one EXPLAIN test
// (test/review-bench-results.bh-10224.test.js EX1) covers every read.
// Retention: src/routes/retention.d/bh-10224-review-bench.js.
import { d1Guarded, json } from "../lib/http.js";
import { MODEL_ROUTE_ROLE_RE, MODEL_ROUTE_RUNNERS } from "../lib/core.js";
import { settingsRows } from "../lib/settings-cache.js";
import { intSetting } from "./retention.js";

const COLS = "id, run_id, model, runner, lane, complete, cases, defect_cases, clean_cases, null_cells, "
  + "recall, false_block_rate, precision, f1, usd_per_review, s_per_review, timeouts, host, run_at, inserted_at";
export const RESULTS_BY_MODEL_SQL = `SELECT ${COLS} FROM review_bench_results WHERE model = ?1 ORDER BY run_at DESC LIMIT ?2`;
export const RESULTS_NEWEST_SQL = `SELECT ${COLS} FROM review_bench_results ORDER BY inserted_at DESC LIMIT ?1`;
export const BENCH_FRESH_SQL = "SELECT 1 AS ok FROM review_bench_results WHERE model = ?1 AND complete = 1 AND run_at >= ?2 LIMIT 1";
const INSERT_SQL = "INSERT INTO review_bench_results (run_id, model, runner, lane, complete, cases, defect_cases, "
  + "clean_cases, null_cells, recall, false_block_rate, precision, f1, usd_per_review, s_per_review, timeouts, host, "
  + "run_at, inserted_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19) "
  + "ON CONFLICT(run_id, model, runner, lane) DO NOTHING";

// Knobs: settings rows seeded by schema.d/202612190120-bh-10224-review-bench-results.sql.
// Each literal is the documented fallback of its row.
const POST_ROWS_MAX_KEY = "review_bench.results.post_rows_max"; // fallback 20
const POST_ROWS_MAX_DEF = 20;
const GET_LIMIT_DEFAULT_KEY = "review_bench.results.get_limit_default"; // fallback 50
const GET_LIMIT_DEFAULT_DEF = 50;
const GET_LIMIT_MAX_KEY = "review_bench.results.get_limit_max"; // fallback 200
const GET_LIMIT_MAX_DEF = 200;
const KNOB_CEILING = 1000; // a knob value above this is out of range and its fallback is used

const RUN_ID_RE = /^[0-9A-Za-z_.-]{1,64}$/;
const ISO_RE = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,3})?Z$/;
const COUNT_FIELDS = ["cases", "defect_cases", "clean_cases", "null_cells"];
const RATE_FIELDS = ["recall", "false_block_rate", "precision", "f1"];
const NONNEG_FIELDS = ["usd_per_review", "s_per_review"];

const isNum = (v) => typeof v === "number" && Number.isFinite(v);
const isCount = (v) => Number.isInteger(v) && v >= 0;
const isModel = (v) => typeof v === "string" && v.length >= 1 && v.length <= 256 && !/[\x00-\x1f\x7f]/.test(v);

// The first bad field of one row, or null.
function badField(r) {
  if (!r || typeof r !== "object" || Array.isArray(r)) return "row";
  if (typeof r.run_id !== "string" || !RUN_ID_RE.test(r.run_id)) return "run_id";
  if (!isModel(r.model)) return "model";
  if (!MODEL_ROUTE_RUNNERS.includes(r.runner)) return "runner";
  if (typeof r.lane !== "string" || r.lane.length > 128 || !MODEL_ROUTE_ROLE_RE.test(r.lane)) return "lane";
  if (r.complete !== 0 && r.complete !== 1) return "complete";
  for (const f of COUNT_FIELDS) if (!isCount(r[f])) return f;
  for (const f of RATE_FIELDS) if (r[f] != null && !(isNum(r[f]) && r[f] >= 0 && r[f] <= 1)) return f;
  for (const f of NONNEG_FIELDS) if (r[f] != null && !(isNum(r[f]) && r[f] >= 0)) return f;
  if (r.timeouts != null && !isCount(r.timeouts)) return "timeouts";
  if (r.host != null && !(typeof r.host === "string" && r.host.length <= 128)) return "host";
  if (typeof r.run_at !== "string" || !ISO_RE.test(r.run_at) || Number.isNaN(Date.parse(r.run_at))) return "run_at";
  return null;
}

const nul = (v) => (v === undefined ? null : v);

export const routes = [
  [
    "POST", "/api/review-bench/results",
    ({ env, t, body }) => d1Guarded("review_bench_results", async () => {
      const rows = body && body.rows;
      const { byKey } = await settingsRows(env);
      const max = intSetting(byKey, POST_ROWS_MAX_KEY, POST_ROWS_MAX_DEF, 1, KNOB_CEILING);
      if (!Array.isArray(rows) || rows.length === 0 || rows.length > max) {
        return json(400, { error: `rows must be an array of 1..${max} results`, field: "rows" });
      }
      for (let i = 0; i < rows.length; i++) {
        const field = badField(rows[i]);
        if (field) return json(400, { error: "invalid_field", row: i, field });
      }
      const stmts = rows.map((r) => env.DB.prepare(INSERT_SQL).bind(
        r.run_id, r.model, r.runner, r.lane, r.complete, r.cases, r.defect_cases, r.clean_cases, r.null_cells,
        nul(r.recall), nul(r.false_block_rate), nul(r.precision), nul(r.f1),
        nul(r.usd_per_review), nul(r.s_per_review), nul(r.timeouts), nul(r.host), r.run_at, t,
      ));
      const res = await env.DB.batch(stmts);
      const inserted = res.reduce((n, x) => n + Number((x && x.meta && x.meta.changes) || 0), 0);
      return json(200, { inserted, deduped: rows.length - inserted });
    }),
  ],
  [
    "GET", "/api/review-bench/results",
    ({ env, url }) => d1Guarded("review_bench_results", async () => {
      const model = url.searchParams.get("model");
      const rawLimit = url.searchParams.get("limit");
      if (model !== null && !isModel(model)) return json(400, { error: "invalid_field", field: "model" });
      if (rawLimit !== null && !/^\d{1,9}$/.test(rawLimit)) return json(400, { error: "invalid_field", field: "limit" });
      const { byKey } = await settingsRows(env);
      const cap = intSetting(byKey, GET_LIMIT_MAX_KEY, GET_LIMIT_MAX_DEF, 1, KNOB_CEILING);
      const def = Math.min(intSetting(byKey, GET_LIMIT_DEFAULT_KEY, GET_LIMIT_DEFAULT_DEF, 1, KNOB_CEILING), cap);
      const limit = rawLimit === null ? def : Math.max(1, Math.min(Number(rawLimit), cap));
      const res = model !== null
        ? await env.DB.prepare(RESULTS_BY_MODEL_SQL).bind(model, limit).all()
        : await env.DB.prepare(RESULTS_NEWEST_SQL).bind(limit).all();
      return json(200, { rows: res.results || [], limit, model });
    }),
  ],
];
