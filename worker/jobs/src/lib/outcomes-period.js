// The range reads of the OUTCOMES screen (BH-9306, BH-9120.2): the four
// time-stamped GETs the Pages function /api/outcomes/summary fans out to.
//   GET /api/metrics/outcomes   outcome_metrics.created_at   idx_outcome_created
//   GET /api/ledger (list)      ledgers.updated_at           idx_ledgers_kind_updated
//   GET /api/metrics/pr-costs   the MERGE time, ledgers kind=merge updated_at,
//                               joined to pr_costs by its primary key
//   GET /api/metrics/burn       burn_days.day (a UTC date)   its primary key
//
// pr_costs is ranged by the merge time, not by pr_costs.updated_at: the cost
// rollup (bin/lib/jobs/cost.sh metric_pr_costs) re-posts every row on each
// run, so updated_at is the last rollup for every row and says nothing about
// when the PR landed.
//
// A request with no from and no to never reaches this file: the route runs
// its old statement. The params are parsed by lib/ci-util-range.js
// readRangeRequest (BH-9307), so a 400 costs the one settings read only.
//
// Every statement is fixed text joined with `+`; the range ends, kind, status,
// and the limit are `?` binds in the order the fragments name them. The one
// fragment that is not a module constant is bucketExpr(), which answers one
// of 3 fixed fragments over a literal column name.

import { json } from "./http.js";
import { bucketExpr, csvResponse } from "./period.js";
import { fillSeries } from "./log-query.js";
import { previousRange, numbers } from "./ci-util-range.js";

const isoDay = (ms) => new Date(ms).toISOString().slice(0, 10);

// One spec per table.
//   select    the page's SELECT list
//   from      the FROM part (with its join)
//   where(c)  the WHERE part; c is the route's context ({kind, status})
//   binds(r, c)  the binds of `where` for the range r
//   order     ORDER BY ... LIMIT ?
//   totals    the SELECT list of the totals row; totalKeys name its columns
//   bucketCol the time column of the series; seriesValue its aggregate
//   oldest(c) {sql, binds}: the oldest row the table still holds
//   csv       the CSV columns, in order
export const OUTCOMES_SPEC = Object.freeze({
  rowsKey: "outcomes",
  select: "SELECT *",
  from: " FROM outcome_metrics",
  where: () => " WHERE created_at >= ? AND created_at < ?",
  binds: (r) => [r.from, r.to],
  order: " ORDER BY created_at DESC, repo, pr LIMIT ?",
  // bad_prs: distinct PRs that were reverted or reopened, the "did not hold"
  // count. merged_then_red is shown beside it and is not part of it.
  totals: "SELECT COUNT(*) AS total, COUNT(DISTINCT pr) AS prs,"
    + " COUNT(DISTINCT CASE WHEN outcome IN ('reverted', 'reopened') THEN pr END) AS bad_prs,"
    + " COALESCE(SUM(outcome = 'reverted'), 0) AS reverted,"
    + " COALESCE(SUM(outcome = 'reopened'), 0) AS reopened,"
    + " COALESCE(SUM(outcome = 'merged_then_red'), 0) AS merged_then_red",
  totalKeys: ["total", "prs", "bad_prs", "reverted", "reopened", "merged_then_red"],
  bucketCol: "created_at",
  seriesValue: "COUNT(*)",
  oldest: () => ({ sql: "SELECT MIN(created_at) AS oldest FROM outcome_metrics", binds: [] }),
  csv: ["repo", "pr", "outcome", "day", "created_at", "repairs", "evidence"],
  file: () => "outcomes",
});

export const LEDGER_SPEC = Object.freeze({
  rowsKey: "ledgers",
  select: "SELECT *",
  from: " FROM ledgers",
  where: (c) => " WHERE kind = ? AND updated_at >= ? AND updated_at < ?" + (c.status ? " AND status = ?" : ""),
  binds: (r, c) => (c.status ? [c.kind, r.from, r.to, c.status] : [c.kind, r.from, r.to]),
  order: " ORDER BY updated_at DESC, key DESC LIMIT ?",
  totals: "SELECT COUNT(*) AS total, COALESCE(SUM(status = 'merged'), 0) AS merged",
  totalKeys: ["total", "merged"],
  bucketCol: "updated_at",
  seriesValue: "COUNT(*)",
  oldest: (c) => ({ sql: "SELECT MIN(updated_at) AS oldest FROM ledgers WHERE kind = ?", binds: [c.kind] }),
  csv: ["kind", "key", "status", "job_id", "actor", "created_at", "updated_at", "detail"],
  file: (c) => "ledger-" + c.kind,
});

