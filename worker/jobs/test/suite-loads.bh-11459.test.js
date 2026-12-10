// BH-11459 (C0): the recorded load set of each suite, stored on the suite
// ledger row (suite_results.loads), driven through worker.fetch (the
// production entry) over a real node:sqlite database.
//
//   A1 no credential is 401 on both routes
//   P1 a ci PUT stores loads on the rows the record step wrote
//   P2 a builder (bearer) PUT is 403 and writes nothing
//   P3 lib.suite-loads.record = 0 answers {off:true} and changes nothing
//   P4 an item with no ledger row counts missing and inserts no row
//   P5 a value over lib.suite-loads.max_loads_bytes counts too_big; row untouched
//   P6 more items than lib.suite-loads.put_max_items is 413 naming the cap;
//      the served knobs come from the seeded settings rows
//   P7 the suite-results lookup answer is the same before and after a PUT
//   P8 a builder row at the same key never takes the ci load record
//   H1 the newest of two nights wins
//   H2 a row older than max_age_days is not returned
//   H3 a suite not asked is not returned
//   H4 a path is a hit only as a whole line (no prefix match)
//   H5 an @partial line is partial:true
//   H6 @closure lines are closure[]; recorded_total counts every recorded suite
//   H7 wrong tenant: repo B asks, repo A's rows are 0 rows and recorded_total 0
//   H8 more suites than lib.suite-loads.hits_max_suites is 413
//   R1 a body in bin/suite-loads.sh post's shape round-trips to the same file
//      set, the @closure and the @partial; the loads text never goes back
//   X1 EXPLAIN QUERY PLAN at 54,600 rows (3,900 suites x 14 nights, every
//      suite with loads on 7 of them): both hits statements use idx_suite_results_loads and scan no
//      suite_results; no new table, only the loads column
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { plan, fullScans } from './lib/d1-volume.bh-6727.js';
import { HITS_SQL, TOTAL_SQL, LOADS_KNOB_DEFAULTS } from '../src/routes/suite-loads.js';

const F = 'a'.repeat(64);
const F2 = 'b'.repeat(64);
const BEARER = { authorization: 'Bearer SECRET' };
const TOKEN = { 'x-suite-ledger-token': 'tok-fixture' };
const isoAgo = (s) => new Date(Date.now() - s * 1000).toISOString().replace(/\.\d{3}Z$/, 'Z');  // determinism: ok offsets from the server clock the route reads

let seq = 0;
const uniq = (p) => `example-org/${p}-${process.pid}-${++seq}`;

async function setup(t) {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable on this runtime'); return null; }
  const env = { DB: o.DB, HARNESS_SECRET: 'SECRET', SUITE_LEDGER_TOKEN: 'tok-fixture' };
  const call = async (method, path, body, headers = TOKEN) => {
    const res = await worker.fetch(new Request('https://jobs.test' + path, {
      method, headers: { 'content-type': 'application/json', ...headers },
      body: body === undefined ? undefined : JSON.stringify(body),
    }), env);
    return { status: res.status, body: await res.json() };
  };
  // The column and its index come with the first loads request (ensureColumns),
  // as in production; make them before a test reads the column directly.
  await call('POST', '/api/suite-results/loads/hits', { repo: 'example-org/setup', ctx: 'c', suites: [], paths: [], max_age_days: 1 });
  const knob = (k, v) => o.db.prepare("INSERT OR REPLACE INTO settings (key,value,note,actor,updated_at) VALUES (?,?,'t','t','2026-12-05T00:00:00Z')").run(`lib.suite-loads.${k}`, String(v));
  return { db: o.db, env, call, knob };
}

const ok = (suite, fingerprint = F) => ({ suite, fingerprint, status: 'ok', duration_s: 4 });
const record = (s, repo, ctx, items) => s.call('PUT', '/api/suite-results', { repo, ctx, run_id: `nightly-${++seq}`, items });
const putLoads = (s, repo, ctx, items, headers = TOKEN) => s.call('PUT', '/api/suite-results/loads', { repo, ctx, items }, headers);
const hits = (s, repo, ctx, suites, paths, max_age_days = 14, headers = TOKEN) =>
  s.call('POST', '/api/suite-results/loads/hits', { repo, ctx, suites, paths, max_age_days }, headers);
