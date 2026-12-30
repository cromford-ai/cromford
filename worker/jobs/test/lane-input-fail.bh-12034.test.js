// BH-12034: the rc 66 answer of the wait tick, and the placement rows of the
// two lanes that go back to the hub. Driven through the REAL router over the
// composed schema on the node:sqlite shim. The shell side is
// tests/lane-input-fail-alert.bh-12034-test.sh.
//   W1  every row of the rc 66 table, through the tick; the pure rule's edges
//   W2  the knobs: default, a row in range, a bad row uses the fallback
//   W3  the schema on the October `fly` rows: hub, the hub_only rows, a second
//       apply, a later operator `fly`
//   W4  EXPLAIN on 100,000 rows: idx_lane_runs_lane, no SCAN of lane_runs
//   W5  input_fail beside the existing fields; a failed read is null
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import * as metrics from '../src/routes/lane-runs-metrics.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { jobsSchemaSql } from './lib/jobs-schema.js';

const SECRET = 'fixture-harness-secret';
const ANCHOR = Date.now();  // determinism: ok the single anchor; every seed is an offset off it with minutes of slack
const ago = (s) => new Date(ANCHOR - s * 1000).toISOString().replace(/\.\d{3}Z$/, 'Z');
const HAVE_SQLITE = (await openDb()) !== null;
const it = (name, fn) => test(`BH-12034 ${name}`, { skip: HAVE_SQLITE ? false : 'node:sqlite unavailable in this runtime' }, fn);

const tick = async (DB) => {
  const res = await worker.fetch(new Request('https://jobs.test/api/lane-runs/wait-tick', {
    method: 'POST', headers: { 'content-type': 'application/json', authorization: `Bearer ${SECRET}` }, body: '{}',
  }), { DB, HARNESS_SECRET: SECRET });
  return { status: res.status, body: await res.json() };
};
let seq = 0;
// run(db, lane, status, rc, s ago finished) inserts one lane_runs row.
const run = (db, lane, status, rc, finS) => {
  seq += 1;
  db.prepare(`INSERT INTO lane_runs (lane, project, args_json, enqueued_at, claimed_at, claimed_by, attempts, status, rc, finished_at)
    VALUES (?,?,'["bin/x.sh"]',?,?,'m1',1,?,?,?)`).run(lane, `p${seq}`, ago(finS + 60), ago(finS + 30), status, rc, status === 'done' ? ago(finS) : null);
};
// seed(db, lane, rcs, newestS): rcs newest first; 'died' and 'queued' are rows
// with that status. The rows finish 10 s apart, the newest newestS ago.
const seed = (db, lane, rcs, newestS = 60) => {
  for (let i = rcs.length - 1; i >= 0; i -= 1) {
    const r = rcs[i];
    if (typeof r === 'string') run(db, lane, r, null, newestS + i * 10);
    else run(db, lane, 'done', r, newestS + i * 10);
  }
};
const x = (n, v = 66) => Array(n).fill(v);
const row = (db, k) => db.prepare('SELECT value, actor, updated_at FROM settings WHERE key=?').get(k);
const put = (db, k, v, at = '2026-10-17T09:30:00Z') => db.prepare(
  "INSERT INTO settings (key,value,note,actor,updated_at) VALUES (?,?,'fixture','box-hub',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value, actor=excluded.actor, updated_at=excluded.updated_at"
).run(k, v, at);
const verdict = (f, lane) => (f.fire.some((r) => r.lane === lane) ? 'fire' : f.clear.includes(lane) ? 'clear' : 'neither');

it('W1 the rc 66 table through the wait tick', async () => {
  const { db, DB } = await openDb();
  const table = [
    ['all66', x(20), 60, 'fire'],
    ['more66', x(25), 60, 'fire'],
    ['old-good', [...x(20), 0], 60, 'fire'],
    ['newest0', [0, ...x(19)], 60, 'clear'],
    ['newest75', [75, ...x(19)], 60, 'clear'],
    ['oldest0', [...x(19), 0], 60, 'neither'],
    ['only19', x(19), 60, 'neither'],
    ['stale', x(20), 7200 + 600, 'clear'],
    ['mixed', ['queued', ...x(10), 'died', ...x(10)], 60, 'fire'],
    ['never-done', ['queued', 'died'], 60, 'neither'],
  ];
  for (const [lane, rcs, newest] of table) seed(db, lane, rcs, newest);
  const r = await tick(DB);
  assert.equal(r.status, 200);
  assert.ok(r.body.input_fail, 'the tick answers input_fail');
  for (const [lane, , , want] of table) assert.equal(verdict(r.body.input_fail, lane), want, lane);
  const f = r.body.input_fail.fire.find((q) => q.lane === 'all66');
  assert.equal(f.runs, 20);
  assert.equal(f.last_at, ago(60), 'last_at is the newest finished run');
});

it('W1 the pure rule: the window edge, and a run with no finish time decides nothing', () => {
  const l = (lane, o) => ({ lane, runs: 20, failed: 20, last_rc: 66, last_at: '2026-12-29T10:00:00Z', ...o });
  const d = metrics.inputFailDecision([
    l('edge'), l('before', { last_at: '2026-12-29T09:59:59Z' }), l('no-time', { last_at: null }), l('no-rc', { last_rc: null, failed: 19 }),
  ], 20, '2026-12-29T10:00:00Z');
  assert.deepEqual(d.fire.map((r) => r.lane), ['edge']);
  assert.deepEqual(d.clear, ['before', 'no-rc']);
});

