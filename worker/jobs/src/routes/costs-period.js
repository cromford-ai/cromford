// costs-period route — GET /api/costs/period (BH-9305, BH-9120.1): the COSTS
// period report over the cost ledger. One range (from, to), an optional
// project, an optional series (hour|day|week), compare with the previous range
// of the same length, a server sort with a keyset cursor, and a CSV export.
//
// Both stores are read through lib/archive-read.js: a range older than the hot
// floor reads the archived rows too, and `oldest` is the first row either
// store still holds (it follows the archive retention).
//
// Order of work:
//   1. Two primary-key settings reads in parallel: the mc.period.* knobs and
//      mc.costs.period_page_rows.
//   2. Every param is validated. A bad param is a 400 with no ledger read.
//   3. archiveReach for the range (and the previous range when compare is on)
//      and archiveReach from the epoch for `oldest`, in parallel. These read
//      only the archived store's newest time, never the hot store.
//   4. totals, previous, series, page and oldest in ONE Promise.all. Each runs
//      the same SQL on the hot store and, when reached, on the archived store.
// A CSV is steps 1-3 plus one row read per store, LIMIT csv_row_cap + 1.
//
// Every value that goes into SQL TEXT comes from a fixed fragment (an
// allowlist entry or bucketExpr). User text is always a bind.

import { json } from "../lib/http.js";
import { parseRange, readPeriodKnobs, bucketExpr, csvResponse } from "../lib/period.js";
import {
  given, sortParam, orderBy, keysetClause, cursorParam, flagParam, formatParam,
  seriesParam, fillSeries, pageOut,
} from "../lib/log-query.js";
import {
  archiveReach, readHistory, mergeRows, mergeAggregate, mergeGroups, worstState,
} from "../lib/archive-read.js";

const TABLE = "cost_rows";
const EPOCH = "1970-01-01T00:00:00Z";

// Rows per page of the period table. Fallback 100; the value comes from the
// settings row mc.costs.period_page_rows (BH-9305). A row value outside
// 1..PAGE_ROWS_MAX is not valid and uses the fallback.
const PAGE_ROWS_KEY = "mc.costs.period_page_rows";
const PAGE_ROWS_FALLBACK = 100; // settings row mc.costs.period_page_rows
// The highest page size the row may set: the same cap as GET /api/jobs limit.
const PAGE_ROWS_MAX = 500;

// The row key of the ledger, the same text in both stores.
const ID = "(box || '/' || row_hash)";

// The sort allowlist: key -> a fixed SQL fragment. A nullable column sorts
// through COALESCE, so a NULL never breaks the keyset compare.
const SORT = {
  ts: { col: "ts", type: "text" },
  cost_usd: { col: "COALESCE(cost_usd, 0)", type: "num" },
  project: { col: "COALESCE(project, '')", type: "text" },
  model: { col: "COALESCE(model, '')", type: "text" },
  stage: { col: "COALESCE(stage, '')", type: "text" },
  input_toks: { col: "COALESCE(input_toks, 0)", type: "num" },
  output_toks: { col: "COALESCE(output_toks, 0)", type: "num" },
};

// The table and CSV columns, in order.
export const COLUMNS = ["ts", "box", "row_hash", "project", "ticket", "run_id", "stage", "model",
  "input_toks", "output_toks", "cost_usd"];

// The four ledger statements. Totals and previous share one text.
const totalsSql = (where) =>
  // sql-ident-ok: `where` is rangeWhere(): fixed fragments with ?N binds
  "SELECT COUNT(*) AS calls, SUM(cost_usd) AS usd, SUM(input_toks) AS input_toks, SUM(output_toks) AS output_toks FROM cost_rows " + where;
const seriesSql = (bucket, where) =>
  // sql-ident-ok: bucketExpr is one of 3 fixed fragments over the literal ts column; `where` as above
  "SELECT " + bucketExpr(bucket, "ts") + " AS bucket, SUM(cost_usd) AS n FROM cost_rows " + where + " GROUP BY bucket";
const pageSql = (sort, where, limitBind) =>
  // sql-ident-ok: sort.col is a SORT allowlist fragment, ID a constant, `where` fixed fragments, limitBind a ?N index
  "SELECT ts, box, row_hash, project, ticket, run_id, stage, model, input_toks, output_toks, cost_usd, " + ID + " AS id, "
    + sort.col + " AS sort_v FROM cost_rows " + where + " ORDER BY " + orderBy(sort, ID) + " LIMIT ?" + limitBind;
const OLDEST_SQL = "SELECT MIN(ts) AS m FROM cost_rows";

// `WHERE ts >= ?1 AND ts < ?2 [AND project = ?3] [AND <keyset>]`.
function rangeWhere(project, keyset) {
  const parts = ["ts >= ?1", "ts < ?2"];
  if (project) parts.push("project = ?3");
  if (keyset) parts.push(keyset);
  return "WHERE " + parts.join(" AND ");
}

const TOTALS_SPEC = { calls: "sum", usd: "sum", input_toks: "sum", output_toks: "sum" };

const bad = (error) => json(400, { error });

// readPageRows(env) -> the page size, from its settings row or the fallback.
// One primary-key read. A D1 error is thrown to the router.
export async function readPageRows(env) {
  const r = await env.DB.prepare("SELECT value FROM settings WHERE key = ?1").bind(PAGE_ROWS_KEY).first();
  const v = r && r.value !== null && r.value !== undefined ? String(r.value).trim() : "";
  if (!/^\d+$/.test(v)) return PAGE_ROWS_FALLBACK;
  const n = Number(v);
  return n >= 1 && n <= PAGE_ROWS_MAX ? n : PAGE_ROWS_FALLBACK;
}

const isoOf = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, "Z");
const num = (v) => (v === null || v === undefined ? null : Number(v));

