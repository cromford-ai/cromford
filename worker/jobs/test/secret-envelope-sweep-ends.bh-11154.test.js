// BH-11154: the secret envelope sweep gives an old event an end when the
// archive is not bound, never deletes a row a state reader uses (the newest
// event of an envelope, its `stored` event), and its answer says what is in
// the two tables. POST /api/secrets/envelope/sweep through the REAL
// worker.fetch on node:sqlite with the composed jobs schema and a mocked Date.
// Each case opens its own database.
//   K1 the four seed rows of the BH-11154 fragment, and not the two r1 rows
//   D1 unbound, real, row 1: the decision table (old non-newest non-stored
//      events and an old sweep row go; the newest, `stored` and 89 d stay);
//      events = rows gone; one sweep event with every field
//   A1 the r1 refute case: an AI account whose envelope events are stored
//      121 d and applied 120 d is still `active` and its status 200 `applied`
//      after a real sweep; with a consumed event between, that one goes
//   D2 unbound, real, row 0 / missing / abc / 2: nothing deleted
//   D3 a dry run deletes nothing and reports the tables
//   D4 empty tables: oldest_*_days null
//   D5 a bound archive: the archive path, the row is not used
//   D6 a failing DELETE: 503 and no sweep event
//   E1 EXPLAIN at 5,000 events: the guarded select and the table counts use
//      ix_secret_envelope_events_at / _env and no bare SCAN of the table
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb, d1 } from './lib/d1-sqlite.bh-1030.js';
import { plan, fullScans } from './lib/d1-volume.bh-6727.js';

const SECRET = 'tok-fixture-bh11154-main';
const MOD = await import('../src/routes/secret-envelope-apply.js').catch(() => ({}));
const NOW_MS = Date.parse('2026-11-30T08:00:00Z');
const DAY = 86400e3;
const iso = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, 'Z');
const CT = Buffer.from('fixture-ciphertext-bh11154').toString('base64');

async function fresh(t, hooks) {
  const o = await openDb(hooks);
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  t.mock.timers.enable({ apis: ['Date'], now: NOW_MS });
  return o;
}
async function sweep(DB, body, env = {}) {
  const res = await worker.fetch(new Request('https://jobs.test/api/secrets/envelope/sweep', {
    method: 'POST',
    headers: { 'content-type': 'application/json', authorization: `Bearer ${SECRET}` },
    body: JSON.stringify(body),
  }), { DB, HARNESS_SECRET: SECRET, ...env });
  const text = await res.text();
  let json = null; try { json = JSON.parse(text); } catch { json = null; }
  return { status: res.status, body: json, text };
}
const count = (db, tbl, where = '1=1') => db.prepare(`SELECT COUNT(*) AS n FROM ${tbl} WHERE ${where}`).get().n;
const setting = (db, key, value) => db.prepare(
  "INSERT INTO settings (key,value,note,actor,updated_at) VALUES (?,?,'fixture','fixture','2026-11-30T00:00:00Z') ON CONFLICT(key) DO UPDATE SET value=excluded.value"
).run(key, String(value));
const settingVal = (db, key) => db.prepare('SELECT value FROM settings WHERE key=?').get(key)?.value;
// ev(db, envId, event, ageDays) — one event row; insert in time order, so the
// newest event of an envelope has its MAX(id), as the routes write them.
function ev(db, envId, event, ageDays) {
  return db.prepare('INSERT INTO secret_envelope_events (envelope_id, scope, event, detail, at) VALUES (?,?,?,?,?)')
    .run(envId, envId ? 'ai-account:fixture' : null, event, null, iso(NOW_MS - ageDays * DAY)).lastInsertRowid;
}
function seedEnv(db, id, createdAt, expiresAt) {
  db.prepare('INSERT INTO secret_envelopes (id, scope, ciphertext, created_at, expires_at) VALUES (?,?,?,?,?)')
    .run(id, 'ai-account:fixture', CT, createdAt, expiresAt);
}
const sweepEvents = (db) => db.prepare("SELECT detail FROM secret_envelope_events WHERE event='sweep' ORDER BY id").all()
  .map((r) => JSON.parse(r.detail));
