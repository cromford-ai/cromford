import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { rcSpendStatement, rcSpendKnobs, RC_SPEND_GROUP_CAP, RC_SPEND_MAX_WINDOW_DAYS, RC_SPEND_REASON_MAX_CHARS } from '../src/routes/rc-spend.js';
import { jobsSchemaSql } from './lib/jobs-schema.js';

// BH-10764: GET /api/metrics/rc-spend, the spend of calls that ended with a
// non-zero rc, grouped by project, stage, rc and the `end=` reason in the
// note. Driven through the real worker.fetch over a real schema in
// node:sqlite (the same harness as cost-breakdown.bh-3557.test.js). Each test
// seeds its own rows under its own project names; no test reads another's.

const SECRET = 'test-secret';
const SCHEMA = jobsSchemaSql();

let DatabaseSync = null;
try { ({ DatabaseSync } = await import('node:sqlite')); } catch { DatabaseSync = null; }

function d1(db) {
  const exec = (sql, binds) => {
    const stmt = db.prepare(sql);
    if (/^\s*(SELECT|PRAGMA)\b/i.test(sql)) return { results: stmt.all(...binds), meta: { changes: 0 } };
    const r = stmt.run(...binds);
    return { results: [], meta: { changes: Number(r.changes) } };
  };
  const make = (sql, binds) => ({
    _sql: sql, _binds: binds,
    bind: (...b) => make(sql, b),
    run: async () => exec(sql, binds),
    first: async () => { const r = exec(sql, binds); return r.results.length ? r.results[0] : null; },
    all: async () => exec(sql, binds),
  });
  return { prepare: (sql) => make(sql, []), batch: async (s) => s.map((x) => exec(x._sql, x._binds)) };
}

const NOW_MS = Date.parse('2099-09-25T12:00:00Z');
const SINCE = '2099-09-25T00:00:00Z';
const UNTIL = '2099-09-25T12:00:00Z';
const close = (a, b, msg) => assert.ok(Math.abs(a - b) < 1e-9, `${msg}: ${a} != ${b}`);

// row: { ts, project, stage, rc, note, cost_usd }
function freshD1(t, rows = []) {
  t.mock.timers.enable({ apis: ['Date'], now: NOW_MS });
  const db = new DatabaseSync(':memory:');
  db.exec(SCHEMA);
  const ins = db.prepare(
    `INSERT INTO cost_rows (box, row_hash, line_no, ts, project, stage, rc, note, cost_usd, inserted_at)
     VALUES (?,?,?,?,?,?,?,?,?,?)`);
  rows.forEach((r, i) => ins.run('hub', `h${i}`, i + 1, r.ts, r.project, r.stage, r.rc, r.note ?? null,
    r.cost_usd ?? null, UNTIL));
  return { db, env: { DB: d1(db), HARNESS_SECRET: SECRET } };
}

async function get(env, qs, auth = true) {
  const res = await worker.fetch(new Request('https://jobs.test/api/metrics/rc-spend' + qs,
    { headers: auth ? { authorization: 'Bearer ' + SECRET } : {} }), env);
  return { status: res.status, body: await res.json().catch(() => null) };
}
const win = (extra = '') => `?since=${SINCE}&until=${UNTIL}${extra}`; // determinism: ok explicit absolute since/until window; the route reads no clock
async function ok(env, qs) {
  const r = await get(env, qs);
  assert.equal(r.status, 200, `${qs}: ${JSON.stringify(r.body)}`);
  return r.body;
}
const find = (b, p, s, rc, reason) =>
  b.groups.find((g) => g.project === p && g.stage === s && g.rc === rc && g.reason === reason);

test('R1: groups by project, stage, rc and end= reason, and sums USD', async (t) => {
  if (!DatabaseSync) { t.skip('node:sqlite unavailable on this runtime'); return; }
  const P = 'r1-proj';
  const { db, env } = freshD1(t, [
    { ts: '2099-09-25T01:00:00Z', project: P, stage: 'execute', rc: 1, note: 'cache_ttl=1h;end=max_turns/3/-', cost_usd: 2.5 },
    { ts: '2099-09-25T02:00:00Z', project: P, stage: 'execute', rc: 1, note: 'cache_ttl=1h;end=max_turns/3/-', cost_usd: 1.5 },
    { ts: '2099-09-25T03:00:00Z', project: P, stage: 'execute', rc: 1, note: 'end=timeout/0/-', cost_usd: 4 },
    { ts: '2099-09-25T04:00:00Z', project: P, stage: 'review', rc: 2, note: 'no reason here', cost_usd: 0.25 },
    { ts: '2099-09-25T05:00:00Z', project: P, stage: 'review', rc: 2, note: null, cost_usd: null },
  ]);
  const b = await ok(env, win());
  assert.equal(b.since, SINCE);
  assert.equal(b.until, UNTIL);
  assert.equal(b.rc, null);
  assert.equal(b.truncated, false);
  const mt = find(b, P, 'execute', 1, 'max_turns/3/-');
  assert.ok(mt, JSON.stringify(b.groups));
  assert.equal(mt.calls, 2);
  close(mt.usd, 4, 'max_turns usd');
  const to = find(b, P, 'execute', 1, 'timeout/0/-');
  assert.equal(to.calls, 1);
  close(to.usd, 4, 'timeout usd');
  const rv = find(b, P, 'review', 2, null);
  assert.equal(rv.calls, 2, 'a note with no end= and a NULL note share the null reason');
  close(rv.usd, 0.25, 'review usd (NULL cost counts as 0)');
  assert.equal(b.groups.length, 3);
  assert.ok(b.groups[b.groups.length - 1].usd <= b.groups[0].usd, 'ordered by usd desc');
  db.close();
});

