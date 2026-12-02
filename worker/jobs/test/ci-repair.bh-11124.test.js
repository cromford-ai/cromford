import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import {
  ciRepairCostStatement, ciRepairAttemptStatement, ciRepairKnobs, classifyRounds,
  CI_REPAIR_MAX_WINDOW_DAYS, CI_REPAIR_SETTLE_HOURS, CI_REPAIR_ATTEMPT_CAP, CI_REPAIR_GROUP_CAP,
} from '../src/routes/ci-repair.js';
import { jobsSchemaSql } from './lib/jobs-schema.js';

// BH-11124: GET /api/metrics/ci-repair, the cost per CI repair round (from the
// cilh= tag on cost_rows) and the repair success rate (from the br_attempt
// ledger rows), per project. Driven through the real worker.fetch over a real
// schema in node:sqlite (the harness of rc-spend.bh-10764.test.js). Each test
// seeds its own rows in its own in-memory DB.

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
const SINCE = '2099-09-20T00:00:00Z';
const UNTIL = '2099-09-25T00:00:00Z';
const close = (a, b, msg) => assert.ok(Math.abs(a - b) < 1e-9, `${msg}: ${a} != ${b}`);

const insCost = (db) => db.prepare(
  `INSERT INTO cost_rows (box, row_hash, line_no, ts, project, stage, rc, note, cost_usd, inserted_at)
   VALUES (?,?,?,?,?,?,?,?,?,?)`);
const insLedger = (db) => db.prepare(
  `INSERT INTO ledgers (kind, key, status, job_id, actor, detail, created_at, updated_at)
   VALUES (?,?,?,?,?,?,?,?)`);

function freshD1(t) {
  t.mock.timers.enable({ apis: ['Date'], now: NOW_MS });
  const db = new DatabaseSync(':memory:');
  db.exec(SCHEMA);
  return { db, env: { DB: d1(db), HARNESS_SECRET: SECRET } };
}
function seedCost(db, rows) {
  const ins = insCost(db);
  rows.forEach((r, i) => ins.run('hub', `c${i}-${r.project}-${r.ts}`, i + 1, r.ts, r.project, r.stage, r.rc ?? 0,
    r.note ?? null, r.cost_usd ?? null, UNTIL));
}

// The br_attempt row shape bra_put writes (bin/blocked-resolver.d/
// bh-7801-br-attempts.sh): key <project>/<rkey>#<stamp digits>#<n6>, status the
// action, detail {at, action, reason, detail, url?, head?}, updated_at the
// worker's nowIso() at the PUT.
const digits = (iso) => iso.replace(/[^0-9]/g, '');
function attempt({ project, rkey, at, n = 0, action, reason, detail, head, url = 'https://github.com/o/r/pull/1' }) {
  const d = { at, action, reason, detail, url };
  if (head) d.head = head;
  return {
    key: `${project}/${rkey}#${digits(at)}#${String(n).padStart(6, '0')}`,
    status: action, detail: JSON.stringify(d), updated_at: at,
  };
}
function seedAttempts(db, rows) {
  const ins = insLedger(db);
  for (const r of rows) ins.run('br_attempt', r.key, r.status, null, 'test', r.detail, r.updated_at, r.updated_at);
}

async function get(env, qs, auth = true) {
  const res = await worker.fetch(new Request('https://jobs.test/api/metrics/ci-repair' + qs,
    { headers: auth ? { authorization: 'Bearer ' + SECRET } : {} }), env);
  return { status: res.status, body: await res.json().catch(() => null) };
}
const win = (s = SINCE, u = UNTIL) => `?since=${s}&until=${u}`; // determinism: ok explicit absolute since/until window; the clock is mocked
async function ok(env, qs = win()) {
  const r = await get(env, qs);
  assert.equal(r.status, 200, `${qs}: ${JSON.stringify(r.body)}`);
  return r.body;
}
const proj = (b, p) => b.projects.find((x) => x.project === p);

