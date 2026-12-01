// BH-9925 (slice C0): each project's hot files and hot SQL functions, measured
// daily on the box that owns it (bin/hot-files-fleet.sh), stored as rows.
// Driven through the REAL router (worker.fetch) against the composed schema on
// the node:sqlite shim, the conflict-hotspots-route.test.js way.
// The shell side is tests/hot-files-fleet.bh-9925-test.sh.
//   R0  schema creates both tables, applies twice, and a fresh DB self-creates
//   R1  PUT validation: each bad body is 400 and writes nothing
//   R2  an ok PUT then a GET: share order, total, truncated
//   R3  a non-ok PUT keeps the last good rows and last_ok_at
//   R4  day 1, 2, 3 on the list: days_on_list 1, 2, 3
//   R5  a failed run on day 2 keeps the list; an ok run on day 3 after the gap starts at 1
//   R6  a row off the list on day 2 and back on day 3 starts at 1
//   R7  a second ok run on the same day keeps days_on_list
//   R8  EXPLAIN QUERY PLAN of the list read on 6,000 seeded rows uses idx_hot_files_rank
//   R9  an unknown project is 200 with run null and an empty list
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { CREATED_TABLES } from '../src/lib/core.js';
import { jobsSchemaSql } from './lib/jobs-schema.js';

const SECRET = 'test-secret';
const SCHEMA = jobsSchemaSql();
const TABLES = ['hot_files', 'hot_file_runs'];
const SHA = 'b'.repeat(40);
const DAY1 = Date.parse('2024-11-10T04:41:00Z');
const DAY_MS = 86400000;
let seq = 0;
const uniq = (p) => `${p}-${process.pid}-${++seq}`;