test('R2: rc 0 rows and rows outside the window are not counted', async (t) => {
  if (!DatabaseSync) { t.skip('node:sqlite unavailable on this runtime'); return; }
  const P = 'r2-proj';
  const { db, env } = freshD1(t, [
    { ts: '2099-09-25T01:00:00Z', project: P, stage: 'execute', rc: 0, note: 'end=success/0/-', cost_usd: 99 },
    { ts: '2099-09-25T02:00:00Z', project: P, stage: 'execute', rc: 1, note: 'end=error/1/-', cost_usd: 1 },
    { ts: '2099-09-24T23:59:59Z', project: P, stage: 'execute', rc: 1, note: 'end=error/1/-', cost_usd: 50 },
    { ts: UNTIL, project: P, stage: 'execute', rc: 1, note: 'end=error/1/-', cost_usd: 70 },
  ]);
  const b = await ok(env, win());
  assert.ok(!b.groups.some((g) => g.rc === 0), 'no rc 0 group');
  assert.equal(b.groups.length, 1);
  assert.equal(b.groups[0].calls, 1, 'until is exclusive, since inclusive');
  close(b.groups[0].usd, 1, 'only the rc 1 row in the window');
  db.close();
});

test('R3: rc=1 keeps only rc 1 groups and echoes rc as a number', async (t) => {
  if (!DatabaseSync) { t.skip('node:sqlite unavailable on this runtime'); return; }
  const P = 'r3-proj';
  const { db, env } = freshD1(t, [
    { ts: '2099-09-25T01:00:00Z', project: P, stage: 'plan', rc: 1, note: 'end=a', cost_usd: 1 },
    { ts: '2099-09-25T02:00:00Z', project: P, stage: 'plan', rc: 2, note: 'end=b', cost_usd: 2 },
    { ts: '2099-09-25T03:00:00Z', project: P, stage: 'plan', rc: 124, note: 'end=c', cost_usd: 3 },
  ]);
  const b = await ok(env, win('&rc=1'));
  assert.equal(b.rc, 1);
  assert.equal(b.groups.length, 1);
  assert.equal(b.groups[0].rc, 1);
  assert.equal(b.groups[0].reason, 'a');
  const all = await ok(env, win());
  assert.equal(all.groups.length, 3);
  const zero = await ok(env, win('&rc=0'));
  assert.equal(zero.groups.length, 0, 'rc=0 cannot reopen the rc<>0 filter');
  db.close();
});

test('R4: bad windows and a non-integer rc answer 400', async (t) => {
  if (!DatabaseSync) { t.skip('node:sqlite unavailable on this runtime'); return; }
  const { db, env } = freshD1(t);
  const bad = [
    '',
    `?since=${SINCE}`, // determinism: ok explicit absolute since/until window; the route reads no clock
    `?until=${UNTIL}`,
    `?since=yesterday&until=${UNTIL}`, // determinism: ok explicit absolute since/until window; the route reads no clock
    `?since=${SINCE}&until=2099-13-45T99:00:00Z`,
    `?since=${UNTIL}&until=${SINCE}`, // determinism: ok explicit absolute since/until window; the route reads no clock
    `?since=${SINCE}&until=${SINCE}`, // determinism: ok explicit absolute since/until window; the route reads no clock
    `?since=2099-09-16T23:59:59Z&until=${UNTIL}`,
    win('&rc=abc'),
    win('&rc=1.5'),
    win('&rc='),
  ];
  for (const qs of bad) {
    const r = await get(env, qs);
    assert.equal(r.status, 400, `${qs}: ${JSON.stringify(r.body)}`);
    assert.equal(typeof r.body.error, 'string');
  }
  const eight = await get(env, `?since=2099-09-17T12:00:00Z&until=${UNTIL}`);
  assert.equal(eight.status, 200, 'exactly 8 days is allowed');
  db.close();
});

