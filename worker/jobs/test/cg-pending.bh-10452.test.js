// BH-10452 (BH-9555.2): the cg_pending_refusals counter, driven through the
// REAL worker.fetch against the composed jobs schema (node:sqlite D1 shim).
//
//   R1  POST then GET: the row comes back, count 1; a key-less row is stored
//       with key null; another project sees none of it
//   R2  400 on a bad project, a bad key, a non-string fp, a bad hours; no
//       bearer is a 401
//   R3  retention dry run counts a 31-day-old row and not a 1-day-old row
//   R4  the settings rows are seeded with their values; recent_max caps recent
//   R5  hours_max (720) and text_max (120) are settings rows; a bad row is the
//       code default, a huge one stops at the ceiling (TEXT_MAX_CEIL 1000)
//   E1  EXPLAIN QUERY PLAN on 50,000 rows over 25 projects: the count and the
//       recent read use idx_cg_pending_refusals_project_at, the retention ids
//       read idx_cg_pending_refusals_at; no bare SCAN of cg_pending_refusals
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';

const SECRET = 'tok-fixture-bh10452';
const ANCHOR = Date.now();  // determinism: ok the single anchor; every seeded time is an offset before it
const isoAgo = (s) => new Date(ANCHOR - s * 1000).toISOString().replace(/\.\d{3}Z$/, 'Z');
const DAY = 86400;
const call = (DB, path, { method = 'POST', body } = {}) => worker.fetch(new Request(`https://jobs.test${path}`, {
  method,
  headers: { authorization: `Bearer ${SECRET}`, 'content-type': 'application/json' },
  body: body === undefined ? undefined : JSON.stringify(body),
}), { DB, HARNESS_SECRET: SECRET }).then(async (res) => ({ status: res.status, body: await res.json().catch(() => null) }));
const post = (DB, body) => call(DB, '/api/cg-pending-refusals', { body });
const get = (DB, q) => call(DB, `/api/cg-pending-refusals?${q}`, { method: 'GET' });