it('W2 the two knobs: seeded, in range, and a bad row uses the fallback', async () => {
  const { db, DB } = await openDb();
  assert.equal(row(db, 'lane_run.input_fail_runs')?.value, '20');
  assert.equal(row(db, 'lane_run.input_fail_window_s')?.value, '7200');
  seed(db, 'demo', x(5), 60);
  seed(db, 'late', x(5), 1800);
  const knobs = async () => { const f = (await tick(DB)).body.input_fail; return [f.runs, f.window_s, verdict(f, 'demo'), verdict(f, 'late')]; };
  assert.deepEqual(await knobs(), [20, 7200, 'neither', 'neither']);
  put(db, 'lane_run.input_fail_runs', ' 5 ');
  put(db, 'lane_run.input_fail_window_s', '600');
  assert.deepEqual(await knobs(), [5, 600, 'fire', 'clear']);
  for (const [n, w] of [['0', '599'], ['201', '86401'], ['abc', ''], ['-5', '1e4']]) {
    put(db, 'lane_run.input_fail_runs', n);
    put(db, 'lane_run.input_fail_window_s', w);
    assert.deepEqual((await knobs()).slice(0, 2), [20, 7200], `${n} / ${w}`);
  }
  db.prepare("DELETE FROM settings WHERE key LIKE 'lane_run.input_fail_%'").run();
  assert.deepEqual((await knobs()).slice(0, 2), [20, 7200], 'no row');
});

it('W3 the schema on the October rows gives hub, once, and a later operator fly stays', async () => {
  const { db } = await openDb();
  const lanes = ['pr-url-reconcile', 'review-rescue'];
  for (const l of lanes) {
    put(db, `lane_placement.${l}`, 'fly');
    db.prepare('DELETE FROM settings WHERE key=?').run(`lane_placement.${l}.hub_only`);
  }
  put(db, 'lane_placement.stuck-work', 'fly');
  db.exec(jobsSchemaSql());
  for (const l of lanes) {
    assert.equal(row(db, `lane_placement.${l}`).value, 'hub', l);
    assert.ok(row(db, `lane_placement.${l}.hub_only`)?.value.length > 20, `${l} has a hub_only reason`);
  }
  assert.equal(row(db, 'lane_placement.stuck-work').value, 'fly', 'another lane is not touched');
  const before = JSON.stringify(lanes.map((l) => row(db, `lane_placement.${l}`)));
  db.exec(jobsSchemaSql());
  assert.equal(JSON.stringify(lanes.map((l) => row(db, `lane_placement.${l}`))), before, 'a second apply changes nothing');
  for (const l of lanes) put(db, `lane_placement.${l}`, 'fly', '2027-01-05T00:00:00Z');
  db.exec(jobsSchemaSql());
  for (const l of lanes) assert.equal(row(db, `lane_placement.${l}`).value, 'fly', `${l}: a later operator row stays`);
});

it('W4 EXPLAIN: the read searches idx_lane_runs_lane at 100,000 rows', async () => {
  const { db, DB } = await openDb();
  db.exec('BEGIN');
  const s = db.prepare(`INSERT INTO lane_runs (lane, project, args_json, enqueued_at, status, rc, finished_at)
    VALUES (?,?,'[]',?,'done',?,?)`);
  for (let i = 0; i < 100000; i += 1) s.run(`lane-${i % 40}`, `p${i % 21}`, ago(100060 - i), i % 40 === 7 ? 66 : 0, ago(100030 - i));
  db.exec('COMMIT');
  const log = [];
  const spy = {
    ...DB,
    prepare(sql) {
      const st = DB.prepare(sql);
      const bind = st.bind;
      st.bind = (...v) => { log.push({ sql, v }); return bind(...v); };
      return st;
    },
  };
  const r = await tick(spy);
  assert.deepEqual(r.body.input_fail?.fire.map((q) => q.lane), ['lane-7']);
  assert.equal(r.body.input_fail.clear.length, 39);
  const q = log.filter((e) => /RECURSIVE/.test(e.sql));
  assert.equal(q.length, 1, 'one statement for every lane');
  const plan = db.prepare(`EXPLAIN QUERY PLAN ${q[0].sql}`).all(...q[0].v).map((p) => p.detail);
  assert.ok(plan.some((d) => /SEARCH lane_runs USING .*idx_lane_runs_lane \(lane=\? AND status=\?\)/.test(d)), plan.join(' | '));
  assert.ok(!plan.some((d) => /SCAN (lane_runs|r)\b/.test(d)), plan.join(' | '));
});

it('W5 input_fail rides beside the queue wait; a failed read is null and changes nothing else', async () => {
  const { db, DB } = await openDb();
  seed(db, 'demo', x(20), 60);
  db.prepare("INSERT INTO lane_runs (lane, project, args_json, enqueued_at, status) VALUES ('q','p1','[]',?,'queued')").run(ago(900));
  const a = await tick(DB);
  assert.deepEqual(a.body.over, ['q']);
  assert.ok(a.body.input_fail, 'the tick answers input_fail');
  assert.equal(verdict(a.body.input_fail, 'demo'), 'fire');
  const broken = { ...DB, prepare(sql) { if (/RECURSIVE/.test(sql)) throw new Error('fixture: D1 is overloaded'); return DB.prepare(sql); } };
  const b = await tick(broken);
  assert.equal(b.status, 200);
  assert.equal(b.body.input_fail, null);
  assert.deepEqual(b.body.over, ['q']);
  assert.deepEqual(b.body.fire.map((q) => q.lane), ['q'], 'the queue-wait alert still fires on its 2nd tick');
});