const SHA = 'abc1234';
const SHA40 = 'abc1234' + '0'.repeat(33);
const OTHER40 = 'def5678' + '0'.repeat(33);
const RED = 'red-ci-twice';

test('W1: cost per tag: off, handle, raw and reader; an untagged execute row is not counted', async (t) => {
  if (!DatabaseSync) { t.skip('node:sqlite unavailable on this runtime'); return; }
  const { db, env } = freshD1(t);
  const P = 'w1-proj';
  seedCost(db, [
    { ts: '2099-09-21T01:00:00Z', project: P, stage: 'execute', note: 'cache_ttl=1h;price_v:1;cilh=off', cost_usd: 1 },
    { ts: '2099-09-21T02:00:00Z', project: P, stage: 'execute', note: 'cache_ttl=1h;cilh=off', cost_usd: 1 },
    { ts: '2099-09-21T03:00:00Z', project: P, stage: 'execute', note: 'cache_ttl=1h;cilh=handle', cost_usd: 0.6 },
    { ts: '2099-09-21T04:00:00Z', project: P, stage: 'execute', note: 'cilh=raw.no-route', cost_usd: 0.9 },
    { ts: '2099-09-21T05:00:00Z', project: P, stage: 'ci-log-reader', note: 'cilh-reader', cost_usd: 0.01 },
    { ts: '2099-09-21T06:00:00Z', project: P, stage: 'execute', note: 'cache_ttl=1h', cost_usd: 5 },
  ]);
  const b = await ok(env);
  const p = proj(b, P);
  assert.ok(p, JSON.stringify(b));
  assert.equal(p.cost.off.calls, 2); close(p.cost.off.usd, 2, 'off usd');
  assert.equal(p.cost.handle.calls, 1); close(p.cost.handle.usd, 0.6, 'handle usd');
  assert.equal(p.cost.raw.calls, 1); close(p.cost.raw.usd, 0.9, 'raw usd');
  assert.equal(p.cost.reader.calls, 1); close(p.cost.reader.usd, 0.01, 'reader usd');
  assert.equal(b.truncated_cost, false);
  db.close();
});

test('W2: two projects; rows outside [since, until) are not counted', async (t) => {
  if (!DatabaseSync) { t.skip('node:sqlite unavailable on this runtime'); return; }
  const { db, env } = freshD1(t);
  seedCost(db, [
    { ts: '2099-09-21T01:00:00Z', project: 'w2-a', stage: 'execute', note: 'cilh=off', cost_usd: 1 },
    { ts: '2099-09-21T01:00:00Z', project: 'w2-b', stage: 'execute', note: 'cilh=handle', cost_usd: 3 },
    { ts: '2099-09-19T23:59:59Z', project: 'w2-a', stage: 'execute', note: 'cilh=off', cost_usd: 50 },
    { ts: UNTIL, project: 'w2-a', stage: 'execute', note: 'cilh=off', cost_usd: 70 },
    { ts: SINCE, project: 'w2-b', stage: 'execute', note: 'cilh=handle', cost_usd: 4 },
  ]);
  const b = await ok(env);
  assert.deepEqual(b.projects.map((x) => x.project), ['w2-a', 'w2-b']);
  assert.equal(proj(b, 'w2-a').cost.off.calls, 1, 'until is exclusive');
  close(proj(b, 'w2-a').cost.off.usd, 1, 'w2-a off');
  assert.equal(proj(b, 'w2-b').cost.handle.calls, 2, 'since is inclusive');
  close(proj(b, 'w2-b').cost.handle.usd, 7, 'w2-b handle');
  assert.equal(proj(b, 'w2-a').cost.handle.calls, 0, 'a tag with no rows is zero');
  db.close();
});

// classifyRounds over rows in the bra_put shape. now = NOW_MS, settle 24 h.
const CL = { since: SINCE, until: UNTIL, nowMs: NOW_MS, settleMs: 24 * 3600e3 };
const one = (rows, p = 'cl') => {
  const r = classifyRounds(rows, CL).find((x) => x.project === p);
  return r || { rounds: 0, green: 0, red: 0, failed: 0, pending: 0, decided: 0, success_rate: null };
};
const round = (o) => attempt({ project: 'cl', rkey: 'o-r-1', action: 'fix-round', reason: RED, head: OTHER40, ...o });

