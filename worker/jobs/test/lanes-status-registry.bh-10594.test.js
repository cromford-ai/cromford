import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';

// BH-10594 (BH-10211.3, scope 5): GET /api/lanes/status read every active
// lane_flag_sightings row, so a flags/all-off file on a box that left the
// fleet (the old hub box-hub) marked every lane OFF and harness-ctl
// printed "FLEET STOP as a FILE on box-hub". The route now keeps a
// sighting only when its box is a registry_boxes row whose role is not
// 'retired'. It fails OPEN: no registry rows, or no readable registry, keeps
// every sighting, because a page that hides a real stop is worse than one
// that shows a stale one.
//
// Real worker.fetch over a real schema.sql database (D2). Sightings go in
// through their production writer, POST /api/lanes/flag-seen. Registry rows
// are seeded by SQL: the only writer is the admin-token import.

const SECRET = 'test-secret';

async function fresh(boxes) {
  const o = await openDb();
  if (!o) return null;
  // The role column is an ensureColumns addition (BH-7191); add it here so the
  // fixture can seed a role. ensureColumns then finds it present.
  o.db.exec('ALTER TABLE registry_boxes ADD COLUMN role TEXT');
  const ins = o.db.prepare(
    "INSERT INTO registry_boxes (box, box_id, role, updated_at) VALUES (?, ?, ?, '2026-11-28T00:00:00Z')");
  for (const [box, role] of boxes) ins.run(box, 'id-' + box, role);
  return { db: o.db, env: { DB: o.DB, HARNESS_SECRET: SECRET } };
}

async function call(env, method, path, body) {
  const headers = { authorization: 'Bearer ' + SECRET };
  const init = { method, headers };
  if (body !== undefined) {
    headers['content-type'] = 'application/json';
    init.body = JSON.stringify(body);
  }
  const res = await worker.fetch(new Request('https://jobs.test' + path, init), env);
  let parsed = null;
  try { parsed = await res.json(); } catch { parsed = null; }
  return { status: res.status, body: parsed };
}
async function ok(env, method, path, body) {
  const r = await call(env, method, path, body);
  assert.equal(r.status, 200, `${method} ${path} refused: ${JSON.stringify(r.body)}`);
  return r.body;
}
const seen = (env, name, box, lane) =>
  ok(env, 'POST', '/api/lanes/flag-seen', { name, box, active: 1, ...(lane ? { lane } : {}) });
const status = (env) => ok(env, 'GET', '/api/lanes/status');
const lane = (s, id) => s.lanes.find((l) => l.id === id);

const FLEET = [['hub-fixture', 'hub'], ['bw-fixture-a', 'build']];
const SKIP = 'node:sqlite unavailable on this runtime';

test('A1: an all-off file from a box not in the registry is ignored', async (t) => {
  const f = await fresh(FLEET);
  if (!f) { t.skip(SKIP); return; }
  await seen(f.env, 'all-off', 'bw-fixture-old');
  const s = await status(f.env);
  assert.deepEqual(s.all_off_flag_boxes, []);
  assert.ok(s.lanes.length > 0);
  assert.ok(s.lanes.every((l) => l.off === false), 'a lane reads OFF from an ignored file');
  assert.deepEqual(s.ignored_flag_sightings, [{ name: 'all-off', box: 'bw-fixture-old' }]);
});

test('A2: an all-off file from a registry box still stops every lane', async (t) => {
  const f = await fresh(FLEET);
  if (!f) { t.skip(SKIP); return; }
  await seen(f.env, 'all-off', 'hub-fixture');
  const s = await status(f.env);
  assert.deepEqual(s.all_off_flag_boxes, ['hub-fixture']);
  assert.ok(s.lanes.every((l) => l.off === true), 'a real stop was hidden');
  assert.deepEqual(s.ignored_flag_sightings, []);
});

test('A3: a box with registry role retired is not a fleet box', async (t) => {
  const f = await fresh([...FLEET, ['bw-fixture-r', 'retired']]);
  if (!f) { t.skip(SKIP); return; }
  await seen(f.env, 'all-off', 'bw-fixture-r');
  const s = await status(f.env);
  assert.deepEqual(s.all_off_flag_boxes, []);
  assert.deepEqual(s.ignored_flag_sightings, [{ name: 'all-off', box: 'bw-fixture-r' }]);
});