// The JS order of the page statement's ORDER BY: sort_v, then id, both in dir.
function rowCompare(sort) {
  const sign = sort.dir === "asc" ? 1 : -1;
  const cmp = (a, b) => (a < b ? -1 : a > b ? 1 : 0);
  return (a, b) => sign * (cmp(a.sort_v, b.sort_v) || cmp(a.id, b.id));
}

const totalsOut = (r) => ({
  calls: Number((r && r.calls) || 0),
  usd: num(r && r.usd),
  input_toks: num(r && r.input_toks),
  output_toks: num(r && r.output_toks),
});

// Drop the two helper columns of the page statement that are not row data.
function rowOut(r) {
  const { sort_v: _s, ...rest } = r;
  return rest;
}

async function costsPeriod({ env, url, t }) {
  const sp = url.searchParams;
  const [knobs, pageRows] = await Promise.all([readPeriodKnobs(env), readPageRows(env)]);

  const range = parseRange(sp, knobs, Date.parse(t));
  if (range === null) return bad("from is required");
  if (range.error) return bad(range.error);
  const series = seriesParam(sp, range, knobs.max_buckets);
  if (series.err) return bad(series.err);
  const compare = flagParam(sp, "compare");
  if (compare.err) return bad(compare.err);
  const sort = sortParam(sp, SORT, "ts");
  if (sort.err) return bad(sort.err);
  const cursor = cursorParam(sp, sort.type, "text");
  if (cursor.err) return bad(cursor.err);
  const format = formatParam(sp);
  if (format.err) return bad(format.err);
  let limit = pageRows;
  if (given(sp, "limit")) {
    const raw = sp.get("limit").trim();
    if (!/^\d+$/.test(raw) || Number(raw) < 1 || Number(raw) > pageRows) {
      return bad(`limit must be an integer 1..${pageRows} (mc.costs.period_page_rows)`);
    }
    limit = Number(raw);
  }
  const project = given(sp, "project") ? sp.get("project").trim() : null;

  const fromMs = Date.parse(range.from), toMs = Date.parse(range.to);
  const prev = { from: isoOf(fromMs - (toMs - fromMs)), to: range.from };
  const earliest = compare.v ? prev.from : range.from;
  const csv = format.v === "csv";
  const [reach, oldestReach] = await Promise.all([
    archiveReach(env, { table: TABLE, since: earliest, now: t }),
    csv ? null : archiveReach(env, { table: TABLE, since: EPOCH, now: t }),
  ]);

  const binds = (r) => (project ? [r.from, r.to, project] : [r.from, r.to]);
  const where = rangeWhere(project, null);
  const read = (sql, b, method = "all", r = reach, since = earliest) =>
    readHistory(env, { table: TABLE, since, now: t, hot: { sql, binds: b }, method, reach: r });
  const pageCompare = rowCompare(sort);
  const mergePage = (h, cap) => mergeRows(h.hot.results || [], h.archive && (h.archive.results || []), {
    key: (r) => r.id, compare: pageCompare, limit: cap,
  });

  if (csv) {
    const b = binds(range);
    const h = await read(pageSql(sort, where, b.length + 1), [...b, knobs.csv_row_cap + 1]);
    const rows = mergePage(h, knobs.csv_row_cap + 1);
    return csvResponse(COLUMNS, rows, {
      cap: knobs.csv_row_cap,
      filename: `costs-${range.from.slice(0, 10)}-${range.to.slice(0, 10)}.csv`,
    });
  }

  // The page: the keyset after the cursor row, then LIMIT limit+1.
  const b = binds(range);
  let pageBinds = b, pageWhere = where;
  if (cursor.v !== null) {
    pageWhere = rangeWhere(project, keysetClause(sort, ID, b.length + 1));
    pageBinds = [...b, cursor.v[0], cursor.v[1]];
  }
  const pageQ = pageSql(sort, pageWhere, pageBinds.length + 1);

  const [tot, prv, ser, page, old] = await Promise.all([
    read(totalsSql(where), b, "first"),
    compare.v ? read(totalsSql(where), binds(prev), "first") : null,
    series.v ? read(seriesSql(series.v.series, where), b) : null,
    read(pageQ, [...pageBinds, limit + 1]),
    read(OLDEST_SQL, [], "first", oldestReach, EPOCH),
  ]);

  const states = [tot, prv, ser, page, old].filter(Boolean).map((h) => h.state);
  const totals = totalsOut(mergeAggregate(tot.hot, tot.archive, TOTALS_SPEC));
  const previous = prv ? totalsOut(mergeAggregate(prv.hot, prv.archive, TOTALS_SPEC)) : null;
  let seriesOut = null;
  if (ser) {
    const merged = mergeGroups(ser.hot.results || [], ser.archive && (ser.archive.results || []), {
      by: ["bucket"], spec: { n: "sum" }, pickBy: "bucket", limit: Infinity,
      compare: (x, y) => (x.bucket < y.bucket ? -1 : x.bucket > y.bucket ? 1 : 0),
    });
    seriesOut = fillSeries(series.v.buckets, merged.rows);
  }
  const p = pageOut(mergePage(page, limit + 1), limit, { ...sort, key: "sort_v" }, "text");
  const oldest = mergeAggregate(old.hot, old.archive, { m: "min" });

  return json(200, {
    range: { from: range.from, to: range.to },
    project,
    totals,
    previous,
    series: seriesOut,
    bucket: series.v ? series.v.series : null,
    oldest: (oldest && oldest.m) || null,
    rows: p.rows.map(rowOut),
    next_cursor: p.next_cursor,
    page_rows: limit,
    archive: worstState(states),
    as_of: t,
  });
}

export const routes = [
  ["GET", "/api/costs/period", costsPeriod],
];
