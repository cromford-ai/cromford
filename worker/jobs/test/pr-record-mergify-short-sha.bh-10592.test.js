// BH-10592 (BH-10211.1): the PR record reads the live Mergify comment form.
// Since 2026-11 a dequeue comment says "- 🚫 **Left the queue** 08:39 · `9f73d20`"
// and "· draft [#10600](…)"; the old form was "at `<40 hex>`" and "on draft #N".
//   L1-L8  left_sha: the last backtick token of 7..40 lower-case hex on the
//          first `Left the queue` line that has one (dqw_parse_payload_md's rule)
//   D1-D4  draft_pr: the first "on draft #N" or "draft [#N"
//   A      the live fixture tests/fixtures/mergify/bh-10592-live-dequeue.md gives
//          the values tests/dequeue-watch-gather.bh-10592-test.sh asserts for
//          dqw_parse_payload_md on the same file
//   H1     POST /api/pr-record-notes on a dequeued row with no run_id key (the
//          PRR_MISS field:run_id row): the row gets run_id, updated_at, left_sha
//   H2     ... on a row with mergify_queue null (PRR_MISS none): the payload is stored
//   H3     comment null on a row with no payload: gh_empty.mergify_queue.sha = head
// H1-H3 run through the REAL worker.fetch on node:sqlite with the composed schema.
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { fieldWritesOf } from '../src/lib/pr-record-fields.js';
import { CHECKS_MAX } from '../src/routes/pr-records.js';

const SECRET = 'tok-fixture-bh10592';
const NOW_MS = Date.parse('2026-11-28T09:00:00Z');
const T = '2026-11-28T09:00:00Z';
const ago = (s) => new Date(NOW_MS - s * 1000).toISOString().replace(/\.\d{3}Z$/, 'Z');
const A = '9f73d20' + 'c'.repeat(33);
const H40 = '0123456789abcdef0123456789abcdef01234567';
const LIVE = readFileSync(fileURLToPath(new URL('../../../tests/fixtures/mergify/bh-10592-live-dequeue.md', import.meta.url)), 'utf8');
const PAY = '<!---\n-*- Mergify Payload -*-\n{"state": "dequeued"}\n-*- Mergify Payload End -*-\n-->\n';

let cid = 100;
function valueOf(rest) {
  cid += 1;
  const w = fieldWritesOf('issue_comment', {
    action: 'created', repository: { full_name: 'o/bh10592' },
    issue: { number: 7, pull_request: { url: 'x' } },
    comment: { id: cid, user: { login: 'mergify[bot]' }, created_at: T, updated_at: T, body: PAY + rest },
  }, T, CHECKS_MAX);
  assert.equal(w.length, 1, 'one mergify write');
  return w[0].value;
}

test('L1-L8 left_sha: dqw_parse_payload_md rule', () => {
  const rows = [
    ['L1 live short form', '- 🚫 **Left the queue** 08:39 · `9f73d20`', '9f73d20'],
    ['L2 old 40-hex at form', `- 🚫 **Left the queue** — \`2026-10-23 14:06 UTC\` · at \`${H40}\``, H40],
    ['L3 old 8-hex at form', '- 🚫 **Left the queue** at `082b2964`', '082b2964'],
    ['L4 heading then bullet', '### ❌ Left the queue · `Tests, traced (shard 14/16)` fails with this pull request\n- 🚫 **Left the queue** 08:39 · `9f73d20`', '9f73d20'],
    ['L5 6-hex token', '- 🚫 **Left the queue** 08:39 · `abc123`', null],
    ['L6 41-hex token', `- 🚫 **Left the queue** 08:39 · \`${H40}8\``, null],
    ['L7 upper case', '- 🚫 **Left the queue** 08:39 · `9F73D20`', null],
    ['L8a hex off a Left line', '- rule `deadbeef1`\n- 🚫 **Left the queue** 08:39', null],
    ['L8b the first Left line wins', '- 🚫 **Left the queue** 08:39 · `1111111`\n- 🚫 **Left the queue** 09:39 · `2222222`', '1111111'],
    ['L8d hex outside backticks', '- 🚫 **Left the queue** `x`deadbeef12`y`', null],
    ['L8c no Left line', '- ❌ **Checks failed** · `9f73d20`', null],
  ];
  for (const [name, body, want] of rows) assert.equal(valueOf(body).left_sha, want, name);
});

test('D1-D4 draft_pr: on draft #N or draft [#N', () => {
  assert.equal(valueOf('- ❌ **Checks failed** · draft [#10600](/example-org/cromford/pull/10600)').draft_pr, 10600, 'D1 live form');
  assert.equal(valueOf('- ❌ **Checks failed** · on draft #111').draft_pr, 111, 'D2 old form');
  assert.equal(valueOf('continues in [#10600](https://x)').draft_pr, null, 'D3 [#N] with no draft word');
  assert.equal(valueOf('a draft #12 here').draft_pr, null, 'D4 neither form');
});