test('BH-10452 cg pending refusals', async (t) => {
  const probe = await openDb();
  if (probe === null) { t.skip('node:sqlite unavailable in this runtime'); return; }

  await t.test('R1 POST then GET returns the row', async () => {
    const { DB } = await openDb();
    const a = await post(DB, { project: 'r1-proj', key: 'BH-12', gate: 'queue-pending', fp: 'triage:r1-proj:qab:hcd', box: 'box-r1' });
    assert.equal(a.status, 200);
    assert.equal(a.body.ok, true);
    assert.equal(typeof a.body.id, 'number');
    const g = await get(DB, 'project=r1-proj');
    assert.equal(g.status, 200);
    assert.equal(g.body.count, 1);
    assert.equal(g.body.recent.length, 1);
    assert.equal(g.body.recent[0].key, 'BH-12');
    assert.equal(g.body.recent[0].gate, 'queue-pending');
    assert.equal(g.body.recent[0].fp, 'triage:r1-proj:qab:hcd');
    assert.equal(g.body.recent[0].box, 'box-r1');
    const b = await post(DB, { project: 'r1-proj', gate: 'queue-pending' });
    assert.equal(b.status, 200);
    const g2 = await get(DB, 'project=r1-proj');
    assert.equal(g2.body.count, 2);
    assert.ok(g2.body.recent.some((r) => r.key === null));
    const other = await get(DB, 'project=r1-other');
    assert.equal(other.body.count, 0);
    assert.equal(other.body.recent.length, 0);
    // A long fp is cut to 120 characters.
    await post(DB, { project: 'r1-long', fp: 'x'.repeat(400) });
    assert.equal((await get(DB, 'project=r1-long')).body.recent[0].fp.length, 120);
  });

  await t.test('R2 bad input is a 400', async () => {
    const { DB } = await openDb();
    assert.deepEqual(await post(DB, { project: 'Bad Project' }), { status: 400, body: { error: 'project' } });
    assert.deepEqual(await post(DB, {}), { status: 400, body: { error: 'project' } });
    assert.deepEqual(await post(DB, { project: 'r2-proj', key: 'bh-12' }), { status: 400, body: { error: 'key' } });
    assert.deepEqual(await post(DB, { project: 'r2-proj', key: 'BH-12; DROP' }), { status: 400, body: { error: 'key' } });
    assert.deepEqual(await post(DB, { project: 'r2-proj', fp: 12 }), { status: 400, body: { error: 'fp' } });
    assert.equal((await get(DB, 'project=')).status, 400);
    assert.equal((await get(DB, 'project=r2-proj&hours=0')).status, 400);
    assert.equal((await get(DB, 'project=r2-proj&hours=abc')).status, 400);
    const anon = await worker.fetch(new Request('https://jobs.test/api/cg-pending-refusals?project=r2-proj'), { DB, HARNESS_SECRET: SECRET });
    assert.equal(anon.status, 401);
  });

  await t.test('R3 retention dry run counts the 31-day-old row only', async () => {
    const { DB, db } = await openDb();
    const s = db.prepare('INSERT INTO cg_pending_refusals (project, key, gate, fp, box, at) VALUES (?,?,?,?,?,?)');
    s.run('r3-proj', 'BH-1', 'queue-pending', 'f', 'b', isoAgo(31 * DAY));
    s.run('r3-proj', 'BH-1', 'queue-pending', 'f', 'b', isoAgo(1 * DAY));
    const r = await call(DB, '/api/retention/run', { body: { dry_run: true } });
    assert.equal(r.status, 200);
    const rule = r.body.rules.find((x) => x.rule === 'cg_pending_refusals.age');
    assert.ok(rule, `rule missing: ${JSON.stringify(r.body.rules.map((x) => x.rule))}`);
    assert.equal(rule.counted, 1);
    assert.equal(db.prepare('SELECT count(*) AS n FROM cg_pending_refusals').get().n, 2);
  });

  await t.test('R4 the settings rows are seeded; recent_max caps recent', async () => {
    const { DB, db } = await openDb();
    const v = (k) => (db.prepare('SELECT value FROM settings WHERE key=?').get(k) || {}).value;
    assert.equal(String(v('retention.cg_pending_refusals.days')), '30');
    assert.equal(String(v('lib.call-guard.call_guard_pending_fail')), '1');
    assert.equal(String(v('lib.call-guard.call_guard_pending_alert_s')), '3600');
    assert.equal(String(v('lib.call-guard.triage_cg_age_bucket_s')), '3600');
    assert.equal(String(v('lib.call-guard.cg_health_ttl_s')), '60');
    assert.equal(String(v('cg_pending_refusals.recent_max')), '50');
    db.prepare("UPDATE settings SET value='3' WHERE key='cg_pending_refusals.recent_max'").run();
    for (let i = 0; i < 5; i++) await post(DB, { project: 'r4-proj', key: `BH-${i + 1}` });
    const g = await get(DB, 'project=r4-proj');
    assert.equal(g.body.count, 5);
    assert.equal(g.body.recent.length, 3);
  });

  await t.test('R5 hours_max and text_max are settings rows, not literals', async () => {
    const { DB, db } = await openDb();
    const v = (k) => (db.prepare('SELECT value FROM settings WHERE key=?').get(k) || {}).value;
    assert.equal(String(v('cg_pending_refusals.hours_max')), '720');
    assert.equal(String(v('cg_pending_refusals.text_max')), '120');
    assert.equal((await get(DB, 'project=r5-proj&hours=720')).status, 200);
    assert.equal((await get(DB, 'project=r5-proj&hours=721')).status, 400);
    db.prepare("UPDATE settings SET value='48' WHERE key='cg_pending_refusals.hours_max'").run();
    db.prepare("UPDATE settings SET value='10' WHERE key='cg_pending_refusals.text_max'").run();
    // A fresh isolate cache: the rows are read on the next request.
    const { invalidateSettings } = await import('../src/lib/settings-cache.js');
    invalidateSettings({ DB });
    assert.equal((await get(DB, 'project=r5-proj&hours=48')).status, 200);
    assert.deepEqual(await get(DB, 'project=r5-proj&hours=49'), { status: 400, body: { error: 'hours' } });
    await post(DB, { project: 'r5-proj', fp: 'y'.repeat(50) });
    assert.equal((await get(DB, 'project=r5-proj')).body.recent[0].fp.length, 10);
    // A bad row falls back to the code default; a huge one stops at the ceiling.
    db.prepare("UPDATE settings SET value='abc' WHERE key='cg_pending_refusals.hours_max'").run();
    db.prepare("UPDATE settings SET value='999999' WHERE key='cg_pending_refusals.text_max'").run();
    invalidateSettings({ DB });
    assert.equal((await get(DB, 'project=r5-proj&hours=720')).status, 200);
    assert.equal((await get(DB, 'project=r5-proj&hours=721')).status, 400);
    await post(DB, { project: 'r5-ceil', fp: 'z'.repeat(5000) });
    assert.equal((await get(DB, 'project=r5-ceil')).body.recent[0].fp.length, 1000);
  });

  await t.test('E1 the hot reads use their indexes at seeded volume', async () => {
    const { db } = await openDb();
    db.exec('BEGIN');
    const s = db.prepare('INSERT INTO cg_pending_refusals (project, key, gate, fp, box, at) VALUES (?,?,?,?,?,?)');
    for (let i = 0; i < 50000; i++) s.run(`proj-${i % 25}`, `BH-${i % 400}`, 'queue-pending', 'fp', 'box-e1', isoAgo(i * 50));
    db.exec('COMMIT');
    db.exec('ANALYZE');
    const plan = (sql, ...b) => db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all(...b).map((x) => x.detail);
    const uses = (lines, idx) => assert.ok(lines.some((l) => l.includes(idx)), `${idx} not used: ${lines.join(' | ')}`);
    const noScan = (lines) => assert.deepEqual(lines.filter((l) => /^SCAN cg_pending_refusals/.test(l) && !/USING/.test(l)), [], lines.join(' | '));
    const { SQL } = await import('../src/routes/cg-pending-refusals.js');
    const { default: RULES } = await import('../src/routes/retention.d/bh-10452-cg-pending-refusals.js');
    for (const [q, idx, b] of [
      [SQL.count, 'idx_cg_pending_refusals_project_at', ['proj-1', isoAgo(DAY)]],
      [SQL.recent, 'idx_cg_pending_refusals_project_at', ['proj-1', isoAgo(DAY), 50]],
      [RULES[0].ids, 'idx_cg_pending_refusals_at', [isoAgo(30 * DAY), 500]],
    ]) { const l = plan(q, ...b); uses(l, idx); noScan(l); }
    noScan(plan(RULES[0].del, '[1]'));
  });
});
