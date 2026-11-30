// BH-10089: the box list read (GET /api/fix-rounds?box=<b>&status=queued) that
// bin/lib/fix-round-wait.sh frw_check sends on a held-back claim pass uses the
// fix_round_jobs_box(box, status) index at seeded volume.
//
// 20,000 fix_round_jobs rows over 10 boxes and 4 statuses. The REAL route runs
// through capturingD1, so the statement EXPLAINed is the one the worker sent,
// with its binds. No ANALYZE is run: D1 has no statistics either.
//
//   B1  the answer for box=b1&status=queued equals a filter of the seeded rows
//       (ids, order by id, truncated) — the read is the real one
//   B2  its plan SEARCHes fix_round_jobs USING INDEX fix_round_jobs_box: no
//       full SCAN of fix_round_jobs
//   B3  a list with no box keeps its answer shape (project filter, truncated)
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { capturingD1, plan } from './lib/d1-volume.bh-6727.js';

const SECRET = 'test-secret';
const N = 20000;
const BOXES = Array.from({ length: 10 }, (_, i) => `b${i}`);
const STATUSES = ['queued', 'claimed', 'done', 'adopted'];
const PROJECTS = ['alpha', 'bravo', 'charlie', 'delta', 'echo'];

test('BH-10089 GET /api/fix-rounds?box= uses fix_round_jobs_box at 20,000 rows', async (t) => {
  const opened = await openDb();
  if (opened === null) { t.skip('node:sqlite unavailable in this runtime'); return; }
  const { db } = opened;
  const ins = db.prepare(`INSERT INTO fix_round_jobs (project, cap_key, box, args, status, attempt, enqueued_at, updated_at)
                          VALUES (?,?,?,?,?,?,?,?)`);
  const seeded = [];
  db.exec('BEGIN');
  for (let i = 0; i < N; i++) {
    const r = { project: PROJECTS[i % 5], cap_key: `ck-${i}`, box: BOXES[i % 10], status: STATUSES[Math.floor(i / 10) % 4] };
    const res = ins.run(r.project, r.cap_key, r.box, '[]', r.status, 0, '2026-11-29T10:00:00Z', '2026-11-29T10:00:00Z');
    seeded.push({ id: Number(res.lastInsertRowid), ...r });
  }
  db.exec('COMMIT');

  const call = async (path, log) => {
    const req = new Request(`https://jobs.test${path}`, { headers: { authorization: `Bearer ${SECRET}` } });
    const res = await worker.fetch(req, { DB: capturingD1(db, log), HARNESS_SECRET: SECRET });
    return { status: res.status, body: await res.json() };
  };

  const log = [];
  const r = await call('/api/fix-rounds?box=b1&status=queued&limit=500', log);

  await t.test('B1 the answer equals the filtered seed (ids, order, truncated)', () => {
    assert.equal(r.status, 200, JSON.stringify(r.body));
    const want = seeded.filter((s) => s.box === 'b1' && s.status === 'queued').sort((a, b) => a.id - b.id);
    assert.equal(want.length, 500, 'fixture: exactly 500 queued rows on b1');
    assert.deepEqual(r.body.fix_round_jobs.map((j) => j.id), want.slice(0, 500).map((s) => s.id));
    assert.equal(r.body.truncated, false);
    assert.ok(r.body.fix_round_jobs.every((j) => j.box === 'b1' && j.status === 'queued'));
  });

  await t.test('B1b a smaller limit cuts the list and says truncated', async () => {
    const r2 = await call('/api/fix-rounds?box=b1&status=queued&limit=10', []);
    const want = seeded.filter((s) => s.box === 'b1' && s.status === 'queued').map((s) => s.id).sort((a, b) => a - b);
    assert.deepEqual(r2.body.fix_round_jobs.map((j) => j.id), want.slice(0, 10));
    assert.equal(r2.body.truncated, true);
  });

  await t.test('B2 the box read SEARCHes by fix_round_jobs_box', () => {
    const st = log.find((s) => /FROM fix_round_jobs/.test(s.sql));
    assert.ok(st, `the route ran the list read (statements: ${log.map((s) => s.sql.slice(0, 60)).join(' | ')})`);
    const lines = plan(db, st.sql, ...st.binds);
    const bad = lines.filter((l) => /^SCAN fix_round_jobs\b/.test(l) && !/USING (COVERING )?INDEX/.test(l));
    assert.deepEqual(bad, [], `no full scan: ${lines.join(' / ')}`);
    assert.ok(lines.some((l) => /^SEARCH fix_round_jobs USING (COVERING )?INDEX fix_round_jobs_box/.test(l)), `by (box, status): ${lines.join(' / ')}`);
  });

  await t.test('B3 a list with no box keeps its answer (project filter, order, truncated)', async () => {
    const r3 = await call('/api/fix-rounds?project=alpha&status=claimed&limit=500', []);
    assert.equal(r3.status, 200);
    const want = seeded.filter((s) => s.project === 'alpha' && s.status === 'claimed').map((s) => s.id).sort((a, b) => a - b);
    assert.deepEqual(r3.body.fix_round_jobs.map((j) => j.id), want.slice(0, 500));
    assert.equal(r3.body.truncated, want.length > 500);
  });
});
