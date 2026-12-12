// BH-11583 (slice 2c, part H): the exact read of a pool build record.
// GET /api/pool/records?project=&key=&machine=&build_dir= answers the record
// of that machine and build dir, reaped or not. The next machine of a
// gate-only retry restores the lens artifacts from it. Driven through the
// REAL worker.fetch on node:sqlite with the composed jobs schema.
//   X1 an unread record            X2 a reaped record is still the answer
//   X3 another machine, key, project or build dir: 404
//   X4 a bad build_dir: 400        X5 a record with no RESULT row: 404
//   X6 the since read is unchanged: a reaped record is not its answer
//   X7 the retention rule removes the record: 404
//   E1 EXPLAIN QUERY PLAN at 20,000 rows: the exact read uses the unique index
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { plan, fullScans } from './lib/d1-volume.bh-6727.js';

const SECRET = 'tok-fixture-bh11583';
const SQL = await import('../src/routes/pool-records.js').catch(() => ({}));
const b64 = (s) => Buffer.from(s, 'utf8').toString('base64');
const DIRN = 'proj-a-K-1-202612110100';
const Q = { project: 'proj-a', key: 'K-1', machine: 'm1' };

async function fresh(t) {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  return o;
}
function call(DB, method, path, body) {
  const init = { method, headers: { authorization: `Bearer ${SECRET}`, 'content-type': 'application/json' } };
  if (method !== 'GET') init.body = JSON.stringify(body ?? {});
  return worker.fetch(new Request(`https://jobs.test${path}`, init), { DB, HARNESS_SECRET: SECRET })
    .then(async (res) => ({ status: res.status, body: await res.json().catch(() => null) }));
}
const post = (DB, b) => call(DB, 'POST', '/api/pool/records', b);
const reaped = (DB, b) => call(DB, 'POST', '/api/pool/records/reaped', b);
const get = (DB, q) => call(DB, 'GET', `/api/pool/records?${new URLSearchParams(q)}`);
const record = (extra = {}) => ({
  ...Q, build_dir: DIRN,
  files: [
    { name: 'RESULT', b64: b64('CAPPED stage=gate after=120s\n') },
    { name: 'review.md', b64: b64('VERDICT: APPROVE\n') },
    { name: 'lens-pass.tsv', b64: b64('review\tabc\n') },
  ],
  ...extra,
});

test('X1 the exact read answers an unread record with every file', async (t) => {
  const o = await fresh(t); if (!o) return;
  assert.equal((await post(o.DB, record())).status, 200);
  const g = await get(o.DB, { ...Q, build_dir: DIRN });
  assert.equal(g.status, 200, JSON.stringify(g.body));
  assert.equal(g.body.record.build_dir, DIRN);
  assert.equal(g.body.record.machine, 'm1');
  const f = Object.fromEntries(g.body.record.files.map((y) => [y.name, y]));
  assert.deepEqual(Object.keys(f).sort(), ['RESULT', 'lens-pass.tsv', 'review.md']);
  assert.equal(Buffer.from(f['lens-pass.tsv'].body, 'base64').toString(), 'review\tabc\n');
});

test('X2 a reaped record is still the answer of the exact read', async (t) => {
  const o = await fresh(t); if (!o) return;
  assert.equal((await post(o.DB, record())).status, 200);
  assert.equal((await reaped(o.DB, { ...Q, build_dir: DIRN })).body.reaped, 3);
  const g = await get(o.DB, { ...Q, build_dir: DIRN });
  assert.equal(g.status, 200, JSON.stringify(g.body));
  assert.equal(g.body.record.files.length, 3);
});

test('X3 another machine, key, project or build dir: 404', async (t) => {
  const o = await fresh(t); if (!o) return;
  assert.equal((await post(o.DB, record())).status, 200);
  for (const q of [
    { ...Q, machine: 'm2', build_dir: DIRN }, { ...Q, key: 'K-2', build_dir: DIRN },
    { ...Q, project: 'proj-b', build_dir: DIRN }, { ...Q, build_dir: 'proj-a-K-1-202612110200' },
  ]) {
    assert.equal((await get(o.DB, q)).status, 404, JSON.stringify(q));
  }
});

test('X4 a bad build_dir: 400, also when since is given', async (t) => {
  const o = await fresh(t); if (!o) return;
  for (const d of ['', '../x', '.hidden', 'a/b', 'a b']) {
    assert.equal((await get(o.DB, { ...Q, build_dir: d })).status, 400, JSON.stringify(d));
    assert.equal((await get(o.DB, { ...Q, build_dir: d, since: '2000-01-01T00:00:00Z' })).status, 400, JSON.stringify(d));
  }
});

test('X5 rows of the build dir with no RESULT row: 404', async (t) => {
  const o = await fresh(t); if (!o) return;
  o.db.prepare(`INSERT INTO pool_record_files (project, ticket_key, machine, build_dir, name, body, bytes, skipped, posted_at)
                VALUES ('proj-a','K-1','m1',?, 'review.md','eA==',1,0,'2026-12-11T00:00:00Z')`).run(DIRN);
  assert.equal((await get(o.DB, { ...Q, build_dir: DIRN })).status, 404);
});

test('X6 the since read is unchanged: a reaped record is not its answer', async (t) => {
  const o = await fresh(t); if (!o) return;
  assert.equal((await post(o.DB, record())).status, 200);
  assert.equal((await get(o.DB, { ...Q, since: '2000-01-01T00:00:00Z' })).status, 200);
  await reaped(o.DB, { ...Q, build_dir: DIRN });
  assert.equal((await get(o.DB, { ...Q, since: '2000-01-01T00:00:00Z' })).status, 404);
});

test('X7 after the reaped retention rule deleted the rows: 404', async (t) => {
  const o = await fresh(t); if (!o) return;
  assert.equal((await post(o.DB, record())).status, 200);
  await reaped(o.DB, { ...Q, build_dir: DIRN });
  o.db.prepare('DELETE FROM pool_record_files WHERE reaped_at IS NOT NULL').run();
  assert.equal((await get(o.DB, { ...Q, build_dir: DIRN })).status, 404);
});

test('E1 at 20,000 rows the exact read uses uq_pool_record_files_file, no SCAN', async (t) => {
  const o = await fresh(t); if (!o) return;
  const { db } = o;
  assert.ok(SQL.EXACT_READ_SQL, 'the route exports EXACT_READ_SQL');
  db.exec('BEGIN');
  const ins = db.prepare(`INSERT INTO pool_record_files (project, ticket_key, machine, build_dir, name, body, bytes, skipped, posted_at, reaped_at)
                          VALUES (?,?,?,?,?,'eA==',1,0,?,?)`);
  for (let r = 0; r < 500; r++) {
    const at = `2026-10-${String(1 + (r % 28)).padStart(2, '0')}T00:00:00Z`;
    for (let f = 0; f < 40; f++) ins.run(`p${r % 7}`, `K-${r}`, `m${r % 50}`, `d-${r}`, f === 0 ? 'RESULT' : `f${f}`, at, r % 3 === 0 ? null : at);
  }
  db.exec('COMMIT');
  db.exec('ANALYZE');
  const lines = plan(db, SQL.EXACT_READ_SQL, 'p1', 'K-1', 'm1', 'd-1');
  assert.deepEqual(fullScans(lines, ['pool_record_files']), [], lines.join(' | '));
  assert.ok(lines.some((x) => x.includes('uq_pool_record_files_file')), lines.join(' | '));
});
