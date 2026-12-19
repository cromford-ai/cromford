// BH-8961: the checks store behind the MCP run_check / check_result tools.
// POST /api/checks, GET /api/checks/:id, POST /api/checks/claim and the
// claimer-bound heartbeat, requeue and result routes. Driven through the REAL
// worker.fetch on node:sqlite with the composed jobs schema
// (worker/jobs/schema.d/). The clock is the worker's, so an expired lease is
// written as 2000-01-01.
//   K1 seeds          W1 create       W2 dedup        W3 another ref, project, byte
//   W4 another cpus   W5 claim        W6 project isolation, CAS
//   W7 lost sweep     W8 claimer-bound heartbeat, requeue, result
//   W9 the 400 matrix W10 GET shape   N1 statement counts
import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';

const SECRET = 'tok-fixture-bh8961';
const PAST = '2000-01-01T00:00:00Z';
const SQL = await import('../src/routes/checks.js').catch(() => ({}));

async function fresh(t) {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  for (const p of ['fixture-os', 'project-3', 'project-3-os']) {
    o.db.prepare(`INSERT OR IGNORE INTO projects (project, repo, cron_offset, created_at, updated_at)
                  VALUES (?, ?, 0, '2026-11-02T00:00:00Z', '2026-11-02T00:00:00Z')`).run(p, `fixture/${p}`);
  }
  return o;
}
// A D1 wrapper that counts round trips (one per first/all/run or batch) and
// statements (one per prepared statement executed).
function counting(DB) {
  const c = { trips: 0, stmts: 0 };
  return {
    c,
    DB: {
      prepare(sql) {
        const s = DB.prepare(sql);
        const wrap = {
          _inner: s, _isRead: s._isRead,
          bind(...v) { s.bind(...v); return wrap; },
          first(...a) { c.trips++; c.stmts++; return s.first(...a); },
          all() { c.trips++; c.stmts++; return s.all(); },
          run() { c.trips++; c.stmts++; return s.run(); },
        };
        return wrap;
      },
      batch(stmts) { c.trips++; c.stmts += stmts.length; return DB.batch(stmts.map((x) => x._inner)); },
    },
  };
}
function call(DB, path, body, { method = 'POST', bearer = true } = {}) {
  return worker.fetch(new Request(`https://jobs.test${path}`, {
    method,
    headers: { ...(bearer ? { authorization: `Bearer ${SECRET}` } : {}), 'content-type': 'application/json' },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  }), { DB, HARNESS_SECRET: SECRET }).then(async (res) => ({ status: res.status, body: await res.json().catch(() => null) }));
}
const setting = (db, key, value) => db.prepare(
  "INSERT INTO settings (key,value,note,actor,updated_at) VALUES (?,?,'fixture','fixture','2026-11-02T00:00:00Z') ON CONFLICT(key) DO UPDATE SET value=excluded.value"
).run(key, String(value));
const enqueue = (DB, over = {}) => call(DB, '/api/checks', { project: 'fixture-os', ref: 'main', command: 'exit 3', actor: 'console:fixture', ...over });
const claim = (DB, claimer = 'fixture-box.1', projects = ['fixture-os'], box = claimer.split('.')[0]) =>
  call(DB, '/api/checks/claim', { claimer, box, projects });
const result = (DB, id, over = {}) => call(DB, `/api/checks/${id}/result`, {
  claimer: 'fixture-box.1', status: 'failed', rc: 3, sha: 'a'.repeat(40), log_tail: 'line one\nline two', artifact: 'check_log', ...over,
});
const beat = (DB, id, claimer = 'fixture-box.1') => call(DB, `/api/checks/${id}/heartbeat`, { claimer });
const requeue = (DB, id, claimer = 'fixture-box.1', detail = 'refused: fixture rule') => call(DB, `/api/checks/${id}/requeue`, { claimer, detail });
const get = (DB, id) => call(DB, `/api/checks/${id}`, undefined, { method: 'GET' });
const rowOf = (db, id) => db.prepare('SELECT * FROM checks WHERE id=?').get(id);
const count = (db) => db.prepare('SELECT COUNT(*) AS n FROM checks').get().n;

