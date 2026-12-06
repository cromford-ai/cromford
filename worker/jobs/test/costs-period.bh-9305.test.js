// BH-9305 (BH-9120.1): GET /api/costs/period, the COSTS period report.
//
// Every case drives the REAL worker.fetch over an in-memory node:sqlite D1
// (the jobs schema), with the clock pinned. Each case seeds its own rows in
// its own database with box ids unique to the case, so the cases share no
// data and run in any order. The archived store copies the archive shape of
// test/archive-readers.bh-6779.test.js (hot columns, archived_at, the hot key
// as primary key, idx_cost_rows_ts).
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb, d1 } from './lib/d1-sqlite.bh-1030.js';
import { plan, fullScans, capturingD1 } from './lib/d1-volume.bh-6727.js';

const SECRET = 'test-secret-fixture';
const NOW_MS = Date.parse('2026-11-15T12:00:00Z');
const DAY = 86400e3;
const iso = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, 'Z');
const ago = (days) => iso(NOW_MS - days * DAY);
const close = (a, b, msg) => assert.ok(
  (a === null && b === null) || (a !== null && b !== null && Math.abs(a - b) < 1e-9), `${msg}: ${a} != ${b}`);

// ── stores ────────────────────────────────────────────────────────────────
async function hotStore() {
  const o = await openDb();
  assert.ok(o, 'node:sqlite is required');
  return o.db;
}
async function archStore() {
  const { DatabaseSync } = await import('node:sqlite');
  const hot = await hotStore();
  const db = new DatabaseSync(':memory:');
  const cols = hot.prepare('PRAGMA table_info(cost_rows)').all().map((c) => `${c.name} ${c.type || ''}`.trim());
  db.exec(`CREATE TABLE cost_rows (${cols.join(', ')}, archived_at TEXT NOT NULL, PRIMARY KEY (box, row_hash))`);
  db.exec('CREATE INDEX idx_cost_rows_ts ON cost_rows(ts)');
  return db;
}

// row(box, hash, ts, {project, cost, inT, outT, ticket, stage, model})
const COLS = ['box', 'row_hash', 'line_no', 'ts', 'project', 'stage', 'runner', 'model', 'ticket', 'run_id',
  'cost_usd', 'input_toks', 'output_toks', 'inserted_at'];
let line = 0;
const row = (box, hash, ts, o = {}) => [box, hash, ++line, ts, o.project === undefined ? 'alpha' : o.project,
  o.stage || 'execute', 'claude', o.model || 'm-a', o.ticket === undefined ? 'BH-1' : o.ticket, `run-${hash}`,
  o.cost === undefined ? 1 : o.cost, o.inT === undefined ? 100 : o.inT, o.outT === undefined ? 10 : o.outT, ts];
function ins(db, rows, archived = false) {
  const cols = archived ? [...COLS, 'archived_at'] : COLS;
  const st = db.prepare(`INSERT INTO cost_rows (${cols.join(',')}) VALUES (${cols.map(() => '?').join(',')})`);
  for (const r of rows) st.run(...(archived ? [...r, iso(NOW_MS)] : r));
}
const setKnob = (db, key, value) => db.prepare(
  "INSERT OR REPLACE INTO settings (key,value,note,actor,updated_at) VALUES (?,?,'test','test',?)").run(key, value, iso(NOW_MS));

// The archived binding with a spy: every prepare() is counted and logged.
function spyArchive(db, { fail = null } = {}) {
  const inner = db ? d1(db) : null;
  const spy = { calls: 0, log: [] };
  spy.binding = {
    prepare(sql) {
      spy.calls += 1;
      const entry = { sql, binds: [] };
      spy.log.push(entry);
      if (fail) throw new Error(fail);
      const s = inner.prepare(sql);
      const api = {
        bind(...v) { entry.binds = v; s.bind(...v); return api; },
        first: (c) => s.first(c),
        all: () => s.all(),
        run: () => s.run(),
      };
      return api;
    },
  };
  return spy;
}
// The hot binding with a log of every statement, in the order it runs.
function spyHot(db) {
  const log = [];
  return { log, binding: capturingD1(db, log) };
}

