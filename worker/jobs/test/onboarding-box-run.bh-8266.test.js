// BH-8266 (BH-7978.1): the box choices and the box-only run on
// POST /api/onboarding/runs, and a run that closes on its last step on
// POST /api/onboarding/runs/:id/beat. Driven through the REAL worker.fetch on
// node:sqlite with the composed jobs schema. Each case opens its own fresh DB
// and uses its own Idempotency-Key and project names.
//   W1 the admission table: admitted cases 201 with their stored inputs,
//      refused cases 400 naming the field with 0 rows; a box-only run has
//      exactly one step, `box` (no `ready`, so no canary hold)
//   W2 the in-flight guard of a box-only run: refused, admitted and replay cases
//   W3 box-only run: claim, box running, box done -> run done with finished_at
//   W4 a full run: box done leaves the run running (ord 4 is not the last)
//   W5 round-trip: GET of a box-only dedicated run with tailscale off returns
//      the inputs that tests/fixtures/onboarding-box-run.bh-8266.json pins; the
//      shell suite feeds that fixture to _obr_box_inputs
//   W6 EXPLAIN QUERY PLAN of the two new reads on 5,000 runs / 35,000 steps
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { plan, fullScans } from './lib/d1-volume.bh-6727.js';
import { IN_FLIGHT_SQL } from '../src/routes/onboarding.js';
import { LAST_ORD_SQL } from '../src/routes/onboarding-runner.js';

const SECRET = 'tok-fixture-bh8266';
const PATH = '/api/onboarding/runs';
const FULL = { repo: 'example-org/acme-os', project: 'acme-os', tracker: 'github-issues', box: 'shared' };
const BOXONLY = { repo: 'example-org/acme-os', project: 'acme-os', stations: 'box', box: 'dedicated', tailscale: 'on' };
const STATIONS = ['register', 'prompt', 'label', 'box', 'clone', 'smoke', 'ready'];
const FIXTURE = fileURLToPath(new URL('../../../tests/fixtures/onboarding-box-run.bh-8266.json', import.meta.url));

async function fresh(t) {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  return o;
}
async function call(DB, method, path, { body, key } = {}) {
  const headers = { 'content-type': 'application/json', authorization: `Bearer ${SECRET}` };
  if (key !== undefined) headers['idempotency-key'] = key;
  const res = await worker.fetch(new Request(`https://jobs.test${path}`, {
    method, headers, ...(body !== undefined ? { body: JSON.stringify(body) } : {}),
  }), { DB, HARNESS_SECRET: SECRET });
  return { status: res.status, body: await res.json().catch(() => null) };
}
const post = (DB, body, key) => call(DB, 'POST', PATH, { body, key });
const get = (DB, id) => call(DB, 'GET', `${PATH}/${id}`);
const beat = (DB, id, body) => call(DB, 'POST', `${PATH}/${id}/beat`, { body });
const count = (db, table) => db.prepare(`SELECT COUNT(*) AS n FROM ${table}`).get().n;
const run = (db, id) => db.prepare('SELECT * FROM onboarding_runs WHERE id = ?').get(id);
async function created(DB, body, key) {
  const r = await post(DB, body, key);
  assert.equal(r.status, 201, `${JSON.stringify(body)}: ${JSON.stringify(r.body)}`);
  return r.body.id;
}
async function claim(DB, id) {
  const c = await beat(DB, id, { claim: true });
  assert.equal(c.status, 200, JSON.stringify(c.body));
}
async function pass(DB, id, station) {
  for (const state of ['running', 'done']) {
    const r = await beat(DB, id, { station, state });
    assert.equal(r.status, 200, `${station} ${state}: ${JSON.stringify(r.body)}`);
  }
}