test('K1 the schema seeds the knob rows and the four checks indexes', async (t) => {
  const o = await fresh(t); if (!o) return;
  const { db } = o;
  const val = (k) => db.prepare('SELECT value FROM settings WHERE key=?').get(k)?.value;
  assert.equal(val('checks.lease_s'), '300');
  assert.equal(val('checks.max_attempts'), '2');
  assert.equal(val('checks.cpus_default'), '4');
  assert.equal(val('checks.cpus_max'), '8');
  assert.equal(val('checks.timeout_default_s'), '1500');
  assert.equal(val('checks.timeout_min_s'), '60');
  assert.equal(val('checks.timeout_max_s'), '3600');
  assert.equal(val('checks.log_tail_lines'), '80');
  assert.equal(val('checks.log_tail_max_bytes'), '16000');
  assert.equal(val('retention.checks.days'), '30');
  const ix = db.prepare("SELECT name, \"unique\" AS u FROM pragma_index_list('checks')").all();
  const names = ix.map((r) => r.name).filter((n) => !n.startsWith('sqlite_')).sort();
  assert.deepEqual(names, ['ix_checks_claim', 'ix_checks_created', 'ix_checks_lease', 'ux_checks_key']);
  assert.equal(ix.find((r) => r.name === 'ux_checks_key').u, 1);
});

test('W1 POST answers 201 {check_id, status:queued, deduped:false} and stores the defaults', async (t) => {
  const o = await fresh(t); if (!o) return;
  const { db, DB } = o;
  const a = await enqueue(DB);
  assert.equal(a.status, 201, JSON.stringify(a.body));
  assert.equal(a.body.status, 'queued');
  assert.equal(a.body.deduped, false);
  assert.ok(Number.isInteger(a.body.check_id) && a.body.check_id > 0);
  const r = rowOf(db, a.body.check_id);
  assert.equal(r.cpus, 4); assert.equal(r.timeout_s, 1500);
  assert.equal(r.requested_by, 'console:fixture');
  assert.equal(r.cmd_sha, createHash('sha256').update('exit 3').digest('hex'));
  // The defaults are rows.
  setting(db, 'checks.cpus_default', 2);
  setting(db, 'checks.timeout_default_s', 900);
  const d = await enqueue(DB, { ref: 'w1-rows' });
  assert.equal(rowOf(db, d.body.check_id).cpus, 2);
  assert.equal(rowOf(db, d.body.check_id).timeout_s, 900);
});

test('W2 the same body again is 200 with the same id and deduped:true; one row', async (t) => {
  const o = await fresh(t); if (!o) return;
  const { db, DB } = o;
  const a = await enqueue(DB);
  const b = await enqueue(DB);
  assert.equal(b.status, 200); assert.equal(b.body.check_id, a.body.check_id); assert.equal(b.body.deduped, true);
  assert.equal(count(db), 1);
  // A resend after the run returns the finished status, not a new run.
  await claim(DB);
  await result(DB, a.body.check_id);
  const c = await enqueue(DB);
  assert.equal(c.status, 200); assert.equal(c.body.check_id, a.body.check_id); assert.equal(c.body.status, 'failed');
  assert.equal(count(db), 1);
});

test('W3 another ref, another project or one more byte of command is a new id', async (t) => {
  const o = await fresh(t); if (!o) return;
  const { db, DB } = o;
  const ids = new Set([(await enqueue(DB)).body.check_id]);
  for (const over of [{ ref: 'other' }, { project: 'project-3' }, { command: 'exit 3 ' }]) {
    const r = await enqueue(DB, over);
    assert.equal(r.status, 201, JSON.stringify(over));
    ids.add(r.body.check_id);
  }
  assert.equal(ids.size, 4);
  assert.equal(count(db), 4);
});

