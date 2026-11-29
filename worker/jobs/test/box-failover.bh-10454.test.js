// BH-10454 (BH-9594.4): the per-project box failover order, driven through the
// REAL worker.fetch against the composed jobs schema (node:sqlite D1 shim).
//
//   W1  PUT (admin token) then GET: ranks 1,2; a 401 POSTed to
//       /api/box-read-failures for box a shows as consecutive 1 on rank 1; a
//       second PUT replaces the whole order
//   W2  PUT with no header, a wrong token, or no REGISTRY_ADMIN_TOKEN in env:
//       403 and the table unchanged
//   W3  the five settings rows are seeded with 1, 3, 60, 180, 8
//   W4  400 on a GET with an empty or bad project, a dotted box, a duplicate,
//       an empty array, 9 boxes (over box_failover.order_max); another project
//       sees none of w1's rows
//   L1  GET with no project: the list form, every project with 2+ rows, each
//       box with its health rows; a 1-row project is left out
//   E1  EXPLAIN QUERY PLAN at 2,000 projects x 3 ranks and 500 boxes x 4
//       classes: the order, health and delete statements use
//       uq_project_box_order_project_rank and the box_cred_health primary key
//   E2  the same for the two list statements: an index serves each, no
//       plain SCAN of project_box_order and no temp b-tree for the sort
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';

const SECRET = 'test-secret';
const ADMIN = 'admin-fixture-token';
const ENV = (DB, over = {}) => ({ DB, HARNESS_SECRET: SECRET, REGISTRY_ADMIN_TOKEN: ADMIN, ...over });
const call = (DB, path, { method = 'GET', body, admin, env = {} } = {}) => worker.fetch(new Request(`https://jobs.test${path}`, {
  method,
  headers: {
    authorization: `Bearer ${SECRET}`, 'content-type': 'application/json',
    ...(admin === undefined ? {} : { 'x-registry-admin-token': admin }),
  },
  body: body === undefined ? undefined : JSON.stringify(body),
}), ENV(DB, env)).then(async (res) => ({ status: res.status, body: await res.json().catch(() => null) }));

const put = (DB, project, boxes, opts = {}) => call(DB, '/api/box-failover', { method: 'PUT', body: { project, boxes }, admin: ADMIN, ...opts });
const get = (DB, project) => call(DB, `/api/box-failover?project=${encodeURIComponent(project)}`);
const rowsOf = (db, project) => db.prepare('SELECT rank, box FROM project_box_order WHERE project=? ORDER BY rank').all(project)
  .map((r) => `${r.rank}:${r.box}`);