test('W1 admission table: box choices, tailscale and the box-only run', async (t) => {
  const o = await fresh(t); if (!o) return;
  const { tracker, ...noTracker } = FULL;
  // [body, stored inputs, step list]
  const admitted = [
    [{ ...FULL, project: 'w1-a' }, { ...FULL, project: 'w1-a' }, STATIONS],
    [{ ...FULL, project: 'w1-b', box: 'dedicated' }, { ...FULL, project: 'w1-b', box: 'dedicated' }, STATIONS],
    [{ ...FULL, project: 'w1-c', box: 'fly' }, { ...FULL, project: 'w1-c', box: 'fly' }, STATIONS],
    [{ ...FULL, project: 'w1-d', box: ' dedicated ', tailscale: 'off' }, { ...FULL, project: 'w1-d', box: 'dedicated', tailscale: 'off' }, STATIONS],
    [{ ...BOXONLY, project: 'w1-e' }, { ...BOXONLY, project: 'w1-e' }, ['box']],
    [{ ...BOXONLY, project: 'w1-f', box: 'fly', tailscale: undefined }, { repo: FULL.repo, project: 'w1-f', stations: 'box', box: 'fly' }, ['box']],
    // a tracker on a box-only run is kept but adds no step
    [{ ...BOXONLY, project: 'w1-g', tracker: 'board' }, { ...BOXONLY, project: 'w1-g', tracker: 'board' }, ['box']],
  ];
  let i = 0;
  for (const [body, inputs, steps] of admitted) {
    const id = await created(o.DB, body, `key-fixture-w1-ok-${i++}`);
    const g = await get(o.DB, id);
    assert.equal(g.status, 200);
    const sorted = Object.fromEntries(Object.entries(inputs).sort(([a], [b]) => (a < b ? -1 : 1)));
    assert.deepEqual(g.body.run.inputs, sorted, JSON.stringify(body));
    assert.deepEqual(g.body.steps.map((s) => s.station), steps, JSON.stringify(body));
    assert.deepEqual(g.body.steps.map((s) => s.ord), steps.map((_, n) => n + 1));
  }
  const runs0 = count(o.db, 'onboarding_runs');
  const steps0 = count(o.db, 'onboarding_steps');
  assert.equal(runs0, admitted.length);
  const refused = [
    ['box', { ...FULL, project: 'w1-r0', box: 'pool' }],
    ['box', { ...FULL, project: 'w1-r1', box: 'Dedicated' }],
    ['box', { ...BOXONLY, project: 'w1-r2', box: 'shared' }],
    ['box', { ...BOXONLY, project: 'w1-r3', box: undefined }],
    ['stations', { ...BOXONLY, project: 'w1-r4', stations: 'box,clone' }],
    ['stations', { ...BOXONLY, project: 'w1-r5', stations: 'Box' }],
    ['tailscale', { ...BOXONLY, project: 'w1-r6', tailscale: 'yes' }],
    ['tailscale', { ...BOXONLY, project: 'w1-r7', tailscale: 'ON' }],
    ['tracker', { ...noTracker, project: 'w1-r8' }],
    ['repo', { ...BOXONLY, project: 'w1-r9', repo: undefined }],
  ];
  for (const [field, body] of refused) {
    const r = await post(o.DB, body, `key-fixture-w1-bad-${i++}`);
    assert.equal(r.status, 400, `${field} ${JSON.stringify(body)}`);
    assert.equal(r.body.error, 'invalid_field');
    assert.equal(r.body.field, field, JSON.stringify(body));
  }
  assert.equal(count(o.db, 'onboarding_runs'), runs0, 'a refusal writes no run');
  assert.equal(count(o.db, 'onboarding_steps'), steps0, 'a refusal writes no step');
});

test('W2 in-flight guard: one box-only run per project at a time; replay and other cases admitted', async (t) => {
  const o = await fresh(t); if (!o) return;
  // a queued box-only run for p, then a second key for p -> 409, no row
  const first = await created(o.DB, BOXONLY, 'key-fixture-w2-a');
  const before = [count(o.db, 'onboarding_runs'), count(o.db, 'onboarding_steps')];
  const dup = await post(o.DB, BOXONLY, 'key-fixture-w2-b');
  assert.equal(dup.status, 409, JSON.stringify(dup.body));
  assert.deepEqual(dup.body, { error: 'run_in_flight', id: first });
  assert.deepEqual([count(o.db, 'onboarding_runs'), count(o.db, 'onboarding_steps')], before);
  // the same key replayed -> 200 created:false, not 409
  const replay = await post(o.DB, BOXONLY, 'key-fixture-w2-a');
  assert.equal(replay.status, 200, JSON.stringify(replay.body));
  assert.equal(replay.body.id, first);
  assert.equal(replay.body.created, false);
  // a running box-only run still refuses
  await claim(o.DB, first);
  assert.equal((await post(o.DB, { ...BOXONLY, box: 'fly', tailscale: undefined }, 'key-fixture-w2-c')).status, 409);
  // another project is not affected
  await created(o.DB, { ...BOXONLY, project: 'other-os' }, 'key-fixture-w2-d');
  // a FULL run for p while one is in flight: unchanged, the guard is box-only
  const full = await created(o.DB, FULL, 'key-fixture-w2-e');
  // the box-only run ends; the full run still runs -> a box-only run for p refused
  await pass(o.DB, first, 'box');
  assert.equal(run(o.db, first).state, 'done');
  o.db.prepare("UPDATE onboarding_runs SET created_at = '2026-01-01T00:00:00Z' WHERE id = ?").run(first);
  await claim(o.DB, full);
  const byFull = await post(o.DB, BOXONLY, 'key-fixture-w2-f');
  assert.equal(byFull.status, 409, JSON.stringify(byFull.body));
  assert.deepEqual(byFull.body, { error: 'run_in_flight', id: full });
  // the full run fails; nothing for p is queued or running -> admitted
  const f = await beat(o.DB, full, { station: 'register', state: 'running' });
  assert.equal(f.status, 200);
  assert.equal((await beat(o.DB, full, { station: 'register', state: 'failed' })).status, 200);
  assert.equal(run(o.db, full).state, 'failed');
  await created(o.DB, BOXONLY, 'key-fixture-w2-g');
  // a cancelled earlier run does not block either
  const q = 'w2-cancel';
  const c1 = await created(o.DB, { ...BOXONLY, project: q }, 'key-fixture-w2-h');
  o.db.prepare("UPDATE onboarding_runs SET state = 'cancelled' WHERE id = ?").run(c1);
  await created(o.DB, { ...BOXONLY, project: q }, 'key-fixture-w2-i');
});