test('W4 another cpus or timeout_s is the same id; the first values stay', async (t) => {
  const o = await fresh(t); if (!o) return;
  const { db, DB } = o;
  const a = await enqueue(DB);
  const b = await enqueue(DB, { cpus: 8, timeout_s: 3600 });
  assert.equal(b.status, 200); assert.equal(b.body.check_id, a.body.check_id);
  assert.equal(rowOf(db, a.body.check_id).cpus, 4);
  assert.equal(rowOf(db, a.body.check_id).timeout_s, 1500);
});

test('W5 claim returns the oldest queued check, running, with claimer, box and lease_until', async (t) => {
  const o = await fresh(t); if (!o) return;
  const { db, DB } = o;
  let r = await claim(DB);
  assert.equal(r.status, 200); assert.equal(r.body.check, null, 'nothing queued: null');
  const first = (await enqueue(DB, { ref: 'first' })).body.check_id;
  const second = (await enqueue(DB, { ref: 'second' })).body.check_id;
  r = await claim(DB);
  assert.equal(r.body.check.id, first);
  assert.equal(r.body.check.ref, 'first');
  assert.equal(r.body.check.command, 'exit 3');
  assert.equal(r.body.check.cpus, 4); assert.equal(r.body.check.timeout_s, 1500);
  assert.equal(r.body.limits.log_tail_lines, 80); assert.equal(r.body.limits.log_tail_max_bytes, 16000);
  const row = rowOf(db, first);
  assert.equal(row.status, 'running'); assert.equal(row.claimed_by, 'fixture-box.1'); assert.equal(row.box, 'fixture-box');
  assert.equal((Date.parse(row.lease_until) - Date.parse(row.started_at)) / 1000, 300, 'lease_until = t + checks.lease_s');
  assert.equal(rowOf(db, second).status, 'queued');
  setting(db, 'checks.lease_s', 120);
  r = await claim(DB, 'fixture-box.2');
  const row2 = rowOf(db, second);
  assert.equal(r.body.check.id, second);
  assert.equal((Date.parse(row2.lease_until) - Date.parse(row2.started_at)) / 1000, 120, 'the lease is a row');
  // A running check with a live lease is not claimable again.
  assert.equal((await claim(DB, 'fixture-box.3')).body.check, null);
});

test('W6 a box never gets a check of a project it did not list; two claims give one winner', async (t) => {
  const o = await fresh(t); if (!o) return;
  const { db, DB } = o;
  const project_3Os = (await enqueue(DB, { project: 'project-3-os' })).body.check_id;
  // `project-3` is a prefix of `project-3-os`, not the same project.
  assert.equal((await claim(DB, 'box-project-3.1', ['project-3'])).body.check, null);
  assert.equal((await claim(DB)).body.check, null);
  assert.equal(rowOf(db, project_3Os).status, 'queued');
  const id = (await enqueue(DB)).body.check_id;
  const [a, b] = await Promise.all([claim(DB, 'box-a.1'), claim(DB, 'box-b.1')]);
  assert.equal([a, b].filter((x) => x.body.check).length, 1);
  assert.ok(SQL.CLAIM_SQL, 'the route exports CLAIM_SQL');
  // The CAS: binding the claim statement after the row moved changes nothing.
  const again = db.prepare(SQL.CLAIM_SQL).all('box-c.1', 'box-c', '2026-11-02T00:00:00Z', 300, JSON.stringify(['fixture-os']));
  assert.equal(again.length, 0);
  assert.equal(rowOf(db, id).status, 'running');
  for (const body of [{ claimer: '', box: 'b', projects: ['project-3'] }, { claimer: 'c', box: '', projects: ['project-3'] },
    { claimer: 'c', box: 'b', projects: [] }, { claimer: 'c', box: 'b', projects: 'project-3' },
    { claimer: 'c', box: 'b', projects: ['a b'] }, { claimer: 'c', box: 'b', projects: Array.from({ length: 51 }, (_, i) => `p${i}`) }]) {
    assert.equal((await call(DB, '/api/checks/claim', body)).status, 400, JSON.stringify(body));
  }
});