const call = (DB, path, { method = 'GET', body } = {}) => {
  const req = new Request(`https://jobs.test${path}`, {
    method,
    headers: { 'content-type': 'application/json', authorization: `Bearer ${SECRET}` },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  return worker.fetch(req, { DB, HARNESS_SECRET: SECRET }).then(async (res) => ({
    status: res.status, body: await res.json().catch(() => null),
  }));
};
const put = (DB, b) => call(DB, '/api/hot-files', { method: 'PUT', body: b });
const get = (DB, qs) => call(DB, `/api/hot-files?${qs}`);
const cols = (db, table) => db.prepare(`PRAGMA table_info(${table})`).all().map((c) => [c.name, c.type, c.notnull, c.pk]);
const dump = (db, project) => db.prepare(
  'SELECT kind, name, changed_prs, pr_merges, first_seen_day, last_seen_day FROM hot_files WHERE project = ? ORDER BY kind, name',
).all(project).map((r) => ({ ...r }));
const runRow = (db, project) => {
  const r = db.prepare('SELECT * FROM hot_file_runs WHERE project = ?').get(project);
  return r ? { ...r } : null;
};
const okBody = (project, rows, extra = {}) => ({
  project, repo: 'example-org/project-3', box: 'project-3', status: 'ok', detail: null,
  window_days: 14, share_pct: 20, since: '2024-10-27T04:41:00Z', until: '2024-11-10T04:41:00Z', ref_sha: SHA,
  pr_merges: 103, other_commits: 4, files_total: Math.max(rows.length, 1), functions_total: 0, excluded: 2, rows, ...extra,
});
const F = (name, changed = 32) => ({ kind: 'file', name, changed_prs: changed });
const FN = (name, changed = 25) => ({ kind: 'function', name, changed_prs: changed });
const atDay = (t, n) => t.mock.timers.setTime(DAY1 + (n - 1) * DAY_MS);
const days = async (DB, project) => Object.fromEntries((await get(DB, `project=${project}`)).body.hot_files
  .map((r) => [`${r.kind}:${r.name}`, r.days_on_list]));

test('BH-9925 hot-files route', async (t) => {
  const probe = await openDb();
  if (probe === null) { t.skip('node:sqlite unavailable in this runtime'); return; }

  await t.test('R0 schema creates both tables; a second apply works; a fresh DB self-creates', async () => {
    for (const table of TABLES) {
      assert.match(SCHEMA, new RegExp(`CREATE TABLE IF NOT EXISTS ${table} \\(`));
      assert.ok(cols(probe.db, table).length > 0, `schema creates ${table}`);
      assert.ok(Array.isArray(CREATED_TABLES[table]) && CREATED_TABLES[table].length >= 1, `CREATED_TABLES.${table}`);
    }
    probe.db.exec(SCHEMA);
    const fresh = await openDb();
    for (const table of TABLES) fresh.db.exec(`DROP TABLE IF EXISTS ${table}`);
    const p = uniq('fresh');
    assert.equal((await get(fresh.DB, `project=${p}`)).status, 200);
    const w = await put(fresh.DB, okBody(p, [F('prisma/schema.prisma')]));
    assert.equal(w.status, 200, JSON.stringify(w.body));
    for (const table of TABLES) assert.deepEqual(cols(fresh.db, table), cols(probe.db, table), `${table} columns differ`);
  });

  await t.test('R1 every bad body is 400 and writes nothing', async () => {
    const { DB, db } = await openDb();
    const p = uniq('alpha');
    const bads = [
      ['bad status', okBody(p, [], { status: 'fine' })],
      ['bad kind', okBody(p, [{ kind: 'dir', name: 'x', changed_prs: 30 }])],
      ['duplicate (kind, name)', okBody(p, [F('a.ts'), F('a.ts', 30)], { files_total: 5 })],
      ['changed_prs > pr_merges', okBody(p, [F('a.ts', 104)])],
      ['changed_prs 0', okBody(p, [F('a.ts', 0)])],
      ['more than 500 rows', okBody(p, Array.from({ length: 501 }, (_, i) => F(`f${i}.ts`)), { files_total: 501 })],
      ['rows on a non-ok status', okBody(p, [F('a.ts')], { status: 'shallow' })],
      ['rows above the totals', okBody(p, [F('a.ts'), F('b.ts')], { files_total: 1, functions_total: 0 })],
      ['missing pr_merges', okBody(p, [], { pr_merges: undefined })],
      ['share_pct 0', okBody(p, [], { share_pct: 0 })],
      ['bad sha', okBody(p, [], { ref_sha: 'xyz' })],
      ['bad project', okBody('a b', [])],
    ];
    for (const [why, b] of bads) {
      const r = await put(DB, b);
      assert.equal(r.status, 400, `${why}: ${JSON.stringify(r.body)}`);
    }
    // the same kind and name twice is fine across kinds
    assert.equal((await put(DB, okBody(p, [F('x'), FN('x')], { files_total: 1, functions_total: 1 }))).status, 200);
    db.exec(`DELETE FROM hot_files; DELETE FROM hot_file_runs`);
    for (const [, b] of bads) await put(DB, b);
    assert.equal(db.prepare('SELECT COUNT(*) n FROM hot_files').get().n, 0);
    assert.equal(db.prepare('SELECT COUNT(*) n FROM hot_file_runs').get().n, 0);
  });

  await t.test('R2 an ok PUT then a GET returns the rows by share desc, with total and truncated', async () => {
    const { DB, db } = await openDb();
    const p = uniq('project-3');
    const other = uniq('beta');
    const w = await put(DB, okBody(p, [F('src/h2.ts', 21), F('prisma/schema.prisma', 32), FN('mk_erase_company', 25)],
      { files_total: 107, functions_total: 3 }));
    assert.equal(w.status, 200, JSON.stringify(w.body));
    assert.equal(w.body.stored, 3);
    assert.equal(w.body.run.status, 'ok');
    await put(DB, okBody(other, [F('other.ts', 50)]));
    const g = await get(DB, `project=${p}`);
    assert.equal(g.status, 200);
    assert.deepEqual(g.body.hot_files.map((r) => [r.kind, r.name, r.changed_prs, r.pr_merges, r.share_pct]), [
      ['file', 'prisma/schema.prisma', 32, 103, 20],
      ['function', 'mk_erase_company', 25, 103, 20],
      ['file', 'src/h2.ts', 21, 103, 20],
    ]);
    assert.equal(g.body.total, 3);
    assert.equal(g.body.truncated, false);
    assert.equal(g.body.run.files_total, 107);
    assert.equal(g.body.run.functions_total, 3);
    assert.equal(g.body.run.excluded, 2);
    assert.equal(g.body.run.repo, 'example-org/project-3');
    assert.equal(g.body.run.ref_sha, SHA);
    assert.equal(runRow(db, p).rows_stored, 3);
    const g2 = await get(DB, `project=${p}&limit=2`);
    assert.equal(g2.body.hot_files.length, 2);
    assert.equal(g2.body.truncated, true);
    assert.equal(g2.body.total, 3);
    // a re-PUT replaces the list, no duplicates, the other project untouched
    await put(DB, okBody(p, [F('prisma/schema.prisma', 33)]));
    assert.deepEqual(dump(db, p).map((r) => [r.kind, r.name, r.changed_prs]), [['file', 'prisma/schema.prisma', 33]]);
    assert.equal(dump(db, other).length, 1);
  });

  await t.test('R3 a non-ok PUT keeps the last good rows and last_ok_at', async () => {
    const { DB, db } = await openDb();
    const p = uniq('gamma');
    await put(DB, okBody(p, [F('a.ts')]));
    const before = dump(db, p);
    const okAt = runRow(db, p).last_ok_at;
    const r = await put(DB, { project: p, box: 'project-3', status: 'timeout', detail: 'hot-files.sh ran past 900s' });
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.equal(r.body.stored, 0);
    assert.equal(r.body.run.status, 'timeout');
    assert.deepEqual(dump(db, p), before);
    assert.equal(runRow(db, p).last_ok_at, okAt);
    assert.equal(runRow(db, p).detail, 'hot-files.sh ran past 900s');
  });

  await t.test('R4 day 1, day 2, day 3 on the list gives days_on_list 1, 2, 3', async (tt) => {
    tt.mock.timers.enable({ apis: ['Date'], now: DAY1 });
    const { DB } = await openDb();
    const p = uniq('streak');
    for (const n of [1, 2, 3]) {
      atDay(tt, n);
      await put(DB, okBody(p, [F('prisma/schema.prisma')]));
      assert.equal((await days(DB, p))['file:prisma/schema.prisma'], n, `day ${n}`);
    }
    const r = (await get(DB, `project=${p}`)).body.hot_files[0];
    assert.equal(r.first_seen_day, '2024-11-10');
    assert.equal(r.last_seen_day, '2024-11-12');
  });

  await t.test('R5 a failed run on day 2 keeps the list; an ok run on day 3 after the gap starts again at 1', async (tt) => {
    tt.mock.timers.enable({ apis: ['Date'], now: DAY1 });
    const { DB, db } = await openDb();
    const p = uniq('gap');
    atDay(tt, 1);
    await put(DB, okBody(p, [F('a.ts')]));
    atDay(tt, 2);
    await put(DB, { project: p, status: 'fetch-failed', detail: 'rc=128' });
    assert.equal(dump(db, p).length, 1, 'the failed run kept the list');
    assert.equal((await days(DB, p))['file:a.ts'], 1);
    atDay(tt, 3);
    await put(DB, okBody(p, [F('a.ts')]));
    assert.equal((await days(DB, p))['file:a.ts'], 1, 'a day with no ok run breaks the streak');
    assert.equal(dump(db, p)[0].first_seen_day, '2024-11-12');
  });

  await t.test('R6 a row off the list on day 2 and back on day 3 starts at 1; a kept row keeps its streak', async (tt) => {
    tt.mock.timers.enable({ apis: ['Date'], now: DAY1 });
    const { DB } = await openDb();
    const p = uniq('back');
    atDay(tt, 1);
    await put(DB, okBody(p, [F('a.ts'), F('b.ts')], { files_total: 2 }));
    atDay(tt, 2);
    await put(DB, okBody(p, [F('b.ts')]));
    atDay(tt, 3);
    await put(DB, okBody(p, [F('a.ts'), F('b.ts')], { files_total: 2 }));
    const d = await days(DB, p);
    assert.equal(d['file:a.ts'], 1, 'a.ts came back: a new streak');
    assert.equal(d['file:b.ts'], 3, 'b.ts stayed: 3 days');
  });

  await t.test('R7 a second ok run on the same day keeps days_on_list', async (tt) => {
    tt.mock.timers.enable({ apis: ['Date'], now: DAY1 });
    const { DB } = await openDb();
    const p = uniq('twice');
    atDay(tt, 1);
    await put(DB, okBody(p, [FN('mk_erase_company')], { functions_total: 1 }));
    atDay(tt, 2);
    await put(DB, okBody(p, [FN('mk_erase_company')], { functions_total: 1 }));
    tt.mock.timers.setTime(DAY1 + DAY_MS + 3600000);
    await put(DB, okBody(p, [FN('mk_erase_company')], { functions_total: 1 }));
    assert.equal((await days(DB, p))['function:mk_erase_company'], 2);
  });

  await t.test('R8 EXPLAIN QUERY PLAN of the list read on 6,000 seeded rows uses idx_hot_files_rank', async () => {
    const { db } = await openDb();
    const ins = db.prepare('INSERT INTO hot_files (project, kind, name, changed_prs, pr_merges, share_pct, window_days, '
      + 'since, until, ref_sha, first_seen_day, last_seen_day, run_at) VALUES (?, ?, ?, ?, 100, 20, 14, ?, ?, NULL, ?, ?, ?)');
    db.exec('BEGIN');
    for (let p = 0; p < 12; p++) {
      for (let i = 0; i < 500; i++) {
        ins.run(`proj-${p}`, i % 7 ? 'file' : 'function', `src/f${i}.ts`, 21 + (i % 70),
          '2024-10-27T00:00:00Z', '2024-11-10T00:00:00Z', '2024-11-10', '2024-11-10', '2024-11-10T04:41:00Z');
      }
    }
    db.exec('COMMIT');
    db.exec('ANALYZE');
    assert.equal(db.prepare('SELECT COUNT(*) n FROM hot_files').get().n, 6000);
    const plan = (sql) => db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all('proj-3', 50).map((r) => r.detail).join(' | ');
    const list = plan('SELECT kind, name, changed_prs, pr_merges, share_pct, window_days, since, until, ref_sha, '
      + 'first_seen_day, last_seen_day, run_at FROM hot_files WHERE project = ?1 ORDER BY changed_prs DESC, kind ASC, name ASC LIMIT ?2');
    assert.match(list, /idx_hot_files_rank/, list);
    assert.doesNotMatch(list, /USE TEMP B-TREE/, `the sort must come from the index: ${list}`);
    assert.doesNotMatch(list, /SCAN hot_files(?! USING)/, list);
    const n = db.prepare('EXPLAIN QUERY PLAN SELECT COUNT(*) AS n FROM hot_files WHERE project = ?1').all('proj-3')
      .map((r) => r.detail).join(' | ');
    assert.match(n, /USING (COVERING )?INDEX/, n);
  });

  await t.test('R9 an unknown project is 200 with run null and an empty list', async () => {
    const { DB } = await openDb();
    const g = await get(DB, `project=${uniq('nobody')}`);
    assert.equal(g.status, 200);
    assert.equal(g.body.run, null);
    assert.deepEqual(g.body.hot_files, []);
    assert.equal(g.body.total, 0);
    assert.equal((await get(DB, 'project=a%20b')).status, 400);
  });

  await t.test('R10 the PUT row cap and the GET limits are settings rows, with the code fallbacks', async () => {
    const own = await openDb();
    const p = uniq('knob');
    const setRow = (key, value) => own.db.prepare(
      "INSERT OR REPLACE INTO settings (key,value,note,actor,updated_at) VALUES (?,?,'t','test','2099-03-01T00:00:00Z')",
    ).run(key, value);
    const rows = Array.from({ length: 6 }, (_, i) => F(`src/k${i}.js`, 30 - i));
    assert.equal((await put(own.DB, okBody(p, rows))).status, 200);
    // Fallbacks: no row set, the GET returns all 6 under the default 50.
    let g = await get(own.DB, `project=${p}`);
    assert.equal(g.body.limit, 50);
    assert.equal(g.body.hot_files.length, 6);
    setRow('lane.hot-files-fleet.hot_files_list_default', '2');
    g = await get(own.DB, `project=${p}`);
    assert.equal(g.body.limit, 2);
    assert.equal(g.body.hot_files.length, 2);
    assert.equal(g.body.truncated, true);
    setRow('lane.hot-files-fleet.hot_files_list_max', '4');
    g = await get(own.DB, `project=${p}&limit=100`);
    assert.equal(g.body.limit, 4);
    assert.equal(g.body.hot_files.length, 4);
    // A row outside 1..500 uses the fallback, never a clamp.
    setRow('lane.hot-files-fleet.hot_files_list_max', '9999');
    assert.equal((await get(own.DB, `project=${p}&limit=100`)).body.limit, 100);
    setRow('lane.hot-files-fleet.hot_files_put_rows_max', '5');
    const over = await put(own.DB, okBody(p, rows));
    assert.equal(over.status, 400);
    assert.match(over.body.error, /at most 5/);
    assert.equal(dump(own.db, p).length, 6, 'a refused PUT writes nothing');
    assert.equal((await put(own.DB, okBody(p, rows.slice(0, 5)))).status, 200);
  });
});