// ── the real worker ──────────────────────────────────────────────────────
const pinned = new WeakSet();
async function req(t, env, qs) {
  if (!pinned.has(t)) { t.mock.timers.enable({ apis: ['Date'], now: NOW_MS }); pinned.add(t); }
  const res = await worker.fetch(new Request(`https://jobs.test/api/costs/period${qs}`, {
    headers: { authorization: `Bearer ${SECRET}` },
  }), { HARNESS_SECRET: SECRET, ...env });
  const text = await res.text();
  let body = null;
  try { body = JSON.parse(text); } catch { /* CSV */ }
  return { status: res.status, body, text, type: res.headers.get('content-type') || '' };
}
async function ok(t, env, qs) {
  const r = await req(t, env, qs);
  assert.equal(r.status, 200, `${qs}: ${r.text.slice(0, 300)}`);
  return r.body;
}
const q = (o) => `?${new URLSearchParams(o).toString()}`;
const ids = (rows) => rows.map((r) => `${r.box}/${r.row_hash}`);

// Walk every page by cursor. Returns the pages.
async function walk(t, env, params) {
  const pages = [];
  let cursor = null;
  for (let i = 0; i < 50; i++) {
    const b = await ok(t, env, q({ ...params, ...(cursor ? { cursor } : {}) }));
    pages.push(b);
    if (!b.next_cursor) break;
    cursor = b.next_cursor;
  }
  return pages;
}

// RFC 4180 lines of the route's CSV (no field in these fixtures is quoted).
const csvLines = (text) => text.split('\r\n').filter((l) => l !== '');

// ═══════════════════════════════ C1 ══════════════════════════════════════
test('C1: only rows in [from, to) are read; totals equal the in-range sums; to is exclusive', async (t) => {
  const db = await hotStore();
  const from = '2026-10-01T00:00:00Z', to = '2026-10-31T00:00:00Z';
  ins(db, [
    row('c1-a', 'h1', from, { cost: 1.5, inT: 10, outT: 1 }),             // at from: in
    row('c1-a', 'h2', '2026-10-15T08:00:00Z', { cost: 2.25, inT: 20, outT: 2 }),
    row('c1-a', 'h3', '2026-10-30T23:59:59Z', { cost: null, inT: 30, outT: 3 }), // unpriced, in
    row('c1-a', 'h4', to, { cost: 100 }),                                  // at to: out
    row('c1-a', 'h5', '2026-09-30T23:59:59Z', { cost: 200 }),              // before: out
    row('c1-a', 'h6', '2026-11-05T00:00:00Z', { cost: 300 }),              // after: out
  ]);
  const b = await ok(t, { DB: d1(db) }, q({ from, to }));
  assert.deepEqual(b.range, { from, to });
  assert.deepEqual(ids(b.rows).sort(), ['c1-a/h1', 'c1-a/h2', 'c1-a/h3']);
  assert.equal(b.totals.calls, 3);
  close(b.totals.usd, 3.75, 'usd');
  assert.equal(b.totals.input_toks, 60);
  assert.equal(b.totals.output_toks, 6);
  assert.equal(b.previous, null, 'no compare, no previous');
  assert.equal(b.series, null, 'no series asked');
  assert.equal(b.next_cursor, null);
  assert.equal(b.archive, 'unbound');
  assert.equal(b.oldest, '2026-09-30T23:59:59Z', 'oldest is the first row of the whole store');
  // The default sort is ts desc.
  assert.deepEqual(ids(b.rows), ['c1-a/h3', 'c1-a/h2', 'c1-a/h1']);
  // A project filter is a bind.
  ins(db, [row('c1-b', 'p1', '2026-10-10T00:00:00Z', { project: 'bravo', cost: 7 })]);
  const pb = await ok(t, { DB: d1(db) }, q({ from, to, project: 'bravo' }));
  assert.deepEqual(ids(pb.rows), ['c1-b/p1']);
  assert.equal(pb.totals.calls, 1);
});

