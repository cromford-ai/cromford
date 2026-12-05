// BH-9307 (BH-9120.3): the CI and UTIL routes take a period.
//   GET /api/ci-health                   (routes/ci-health.js, as_of)
//   GET /api/ci-batches                  (routes/ci-batches.js, completed_at)
//   GET /api/queue-batch-minutes/daily   (routes/queue-batch-minutes.js, closed_at)
//   GET /api/utilization                 (routes/utilization.js, hour)
// Driven through the REAL router (worker.fetch) over the node:sqlite D1, so
// the real SQL runs. Each test opens its own in-memory D1 and seeds its own
// rows. The assertions read rows, totals, CSV text and EXPLAIN QUERY PLAN lines.
//
// L1  no `${` on a line with an SQL keyword in the 4 route files (comment 7410435364)
// P1  refused params are a 400 before any table read; no range = the old form
// CH* ci-health   CB* ci-batches   QB* queue-batch-minutes   UT* utilization
// E1  EXPLAIN QUERY PLAN at seeded volume, 30-day range: index, no full SCAN
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import worker from '../src/index.js';
import { readRangeRequest, previousRange } from '../src/lib/ci-util-range.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { capturingD1, plan } from './lib/d1-volume.bh-6727.js';

const SECRET = 'fixture-harness-secret';
const WEEK = 'from=2026-10-01T00:00:00Z&to=2026-10-08T00:00:00Z';
const ROUTES = ['ci-health', 'ci-batches', 'queue-batch-minutes', 'utilization'];
const here = path.dirname(fileURLToPath(import.meta.url));

async function get(DB, p) {
  const res = await worker.fetch(new Request(`https://jobs.test${p}`, {
    headers: { authorization: `Bearer ${SECRET}` },
  }), { DB, HARNESS_SECRET: SECRET });
  const text = await res.text();
  let body = null;
  try { body = JSON.parse(text); } catch { body = null; }
  return { status: res.status, body, text, type: res.headers.get('content-type') };
}
async function put(DB, p, b) {
  const res = await worker.fetch(new Request(`https://jobs.test${p}`, {
    method: 'PUT', headers: { authorization: `Bearer ${SECRET}`, 'content-type': 'application/json' }, body: JSON.stringify(b),
  }), { DB, HARNESS_SECRET: SECRET });
  return { status: res.status, body: await res.json() };
}

// ── seeds ─────────────────────────────────────────────────────────────────
const health = (db, repo, metric, asOf, payload = '{"m":1}') => db.prepare(
  'INSERT INTO ci_health (repo, metric, payload, box, as_of) VALUES (?,?,?,?,?)').run(repo, metric, payload, 'box-1', asOf);
const batch = (db, r) => db.prepare(
  `INSERT INTO ci_batches (run_id, repo, head_ref, mode, selected, total, conclusion, run_attempt, started_at, completed_at, wall_s, billed_min, as_of)
   VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)`).run(r.id, r.repo || 'o/a', 'gh-readonly-queue/main/pr-1', 'batch-selected', 3, 9,
  r.conclusion || 'success', 1, r.at, r.at, r.wall ?? 600, r.billed ?? 10, r.at);
const draft = (db, r) => db.prepare(
  `INSERT INTO queue_batch_minutes (repo, draft_pr, run_id, outcome, minutes, source, reused_min, reused_known, workflow,
     head_sha, closed_at, day, box, updated_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)`).run(r.repo || 'o/a', r.pr, r.run || r.pr,
  r.outcome || 'red', r.minutes ?? 10, 'billable', r.reused ?? 0, 1, 'Harness CI', 'abc', r.at, r.at.slice(0, 10), 'hub', r.at);
const snap = (db, project, hour, verdict) => db.prepare(
  'INSERT INTO utilization_snapshots (project, hour, verdict, payload, box, as_of) VALUES (?,?,?,?,?,?)')
  .run(project, hour, verdict, '{}', 'hub', hour);
const setting = (db, k, v) => db.prepare(
  "INSERT INTO settings (key,value,note,actor,updated_at) VALUES (?,?,'fixture','fixture','2026-11-26T00:00:00Z') ON CONFLICT(key) DO UPDATE SET value=excluded.value"
).run(k, v);
const day = (d, h = 12) => `2026-10-${String(d).padStart(2, '0')}T${String(h).padStart(2, '0')}:00:00Z`;
const csvLines = (text) => text.split('\r\n').filter((l) => l !== '');