test('W7 an expired running check is re-queued with attempts 1, then failed with detail lost at max', async (t) => {
  const o = await fresh(t); if (!o) return;
  const { db, DB } = o;
  const id = (await enqueue(DB)).body.check_id;
  await claim(DB, 'dead-box.1');
  db.prepare('UPDATE checks SET lease_until=? WHERE id=?').run(PAST, id);
  // The next claim sweeps it back to queued (attempts 1) and takes it again.
  let r = await claim(DB, 'live-box.1');
  assert.equal(r.body.check.id, id);
  let row = rowOf(db, id);
  assert.equal(row.claimed_by, 'live-box.1'); assert.equal(row.attempts, 1); assert.equal(row.status, 'running');
  // A sweep alone (a claim for another project) leaves the detail readable.
  db.prepare('UPDATE checks SET lease_until=? WHERE id=?').run(PAST, id);
  setting(db, 'checks.max_attempts', 3);
  r = await claim(DB, 'other.1', ['project-3']);
  assert.equal(r.body.check, null);
  row = rowOf(db, id);
  assert.equal(row.status, 'queued'); assert.equal(row.attempts, 2);
  assert.match(row.detail, /^lost: lease expired on live-box/);
  assert.equal(row.claimed_by, null); assert.equal(row.lease_until, null);
  // At attempts + 1 = max the sweep fails it, rc NULL.
  await claim(DB, 'third-box.1');
  db.prepare('UPDATE checks SET lease_until=? WHERE id=?').run(PAST, id);
  r = await claim(DB, 'fourth-box.1');
  assert.equal(r.body.check, null);
  row = rowOf(db, id);
  assert.equal(row.status, 'failed'); assert.equal(row.rc, null); assert.equal(row.attempts, 3);
  assert.match(row.detail, /^lost/);
  assert.ok(row.finished_at);
  // The old claimer's late result is refused.
  assert.equal((await result(DB, id, { claimer: 'third-box.1' })).status, 409);
  // The code fallback of checks.max_attempts is 2: requeue once, fail at 2.
  db.prepare("DELETE FROM settings WHERE key='checks.max_attempts'").run();
  const id2 = (await enqueue(DB, { ref: 'fallback' })).body.check_id;
  await claim(DB, 'a.1');
  db.prepare('UPDATE checks SET lease_until=? WHERE id=?').run(PAST, id2);
  await claim(DB, 'b.1');
  assert.equal(rowOf(db, id2).attempts, 1); assert.equal(rowOf(db, id2).status, 'running');
  db.prepare('UPDATE checks SET lease_until=? WHERE id=?').run(PAST, id2);
  await claim(DB, 'c.1');
  assert.equal(rowOf(db, id2).status, 'failed'); assert.equal(rowOf(db, id2).attempts, 2);
});