// ═══════════════════════════════ C2 ══════════════════════════════════════
test('C2: series=day and series=week give one entry per bucket; weeks start Monday; an empty bucket is null', async (t) => {
  const db = await hotStore();
  // 2026-11-04 is a Wednesday. Week buckets: Mon 2026-11-02, Mon 2026-11-09.
  const from = '2026-11-04T00:00:00Z', to = '2026-11-14T00:00:00Z';
  ins(db, [
    row('c2', 'a', '2026-11-04T01:00:00Z', { cost: 1 }),
    row('c2', 'b', '2026-11-04T23:00:00Z', { cost: 2 }),
    row('c2', 'c', '2026-11-08T12:00:00Z', { cost: 4 }),  // Sunday: still week 2026-11-02
    row('c2', 'd', '2026-11-09T00:00:00Z', { cost: 8 }),  // Monday: week 2026-11-09
    row('c2', 'e', '2026-11-14T00:00:00Z', { cost: 99 }), // at to: out
    row('c2', 'f', '2026-11-03T23:59:59Z', { cost: 99 }), // before from: out
  ]);
  const d = await ok(t, { DB: d1(db) }, q({ from, to, series: 'day' }));
  assert.equal(d.bucket, 'day');
  assert.equal(d.series.length, 10, 'one entry per day');
  assert.deepEqual(d.series.map((s) => s.bucket), Array.from({ length: 10 }, (_, i) => `2026-11-${String(4 + i).padStart(2, '0')}`));
  const byDay = Object.fromEntries(d.series.map((s) => [s.bucket, s.value]));
  assert.equal(byDay['2026-11-04'], 3);
  assert.equal(byDay['2026-11-08'], 4);
  assert.equal(byDay['2026-11-09'], 8);
  assert.equal(byDay['2026-11-05'], null, 'an empty bucket is null, never 0');
  assert.equal(byDay['2026-11-13'], null);

  const w = await ok(t, { DB: d1(db) }, q({ from, to, series: 'week' }));
  assert.deepEqual(w.series, [{ bucket: '2026-11-02', value: 7 }, { bucket: '2026-11-09', value: 8 }]);
});

// ═══════════════════════════════ C3w ═════════════════════════════════════
test('C3w: sort=cost_usd desc over 3 pages equals the global ORDER BY of every in-range row', async (t) => {
  const db = await hotStore();
  const from = ago(10), to = iso(NOW_MS);
  const costs = [5, 1, 9, 3, 3, null, 7, 2, 9];
  ins(db, costs.map((c, i) => row('c3', `r${i}`, ago(9 - i), { cost: c })));
  ins(db, [row('c3', 'out', ago(20), { cost: 1000 })]);
  const pages = await walk(t, { DB: d1(db) }, { from, to, sort: 'cost_usd', dir: 'desc', limit: '3' });
  assert.equal(pages.length, 3);
  const got = pages.flatMap((p) => p.rows);
  const want = costs.map((c, i) => ({ id: `c3/r${i}`, v: c ?? 0 }))
    .sort((a, b) => (b.v - a.v) || (a.id < b.id ? 1 : a.id > b.id ? -1 : 0)).map((x) => x.id);
  assert.deepEqual(ids(got), want, 'the whole set is sorted, not one page');
  assert.ok(got.every((r) => !('sort_v' in r)), 'the helper column is not in the answer');
  // asc over the same rows is the reverse.
  const asc = (await walk(t, { DB: d1(db) }, { from, to, sort: 'cost_usd', dir: 'asc', limit: '3' })).flatMap((p) => p.rows);
  assert.deepEqual(ids(asc), [...want].reverse());
});

// ═══════════════════════════════ C4 ══════════════════════════════════════
test('C4: compare=1 gives previous = the sums of the previous range of the same length', async (t) => {
  const db = await hotStore();
  const from = '2026-10-11T00:00:00Z', to = '2026-10-21T00:00:00Z'; // previous: 10-01 .. 10-11
  ins(db, [
    row('c4', 'n1', '2026-10-12T00:00:00Z', { cost: 4, inT: 1, outT: 1 }),
    row('c4', 'n2', '2026-10-20T00:00:00Z', { cost: 6, inT: 1, outT: 1 }),
    row('c4', 'p1', '2026-10-01T00:00:00Z', { cost: 1.5, inT: 5, outT: 2 }), // previous: in (at prev from)
    row('c4', 'p2', '2026-10-10T23:00:00Z', { cost: 0.5, inT: 5, outT: 2 }), // previous: in
    row('c4', 'p3', '2026-09-30T23:00:00Z', { cost: 50 }),                    // before previous: out
  ]);
  const b = await ok(t, { DB: d1(db) }, q({ from, to, compare: '1' }));
  assert.equal(b.totals.calls, 2);
  close(b.totals.usd, 10, 'totals usd');
  assert.deepEqual(b.previous, { calls: 2, usd: 2, input_toks: 10, output_toks: 4 });
  const off = await ok(t, { DB: d1(db) }, q({ from, to }));
  assert.equal(off.previous, null);
});