test('W3: green: pushed, no later rung on the pushed head; also a later rung on another head or another record', () => {
  const g1 = one([round({ at: '2099-09-21T01:00:00Z', detail: `pushed ${SHA} to ticket/x, typecheck+unit green` })]);
  assert.deepEqual([g1.rounds, g1.green, g1.red, g1.failed, g1.pending], [1, 1, 0, 0, 0]);
  assert.equal(g1.success_rate, 100);
  const g2 = one([
    round({ at: '2099-09-21T01:00:00Z', detail: `pushed ${SHA} to ticket/x, typecheck+unit green` }),
    round({ at: '2099-09-21T05:00:00Z', detail: 'agent rc=1, verify rc=0 — no verified commit', head: 'fff9999' + '0'.repeat(33) }),
    attempt({ project: 'cl', rkey: 'o-r-2', at: '2099-09-21T06:00:00Z', action: 'fix-round', reason: RED, head: SHA40, detail: 'agent rc=1' }),
  ]);
  assert.equal(g2.green, 1, 'another head on the same record, the same head on another record: still green');
  assert.equal(g2.failed, 2);
});

test('W4: red: a later ci-red rung of the same record on the pushed head (prefix, any case)', () => {
  const r1 = one([
    round({ at: '2099-09-21T01:00:00Z', detail: `pushed ${SHA} to ticket/x, typecheck+unit green` }),
    attempt({ project: 'cl', rkey: 'o-r-1', at: '2099-09-21T03:00:00Z', action: 'regen', reason: 'red-twice', head: SHA40, detail: 'x' }),
  ]);
  assert.equal(r1.red, 1);
  assert.equal(r1.green, 0);
  assert.equal(r1.success_rate, 0);
  const r2 = one([
    round({ at: '2099-09-21T01:00:00Z', detail: `pushed ${SHA} to ticket/x` }),
    round({ at: '2099-09-21T03:00:00Z', head: SHA40.toUpperCase(), detail: 'guard-silenced — not pushed' }),
  ]);
  assert.equal(r2.red, 1, 'an uppercase head is lowercased before the compare');
  assert.equal(r2.failed, 1);
  assert.equal(r2.success_rate, 0);
});

test('W5: failed: every detail that is not "pushed <sha>" at the start', () => {
  const rows = [
    'agent rc=1, verify rc=0 — no verified commit',
    'guard-silenced — not pushed',
    'push rejected under the lease',
    'not pushed: pushed later',
  ].map((d, i) => round({ at: `2099-09-21T0${i + 1}:00:00Z`, detail: d }));
  const f = one(rows);
  assert.deepEqual([f.rounds, f.failed, f.green, f.red], [4, 4, 0, 0]);
  assert.equal(f.success_rate, 0);
});

test('W6: pending: pushed and younger than settle_hours; success_rate leaves it out', () => {
  const p = one([
    round({ at: '2099-09-24T23:00:00Z', detail: `pushed ${SHA} to ticket/x` }),
    round({ at: '2099-09-21T01:00:00Z', n: 1, detail: 'push rejected under the lease' }),
    round({ at: '2099-09-21T02:00:00Z', n: 2, detail: 'pushed 1111111 to ticket/x' }),
  ]);
  assert.deepEqual([p.rounds, p.pending, p.decided, p.green, p.failed], [3, 1, 2, 1, 1]);
  assert.equal(p.success_rate, 50);
});

