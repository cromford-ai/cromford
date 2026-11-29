// BH-10595 (BH-10211 scope 6): GET /api/metrics/human-verdict-auth, the human
// verdict rows of one day counted by the auth the worker recorded. Driven
// through the REAL worker.fetch on node:sqlite with the composed jobs schema.
//   K1 a bad day (bad month, missing, future) is 400 with no read; no bearer is 401
//   K2 human-token -> human_token; lead-token -> lead_token; NULL/secret/participant -> other
//   K3 lead_token_by_reviewer groups by reviewer and repo, n desc then reviewer
//   K4 a source=lead lead-token row does not count
//   K5 a row at the next day's 00:00:00Z does not count; at the day's 00:00:00Z it does
//   K6 a thrown read propagates (the runtime's 500), never a 200 with zeros
//   K7 EXPLAIN QUERY PLAN on 20,000 rows: idx_verdicts_created, no SCAN verdicts
//   K8 an empty day: all zeros, ok true; the route is in the route table
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import worker from '../src/index.js';
import { ensureColumns, ensureTable } from '../src/lib/core.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { capturingD1, plan, fullScans } from './lib/d1-volume.bh-6727.js';

const SECRET = 'tok-fixture-bh10595';
const D = '2026-11-10';
const NEXT = '2026-11-11';

async function fresh(t) {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  await ensureTable({ DB: o.DB }, 'verdicts');
  await ensureColumns({ DB: o.DB }, 'verdicts');
  return o;
}
function call(DB, path, { bearer = true } = {}) {
  return worker.fetch(new Request(`https://jobs.test${path}`, {
    headers: bearer ? { authorization: `Bearer ${SECRET}` } : {},
  }), { DB, HARNESS_SECRET: SECRET }).then(async (res) => ({ status: res.status, body: await res.json().catch(() => null) }));
}
let seq = 0;
function ins(db, { auth = 'human-token', source = 'human', reviewer = 'mac-fixture', repo = 'o/r', at = `${D}T12:00:00Z` } = {}) {
  seq += 1;
  db.prepare(`INSERT INTO verdicts (repo, pr, head_sha, verdict, source, reviewer, created_at, auth)
              VALUES (?,?,?,?,?,?,?,?)`)
    .run(repo, seq, 'a'.repeat(40), 'MERGE', source, reviewer, at, auth);
}
const get = (DB, q = `day=${D}`) => call(DB, `/api/metrics/human-verdict-auth?${q}`);

test('K1 a bad day is 400 with no read; no bearer is 401', async (t) => {
  const o = await fresh(t); if (!o) return;
  const log = [];
  const DB = capturingD1(o.db, log);
  for (const q of ['day=2026-13-01', 'day=nope', '', 'day=2999-01-01', 'day=2026-02-30']) {
    const r = await get(DB, q);
    assert.equal(r.status, 400, `${q}: ${JSON.stringify(r.body)}`);
    assert.ok(r.body.error, q);
  }
  assert.equal(log.filter((x) => /FROM verdicts/.test(x.sql)).length, 0, 'no read on a 400');
  assert.equal((await call(o.DB, `/api/metrics/human-verdict-auth?day=${D}`, { bearer: false })).status, 401);
});

test('K2 the auth decision table', async (t) => {
  const o = await fresh(t); if (!o) return;
  ins(o.db, { auth: 'human-token' }); ins(o.db, { auth: 'human-token' });
  ins(o.db, { auth: 'lead-token' });
  ins(o.db, { auth: null }); ins(o.db, { auth: 'secret' }); ins(o.db, { auth: 'participant' }); ins(o.db, { auth: 'weird' });
  const r = await get(o.DB);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.ok, true);
  assert.equal(r.body.day, D);
  assert.equal(r.body.from, `${D}T00:00:00Z`);
  assert.equal(r.body.to, `${NEXT}T00:00:00Z`);
  assert.deepEqual(r.body.auth, { human_token: 2, lead_token: 1, other: 4 });
  assert.equal(r.body.human_rows, 7);
});