test('A4: a registry box with a NULL role is a fleet box', async (t) => {
  const f = await fresh([...FLEET, ['bw-fixture-n', null]]);
  if (!f) { t.skip(SKIP); return; }
  await seen(f.env, 'all-off', 'bw-fixture-n');
  const s = await status(f.env);
  assert.deepEqual(s.all_off_flag_boxes, ['bw-fixture-n']);
  assert.deepEqual(s.ignored_flag_sightings, []);
});

test('A5: box names match exactly, with no case folding', async (t) => {
  const f = await fresh(FLEET);
  if (!f) { t.skip(SKIP); return; }
  await seen(f.env, 'all-off', 'HUB-FIXTURE');
  const s = await status(f.env);
  assert.deepEqual(s.all_off_flag_boxes, []);
  assert.deepEqual(s.ignored_flag_sightings, [{ name: 'all-off', box: 'HUB-FIXTURE' }]);
});

test('A6: per-lane and per-box files obey the same filter', async (t) => {
  const f = await fresh(FLEET);
  if (!f) { t.skip(SKIP); return; }
  await seen(f.env, 'lane-off-disk-clean', 'bw-fixture-old', 'disk-clean');
  await seen(f.env, 'lane-off-disk-clean.box.bw-fixture-old', 'bw-fixture-old', 'disk-clean');
  let l = lane(await status(f.env), 'disk-clean');
  assert.equal(l.off, false, 'a per-lane file from an unregistered box stopped the lane');
  assert.ok(!(l.boxes || []).some((b) => b.box === 'bw-fixture-old' && b.off),
    'a per-box file from an unregistered box reads as off');

  await seen(f.env, 'lane-off-disk-clean', 'hub-fixture', 'disk-clean');
  await seen(f.env, 'lane-off-disk-clean.box.bw-fixture-a', 'bw-fixture-a', 'disk-clean');
  const s = await status(f.env);
  l = lane(s, 'disk-clean');
  assert.equal(l.off, true, 'a per-lane file from a registry box was hidden');
  assert.equal(l.boxes.find((b) => b.box === 'bw-fixture-a').off, true);
  assert.deepEqual(
    [...s.ignored_flag_sightings].sort((a, b) => a.name.localeCompare(b.name)),
    [{ name: 'lane-off-disk-clean', box: 'bw-fixture-old' },
      { name: 'lane-off-disk-clean.box.bw-fixture-old', box: 'bw-fixture-old' }]);
});

test('A7: an empty registry keeps every sighting (fail open)', async (t) => {
  const f = await fresh([]);
  if (!f) { t.skip(SKIP); return; }
  await seen(f.env, 'all-off', 'bw-fixture-old');
  const s = await status(f.env);
  assert.deepEqual(s.all_off_flag_boxes, ['bw-fixture-old']);
  assert.ok(s.lanes.every((l) => l.off === true));
  assert.deepEqual(s.ignored_flag_sightings, []);
});

test('A8: an unreadable registry keeps every sighting and still answers 200', async (t) => {
  const f = await fresh(FLEET);
  if (!f) { t.skip(SKIP); return; }
  await seen(f.env, 'all-off', 'bw-fixture-old');
  // The fixture drops the table to make the read throw; product code never does (D20).
  f.db.exec('DROP TABLE registry_boxes');
  const logs = [];
  const orig = console.log;
  console.log = (...a) => { logs.push(a.join(' ')); };
  let s;
  try { s = await status(f.env); } finally { console.log = orig; }
  assert.deepEqual(s.all_off_flag_boxes, ['bw-fixture-old']);
  assert.deepEqual(s.ignored_flag_sightings, []);
  assert.equal(logs.filter((l) => l.includes('lanes/status: registry_boxes')).length, 1,
    `want one registry log line, got ${JSON.stringify(logs)}`);
});

test('A9: an inactive sighting from a registry box is not used', async (t) => {
  const f = await fresh(FLEET);
  if (!f) { t.skip(SKIP); return; }
  await ok(f.env, 'POST', '/api/lanes/flag-seen', { name: 'all-off', box: 'hub-fixture', active: 0 });
  const s = await status(f.env);
  assert.deepEqual(s.all_off_flag_boxes, []);
  assert.deepEqual(s.ignored_flag_sightings, []);
});
