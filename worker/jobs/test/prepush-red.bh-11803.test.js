// BH-11803: GET /api/prepush-red/count, the per-project count of heads a build
// pushed while its local pre-push gate was still red at the fix-round bound.
// Driven through the REAL worker.fetch on node:sqlite with the composed jobs
// schema (worker/jobs/schema.d/). The clock is frozen at Date.now() (whole
// seconds) when the file loads, and every seeded created_at is relative to it;
// no literal calendar date. No network.
// Each case opens its own DB and seeds its own rows.
//
//   W1  days missing, 0, x, -1, 1.5 -> 400; no bearer -> 401
//   W2  seeded events in the exact shape job_event posts (stage, verdict,
//       detail): 2 projects counted with their last_at; an event of another
//       stage and an event older than the window are not counted
//   W3  an empty window -> projects: []
//   W4  EXPLAIN QUERY PLAN on 20,000 seeded stage_events: the shipped
//       statement uses idx_events_stage_created, and no SCAN of stage_events
//       or jobs
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { plan, fullScans } from './lib/d1-volume.bh-6727.js';
import { PREPUSH_RED_COUNT_SQL } from '../src/routes/prepush-red.js';

const SECRET = 'tok-fixture-bh11803';
const NOW_MS = Math.floor(Date.now() / 1000) * 1000;  // determinism: ok the single anchor; every created_at is ago(h) off it and t.mock.timers pins Date to it
const iso = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, 'Z');
const ago = (h) => iso(NOW_MS - h * 3600e3);

async function open(t) {
  t.mock.timers.enable({ apis: ['Date'], now: NOW_MS });
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  return o;
}

async function get(DB, path, { bearer = true } = {}) {
  const headers = bearer ? { authorization: `Bearer ${SECRET}` } : {};
  const res = await worker.fetch(new Request(`https://jobs.test${path}`, { method: 'GET', headers }), { DB, HARNESS_SECRET: SECRET });
  return { status: res.status, body: await res.json().catch(() => null) };
}

function job(db, id, project) {
  db.prepare(`INSERT INTO jobs (id, project, ticket_id, kind, box, stage, status, created_at, updated_at)
              VALUES (?, ?, ?, 'build', 'box-1', 'pr', 'running', ?, ?)`)
    .run(id, project, `T-${id}`, ago(400), ago(400));
}
function ev(db, jobId, stage, verdict, createdAt, detail = null) {
  db.prepare(`INSERT INTO stage_events (job_id, stage, verdict, actor, detail, created_at)
              VALUES (?, ?, ?, 'box-1', ?, ?)`).run(jobId, stage, verdict, detail, createdAt);
}

test('W1: a bad days is 400, never clamped; no bearer is 401', async (t) => {
  const o = await open(t); if (!o) return;
  for (const q of ['', '?days=', '?days=0', '?days=x', '?days=-1', '?days=1.5', '?days=07']) {
    const r = await get(o.DB, `/api/prepush-red/count${q}`);
    assert.equal(r.status, 400, `${q}: ${JSON.stringify(r.body)}`);
    assert.match(r.body.error, /days/);
  }
  // A window older than the clock can express is refused, not a 500.
  const huge = await get(o.DB, '/api/prepush-red/count?days=999999999999');
  assert.equal(huge.status, 400, JSON.stringify(huge.body));
  const anon = await get(o.DB, '/api/prepush-red/count?days=7', { bearer: false });
  assert.equal(anon.status, 401);
});