test('W8 heartbeat, requeue and result are bound to the claimer', async (t) => {
  const o = await fresh(t); if (!o) return;
  const { db, DB } = o;
  const id = (await enqueue(DB)).body.check_id;
  // Before any claim: 409 everywhere.
  assert.equal((await beat(DB, id)).status, 409);
  assert.equal((await requeue(DB, id)).status, 409);
  let r = await result(DB, id);
  assert.equal(r.status, 409); assert.equal(r.body.error, 'not_claimed_by_you');
  await claim(DB);
  db.prepare("UPDATE checks SET lease_until='2024-01-01T00:00:00Z' WHERE id=?").run(id);
  // Another claimer: 409, nothing changed.
  r = await beat(DB, id, 'other-box.1');
  assert.equal(r.status, 409); assert.equal(r.body.error, 'lost');
  assert.equal((await requeue(DB, id, 'other-box.1')).status, 409);
  r = await result(DB, id, { claimer: 'other-box.1', status: 'ok', rc: 0 });
  assert.equal(r.status, 409); assert.equal(rowOf(db, id).status, 'running');
  assert.equal(rowOf(db, id).lease_until, '2024-01-01T00:00:00Z');
  // The claimer's heartbeat extends the lease.
  r = await beat(DB, id);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.ok(rowOf(db, id).lease_until > '2024-01-01T00:00:00Z');
  assert.equal(r.body.lease_until, rowOf(db, id).lease_until);
  // Bad result fields: 400.
  for (const over of [{ status: 'queued' }, { status: 'running' }, { rc: 'x' }, { rc: 1.5 }, { sha: 'zz' },
    { detail: 'd'.repeat(501) }, { artifact: 'a b' }]) {
    assert.equal((await result(DB, id, over)).status, 400, JSON.stringify(over));
  }
  // The claimer's result: stored, the tail capped at 80 lines on the server.
  const tail = Array.from({ length: 100 }, (_, i) => `line ${i}`).join('\n');
  r = await result(DB, id, { log_tail: tail });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  const row = rowOf(db, id);
  assert.equal(row.status, 'failed'); assert.equal(row.rc, 3); assert.equal(row.sha, 'a'.repeat(40));
  assert.equal(row.artifact, 'check_log'); assert.ok(row.finished_at); assert.equal(row.lease_until, null);
  const lines = row.log_tail.split('\n');
  assert.equal(lines.length, 80); assert.equal(lines[0], 'line 20'); assert.equal(lines[79], 'line 99');
  // A second post: 409, nothing changed. A beat after the result: 409 lost.
  r = await result(DB, id, { status: 'ok', rc: 0 });
  assert.equal(r.status, 409); assert.equal(r.body.error, 'not_claimed_by_you'); assert.equal(rowOf(db, id).status, 'failed');
  assert.equal((await beat(DB, id)).status, 409);
  assert.equal((await result(DB, 999999)).status, 404);
  // Requeue by the claimer: queued with the detail, claim fields cleared.
  const id2 = (await enqueue(DB, { ref: 'w8-requeue' })).body.check_id;
  await claim(DB);
  r = await requeue(DB, id2);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  const q = rowOf(db, id2);
  assert.equal(q.status, 'queued'); assert.equal(q.detail, 'refused: fixture rule');
  assert.equal(q.claimed_by, null); assert.equal(q.box, null); assert.equal(q.started_at, null); assert.equal(q.attempts, 0);
  assert.equal((await get(DB, id2)).body.detail, 'refused: fixture rule');
  // The byte cap holds on one long line, from a row, never a split character.
  setting(db, 'checks.log_tail_max_bytes', 100);
  await claim(DB);
  r = await result(DB, id2, { log_tail: `${'é'.repeat(300)}END`, status: 'ok', rc: 0 });
  assert.equal(r.status, 200);
  const t2 = rowOf(db, id2).log_tail;
  assert.ok(Buffer.byteLength(t2, 'utf8') <= 100); assert.ok(t2.endsWith('END')); assert.ok(!t2.includes('�'));
});

test('W9 POST refuses each bad field with a 400 and writes nothing', async (t) => {
  const o = await fresh(t); if (!o) return;
  const { db, DB } = o;
  const cases = [
    ['no project', { project: '' }, /project/],
    ['project with a space', { project: 'a b' }, /project/],
    ['unknown project', { project: 'nobody-os' }, /unknown_project/],
    ['ref option injection', { ref: '--upload-pack=x' }, /ref/],
    ['ref -x', { ref: '-x' }, /ref/],
    ['ref a..b', { ref: 'a..b' }, /ref/],
    ['ref a b', { ref: 'a b' }, /ref/],
    ['ref empty', { ref: '' }, /ref/],
    ['ref 201 chars', { ref: 'a'.repeat(201) }, /ref/],
    ['ref with $()', { ref: '$(touch x)' }, /ref/],
    ['command with a newline', { command: 'echo a\necho b' }, /command/],
    ['command with a CR', { command: 'echo a\recho b' }, /command/],
    ['command empty', { command: '' }, /command/],
    ['command blank', { command: '   ' }, /command/],
    ['command 2001 chars', { command: 'x'.repeat(2001) }, /command/],
    ['cpus 0', { cpus: 0 }, /cpus/],
    ['cpus 9', { cpus: 9 }, /cpus/],
    ['cpus 2.5', { cpus: 2.5 }, /cpus/],
    ['cpus "4"', { cpus: '4' }, /cpus/],
    ['timeout_s 59', { timeout_s: 59 }, /timeout_s/],
    ['timeout_s 3601', { timeout_s: 3601 }, /timeout_s/],
    ['timeout_s true', { timeout_s: true }, /timeout_s/],
  ];
  for (const [name, over, re] of cases) {
    const r = await enqueue(DB, over);
    assert.equal(r.status, 400, `${name}: ${JSON.stringify(r.body)}`);
    assert.match(r.body.error, re, name);
  }
  assert.equal(count(db), 0, 'no row written');
  // The edges pass: 200-char ref, 2000-char command, cpus 1 and 8, timeout_s 60 and 3600.
  for (const over of [{ ref: 'a'.repeat(200) }, { command: 'x'.repeat(2000) }, { ref: 'c1', cpus: 1, timeout_s: 60 },
    { ref: 'c8', cpus: 8, timeout_s: 3600 }]) {
    assert.equal((await enqueue(DB, over)).status, 201, JSON.stringify(over).slice(0, 80));
  }
  const nob = await call(DB, '/api/checks', { project: 'fixture-os', ref: 'main', command: 'true' }, { bearer: false });
  assert.equal(nob.status, 401, 'the route is bearer-gated');
  // The bounds are rows.
  setting(db, 'checks.cpus_max', 2);
  assert.equal((await enqueue(DB, { ref: 'cap', cpus: 3 })).status, 400);
  setting(db, 'checks.timeout_min_s', 1);
  assert.equal((await enqueue(DB, { ref: 'min', timeout_s: 2 })).status, 201);
});

