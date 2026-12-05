// BH-11258 (BH-9925 slice C1): the digest read GET /api/hot-files/digest. Driven through the REAL router
// (worker.fetch) against the composed schema on the node:sqlite shim, the
// hot-files-route.bh-9925.test.js way.
//   G1  two projects with rows and one with a failed run: all three, top N rows
//       each, total per project, in project order; the answer equals the
//       committed fixture test/fixtures/hot-files-digest.bh-11258.json, which
//       tests/daily-digest-hot-files.bh-11258-test.sh renders
//   G2  top absent = 3; top=0 and top=abc = 3; top above the list-max row = the list-max
//   G3  an open hot_file_ticket ledger row puts ticket on its row; a closed row
//       does not appear; a detail that is not JSON gives ticket null; a function
//       row of the same name as a ticketed file has ticket null
//   G4  EXPLAIN QUERY PLAN of the ledger, count and page reads on 6,000 hot_files + 20,000 ledgers rows
//   G5  GET /api/hot-files: a ledger row for "alpha <path>" gives that file row
//       ticket {id,key,url,status}; a closed row shows status closed; a row of
//       project alpha2 never leaks into alpha (the key range); a function row is
//       null; an http:// url is null; EXPLAIN of the key-range read uses the PK
//   G6  the route table holds GET /api/hot-files/digest exactly once
// Regenerate the fixture: WRITE_FIXTURE=1 node --test test/hot-files-digest.bh-11258.test.js
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, writeFileSync, readdirSync } from 'node:fs';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';

const SECRET = 'test-secret';
const SHA = 'b'.repeat(40);
const DAY1 = Date.parse('2024-11-08T04:41:00Z');
const DAY_MS = 86400000;
const FIXTURE = new URL('./fixtures/hot-files-digest.bh-11258.json', import.meta.url);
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
const digest = (DB, qs = '') => call(DB, `/api/hot-files/digest${qs ? `?${qs}` : ''}`);
const okBody = (project, rows, extra = {}) => ({
  project, repo: 'example-org/project-3', box: 'project-3', status: 'ok', detail: null,
  window_days: 14, share_pct: 20, since: '2024-10-27T04:41:00Z', until: '2024-11-10T04:41:00Z', ref_sha: SHA,
  pr_merges: 103, other_commits: 4, files_total: Math.max(rows.length, 1), functions_total: 1, excluded: 2, rows, ...extra,
});
const F = (name, changed = 32) => ({ kind: 'file', name, changed_prs: changed });
const FN = (name, changed = 25) => ({ kind: 'function', name, changed_prs: changed });
const ledger = (db, key, status, detail, updated = '2024-11-10T05:11:00Z') => db.prepare(
  "INSERT OR REPLACE INTO ledgers (kind, key, status, actor, detail, created_at, updated_at) VALUES ('hot_file_ticket', ?, ?, 'test', ?, ?, ?)",
).run(key, status, typeof detail === 'string' ? detail : JSON.stringify(detail), updated, updated);
const setRow = (db, key, value) => db.prepare(
  "INSERT OR REPLACE INTO settings (key,value,note,actor,updated_at) VALUES (?,?,'t','test','2099-03-01T00:00:00Z')",
).run(key, value);
const TICKET = {
  id: '12000', key: 'BH-12000', url: 'https://github.com/o/r/issues/12000',
  title: 'Split or generate prisma/schema.prisma [hot-0123456789ab]', filed_at: '2024-11-10T05:11:00Z',
  streak_start: '2024-11-08', project: 'alpha', path: 'prisma/schema.prisma',
};
const ALPHA = [F('prisma/schema.prisma', 32), F('bin/x.sh', 25), FN('public.erase_company', 22), F('a.ts', 21), F('b.ts', 21)];