test('W7: not a round: fix-round-noop, fix-round-held, a non-ci-red reason, a round before since', () => {
  const n = one([
    round({ at: '2099-09-21T01:00:00Z', action: 'fix-round-noop', detail: `pushed ${SHA}` }),
    round({ at: '2099-09-21T02:00:00Z', action: 'fix-round-held', detail: 'not pushed: the hold was re-read' }),
    round({ at: '2099-09-21T03:00:00Z', reason: 'head-not-reapproved', detail: `pushed ${SHA}` }),
    round({ at: '2099-09-19T01:00:00Z', detail: `pushed ${SHA}` }),
    round({ at: '2099-09-25T00:00:00Z', detail: `pushed ${SHA}` }),
  ]);
  assert.equal(n.rounds, 0);
  assert.equal(n.success_rate, null, 'no decided round: null, not 0');
  // A round before since is not counted, and its own successor (the in-window
  // row on the head it pushed) does not change the in-window round's result.
  const s = one([
    round({ at: '2099-09-19T01:00:00Z', detail: 'pushed 2222222 to x' }),
    round({ at: '2099-09-21T01:00:00Z', head: '2222222' + '0'.repeat(33), detail: `pushed ${SHA} to x` }),
  ]);
  assert.equal(s.rounds, 1, 'the before-since round only proves the in-window round');
  assert.equal(s.green, 1);
});

test('W13: a CI-exhaustion terminal with no head ends the last pushed round red; resolved-merged does not', () => {
  // Two pushed rounds, CI red after each, then the park/re-plan/abandon row
  // (bin/lib/br/opt/cirepair.sh, br_abandon): no head on the terminal row.
  const S2 = '2222222';
  const exhaust = (status) => one([
    round({ at: '2099-09-21T01:00:00Z', detail: `pushed ${SHA} to ticket/x, typecheck+unit green` }),
    round({ at: '2099-09-21T02:00:00Z', head: SHA40, detail: `pushed ${S2} to ticket/x, typecheck+unit green` }),
    attempt({ project: 'cl', rkey: 'o-r-1', at: '2099-09-21T03:00:00Z', action: status, reason: RED, detail: 'CI red after 2 pushed repair round(s)' }),
  ]);
  for (const st of ['ci-replan', 'ci-parked', 'ci-park-superseded', 'abandoned']) {
    const e = exhaust(st);
    assert.deepEqual([e.rounds, e.green, e.red, e.success_rate], [2, 0, 2, 0], `${st}: both rounds red, 0%`);
  }
  const m = exhaust('resolved-merged');
  assert.deepEqual([m.green, m.red], [1, 1], 'resolved-merged means green: the last round stays green');
  // The terminal ends only the last pushed round before it: a pushed round
  // whose head a later round names is red by the head; a round on another
  // record is not touched.
  const o = one([
    round({ at: '2099-09-21T01:00:00Z', detail: `pushed ${SHA} to ticket/x` }),
    attempt({ project: 'cl', rkey: 'o-r-2', at: '2099-09-21T03:00:00Z', action: 'abandoned', reason: RED, detail: 'x' }),
  ]);
  assert.equal(o.green, 1, 'a terminal on another record does not end this round');
  // A terminal with a non-ci-red reason does not end the round.
  const n = one([
    round({ at: '2099-09-21T01:00:00Z', detail: `pushed ${SHA} to ticket/x` }),
    attempt({ project: 'cl', rkey: 'o-r-1', at: '2099-09-21T03:00:00Z', action: 'abandoned', reason: 'head-not-reapproved', detail: 'x' }),
  ]);
  assert.equal(n.green, 1, 'an abandon for another reason is not a CI-red end');
});

