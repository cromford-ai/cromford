// ci-batches routes — BH-4971 (BH-4964.3): the per-merge-queue-batch CI cost
// ledger, one row per Harness CI run_id.
//
// Writer: bin/ci-batch-ledger.sh (hub lane), one PUT per batch run it reads.
// It GETs the window first and skips every run_id already here, so the ledger
// IS the lane's skip-set: the GET's `truncated` must be honest, or the lane
// would re-read recorded runs every tick. A run whose GitHub run_attempt is past
// the row's run_attempt is NOT skipped: the re-run is read and the row rewritten.
//
// The table ships in schema.sql, which bin/harness-sync.sh applies before
// `wrangler deploy`; both handlers are d1Guarded so an unapplied table answers
// 503 "ci_batches schema not applied", never a bodiless 500.

import { json, d1Guarded } from "../lib/http.js";
import { str } from "../lib/core.js";
import { bucketExpr, csvResponse } from "../lib/period.js";
import { cursorParam, encodeCursor, fillSeries } from "../lib/log-query.js";
import { readRangeRequest, previousRange, numbers, RANGE_ONLY } from "../lib/ci-util-range.js";

const INTS = ["selected", "total", "run_attempt", "wall_s", "billed_min"];
const STRS = ["head_ref", "head_sha", "mode", "escalation", "conclusion", "started_at", "completed_at"];
const STR_MAX = 512;
const LIMIT_DEFAULT = 500;
const LIMIT_MAX = 5000;
const SINCE_RE = /^\d{4}-\d{2}-\d{2}(T\d{2}:\d{2}:\d{2}Z)?$/;
const COLS = ["run_id", "repo", "head_ref", "head_sha", "mode", "selected", "total", "escalation",
  "conclusion", "run_attempt", "started_at", "completed_at", "wall_s", "billed_min", "as_of"];

const COLS_SQL = COLS.join(", ");
// The upsert. Built once from COLS: ?1..?15 in COLS order; the update sets
// every column but run_id from excluded.
const PUT_SQL = "INSERT INTO ci_batches (" + COLS_SQL + ") VALUES (" + COLS.map((_, i) => "?" + (i + 1)).join(", ") + ") " +
  "ON CONFLICT(run_id) DO UPDATE SET " + COLS.slice(1).map((c) => c + "=excluded." + c).join(", ");

// ── GET /api/ci-batches with a range (BH-9307, BH-9120.3) ────────────────
// Batches whose completed_at is in [from, to), optional repo, newest first,
// paged on a keyset cursor [completed_at, run_id] (never OFFSET). Every
// statement is fixed text joined with `+`; values are `?` binds in fragment
// order. Indexes: idx_ci_batches_completed_at, idx_ci_batches_repo_completed.
const CB_RANGE_ONLY = [...RANGE_ONLY, "cursor"];
const CB_FROM = " FROM ci_batches";
const CB_RANGE = " WHERE completed_at >= ? AND completed_at < ?";
const CB_REPO = " AND repo = ?";
const CB_AFTER = " AND (completed_at < ? OR (completed_at = ? AND run_id < ?))";
const CB_ORDER = " ORDER BY completed_at DESC, run_id DESC LIMIT ?";
const CB_TOTALS = "SELECT COUNT(*) AS total, COALESCE(SUM(billed_min),0) AS billed_min, " +
  "COALESCE(SUM(wall_s),0) AS wall_s, COALESCE(SUM(conclusion='failure'),0) AS failed";
const CB_OLDEST = "SELECT MIN(completed_at) AS oldest FROM ci_batches";
const CB_TOTAL_KEYS = ["total", "billed_min", "wall_s", "failed"];