test('A the live fixture gives the dqw_parse_payload_md values', () => {
  const w = fieldWritesOf('issue_comment', {
    action: 'created', repository: { full_name: 'o/bh10592-a' },
    issue: { number: 7, pull_request: { url: 'x' } },
    comment: { id: 7234365074, user: { login: 'mergify[bot]' }, created_at: T, updated_at: T, body: LIVE },
  }, T, CHECKS_MAX);
  assert.equal(w.length, 1);
  const v = w[0].value;
  assert.equal(v.state, 'dequeued');
  assert.equal(v.draft_pr, 10600);
  assert.equal(v.run_id, 5001);
  assert.equal(v.left_sha, '9f73d20');
  assert.deepEqual(v.failing_checks, ['Pure-logic gate fixtures', 'Tests, traced (shard 14/16)']);
});

async function fresh(t) {
  t.mock.timers.enable({ apis: ['Date'], now: NOW_MS });
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  return { ...o, env: { DB: o.DB, HARNESS_SECRET: SECRET } };
}
async function api(env, method, path, body) {
  const res = await worker.fetch(new Request(`https://jobs.test${path}`, {
    method, headers: { 'content-type': 'application/json', authorization: `Bearer ${SECRET}` },
    ...(body !== undefined ? { body: JSON.stringify(body) } : {}),
  }), env);
  return { status: res.status, body: await res.json().catch(() => null) };
}
const note = (env, body) => api(env, 'POST', '/api/pr-record-notes', body);
const rowOf = (db, repo, n) => db.prepare('SELECT * FROM pr_records WHERE repo = ? AND number = ?').get(repo, n) || null;
const jsonOf = (db, repo, n, col) => { const r = rowOf(db, repo, n); return r && r[col] !== null ? JSON.parse(r[col]) : null; };
const openRecord = (env, repo, number, extra = {}) =>
  api(env, 'PUT', '/api/pr-records', { repo, number, source: 'fleet', at: ago(3600),
    fields: { state: 'open', head_sha: A, head_ref: `ticket/x-${number}`, base_ref: 'main', ...extra } });
const cmt = (id, createdAt, updatedAt, body) => ({ id, created_at: createdAt, updated_at: updatedAt, body, login: 'mergify[bot]' });

function assertLive(mq, id, createdAt, updatedAt) {
  assert.equal(mq.state, 'dequeued');
  assert.equal(mq.comment_id, id);
  assert.equal(mq.at, createdAt);
  assert.equal(mq.run_id, 5001, 'run_id is the run of the comment');
  assert.equal(mq.left_sha, '9f73d20');
  assert.equal(mq.draft_pr, 10600);
  assert.equal(mq.updated_at, updatedAt);
}

test('H1 a dequeued row with no run_id key heals from the note (PRR_MISS field:run_id)', async (t) => {
  const o = await fresh(t); if (!o) return;
  const repo = 'o/bh10592-h1';
  const r0 = await openRecord(o.env, repo, 5, { mergify_queue: { state: 'dequeued', code: 'CHECKS_FAILED', draft_pr: null,
    failing_checks: [], left_sha: null, comment_id: 7234365074, at: ago(600) } });
  assert.equal(r0.status, 200, JSON.stringify(r0.body));
  assert.equal('run_id' in jsonOf(o.db, repo, 5, 'mergify_queue'), false, 'the seeded row has no run_id key');
  const r = await note(o.env, { repo, number: 5, kind: 'mergify', at: ago(5), comment: cmt(7234365074, ago(600), ago(400), LIVE) });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.deepEqual(r.body, { written: 1, parsed: true });
  assertLive(jsonOf(o.db, repo, 5, 'mergify_queue'), 7234365074, ago(600), ago(400));
});

test('H2 a row with mergify_queue null gets the payload (PRR_MISS none)', async (t) => {
  const o = await fresh(t); if (!o) return;
  const repo = 'o/bh10592-h2';
  assert.equal((await openRecord(o.env, repo, 6)).status, 200);
  assert.equal(rowOf(o.db, repo, 6).mergify_queue, null);
  const r = await note(o.env, { repo, number: 6, kind: 'mergify', at: ago(5), comment: cmt(7234365075, ago(300), ago(200), LIVE) });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.deepEqual(r.body, { written: 1, parsed: true });
  assertLive(jsonOf(o.db, repo, 6, 'mergify_queue'), 7234365075, ago(300), ago(200));
});

test('H3 comment null on a row with no payload marks the row head', async (t) => {
  const o = await fresh(t); if (!o) return;
  const repo = 'o/bh10592-h3';
  await openRecord(o.env, repo, 7);
  const r = await note(o.env, { repo, number: 7, kind: 'mergify', at: ago(10), comment: null });
  assert.deepEqual(r.body, { written: 1, parsed: true });
  assert.deepEqual(jsonOf(o.db, repo, 7, 'gh_empty').mergify_queue, { sha: A, at: ago(10) });
  assert.equal(rowOf(o.db, repo, 7).mergify_queue, null);
});