const loadsOf = (s, repo, suite) => s.db.prepare('SELECT loads FROM suite_results WHERE repo=? AND suite=?').all(repo, suite).map((r) => r.loads);

test('A1 no credential is 401 on both routes', async (t) => {
  const s = await setup(t);
  if (!s) return;
  assert.equal((await putLoads(s, uniq('a1'), 'c', [], {})).status, 401);
  assert.equal((await hits(s, uniq('a1'), 'c', [], [], 14, { 'x-suite-ledger-token': 'wrong' })).status, 401);
});

test('P1 a ci PUT stores loads on the rows the record step wrote', async (t) => {
  const s = await setup(t);
  if (!s) return;
  const repo = uniq('p1');
  assert.equal((await record(s, repo, 'ubuntu-latest', [ok('tests/a.sh'), ok('tests/b.sh')])).status, 200);
  const r = await putLoads(s, repo, 'ubuntu-latest', [
    { suite: 'tests/a.sh', fingerprint: F, loads: 'bin/lib/a.sh\ntests/a.sh' },
    { suite: 'tests/b.sh', fingerprint: F, loads: 'tests/b.sh' },
  ]);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.updated, 2);
  assert.equal(r.body.missing, 0);
  assert.equal(r.body.too_big, 0);
  assert.deepEqual(loadsOf(s, repo, 'tests/a.sh'), ['bin/lib/a.sh\ntests/a.sh']);
  assert.deepEqual(loadsOf(s, repo, 'tests/b.sh'), ['tests/b.sh']);
});

test('P2 a builder PUT is 403 and writes nothing', async (t) => {
  const s = await setup(t);
  if (!s) return;
  const repo = uniq('p2');
  await record(s, repo, 'c', [ok('tests/a.sh')]);
  const r = await putLoads(s, repo, 'c', [{ suite: 'tests/a.sh', fingerprint: F, loads: 'x/y.sh' }], BEARER);
  assert.equal(r.status, 403);
  assert.deepEqual(loadsOf(s, repo, 'tests/a.sh'), [null]);
});

test('P3 record = 0 answers off and changes nothing', async (t) => {
  const s = await setup(t);
  if (!s) return;
  const repo = uniq('p3');
  await record(s, repo, 'c', [ok('tests/a.sh')]);
  s.knob('record', 0);
  const r = await putLoads(s, repo, 'c', [{ suite: 'tests/a.sh', fingerprint: F, loads: 'x/y.sh' }]);
  assert.equal(r.status, 200);
  assert.equal(r.body.off, true);
  assert.deepEqual(loadsOf(s, repo, 'tests/a.sh'), [null]);
});

test('P4 an item with no ledger row is missing and inserts nothing', async (t) => {
  const s = await setup(t);
  if (!s) return;
  const repo = uniq('p4');
  await record(s, repo, 'c', [ok('tests/a.sh')]);
  const r = await putLoads(s, repo, 'c', [
    { suite: 'tests/a.sh', fingerprint: F, loads: 'x/a.sh' },
    { suite: 'tests/a.sh', fingerprint: F2, loads: 'x/a.sh' },
    { suite: 'tests/none.sh', fingerprint: F, loads: 'x/b.sh' },
  ]);
  assert.equal(r.status, 200);
  assert.equal(r.body.updated, 1);
  assert.equal(r.body.missing, 2);
  assert.equal(s.db.prepare('SELECT COUNT(*) AS n FROM suite_results WHERE repo=?').get(repo).n, 1);
});

test('P5 a value over max_loads_bytes is too_big and the row is untouched', async (t) => {
  const s = await setup(t);
  if (!s) return;
  const repo = uniq('p5');
  await record(s, repo, 'c', [ok('tests/a.sh'), ok('tests/b.sh')]);
  s.knob('max_loads_bytes', 20);
  const r = await putLoads(s, repo, 'c', [
    { suite: 'tests/a.sh', fingerprint: F, loads: 'bin/lib/a-very-long-name.sh' },
    { suite: 'tests/b.sh', fingerprint: F, loads: 'bin/lib/b.sh' },
  ]);
  assert.equal(r.status, 200);
  assert.equal(r.body.too_big, 1);
  assert.equal(r.body.updated, 1);
  assert.deepEqual(loadsOf(s, repo, 'tests/a.sh'), [null]);
  assert.deepEqual(loadsOf(s, repo, 'tests/b.sh'), ['bin/lib/b.sh']);
});

