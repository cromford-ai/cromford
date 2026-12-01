// BH-9595: the fleet per-lane GitHub spend per hour, driven through the REAL
// worker.fetch against the composed jobs schema (node:sqlite D1 shim).
//
//   W1  POST then GET of the same hour: the rows, the total, share_pct, as_of
//   W2  two boxes post deltas for one (hour, lane): the GET shows the sum
//   W3  400 on a bad hour, lane, calls (0, 1.5, 100001), box, rows; a bad row
//       writes nothing; an empty rows array is 200 rows 0; no bearer is 401
//   W4  more rows than gh.lane_budget.max_rows (lowered to 3, post 4) is 400
//   W5  the seeded settings rows hold their values
//   W6  share_pct is the lane's row, else 10 (no row, a bad row)
//   E1  EXPLAIN at 50,000 rows: the hour read, the upsert and the retention
//       ids use sqlite_autoindex_gh_lane_budget_spend_1; no SCAN of the table
//   R1  retention dry run counts the 31-day-old hour and not the 1-day-old one
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';

const SECRET = 'test-secret';
const ANCHOR = Date.now();  // determinism: ok the single anchor; every seeded hour is an offset before it
const HOUR = 3600;
const DAY = 86400;
const hourAgo = (s) => new Date(ANCHOR - s * 1000).toISOString().slice(0, 13);
const call = (DB, path, { method = 'POST', body } = {}) => worker.fetch(new Request(`https://jobs.test${path}`, {
  method,
  headers: { authorization: `Bearer ${SECRET}`, 'content-type': 'application/json' },
  body: body === undefined ? undefined : JSON.stringify(body),
}), { DB, HARNESS_SECRET: SECRET }).then(async (res) => ({ status: res.status, body: await res.json().catch(() => null) }));

const spend = (DB, box, rows) => call(DB, '/api/gh-lane-budget/spend', { body: { box, rows } });
const get = (DB, hour) => call(DB, `/api/gh-lane-budget${hour === undefined ? '' : `?hour=${encodeURIComponent(hour)}`}`, { method: 'GET' });
const lane = (r, name) => (r.body.lanes || []).find((l) => l.lane === name);
const count = (db) => db.prepare('SELECT count(*) AS n FROM gh_lane_budget_spend').get().n;

// One top-level test per case, so --test-name-pattern (retention, EXPLAIN)
// selects a case on its own.
const HAVE_SQLITE = (await openDb()) !== null;
const it = (name, fn) => test(`BH-9595 ${name}`, { skip: HAVE_SQLITE ? false : 'node:sqlite unavailable in this runtime' }, fn);

it('W1 POST then GET round trip', async () => {
  const { DB } = await openDb();
  const h = hourAgo(0);
  const p = await spend(DB, 'w1-box', [
    { hour: h, lane: 'merge-conductor', calls: 7 },
    { hour: h, lane: 'review-prs', calls: 3 },
    { hour: hourAgo(2 * HOUR), lane: 'review-prs', calls: 99 },
  ]);
  assert.equal(p.status, 200, JSON.stringify(p.body));
  assert.equal(p.body.ok, true);
  assert.equal(p.body.rows, 3);
  const g = await get(DB, h);
  assert.equal(g.status, 200);
  assert.equal(g.body.hour, h);
  assert.equal(g.body.total, 10);
  assert.deepEqual(g.body.lanes, [
    { lane: 'merge-conductor', calls: 7, share_pct: 25 },
    { lane: 'review-prs', calls: 3, share_pct: 10 },
  ]);
  assert.match(g.body.as_of, /^\d{4}-\d{2}-\d{2}T/);
  // No hour: the current UTC hour, from the request time.
  const d = await get(DB);
  assert.equal(d.status, 200);
  assert.equal(d.body.hour, d.body.as_of.slice(0, 13));
});

it('W2 two boxes add their deltas for one hour and lane', async () => {
  const { DB } = await openDb();
  const h = hourAgo(0);
  await Promise.all([
    spend(DB, 'box-a', [{ hour: h, lane: 'pipeline-health', calls: 40 }]),
    spend(DB, 'box-b', [{ hour: h, lane: 'pipeline-health', calls: 2 }]),
  ]);
  await spend(DB, 'box-a', [{ hour: h, lane: 'pipeline-health', calls: 5 }]);
  const g = await get(DB, h);
  assert.equal(lane(g, 'pipeline-health').calls, 47);
  assert.equal(g.body.total, 47);
});

