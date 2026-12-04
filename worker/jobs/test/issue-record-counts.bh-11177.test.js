// BH-11177 (rest of BH-10199): POST /api/issue-record-counts, the sweep's
// comment-count compare. Driven through the REAL worker.fetch on node:sqlite
// with the composed jobs schema; a fixture clock (mock Date); no network.
// Each case opens its own DB and repo.
//   W1  a backfilled record with 2 stored comments and an item count of 3:
//       stale (stale_at = the item's updated_at, rev + 1), `stale: [n]`; the
//       next GET answers why "stale"
//   W2  an equal count: not stale. W3 no row: not. W4 backfill_at NULL: not
//   W5  a record gh_updated_at newer than the item: not (an older count);
//       a replay of W1 changes 0 rows; a deleted stored comment is not counted
//   W6  501 items: 400; a bad item is skipped and counted; an unknown key and
//       a bad repo: 400; no bearer: 401
//   W7  EXPLAIN QUERY PLAN at 50,000 records and 200,000 comments: the
//       UPDATE is a SEARCH on ux_issue_records_repo_number and its COUNT a
//       SEARCH on idx_issue_comments_thread; no SCAN
//   W8  countItemOf: the item rule at its edges (0 and 1000000 comments in,
//       -1, 1000001, 1.5, a string and a time with no Z out)
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { COUNT_STALE_SQL } from '../src/routes/issue-records.js';
import { countItemOf } from '../src/routes/issue-record-counts.js';

const SECRET = 'tok-fixture-bh11177';
const NOW_MS = Date.parse('2026-12-01T08:00:00Z');
const ago = (s) => new Date(NOW_MS - s * 1000).toISOString().replace(/\.\d{3}Z$/, 'Z');

async function fresh(t) {
  t.mock.timers.enable({ apis: ['Date'], now: NOW_MS });
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  return { ...o, env: { DB: o.DB, HARNESS_SECRET: SECRET } };
}
async function post(env, body, auth = true) {
  const res = await worker.fetch(new Request('https://jobs.test/api/issue-record-counts', {
    method: 'POST', headers: { 'content-type': 'application/json', ...(auth ? { authorization: `Bearer ${SECRET}` } : {}) },
    body: JSON.stringify(body),
  }), env);
  return { status: res.status, body: await res.json().catch(() => null) };
}
async function getRec(env, repo, n) {
  const res = await worker.fetch(new Request(`https://jobs.test/api/issue-records?repo=${repo}&number=${n}`, {
    headers: { authorization: `Bearer ${SECRET}` } }), env);
  return res.json();
}
// seed <db> <repo> <n> {backfill, updated, comments, deleted} — one record row and its comments.
function seed(db, repo, n, { backfill = ago(600), updated = ago(3600), comments = 2, deleted = 0 } = {}) {
  db.prepare(`INSERT INTO issue_records (repo, number, is_pr, state, gh_updated_at, rev, backfill_at, created_at, refreshed_at)
    VALUES (?,?,1,'open',?,3,?,?,?)`).run(repo, n, updated, backfill, ago(7200), ago(600));
  for (let i = 1; i <= comments + deleted; i++) {
    db.prepare(`INSERT INTO issue_comments (repo, number, comment_id, author, author_type, gh_created_at, gh_updated_at, body, deleted, seen_at)
      VALUES (?,?,?,?,?,?,?,?,?,?)`).run(repo, n, n * 1000 + i, 'operator', 'User', ago(5000 - i), ago(5000 - i), `c${i}`, i > comments ? 1 : 0, ago(600));
  }
  // A complete list sync, so a GET can answer READY.
  db.prepare('INSERT OR REPLACE INTO issue_record_syncs (repo, mark, synced_at) VALUES (?,?,?)').run(repo, ago(60), ago(60));
}
const row = (db, repo, n) => { const r = db.prepare('SELECT stale_at, rev FROM issue_records WHERE repo = ? AND number = ?').get(repo, n); return r ? { ...r } : null; };

test('W1 a different count on a backfilled record marks it stale', async (t) => {
  const o = await fresh(t); if (!o) return;
  const repo = 'o/bh11177-w1';
  seed(o.db, repo, 7);
  assert.equal((await getRec(o.env, repo, 7)).why, null, 'the seeded record is READY');
  const r = await post(o.env, { repo: 'O/BH11177-W1', items: [{ number: 7, comments: 3, updated_at: ago(60) }] });
  assert.equal(r.status, 200);
  assert.deepEqual([r.body.sent, r.body.stale, r.body.skipped], [1, [7], 0]);
  assert.deepEqual(row(o.db, repo, 7), { stale_at: ago(60), rev: 4 });
  assert.equal((await getRec(o.env, repo, 7)).why, 'stale', 'the next read is a miss');
  // W5b: a replay changes 0 rows.
  const again = await post(o.env, { repo, items: [{ number: 7, comments: 3, updated_at: ago(60) }] });
  assert.deepEqual(again.body.stale, []);
  assert.equal(row(o.db, repo, 7).rev, 4);
});

