// The common range parse of the CI and UTIL report routes (BH-9307,
// BH-9120.3): GET /api/ci-health, /api/ci-batches,
// /api/queue-batch-minutes/daily and /api/utilization.
//
// A request with no from and no to is the route's old form: this file reads
// no table for it, and the route runs its old statements. A range request
// reads the mc.period.* knobs once, then validates every param before the
// route reads a table, so a 400 costs the one settings read only.
//
// Nothing here builds SQL. The params go to the log-query helpers
// (lib/log-query.js, BH-9308) and the contract's parseRange (lib/period.js).

import { parseRange, readPeriodKnobs } from "./period.js";
import { firstGiven, flagParam, formatParam, seriesParam } from "./log-query.js";

// The params only a range request takes. A route that pages adds "cursor".
export const RANGE_ONLY = Object.freeze(["series", "compare", "format"]);

const isoOf = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, "Z");

// readRangeRequest(env, url, t, rangeOnly) ->
//   {range: null}                      no from and no to; no table read
//   {err}                              a 400; at most the settings read ran
//   {knobs, range, series, compare, format}
// series is null or {series, buckets}; compare is a bool; format is null or
// "csv". `t` is the request clock (the open `to`).
export async function readRangeRequest(env, url, t, rangeOnly = RANGE_ONLY) {
  const sp = url.searchParams;
  if (!sp.has("from") && !sp.has("to")) {
    const needs = firstGiven(sp, rangeOnly);
    if (needs) return { err: `${needs} needs a from/to range` };
    return { range: null };
  }
  const knobs = await readPeriodKnobs(env);
  const range = parseRange(sp, knobs, Date.parse(t));
  if (range.error) return { err: range.error };
  const series = seriesParam(sp, range, knobs.max_buckets);
  if (series.err) return { err: series.err };
  const compare = flagParam(sp, "compare");
  if (compare.err) return { err: compare.err };
  const format = formatParam(sp);
  if (format.err) return { err: format.err };
  return { knobs, range, series: series.v, compare: compare.v, format: format.v };
}

// previousRange({from, to}) -> the range of the same length that ends at from.
export function previousRange(range) {
  const f = Date.parse(range.from);
  const t = Date.parse(range.to);
  return { from: isoOf(f - (t - f)), to: range.from };
}

// numbers(row, keys) -> {key: Number(row[key]) || 0}. For an aggregate row:
// COUNT is never null, and a SUM over no row is COALESCEd in the SQL, so a 0
// here is a measured 0.
export function numbers(row, keys) {
  const out = {};
  for (const k of keys) out[k] = Number((row || {})[k]) || 0;
  return out;
}
