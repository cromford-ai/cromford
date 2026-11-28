// BH-9581 (BH-9559 slice 2) section 4: review dates for HOLD and undated
// parked, driven through the REAL worker.fetch against the composed jobs
// schema (the node:sqlite D1 shim). Every case opens its own db and uses its
// own keys.
//
//   R1  /reask-due: open hold/parked rows with a past review date, oldest
//       review first; other lanes, future dates, null dates and closed rows
//       are not listed; limit, 400 on a bad limit
//   R2  /review-date sets only the first date (a second call changes 0), by
//       id and by repo+key+lane; 400 when neither form is valid
//   R3  /reasked stamps once per window and moves the date by hold_review_days
//   R4  EXPLAIN at 5,000 rows: /reask-due uses idx_human_gates_review
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';

const SECRET = 'test-secret-fixture';
const DAY = 86400e3;
const isoSec = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, 'Z');
// determinism: ok the route stamps its own clock; every seeded date is at least
// 1 s on the far side of it.
const ago = (s) => isoSec(Math.floor(Date.now() / 1000) * 1000 - s * 1000); // determinism: ok s seconds before the route's own clock
const req = (DB, method, path, body) => worker.fetch(new Request(`https://jobs.test${path}`, {
  method,
  headers: { authorization: `Bearer ${SECRET}`, 'content-type': 'application/json' },
  ...(body === undefined ? {} : { body: JSON.stringify(body) }),
}), { DB, HARNESS_SECRET: SECRET }).then(async (res) => ({ status: res.status, body: await res.json().catch(() => null) }));
let seq = 0;
const seed = (db, key, o = {}) => {
  const r = { repo: 'cromford', lane: 'hold', status: 'open', review_at: null, ...o };
  seq += 1;
  return Number(db.prepare(`INSERT INTO human_gates (repo, key, lane, reason, gate_class, question, question_fp, recommended,
      reasons_json, default_answer, deadline_at, review_at, status, created_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)`)
    .run(r.repo, key, r.lane, r.lane, 'defaultable', `q ${key} ${seq}`, `fp${String(seq).padStart(14, '0')}`, 'rec', '["r"]',
      'keep the hold', null, r.review_at, r.status, '2026-11-01T00:00:00Z').lastInsertRowid);
};
const row = (db, id) => db.prepare('SELECT * FROM human_gates WHERE id=?').get(id);