test('P6 over put_max_items is 413 naming the cap; the served knobs are the seeded rows', async (t) => {
  const s = await setup(t);
  if (!s) return;
  const repo = uniq('p6');
  await record(s, repo, 'c', [ok('tests/a.sh')]);
  const seeded = await putLoads(s, repo, 'c', [{ suite: 'tests/a.sh', fingerprint: F, loads: 'x/a.sh' }]);
  assert.equal(seeded.body.max_items, 200, 'the seed row lib.suite-loads.put_max_items');
  assert.equal(seeded.body.timeout_s, 30, 'the seed row lib.suite-loads.post_timeout_s');
  assert.equal(LOADS_KNOB_DEFAULTS.put_max_items, 200);
  s.knob('put_max_items', 2);
  const items = ['a', 'b', 'c'].map((x) => ({ suite: `tests/${x}.sh`, fingerprint: F, loads: 'x/a.sh' }));
  const r = await putLoads(s, repo, 'c', items);
  assert.equal(r.status, 413);
  assert.equal(r.body.max_items, 2);
  const r2 = await putLoads(s, repo, 'c', items.slice(0, 2));
  assert.equal(r2.status, 200);
  assert.equal(r2.body.max_items, 2);
});

test('P8 a builder row at the same key never takes the ci load record', async (t) => {
  const s = await setup(t);
  if (!s) return;
  const repo = uniq('p8');
  await record(s, repo, 'c', [ok('tests/a.sh')]);
  await s.call('PUT', '/api/suite-results', { repo, ctx: 'c', run_id: 'builder-1', items: [ok('tests/a.sh')] }, BEARER);
  const r = await putLoads(s, repo, 'c', [{ suite: 'tests/a.sh', fingerprint: F, loads: 'x/a.sh' }]);
  assert.equal(r.body.updated, 1);
  const rows = s.db.prepare('SELECT class, loads FROM suite_results WHERE repo=? ORDER BY class').all(repo).map((x) => [x.class, x.loads]);
  assert.deepEqual(rows, [['builder', null], ['ci', 'x/a.sh']]);
});

test('P7 the suite-results lookup answer is the same before and after a loads PUT', async (t) => {
  const s = await setup(t);
  if (!s) return;
  const repo = uniq('p7');
  await record(s, repo, 'c', [ok('tests/a.sh'), { ...ok('tests/b.sh'), status: 'fail' }]);
  const items = [{ suite: 'tests/a.sh', fingerprint: F }, { suite: 'tests/b.sh', fingerprint: F }];
  const before = await s.call('POST', '/api/suite-results/lookup', { repo, ctx: 'c', items });
  await putLoads(s, repo, 'c', items.map((i) => ({ ...i, loads: 'bin/lib/a.sh' })));
  const after = await s.call('POST', '/api/suite-results/lookup', { repo, ctx: 'c', items });
  assert.equal(before.status, 200);
  assert.deepEqual(after.body.hits, before.body.hits);
  assert.deepEqual(after.body.reds, before.body.reds);
  assert.equal(before.body.hits.length, 1);
});

// Two nights of tests/a.sh (fingerprints F then F2) and one of tests/b.sh.
async function twoNights(s, repo) {
  await record(s, repo, 'c', [ok('tests/a.sh', F), ok('tests/b.sh', F)]);
  await record(s, repo, 'c', [ok('tests/a.sh', F2)]);
  await putLoads(s, repo, 'c', [
    { suite: 'tests/a.sh', fingerprint: F, loads: 'bin/lib/old.sh\ntests/a.sh' },
    { suite: 'tests/a.sh', fingerprint: F2, loads: 'bin/lib/a.sh\nbin/lib/a.sh.bak\ntests/a.sh\n@closure\tbin/x.sh\n@closure\tbin/y.sh' },
    { suite: 'tests/b.sh', fingerprint: F, loads: 'tests/b.sh\n@partial\tsh' },
  ]);
  s.db.prepare('UPDATE suite_results SET updated_at=? WHERE repo=? AND fingerprint=?').run(isoAgo(2 * 86400), repo, F);
  s.db.prepare('UPDATE suite_results SET updated_at=? WHERE repo=? AND fingerprint=?').run(isoAgo(86400), repo, F2);
}
const bySuite = (b) => Object.fromEntries(b.rows.map((r) => [r.suite, r]));

