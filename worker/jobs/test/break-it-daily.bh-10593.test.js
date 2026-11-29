// BH-10593 (BH-10211 scope 3): GET /api/metrics/break-it, the lead verdict rows
// of one day counted by break-it result kind. Driven through the REAL
// worker.fetch on node:sqlite with the composed jobs schema.
//   K1 a bad day (bad month, missing, future) is 400 with no read; no bearer is 401
//   K2 clean rows count as clean
//   K3 failed:1 + failed:999 = failed 2, failed_cases 1000
//   K4 could-not-run counts as could_not_run
//   K5 NULL counts as none
//   K6 tiered_none = medium/high rows with no result (low and NULL tier excluded)
//   K7 a source=human row and a row at the next day's 00:00:00Z do not count;
//      a row at the day's 00:00:00Z does
//   K8 EXPLAIN QUERY PLAN on 20,000 rows: idx_verdicts_created, no SCAN verdicts
//   K9 an empty day: all zeros, ok true; the route is in the route table
//   K10 a thrown read propagates (the runtime's 500), never a 200 with zeros
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import worker from '../src/index.js';
import { ensureColumns, ensureTable } from '../src/lib/core.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { capturingD1, plan, fullScans } from './lib/d1-volume.bh-6727.js';

const SECRET = 'tok-fixture-bh10593';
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
function ins(db, { breakIt = null, tier = 'medium', source = 'lead', at = `${D}T12:00:00Z` } = {}) {
  seq += 1;
  db.prepare(`INSERT INTO verdicts (repo, pr, head_sha, verdict, source, created_at, review_tier, review_mode, break_it)
              VALUES (?,?,?,?,?,?,?,?,?)`)
    .run('o/r', seq, 'a'.repeat(40), 'MERGE', source, at, tier, tier ? 'full' : null, breakIt);
}
const get = (DB, q = `day=${D}`) => call(DB, `/api/metrics/break-it?${q}`);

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
  assert.equal((await call(o.DB, `/api/metrics/break-it?day=${D}`, { bearer: false })).status, 401);
});

test('K2-K5 the decision table: clean, failed:<k>, could-not-run, NULL', async (t) => {
  const o = await fresh(t); if (!o) return;
  ins(o.db, { breakIt: 'clean' }); ins(o.db, { breakIt: 'clean', tier: 'high' });
  ins(o.db, { breakIt: 'failed:1' }); ins(o.db, { breakIt: 'failed:999' });
  ins(o.db, { breakIt: 'could-not-run' });
  ins(o.db, { breakIt: null, tier: 'low' });
  const r = await get(o.DB);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.ok, true);
  assert.equal(r.body.day, D);
  assert.equal(r.body.from, `${D}T00:00:00Z`);
  assert.equal(r.body.to, `${NEXT}T00:00:00Z`);
  assert.deepEqual(r.body.kinds, { clean: 2, failed: 2, could_not_run: 1, none: 1 });
  assert.equal(r.body.failed_cases, 1000);
  assert.equal(r.body.lead_rows, 6);
  assert.equal(r.body.tiered_none, 0);
});

test('K6 tiered_none counts medium/high rows with no result only', async (t) => {
  const o = await fresh(t); if (!o) return;
  ins(o.db, { tier: 'medium' }); ins(o.db, { tier: 'high' }); ins(o.db, { tier: 'high' });
  ins(o.db, { tier: 'low' }); ins(o.db, { tier: null });
  ins(o.db, { tier: 'high', breakIt: 'could-not-run' });
  const r = await get(o.DB);
  assert.deepEqual(r.body.kinds, { clean: 0, failed: 0, could_not_run: 1, none: 5 }, JSON.stringify(r.body));
  assert.equal(r.body.tiered_none, 3);
});