test('W8: the ATTEMPTS SQL keeps the ci-red rows and drops other reasons and a non-JSON detail', async (t) => {
  if (!DatabaseSync) { t.skip('node:sqlite unavailable on this runtime'); return; }
  const { db, env } = freshD1(t);
  const P = 'w8-proj';
  seedAttempts(db, [
    attempt({ project: P, rkey: 'r', at: '2099-09-21T01:00:00Z', action: 'fix-round', reason: RED, head: OTHER40, detail: `pushed ${SHA} to x` }),
    attempt({ project: P, rkey: 'r', at: '2099-09-21T02:00:00Z', n: 1, action: 'fix-round', reason: 'head-not-reapproved', head: OTHER40, detail: 'pushed 3333333 to x' }),
    { key: `${P}/r#20990921030000#000002`, status: 'fix-round', detail: '{"at":"2099-09-21T03:00:00Z","action":"fix-round","reason":"red-ci-tw', updated_at: '2099-09-21T03:00:00Z' },
    attempt({ project: P, rkey: 'q', at: '2099-09-21T04:00:00Z', action: 'fix-round', reason: 'queue-dequeued', detail: 'agent rc=1' }),
  ]);
  const st = ciRepairAttemptStatement(SINCE, UNTIL);
  const rows = db.prepare(st.sql).all(...st.binds);
  assert.deepEqual(rows.map((r) => r.key), [`${P}/r#20990921010000#000000`, `${P}/q#20990921040000#000000`]);
  const b = await ok(env);
  const p = proj(b, P);
  assert.deepEqual([p.rounds, p.green, p.failed, p.decided], [2, 1, 1, 2]);
  assert.equal(p.success_rate, 50);
  assert.equal(p.cost.off.calls, 0, 'a project only in the attempts read gets zero cost');
  db.close();
});

// knobsAre — the four knob fields this ticket owns, one by one.
const knobsAre = (k, want) => { for (const f of Object.keys(want)) assert.equal(k[f], want[f], f); };
const setKnob = (db, key, value) =>
  db.prepare("INSERT INTO settings (key,value,note,actor,updated_at) VALUES (?,?,'t','test',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value")
    .run(key, value, UNTIL);

test('W9: knobs: seeds equal the fallbacks; bad rows and an unreadable table give the fallbacks', async (t) => {
  if (!DatabaseSync) { t.skip('node:sqlite unavailable on this runtime'); return; }
  const FB = { maxWindowDays: 15, settleHours: 24, attemptCap: 20000, groupCap: 500 };
  assert.deepEqual([CI_REPAIR_MAX_WINDOW_DAYS, CI_REPAIR_SETTLE_HOURS, CI_REPAIR_ATTEMPT_CAP, CI_REPAIR_GROUP_CAP], [15, 24, 20000, 500]);
  const { db, env } = freshD1(t);
  const seeded = Object.fromEntries(db.prepare("SELECT key, value FROM settings WHERE key LIKE 'metrics.ci_repair.%'").all().map((r) => [r.key, r.value]));
  assert.equal(Object.keys(seeded).length, 4, JSON.stringify(seeded));
  assert.equal(seeded['metrics.ci_repair.max_window_days'], '15');
  assert.equal(seeded['metrics.ci_repair.settle_hours'], '24');
  assert.equal(seeded['metrics.ci_repair.attempt_cap'], '20000');
  assert.equal(seeded['metrics.ci_repair.group_cap'], '500');
  knobsAre(await ciRepairKnobs(env), FB);
  setKnob(db, 'metrics.ci_repair.max_window_days', '3');
  setKnob(db, 'metrics.ci_repair.settle_hours', '2');
  setKnob(db, 'metrics.ci_repair.attempt_cap', '100');
  setKnob(db, 'metrics.ci_repair.group_cap', '7');
  knobsAre(await ciRepairKnobs(env), { maxWindowDays: 3, settleHours: 2, attemptCap: 100, groupCap: 7 });
  setKnob(db, 'metrics.ci_repair.max_window_days', '32');
  setKnob(db, 'metrics.ci_repair.settle_hours', 'abc');
  setKnob(db, 'metrics.ci_repair.attempt_cap', '99');
  setKnob(db, 'metrics.ci_repair.group_cap', '1.5');
  knobsAre(await ciRepairKnobs(env), FB);
  db.exec('DROP TABLE settings');
  knobsAre(await ciRepairKnobs(env), FB);
  db.close();
});