test('H1-H6 the hits route: newest night, age window, asked suites, whole-line hits, partial, closure', async (t) => {
  const s = await setup(t);
  if (!s) return;
  const repo = uniq('h');
  await twoNights(s, repo);
  const r = await hits(s, repo, 'c', ['tests/a.sh', 'tests/b.sh'], ['bin/lib/a.sh', 'bin/lib/old.sh', 'bin/lib/a', 'tests/b.sh']);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  const m = bySuite(r.body);
  assert.equal(m['tests/a.sh'].fingerprint, F2, 'H1 the newest night wins');
  assert.deepEqual(m['tests/a.sh'].hits, ['bin/lib/a.sh'], 'H1/H4 only whole lines of the newest value');
  assert.equal(m['tests/a.sh'].partial, false);
  assert.deepEqual(m['tests/a.sh'].closure, ['bin/x.sh', 'bin/y.sh'], 'H6');
  assert.equal(m['tests/b.sh'].partial, true, 'H5');
  assert.deepEqual(m['tests/b.sh'].hits, ['tests/b.sh']);
  assert.equal(r.body.recorded_total, 2, 'H6');
  assert.ok(!('loads' in m['tests/a.sh']), 'the loads text never goes back');
  // H2: a 2-day window holds both suites; b.sh moved to 3 days old drops out.
  const r2 = await hits(s, repo, 'c', ['tests/a.sh', 'tests/b.sh'], [], 2);
  assert.deepEqual(Object.keys(bySuite(r2.body)).sort(), ['tests/a.sh', 'tests/b.sh']);
  s.db.prepare('UPDATE suite_results SET updated_at=? WHERE repo=? AND suite=?').run(isoAgo(3 * 86400), repo, 'tests/b.sh');
  const r3 = await hits(s, repo, 'c', ['tests/a.sh', 'tests/b.sh'], [], 2);
  assert.deepEqual(r3.body.rows.map((x) => x.suite), ['tests/a.sh'], 'H2 b.sh is past the window');
  assert.equal(r3.body.recorded_total, 1);
  // H3
  const r4 = await hits(s, repo, 'c', ['tests/b.sh'], [], 14);
  assert.deepEqual(r4.body.rows.map((x) => x.suite), ['tests/b.sh'], 'H3 a.sh was not asked');
  // A bad window is 400, never a default.
  for (const d of [0, -1, 1.5, '3', null]) {
    assert.equal((await hits(s, repo, 'c', ['tests/a.sh'], [], d)).status, 400, String(d));
  }
});

test('H7 wrong tenant: another repo or ctx sees 0 rows and recorded_total 0', async (t) => {
  const s = await setup(t);
  if (!s) return;
  const repo = uniq('h7');
  await twoNights(s, repo);
  for (const [rp, ctx] of [[uniq('other'), 'c'], [repo, 'other-ctx']]) {
    const r = await hits(s, rp, ctx, ['tests/a.sh', 'tests/b.sh'], ['tests/a.sh']);
    assert.equal(r.status, 200);
    assert.deepEqual(r.body.rows, []);
    assert.equal(r.body.recorded_total, 0);
  }
});

test('H8 more suites than hits_max_suites, or paths than hits_max_paths, is 413', async (t) => {
  const s = await setup(t);
  if (!s) return;
  s.knob('hits_max_suites', 2);
  const r = await hits(s, uniq('h8'), 'c', ['tests/a.sh', 'tests/b.sh', 'tests/c.sh'], []);
  assert.equal(r.status, 413);
  assert.equal(r.body.max_suites, 2);
  s.knob('hits_max_paths', 1);
  const r2 = await hits(s, uniq('h8'), 'c', ['tests/a.sh'], ['a/b.sh', 'a/c.sh']);
  assert.equal(r2.status, 413);
  assert.equal(r2.body.max_paths, 1);
});