// ═══════════════════════════════ C5 ══════════════════════════════════════
test('C5: the CSV equals the union of the 3 table pages for the same filter; raw numbers; truncation at the cap', async (t) => {
  const db = await hotStore();
  const from = ago(10), to = iso(NOW_MS);
  ins(db, Array.from({ length: 9 }, (_, i) => row('c5', `r${i}`, ago(9 - i), { project: 'alpha', cost: 0.125 * (i + 1), inT: 1000 + i })));
  ins(db, [row('c5', 'other', ago(3), { project: 'bravo' }), row('c5', 'old', ago(30), { project: 'alpha' })]);
  const env = { DB: d1(db) };
  const filter = { from, to, project: 'alpha', sort: 'cost_usd', dir: 'asc' };
  const pages = await walk(t, env, { ...filter, limit: '3' });
  assert.equal(pages.length, 3);
  const tableRows = pages.flatMap((p) => p.rows);

  const r = await req(t, env, q({ ...filter, format: 'csv' }));
  assert.equal(r.status, 200);
  assert.match(r.type, /^text\/csv/);
  const lines = csvLines(r.text);
  const header = lines[0].split(',');
  assert.deepEqual(header, ['ts', 'box', 'row_hash', 'project', 'ticket', 'run_id', 'stage', 'model', 'input_toks', 'output_toks', 'cost_usd']);
  const csvRows = lines.slice(1).map((l) => Object.fromEntries(l.split(',').map((v, i) => [header[i], v])));
  assert.equal(csvRows.length, 9);
  assert.deepEqual(csvRows.map((c) => `${c.box}/${c.row_hash}`), ids(tableRows), 'same rows, same order');
  csvRows.forEach((c, i) => {
    assert.equal(c.cost_usd, String(tableRows[i].cost_usd), 'raw number, not formatted');
    assert.equal(c.input_toks, String(tableRows[i].input_toks));
  });
  assert.ok(!r.text.includes('# truncated'));

  setKnob(db, 'mc.period.csv_row_cap', '5');
  const cut = await req(t, env, q({ ...filter, format: 'csv' }));
  const cl = csvLines(cut.text);
  assert.equal(cl.length, 1 + 5 + 1);
  assert.equal(cl[cl.length - 1], '# truncated at 5');
});

// ═══════════════════════════════ C7 ══════════════════════════════════════
test('C7: an empty range gives calls 0, usd null and every series value null', async (t) => {
  const db = await hotStore();
  ins(db, [row('c7', 'x', ago(40))]);
  const b = await ok(t, { DB: d1(db) }, q({ from: ago(10), to: iso(NOW_MS), series: 'day', compare: '1' }));
  assert.equal(b.totals.calls, 0);
  assert.equal(b.totals.usd, null, 'nothing priced is null, never 0');
  assert.deepEqual(b.rows, []);
  assert.equal(b.next_cursor, null);
  assert.ok(b.series.length >= 10);
  assert.ok(b.series.every((s) => s.value === null), 'every bucket is a gap');
  assert.equal(b.previous.calls, 0);
});

// ═══════════════════════════════ C8 ══════════════════════════════════════
// 30 rows over 120 days; the 18 older than 50 days are archived.
const SPLIT = Array.from({ length: 30 }, (_, i) =>
  row('c8', `s${i}`, iso(NOW_MS - i * 4 * DAY - 3600e3), { project: i % 2 ? 'alpha' : 'bravo', cost: 0.5 * (i + 1), inT: i, outT: 1 }));
async function split({ dup = false } = {}) {
  const all = await hotStore(); ins(all, SPLIT);
  const hot = await hotStore(); ins(hot, SPLIT.slice(0, 12));
  if (dup) ins(hot, [SPLIT[20]]);
  const arch = await archStore(); ins(arch, SPLIT.slice(12), true);
  return { all, hot, arch };
}

