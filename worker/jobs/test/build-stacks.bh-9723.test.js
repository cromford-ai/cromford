// BH-9723: the build_stacks table and its routes, driven through the REAL
// worker.fetch against the composed jobs schema (the node:sqlite D1 shim).
//
//   S1  POST inserts a row on (repo, key); a second POST updates the same row
//       (created_at kept, updated_at moved); the repo is stored lower case
//   S2  400 on each bad field; no bearer is 401; no row written
//   S3  GET ?repo=&key= returns the one row (any repo case); another repo
//       or key sees 0 rows
//   S4  GET ?repo=&blocker_pr=[&status=] returns that blocker's rows only
//   S5  GET /held-due?now= returns due held rows across repos, oldest
//       recheck_at first; a stacked row, a row not due, and a row past (or
//       with no) hold_deadline_at are not in it
//   S6  list_max caps both lists and sets truncated only past the cap
//   S7  the seed rows
//   S8  retention: dry run deletes nothing; a live run deletes an old
//       retargeted and an old replanned row, and keeps a fresh replanned row
//       and an old stacked and an old held row
//   S9  EXPLAIN QUERY PLAN on 5,000 seeded rows: each read uses its index
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';

const SECRET = 'test-secret-fixture';
const DAY = 86400e3;
const isoSec = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, 'Z');
const req = (DB, method, path, body, { bearer = true } = {}) => worker.fetch(new Request(`https://jobs.test${path}`, {
  method,
  headers: { ...(bearer ? { authorization: `Bearer ${SECRET}` } : {}), 'content-type': 'application/json' },
  ...(body === undefined ? {} : { body: JSON.stringify(body) }),
}), { DB, HARNESS_SECRET: SECRET }).then(async (res) => ({ status: res.status, body: await res.json().catch(() => null) }));
const row = (over = {}) => ({
  repo: 'o/r-s', key: 'BH-1', ticket_id: '1', blocker_key: 'BH-2', blocker_pr: 12,
  blocker_branch: 'ticket/bh-2', depth: 1, status: 'stacked', ...over,
});
const put = (DB, over, o) => req(DB, 'POST', '/api/build-stacks', row(over), o);
const get = (DB, qs) => req(DB, 'GET', `/api/build-stacks?${qs}`);
const rowsOf = (db, repo) => db.prepare('SELECT * FROM build_stacks WHERE repo=? ORDER BY id').all(repo);