const has = (db, id) => count(db, 'secret_envelope_events', `id=${Number(id)}`) === 1;
// The decision table. Returns the row ids by name. 9 rows; 3 deletable.
//   old-A  stored 95 (keep: stored), consumed 94 (GO), applied 93 (keep: newest)
//   mix-B  stored 120 (keep: stored), consumed 100 (GO), applied 10 (keep: young, newest)
//   sweep  an old audit row, envelope_id NULL, 100 d (GO)
//   new-C  stored 89, consumed 89 (keep: young)
function seedTable(db) {
  const id = {};
  id.aStored = ev(db, 'old-A', 'stored', 95); id.aConsumed = ev(db, 'old-A', 'consumed', 94); id.aApplied = ev(db, 'old-A', 'applied', 93);
  id.bStored = ev(db, 'mix-B', 'stored', 120); id.bConsumed = ev(db, 'mix-B', 'consumed', 100);
  id.sweep = ev(db, null, 'sweep', 100);
  id.bApplied = ev(db, 'mix-B', 'applied', 10);
  id.cStored = ev(db, 'new-C', 'stored', 89); id.cConsumed = ev(db, 'new-C', 'consumed', 89);
  return id;
}

test('K1 the BH-11154 fragment seeds its four rows, and not the two r1 rows', async (t) => {
  const o = await fresh(t); if (!o) return;
  assert.equal(settingVal(o.db, 'secret_envelope_events_unarchived_delete'), '1');
  assert.equal(settingVal(o.db, 'builds_retention.unreadable_age_days'), '30');
  assert.equal(settingVal(o.db, 'builds_retention.growth_moved_min'), '10');
  assert.equal(settingVal(o.db, 'builds_retention.growth_span_days'), '4');
  assert.equal(settingVal(o.db, 'builds_retention.unswept_age_days'), undefined);
  assert.equal(settingVal(o.db, 'builds_retention.remote_json_settled_days'), undefined);
});

test('D1 unbound archive, a real run, the seeded row 1: only non-state old events go, with one sweep event', async (t) => {
  const o = await fresh(t); if (!o) return;
  const id = seedTable(o.db);
  seedEnv(o.db, 'live-fixture-1', iso(NOW_MS - 3 * DAY - 3600e3), iso(NOW_MS + 600e3));
  const r = await sweep(o.DB, { dry_run: false });
  assert.equal(r.status, 200, r.text);
  assert.equal(r.body.archive, 'not bound');
  assert.equal(r.body.unarchived_delete, true);
  for (const k of ['aConsumed', 'bConsumed', 'sweep']) assert.equal(has(o.db, id[k]), false, `${k} deleted`);
  for (const k of ['aStored', 'aApplied', 'bStored', 'bApplied', 'cStored', 'cConsumed']) assert.equal(has(o.db, id[k]), true, `${k} kept`);
  assert.equal(r.body.events, 3, 'events = the rows the DELETE removed');
  assert.equal(r.body.retention_days, 90);
  assert.equal(r.body.table_events, 6, 'the count after the deletes, before the sweep event');
  assert.equal(r.body.old_events_left, 3, 'old-A stored + applied, mix-B stored: kept with no end');
  assert.equal(r.body.oldest_event_days, 120);
  assert.equal(r.body.table_envelopes, 1);
  assert.equal(r.body.oldest_envelope_days, 3);
  assert.equal(r.body.more, false);
  const evs = sweepEvents(o.db);
  assert.equal(evs.length, 1, 'one audit row per run');
  for (const k of ['events', 'archive', 'unarchived_delete', 'retention_days', 'table_envelopes', 'table_events',
    'old_events_left', 'oldest_envelope_days', 'oldest_event_days']) {
    assert.deepEqual(evs[0][k], r.body[k], k);
  }
  // A second run finds nothing more to delete: the kept rows stay.
  const r2 = await sweep(o.DB, { dry_run: false });
  assert.equal(r2.body.events, 0);
  assert.equal(r2.body.old_events_left, 3);
});

