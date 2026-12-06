// The COSTS period read (BH-9305, BH-9120.1). One loader for the COSTS period
// section and its period-report seam, so both send the same query to the
// worker route GET /api/costs/period (worker/jobs/src/routes/costs-period.js,
// reached through the /api/coord/ proxy). Nothing here builds SQL: the worker
// checks every param and answers 400 on a bad one.

import { csvHref } from './period.js';
import { seriesBucket } from './log-period.js';

export const COSTS_PERIOD_PATH = '/api/coord/costs/period';

// The CSV and table columns, in the worker's COLUMNS order. `sort` is true for
// the columns the worker can sort by (its sortParam allow list); the table
// sends only those as `sort`. `num` marks a numeric column.
export const COSTS_PERIOD_COLUMNS = Object.freeze([
  { key: 'ts', label: 'time', sort: true },
  { key: 'box', label: 'box', sort: false },
  { key: 'row_hash', label: 'row', sort: false },
  { key: 'project', label: 'project', sort: true },
  { key: 'ticket', label: 'ticket', sort: false },
  { key: 'run_id', label: 'run', sort: false },
  { key: 'stage', label: 'stage', sort: true },
  { key: 'model', label: 'model', sort: true },
  { key: 'input_toks', label: 'input toks', sort: true, num: true },
  { key: 'output_toks', label: 'output toks', sort: true, num: true },
  { key: 'cost_usd', label: 'cost', sort: true, num: true, unit: '$' }
].map(Object.freeze));

// The filters that have a value. An empty one is not sent.
const present = (o) => Object.fromEntries(Object.entries(o || {})
  .filter(([, v]) => v !== null && v !== undefined && v !== ''));

// loadCostsPeriod(api, period, {project, sort, dir, cursor, limit}) -> the
// route's answer {range, totals, previous, series, bucket, oldest, rows,
// next_cursor, archive}. `series` is the period's bucket, or one picked from
// the range length when the bucket is 'auto'. compare rides on the period.
export function loadCostsPeriod(api, period, opts = {}, nowMs = Date.now()) {
  const { project, sort, dir, cursor, limit } = opts;
  return api.periodGet(COSTS_PERIOD_PATH, {
    ...period,
    keep: present({ series: seriesBucket(period, nowMs), project, sort, dir, cursor, limit })
  });
}

// deltaOf(cur, prev) -> {abs, pct}: the change from the previous period. abs
// is null when either side is missing. pct is null when prev is 0 or missing:
// a change from nothing has no percent.
export function deltaOf(cur, prev) {
  const num = (v) => (typeof v === 'number' && Number.isFinite(v) ? v : null);
  const c = num(cur);
  const p = num(prev);
  if (c === null || p === null) return { abs: null, pct: null };
  return { abs: c - p, pct: p === 0 ? null : ((c - p) / Math.abs(p)) * 100 };
}

// The CSV of the whole filter: the contract's csvHref (period + format=csv)
// with the filters kept. The worker writes every row up to mc.period.csv_row_cap.
export function costsCsvHref(period, filters) {
  return csvHref(COSTS_PERIOD_PATH, { ...(period || {}), keep: present(filters) });
}