test('R5: no bearer answers 401', async (t) => {
  if (!DatabaseSync) { t.skip('node:sqlite unavailable on this runtime'); return; }
  const { db, env } = freshD1(t);
  const r = await get(env, win(), false);
  assert.equal(r.status, 401);
  db.close();
});

test('R6: a row posted through POST /api/metrics/cost-rows reads back with its end= reason', async (t) => {
  if (!DatabaseSync) { t.skip('node:sqlite unavailable on this runtime'); return; }
  const { db, env } = freshD1(t);
  const P = 'r6-proj';
  const res = await worker.fetch(new Request('https://jobs.test/api/metrics/cost-rows', {
    method: 'POST',
    headers: { authorization: 'Bearer ' + SECRET, 'content-type': 'application/json' },
    body: JSON.stringify({ box: 'r6-box', rows: [{
      row_hash: 'r6-hash', line_no: 1, ts: '2099-09-25T06:00:00Z', project: P, stage: 'execute',
      rc: 1, cost_usd: 0.75, note: 'cache_ttl=1h;price_v:1;end=success/0/-',
    }] }),
  }), env);
  assert.equal(res.status, 200, JSON.stringify(await res.clone().json().catch(() => null)));
  const b = await ok(env, win());
  const g = find(b, P, 'execute', 1, 'success/0/-');
  assert.ok(g, JSON.stringify(b.groups));
  assert.equal(g.calls, 1);
  close(g.usd, 0.75, 'posted usd');
  db.close();
});

test('R7: the route SQL uses idx_cost_rows_ts on 70,000 rows over 30 days', (t) => {
  if (!DatabaseSync) { t.skip('node:sqlite unavailable on this runtime'); return; }
  const { db } = freshD1(t);
  const ins = db.prepare(
    `INSERT INTO cost_rows (box, row_hash, line_no, ts, project, stage, rc, note, cost_usd, inserted_at)
     VALUES (?,?,?,?,?,?,?,?,?,?)`);
  const start = Date.parse('2099-08-26T12:00:00Z');
  const step = (30 * 86400e3) / 70000;
  db.exec('BEGIN');
  for (let i = 0; i < 70000; i++) {
    const ts = new Date(start + i * step).toISOString().replace(/\.\d{3}Z$/, 'Z');
    ins.run('r7-box', `r7-${i}`, i + 1, ts, `r7-p${i % 40}`, ['plan', 'execute', 'review'][i % 3],
      i % 5 === 0 ? 1 : 0, i % 2 ? 'end=success/0/-' : null, 0.01, UNTIL);
  }
  db.exec('COMMIT');
  for (const rc of [null, 1]) {
    const st = rcSpendStatement(SINCE, UNTIL, rc);
    const plan = db.prepare('EXPLAIN QUERY PLAN ' + st.sql).all(...st.binds).map((r) => r.detail);
    const text = plan.join(' | ');
    assert.ok(plan.some((d) => /USING (COVERING )?INDEX idx_cost_rows_ts\b/.test(d)), `rc=${rc}: ${text}`);
    assert.ok(!plan.some((d) => /^SCAN cost_rows\b(?! USING)/.test(d)), `rc=${rc}: full scan: ${text}`);
  }
  db.close();
});

test('R8: more groups than the cap answer the cap and truncated: true', async (t) => {
  if (!DatabaseSync) { t.skip('node:sqlite unavailable on this runtime'); return; }
  assert.equal(RC_SPEND_GROUP_CAP, 200);
  const rows = [];
  for (let i = 0; i < 201; i++) {
    rows.push({ ts: '2099-09-25T01:00:00Z', project: `r8-p${i}`, stage: 'execute', rc: 1, note: 'end=x', cost_usd: i + 1 });
  }
  const { db, env } = freshD1(t, rows);
  const b = await ok(env, win());
  assert.equal(b.groups.length, 200);
  assert.equal(b.truncated, true);
  assert.ok(!b.groups.some((g) => g.project === 'r8-p0'), 'the cheapest group is the one cut');
  db.close();
});

test('R8b: exactly the cap of groups is not truncated', async (t) => {
  if (!DatabaseSync) { t.skip('node:sqlite unavailable on this runtime'); return; }
  const rows = [];
  for (let i = 0; i < 200; i++) {
    rows.push({ ts: '2099-09-25T01:00:00Z', project: `r8b-p${i}`, stage: 'execute', rc: 1, note: 'end=x', cost_usd: i + 1 });
  }
  const { db, env } = freshD1(t, rows);
  const b = await ok(env, win());
  assert.equal(b.groups.length, 200);
  assert.equal(b.truncated, false);
  db.close();
});

