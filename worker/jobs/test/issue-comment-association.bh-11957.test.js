// BH-11957: issue_comments.author_association, driven through the REAL
// worker.fetch (POST /webhooks/github, GET and PUT /api/issue-records) on
// node:sqlite with the composed jobs schema. A fixture clock, no network. Each
// case opens its own DB and repo.
//   A1  a webhook comment with MEMBER comes back from GET with MEMBER
//   A2  PUT stores it; GET returns it
//   A3  a database from before the column: both writers and GET work, the old
//       row comes back with no author_association key
//   A4  the same comment again with an association fills a NULL (webhook and
//       PUT); a NULL re-send never erases a stored value
//   A5  a value that is not an association word is stored as NULL
//   A6  the thread read still uses idx_issue_comments_thread
import test from 'node:test';
import assert from 'node:assert/strict';
import { createHmac } from 'node:crypto';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { COMMENTS_SQL } from '../src/routes/issue-records.js';

const SECRET = 'tok-fixture-bh11957';
const GH = 'gh-fixture-bh11957';
const NOW_MS = Date.parse('2026-12-28T19:00:00Z');
const ago = (s) => new Date(NOW_MS - s * 1000).toISOString().replace(/\.\d{3}Z$/, 'Z');

async function fresh(t, { legacy = false } = {}) {
  t.mock.timers.enable({ apis: ['Date'], now: NOW_MS });
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  if (legacy && o.db.prepare('PRAGMA table_info(issue_comments)').all().some((c) => c.name === 'author_association')) {
    o.db.exec('ALTER TABLE issue_comments DROP COLUMN author_association');
  }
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
async function hook(env, repo, n, comment, action = 'created') {
  const body = JSON.stringify({ action, repository: { full_name: repo }, issue: issue(n), comment });
  dn += 1;
  const res = await worker.fetch(new Request('https://jobs.test/webhooks/github', { method: 'POST', body, headers: {
    'content-type': 'application/json', 'x-github-event': 'issue_comment', 'x-github-delivery': `dlv-11957-${dn}`,
    'x-hub-signature-256': 'sha256=' + createHmac('sha256', GH).update(body).digest('hex') } }), env);
  assert.equal(res.status, 200);
}
const issue = (n) => ({ number: n, state: 'open', title: `T${n}`, body: 'b', labels: [{ name: 'ai-build' }], updated_at: ago(600) });
const comment = (id, o = {}) => ({ id, body: `c${id}`, created_at: ago(500), updated_at: ago(500), user: { login: 'fixture-user', type: 'User' }, ...o });
const get = async (env, repo, n) => (await api(env, 'GET', `/api/issue-records?repo=${repo}&number=${n}`)).body;
const put = (env, repo, n, base, comments) => api(env, 'PUT', '/api/issue-records', { repo, number: n, base_rev: base, issue: issue(n), comments });
const assoc = (body, id) => body.comments.find((c) => c.comment_id === id).author_association;

test('A1 a webhook comment keeps its association', async (t) => {
  const o = await fresh(t); if (!o) return;
  const repo = 'o/bh11957-a1';
  await hook(o.env, repo, 5, comment(11, { author_association: 'MEMBER' }));
  assert.equal(assoc(await get(o.env, repo, 5), 11), 'MEMBER');
});

test('A2 a full write keeps the association of each comment', async (t) => {
  const o = await fresh(t); if (!o) return;
  const repo = 'o/bh11957-a2';
  const r = await put(o.env, repo, 5, 0, [comment(21, { author_association: 'OWNER' }), comment(22, { author_association: 'NONE' })]);
  assert.equal(r.body.applied, true, JSON.stringify(r.body));
  const b = await get(o.env, repo, 5);
  assert.deepEqual([assoc(b, 21), assoc(b, 22)], ['OWNER', 'NONE']);
});

for (const first of ['GET', 'webhook', 'PUT']) {
  test(`A3 a database from before the column works when ${first} is the first request`, async (t) => {
    const o = await fresh(t, { legacy: true }); if (!o) return;
    const repo = 'o/bh11957-a3';
    o.db.prepare("INSERT INTO issue_records (repo, number, state, title, body, labels, gh_updated_at, rev, created_at, refreshed_at) VALUES (?, 5, 'open', 'T5', 'b', '[]', ?, 1, ?, ?)")
      .run(repo, ago(600), ago(600), ago(600));
    o.db.prepare("INSERT INTO issue_comments (repo, number, comment_id, author, author_type, gh_created_at, gh_updated_at, body, seen_at) VALUES (?, 5, 31, 'fixture-old', 'User', ?, ?, 'old', ?)")
      .run(repo, ago(900), ago(900), ago(900));
    if (first === 'webhook') await hook(o.env, repo, 5, comment(32, { author_association: 'MEMBER' }));
    if (first === 'PUT') assert.equal((await put(o.env, repo, 5, 1, [comment(31, { created_at: ago(900), updated_at: ago(900), body: 'old' }), comment(32, { author_association: 'MEMBER' })])).body.applied, true);
    const b = await get(o.env, repo, 5);
    const old = b.comments.find((c) => c.comment_id === 31);
    assert.equal(old.body, 'old');
    assert.equal('author_association' in old, false, 'an unknown association is an absent key');
    if (first !== 'GET') assert.equal(assoc(b, 32), 'MEMBER');
  });
}

test('A4 a NULL is filled by a re-send and never comes back', async (t) => {
  const o = await fresh(t); if (!o) return;
  const repo = 'o/bh11957-a4';
  const rev = () => o.db.prepare('SELECT rev FROM issue_records WHERE repo = ? AND number = 5').get(repo).rev;
  await hook(o.env, repo, 5, comment(41));
  assert.equal('author_association' in (await get(o.env, repo, 5)).comments[0], false);
  const r0 = rev();
  await hook(o.env, repo, 5, comment(41, { author_association: 'COLLABORATOR' }));
  assert.equal(assoc(await get(o.env, repo, 5), 41), 'COLLABORATOR');
  assert.equal(rev(), r0 + 1, 'the filled value is a change of the thread');
  // the same, an edit, and a full write, each with no association
  await hook(o.env, repo, 5, comment(41));
  await hook(o.env, repo, 5, comment(41, { body: 'v2', updated_at: ago(400) }), 'edited');
  let b = await get(o.env, repo, 5);
  assert.deepEqual([b.comments[0].body, assoc(b, 41)], ['v2', 'COLLABORATOR']);
  assert.equal((await put(o.env, repo, 5, rev(), [comment(41, { body: 'v3', updated_at: ago(300) })])).body.applied, true);
  b = await get(o.env, repo, 5);
  assert.deepEqual([b.comments[0].body, assoc(b, 41)], ['v3', 'COLLABORATOR']);
  // a new word replaces the old one
  await hook(o.env, repo, 5, comment(41, { body: 'v4', updated_at: ago(200), author_association: 'NONE' }), 'edited');
  assert.equal(assoc(await get(o.env, repo, 5), 41), 'NONE');
  // an older answer fills nothing over a newer row, but a NULL row takes it
  await hook(o.env, repo, 6, comment(42, { body: 'new', updated_at: ago(100) }));
  await hook(o.env, repo, 6, comment(42, { body: 'older', updated_at: ago(450), author_association: 'MEMBER' }), 'edited');
  b = await get(o.env, repo, 6);
  assert.deepEqual([b.comments[0].body, assoc(b, 42)], ['new', 'MEMBER'], 'the association is filled, the older body is not taken');
});

test('A5 a value that is not an association word is NULL', async (t) => {
  const o = await fresh(t); if (!o) return;
  const repo = 'o/bh11957-a5';
  for (const [i, v] of ['member', 'OWNER; x', 'A'.repeat(33), 7, null, ''].entries()) {
    await hook(o.env, repo, 5, comment(51 + i, { author_association: v }));
    assert.equal(o.db.prepare('SELECT author_association AS a FROM issue_comments WHERE comment_id = ?').get(51 + i).a, null, String(v));
  }
});

test('A6 the thread read uses its index', async (t) => {
  const o = await fresh(t); if (!o) return;
  assert.match(COMMENTS_SQL, /author_association/);
  const ins = o.db.prepare("INSERT INTO issue_comments (repo, number, comment_id, author, gh_created_at, body, seen_at) VALUES ('o/bh11957-a6', ?, ?, 'a', ?, 'b', ?)");
  o.db.exec('BEGIN'); for (let i = 1; i <= 20000; i++) ins.run(i % 500, i, ago(i), ago(1)); o.db.exec('COMMIT');
  await get(o.env, 'o/bh11957-a6', 1);
  const plan = o.db.prepare(`EXPLAIN QUERY PLAN ${COMMENTS_SQL}`).all('o/bh11957-a6', 1, 10).map((r) => r.detail).join(' | ');
  assert.match(plan, /SEARCH issue_comments USING INDEX idx_issue_comments_thread/);
  assert.doesNotMatch(plan, /SCAN|TEMP B-TREE/);
});