test('W10: a bad since/until, until <= since and a window over max_window_days answer 400; no bearer 401', async (t) => {
  if (!DatabaseSync) { t.skip('node:sqlite unavailable on this runtime'); return; }
  const { db, env } = freshD1(t);
  const bad = [
    '', `?since=${SINCE}`, `?until=${UNTIL}`, // determinism: ok explicit absolute since/until window
    `?since=yesterday&until=${UNTIL}`, // determinism: ok explicit absolute since/until window
    `?since=${SINCE}&until=2099-13-45T99:00:00Z`,
    win(UNTIL, SINCE), win(SINCE, SINCE),
    win('2099-09-09T23:59:59Z', UNTIL),
  ];
  for (const qs of bad) {
    const r = await get(env, qs);
    assert.equal(r.status, 400, `${qs}: ${JSON.stringify(r.body)}`);
    assert.equal(typeof r.body.error, 'string');
  }
  assert.equal((await get(env, win('2099-09-10T00:00:00Z', UNTIL))).status, 200, 'exactly 15 days is allowed');
  setKnob(db, 'metrics.ci_repair.max_window_days', '2');
  const r = await get(env, win('2099-09-22T00:00:00Z', UNTIL));
  assert.equal(r.status, 400);
  assert.match(r.body.error, /2 days or less/);
  assert.equal((await get(env, win(), false)).status, 401);
  db.close();
});

test('W11: more attempt rows than attempt_cap answer truncated_attempts: true; more groups than group_cap truncated_cost', async (t) => {
  if (!DatabaseSync) { t.skip('node:sqlite unavailable on this runtime'); return; }
  const { db, env } = freshD1(t);
  setKnob(db, 'metrics.ci_repair.attempt_cap', '100');
  setKnob(db, 'metrics.ci_repair.group_cap', '2');
  const rows = [];
  for (let i = 0; i < 100; i++) {
    rows.push(attempt({ project: 'w11', rkey: `r${i}`, at: '2099-09-21T01:00:00Z', action: 'fix-round', reason: RED, detail: 'agent rc=1' }));
  }
  seedAttempts(db, rows);
  seedCost(db, [
    { ts: '2099-09-21T01:00:00Z', project: 'w11-a', stage: 'execute', note: 'cilh=off', cost_usd: 1 },
    { ts: '2099-09-21T01:00:00Z', project: 'w11-b', stage: 'execute', note: 'cilh=off', cost_usd: 1 },
  ]);
  const at = await ok(env);
  assert.equal(at.truncated_attempts, false, 'exactly the cap is not truncated');
  assert.equal(at.truncated_cost, false, 'exactly the group cap is not truncated');
  seedAttempts(db, [attempt({ project: 'w11', rkey: 'r100', at: '2099-09-21T02:00:00Z', action: 'fix-round', reason: RED, detail: 'agent rc=1' })]);
  seedCost(db, [{ ts: '2099-09-21T01:00:00Z', project: 'w11-c', stage: 'execute', note: 'cilh=off', cost_usd: 1 }]);
  const over = await ok(env);
  assert.equal(over.truncated_attempts, true);
  assert.equal(over.truncated_cost, true);
  assert.equal(proj(over, 'w11').rounds, 100, 'the answer counts only the capped rows');
  db.close();
});