test('K3 lead-token rows are listed by reviewer and repo, n desc then reviewer', async (t) => {
  const o = await fresh(t); if (!o) return;
  ins(o.db, { auth: 'lead-token', reviewer: 'mac:operator-2c', repo: 'o/a' });
  ins(o.db, { auth: 'lead-token', reviewer: 'box-b', repo: 'o/a' });
  ins(o.db, { auth: 'lead-token', reviewer: 'box-b', repo: 'o/a' });
  ins(o.db, { auth: 'lead-token', reviewer: 'box-a', repo: 'o/b' });
  ins(o.db, { auth: 'lead-token', reviewer: null, repo: 'o/c' });
  ins(o.db, { auth: 'human-token', reviewer: 'mac-person', repo: 'o/a' });
  const r = await get(o.DB);
  assert.equal(r.body.auth.lead_token, 5, JSON.stringify(r.body));
  assert.deepEqual(r.body.lead_token_by_reviewer, [
    { reviewer: 'box-b', repo: 'o/a', n: 2 },
    { reviewer: '-', repo: 'o/c', n: 1 },
    { reviewer: 'box-a', repo: 'o/b', n: 1 },
    { reviewer: 'mac:operator-2c', repo: 'o/a', n: 1 },
  ]);
});

test('K4-K5 only human rows inside [day 00:00, next day 00:00) count', async (t) => {
  const o = await fresh(t); if (!o) return;
  ins(o.db, { auth: 'lead-token', source: 'lead' });
  ins(o.db, { auth: 'secret', source: 'box' });
  ins(o.db, { auth: 'lead-token', at: `${NEXT}T00:00:00Z` });
  ins(o.db, { auth: 'lead-token', at: '2026-11-09T23:59:59Z' });
  ins(o.db, { auth: 'lead-token', at: `${D}T00:00:00Z` });
  const r = await get(o.DB);
  assert.equal(r.body.human_rows, 1, JSON.stringify(r.body));
  assert.deepEqual(r.body.auth, { human_token: 0, lead_token: 1, other: 0 });
  assert.equal(r.body.lead_token_by_reviewer.length, 1);
});

test('K6 a thrown read propagates (500), never a 200 with zeros', async (t) => {
  const o = await fresh(t); if (!o) return;
  const DB = {
    prepare(sql) {
      const s = o.DB.prepare(sql);
      if (!/FROM verdicts/.test(sql) || !/GROUP BY 1, 2, 3/.test(sql)) return s;
      return { bind: () => ({ all: async () => { throw new Error('D1_ERROR: boom'); } }) };
    },
    batch: (x) => o.DB.batch(x),
  };
  await assert.rejects(() => get(DB), /D1_ERROR: boom/);
});

test('K7 on 20,000 rows the read uses idx_verdicts_created and never scans verdicts', async (t) => {
  const o = await fresh(t); if (!o) return;
  const { db } = o;
  const AUTHS = ['human-token', 'lead-token', 'secret', null];
  const SOURCES = ['lead', 'lead', 'lead', 'box', 'human'];
  db.exec('BEGIN');
  const s = db.prepare(`INSERT INTO verdicts (repo, pr, head_sha, verdict, source, reviewer, created_at, auth)
                        VALUES (?,?,?,?,?,?,?,?)`);
  const END = Date.parse(`${NEXT}T00:00:00Z`);
  for (let i = 0; i < 20000; i++) {
    // 180 days of history, so one day is a small slice of it.
    const when = new Date(END - ((i % 180) + 0.5) * 86400e3).toISOString().replace(/\.\d{3}Z$/, 'Z');
    s.run(`o/repo-${i % 12}`, i, 'b'.repeat(40), 'MERGE', SOURCES[Math.floor(i / 180) % 5], `box-${i % 7}`, when, AUTHS[(i >> 2) % 4]);
  }
  db.exec('COMMIT');
  db.exec('ANALYZE');
  const log = [];
  const r = await get(capturingD1(db, log));
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.ok(r.body.human_rows > 0, 'the seeded day has human rows');
  const reads = log.filter((x) => /FROM verdicts/.test(x.sql));
  assert.equal(reads.length, 1, reads.map((x) => x.sql).join(' | '));
  const lines = plan(db, reads[0].sql, ...reads[0].binds);
  assert.deepEqual(fullScans(lines, ['verdicts']), [], lines.join(' | '));
  assert.ok(lines.some((l) => /USING INDEX idx_verdicts_created \(created_at>\? AND created_at<\?\)/.test(l)), lines.join(' | '));
});

test('K8 an empty day is all zeros; the route is in the route table', async (t) => {
  const o = await fresh(t); if (!o) return;
  const r = await get(o.DB);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.ok, true);
  assert.equal(r.body.human_rows, 0);
  assert.deepEqual(r.body.auth, { human_token: 0, lead_token: 0, other: 0 });
  assert.deepEqual(r.body.lead_token_by_reviewer, []);
  const frag = readFileSync(new URL('./route-table.d/bh-10595-human-verdict-auth-daily.txt', import.meta.url), 'utf8')
    .split('\n').filter((l) => l && !l.startsWith('#'));
  assert.deepEqual(frag, ['GET /api/metrics/human-verdict-auth']);
});