test('A1 the r1 refute case: an applied AI account stays active after a real sweep', async (t) => {
  const o = await fresh(t); if (!o) return;
  const call = (method, path, body) => worker.fetch(new Request(`https://jobs.test${path}`, {
    method, headers: { 'content-type': 'application/json', authorization: `Bearer ${SECRET}` },
    ...(method === 'GET' ? {} : { body: JSON.stringify(body ?? {}) }),
  }), { DB: o.DB, HARNESS_SECRET: SECRET }).then(async (res) => ({ status: res.status, text: await res.text() }));
  const ids = {};
  for (const [label, withConsumed] of [['refute-a', false], ['refute-b', true]]) {
    const scope = `ai-account:openrouter:${label}:pool`;
    const e = await call('POST', '/api/secrets/envelope', { scope, ciphertext: Buffer.alloc(256, 7).toString('base64') });
    assert.equal(e.status, 200, e.text);
    const envId = JSON.parse(e.text).id;
    const a = await call('POST', '/api/ai-accounts', { vendor: 'openrouter', label, use_kind: 'pool', envelope_id: envId });
    assert.equal(a.status, 200, a.text);
    // The envelope row was read long ago; the stored event is the POST's own.
    o.db.prepare('DELETE FROM secret_envelopes WHERE id=?').run(envId);
    o.db.prepare("UPDATE secret_envelope_events SET at=? WHERE envelope_id=? AND event='stored'").run(iso(NOW_MS - 121 * DAY), envId);
    if (withConsumed) ids.consumed = ev(o.db, envId, 'consumed', 120.5);
    ev(o.db, envId, 'applied', 120);
    ids[label] = envId;
  }
  const state = async (label) => JSON.parse((await call('GET', '/api/ai-accounts')).text).accounts.find((x) => x.label === label).state;
  assert.equal(await state('refute-a'), 'active');
  const r = await sweep(o.DB, { dry_run: false });
  assert.equal(r.status, 200, r.text);
  assert.equal(r.body.events, 1, 'only the consumed event between stored and applied goes');
  assert.equal(has(o.db, ids.consumed), false);
  for (const label of ['refute-a', 'refute-b']) {
    assert.equal(await state(label), 'active', `${label} after the sweep`);
    const s = await call('GET', `/api/secrets/envelope/${ids[label]}/status`);
    assert.equal(s.status, 200, s.text);
    assert.equal(JSON.parse(s.text).state, 'applied');
    assert.equal(count(o.db, 'secret_envelope_events', `envelope_id='${ids[label]}' AND event='stored'`), 1, `${label} stored kept`);
  }
});

test('D2 unbound archive, a real run: row 0, a missing row, abc or 2 keeps every event', async (t) => {
  const first = await fresh(t); if (!first) return;
  for (const v of ['0', null, 'abc', '2']) {
    const o = v === '0' ? first : await openDb();
    if (v === null) o.db.prepare("DELETE FROM settings WHERE key='secret_envelope_events_unarchived_delete'").run();
    else setting(o.db, 'secret_envelope_events_unarchived_delete', v);
    seedTable(o.db);
    const r = await sweep(o.DB, { dry_run: false });
    assert.equal(r.status, 200, r.text);
    assert.equal(r.body.events, 0, String(v));
    assert.equal(r.body.unarchived_delete, false, String(v));
    assert.equal(r.body.archive, 'not bound');
    assert.equal(r.body.table_events, 9, String(v));
    assert.equal(r.body.old_events_left, 6, String(v));
    assert.equal(r.body.oldest_event_days, 120);
  }
});

test('D3 a dry run deletes nothing, counts what it would delete and reports the tables', async (t) => {
  const o = await fresh(t); if (!o) return;
  seedTable(o.db);
  const r = await sweep(o.DB, { dry_run: true });
  assert.equal(r.status, 200, r.text);
  assert.equal(r.body.archive, 'dry');
  assert.equal(r.body.events, 6, 'the dry path is unchanged: every event past retention');
  assert.equal(r.body.unarchived_delete, false);
  assert.equal(r.body.table_events, 9);
  assert.equal(r.body.old_events_left, 6);
  assert.equal(r.body.oldest_event_days, 120);
  assert.equal(r.body.table_envelopes, 0);
  assert.equal(r.body.oldest_envelope_days, null);
});

