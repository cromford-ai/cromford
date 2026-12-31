// BH-11942: GET /api/lane-runs/finished, the bounded read the minute lane
// bin/merge-conductor-wake.sh makes. Driven through the REAL router
// (worker.fetch) over the node:sqlite D1; W1 plans the SQL the route sends.
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { plan, fullScans, capturingD1 } from './lib/d1-volume.bh-6727.js';

const SECRET = 'fixture-harness-secret';
const LANE = 'merge-conductor-pr';
const skip = (await openDb()) === null && 'node:sqlite is absent';
const iso = (s) => new Date(s * 1000).toISOString().replace(/\.\d{3}Z$/, 'Z');

async function get(DB, params, auth = `Bearer ${SECRET}`) {
  const q = new URLSearchParams({ lane: LANE, settle_s: '5', window_s: '900', limit: '100', ...params });
  for (const [k, v] of Object.entries(params)) if (v === undefined) q.delete(k);
  const res = await worker.fetch(new Request(`https://jobs.test/api/lane-runs/finished?${q}`, {
    headers: auth ? { authorization: auth } : {},
  }), { DB, HARNESS_SECRET: SECRET });
  const text = await res.text();
  let body = null;
  try { body = JSON.parse(text); } catch { body = null; }
  return { status: res.status, body };
}

// row(db, {at (epoch s or null), lane, status, project, rc, prof}) -> id
function row(db, r) {
  return Number(db.prepare(
    `INSERT INTO lane_runs (lane, project, args_json, enqueued_at, status, rc, prof_line, finished_at)
     VALUES (?,?,'["bin/x.sh"]',?,?,?,?,?)`
  ).run(r.lane || LANE, r.project || 'demo.1.aaaaaaaaaaaa', iso((r.at ?? 1790000000) - 60),
    r.status || 'done', r.rc ?? 0, r.prof ?? null, r.at === null ? null : iso(r.at)).lastInsertRowid);
}
const ids = (r) => r.body.rows.map((x) => x.id);

// The worker reads its own clock, so the clock is pinned for each test.
const NOW = 1790000000;
const pin = (t) => t.mock.timers.enable({ apis: ['Date'], now: NOW * 1000 });

test('W1 the query reads idx_lane_runs_finished_at on 120,000 rows, no scan, no sort', { skip }, async (t) => {
  pin(t);
  const { db } = await openDb();
  const ins = db.prepare(
    `INSERT INTO lane_runs (lane, project, args_json, enqueued_at, status, rc, prof_line, finished_at)
     VALUES (?,?,'["bin/x.sh"]',?,'done',0,?,?)`);
  db.exec('BEGIN');
  for (let i = 0; i < 120000; i++) {
    const at = NOW - (120000 - i) * 60;
    ins.run(i % 3 === 0 ? LANE : `lane-${i % 7}`, `demo.${i}.aaaaaaaaaaaa`, iso(at - 60), 'PROF mc-pr state=READY reason=x deferred=-', iso(at));
  }
  db.exec('COMMIT');
  // The statement and the binds the route really sends, captured at the D1 shim.
  const { FINISHED_SQL } = await import('../src/routes/lane-runs-finished.js');
  const log = [];
  const r = await get(capturingD1(db, log), { since: String(NOW - 600) });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.ok(r.body.rows.length > 0, 'the seed has rows in the window');
  const sent = log.filter((e) => /FROM lane_runs/.test(e.sql));
  assert.equal(sent.length, 1, 'one lane_runs statement');
  assert.equal(sent[0].sql, FINISHED_SQL);
  const p = plan(db, sent[0].sql, ...sent[0].binds);
  assert.ok(p.some((l) => /SEARCH lane_runs USING INDEX idx_lane_runs_finished_at \(finished_at>\? AND finished_at<\?\)/.test(l)), p.join(' | '));
  assert.deepEqual(fullScans(p, ['lane_runs']), [], p.join(' | '));
  assert.ok(!p.some((l) => /TEMP B-TREE/.test(l)), p.join(' | '));
});