test('W2-W4 equal count, no row, no backfill: nothing is marked', async (t) => {
  const o = await fresh(t); if (!o) return;
  const repo = 'o/bh11177-w2';
  seed(o.db, repo, 1);                                // W2: 2 stored, 2 on GitHub
  seed(o.db, repo, 3, { backfill: null, comments: 1 }); // W4: no full read yet
  const r = await post(o.env, { repo, items: [
    { number: 1, comments: 2, updated_at: ago(60) },
    { number: 2, comments: 5, updated_at: ago(60) },  // W3: no row
    { number: 3, comments: 4, updated_at: ago(60) },
  ] });
  assert.equal(r.status, 200);
  assert.deepEqual([r.body.sent, r.body.stale, r.body.skipped], [3, [], 0]);
  assert.deepEqual(row(o.db, repo, 1), { stale_at: null, rev: 3 });
  assert.equal(row(o.db, repo, 2), null, 'no row is created');
  assert.deepEqual(row(o.db, repo, 3), { stale_at: null, rev: 3 });
});

test('W5 an older item and a deleted comment do not mark', async (t) => {
  const o = await fresh(t); if (!o) return;
  const repo = 'o/bh11177-w5';
  seed(o.db, repo, 4, { updated: ago(30) });          // the record is newer than the item
  seed(o.db, repo, 5, { comments: 2, deleted: 1 });   // 3 rows, 1 deleted: the count is 2
  const r = await post(o.env, { repo, items: [
    { number: 4, comments: 9, updated_at: ago(60) },
    { number: 5, comments: 2, updated_at: ago(60) },
  ] });
  assert.deepEqual(r.body.stale, []);
  assert.deepEqual(row(o.db, repo, 4), { stale_at: null, rev: 3 });
  assert.deepEqual(row(o.db, repo, 5), { stale_at: null, rev: 3 });
});

test('W6 bad bodies: 400; a bad item is skipped; no bearer: 401', async (t) => {
  const o = await fresh(t); if (!o) return;
  const repo = 'o/bh11177-w6';
  seed(o.db, repo, 1);
  const many = Array.from({ length: 501 }, (_, i) => ({ number: i + 1, comments: 0, updated_at: ago(60) }));
  const big = await post(o.env, { repo, items: many });
  assert.equal(big.status, 400);
  assert.equal(big.body.field, 'items');
  assert.equal((await post(o.env, { repo: 'x', items: [] })).body.field, 'repo');
  assert.equal((await post(o.env, { repo, items: [], extra: 1 })).body.field, 'extra');
  assert.equal((await post(o.env, { repo, items: 'x' })).body.field, 'items');
  const r = await post(o.env, { repo, items: [
    { number: 0, comments: 1, updated_at: ago(60) }, { number: 1, comments: -1, updated_at: ago(60) },
    { number: 1, comments: 1.5, updated_at: ago(60) }, { number: 1, comments: 3, updated_at: 'yesterday' }, null,
    { number: 1, comments: 3, updated_at: ago(60) },
  ] });
  assert.equal(r.status, 200);
  assert.deepEqual([r.body.sent, r.body.stale, r.body.skipped], [1, [1], 5]);
  const empty = await post(o.env, { repo, items: [] });
  assert.deepEqual([empty.status, empty.body.sent, empty.body.stale], [200, 0, []]);
  assert.equal((await post(o.env, { repo, items: [] }, false)).status, 401);
});

test('W7 the UPDATE and its COUNT use an index at volume', async (t) => {
  const o = await fresh(t); if (!o) return;
  const db = o.db;
  db.exec('BEGIN');
  const ir = db.prepare('INSERT INTO issue_records (repo, number, state, gh_updated_at, backfill_at, created_at, refreshed_at) VALUES (?,?,?,?,?,?,?)');
  for (let i = 0; i < 50000; i++) ir.run(`o/r${i % 10}`, i, 'open', ago(i), ago(i), ago(i), ago(i));
  const ic = db.prepare('INSERT INTO issue_comments (repo, number, comment_id, gh_created_at, body, seen_at) VALUES (?,?,?,?,?,?)');
  for (let i = 0; i < 200000; i++) ic.run(`o/r${i % 10}`, i % 50000, i + 1, ago(i), 'x', ago(i));
  db.exec('COMMIT');
  db.exec('ANALYZE');
  const details = db.prepare(`EXPLAIN QUERY PLAN ${COUNT_STALE_SQL()}`).all('o/r1', 11, 3, ago(0), ago(0)).map((x) => x.detail);
  for (const d of details) assert.doesNotMatch(d, /^SCAN (issue_records|issue_comments)\b(?!.*USING (COVERING )?INDEX)/, d);
  assert.ok(details.some((d) => /ux_issue_records_repo_number/.test(d)), details.join(' | '));
  assert.ok(details.some((d) => /idx_issue_comments_thread/.test(d)), details.join(' | '));
  console.log(`W7 EXPLAIN: ${details.join(' | ')}`);
});

test('W8 the item rule at its edges', () => {
  const at = '2026-12-01T07:00:00Z';
  assert.deepEqual(countItemOf({ number: 1, comments: 0, updated_at: at }), { number: 1, comments: 0, updated_at: at });
  assert.equal(countItemOf({ number: 1, comments: 1000000, updated_at: '2026-12-01T07:00:00.123Z' }).updated_at, at);
  for (const bad of [{ number: 1, comments: -1, updated_at: at }, { number: 1, comments: 1000001, updated_at: at },
    { number: 1, comments: 1.5, updated_at: at }, { number: 1, comments: '3', updated_at: at },
    { number: 1, comments: 3, updated_at: '2026-12-01T07:00:00' }, { number: 0, comments: 3, updated_at: at }, null, [1]]) {
    assert.equal(countItemOf(bad), null, JSON.stringify(bad));
  }
});