test('W12: the answer shape, and a row written through PUT /api/ledger reads back as a round', async (t) => {
  if (!DatabaseSync) { t.skip('node:sqlite unavailable on this runtime'); return; }
  t.mock.timers.enable({ apis: ['Date'], now: Date.parse('2099-09-21T01:00:00Z') });
  const db = new DatabaseSync(':memory:');
  db.exec(SCHEMA);
  const env = { DB: d1(db), HARNESS_SECRET: SECRET };
  const a = attempt({ project: 'w12', rkey: 'o-r-9', at: '2099-09-21T01:00:00Z', action: 'fix-round', reason: 'provenance-ci-red', head: OTHER40, detail: `pushed ${SHA} to x` });
  const put = await worker.fetch(new Request('https://jobs.test/api/ledger', {
    method: 'PUT', headers: { authorization: 'Bearer ' + SECRET, 'content-type': 'application/json' },
    body: JSON.stringify({ kind: 'br_attempt', key: a.key, status: a.status, detail: a.detail }),
  }), env);
  assert.equal(put.status, 200);
  t.mock.timers.setTime(NOW_MS);
  const b = await ok(env);
  for (const k of ['since', 'until', 'settle_hours', 'projects', 'truncated_attempts', 'truncated_cost']) assert.ok(k in b, k);
  assert.equal(b.since, SINCE); assert.equal(b.until, UNTIL); assert.equal(b.settle_hours, 24);
  const p = proj(b, 'w12');
  for (const k of ['project', 'rounds', 'green', 'red', 'failed', 'pending', 'decided', 'success_rate', 'cost']) assert.ok(k in p, k);
  for (const k of ['off', 'handle', 'raw', 'reader']) assert.deepEqual(Object.keys(p.cost[k]).sort(), ['calls', 'usd']);
  assert.deepEqual([p.rounds, p.green, p.decided, p.success_rate], [1, 1, 1, 100]);
  db.close();
});

test('X1: the COST statement uses idx_cost_rows_ts on 70,000 rows over 30 days', (t) => {
  if (!DatabaseSync) { t.skip('node:sqlite unavailable on this runtime'); return; }
  const { db } = freshD1(t);
  const ins = insCost(db);
  const start = Date.parse('2099-08-26T12:00:00Z');
  const step = (30 * 86400e3) / 70000;
  const stages = ['plan', 'execute', 'review', 'ci-log-reader'];
  db.exec('BEGIN');
  for (let i = 0; i < 70000; i++) {
    const ts = new Date(start + i * step).toISOString().replace(/\.\d{3}Z$/, 'Z');
    ins.run('x1-box', `x1-${i}`, i + 1, ts, `x1-p${i % 40}`, stages[i % 4], 0, i % 3 ? 'cilh=off' : null, 0.01, UNTIL);
  }
  db.exec('COMMIT');
  const st = ciRepairCostStatement(SINCE, UNTIL);
  const plan = db.prepare('EXPLAIN QUERY PLAN ' + st.sql).all(...st.binds).map((r) => r.detail);
  const text = plan.join(' | ');
  assert.ok(plan.some((d) => /USING (COVERING )?INDEX idx_cost_rows_ts\b/.test(d)), text);
  assert.ok(!plan.some((d) => /^SCAN cost_rows\b(?! USING)/.test(d)), `full scan: ${text}`);
  db.close();
});

test('X2: the ATTEMPTS statement uses idx_ledgers_kind_updated on 50,000 rows of 10 kinds', (t) => {
  if (!DatabaseSync) { t.skip('node:sqlite unavailable on this runtime'); return; }
  const { db } = freshD1(t);
  const ins = insLedger(db);
  const start = Date.parse('2099-08-26T12:00:00Z');
  const step = (30 * 86400e3) / 50000;
  db.exec('BEGIN');
  for (let i = 0; i < 50000; i++) {
    const ts = new Date(start + i * step).toISOString().replace(/\.\d{3}Z$/, 'Z');
    const kind = i % 10 === 0 ? 'br_attempt' : `x2-kind-${i % 10}`;
    ins.run(kind, `x2-p/r${i}#${digits(ts)}#000000`, 'fix-round', null, 't',
      JSON.stringify({ at: ts, action: 'fix-round', reason: RED, detail: 'agent rc=1' }), ts, ts);
  }
  db.exec('COMMIT');
  const st = ciRepairAttemptStatement(SINCE, UNTIL);
  const plan = db.prepare('EXPLAIN QUERY PLAN ' + st.sql).all(...st.binds).map((r) => r.detail);
  const text = plan.join(' | ');
  assert.ok(plan.some((d) => /USING (COVERING )?INDEX idx_ledgers_kind_updated\b/.test(d)), text);
  assert.ok(!plan.some((d) => /^SCAN ledgers\b(?! USING)/.test(d)), `full scan: ${text}`);
  db.close();
});