// R9-R11: the three read limits are settings rows (hardcoded-knob, BH-7945).
// Each test writes its own rows into its own in-memory DB.
const setKnob = (db, key, value) =>
  db.prepare("INSERT INTO settings (key,value,note,actor,updated_at) VALUES (?,?,'t','test',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value")
    .run(key, value, UNTIL);

test('R9: the seeded rows equal the code fallbacks', async (t) => {
  if (!DatabaseSync) { t.skip('node:sqlite unavailable on this runtime'); return; }
  const { db, env } = freshD1(t);
  const seeded = Object.fromEntries(db.prepare("SELECT key, value FROM settings WHERE key LIKE 'metrics.rc_spend.%'").all().map((r) => [r.key, r.value]));
  assert.equal(Object.keys(seeded).length, 3, JSON.stringify(seeded));
  assert.equal(seeded['metrics.rc_spend.group_cap'], String(RC_SPEND_GROUP_CAP));
  assert.equal(seeded['metrics.rc_spend.max_window_days'], String(RC_SPEND_MAX_WINDOW_DAYS));
  assert.equal(seeded['metrics.rc_spend.reason_max_chars'], String(RC_SPEND_REASON_MAX_CHARS));
  assert.deepEqual(await rcSpendKnobs(env), { groupCap: 200, maxWindowDays: 8, reasonMaxChars: 160 });
  db.close();
});

test('R10: a settings row moves the group cap, the window and the reason length', async (t) => {
  if (!DatabaseSync) { t.skip('node:sqlite unavailable on this runtime'); return; }
  const rows = [];
  for (let i = 0; i < 5; i++) {
    rows.push({ ts: '2099-09-25T01:00:00Z', project: `r10-p${i}`, stage: 'execute', rc: 1, note: 'end=abcdefghijklmnop', cost_usd: i + 1 });
  }
  const { db, env } = freshD1(t, rows);
  setKnob(db, 'metrics.rc_spend.group_cap', '3');
  setKnob(db, 'metrics.rc_spend.max_window_days', '2');
  setKnob(db, 'metrics.rc_spend.reason_max_chars', '10');
  const b = await ok(env, win());
  assert.equal(b.groups.length, 3);
  assert.equal(b.truncated, true);
  assert.ok(b.groups.every((g) => g.reason === 'abcdefghij'), JSON.stringify(b.groups));
  const three = await get(env, `?since=2099-09-22T12:00:00Z&until=${UNTIL}`);
  assert.equal(three.status, 400);
  assert.match(three.body.error, /2 days or less/);
  const two = await get(env, `?since=2099-09-23T12:00:00Z&until=${UNTIL}`);
  assert.equal(two.status, 200);
  db.close();
});

test('R11: a bad or out-of-bounds row uses the fallback', async (t) => {
  if (!DatabaseSync) { t.skip('node:sqlite unavailable on this runtime'); return; }
  const { db, env } = freshD1(t);
  setKnob(db, 'metrics.rc_spend.group_cap', '0');
  setKnob(db, 'metrics.rc_spend.max_window_days', 'abc');
  setKnob(db, 'metrics.rc_spend.reason_max_chars', '999999');
  assert.deepEqual(await rcSpendKnobs(env), { groupCap: 200, maxWindowDays: 8, reasonMaxChars: 160 });
  db.close();
});

test('R12: a reclassified finished call (rc 0, cli_rc=1;end=...) is not in the rc 1 read', async (t) => {
  if (!DatabaseSync) { t.skip('node:sqlite unavailable on this runtime'); return; }
  // BH-10764 T3: agent-call records a CLI rc 1 with a success envelope as rc 0
  // and keeps the raw fact as cli_rc=1 before the end= field.
  const P = 'r12-proj';
  const { db, env } = freshD1(t, [
    { ts: '2099-09-25T01:00:00Z', project: P, stage: 'execute', rc: 0,
      note: 'cache_ttl=1h;price_v:1;cli_rc=1;end=success/0/-', cost_usd: 40 },
    { ts: '2099-09-25T02:00:00Z', project: P, stage: 'execute', rc: 1,
      note: 'cache_ttl=1h;price_v:1;end=success/1/API Error: 500', cost_usd: 3 },
  ]);
  const b = await ok(env, win('&rc=1'));
  assert.equal(b.groups.length, 1, 'only the rc 1 row');
  assert.equal(b.groups[0].reason, 'success/1/API Error: 500');
  close(b.groups[0].usd, 3, 'the reclassified $40 is not rc 1 spend');
  db.close();
});