test('C8: the archived store is read through archive-read: unbound, split, unreadable, last day', async (t) => {
  const params = { from: ago(120), to: iso(NOW_MS), series: 'week', sort: 'cost_usd', dir: 'desc', limit: '50' };
  // Unbound: the hot answer, archive:'unbound'.
  {
    const s = await split();
    const b = await ok(t, { DB: d1(s.hot) }, q(params));
    assert.equal(b.archive, 'unbound');
    assert.equal(b.rows.length, 12);
  }
  // Split stores: rows, totals and series equal the all-hot answer.
  {
    const s = await split();
    const want = await ok(t, { DB: d1(s.all) }, q(params));
    const spy = spyArchive(s.arch);
    const got = await ok(t, { DB: d1(s.hot), ARCHIVE: spy.binding }, q(params));
    assert.equal(got.archive, 'read');
    assert.deepEqual(ids(got.rows), ids(want.rows));
    assert.equal(got.rows.length, 30);
    assert.ok(got.rows.every((r) => !('archived_at' in r)));
    assert.equal(got.totals.calls, want.totals.calls);
    close(got.totals.usd, want.totals.usd, 'usd');
    assert.equal(got.totals.input_toks, want.totals.input_toks);
    assert.deepEqual(got.series, want.series);
    assert.ok(spy.log.some((e) => /GROUP BY bucket/.test(e.sql)), 'the series read ran on the archived store');
  }
  // A row in both stores appears once in rows.
  {
    const s = await split({ dup: true });
    const want = await ok(t, { DB: d1(s.all) }, q(params));
    const got = await ok(t, { DB: d1(s.hot), ARCHIVE: spyArchive(s.arch).binding }, q(params));
    assert.deepEqual(ids(got.rows), ids(want.rows), 'the duplicate appears once');
  }
  // An archived store that throws: 200, the hot answer, unreadable.
  {
    const s = await split();
    const hotOnly = await ok(t, { DB: d1(s.hot) }, q(params));
    const got = await ok(t, { DB: d1(s.hot), ARCHIVE: spyArchive(s.arch, { fail: 'D1_ERROR: boom' }).binding }, q(params));
    assert.equal(got.archive, 'unreadable');
    assert.deepEqual(ids(got.rows), ids(hotOnly.rows));
    assert.deepEqual(got.totals, hotOnly.totals);
  }
  // A range in the last day: no range statement reaches the archived store.
  // Only `oldest` asks it (its newest time, then its MIN).
  {
    const s = await split();
    const spy = spyArchive(s.arch);
    const got = await ok(t, { DB: d1(s.hot), ARCHIVE: spy.binding }, q({ from: iso(NOW_MS - 12 * 3600e3), to: iso(NOW_MS) }));
    assert.equal(got.totals.calls, 1);
    assert.ok(spy.log.every((e) => !/ts >= \?1/.test(e.sql)), `range read on the archived store: ${JSON.stringify(spy.log.map((e) => e.sql))}`);
    assert.ok(spy.log.length <= 2, `archive calls: ${spy.log.length}`);
  }
});

// ═══════════════════════════════ C9 ══════════════════════════════════════
test('C9: oldest is the archived MIN when the archived store holds older rows, else the hot MIN', async (t) => {
  const s = await split();
  const qs = q({ from: ago(5), to: iso(NOW_MS) });
  const withArch = await ok(t, { DB: d1(s.hot), ARCHIVE: spyArchive(s.arch).binding }, qs);
  assert.equal(withArch.oldest, SPLIT[29][3]);
  const hotOnly = await ok(t, { DB: d1(s.hot) }, qs);
  assert.equal(hotOnly.oldest, SPLIT[11][3]);
  const empty = await ok(t, { DB: d1(await hotStore()) }, qs);
  assert.equal(empty.oldest, null);
});

