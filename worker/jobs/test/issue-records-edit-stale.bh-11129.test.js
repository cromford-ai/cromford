// BH-11129: two issue-record defects found on bh-hub-2 on 2026-11-30.
//   E1  an edited comment is never lost: an `edited` webhook writes the new
//       body; a write-back (PUT) from an OLDER GitHub answer (the gh-cache
//       shim replays a list it fetched before the edit: a 304 or a cache
//       hit) keeps the newer body; a write-back from a newer answer writes it.
//       E1b: the thread PUT keeps newer issue fields the same way.
//   S1  an issue_comment delivery carries the issue's updated_at from BEFORE
//       the comment change, so the record's gh_updated_at lags GitHub's. The
//       list sync must not call that thread stale when the record already
//       holds the newest comment and the comment count matches; the next
//       read is a hit.
//   S2  a thread already marked stale is synced: the flag clears when the
//       record holds the change (newest stored comment and equal count), and
//       the next GET is a record hit.
//   S3  a real lost change stays stale: a count that differs, an item with
//       no count, or a GitHub time past the newest stored comment.
import test from 'node:test';
import assert from 'node:assert/strict';
import { createHmac } from 'node:crypto';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';

const SECRET = 'tok-fixture-bh11129';
const GH = 'gh-fixture-bh11129';
const NOW_MS = Date.parse('2026-11-30T18:20:00Z');
const ago = (s) => new Date(NOW_MS - s * 1000).toISOString().replace(/\.\d{3}Z$/, 'Z');

async function fresh(t) {
  t.mock.timers.enable({ apis: ['Date'], now: NOW_MS });
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  return { ...o, env: { DB: o.DB, HARNESS_SECRET: SECRET, GITHUB_WEBHOOK_SECRET: GH } };
}
async function api(env, method, path, body) {
  const res = await worker.fetch(new Request(`https://jobs.test${path}`, {
    method, headers: { 'content-type': 'application/json', authorization: `Bearer ${SECRET}` },
    ...(body !== undefined ? { body: JSON.stringify(body) } : {}),
  }), env);
  return { status: res.status, body: await res.json().catch(() => null) };
}
let dn = 0;
async function hook(env, event, payload) {
  const body = JSON.stringify(payload);
  dn += 1;
  const headers = { 'content-type': 'application/json', 'x-github-event': event, 'x-github-delivery': `dlv-11129-${dn}`,
    'x-hub-signature-256': 'sha256=' + createHmac('sha256', GH).update(body).digest('hex') };
  const res = await worker.fetch(new Request('https://jobs.test/webhooks/github', { method: 'POST', headers, body }), env);
  return { status: res.status, body: await res.json().catch(() => null) };
}
const issue = (n, o = {}) => ({ number: n, state: 'open', title: `T${n}`, body: 'b', labels: [{ name: 'ai-build' }], updated_at: ago(3600), ...o });
const comment = (id, o = {}) => ({ id, body: `c${id}`, created_at: ago(7200), updated_at: ago(7200), user: { login: 'cromford[bot]', type: 'Bot' }, ...o });
const cEvent = (repo, action, n, c, io = {}) => ({ action, repository: { full_name: repo }, issue: issue(n, io), comment: c });
const rec = (db, repo, n) => db.prepare('SELECT * FROM issue_records WHERE repo = ? AND number = ?').get(repo, n) || null;
const cmt = (db, repo, id) => db.prepare('SELECT * FROM issue_comments WHERE repo = ? AND comment_id = ?').get(repo, id) || null;
const get = (env, repo, n) => api(env, 'GET', `/api/issue-records?repo=${repo}&number=${n}`);
const put = (env, body) => api(env, 'PUT', '/api/issue-records', body);
const sync = (env, body) => api(env, 'POST', '/api/issue-record-syncs', body);

// A thread the record holds whole (backfill set) with a fresh complete sync.
async function readyThread(o, repo, n, comments, io = {}) {
  const r = await put(o.env, { repo, number: n, base_rev: 0, issue: issue(n, { comments: comments.length, ...io }), comments });
  assert.equal(r.body.applied, true, JSON.stringify(r.body));
  o.db.prepare('INSERT OR IGNORE INTO issue_record_syncs (repo, synced_at) VALUES (?, ?)').run(repo, ago(5));
  assert.equal((await get(o.env, repo, n)).body.why, null);
}