test('BH-9723 build stacks', async (t) => {
  const probe = await openDb();
  if (probe === null) { t.skip('node:sqlite unavailable in this runtime'); return; }

  await t.test('S1 POST upserts on (repo, key)', async () => {
    const { DB, db } = await openDb();
    const a = await put(DB, { repo: 'O/R-S1' });
    assert.equal(a.status, 200, JSON.stringify(a.body));
    assert.equal(a.body.row.repo, 'o/r-s1');
    assert.equal(a.body.row.status, 'stacked');
    assert.equal(a.body.row.depth, 1);
    assert.equal(a.body.row.rechecks, 0);
    db.prepare("UPDATE build_stacks SET created_at='2026-11-01T00:00:00Z', updated_at='2026-11-01T00:00:00Z'").run();
    const b = await put(DB, {
      repo: 'o/r-s1', status: 'held', blocker_pr: null, blocker_branch: '', depth: 0,
      hold_deadline_at: '2026-11-16T00:00:00Z', recheck_at: '2026-11-15T01:00:00Z', rechecks: 2,
    });
    assert.equal(b.status, 200, JSON.stringify(b.body));
    const rows = rowsOf(db, 'o/r-s1');
    assert.equal(rows.length, 1);
    assert.equal(rows[0].id, a.body.row.id);
    assert.equal(rows[0].status, 'held');
    assert.equal(rows[0].blocker_pr, null);
    assert.equal(rows[0].rechecks, 2);
    assert.equal(rows[0].recheck_at, '2026-11-15T01:00:00Z');
    assert.equal(rows[0].hold_deadline_at, '2026-11-16T00:00:00Z');
    assert.equal(rows[0].created_at, '2026-11-01T00:00:00Z');
    assert.notEqual(rows[0].updated_at, '2026-11-01T00:00:00Z');
  });

  await t.test('S2 bad fields are 400, no bearer is 401, no row written', async () => {
    const { DB, db } = await openDb();
    for (const [over, field] of [
      [{ repo: 'no-slash' }, 'repo'],
      [{ key: '' }, 'key'],
      [{ key: '../x' }, 'key'],
      [{ blocker_key: 'a b' }, 'blocker_key'],
      [{ blocker_pr: 0 }, 'blocker_pr'],
      [{ blocker_pr: '12' }, 'blocker_pr'],
      [{ blocker_branch: 'ticket/../x' }, 'blocker_branch'],
      [{ blocker_branch: '-x' }, 'blocker_branch'],
      [{ depth: 1.5 }, 'depth'],
      [{ depth: -1 }, 'depth'],
      [{ status: 'open' }, 'status'],
      [{ recheck_at: 'tomorrow' }, 'recheck_at'],
      [{ hold_deadline_at: '2026-11-15' }, 'hold_deadline_at'],
      [{ rechecks: -1 }, 'rechecks'],
      [{ ticket_id: 'x'.repeat(65) }, 'ticket_id'],
    ]) {
      const r = await put(DB, { repo: 'o/r-s2', ...over });
      assert.equal(r.status, 400, `${JSON.stringify(over)}: ${JSON.stringify(r.body)}`);
      assert.equal(r.body.error, field);
    }
    assert.equal((await put(DB, { repo: 'o/r-s2' }, { bearer: false })).status, 401);
    assert.equal(rowsOf(db, 'o/r-s2').length, 0);
    assert.equal((await get(DB, 'repo=o%2Fr-s2')).status, 400);
    assert.equal((await get(DB, 'repo=o%2Fr-s2&blocker_pr=x')).body.error, 'blocker_pr');
    assert.equal((await req(DB, 'GET', '/api/build-stacks/held-due?now=soon')).body.error, 'now');
  });

  await t.test('S3 GET by key', async () => {
    const { DB } = await openDb();
    await put(DB, { repo: 'o/r-s3', key: 'BH-31' });
    await put(DB, { repo: 'o/r-s3', key: 'BH-32', depth: 2 });
    await put(DB, { repo: 'o/r-s3-other', key: 'BH-31' });
    const r = await get(DB, 'repo=O%2FR-S3&key=BH-32');
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.deepEqual(r.body.rows.map((x) => [x.repo, x.key, x.depth]), [['o/r-s3', 'BH-32', 2]]);
    assert.equal(r.body.truncated, false);
    // Wrong tenant: another repo, or a key with no row, sees 0 rows.
    assert.deepEqual((await get(DB, 'repo=o%2Fr-none&key=BH-32')).body.rows, []);
    assert.deepEqual((await get(DB, 'repo=o%2Fr-s3&key=BH-99')).body.rows, []);
  });

  await t.test('S4 GET by blocker_pr, with a status filter', async () => {
    const { DB } = await openDb();
    await put(DB, { repo: 'o/r-s4', key: 'BH-41', blocker_pr: 40 });
    await put(DB, { repo: 'o/r-s4', key: 'BH-42', blocker_pr: 40, status: 'retargeted' });
    await put(DB, { repo: 'o/r-s4', key: 'BH-43', blocker_pr: 44 });
    await put(DB, { repo: 'o/r-s4-other', key: 'BH-41', blocker_pr: 40 });
    const all = await get(DB, 'repo=o%2Fr-s4&blocker_pr=40');
    assert.deepEqual(all.body.rows.map((x) => x.key), ['BH-41', 'BH-42']);
    const st = await get(DB, 'repo=o%2Fr-s4&blocker_pr=40&status=stacked');
    assert.deepEqual(st.body.rows.map((x) => x.key), ['BH-41']);
    assert.equal((await get(DB, 'repo=o%2Fr-s4&blocker_pr=40&status=gone')).body.error, 'status');
  });

  await t.test('S5 held-due', async () => {
    const { DB } = await openDb();
    const dl = '2026-11-15T10:00:00Z';
    await put(DB, { repo: 'o/r-s5', key: 'BH-51', status: 'held', recheck_at: '2026-11-15T02:00:00Z', hold_deadline_at: dl });
    await put(DB, { repo: 'o/r-s5b', key: 'BH-52', status: 'held', recheck_at: '2026-11-15T01:00:00Z', hold_deadline_at: dl });
    await put(DB, { repo: 'o/r-s5', key: 'BH-53', status: 'held', recheck_at: '2026-11-15T09:00:00Z', hold_deadline_at: dl });
    await put(DB, { repo: 'o/r-s5', key: 'BH-54', status: 'stacked', recheck_at: '2026-11-15T00:00:00Z', hold_deadline_at: dl });
    // Past its deadline (the BH-9283 cap decides; bs_recheck does not move it),
    // and a row with no deadline: neither is due, or both would stay at the
    // head of the list on every drain.
    await put(DB, { repo: 'o/r-s5', key: 'BH-55', status: 'held', recheck_at: '2026-11-14T20:00:00Z', hold_deadline_at: '2026-11-15T02:59:59Z' });
    await put(DB, { repo: 'o/r-s5', key: 'BH-56', status: 'held', recheck_at: '2026-11-14T21:00:00Z' });
    const r = await req(DB, 'GET', '/api/build-stacks/held-due?now=2026-11-15T03:00:00Z');
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.deepEqual(r.body.rows.map((x) => [x.repo, x.key]), [['o/r-s5b', 'BH-52'], ['o/r-s5', 'BH-51']]);
    assert.equal(r.body.truncated, false);
  });

  await t.test('S6 list_max caps the lists and sets truncated', async () => {
    const { DB, db } = await openDb();
    db.prepare("UPDATE settings SET value='2' WHERE key='build_stacks.list_max'").run();
    for (const k of ['BH-61', 'BH-62']) await put(DB, { repo: 'o/r-s6', key: k, blocker_pr: 60, status: 'held', recheck_at: '2026-11-15T00:00:00Z', hold_deadline_at: '2026-11-16T00:00:00Z' });
    let l = await get(DB, 'repo=o%2Fr-s6&blocker_pr=60');
    assert.equal(l.body.truncated, false);
    assert.equal(l.body.rows.length, 2);
    await put(DB, { repo: 'o/r-s6', key: 'BH-63', blocker_pr: 60, status: 'held', recheck_at: '2026-11-15T00:00:00Z', hold_deadline_at: '2026-11-16T00:00:00Z' });
    l = await get(DB, 'repo=o%2Fr-s6&blocker_pr=60');
    assert.equal(l.body.truncated, true);
    assert.equal(l.body.rows.length, 2);
    const h = await req(DB, 'GET', '/api/build-stacks/held-due?now=2026-11-15T03:00:00Z');
    assert.equal(h.body.truncated, true);
    assert.equal(h.body.rows.length, 2);
  });

  await t.test('S7 the seed rows', async () => {
    const { db } = await openDb();
    const v = (k) => db.prepare('SELECT value FROM settings WHERE key=?').get(k)?.value;
    assert.equal(v('build_stack.enabled'), '1');
    assert.equal(v('build_stack.max_depth'), '2');
    assert.equal(v('build_stacks.retention_days'), '30');
    assert.equal(v('build_stacks.list_max'), '200');
    assert.equal(v('build_stack.recheck_per_drain'), '5');
  });

  await t.test('S8 retention deletes old retargeted/replanned rows only', async () => {
    const { DB, db } = await openDb();
    const old = isoSec(Date.now() - 31 * DAY);  // determinism: ok the retention route cuts at its own clock, so the seed is relative to it
    const fresh = isoSec(Date.now() - 1 * DAY);  // determinism: ok same anchor as above
    const mk = async (key, status) => (await put(DB, { repo: 'o/r-s8', key, status })).body.row.id;
    const ids = {
      retargeted: await mk('BH-81', 'retargeted'), replanned: await mk('BH-82', 'replanned'),
      recent: await mk('BH-83', 'replanned'), stacked: await mk('BH-84', 'stacked'), held: await mk('BH-85', 'held'),
    };
    for (const k of ['retargeted', 'replanned', 'stacked', 'held']) db.prepare('UPDATE build_stacks SET updated_at=? WHERE id=?').run(old, ids[k]);
    db.prepare('UPDATE build_stacks SET updated_at=? WHERE id=?').run(fresh, ids.recent);
    const run = () => worker.fetch(new Request('https://jobs.test/api/retention/run', {
      method: 'POST', headers: { authorization: `Bearer ${SECRET}`, 'content-type': 'application/json' }, body: '{}',
    }), { DB, HARNESS_SECRET: SECRET }).then((r) => r.json());
    const dry = await run();
    assert.equal(dry.dry_run, true);
    assert.equal(dry.rules.find((r) => r.rule === 'build_stacks.done').counted, 2);
    assert.equal(rowsOf(db, 'o/r-s8').length, 5);
    db.prepare("UPDATE settings SET value='0' WHERE key='retention.dry_run'").run();
    const live = await run();
    const rule = live.rules.find((r) => r.rule === 'build_stacks.done');
    assert.equal(rule.error, null);
    assert.equal(rule.removed, 2);
    assert.deepEqual(rowsOf(db, 'o/r-s8').map((r) => r.id), [ids.recent, ids.stacked, ids.held]);
  });

  await t.test('S9 the hot reads use their indexes on 5,000 seeded rows', async () => {
    const { db } = await openDb();
    const now = Date.parse('2026-11-15T00:00:00Z');
    const st = ['stacked', 'held', 'retargeted', 'replanned'];
    const ins = db.prepare(`INSERT INTO build_stacks (repo, key, blocker_key, blocker_pr, blocker_branch, depth, status, recheck_at, rechecks, created_at, updated_at)
      VALUES (?,?,?,?,?,?,?,?,?,?,?)`);
    db.exec('BEGIN');
    for (let i = 0; i < 5000; i++) {
      ins.run(`o/r-${i % 7}`, `BH-${i}`, `BH-${i + 1}`, 1000 + (i % 300), `ticket/bh-${i + 1}`, i % 3, st[i % 4],
        isoSec(now - i * 60e3), 0, isoSec(now - i * 3600e3), isoSec(now - i * 3600e3));
    }
    db.exec('COMMIT');
    db.exec('ANALYZE');
    const plan = (sql, ...b) => db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all(...b).map((x) => x.detail);
    const uses = (lines, idx) => assert.ok(lines.some((l) => l.includes(idx)), `${idx} not used: ${lines.join(' | ')}`);
    const noScan = (lines) => assert.deepEqual(lines.filter((l) => /^SCAN build_stacks\b/.test(l) && !/USING/.test(l)), [], lines.join(' | '));
    const { SQL } = await import('../src/routes/build-stacks.js');
    let l = plan(SQL.byKey, 'o/r-1', 'BH-8'); noScan(l); uses(l, 'uq_build_stacks_key');
    l = plan(SQL.byBlocker, 'o/r-1', 1001, 201); noScan(l); uses(l, 'idx_build_stacks_blocker');
    l = plan(SQL.byBlockerStatus, 'o/r-1', 1001, 'stacked', 201); noScan(l); uses(l, 'idx_build_stacks_blocker');
    l = plan(SQL.heldDue, isoSec(now), 201); noScan(l); uses(l, 'idx_build_stacks_hold');
    noScan(plan(SQL.upsert, 'o/r', 'BH-1', null, 'BH-2', 12, 'b', 1, 'stacked', null, null, 0, 't'));
    const { default: RULES } = await import('../src/routes/retention.d/bh-9723-build-stacks.js');
    for (const r of RULES) {
      l = plan(r.ids, isoSec(now - 30 * DAY), 500); uses(l, 'idx_build_stacks_done'); noScan(l);
      noScan(plan(r.del, '[1]'));
    }
  });
});