// ═══════════════════════════════ P1 ══════════════════════════════════════
test('P1: mc.costs.period_page_rows sets the page size; 0 or junk uses the fallback 100', async (t) => {
  const db = await hotStore();
  ins(db, Array.from({ length: 7 }, (_, i) => row('p1', `r${i}`, ago(1 + i))));
  const params = q({ from: ago(10), to: iso(NOW_MS) });
  setKnob(db, 'mc.costs.period_page_rows', '3');
  const three = await ok(t, { DB: d1(db) }, params);
  assert.equal(three.page_rows, 3);
  assert.equal(three.rows.length, 3);
  assert.ok(three.next_cursor, 'a next page exists');
  // A limit over the page size is refused.
  assert.equal((await req(t, { DB: d1(db) }, `${params}&limit=4`)).status, 400);
  for (const v of ['0', 'abc', '501']) {
    setKnob(db, 'mc.costs.period_page_rows', v);
    const b = await ok(t, { DB: d1(db) }, params);
    assert.equal(b.page_rows, 100, `value ${v}`);
    assert.equal(b.rows.length, 7);
    assert.equal(b.next_cursor, null);
  }
  db.prepare("DELETE FROM settings WHERE key='mc.costs.period_page_rows'").run();
  assert.equal((await ok(t, { DB: d1(db) }, params)).page_rows, 100, 'no row');
});

// ═══════════════════════════════ P2 ══════════════════════════════════════
test('P2: every refused param is a 400 with 0 cost_rows statements; accepted params are 200', async (t) => {
  const db = await hotStore();
  ins(db, Array.from({ length: 4 }, (_, i) => row('p2', `r${i}`, ago(1 + i))));
  const base = { from: '2026-10-01T00:00:00Z', to: '2026-11-01T00:00:00Z' };
  // A text cursor (sort ts) is the wrong type for sort=cost_usd.
  const tsPage = await ok(t, { DB: d1(db) }, q({ from: ago(10), to: iso(NOW_MS), limit: '1' }));
  assert.ok(tsPage.next_cursor);
  const refused = [
    {}, { to: base.to }, { from: '1' }, { from: '2026-10-01;DROP' }, { from: '2026-02-30' },
    { from: base.to, to: base.from }, { from: base.from, to: base.from },
    { from: '2024-01-01', to: '2026-01-01' },
    { ...base, series: "strftime('%Y',ts)" }, { ...base, series: 'month' },
    { ...base, sort: 'ts;--' }, { ...base, sort: 'rowid' }, { ...base, dir: 'up' },
    { ...base, cursor: 'junk!' }, { ...base, sort: 'cost_usd', cursor: tsPage.next_cursor },
    { ...base, format: 'xlsx' }, { ...base, compare: 'yes' },
    { ...base, limit: '0' }, { ...base, limit: '-1' }, { ...base, limit: '1.5' },
    { from: '2026-01-01T00:00:00Z', to: '2026-12-31T00:00:00Z', series: 'hour' },
  ];
  for (const p of refused) {
    const spy = spyHot(db);
    const r = await req(t, { DB: spy.binding }, q(p));
    assert.equal(r.status, 400, `${JSON.stringify(p)}: ${r.text}`);
    assert.ok(r.body && r.body.error, `${JSON.stringify(p)}: an error text`);
    assert.equal(spy.log.filter((e) => /cost_rows/.test(e.sql)).length, 0, `${JSON.stringify(p)} read the ledger`);
  }
  const accepted = [
    { from: '2026-10-01' }, base, { ...base, series: 'week' }, { ...base, series: 'hour' },
    { ...base, sort: 'cost_usd', dir: 'asc' }, { ...base, sort: 'project' }, { ...base, sort: 'input_toks' },
    { from: ago(10), to: iso(NOW_MS), limit: '1', cursor: tsPage.next_cursor },
    { ...base, project: 'cromford' }, { ...base, compare: '1' }, { ...base, compare: '0' },
    { ...base, format: 'csv' },
  ];
  for (const p of accepted) {
    const r = await req(t, { DB: d1(db) }, q(p));
    assert.equal(r.status, 200, `${JSON.stringify(p)}: ${r.text.slice(0, 200)}`);
  }
  // A quote in the project is bound text: 0 rows, never an error.
  const inj = await ok(t, { DB: d1(db) }, q({ from: ago(10), to: iso(NOW_MS), project: "a'--" }));
  assert.equal(inj.totals.calls, 0);
  assert.deepEqual(inj.rows, []);
});