test('R1 a poster-shaped body round-trips', async (t) => {
  const s = await setup(t);
  if (!s) return;
  const repo = uniq('r1');
  await record(s, repo, 'ubuntu-latest', [ok('tests/a-test.sh')]);
  // The exact value tests/suite-loads-post.bh-11459-test.sh S5 asserts the
  // poster sends for a real extract.
  const value = 'bin/lib/a.sh\nbin/lib/z.sh\ntests/a-test.sh\n@closure\tbin/x.sh\n@partial\tsh';
  const w = await putLoads(s, repo, 'ubuntu-latest', [{ suite: 'tests/a-test.sh', fingerprint: F, loads: value }]);
  assert.equal(w.body.updated, 1);
  const files = ['bin/lib/a.sh', 'bin/lib/z.sh', 'tests/a-test.sh', 'bin/x.sh', 'bin/lib/b.sh'];
  const r = await hits(s, repo, 'ubuntu-latest', ['tests/a-test.sh'], files);
  const row = r.body.rows[0];
  assert.deepEqual(row.hits, ['bin/lib/a.sh', 'bin/lib/z.sh', 'tests/a-test.sh']);
  assert.deepEqual(row.closure, ['bin/x.sh']);
  assert.equal(row.partial, true);
});

test('X1 at 54,600 rows both hits statements use idx_suite_results_loads; no new table', async (t) => {
  const s = await setup(t);
  if (!s) return;
  const ins = s.db.prepare(`INSERT INTO suite_results (repo, ctx, class, suite, fingerprint, status, duration_s, run_id, head_sha, ok_at,
      last_run_id, runs, fails, first_at, updated_at, loads) VALUES ('example-org/x1','ubuntu-latest','ci',?,?,'ok',5,?,NULL,?,?,1,0,?,?,?)`);
  s.db.exec('BEGIN');
  let n = 0;
  for (let night = 0; night < 14; night++) {
    const at = isoAgo((night + 1) * 86400);
    for (let k = 0; k < 3900; k++, n++) {
      const fp = (night * 10000 + k).toString(16).padStart(64, '0');
      ins.run(`tests/s${k}.sh`, fp, `run-${n}`, at, `run-${n}`, at, at, (night + k) % 2 ? null : `bin/lib/l${k % 50}.sh\ntests/s${k}.sh`);
    }
  }
  s.db.exec('COMMIT');
  s.db.exec('ANALYZE');
  const suites = Array.from({ length: 1000 }, (_, k) => `tests/s${k}.sh`);
  const binds = ['example-org/x1', 'ubuntu-latest', isoAgo(14 * 86400), JSON.stringify(suites)];
  for (const [name, sql, b] of [['hits', HITS_SQL, binds], ['total', TOTAL_SQL, binds.slice(0, 3)]]) {
    const p = plan(s.db, sql, ...b);
    const at = `${name}: ${JSON.stringify(p)}`;
    assert.ok(p.some((d) => d.includes('idx_suite_results_loads')), at);
    assert.deepEqual(fullScans(p, ['suite_results']), [], at);
  }
  const r = await hits(s, 'example-org/x1', 'ubuntu-latest', suites, ['tests/s0.sh']);
  assert.equal(r.status, 200);
  assert.equal(r.body.rows.length, 1000);
  assert.equal(r.body.recorded_total, 3900);
  // No new table: the tables after both routes ran are a fresh schema's tables.
  const names = (db) => db.prepare("SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_stat%' ORDER BY name").all().map((x) => x.name);
  const fresh = await openDb();
  assert.deepEqual(names(s.db), names(fresh.db), 'no new table');
  const idx = s.db.prepare('PRAGMA index_list(suite_results)').all().find((x) => x.name === 'idx_suite_results_loads');
  assert.equal(idx && idx.partial, 1, 'the index holds the recorded rows only (WHERE loads IS NOT NULL)');
  const cols = s.db.prepare('PRAGMA table_info(suite_results)').all().map((c) => c.name);
  assert.ok(cols.includes('loads'));
});