export const PR_COSTS_SPEC = Object.freeze({
  rowsKey: "pr_costs",
  select: "SELECT p.*, l.updated_at AS merged_at",
  from: " FROM ledgers l JOIN pr_costs p ON p.pr_url = l.key",
  where: () => " WHERE l.kind = 'merge' AND l.updated_at >= ? AND l.updated_at < ?",
  binds: (r) => [r.from, r.to],
  order: " ORDER BY p.cost_usd DESC, p.pr_url LIMIT ?",
  totals: "SELECT COUNT(*) AS total, COALESCE(SUM(p.cost_usd), 0) AS cost_usd",
  totalKeys: ["total", "cost_usd"],
  bucketCol: "l.updated_at",
  seriesValue: "SUM(p.cost_usd)",
  oldest: () => ({ sql: "SELECT MIN(updated_at) AS oldest FROM ledgers WHERE kind = 'merge'", binds: [] }),
  csv: ["pr_url", "cost_usd", "merged_at", "input_toks", "output_toks", "cache_read", "cache_write",
    "auth_account", "stage_breakdown", "updated_at"],
  file: () => "pr-costs",
});

// burn_days.day is a UTC date. `to` is exclusive, so the last day is the day
// of (to - 1 ms): an open "today" range (00:00Z to now) holds today's row,
// and a range that ends at 00:00Z does not hold the day it ends on.
export const BURN_SPEC = Object.freeze({
  rowsKey: "burn_days",
  select: "SELECT *",
  from: " FROM burn_days",
  where: () => " WHERE day >= ? AND day <= ?",
  binds: (r) => [r.from.slice(0, 10), isoDay(Date.parse(r.to) - 1)],
  order: " ORDER BY day DESC LIMIT ?",
  totals: "SELECT COUNT(*) AS total, COALESCE(SUM(usd_equiv), 0) AS usd_equiv, COALESCE(SUM(api_calls), 0) AS api_calls",
  totalKeys: ["total", "usd_equiv", "api_calls"],
  bucketCol: "day",
  seriesValue: "SUM(usd_equiv)",
  oldest: () => ({ sql: "SELECT MIN(day) AS oldest FROM burn_days", binds: [] }),
  csv: ["day", "usd_equiv", "api_calls", "fresh_in", "output", "cache_read", "cache_write", "peak_cache_read", "avg_cache_read"],
  file: () => "burn-days",
});

// rangedRead(env, t, rr, spec, ctx, limit) -> a Response.
//   rr     the readRangeRequest answer {knobs, range, series, compare, format}
//   ctx    the route's context for spec.where / binds / oldest
//   limit  the page's row cap (the route's own clamp)
// format=csv: the page statement with LIMIT csv_row_cap + 1, through
// csvResponse. Else at most 5 statements, in parallel: page, totals, oldest,
// previous totals (compare=1) and the series (series=<bucket>).
export async function rangedRead(env, t, rr, spec, ctx, limit) {
  const { range, knobs } = rr;
  const where = spec.where(ctx);
  if (rr.format === "csv") {
    // sql-ident-ok: every part is a module-const fragment of the spec with ? binds
    const res = await env.DB.prepare(spec.select + spec.from + where + spec.order)
      .bind(...spec.binds(range, ctx), knobs.csv_row_cap + 1).all();
    return csvResponse(spec.csv, res.results || [],
      { cap: knobs.csv_row_cap, filename: spec.file(ctx) + "-" + range.from.slice(0, 10) + ".csv" });
  }
  const old = spec.oldest(ctx);
  // sql-ident-ok: every part is a module-const fragment of the spec with ? binds
  const reads = [env.DB.prepare(spec.select + spec.from + where + spec.order).bind(...spec.binds(range, ctx), limit).all()];
  // sql-ident-ok: spec.totals, spec.from and where are module-const fragments with ? binds
  reads.push(env.DB.prepare(spec.totals + spec.from + where).bind(...spec.binds(range, ctx)).first());
  reads.push(old.binds.length ? env.DB.prepare(old.sql).bind(...old.binds).first() : env.DB.prepare(old.sql).first());
  if (rr.compare) {
    // sql-ident-ok: spec.totals, spec.from and where are module-const fragments with ? binds
    reads.push(env.DB.prepare(spec.totals + spec.from + where).bind(...spec.binds(previousRange(range), ctx)).first());
  }
  if (rr.series) {
    // sql-ident-ok: bucketExpr is one of 3 fixed fragments over the spec's literal column; the rest are module-const
    reads.push(env.DB.prepare("SELECT " + bucketExpr(rr.series.series, spec.bucketCol) + " AS bucket, "
      + spec.seriesValue + " AS n" + spec.from + where + " GROUP BY bucket").bind(...spec.binds(range, ctx)).all());
  }
  const res = await Promise.all(reads);
  let i = 3;
  return json(200, {
    [spec.rowsKey]: res[0].results || [],
    as_of: t,
    range,
    totals: numbers(res[1], spec.totalKeys),
    oldest: (res[2] && res[2].oldest) || null,
    previous: rr.compare ? numbers(res[i++], spec.totalKeys) : null,
    series: rr.series ? fillSeries(rr.series.buckets, res[i++].results) : null,
  });
}