// ═══════════════════════════════ P3 ══════════════════════════════════════
test('P3: at most 7 hot statements per load; settings reads come before the ledger reads', async (t) => {
  const db = await hotStore();
  ins(db, Array.from({ length: 5 }, (_, i) => row('p3', `r${i}`, ago(1 + i))));
  const spy = spyHot(db);
  await ok(t, { DB: spy.binding }, q({ from: ago(10), to: iso(NOW_MS), series: 'day', compare: '1' }));
  const sqls = spy.log.map((e) => e.sql);
  assert.ok(sqls.length <= 7, `hot statements: ${sqls.length}\n${sqls.join('\n')}`);
  const settings = sqls.map((s, i) => (/FROM settings/.test(s) ? i : -1)).filter((i) => i >= 0);
  const ledger = sqls.map((s, i) => (/FROM cost_rows/.test(s) ? i : -1)).filter((i) => i >= 0);
  assert.equal(settings.length, 2, 'the period knobs and the page-size row');
  assert.equal(ledger.length, 5, 'totals, previous, series, page, oldest');
  assert.ok(Math.max(...settings) < Math.min(...ledger), 'settings first');
  // A CSV is the 2 settings reads and 1 ledger read.
  const c = spyHot(db);
  await req(t, { DB: c.binding }, q({ from: ago(10), to: iso(NOW_MS), format: 'csv' }));
  assert.equal(c.log.length, 3);
});

// ═══════════════════════════════ E1 ══════════════════════════════════════
test('E1: EXPLAIN QUERY PLAN at 100k+ rows: every statement the route sends uses an index, no SCAN, no CORRELATED', async (t) => {
  const db = await hotStore();
  const N = 120000, PROJ = ['alpha', 'bravo', 'charlie', 'delta', 'echo', 'foxtrot', 'golf'];
  db.exec('BEGIN');
  const st = db.prepare(`INSERT INTO cost_rows (box, row_hash, line_no, ts, project, stage, runner, model, ticket, run_id, cost_usd, input_toks, output_toks, inserted_at)
                         VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)`);
  for (let i = 0; i < N; i++) {
    const ts = iso(NOW_MS - Math.floor((i / N) * 365 * DAY));
    st.run(`e1-${i % 9}`, `h${i}`, i, ts, PROJ[i % PROJ.length], 'execute', 'claude', 'm-a', `BH-${i % 500}`, `run-${i}`, 0.01 * (i % 17), i % 1000, i % 100, ts);
  }
  db.exec('COMMIT');
  db.exec('ANALYZE');
  const log = [];
  const env = { DB: capturingD1(db, log) };
  const r30 = { from: ago(30), to: iso(NOW_MS) };
  const first = await ok(t, env, q({ ...r30, series: 'day', compare: '1', sort: 'cost_usd', limit: '50' }));
  assert.ok(first.next_cursor);
  await ok(t, env, q({ ...r30, series: 'week', compare: '1', sort: 'cost_usd', limit: '50', cursor: first.next_cursor }));
  const tsFirst = await ok(t, env, q({ ...r30, project: 'bravo', series: 'hour', compare: '1', limit: '50' }));
  await ok(t, env, q({ ...r30, project: 'bravo', limit: '50', cursor: tsFirst.next_cursor }));
  await req(t, env, q({ ...r30, format: 'csv' }));
  await req(t, env, q({ ...r30, project: 'bravo', format: 'csv', sort: 'cost_usd' }));
  const ledger = log.filter((e) => /FROM cost_rows/.test(e.sql));
  const kinds = new Set(ledger.map((e) => (/MIN\(ts\)/.test(e.sql) ? 'oldest' : /GROUP BY/.test(e.sql) ? 'series'
    : /COUNT\(\*\)/.test(e.sql) ? 'totals' : /ORDER BY/.test(e.sql) ? 'page' : e.sql)));
  assert.deepEqual([...kinds].sort(), ['oldest', 'page', 'series', 'totals']);
  assert.ok(ledger.some((e) => /project = \?3/.test(e.sql)), 'a project statement ran');
  assert.ok(ledger.some((e) => /OR \(/.test(e.sql)), 'a keyset statement ran');
  for (const e of ledger) {
    const lines = plan(db, e.sql, ...e.binds);
    const msg = `${e.sql}\n  ${lines.join('\n  ')}`;
    assert.deepEqual(fullScans(lines, ['cost_rows']), [], `full scan: ${msg}`);
    assert.ok(lines.some((l) => /^SEARCH cost_rows USING (COVERING )?INDEX idx_cost_rows_/.test(l)), `no index: ${msg}`);
    assert.ok(!lines.some((l) => /CORRELATED/.test(l)), `correlated: ${msg}`);
  }
});
