// BH-12097: GET /api/review-plan/ready names the planned lenses and the time of
// the newest row, for the `specialists` gate of the merge record
// (bin/lib/merge-record.sh). Driven through the REAL worker.fetch over the REAL
// composed schema (the node:sqlite D1 shim).
//
//   A1  `lenses` holds each planned lens with its vendor_required, never the router
//   A2  `lenses` is [] with only a router row, and with no row at all
//   A3  `at` is the newest updated_at, null with no row
//   A4  a lens of another head or of another PR is not in `lenses`
//   A5  a high plan after a done lens turns its vendor_required to 1
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';

const SECRET = 'test-secret-fixture';
const REPO = 'a/ready-bh-12097';
const sha = (n) => n.toString(16).padStart(40, '0');
const H1 = sha(0xb1);
const H2 = sha(0xb2);

const call = async (DB, method, path, body) => {
  const res = await worker.fetch(new Request(`https://jobs.test${path}`, {
    method,
    headers: { 'content-type': 'application/json', authorization: `Bearer ${SECRET}` },
    body: body === undefined ? undefined : JSON.stringify(body),
  }), { DB, HARNESS_SECRET: SECRET });
  const out = await res.json();
  assert.equal(res.status, 200, JSON.stringify(out));
  return out;
};
const plan = (DB, over = {}) => call(DB, 'POST', '/api/review-plan', {
  repo: REPO, pr: 7, head_sha: H1, project: 'p1', mode: 'enforce', diff_fp: '', author_vendor: 'anthropic', vendor_required: 0,
  router: { status: 'done', reason: 'planned' },
  lenses: [{ lens: 'access', trigger_rule: 'perm-path', reason: 'a permission file changed' }], ...over,
});
const finish = async (DB) => {
  const k = { repo: REPO, pr: 7, head_sha: H1, lens: 'access' };
  const c = await call(DB, 'POST', '/api/review-plan/claim', k);
  await call(DB, 'POST', '/api/review-plan/result', { ...k, runs: c.row.runs, outcome: 'done', verdict: 'MERGE', reviewer_vendor: 'openai' });
};
const ready = (DB, head = H1, pr = 7) => call(DB, 'GET', `/api/review-plan/ready?repo=${REPO}&head=${head}&pr=${pr}&project=p1`);

const SKIP = (await openDb()) === null && 'node:sqlite unavailable in this runtime';

test('A1 lenses holds each planned lens with its vendor_required, never the router', { skip: SKIP }, async () => {
  const { DB } = await openDb();
  await plan(DB, { vendor_required: 1, lenses: [{ lens: 'access', reason: 'risk tier high' }, { lens: 'money', reason: 'a price changed' }] });
  assert.deepEqual((await ready(DB)).lenses, [{ lens: 'access', vendor_required: 1 }, { lens: 'money', vendor_required: 1 }]);
  await plan(DB, { head_sha: H2 });
  assert.deepEqual((await ready(DB, H2)).lenses, [{ lens: 'access', vendor_required: 0 }]);
});

test('A2 lenses is [] with only a router row, and with no row at all', { skip: SKIP }, async () => {
  const { DB } = await openDb();
  assert.deepEqual((await ready(DB)).lenses, []);
  await plan(DB, { lenses: [] });
  assert.deepEqual((await ready(DB)).lenses, []);
});

test('A3 at is the newest updated_at, null with no row', { skip: SKIP }, async () => {
  const { db, DB } = await openDb();
  assert.equal((await ready(DB)).at, null);
  await plan(DB);
  const set = (lens, at) => db.prepare('UPDATE review_plan SET updated_at=? WHERE repo=? AND lens=?').run(at, REPO, lens);
  set('router', '2026-12-30T02:00:00Z');
  set('access', '2026-12-30T01:00:00Z');
  assert.equal((await ready(DB)).at, '2026-12-30T02:00:00Z', 'the first row is the newest');
  set('access', '2026-12-30T03:00:00Z');
  assert.equal((await ready(DB)).at, '2026-12-30T03:00:00Z', 'the last row is the newest');
});

test('A4 a lens of another head or of another PR is not in lenses', { skip: SKIP }, async () => {
  const { DB } = await openDb();
  await plan(DB, { lenses: [] });
  await plan(DB, { head_sha: H2 });
  await plan(DB, { pr: 8 });
  assert.deepEqual((await ready(DB)).lenses, []);
  assert.deepEqual((await ready(DB, H1, 8)).lenses.map((l) => l.lens), ['access']);
});

test('A5 a high plan after a done lens turns its vendor_required to 1', { skip: SKIP }, async () => {
  const { DB } = await openDb();
  await plan(DB);
  await finish(DB);
  assert.equal((await ready(DB)).lenses[0].vendor_required, 0);
  await plan(DB, { vendor_required: 1 });
  const r = await ready(DB);
  assert.equal(r.lenses[0].vendor_required, 1);
  assert.equal(r.ready, true, 'the lens was read by another vendor');
});