test('BH-10454 box failover order', async (t) => {
  const probe = await openDb();
  if (probe === null) { t.skip('node:sqlite unavailable in this runtime'); return; }

  await t.test('W1 PUT then GET; health rows ride on each box; a PUT replaces', async () => {
    const { DB, db } = await openDb();
    const p = await put(DB, 'w1', ['a', 'b']);
    assert.equal(p.status, 200);
    assert.equal(p.body.ok, true);
    assert.deepEqual(p.body.order.map((o) => [o.rank, o.box]), [[1, 'a'], [2, 'b']]);
    let g = await get(DB, 'w1');
    assert.equal(g.status, 200);
    assert.equal(g.body.project, 'w1');
    assert.deepEqual(g.body.order.map((o) => [o.rank, o.box]), [[1, 'a'], [2, 'b']]);
    assert.ok(g.body.order[0].updated_at);
    assert.deepEqual(g.body.order[0].health, []);
    const f = await call(DB, '/api/box-read-failures', {
      method: 'POST', body: { box: 'a', project: 'w1', cred_class: 'gh-app', status: '401', reason: 'auth' },
    });
    assert.equal(f.status, 200);
    g = await get(DB, 'w1');
    assert.equal(g.body.order[0].health.length, 1);
    assert.equal(g.body.order[0].health[0].cred_class, 'gh-app');
    assert.equal(g.body.order[0].health[0].consecutive, 1);
    assert.equal(g.body.order[0].health[0].last_status, '401');
    assert.deepEqual(g.body.order[1].health, []);
    assert.equal((await put(DB, 'w1', ['b'])).status, 200);
    assert.deepEqual(rowsOf(db, 'w1'), ['1:b']);
    g = await get(DB, 'w1');
    assert.deepEqual(g.body.order.map((o) => [o.rank, o.box]), [[1, 'b']]);
  });

  await t.test('W2 the PUT needs the registry admin token', async () => {
    const { DB, db } = await openDb();
    assert.equal((await put(DB, 'w2', ['a', 'b'])).status, 200);
    const none = await call(DB, '/api/box-failover', { method: 'PUT', body: { project: 'w2', boxes: ['c'] } });
    assert.equal(none.status, 403);
    assert.match(none.body.error, /registry admin token/);
    assert.equal((await put(DB, 'w2', ['c'], { admin: 'wrong-fixture-token' })).status, 403);
    assert.equal((await put(DB, 'w2', ['c'], { env: { REGISTRY_ADMIN_TOKEN: undefined } })).status, 403);
    // The token is checked before the body: a bad body without it is a 403 too.
    assert.equal((await call(DB, '/api/box-failover', { method: 'PUT', body: { project: 'w2', boxes: 'x' } })).status, 403);
    assert.deepEqual(rowsOf(db, 'w2'), ['1:a', '2:b']);
  });

  await t.test('W3 the settings rows are seeded', async () => {
    const { db } = await openDb();
    const v = (k) => (db.prepare('SELECT value FROM settings WHERE key=?').get(k) || {}).value;
    assert.equal(String(v('lib.box-failover.box_failover')), '1');
    assert.equal(String(v('lib.box-failover.box_failover_n')), '3');
    assert.equal(String(v('lib.box-failover.box_failover_cache_s')), '60');
    assert.equal(String(v('lib.box-failover.box_failover_max_age_s')), '180');
    assert.equal(String(v('box_failover.order_max')), '8');
  });

  await t.test('W4 bad input is a 400; another project sees nothing', async () => {
    const { DB, db } = await openDb();
    assert.equal((await put(DB, 'w4', ['a', 'b'])).status, 200);
    assert.deepEqual(await call(DB, '/api/box-failover?project='), { status: 400, body: { error: 'project' } });
    assert.equal((await get(DB, 'a b')).status, 400);
    for (const boxes of [['192.0.2.5'], ['box.local'], ['a', 'a'], [], 'a', ['a', 7]]) {
      const r = await put(DB, 'w4', boxes);
      assert.equal(r.status, 400, `boxes ${JSON.stringify(boxes)}`);
    }
    assert.deepEqual((await put(DB, 'w4', ['a', 'a'])).body, { error: 'boxes' });
    assert.equal((await put(DB, 'bad.project', ['a'])).status, 400);
    const nine = Array.from({ length: 9 }, (_, i) => `b${i}`);
    assert.equal((await put(DB, 'w4', nine)).status, 400);
    // The cap is the settings row, not the literal (a fresh DB: the settings
    // snapshot is cached per D1 binding).
    const { DB: DB2, db: db2 } = await openDb();
    db2.prepare("UPDATE settings SET value='10' WHERE key='box_failover.order_max'").run();
    assert.equal((await put(DB2, 'w4', nine)).status, 200);
    // A refused PUT left the order as it was.
    assert.deepEqual(rowsOf(db, 'w4'), ['1:a', '2:b']);
    const other = await get(DB, 'w4-other');
    assert.equal(other.status, 200);
    assert.deepEqual(other.body.order, []);
    const anon = await worker.fetch(new Request('https://jobs.test/api/box-failover?project=w4'), ENV(DB));
    assert.equal(anon.status, 401);
  });

  await t.test('L1 the list form', async () => {
    const { DB } = await openDb();
    assert.equal((await put(DB, 'l1-a', ['a', 'b'])).status, 200);
    assert.equal((await put(DB, 'l1-b', ['c', 'a', 'd'])).status, 200);
    assert.equal((await put(DB, 'l1-one', ['a'])).status, 200);
    for (let i = 0; i < 2; i++) {
      const f = await call(DB, '/api/box-read-failures', {
        method: 'POST', body: { box: 'a', project: 'l1-a', cred_class: 'gh-app', status: '401', reason: 'auth' },
      });
      assert.equal(f.status, 200);
    }
    const l = await call(DB, '/api/box-failover');
    assert.equal(l.status, 200);
    assert.ok(Array.isArray(l.body.projects));
    assert.deepEqual(l.body.projects.map((p) => p.project), ['l1-a', 'l1-b']);
    const a = l.body.projects[0];
    assert.deepEqual(a.order.map((o) => [o.rank, o.box]), [[1, 'a'], [2, 'b']]);
    assert.equal(a.order[0].health.length, 1);
    assert.equal(a.order[0].health[0].cred_class, 'gh-app');
    assert.equal(a.order[0].health[0].consecutive, 2);
    assert.deepEqual(a.order[1].health, []);
    const b = l.body.projects[1];
    assert.deepEqual(b.order.map((o) => [o.rank, o.box]), [[1, 'c'], [2, 'a'], [3, 'd']]);
    assert.equal(b.order[1].health[0].consecutive, 2);
    // An empty table answers an empty list.
    const { DB: E } = await openDb();
    const e = await call(E, '/api/box-failover');
    assert.equal(e.status, 200);
    assert.deepEqual(e.body.projects, []);
  });

  await t.test('E1 the reads and the delete use their indexes at seeded volume', async () => {
    const { db } = await openDb();
    const classes = ['gh-app', 'gh-pat', 'board-api', 'jobs'];
    db.exec('BEGIN');
    const o = db.prepare('INSERT INTO project_box_order (project, rank, box, updated_at) VALUES (?,?,?,?)');
    for (let p = 0; p < 2000; p++) for (let r = 1; r <= 3; r++) o.run(`p-${p}`, r, `box-${(p + r) % 500}`, '2026-11-28T00:00:00Z');
    const h = db.prepare('INSERT INTO box_cred_health (box, cred_class, consecutive, updated_at) VALUES (?,?,1,?)');
    for (let b = 0; b < 500; b++) for (const c of classes) h.run(`box-${b}`, c, '2026-11-28T00:00:00Z');
    db.exec('COMMIT');
    db.exec('ANALYZE');
    const plan = (sql, ...b) => db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all(...b).map((x) => x.detail);
    const uses = (lines, idx) => assert.ok(lines.some((l) => l.includes(idx)), `${idx} not used: ${lines.join(' | ')}`);
    const noScan = (lines) => assert.deepEqual(lines.filter((l) => /^SCAN (project_box_order|box_cred_health)\b/.test(l) && !/USING/.test(l)), [], lines.join(' | '));
    const { SQL } = await import('../src/routes/box-failover.js');
    const order = plan(SQL.order, 'p-7');
    uses(order, 'uq_project_box_order_project_rank'); noScan(order);
    const health = plan(SQL.health, 'p-7');
    uses(health, 'uq_project_box_order_project_rank'); uses(health, 'sqlite_autoindex_box_cred_health_1'); noScan(health);
    const del = plan(SQL.del, 'p-7');
    uses(del, 'uq_project_box_order_project_rank'); noScan(del);
    // E2 the list form's two statements.
    const noTemp = (lines) => assert.ok(!lines.some((l) => /TEMP B-TREE/.test(l)), lines.join(' | '));
    const lo = plan(SQL.listOrder);
    uses(lo, 'uq_project_box_order_project_rank'); noScan(lo); noTemp(lo);
    const lh = plan(SQL.listHealth);
    uses(lh, 'idx_project_box_order_box'); uses(lh, 'sqlite_autoindex_box_cred_health_1'); noScan(lh);
  });
});