test('W3 box-only run: claim, box running, box done -> run done with finished_at', async (t) => {
  const o = await fresh(t); if (!o) return;
  const id = await created(o.DB, BOXONLY, 'key-fixture-w3');
  await claim(o.DB, id);
  const r1 = await beat(o.DB, id, { station: 'box', state: 'running' });
  assert.equal(r1.body.run_state, 'running');
  assert.equal(run(o.db, id).finished_at, null);
  const r2 = await beat(o.DB, id, { station: 'box', state: 'done' });
  assert.equal(r2.status, 200, JSON.stringify(r2.body));
  assert.equal(r2.body.run_state, 'done');
  const r = run(o.db, id);
  assert.equal(r.state, 'done');
  assert.ok(r.finished_at, 'finished_at set');
  // a box failure on a box-only run fails the run (not done)
  const id2 = await created(o.DB, { ...BOXONLY, project: 'w3-fail' }, 'key-fixture-w3-f');
  await claim(o.DB, id2);
  await beat(o.DB, id2, { station: 'box', state: 'running' });
  assert.equal((await beat(o.DB, id2, { station: 'box', state: 'failed' })).body.run_state, 'failed');
  assert.equal(run(o.db, id2).state, 'failed');
});

test('W4 a full run: box done (ord 4) and smoke done (ord 6) leave the run running', async (t) => {
  const o = await fresh(t); if (!o) return;
  const id = await created(o.DB, { ...FULL, box: 'dedicated' }, 'key-fixture-w4');
  await claim(o.DB, id);
  for (const st of STATIONS.slice(0, 4)) await pass(o.DB, id, st);
  assert.equal(run(o.db, id).state, 'running', 'box done is not the end of a full run');
  for (const st of STATIONS.slice(4, 6)) await pass(o.DB, id, st);
  assert.equal(run(o.db, id).state, 'running');
  assert.equal(run(o.db, id).finished_at, null);
  await pass(o.DB, id, 'ready');
  assert.equal(run(o.db, id).state, 'done');
});

test('W5 round-trip: a box-only dedicated run with tailscale off reads back as the shell fixture', async (t) => {
  const o = await fresh(t); if (!o) return;
  const fixture = JSON.parse(readFileSync(FIXTURE, 'utf8'));
  const id = await created(o.DB, fixture.inputs, 'key-fixture-w5');
  const g = await get(o.DB, id);
  assert.equal(g.status, 200);
  assert.deepEqual(g.body.run.inputs, fixture.inputs);
  assert.deepEqual(Object.keys(g.body.run.inputs), Object.keys(fixture.inputs), 'sorted key order');
  assert.deepEqual(g.body.steps.map((s) => s.station), fixture.steps);
  has(g.body.run.inputs, { box: 'dedicated', tailscale: 'off', stations: 'box' });
});

test('W6 EXPLAIN QUERY PLAN: the in-flight read and the last-step read use their indexes at volume', async (t) => {
  const o = await fresh(t); if (!o) return;
  const { db } = o;
  const STATES = ['queued', 'running', 'failed', 'done', 'cancelled'];
  db.exec('BEGIN');
  const runIns = db.prepare('INSERT INTO onboarding_runs (id, project, repo, inputs_json, state, created_at, updated_at) VALUES (?,?,?,?,?,?,?)');
  const stepIns = db.prepare('INSERT INTO onboarding_steps (run_id, station, ord, state) VALUES (?,?,?,?)');
  for (let i = 0; i < 5000; i++) {
    const id = `ob_${String(i).padStart(20, '0')}`;
    const ts = `2026-${String(1 + (i % 12)).padStart(2, '0')}-01T00:00:${String(i % 60).padStart(2, '0')}Z`;
    runIns.run(id, `proj-${i % 50}`, `o/proj-${i % 50}`, '{}', STATES[i % 5], ts, ts);
    STATIONS.forEach((st, k) => stepIns.run(id, st, k + 1, 'queued'));
  }
  db.exec('COMMIT');
  db.exec('ANALYZE');
  const T = ['onboarding_runs', 'onboarding_steps'];
  const check = (sql, binds, index) => {
    const p = plan(db, sql, ...binds);
    assert.deepEqual(fullScans(p, T), [], p.join(' | '));
    assert.ok(p.some((l) => l.includes(index)), `${index} not in: ${p.join(' | ')}`);
  };
  check(IN_FLIGHT_SQL, ['proj-7'], 'idx_onboarding_runs_project_created');
  check(LAST_ORD_SQL, ['ob_00000000000000000042'], 'idx_onboarding_steps_run_ord');
});

function has(obj, want) { for (const [k, v] of Object.entries(want)) assert.equal(obj[k], v, k); }