async function ciBatchesRange(env, t, rr, repo, limit, cursor) {
  const { range, knobs } = rr;
  const where = CB_RANGE + (repo ? CB_REPO : "");
  const binds = (r) => (repo ? [r.from, r.to, repo] : [r.from, r.to]);
  if (rr.format === "csv") {
    // The whole filter, no cursor: the CSV equals the pages in order.
    // sql-ident-ok: COLS_SQL, CB_FROM, where and CB_ORDER are module-const SQL fragments with ? binds
    const res = await env.DB.prepare("SELECT " + COLS_SQL + CB_FROM + where + CB_ORDER)
      .bind(...binds(range), knobs.csv_row_cap + 1).all();
    return csvResponse(COLS, res.results || [], { cap: knobs.csv_row_cap, filename: "ci-batches-" + range.from + ".csv" });
  }
  const pageBinds = cursor ? [...binds(range), cursor[0], cursor[0], cursor[1]] : binds(range);
  // sql-ident-ok: COLS_SQL, CB_FROM, where, CB_AFTER and CB_ORDER are module-const SQL fragments with ? binds
  const reads = [env.DB.prepare("SELECT " + COLS_SQL + CB_FROM + where + (cursor ? CB_AFTER : "") + CB_ORDER)
    .bind(...pageBinds, limit + 1).all()];
  // sql-ident-ok: CB_TOTALS, CB_FROM and where are module-const SQL fragments with ? binds
  reads.push(env.DB.prepare(CB_TOTALS + CB_FROM + where).bind(...binds(range)).first());
  reads.push(env.DB.prepare(CB_OLDEST).first());
  if (rr.compare) {
    // sql-ident-ok: CB_TOTALS, CB_FROM and where are module-const SQL fragments with ? binds
    reads.push(env.DB.prepare(CB_TOTALS + CB_FROM + where).bind(...binds(previousRange(range))).first());
  }
  if (rr.series) {
    // sql-ident-ok: bucketExpr is one of 3 fixed fragments over the literal column completed_at; CB_FROM and where are module-const
    reads.push(env.DB.prepare("SELECT " + bucketExpr(rr.series.series, "completed_at") + " AS bucket, COALESCE(SUM(billed_min),0) AS n" + CB_FROM + where + " GROUP BY bucket")
      .bind(...binds(range)).all());
  }
  const res = await Promise.all(reads);
  const raw = res[0].results || [];
  const rows = raw.slice(0, limit);
  const last = rows[rows.length - 1];
  let i = 3;
  return json(200, {
    rows,
    as_of: t,
    truncated: raw.length > limit,
    next_cursor: raw.length > limit ? encodeCursor(last.completed_at, Number(last.run_id)) : null,
    range,
    totals: numbers(res[1], CB_TOTAL_KEYS),
    oldest: (res[2] && res[2].oldest) || null,
    previous: rr.compare ? numbers(res[i++], CB_TOTAL_KEYS) : null,
    series: rr.series ? fillSeries(rr.series.buckets, res[i++].results) : null,
  });
}

// null for absent, the number for a non-negative safe integer, undefined for
// anything else: a bad count is refused, never clamped to something plausible.
function countOrNull(v) {
  if (v === undefined || v === null) return null;
  return typeof v === "number" && Number.isSafeInteger(v) && v >= 0 ? v : undefined;
}

export const routes = [
  [
    "PUT", "/api/ci-batches",
    async ({ env, t, body }) => {
      const runId = body.run_id;
      if (typeof runId !== "number" || !Number.isSafeInteger(runId) || runId <= 0) {
        return json(400, { error: "run_id required" });
      }
      const repo = str(body.repo, 256);
      if (!repo) return json(400, { error: "repo required" });
      const row = { run_id: runId, repo };
      for (const f of INTS) {
        const n = countOrNull(body[f]);
        if (n === undefined) return json(400, { error: `${f} must be null or a non-negative integer` });
        row[f] = n;
      }
      for (const f of STRS) row[f] = str(body[f], STR_MAX);
      row.as_of = t;
      const binds = COLS.map((c) => row[c]);
      return d1Guarded("ci_batches", async () => {
        await env.DB.prepare(PUT_SQL).bind(...binds).run();
        return json(200, { ok: true, row });
      });
    },
  ],

  [
    "GET", "/api/ci-batches",
    async ({ env, url, t }) => {
      const repo = str(url.searchParams.get("repo"), 256);
      const since = url.searchParams.get("since");
      if (since !== null && since !== "" && !SINCE_RE.test(since)) {
        return json(400, { error: "since must be YYYY-MM-DD or YYYY-MM-DDTHH:MM:SSZ" });
      }
      const rawLimit = url.searchParams.get("limit");
      let limit = LIMIT_DEFAULT;
      if (rawLimit !== null) {
        limit = /^\d+$/.test(rawLimit) ? Number(rawLimit) : NaN;
        if (!(limit >= 1 && limit <= LIMIT_MAX)) return json(400, { error: "limit must be 1.." + LIMIT_MAX });
      }
      const rr = await readRangeRequest(env, url, t, CB_RANGE_ONLY);
      if (rr.err) return json(400, { error: rr.err });
      if (rr.range) {
        if (since !== null && since !== "") return json(400, { error: "since and from/to exclude each other" });
        const cursor = cursorParam(url.searchParams, "text", "num");
        if (cursor.err) return json(400, { error: cursor.err });
        return d1Guarded("ci_batches", () => ciBatchesRange(env, t, rr, repo, limit, cursor.v));
      }
      const where = [];
      const binds = [];
      if (repo) { binds.push(repo); where.push("repo=?" + binds.length); }
      if (since) { binds.push(since); where.push("completed_at >= ?" + binds.length); }
      // One past the limit, so `truncated` says the list really was cut.
      binds.push(limit + 1);
      return d1Guarded("ci_batches", async () => {
        // sql-ident-ok: COLS_SQL is a module const column list; where holds literal column=?N clauses
        const res = await env.DB.prepare(
          "SELECT " + COLS_SQL + " FROM ci_batches" + (where.length ? " WHERE " + where.join(" AND ") : "") + " " +
          "ORDER BY completed_at DESC, run_id DESC LIMIT ?" + binds.length
        ).bind(...binds).all();
        const rows = res.results || [];
        return json(200, { rows: rows.slice(0, limit), as_of: t, truncated: rows.length > limit });
      });
    },
  ],
];