test('BH-9581 human gate review dates', async (t) => {
  const probe = await openDb();
  if (probe === null) { t.skip('node:sqlite unavailable in this runtime'); return; }

  await t.test('R1 /reask-due lists due hold and parked gates, oldest review first', async () => {
    const { DB, db } = await openDb();
    const h2 = seed(db, 'BH-9301', { review_at: ago(60) });
    const p1 = seed(db, 'BH-9302', { lane: 'parked', review_at: ago(3600) });
    const h0 = seed(db, 'BH-9303', { review_at: ago(1) });
    seed(db, 'BH-9304', { lane: 'plan', review_at: ago(7200) });
    seed(db, 'BH-9305', { review_at: isoSec(Date.now() + 3600e3) }); // determinism: ok one hour ahead of the route clock
    seed(db, 'BH-9306', { review_at: null });
    seed(db, 'BH-9307', { status: 'answered', review_at: ago(7200) });
    const r = await req(DB, 'GET', '/api/human-gates/reask-due');
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.deepEqual(r.body.gates.map((g) => g.id), [p1, h2, h0]);
    assert.equal(r.body.gates[0].lane, 'parked');
    assert.ok('review_at' in r.body.gates[0] && 'asked_again_at' in r.body.gates[0]);
    assert.deepEqual((await req(DB, 'GET', '/api/human-gates/reask-due?limit=2')).body.gates.map((g) => g.id), [p1, h2]);
    db.prepare("UPDATE settings SET value='1' WHERE key='human_gate.reask_max_per_tick'").run();
    assert.deepEqual((await req(DB, 'GET', '/api/human-gates/reask-due')).body.gates.map((g) => g.id), [p1]);
    for (const q of ['limit=0', 'limit=501', 'limit=x', 'limit=2.5']) {
      assert.equal((await req(DB, 'GET', `/api/human-gates/reask-due?${q}`)).status, 400, q);
    }
  });

  await t.test('R2 /review-date sets the first date only', async () => {
    const { DB, db } = await openDb();
    const id = seed(db, 'BH-9310');
    const before = Date.now(); // determinism: ok bounds the route's own clock
    const r = await req(DB, 'POST', '/api/human-gates/review-date', { id });
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.equal(r.body.changed, 1);
    assert.equal(r.body.gates[0].id, id);
    const first = row(db, id).review_at;
    const d = (Date.parse(first) - before) / DAY;
    assert.ok(d > 6.99 && d <= 7.01, `review_at ${first} is ${d} days out`);
    assert.deepEqual((await req(DB, 'POST', '/api/human-gates/review-date', { id })).body, { changed: 0, gates: [] });
    assert.equal(row(db, id).review_at, first);
    // By repo+key+lane, with the days from the row.
    db.prepare("UPDATE settings SET value='3' WHERE key='human_gate.hold_review_days'").run();
    const parked = seed(db, 'BH-9311', { lane: 'parked' });
    const hold = seed(db, 'BH-9311', { lane: 'hold' });
    const k = await req(DB, 'POST', '/api/human-gates/review-date', { repo: 'cromford', key: 'BH-9311', lane: 'parked' });
    assert.deepEqual([k.body.changed, k.body.gates.map((g) => g.id)], [1, [parked]]);
    const d3 = (Date.parse(row(db, parked).review_at) - before) / DAY;
    assert.ok(d3 > 2.99 && d3 <= 3.01, `review_at is ${d3} days out`);
    assert.equal(row(db, hold).review_at, null);
    assert.equal((await req(DB, 'POST', '/api/human-gates/review-date', { repo: 'cromford', key: 'BH-9311', lane: 'parked' })).body.changed, 0);
    // A closed gate never gets a date.
    const closed = seed(db, 'BH-9312', { status: 'answered' });
    assert.equal((await req(DB, 'POST', '/api/human-gates/review-date', { id: closed })).body.changed, 0);
    for (const body of [{}, { id: 0 }, { id: '5' }, { repo: 'cromford', key: 'BH-9311' }, { repo: 'cromford', lane: 'hold' },
      { repo: 'a b', key: 'BH-9311', lane: 'hold' }, { repo: 'cromford', key: 'bh-9311', lane: 'hold' }]) {
      assert.equal((await req(DB, 'POST', '/api/human-gates/review-date', body)).status, 400, JSON.stringify(body));
    }
  });

  await t.test('R3 /reasked stamps once per window and moves the date', async () => {
    const { DB, db } = await openDb();
    const id = seed(db, 'BH-9320', { review_at: ago(10) });
    const before = Date.now(); // determinism: ok bounds the route's own clock
    const r = await req(DB, 'POST', '/api/human-gates/reasked', { id });
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.equal(r.body.changed, 1);
    const s = row(db, id);
    assert.ok(s.asked_again_at);
    const d = (Date.parse(s.review_at) - before) / DAY;
    assert.ok(d > 6.99 && d <= 7.01, `next review ${s.review_at} is ${d} days out`);
    assert.deepEqual((await req(DB, 'POST', '/api/human-gates/reasked', { id })).body, { changed: 0, gates: [] });
    assert.deepEqual((await req(DB, 'GET', '/api/human-gates/reask-due')).body.gates, []);
    // A gate not yet due, or closed, is not stamped.
    const notDue = seed(db, 'BH-9321', { review_at: isoSec(Date.now() + DAY) }); // determinism: ok one day ahead
    const closed = seed(db, 'BH-9322', { status: 'defaulted', review_at: ago(10) });
    for (const g of [notDue, closed]) assert.equal((await req(DB, 'POST', '/api/human-gates/reasked', { id: g })).body.changed, 0);
    assert.equal(row(db, notDue).asked_again_at, null);
    assert.equal((await req(DB, 'POST', '/api/human-gates/reasked', {})).status, 400);
  });

  await t.test('R4 /reask-due uses idx_human_gates_review on 5,000 rows', async () => {
    const { db } = await openDb();
    const now = Date.parse('2026-11-12T00:00:00Z');
    const st = ['open', 'answered', 'defaulted', 'expired-irreversible'];
    const ins = db.prepare(`INSERT INTO human_gates (repo, key, lane, reason, gate_class, question, question_fp, recommended,
      reasons_json, default_answer, review_at, status, created_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)`);
    db.exec('BEGIN');
    for (let i = 0; i < 5000; i++) {
      ins.run(`repo-${i % 7}`, `BH-${i}`, ['plan', 'hold', 'parked', 'conductor'][i % 4], 'hold', 'defaultable', `q${i}`,
        String(i).padStart(16, '0'), 'yes', '["r"]', 'yes', i % 5 ? null : isoSec(now - DAY + i * 60e3), st[(i >> 2) % 4],
        isoSec(now - i * 3600e3));
    }
    db.exec('COMMIT');
    db.exec('ANALYZE');
    const { SQL } = await import('../src/routes/human-gates-reask.js');
    const plan = (sql, ...b) => db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all(...b).map((x) => x.detail);
    const due = plan(SQL.due, isoSec(now), 20);
    assert.ok(due.some((l) => /^SEARCH human_gates USING (COVERING )?INDEX idx_human_gates_review/.test(l)), due.join(' | '));
    assert.ok(!due.some((l) => /USE TEMP B-TREE/.test(l)), due.join(' | '));
    for (const [sql, b] of [[SQL.firstDateKey, ['x', 'repo-1', 'BH-8', 'hold']], [SQL.reasked, [isoSec(now), 'x', 8]], [SQL.firstDateId, ['x', 8]]]) {
      for (const l of plan(sql, ...b)) assert.ok(!/^SCAN human_gates\b/.test(l), `full scan: ${l}`);
    }
  });
});