test('W2 the bounds: since is out, until is in, the settle time and the window are out', { skip }, async (t) => {
  pin(t);
  const { db, DB } = await openDb();
  const since = NOW - 100;
  row(db, { at: since });
  const a = row(db, { at: since + 1, project: 'demo.2.bbbbbbbbbbbb', rc: 1, prof: 'PROF mc-pr state=READY reason=x deferred=hold' });
  const b = row(db, { at: NOW - 5 });
  row(db, { at: NOW - 4 });
  const r = await get(DB, { since: String(since) });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.deepEqual(ids(r), [a, b]);
  assert.equal(r.body.cursor, NOW - 5);
  assert.equal(r.body.clamped, false);
  assert.equal(r.body.truncated, false);
  const first = r.body.rows[0];
  assert.equal(first.project, 'demo.2.bbbbbbbbbbbb');
  assert.equal(first.rc, 1);
  assert.equal(first.status, 'failed');
  assert.equal(first.prof_line, 'PROF mc-pr state=READY reason=x deferred=hold');
  assert.equal(first.finished_at, iso(since + 1));

  const old = row(db, { at: NOW - 901 });
  const edge = row(db, { at: NOW - 899 });
  const w = await get(DB, { since: String(NOW - 5000) });
  assert.equal(w.body.clamped, true);
  assert.ok(!ids(w).includes(old) && ids(w).includes(edge), JSON.stringify(ids(w)));
});

test('W2b the cursor never goes back: since above until answers since', { skip }, async (t) => {
  pin(t);
  const { DB } = await openDb();
  const r = await get(DB, { since: String(NOW - 2) });
  assert.deepEqual(r.body.rows, []);
  assert.equal(r.body.cursor, NOW - 2);
});

test('W3 passes from the cursor return every row once, with two rows in one second at the cut', { skip }, async (t) => {
  pin(t);
  const { db, DB } = await openDb();
  const want = [50, 49, 48, 48, 47].map((s) => row(db, { at: NOW - s }));
  const seen = [];
  let since = NOW - 100;
  const first = await get(DB, { since: String(since), limit: '3' });
  assert.equal(first.body.truncated, true);
  assert.deepEqual(ids(first), want.slice(0, 2), 'the cut second is left for the next pass');
  assert.equal(first.body.cursor, NOW - 49);
  for (let i = 0; i < 10; i++) {
    const r = await get(DB, { since: String(since), limit: '3' });
    seen.push(...ids(r));
    assert.equal(r.body.overflow, false);
    since = r.body.cursor;
    if (!r.body.truncated) break;
  }
  assert.deepEqual(seen, want);
});

test('W3b one second with more rows than the limit: truncated, overflow, and the cursor moves on', { skip }, async (t) => {
  pin(t);
  const { db, DB } = await openDb();
  const want = [30, 30, 30].map((s) => row(db, { at: NOW - s }));
  const r = await get(DB, { since: String(NOW - 100), limit: '2' });
  assert.deepEqual(ids(r), want.slice(0, 2));
  assert.equal(r.body.truncated, true);
  assert.equal(r.body.overflow, true);
  assert.equal(r.body.cursor, NOW - 30);
  // Limit 1 over distinct seconds is an ordinary cut: nothing is lost.
  const later = row(db, { at: NOW - 20 });
  const last = row(db, { at: NOW - 19 });
  const one = await get(DB, { since: String(NOW - 30), limit: '1' });
  assert.deepEqual(ids(one), [later]);
  assert.equal(one.body.overflow, false);
  assert.deepEqual(ids(await get(DB, { since: String(one.body.cursor), limit: '1' })), [last]);
});

test('W4 queued and claimed rows and other lanes are absent', { skip }, async (t) => {
  pin(t);
  const { db, DB } = await openDb();
  row(db, { at: null, status: 'queued', project: 'demo.3.cccccccccccc' });
  row(db, { at: null, status: 'claimed', project: 'demo.4.dddddddddddd' });
  row(db, { at: NOW - 20, lane: 'merge-conductor' });
  const mine = row(db, { at: NOW - 20 });
  assert.deepEqual(ids(await get(DB, { since: String(NOW - 100) })), [mine]);
});

test('W5 no since plants; a bad parameter is a 400; no bearer is a 401; no table is a 503', { skip }, async (t) => {
  pin(t);
  const { db, DB } = await openDb();
  row(db, { at: NOW - 20 });
  const p = await get(DB, {});
  assert.equal(p.status, 200, JSON.stringify(p.body));
  assert.deepEqual(p.body.rows, []);
  assert.equal(p.body.cursor, NOW - 5);
  for (const bad of [
    { lane: undefined }, { lane: 'a b' }, { since: '' }, { since: '-1' }, { since: 'x' }, { since: '1e3' },
    { since: '99999999999999' },
    { settle_s: undefined }, { settle_s: '61' }, { settle_s: '-1' }, { window_s: undefined }, { window_s: '59' },
    { window_s: '86401' }, { limit: undefined }, { limit: '0' }, { limit: '501' }, { limit: '1.5' },
  ]) assert.equal((await get(DB, bad)).status, 400, JSON.stringify(bad));
  assert.equal((await get(DB, {}, null)).status, 401);
  db.exec('DROP TABLE lane_runs');
  assert.equal((await get(DB, { since: String(NOW - 100) })).status, 503);
});