it('W3 bad input is a 400 and writes nothing', async () => {
  const { DB, db } = await openDb();
  const h = hourAgo(0);
  const ok = { hour: h, lane: 'run-triage', calls: 1 };
  const cases = [
    [{ ...ok, hour: '2026-11-28T1' }, 'hour'],
    [{ ...ok, hour: '2026-11-28 10' }, 'hour'],
    [{ ...ok, lane: 'a b' }, 'lane'],
    [{ ...ok, lane: 'x'.repeat(65) }, 'lane'],
    [{ ...ok, calls: 0 }, 'calls'],
    [{ ...ok, calls: 1.5 }, 'calls'],
    [{ ...ok, calls: 100001 }, 'calls'],
    [{ ...ok, calls: '3' }, 'calls'],
  ];
  for (const [row, field] of cases) {
    assert.deepEqual(await spend(DB, 'w3-box', [ok, row]), { status: 400, body: { error: field } }, JSON.stringify(row));
  }
  assert.deepEqual(await spend(DB, '192.0.2.5', [ok]), { status: 400, body: { error: 'box' } });
  assert.deepEqual(await spend(DB, 'box.local', [ok]), { status: 400, body: { error: 'box' } });
  assert.deepEqual(await call(DB, '/api/gh-lane-budget/spend', { body: { box: 'w3-box' } }), { status: 400, body: { error: 'rows' } });
  assert.equal(count(db), 0);
  assert.deepEqual(await spend(DB, 'w3-box', []), { status: 200, body: { ok: true, rows: 0 } });
  assert.equal(count(db), 0);
  assert.deepEqual(await get(DB, '2026-11-28'), { status: 400, body: { error: 'hour' } });
  assert.deepEqual(await get(DB, '2026-11-28T10:00'), { status: 400, body: { error: 'hour' } });
  const anon = await worker.fetch(new Request('https://jobs.test/api/gh-lane-budget'), { DB, HARNESS_SECRET: SECRET });
  assert.equal(anon.status, 401);
  const anonPost = await worker.fetch(new Request('https://jobs.test/api/gh-lane-budget/spend', {
    method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ box: 'w3-box', rows: [ok] }),
  }), { DB, HARNESS_SECRET: SECRET });
  assert.equal(anonPost.status, 401);
  assert.equal(count(db), 0);
});

it('W4 more rows than gh.lane_budget.max_rows is a 400', async () => {
  const { DB, db } = await openDb();
  db.prepare("UPDATE settings SET value='3' WHERE key='gh.lane_budget.max_rows'").run();
  const h = hourAgo(0);
  const rows = ['a', 'b', 'c', 'd'].map((l) => ({ hour: h, lane: `lane-${l}`, calls: 1 }));
  assert.deepEqual(await spend(DB, 'w4-box', rows), { status: 400, body: { error: 'rows' } });
  assert.equal(count(db), 0);
  assert.deepEqual(await spend(DB, 'w4-box', rows.slice(0, 3)), { status: 200, body: { ok: true, rows: 3 } });
  assert.equal(count(db), 3);
});

it('W5 the settings rows are seeded', async () => {
  const { db } = await openDb();
  const v = (k) => { const r = db.prepare('SELECT value FROM settings WHERE key=?').get(k); return r ? String(r.value) : undefined; };
  const want = {
    'retention.gh_lane_budget_spend.days': '30',
    'gh.lane_budget.reserve_pct': '35',
    'gh.lane_budget.max_rows': '500',
    'gh.lane_budget.local_keep_h': '48',
    'gh.lane_budget.merge-conductor.share_pct': '25',
    'gh.lane_budget.pipeline-health.share_pct': '15',
    'gh.lane_budget.pr-owner-sweep.share_pct': '15',
    'gh.lane_budget.stranded-watch.share_pct': '12',
    'gh.lane_budget.run-triage.share_pct': '10',
    'gh.lane_budget.review-prs.share_pct': '10',
    'gh.lane_budget.box-console-commands.share_pct': '5',
    'gh.lane_budget.merge-conductor.essential': '1',
    'gh.lane_budget.merge-conductor-backstop.essential': '1',
    'gh.lane_budget.blocked-resolver.essential': '1',
    'gh.lane_budget.repair-on-push.essential': '1',
    'lib.gh-budget.gh_lane_budget': '1',
    'lib.gh-budget.gh_hourly_ceiling': '0',
  };
  for (const [k, val] of Object.entries(want)) assert.equal(v(k), val, k);
});