test('E1 an edited comment survives a write-back from an older GitHub answer', async (t) => {
  const o = await fresh(t); if (!o) return;
  const repo = 'o/bh11129-e1';
  const v1 = comment(7262573024, { body: 'status v1 (13:43)', updated_at: ago(16000) });
  await readyThread(o, repo, 10980, [v1]);
  // The harness edits its status comment: the `edited` webhook (the issue in
  // the payload still carries its pre-edit updated_at).
  const v2 = comment(7262573024, { body: 'status v2 (17:43)', updated_at: ago(2175) });
  assert.equal((await hook(o.env, 'issue_comment', cEvent(repo, 'edited', 10980, v2, { comments: 1 }))).status, 200);
  assert.equal(cmt(o.db, repo, 7262573024).body, 'status v2 (17:43)', 'the edited webhook must write the new body');
  // A reader's GitHub answer that was cached before the edit: the comments-only
  // write-back and the thread write-back both keep the newer body.
  o.db.prepare('UPDATE issue_records SET stale_at = ? WHERE repo = ?').run(ago(2175), repo);
  let base = rec(o.db, repo, 10980).rev;
  let r = await put(o.env, { repo, number: 10980, base_rev: base, issue: null, comments: [v1] });
  assert.equal(r.body.applied, true);
  let c = cmt(o.db, repo, 7262573024);
  assert.deepEqual([c.body, c.gh_updated_at, c.deleted], ['status v2 (17:43)', ago(2175), 0], 'an older answer must never overwrite a newer body');
  base = rec(o.db, repo, 10980).rev;
  r = await put(o.env, { repo, number: 10980, base_rev: base, issue: issue(10980, { updated_at: ago(16000) }), comments: [v1] });
  assert.equal(r.body.applied, true);
  assert.equal(cmt(o.db, repo, 7262573024).body, 'status v2 (17:43)', 'a thread write-back from an older answer must keep the newer body');
  const g = (await get(o.env, repo, 10980)).body;
  assert.equal(g.comments[0].body, 'status v2 (17:43)', 'a record read must return the new body');
  // A newer answer (the next edit) is written.
  const v3 = comment(7262573024, { body: 'status v3', updated_at: ago(60) });
  base = rec(o.db, repo, 10980).rev;
  await put(o.env, { repo, number: 10980, base_rev: base, issue: null, comments: [v3] });
  assert.equal(cmt(o.db, repo, 7262573024).body, 'status v3');
  // The same time with another body (two edits in one second) is written too.
  base = rec(o.db, repo, 10980).rev;
  await put(o.env, { repo, number: 10980, base_rev: base, issue: null, comments: [{ ...v3, body: 'status v3b' }] });
  assert.equal(cmt(o.db, repo, 7262573024).body, 'status v3b');
});

test('E1b a thread write-back from an older answer keeps the newer issue fields', async (t) => {
  const o = await fresh(t); if (!o) return;
  const repo = 'o/bh11129-e1b';
  await readyThread(o, repo, 5, [comment(1)]);
  await hook(o.env, 'issues', { action: 'labeled', repository: { full_name: repo }, issue: issue(5, { labels: [{ name: 'hold' }], updated_at: ago(100) }) });
  const base = rec(o.db, repo, 5).rev;
  const r = await put(o.env, { repo, number: 5, base_rev: base, issue: issue(5, { title: 'old', updated_at: ago(3600) }), comments: [comment(1)] });
  assert.equal(r.body.applied, true);
  const row = rec(o.db, repo, 5);
  assert.deepEqual([JSON.parse(row.labels), row.title, row.gh_updated_at], [['hold'], 'T5', ago(100)]);
});

test('S1 a comment edit the record holds is no false stale at the list sync', async (t) => {
  const o = await fresh(t); if (!o) return;
  const repo = 'o/bh11129-s1';
  await readyThread(o, repo, 10978, [comment(7262572234), comment(7273164490, { updated_at: ago(5000) })], { updated_at: ago(6800) });
  // 18:08:44 edit: the delivery's issue.updated_at is the old 16:28:46.
  const ed = comment(7262572234, { body: 'v2', updated_at: ago(676) });
  await hook(o.env, 'issue_comment', cEvent(repo, 'edited', 10978, ed, { comments: 2, updated_at: ago(6800) }));
  assert.equal(rec(o.db, repo, 10978).gh_updated_at, ago(6800), 'fixture: the record time lags GitHub');
  // The list sync sees GitHub's updated_at = the edit time.
  const w = await sync(o.env, { repo, started: ago(5), mark: ago(676), complete: true,
    items: [issue(10978, { comments: 2, updated_at: ago(676) })] });
  assert.equal(w.status, 200, JSON.stringify(w.body));
  const row = rec(o.db, repo, 10978);
  assert.deepEqual([row.stale_at, row.gh_updated_at], [null, ago(676)], 'a change the record holds must not mark it stale');
  assert.equal((await get(o.env, repo, 10978)).body.why, null, 'the next read must be a hit');
});