test('BH-11258 hot-files digest', async (t) => {
  const probe = await openDb();
  if (probe === null) { t.skip('node:sqlite unavailable in this runtime'); return; }

  await t.test('G1 the fixture scenario: alpha (5 rows, top 3), beta (ok, 0 rows), gamma (fetch-failed)', async (tt) => {
    tt.mock.timers.enable({ apis: ['Date'], now: DAY1 });
    const { DB, db } = await openDb();
    for (const n of [0, 1, 2]) {
      tt.mock.timers.setTime(DAY1 + n * DAY_MS);
      assert.equal((await put(DB, okBody('alpha', ALPHA))).status, 200);
    }
    assert.equal((await put(DB, okBody('beta', [], { files_total: 0, functions_total: 0 }))).status, 200);
    assert.equal((await put(DB, { project: 'gamma', box: 'project-3', status: 'fetch-failed', detail: 'fetch timed out' })).status, 200);
    ledger(db, 'alpha prisma/schema.prisma', 'open', TICKET);
    const g = await digest(DB, 'top=3');
    assert.equal(g.status, 200, JSON.stringify(g.body));
    assert.equal(g.body.ok, true);
    assert.equal(g.body.top, 3);
    assert.deepEqual(g.body.projects.map((p) => p.project), ['alpha', 'beta', 'gamma']);
    const [a, b, c] = g.body.projects;
    assert.equal(a.total, 5);
    assert.deepEqual(a.rows.map((r) => r.name), ['prisma/schema.prisma', 'bin/x.sh', 'public.erase_company']);
    assert.equal(a.rows[0].days_on_list, 3);
    assert.deepEqual(a.rows[0].ticket, { id: '12000', key: 'BH-12000', url: 'https://github.com/o/r/issues/12000' });
    assert.equal(a.rows[1].ticket, null);
    assert.equal(a.rows[2].ticket, null);
    assert.equal(b.total, 0);
    assert.deepEqual(b.rows, []);
    assert.equal(b.run.status, 'ok');
    assert.equal(c.total, 0);
    assert.equal(c.run.status, 'fetch-failed');
    assert.equal(c.run.last_ok_at, null);
    const fixed = { ...g.body, as_of: 'FIXED' };
    if (process.env.WRITE_FIXTURE === '1') writeFileSync(FIXTURE, `${JSON.stringify(fixed, null, 2)}\n`);
    assert.deepEqual(fixed, JSON.parse(readFileSync(FIXTURE, 'utf8')),
      'the answer drifted from the committed fixture the shell digest test renders (WRITE_FIXTURE=1 to regenerate)');
  });

  await t.test('G2 top: absent, 0 and abc are 3; above the list-max row is the list-max', async () => {
    const { DB, db } = await openDb();
    const p = uniq('top');
    const rows = Array.from({ length: 8 }, (_, i) => F(`src/t${i}.ts`, 40 - i));
    assert.equal((await put(DB, okBody(p, rows))).status, 200);
    for (const qs of ['', 'top=0', 'top=abc', 'top=-2']) {
      const g = await digest(DB, qs);
      assert.equal(g.status, 200);
      assert.equal(g.body.top, 3, qs);
      assert.equal(g.body.projects[0].rows.length, 3, qs);
      assert.equal(g.body.projects[0].total, 8, qs);
    }
    assert.equal((await digest(DB, 'top=6')).body.projects[0].rows.length, 6);
    setRow(db, 'lane.hot-files-fleet.hot_files_list_max', '5');
    const g = await digest(DB, 'top=7');
    assert.equal(g.body.top, 5);
    assert.equal(g.body.projects[0].rows.length, 5);
  });

  await t.test('G3 open ledger row links; closed row does not; bad detail is null; http url dropped; function row null', async () => {
    const { DB, db } = await openDb();
    const p = uniq('tk');
    assert.equal((await put(DB, okBody(p, [F('a.ts', 30), F('b.ts', 29), F('c.ts', 28), FN('a.ts', 27)]))).status, 200);
    ledger(db, `${p} a.ts`, 'open', { id: '7', key: 'X-7', url: 'https://t/7' });
    ledger(db, `${p} b.ts`, 'closed', { id: '8', key: 'X-8', url: 'https://t/8' });
    ledger(db, `${p} c.ts`, 'open', '{not json');
    const rows = (await digest(DB, 'top=3')).body.projects[0].rows;
    assert.deepEqual(rows[0].ticket, { id: '7', key: 'X-7', url: 'https://t/7' });
    assert.equal(rows[1].ticket, null, 'a closed ticket is not in the digest');
    assert.equal(rows[2].ticket, null, 'a detail that is not JSON is null, not a throw');
    const fn = (await digest(DB, 'top=4')).body.projects[0].rows[3];
    assert.deepEqual([fn.kind, fn.name, fn.ticket], ['function', 'a.ts', null], 'a function row never carries the file ticket of the same name');
    ledger(db, `${p} a.ts`, 'open', { id: '7', key: 'X-7', url: 'http://t/7' });
    assert.deepEqual((await digest(DB, 'top=3')).body.projects[0].rows[0].ticket, { id: '7', key: 'X-7', url: null });
  });

  await t.test('G4 EXPLAIN QUERY PLAN on 6,000 hot_files and 20,000 ledgers rows uses the indexes', async () => {
    const { db } = await openDb();
    const ins = db.prepare('INSERT INTO hot_files (project, kind, name, changed_prs, pr_merges, share_pct, window_days, '
      + 'since, until, ref_sha, first_seen_day, last_seen_day, run_at) VALUES (?, ?, ?, ?, 100, 20, 14, ?, ?, NULL, ?, ?, ?)');
    const led = db.prepare('INSERT INTO ledgers (kind, key, status, actor, detail, created_at, updated_at) VALUES (?, ?, ?, NULL, NULL, ?, ?)');
    db.exec('BEGIN');
    for (let p = 0; p < 12; p++) {
      for (let i = 0; i < 500; i++) {
        ins.run(`proj-${p}`, i % 7 ? 'file' : 'function', `src/f${i}.ts`, 21 + (i % 70),
          '2024-10-27T00:00:00Z', '2024-11-10T00:00:00Z', '2024-11-10', '2024-11-10', '2024-11-10T04:41:00Z');
      }
    }
    const kinds = ['hot_file_ticket', 'merge', 'deploy', 'pr_state', 'daily_digest'];
    for (let i = 0; i < 20000; i++) {
      const at = new Date(Date.UTC(2024, 0, 1) + i * 60000).toISOString().replace(/\.\d{3}Z$/, 'Z');
      led.run(kinds[i % 5], `proj-${i % 12} src/f${i}.ts`, i % 3 ? 'open' : 'closed', at, at);
    }
    db.exec('COMMIT');
    db.exec('ANALYZE');
    assert.equal(db.prepare('SELECT COUNT(*) n FROM hot_files').get().n, 6000);
    assert.equal(db.prepare('SELECT COUNT(*) n FROM ledgers').get().n >= 20000, true);
    const plan = (sql, ...b) => db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all(...b).map((r) => r.detail).join(' | ');
    // T1: the open tickets on idx_ledgers_kind_status_updated.
    const open = plan("SELECT key, status, detail FROM ledgers WHERE kind = 'hot_file_ticket' AND status = 'open' "
      + 'ORDER BY updated_at DESC LIMIT ?1', 500);
    assert.match(open, /idx_ledgers_kind_status_updated/, open);
    assert.doesNotMatch(open, /USE TEMP B-TREE/, open);
    // T1: the per-project counts (covering, no sort) and the ranked page per project.
    const route = await import('../src/routes/hot-files-digest.js');
    assert.equal(route.COUNT_SQL, COUNT_SQL, 'the route sends the count read this test explains');
    assert.equal(route.TOP_SQL, TOP_SQL, 'the route sends the page read this test explains');
    const cnt = plan(COUNT_SQL);
    assert.match(cnt, /USING COVERING INDEX idx_hot_files_rank/, cnt);
    assert.doesNotMatch(cnt, /USE TEMP B-TREE/, cnt);
    const page = plan(TOP_SQL, 'proj-3', 3);
    assert.match(page, /idx_hot_files_rank \(project=\?\)/, page);
    assert.doesNotMatch(page, /USE TEMP B-TREE/, page);
  });

  await t.test('G5 GET /api/hot-files carries the linked ticket; the key range holds one project', async () => {
    const { DB, db } = await openDb();
    const p = uniq('alpha');
    const p2 = `${p}2`;
    assert.equal((await put(DB, okBody(p, [F('prisma/schema.prisma', 32), F('bin/x.sh', 30), F('c.ts', 28), FN('public.erase_company', 25)]))).status, 200);
    assert.equal((await put(DB, okBody(p2, [F('bin/x.sh', 30)]))).status, 200);
    ledger(db, `${p} prisma/schema.prisma`, 'open', TICKET);
    ledger(db, `${p} c.ts`, 'closed', { id: '9', key: 'BH-9', url: 'http://t/9' });
    ledger(db, `${p2} bin/x.sh`, 'open', { id: '5', key: 'BH-5', url: 'https://t/5' });
    ledger(db, `${p} public.erase_company`, 'open', { id: '6', key: 'BH-6', url: 'https://t/6' });
    const g = await call(DB, `/api/hot-files?project=${p}`);
    assert.equal(g.status, 200, JSON.stringify(g.body));
    const by = Object.fromEntries(g.body.hot_files.map((r) => [`${r.kind} ${r.name}`, r.ticket]));
    assert.deepEqual(by['file prisma/schema.prisma'],
      { id: '12000', key: 'BH-12000', url: 'https://github.com/o/r/issues/12000', status: 'open' });
    assert.equal(by['file bin/x.sh'], null, 'the alpha2 ledger row must not leak into alpha');
    assert.deepEqual(by['file c.ts'], { id: '9', key: 'BH-9', url: null, status: 'closed' }, 'http:// url is dropped');
    assert.equal(by['function public.erase_company'], null, 'a function row never carries a ticket');
    const g2 = await call(DB, `/api/hot-files?project=${p2}`);
    assert.deepEqual(g2.body.hot_files[0].ticket, { id: '5', key: 'BH-5', url: 'https://t/5', status: 'open' });
    // EXPLAIN: the route sends this key-range read, and it uses the ledgers PK.
    const route = await import('../src/routes/hot-files.js');
    assert.equal(route.TICKET_SQL, TICKET_SQL, 'the route sends the ledger read this test explains');
    // The binds the route sends select this project's ledger rows and no other.
    let binds = null;
    const spy = { ...DB, prepare: (sql) => {
      const st = DB.prepare(sql);
      if (sql !== TICKET_SQL) return st;
      return { ...st, bind: (...a) => { binds = a; return st.bind(...a); } };
    } };
    assert.equal((await call(spy, `/api/hot-files?project=${p}`)).status, 200);
    assert.ok(binds, 'the route reads the ledger with TICKET_SQL');
    const keys = db.prepare(TICKET_SQL).all(...binds).map((r) => r.key).sort();
    assert.deepEqual(keys, [`${p} c.ts`, `${p} prisma/schema.prisma`, `${p} public.erase_company`]);
    const plan = db.prepare(`EXPLAIN QUERY PLAN ${TICKET_SQL}`).all(`${p} `, `${p}!`, 500).map((r) => r.detail).join(' | ');
    assert.match(plan, /sqlite_autoindex_ledgers_1 \(kind=\? AND key>\? AND key<\?\)/, plan);
  });

  await t.test('G6 the route table holds GET /api/hot-files/digest exactly once', () => {
    const dir = new URL('./route-table.d/', import.meta.url);
    const lines = readdirSync(dir).filter((f) => f.endsWith('.txt'))
      .flatMap((f) => readFileSync(new URL(f, dir), 'utf8').split('\n'))
      .map((l) => l.trim()).filter((l) => l === 'GET /api/hot-files/digest');
    assert.equal(lines.length, 1);
  });
});

// The T1 reads; G4 asserts the route exports and sends these same texts.
const COUNT_SQL = 'SELECT project, COUNT(*) AS n FROM hot_files GROUP BY project';
const TOP_SQL = 'SELECT kind, name, changed_prs, pr_merges, share_pct, window_days, first_seen_day, last_seen_day '
  + 'FROM hot_files WHERE project = ?1 ORDER BY changed_prs DESC, kind ASC, name ASC LIMIT ?2';
const TICKET_SQL = "SELECT key, status, detail FROM ledgers WHERE kind = 'hot_file_ticket' AND key >= ?1 AND key < ?2 LIMIT ?3";