it('W6 share_pct is the lane row, else 10', async () => {
  const { DB, db } = await openDb();
  db.prepare("INSERT INTO settings (key,value,note,actor,updated_at) VALUES ('gh.lane_budget.bad-row.share_pct','150','t','t','2026-11-28T00:00:00Z')").run();
  db.prepare("UPDATE settings SET value='0' WHERE key='gh.lane_budget.review-prs.share_pct'").run();
  const h = hourAgo(0);
  await spend(DB, 'w6-box', [
    { hour: h, lane: 'stranded-watch', calls: 1 },
    { hour: h, lane: 'box-console-commands', calls: 1 },
    { hour: h, lane: 'no-row-lane', calls: 1 },
    { hour: h, lane: 'bad-row', calls: 1 },
    { hour: h, lane: 'review-prs', calls: 1 },
  ]);
  const g = await get(DB, h);
  assert.equal(lane(g, 'stranded-watch').share_pct, 12);
  assert.equal(lane(g, 'box-console-commands').share_pct, 5);
  assert.equal(lane(g, 'no-row-lane').share_pct, 10);
  assert.equal(lane(g, 'bad-row').share_pct, 10);
  assert.equal(lane(g, 'review-prs').share_pct, 0);
});

it('E1 EXPLAIN the hot reads use the primary key at 50,000 rows', async (t) => {
  const { db } = await openDb();
  db.exec('BEGIN');
  const s = db.prepare('INSERT INTO gh_lane_budget_spend (hour, lane, calls, updated_at) VALUES (?,?,?,?)');
  for (let i = 0; i < 50000; i++) s.run(hourAgo(Math.floor(i / 70) * HOUR), `lane-${i % 70}`, 1 + (i % 50), '2026-11-28T00:00:00Z');
  db.exec('COMMIT');
  assert.equal(count(db), 50000);
  db.exec('ANALYZE');
  const plan = (sql, ...b) => db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all(...b).map((x) => x.detail);
  const IDX = 'sqlite_autoindex_gh_lane_budget_spend_1';
  const { SQL } = await import('../src/routes/gh-lane-budget.js');
  const { default: RULES } = await import('../src/routes/retention.d/bh-10958-gh-lane-budget.js');
  // An INSERT has no query plan rows: its conflict probe is the bytecode
  // NoConflict on the cursor opened over the primary key index.
  const root = db.prepare('SELECT rootpage FROM sqlite_master WHERE name=?').get(IDX).rootpage;
  const ops = db.prepare(`EXPLAIN ${SQL.upsert}`).all(hourAgo(0), 'lane-1', 1, '2026-11-28T00:00:00Z');
  const cur = ops.filter((o) => o.opcode === 'OpenWrite' && o.p2 === root).map((o) => o.p1);
  const probe = ops.filter((o) => o.opcode === 'NoConflict' && cur.includes(o.p1));
  t.diagnostic(`EXPLAIN upsert: ${probe.length ? `NoConflict on cursor ${probe[0].p1} = ${IDX}` : 'no NoConflict on the index'}; query plan rows: ${plan(SQL.upsert, hourAgo(0), 'lane-1', 1, 'x').length}`);
  assert.equal(probe.length, 1, `upsert: no conflict probe on ${IDX}`);
  assert.deepEqual(plan(SQL.upsert, hourAgo(0), 'lane-1', 1, 'x').filter((x) => /SCAN/.test(x)), []);
  for (const [name, q, b] of [
    ['hour', SQL.hour, [hourAgo(5 * HOUR)]],
    ['retention ids', RULES[0].ids, [new Date(ANCHOR - 30 * DAY * 1000).toISOString(), 500]],
  ]) {
    const l = plan(q, ...b);
    t.diagnostic(`EXPLAIN ${name}: ${l.join(' | ')}`);
    assert.ok(l.some((x) => x.includes(IDX)), `${name}: ${IDX} not used: ${l.join(' | ')}`);
    assert.deepEqual(l.filter((x) => /^SCAN gh_lane_budget_spend\b/.test(x) && !/USING/.test(x)), [], `${name}: ${l.join(' | ')}`);
  }
  const d = plan(RULES[0].del, '[1]');
  assert.deepEqual(d.filter((x) => /^SCAN gh_lane_budget_spend\b/.test(x) && !/USING/.test(x)), [], d.join(' | '));
});

it('R1 retention dry run counts the 31-day-old hour only', async () => {
  const { DB, db } = await openDb();
  const s = db.prepare('INSERT INTO gh_lane_budget_spend (hour, lane, calls, updated_at) VALUES (?,?,?,?)');
  s.run(hourAgo(31 * DAY), 'r1-lane', 5, '2026-11-28T00:00:00Z');
  s.run(hourAgo(1 * DAY), 'r1-lane', 5, '2026-11-28T00:00:00Z');
  const r = await call(DB, '/api/retention/run', { body: { dry_run: true } });
  assert.equal(r.status, 200);
  const rule = r.body.rules.find((x) => x.rule === 'gh_lane_budget_spend.age');
  assert.ok(rule, `rule missing: ${JSON.stringify(r.body.rules.map((x) => x.rule))}`);
  assert.equal(rule.counted, 1);
  assert.equal(count(db), 2);
});