test('K7 only lead rows inside [day 00:00, next day 00:00) count', async (t) => {
  const o = await fresh(t); if (!o) return;
  ins(o.db, { breakIt: 'clean', source: 'human' });
  ins(o.db, { breakIt: 'clean', source: 'box' });
  ins(o.db, { breakIt: 'clean', at: `${NEXT}T00:00:00Z` });
  ins(o.db, { breakIt: 'clean', at: '2026-11-09T23:59:59Z' });
  ins(o.db, { breakIt: 'failed:3', at: `${D}T00:00:00Z` });
  const r = await get(o.DB);
  assert.equal(r.body.lead_rows, 1, JSON.stringify(r.body));
  assert.deepEqual(r.body.kinds, { clean: 0, failed: 1, could_not_run: 0, none: 0 });
  assert.equal(r.body.failed_cases, 3);
});

test('K8 on 20,000 rows the read uses idx_verdicts_created and never scans verdicts', async (t) => {
  const o = await fresh(t); if (!o) return;
  const { db } = o;
  const WORDS = [null, 'clean', 'failed:2', 'could-not-run'];
  const TIERS = ['low', 'medium', 'high', null];
  const SOURCES = ['lead', 'lead', 'lead', 'box', 'human'];
  db.exec('BEGIN');
  const s = db.prepare(`INSERT INTO verdicts (repo, pr, head_sha, verdict, source, created_at, review_tier, break_it)
                        VALUES (?,?,?,?,?,?,?,?)`);
  const END = Date.parse(`${NEXT}T00:00:00Z`);
  for (let i = 0; i < 20000; i++) {
    // 180 days of history, so one day is a small slice of it.
    const when = new Date(END - ((i % 180) + 0.5) * 86400e3).toISOString().replace(/\.\d{3}Z$/, 'Z');
    s.run(`o/repo-${i % 12}`, i, 'b'.repeat(40), 'MERGE', SOURCES[i % 5], when, TIERS[i % 4], WORDS[(i >> 2) % 4]);
  }
  db.exec('COMMIT');
  db.exec('ANALYZE');
  const log = [];
  const r = await get(capturingD1(db, log));
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.ok(r.body.lead_rows > 0, 'the seeded day has lead rows');
  const reads = log.filter((x) => /FROM verdicts/.test(x.sql));
  assert.equal(reads.length, 1, reads.map((x) => x.sql).join(' | '));
  const lines = plan(db, reads[0].sql, ...reads[0].binds);
  assert.deepEqual(fullScans(lines, ['verdicts']), [], lines.join(' | '));
  assert.ok(lines.some((l) => /USING INDEX idx_verdicts_created \(created_at>\? AND created_at<\?\)/.test(l)), lines.join(' | '));
});

test('K9 an empty day is all zeros; the route is in the route table', async (t) => {
  const o = await fresh(t); if (!o) return;
  const r = await get(o.DB);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.ok, true);
  assert.equal(r.body.day, D);
  assert.equal(r.body.lead_rows, 0);
  assert.deepEqual(r.body.kinds, { clean: 0, failed: 0, could_not_run: 0, none: 0 });
  assert.equal(r.body.failed_cases, 0);
  assert.equal(r.body.tiered_none, 0);
  const frag = readFileSync(new URL('./route-table.d/bh-10593-break-it-daily.txt', import.meta.url), 'utf8')
    .split('\n').filter((l) => l && !l.startsWith('#'));
  assert.deepEqual(frag, ['GET /api/metrics/break-it']);
});

test('K10 a thrown read propagates (500), never a 200 with zeros', async (t) => {
  const o = await fresh(t); if (!o) return;
  const DB = {
    prepare(sql) {
      const s = o.DB.prepare(sql);
      if (!/FROM verdicts/.test(sql) || !/GROUP BY 1, 2/.test(sql)) return s;
      return { bind: () => ({ all: async () => { throw new Error('D1_ERROR: boom'); } }) };
    },
    batch: (x) => o.DB.batch(x),
  };
  await assert.rejects(() => get(DB), /D1_ERROR: boom/);
});