test('W10 GET returns every contract field; queued says waiting for a free box; unknown is 404', async (t) => {
  const o = await fresh(t); if (!o) return;
  const { DB } = o;
  const id = (await enqueue(DB)).body.check_id;
  let g = await get(DB, id);
  assert.equal(g.status, 200);
  for (const k of ['check_id', 'status', 'rc', 'started_at', 'finished_at', 'box', 'log_tail', 'artifact', 'sha', 'detail', 'attempts']) {
    assert.ok(k in g.body, `field ${k}`);
  }
  assert.equal(g.body.check_id, id); assert.equal(g.body.status, 'queued');
  assert.equal(g.body.rc, null); assert.equal(g.body.box, null); assert.equal(g.body.artifact, null);
  assert.equal(g.body.detail, 'waiting for a free box');
  await claim(DB);
  g = await get(DB, id);
  assert.equal(g.body.status, 'running'); assert.equal(g.body.box, 'fixture-box'); assert.ok(g.body.started_at);
  assert.equal(g.body.detail, null);
  await result(DB, id, { status: 'failed', rc: 3, log_tail: 'boom' });
  g = await get(DB, id);
  assert.equal(g.body.status, 'failed'); assert.equal(g.body.rc, 3); assert.equal(g.body.log_tail, 'boom');
  assert.ok(g.body.finished_at); assert.equal(g.body.sha, 'a'.repeat(40));
  assert.deepEqual(g.body.artifact, { project: 'fixture-os', build_id: `CHECK-${id}`, name: 'check_log' });
  assert.equal((await get(DB, 424242)).status, 404);
  assert.equal((await get(DB, 424242)).body.error, 'no_such_check');
});

test('N1 statement counts: POST <= 4, GET 1, claim <= 3 round trips, beat 1, result <= 2', async (t) => {
  const o = await fresh(t); if (!o) return;
  const { c, DB } = counting(o.DB);
  await enqueue(DB);
  assert.ok(c.stmts <= 4, `POST statements ${c.stmts}`);
  c.stmts = 0; c.trips = 0;
  await get(DB, 1);
  assert.equal(c.stmts, 1, 'GET statements');
  c.stmts = 0; c.trips = 0;
  await claim(DB);
  assert.ok(c.trips <= 3, `claim round trips ${c.trips}`);
  c.stmts = 0; c.trips = 0;
  await beat(DB, 1);
  assert.ok(c.trips <= 2, `heartbeat round trips ${c.trips}`);
  c.stmts = 0; c.trips = 0;
  await result(DB, 1);
  assert.ok(c.trips <= 2, `result round trips ${c.trips}`);
});