test('W2: counts per project in the window; other stages and old events are not counted', async (t) => {
  const o = await open(t); if (!o) return;
  const { db } = o;
  job(db, 'j1', 'cromford'); job(db, 'j2', 'cromford'); job(db, 'j3', 'project-3');
  job(db, 'j4', 'project-1');
  ev(db, 'j1', 'prepush-red', 'PREPUSH_RED_PUSHED', ago(10), 'head=abcdef012345 rounds=1 red=rules-pack');
  ev(db, 'j2', 'prepush-red', 'PREPUSH_RED_PUSHED', ago(30), 'head=0123456789ab rounds=1 red=fast-lints');
  ev(db, 'j3', 'prepush-red', 'PREPUSH_RED_PUSHED', ago(50), 'head=fedcba987654 rounds=2 red=fast-lints');
  // negatives
  ev(db, 'j1', 'review', 'APPROVE', ago(5));                              // another stage
  ev(db, 'j4', 'prepush', 'PREPUSH_RED_PUSHED', ago(5));                  // a stage name that is a prefix
  ev(db, 'j3', 'prepush-red', 'PREPUSH_RED_PUSHED', ago(8 * 24));         // 8 days old
  ev(db, 'j4', 'prepush-red', 'PREPUSH_RED_PUSHED', iso(NOW_MS - 7 * 86400e3 - 1000)); // 1 s before since

  const r = await get(o.DB, '/api/prepush-red/count?days=7');
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.days, 7);
  assert.equal(r.body.since, iso(NOW_MS - 7 * 86400e3));
  assert.deepEqual(r.body.projects, [
    { project: 'cromford', count: 2, last_at: ago(10) },
    { project: 'project-3', count: 1, last_at: ago(50) },
  ]);

  // A wider window takes the 8-day-old event and the edge event in.
  const r30 = await get(o.DB, '/api/prepush-red/count?days=30');
  assert.equal(r30.status, 200);
  assert.deepEqual(r30.body.projects.map((p) => [p.project, p.count]),
    [['cromford', 2], ['project-1', 1], ['project-3', 2]]);
});

test('W3: an empty window is projects: []', async (t) => {
  const o = await open(t); if (!o) return;
  job(o.db, 'j1', 'cromford');
  ev(o.db, 'j1', 'prepush-red', 'PREPUSH_RED_PUSHED', ago(100));
  const r = await get(o.DB, '/api/prepush-red/count?days=1');
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.deepEqual(r.body.projects, []);
});

test('W4: on 20,000 stage_events the count uses idx_events_stage_created, no SCAN', async (t) => {
  const o = await open(t); if (!o) return;
  const { db } = o;
  const STAGES = ['plan', 'execute', 'review', 'pr', 'preplan', 'review-saving', 'prepush-red', 'fix'];
  db.exec('BEGIN');
  const ij = db.prepare(`INSERT INTO jobs (id, project, ticket_id, kind, box, stage, status, created_at, updated_at)
                         VALUES (?, ?, ?, 'build', 'box-1', 'pr', 'done', ?, ?)`);
  for (let i = 0; i < 2000; i++) ij.run(`j${i}`, `proj-${i % 12}`, `T-${i}`, ago(500), ago(500));
  const ie = db.prepare(`INSERT INTO stage_events (job_id, stage, verdict, actor, detail, created_at)
                         VALUES (?, ?, 'X', 'box-1', NULL, ?)`);
  for (let i = 0; i < 20000; i++) ie.run(`j${i % 2000}`, STAGES[i % 8], ago(i % (60 * 24)));
  db.exec('COMMIT');
  db.exec('ANALYZE');

  const lines = plan(db, PREPUSH_RED_COUNT_SQL, iso(NOW_MS - 7 * 86400e3));
  assert.ok(lines.some((l) => /idx_events_stage_created/.test(l)), lines.join('\n'));
  assert.deepEqual(fullScans(lines, ['stage_events', 'e', 'jobs', 'j']), [], lines.join('\n'));

  // And the route answers over that volume with the right total.
  const r = await get(o.DB, '/api/prepush-red/count?days=7');
  assert.equal(r.status, 200, JSON.stringify(r.body));
  const total = r.body.projects.reduce((s, p) => s + p.count, 0);
  const want = db.prepare(`SELECT COUNT(*) AS n FROM stage_events WHERE stage='prepush-red' AND created_at >= ?`)
    .get(iso(NOW_MS - 7 * 86400e3)).n;
  assert.equal(total, want);
  assert.ok(total > 0);
});