test('D4 empty tables: the counts are 0 and the oldest ages null', async (t) => {
  const o = await fresh(t); if (!o) return;
  const r = await sweep(o.DB, { dry_run: false });
  assert.equal(r.status, 200, r.text);
  assert.equal(r.body.events, 0);
  assert.equal(r.body.table_events, 0);
  assert.equal(r.body.old_events_left, 0);
  assert.equal(r.body.table_envelopes, 0);
  assert.equal(r.body.oldest_event_days, null);
  assert.equal(r.body.oldest_envelope_days, null);
  assert.equal(r.body.unarchived_delete, true, 'row 1: the delete path ran and found nothing');
});

test('D5 a bound archive: copied then deleted, the row is not used', async (t) => {
  const o = await fresh(t); if (!o) return;
  const { DatabaseSync } = await import('node:sqlite');
  const adb = new DatabaseSync(':memory:');
  setting(o.db, 'secret_envelope_events_unarchived_delete', '0');
  seedTable(o.db);
  const r = await sweep(o.DB, { dry_run: false }, { ARCHIVE: d1(adb) });
  assert.equal(r.status, 200, r.text);
  assert.equal(r.body.archive, 'ok');
  assert.equal(r.body.events, 6, 'the archive path is unchanged (A2)');
  assert.equal(r.body.unarchived_delete, false);
  assert.equal(adb.prepare('SELECT COUNT(*) AS n FROM secret_envelope_events').get().n, 6);
  assert.equal(r.body.table_events, 3);
  assert.equal(r.body.old_events_left, 0);
});

test('D6 a failing DELETE of events: 503 and no sweep event', async (t) => {
  const o = await fresh(t, {
    beforeRun(sql) { if (/^DELETE FROM secret_envelope_events/.test(sql)) throw new Error('fixture: D1_ERROR delete failed'); },
  }); if (!o) return;
  seedTable(o.db);
  const r = await sweep(o.DB, { dry_run: false });
  assert.equal(r.status, 503, r.text);
  assert.equal(count(o.db, 'secret_envelope_events', "event='sweep'"), 1, 'only the seeded old sweep row: no new one');
  assert.equal(count(o.db, 'secret_envelope_events'), 9);
});

test('E1 EXPLAIN at 5,000 events: the guarded select and the table counts use the indexes', async (t) => {
  const o = await fresh(t); if (!o) return;
  assert.equal(typeof MOD.TABLE_COUNTS_SQL, 'string');
  assert.equal(typeof MOD.EVENTS_OLD_UNARCHIVED_SQL, 'string');
  const iv = o.db.prepare('INSERT INTO secret_envelope_events (envelope_id, scope, event, detail, at) VALUES (?,?,?,?,?)');
  o.db.exec('BEGIN');
  for (let i = 0; i < 5000; i++) iv.run(`vol-fixture-${i % 1700}`, 'ai-account:v', ['stored', 'consumed', 'applied'][i % 3], null, iso(NOW_MS - (5000 - i) * 3600e3));
  o.db.exec('COMMIT');
  o.db.exec('ANALYZE');
  const cutoff = iso(NOW_MS - 90 * DAY);
  const counts = plan(o.db, MOD.TABLE_COUNTS_SQL, cutoff);
  assert.ok(counts.some((l) => l.includes('ix_secret_envelope_events_at')), counts.join(' | '));
  const sel = plan(o.db, MOD.EVENTS_OLD_UNARCHIVED_SQL, cutoff, 500);
  assert.ok(sel.some((l) => l.includes('ix_secret_envelope_events_at')), sel.join(' | '));
  assert.ok(sel.some((l) => l.includes('ix_secret_envelope_events_env')), sel.join(' | '));
  assert.deepEqual(fullScans([...counts, ...sel], ['secret_envelope_events']), [], [...counts, ...sel].join(' | '));
  assert.ok(!sel.some((l) => /CORRELATED/.test(l)), sel.join(' | '));
});