test('S2 a stale thread is synced: the flag clears and the next read is a hit', async (t) => {
  const o = await fresh(t); if (!o) return;
  const repo = 'o/bh11129-s2';
  await readyThread(o, repo, 11110, [comment(7282789182)], { updated_at: ago(6800) });
  await hook(o.env, 'issue_comment', cEvent(repo, 'edited', 11110, comment(7282789182, { body: 'v2', updated_at: ago(674) }), { comments: 1, updated_at: ago(6800) }));
  // The state on the hub: stale_at = gh_updated_at = the edit time.
  o.db.prepare('UPDATE issue_records SET stale_at = ?, gh_updated_at = ? WHERE repo = ?').run(ago(674), ago(674), repo);
  assert.equal((await get(o.env, repo, 11110)).body.why, 'stale');
  const rev = rec(o.db, repo, 11110).rev;
  const w = await sync(o.env, { repo, started: ago(5), mark: ago(674), complete: true,
    items: [issue(11110, { comments: 1, updated_at: ago(674) })] });
  assert.equal(w.body.written, 1, JSON.stringify(w.body));
  const row = rec(o.db, repo, 11110);
  assert.deepEqual([row.stale_at, row.rev], [null, rev + 1]);
  assert.equal((await get(o.env, repo, 11110)).body.why, null, 'the next read must be a record hit');
  // A second sync of the same item changes nothing.
  const w2 = await sync(o.env, { repo, started: ago(4), mark: ago(674), complete: true,
    items: [issue(11110, { comments: 1, updated_at: ago(674) })] });
  assert.equal(w2.body.written, 0);
});

test('S3 a real lost change stays stale', async (t) => {
  const o = await fresh(t); if (!o) return;
  const repo = 'o/bh11129-s3';
  for (const n of [1, 2, 3]) await readyThread(o, repo, n, [comment(n * 10, { updated_at: ago(3000) })]);
  const w = await sync(o.env, { repo, started: ago(5), mark: ago(100), complete: true, items: [
    issue(1, { comments: 2, updated_at: ago(100) }),         // a lost comment: the count differs
    issue(2, { updated_at: ago(100) }),                      // no count: as before
    issue(3, { comments: 1, updated_at: ago(100) }),         // a change past the newest stored comment
  ] });
  assert.equal(w.body.written, 3, JSON.stringify(w.body));
  for (const n of [1, 2, 3]) {
    assert.equal(rec(o.db, repo, n).stale_at, ago(100), `#${n} must be stale`);
    assert.equal((await get(o.env, repo, n)).body.why, 'stale');
  }
  // A stale thread whose count still differs is not cleared by a later sync.
  const w2 = await sync(o.env, { repo, started: ago(4), mark: ago(100), complete: true,
    items: [issue(1, { comments: 2, updated_at: ago(100) })] });
  assert.equal(w2.body.written, 0);
  assert.equal(rec(o.db, repo, 1).stale_at, ago(100));
});

test('X1 the changed statements use an index at volume', async (t) => {
  const o = await fresh(t); if (!o) return;
  const db = o.db;
  db.exec('BEGIN');
  const ir = db.prepare('INSERT INTO issue_records (repo, number, state, gh_updated_at, created_at, refreshed_at) VALUES (?,?,?,?,?,?)');
  for (let i = 0; i < 5000; i++) ir.run(`o/r${i % 10}`, i, 'open', ago(i), ago(i), ago(i));
  const ic = db.prepare('INSERT INTO issue_comments (repo, number, comment_id, gh_created_at, gh_updated_at, body, seen_at) VALUES (?,?,?,?,?,?,?)');
  for (let i = 0; i < 50000; i++) ic.run(`o/r${i % 10}`, i % 5000, i + 1, ago(i), ago(i), 'x', ago(i));
  db.exec('COMMIT');
  db.exec('ANALYZE');
  const { SYNC_ITEM_SQL, PUT_COMMENTS_SQL, PUT_ISSUE_SQL } = await import('../src/routes/issue-records.js');
  const plan = (sql, ...b) => db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all(...b).map((x) => x.detail);
  const T = ago(0), r = 'o/r1';
  for (const [name, details, want] of [
    ['sync item', plan(SYNC_ITEM_SQL, r, 11, 0, 'open', 't', 'b', '[]', T, 0, T, 3), [/ux_issue_records_repo_number/, /idx_issue_comments_thread/]],
    ['put comments', plan(PUT_COMMENTS_SQL, r, 11, '[]', T, 1), [/ux_issue_records_repo_number/]],
    ['put issue', plan(PUT_ISSUE_SQL, r, 11, 0, 'open', 't', 'b', '[]', T, 0, T, 1), [/ux_issue_records_repo_number/]],
  ]) {
    for (const d of details) assert.doesNotMatch(d, /^SCAN (issue_records|issue_comments)\b(?!.*USING (COVERING )?INDEX)/, `${name}: ${d}`);
    for (const w of want) assert.ok(details.some((d) => w.test(d)), `${name} does not use ${w}: ${details.join(' | ')}`);
  }
});