const NODE_OK = (await openDb()) !== null;
const skip = !NODE_OK && 'node:sqlite is absent';

// ── L1 ────────────────────────────────────────────────────────────────────

test('L1 no line of the 4 route files puts ${ next to an SQL keyword', () => {
  const re = /(SELECT|INSERT|UPDATE|DELETE|LIMIT|WHERE).*\$\{|\$\{.*(SELECT|INSERT|UPDATE|DELETE|LIMIT|WHERE)/;
  for (const r of ROUTES) {
    const file = path.join(here, '..', 'src', 'routes', `${r}.js`);
    const lines = fs.readFileSync(file, 'utf8').split('\n');
    assert.ok(lines.length > 20, `${r}.js was read`);
    const hits = lines.map((l, i) => [i + 1, l]).filter(([, l]) => re.test(l));
    assert.deepEqual(hits, [], `${r}.js template-literal SQL`);
  }
});

// ── P1 ────────────────────────────────────────────────────────────────────

test('P1 refused params are a 400 after at most the settings read; no range reads nothing', { skip }, async () => {
  const noDb = { DB: { prepare() { throw new Error('no table read expected'); } } };
  const u = (q) => new URL(`https://jobs.test/x?${q}`);
  assert.deepEqual(await readRangeRequest(noDb, u('repo=a&since=2026-10-01'), '2026-10-09T00:00:00Z'), { range: null });
  assert.deepEqual(await readRangeRequest(noDb, u('format=csv'), '2026-10-09T00:00:00Z'), { err: 'format needs a from/to range' });
  assert.deepEqual(previousRange({ from: '2026-10-08T00:00:00Z', to: '2026-10-15T00:00:00Z' }),
    { from: '2026-10-01T00:00:00Z', to: '2026-10-08T00:00:00Z' });

  const { db } = await openDb();
  const cases = [
    ['from=1', /from is not an ISO date/],
    [`from=${encodeURIComponent('2026-10-01;DROP')}`, /from is not an ISO date/],
    ['from=2026-02-30', /from is not an ISO date/],
    ['from=', /from is not an ISO date/],
    ['to=2026-10-08T00:00:00Z', /from is required when to is given/],
    ['from=2026-10-08T00:00:00Z&to=2026-10-01T00:00:00Z', /from must be before to/],
    ['from=2026-10-01T00:00:00Z&to=2026-10-01T00:00:00Z', /from must be before to/],
    ['from=2024-01-01&to=2026-01-01', /range is over 366 days/],
    [`${WEEK}&series=${encodeURIComponent("strftime('%s',x)")}`, /^series must be hour, day or week$/],
    [`${WEEK}&compare=2`, /^compare must be 1$/],
    [`${WEEK}&format=xml`, /^format must be csv$/],
    ['series=day', /^series needs a from\/to range$/],
    ['compare=1', /^compare needs a from\/to range$/],
    ['format=csv', /^format needs a from\/to range$/],
  ];
  const routeCases = {
    '/api/ci-health': cases,
    '/api/ci-batches': [...cases, ['cursor=abc', /^cursor needs a from\/to range$/], [`${WEEK}&cursor=abc`, /^cursor is not valid$/],
      [`${WEEK}&since=2026-10-01`, /^since and from\/to exclude each other$/]],
    '/api/queue-batch-minutes/daily': [...cases, [`${WEEK}&days=7`, /^days and from\/to exclude each other$/]],
    '/api/utilization': [...cases, [`${WEEK}&since=2026-10-01T00:00:00Z`, /^since and from\/to exclude each other$/]],
  };
  for (const [route, list] of Object.entries(routeCases)) {
    for (const [qs, re] of list) {
      const log = [];
      const r = await get(capturingD1(db, log), `${route}?${qs}`);
      assert.equal(r.status, 400, `${route}?${qs}: ${r.text}`);
      assert.match(r.body.error, re, `${route}?${qs}`);
      assert.ok(log.every((s) => /FROM settings/.test(s.sql)), `${route}?${qs}: a table read ran: ${log.map((s) => s.sql).join(' || ')}`);
      assert.ok(log.length <= 1, `${route}?${qs}`);
    }
  }
});

// ── ci-health ─────────────────────────────────────────────────────────────

test('CH1 ci-health range: only as_of in [from, to); totals; the no-range answer and SQL are today\'s', { skip }, async () => {
  const { db } = await openDb();
  health(db, 'o/before', 'minutes', '2026-09-30T23:59:59Z');
  health(db, 'o/first', 'minutes', '2026-10-01T00:00:00Z');
  health(db, 'o/first', 'runners', '2026-10-03T00:00:00Z');
  health(db, 'o/last', 'minutes', '2026-10-07T23:59:59Z');
  health(db, 'o/at-to', 'minutes', '2026-10-08T00:00:00Z');
  const r = await get(capturingD1(db, []), `/api/ci-health?${WEEK}`);
  assert.equal(r.status, 200, r.text);
  assert.deepEqual(r.body.rows.map((x) => `${x.repo}/${x.metric}`), ['o/first/minutes', 'o/first/runners', 'o/last/minutes']);
  assert.deepEqual(r.body.rows[0].payload, { m: 1 });
  assert.deepEqual(r.body.totals, { total: 3, repos: 2 });
  assert.equal(r.body.oldest, '2026-09-30T23:59:59Z');
  assert.deepEqual(r.body.range, { from: '2026-10-01T00:00:00Z', to: '2026-10-08T00:00:00Z' });
  assert.equal(r.body.previous, null);
  const rr = await get(capturingD1(db, []), `/api/ci-health?${WEEK}&repo=o/last`);
  assert.deepEqual(rr.body.rows.map((x) => x.repo), ['o/last']);
  assert.deepEqual(rr.body.totals, { total: 1, repos: 1 });
  // No range: every row, the same keys and the same SQL text as before.
  const log = [];
  const old = await get(capturingD1(db, log), '/api/ci-health');
  assert.equal(old.body.rows.length, 5);
  assert.deepEqual(Object.keys(old.body).sort(), ['as_of', 'rows', 'truncated']);
  assert.deepEqual(log.map((s) => s.sql), ['SELECT repo, metric, payload, box, as_of FROM ci_health ORDER BY repo, metric LIMIT ?1']);
  const log2 = [];
  await get(capturingD1(db, log2), '/api/ci-health?repo=o/last');
  assert.deepEqual(log2.map((s) => s.sql), ['SELECT repo, metric, payload, box, as_of FROM ci_health WHERE repo=?1 ORDER BY metric LIMIT ?2']);
});

test('CH2 ci-health series=day: a day with no snapshot is null, never 0; compare gives the previous totals', { skip }, async () => {
  const { db, DB } = await openDb();
  health(db, 'o/a', 'minutes', day(1, 3));
  health(db, 'o/b', 'minutes', day(1, 5));
  health(db, 'o/c', 'minutes', day(3));
  health(db, 'o/prev', 'minutes', '2026-09-28T00:00:00Z');
  const r = await get(DB, '/api/ci-health?from=2026-10-01&to=2026-10-04&series=day&compare=1');
  assert.equal(r.status, 200, r.text);
  assert.deepEqual(r.body.series, [
    { bucket: '2026-10-01', value: 2 }, { bucket: '2026-10-02', value: null }, { bucket: '2026-10-03', value: 1 },
  ]);
  assert.deepEqual(r.body.previous, { total: 1, repos: 1 });
});

test('CH3 ci-health CSV: the header, then the JSON rows in order with the stored payload text', { skip }, async () => {
  const { db, DB } = await openDb();
  health(db, 'o/a', 'minutes', day(2), '{"used":5,"note":"a,b"}');
  health(db, 'o/b', 'runners', day(3), '{"online":1}');
  health(db, 'o/out', 'minutes', day(9));
  const j = await get(DB, `/api/ci-health?${WEEK}`);
  const c = await get(DB, `/api/ci-health?${WEEK}&format=csv`);
  assert.equal(c.status, 200);
  assert.match(c.type, /^text\/csv/);
  const lines = csvLines(c.text);
  assert.equal(lines[0], 'repo,metric,box,as_of,payload');
  assert.deepEqual(lines.slice(1), j.body.rows.map((x) => [x.repo, x.metric, x.box, x.as_of,
    `"${JSON.stringify(x.payload).replace(/"/g, '""')}"`].join(',')));
  assert.equal(lines.length, 3);
});

// ── ci-batches ────────────────────────────────────────────────────────────

test('CB1 ci-batches range: from is in, to is out, outside rows are absent', { skip }, async () => {
  const { db, DB } = await openDb();
  batch(db, { id: 1, at: '2026-09-30T23:59:59Z' });
  batch(db, { id: 2, at: '2026-10-01T00:00:00Z' });
  batch(db, { id: 3, at: '2026-10-07T23:59:59Z' });
  batch(db, { id: 4, at: '2026-10-08T00:00:00Z' });
  const r = await get(DB, `/api/ci-batches?${WEEK}`);
  assert.equal(r.status, 200, r.text);
  assert.deepEqual(r.body.rows.map((x) => x.run_id), [3, 2]);
  assert.equal(r.body.truncated, false);
  assert.equal(r.body.next_cursor, null);
  assert.deepEqual(r.body.totals, { total: 2, billed_min: 20, wall_s: 1200, failed: 0 });
  assert.equal(r.body.oldest, '2026-09-30T23:59:59Z');
});

test('CB2 ci-batches repo AND range', { skip }, async () => {
  const { db, DB } = await openDb();
  batch(db, { id: 11, repo: 'o/a', at: day(2) });
  batch(db, { id: 12, repo: 'o/b', at: day(3) });
  batch(db, { id: 13, repo: 'o/a', at: day(9) });
  const r = await get(DB, `/api/ci-batches?${WEEK}&repo=o/a`);
  assert.deepEqual(r.body.rows.map((x) => x.run_id), [11]);
  assert.equal(r.body.totals.total, 1);
});

test('CB3 3 pages through next_cursor equal the CSV rows; csv_row_cap truncates', { skip }, async () => {
  const { db, DB } = await openDb();
  // Two rows share a completed_at, so the cursor's run_id tie-break is used.
  const ats = [day(1), day(2), day(2), day(3), day(4), day(5), day(6)];
  ats.forEach((at, i) => batch(db, { id: 100 + i, at }));
  batch(db, { id: 99, at: day(9) });
  const seen = [];
  let cursor = null;
  let pages = 0;
  do {
    const r = await get(DB, `/api/ci-batches?${WEEK}&limit=3${cursor ? `&cursor=${cursor}` : ''}`);
    assert.equal(r.status, 200, r.text);
    seen.push(...r.body.rows.map((x) => x.run_id));
    cursor = r.body.next_cursor;
    pages++;
  } while (cursor && pages < 10);
  assert.equal(pages, 3);
  assert.deepEqual(seen, [106, 105, 104, 103, 102, 101, 100]);
  const c = await get(DB, `/api/ci-batches?${WEEK}&format=csv`);
  const lines = csvLines(c.text);
  assert.equal(lines[0].split(',')[0], 'run_id');
  assert.deepEqual(lines.slice(1).map((l) => Number(l.split(',')[0])), seen);
  setting(db, 'mc.period.csv_row_cap', '2');
  const t = csvLines((await get(DB, `/api/ci-batches?${WEEK}&format=csv`)).text);
  assert.equal(t.length, 4);
  assert.equal(t[3], '# truncated at 2');
});

test('CB4 compare=1: previous totals of the period before; series of billed minutes', { skip }, async () => {
  const { db, DB } = await openDb();
  batch(db, { id: 1, at: '2026-09-25T00:00:00Z', billed: 4, conclusion: 'failure' });
  batch(db, { id: 2, at: '2026-09-30T00:00:00Z', billed: 6 });
  batch(db, { id: 3, at: day(2), billed: 15 });
  batch(db, { id: 4, at: day(2, 13), billed: 5, conclusion: 'failure' });
  const r = await get(DB, `/api/ci-batches?${WEEK}&compare=1&series=week`);
  assert.equal(r.status, 200, r.text);
  assert.deepEqual(r.body.totals, { total: 2, billed_min: 20, wall_s: 1200, failed: 1 });
  assert.deepEqual(r.body.previous, { total: 2, billed_min: 10, wall_s: 1200, failed: 1 });
  assert.equal(r.body.totals.billed_min - r.body.previous.billed_min, 10);
  assert.deepEqual(r.body.series, [{ bucket: '2026-09-28', value: 20 }, { bucket: '2026-10-05', value: null }]);
});

test('CB5 no-range GET and PUT send the old SQL text byte for byte; since answers as today', { skip }, async () => {
  const { db } = await openDb();
  // The old template literals, copied verbatim, are the reference.
  const COLS = ['run_id', 'repo', 'head_ref', 'head_sha', 'mode', 'selected', 'total', 'escalation',
    'conclusion', 'run_attempt', 'started_at', 'completed_at', 'wall_s', 'billed_min', 'as_of'];
  const oldPut = `INSERT INTO ci_batches (${COLS.join(', ')}) VALUES (${COLS.map((_, i) => `?${i + 1}`).join(', ')}) ` +
    `ON CONFLICT(run_id) DO UPDATE SET ${COLS.slice(1).map((c) => `${c}=excluded.${c}`).join(', ')}`;
  const oldGet = (where, n) => `SELECT ${COLS.join(', ')} FROM ci_batches${where.length ? ` WHERE ${where.join(' AND ')}` : ''} ` +
    `ORDER BY completed_at DESC, run_id DESC LIMIT ?${n}`;
  const sqls = [];
  const DB = {
    prepare(sql) { sqls.push(sql); return capturingD1(db, []).prepare(sql); },
    batch: (s) => capturingD1(db, []).batch(s),
  };
  const p = await put(DB, '/api/ci-batches', { run_id: 7, repo: 'o/a', completed_at: '2026-10-02T00:00:00Z', billed_min: 3 });
  assert.equal(p.status, 200, JSON.stringify(p.body));
  await put(DB, '/api/ci-batches', { run_id: 8, repo: 'o/b', completed_at: '2026-09-20T00:00:00Z', billed_min: 3 });
  assert.equal(sqls[0], oldPut);
  sqls.length = 0;
  const a = await get(DB, '/api/ci-batches');
  const b = await get(DB, '/api/ci-batches?repo=o/a');
  const c = await get(DB, '/api/ci-batches?since=2026-10-01');
  const d = await get(DB, '/api/ci-batches?repo=o/a&since=2026-10-01&limit=5');
  assert.deepEqual(sqls, [oldGet([], 1), oldGet(['repo=?1'], 2), oldGet(['completed_at >= ?1'], 2),
    oldGet(['repo=?1', 'completed_at >= ?2'], 3)]);
  assert.deepEqual(a.body.rows.map((x) => x.run_id), [7, 8]);
  assert.deepEqual(b.body.rows.map((x) => x.run_id), [7]);
  assert.deepEqual(c.body.rows.map((x) => x.run_id), [7]);
  assert.deepEqual(d.body.rows.map((x) => x.run_id), [7]);
  assert.deepEqual(Object.keys(c.body).sort(), ['as_of', 'rows', 'truncated']);
});

// ── queue-batch-minutes ───────────────────────────────────────────────────

test('QB1 queue waste range: the rollup holds only drafts closed in [from, to)', { skip }, async () => {
  const { db, DB } = await openDb();
  draft(db, { pr: 1, at: '2026-09-30T23:59:59Z', minutes: 99 });
  draft(db, { pr: 2, at: '2026-10-01T00:00:00Z', minutes: 7, outcome: 'red' });
  draft(db, { pr: 3, at: '2026-10-01T10:00:00Z', minutes: 5, outcome: 'merged' });
  draft(db, { pr: 4, at: '2026-10-07T23:59:59Z', minutes: 3, outcome: 'reset' });
  draft(db, { pr: 5, at: '2026-10-08T00:00:00Z', minutes: 50 });
  const r = await get(DB, `/api/queue-batch-minutes/daily?${WEEK}`);
  assert.equal(r.status, 200, r.text);
  assert.deepEqual(r.body.days.map((d) => [d.day, d.discarded_min, d.merged_min]), [['2026-10-07', 3, 0], ['2026-10-01', 7, 5]]);
  assert.deepEqual(r.body.days.flatMap((d) => d.drafts.map((x) => x.draft_pr)).sort(), [2, 3, 4]);
});

test('QB2 days with from is a 400; days=7 alone answers as today (old keys, old SQL)', { skip }, async () => {
  const { db } = await openDb();
  const r = await get(capturingD1(db, []), `/api/queue-batch-minutes/daily?${WEEK}&days=7`);
  assert.equal(r.status, 400);
  const log = [];
  const old = await get(capturingD1(db, log), '/api/queue-batch-minutes/daily?days=7');
  assert.equal(old.status, 200, old.text);
  assert.deepEqual(Object.keys(old.body).sort(), ['as_of', 'days', 'truncated']);
  assert.deepEqual(log.map((s) => s.sql), [
    'SELECT repo, draft_pr, run_id, outcome, minutes, source, reused_min, reused_known, workflow, closed_at, day ' +
    'FROM queue_batch_minutes WHERE day >= ?1 ORDER BY day DESC, draft_pr, run_id LIMIT ?2']);
});

test('QB3 queue waste totals, previous and a series of discarded minutes (gap = null)', { skip }, async () => {
  const { db, DB } = await openDb();
  draft(db, { pr: 1, at: day(1, 3), minutes: 7, outcome: 'red', reused: 2 });
  draft(db, { pr: 2, at: day(1, 5), minutes: 5, outcome: 'merged' });
  draft(db, { pr: 3, at: day(3), minutes: 4, outcome: 'bisect' });
  draft(db, { pr: 4, at: '2026-09-29T00:00:00Z', minutes: 8, outcome: 'red' });
  const r = await get(DB, '/api/queue-batch-minutes/daily?from=2026-10-01&to=2026-10-04&series=day&compare=1');
  assert.equal(r.status, 200, r.text);
  assert.deepEqual(r.body.totals, { total: 3, minutes: 16, discarded_min: 11, reused_min: 2 });
  assert.deepEqual(r.body.previous, { total: 1, minutes: 8, discarded_min: 8, reused_min: 0 });
  assert.deepEqual(r.body.series, [
    { bucket: '2026-10-01', value: 7 }, { bucket: '2026-10-02', value: null }, { bucket: '2026-10-03', value: 4 },
  ]);
  assert.equal(r.body.oldest, '2026-09-29T00:00:00Z');
  const c = csvLines((await get(DB, '/api/queue-batch-minutes/daily?from=2026-10-01&to=2026-10-04&format=csv')).text);
  assert.equal(c[0], 'repo,draft_pr,run_id,outcome,minutes,source,reused_min,reused_known,workflow,closed_at,day');
  assert.equal(c.length, 4);
});

// ── utilization ───────────────────────────────────────────────────────────

test('UT1 utilization range: per-project hours by verdict, only from hours in [from, to)', { skip }, async () => {
  const { db, DB } = await openDb();
  snap(db, 'alpha', '2026-09-30T23:00:00Z', 'busy');
  snap(db, 'alpha', '2026-10-01T00:00:00Z', 'starved');
  snap(db, 'alpha', '2026-10-01T01:00:00Z', 'starved');
  snap(db, 'alpha', '2026-10-02T00:00:00Z', 'busy');
  snap(db, 'bravo', '2026-10-07T23:00:00Z', 'paused');
  snap(db, 'bravo', '2026-10-08T00:00:00Z', 'busy');
  const r = await get(DB, `/api/utilization?${WEEK}`);
  assert.equal(r.status, 200, r.text);
  assert.deepEqual(r.body.rows, [
    { project: 'alpha', hours: 3, starved: 2, paused: 0, blocked: 0, saturated: 0, busy: 1, unknown: 0 },
    { project: 'bravo', hours: 1, starved: 0, paused: 1, blocked: 0, saturated: 0, busy: 0, unknown: 0 },
  ]);
  assert.deepEqual(r.body.totals, { total: 4, starved: 2, paused: 1, blocked: 0, saturated: 0, busy: 1, unknown: 0 });
  const p = await get(DB, `/api/utilization?${WEEK}&project=bravo&series=day`);
  assert.deepEqual(p.body.rows.map((x) => x.project), ['bravo']);
  assert.equal(p.body.series.length, 7);
  assert.deepEqual(p.body.series.slice(5), [{ bucket: '2026-10-06', value: null }, { bucket: '2026-10-07', value: 1 }]);
});

test('UT2 since+project and no-param forms are unchanged; since with from is a 400', { skip }, async () => {
  const { db } = await openDb();
  snap(db, 'alpha', '2026-10-01T00:00:00Z', 'starved');
  snap(db, 'alpha', '2026-10-02T00:00:00Z', 'busy');
  snap(db, 'bravo', '2026-10-01T00:00:00Z', 'paused');
  const log = [];
  const h = await get(capturingD1(db, log), '/api/utilization?project=alpha&since=2026-10-01T12:00:00Z');
  assert.deepEqual(h.body.rows.map((x) => x.hour), ['2026-10-02T00:00:00Z']);
  assert.deepEqual(Object.keys(h.body).sort(), ['as_of', 'rows', 'truncated']);
  const n = await get(capturingD1(db, log), '/api/utilization');
  assert.deepEqual(n.body.rows.map((x) => [x.project, x.hour]), [['alpha', '2026-10-02T00:00:00Z'], ['bravo', '2026-10-01T00:00:00Z']]);
  assert.deepEqual(Object.keys(n.body).sort(), ['as_of', 'rows']);
  assert.ok(log.every((s) => !/FROM settings/.test(s.sql)), 'no knob read on the old forms');
  assert.equal(log.length, 2);
  const bad = await get(capturingD1(db, []), `/api/utilization?${WEEK}&since=2026-10-01T00:00:00Z&project=alpha`);
  assert.equal(bad.status, 400);
  assert.equal(bad.body.error, 'since and from/to exclude each other');
  const lone = await get(capturingD1(db, []), '/api/utilization?project=alpha');
  assert.equal(lone.status, 400, 'project alone is still the history form\'s 400');
});

test('UT3 oldest is MIN(hour): what the PUT prune (retention_days=7) left', { skip }, async (t) => {
  t.mock.timers.enable({ apis: ['Date'], now: Date.parse('2026-10-20T05:30:00Z') });
  const { db, DB } = await openDb();
  snap(db, 'alpha', '2026-09-01T00:00:00Z', 'busy');
  snap(db, 'alpha', '2026-10-12T00:00:00Z', 'busy');
  snap(db, 'alpha', '2026-10-14T00:00:00Z', 'starved');
  const p = await put(DB, '/api/utilization', { project: 'alpha', hour: '2026-10-20T05:00:00Z', verdict: 'busy', payload: {}, retention_days: 7 });
  assert.equal(p.status, 200, JSON.stringify(p.body));
  assert.equal(p.body.pruned, 2);
  const r = await get(DB, '/api/utilization?from=2026-09-01&to=2026-10-21');
  assert.equal(r.status, 200, r.text);
  assert.equal(r.body.oldest, '2026-10-14T00:00:00Z');
  assert.deepEqual(r.body.rows, [{ project: 'alpha', hours: 2, starved: 1, paused: 0, blocked: 0, saturated: 0, busy: 1, unknown: 0 }]);
  const e = await get(DB, '/api/utilization?from=2026-08-01&to=2026-08-08');
  assert.deepEqual(e.body.rows, []);
  assert.equal(e.body.totals.total, 0);
  assert.equal(e.body.oldest, '2026-10-14T00:00:00Z');
});

test('UT4 utilization CSV equals the per-project JSON rows', { skip }, async () => {
  const { db, DB } = await openDb();
  snap(db, 'alpha', day(2, 1), 'blocked');
  snap(db, 'bravo', day(2, 1), 'saturated');
  snap(db, 'bravo', day(2, 2), 'unknown');
  const j = await get(DB, `/api/utilization?${WEEK}`);
  const c = csvLines((await get(DB, `/api/utilization?${WEEK}&format=csv`)).text);
  const cols = ['project', 'hours', 'starved', 'paused', 'blocked', 'saturated', 'busy', 'unknown'];
  assert.equal(c[0], cols.join(','));
  assert.deepEqual(c.slice(1), j.body.rows.map((r) => cols.map((k) => r[k]).join(',')));
  assert.equal(c.length, 3);
});

// ── E1 ────────────────────────────────────────────────────────────────────

const E_NOW = Date.parse('2026-11-30T00:00:00Z');
const iso = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, 'Z');
// row i of n spread evenly over the last `days` days before E_NOW
const at = (i, n, days) => iso(E_NOW - Math.floor(((n - 1 - i) / n) * days * 86400e3));

test('E1 EXPLAIN at seeded volume, 30-day range: every statement uses an index, no full SCAN, no CORRELATED, <= 6 statements', { skip }, async () => {
  const { db } = await openDb();
  db.exec('BEGIN');
  const N = { ci_batches: 40000, queue_batch_minutes: 40000, utilization_snapshots: 20000, ci_health: 2000 };
  for (let i = 0; i < N.ci_batches; i++) batch(db, { id: i + 1, repo: `o/r${i % 7}`, at: at(i, N.ci_batches, 180), billed: i % 30 });
  for (let i = 0; i < N.queue_batch_minutes; i++) draft(db, { repo: `o/r${i % 7}`, pr: i + 1, at: at(i, N.queue_batch_minutes, 180), outcome: i % 3 ? 'red' : 'merged' });
  const projects = ['alpha', 'bravo', 'charlie', 'delta', 'echo', 'foxtrot', 'golf', 'hotel', 'india', 'juliet', 'kilo', 'lima'];
  for (let i = 0; i < N.utilization_snapshots; i++) {
    const p = projects[i % projects.length];
    const hour = iso(Math.floor((E_NOW - Math.floor(i / projects.length) * 3600e3) / 3600e3) * 3600e3);
    snap(db, p, hour, ['busy', 'starved', 'paused'][i % 3]);
  }
  for (let i = 0; i < N.ci_health; i++) health(db, `o/r${i}`, i % 2 ? 'minutes' : 'runners', at(i, N.ci_health, 60));
  db.exec('COMMIT');
  db.exec('ANALYZE');
  const range = `from=${iso(E_NOW - 30 * 86400e3)}&to=${iso(E_NOW)}`;
  const tables = Object.keys(N);
  const checks = [
    ['/api/ci-batches', `${range}&series=day&compare=1`, 'ci_batches'],
    ['/api/ci-batches', `${range}&series=day&compare=1&repo=o/r3`, 'ci_batches'],
    ['/api/ci-batches', `${range}&format=csv`, 'ci_batches'],
    ['/api/queue-batch-minutes/daily', `${range}&series=day&compare=1`, 'queue_batch_minutes'],
    ['/api/queue-batch-minutes/daily', `${range}&format=csv`, 'queue_batch_minutes'],
    ['/api/utilization', `${range}&series=day&compare=1`, 'utilization_snapshots'],
    ['/api/utilization', `${range}&series=day&compare=1&project=golf`, 'utilization_snapshots'],
    ['/api/utilization', `${range}&format=csv`, 'utilization_snapshots'],
    ['/api/ci-health', `${range}&series=day&compare=1`, 'ci_health'],
    ['/api/ci-health', `${range}&format=csv`, 'ci_health'],
  ];
  for (const [route, qs, table] of checks) {
    const log = [];
    const r = await get(capturingD1(db, log), `${route}?${qs}`);
    assert.equal(r.status, 200, `${route}?${qs}: ${r.text.slice(0, 200)}`);
    assert.ok(log.length <= 6, `${route}?${qs}: ${log.length} statements`);
    const reads = log.filter((s) => !/FROM settings/.test(s.sql));
    assert.ok(reads.length >= 1, `${route}?${qs}: no table read`);
    for (const s of reads) {
      const lines = plan(db, s.sql, ...s.binds);
      const label = `${route}?${qs}: ${s.sql} => ${lines.join(' | ')}`;
      assert.ok(!lines.some((l) => tables.some((tb) => new RegExp(`^SCAN ${tb}\\b`).test(l))), `full scan: ${label}`);
      assert.ok(!lines.some((l) => /CORRELATED/.test(l)), `correlated: ${label}`);
      assert.ok(lines.some((l) => new RegExp(`^SEARCH ${table} USING (COVERING )?(INDEX|PRIMARY KEY)`).test(l)), `no index: ${label}`);
    }
    if (route === '/api/ci-health' && !/format/.test(qs)) {
      const page = reads.find((s) => /ORDER BY repo, metric/.test(s.sql));
      console.log(`E1 ci_health page plan: ${plan(db, page.sql, ...page.binds).join(' | ')}`);
      const oldest = reads.find((s) => /MIN\(as_of\)/.test(s.sql));
      console.log(`E1 ci_health oldest plan: ${plan(db, oldest.sql).join(' | ')}`);
    }
  }
});
