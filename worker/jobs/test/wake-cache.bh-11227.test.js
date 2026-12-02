// BH-11227 (BH-9452.1, part of #9452): a GitHub delivery of a watched event
// that wakes no lane records ONE `wakes` row of kind `cache`, keyed like the
// event's own object. The gh shim (bin/lib/gh-cache.sh ghc_wake_sync) reads it
// through GET /api/wakes?since= and expires the object's entries. The claim
// (POST /api/wakes/claim, bin/wake-loop.sh) never returns it, so no lane is
// woken more than before. Retention (POST /api/wakes/prune) deletes it by age.
//
//   M1-M6  wakeOfCache, the pure mapping (src/lib/wake-of-cache.js)
//   R1-R8  signed deliveries through the REAL worker.fetch on node:sqlite
//   C1-C4  the claim never hands out a `cache` row; EXPLAIN at volume
//   P1-P2  prune and the GET since= read
//
// No network: fixture payloads, a fixture HMAC secret, a mocked clock. Each
// case opens its own in-memory DB.
import test from 'node:test';
import assert from 'node:assert/strict';
import { createHmac } from 'node:crypto';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { openVolumeDb, capturingD1, plan, fullScans } from './lib/d1-volume.bh-6727.js';

const SECRET = 'tok-fixture-bh11227';
const GH = 'gh-fixture-bh11227';
const NOW_MS = Date.parse('2026-12-01T10:00:05Z');
const SHA = 'abcdef0123456789abcdef0123456789abcdef01';
const REPO = 'o/bh11227';

// D41: the module under test, by its relative path. Loaded per case so a
// missing module fails each case on its own line.
const mod = () => import('../src/lib/wake-of-cache.js');

async function fresh(t, hooks = {}) {
  t.mock.timers.enable({ apis: ['Date'], now: NOW_MS });
  const o = await openDb(hooks);
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  return { ...o, env: { DB: o.DB, HARNESS_SECRET: SECRET, GITHUB_WEBHOOK_SECRET: GH } };
}
let dn = 0;
async function hook(env, event, payload) {
  const body = JSON.stringify(payload);
  dn += 1;
  const headers = {
    'content-type': 'application/json', 'x-github-event': event, 'x-github-delivery': `dlv-11227-${dn}`,
    'x-hub-signature-256': 'sha256=' + createHmac('sha256', GH).update(body).digest('hex'),
  };
  const res = await worker.fetch(new Request('https://jobs.test/webhooks/github', { method: 'POST', headers, body }), env);
  return { status: res.status, body: await res.json().catch(() => null) };
}
async function api(env, method, path, body) {
  const res = await worker.fetch(new Request(`https://jobs.test${path}`, {
    method, headers: { 'content-type': 'application/json', authorization: `Bearer ${SECRET}` },
    ...(body !== undefined ? { body: JSON.stringify(body) } : {}),
  }), env);
  return { status: res.status, body: await res.json().catch(() => null) };
}
const wakes = (db, kind) => db.prepare(
  `SELECT repo, kind, key, event, minute FROM wakes${kind ? ' WHERE kind = ?' : ''} ORDER BY id`,
).all(...(kind ? [kind] : [])).map((r) => ({ ...r }));
const pr = (n, o = {}) => ({
  number: n, state: 'open', title: `T${n}`, updated_at: '2026-12-01T09:59:00Z',
  head: { sha: SHA, ref: 'ticket/x' }, base: { ref: 'main' }, ...o,
});
const prEv = (action, n = 7, o = {}) => ({ action, number: n, repository: { full_name: REPO }, pull_request: pr(n), ...o });

// ── M. the mapping ─────────────────────────────────────────────────────────
test('M1 pull_request actions that wake no lane map to a cache row keyed on the number', async () => {
  const { wakeOfCache } = await mod();
  for (const action of ['edited', 'unlabeled', 'assigned', 'converted_to_draft']) {
    assert.deepEqual(wakeOfCache('pull_request', { action, number: 7 }), { kind: 'cache', key: '7' }, action);
  }
  assert.deepEqual(wakeOfCache('pull_request', { action: 'labeled', label: { name: 'bug' }, number: 7 }), { kind: 'cache', key: '7' });
  assert.deepEqual(wakeOfCache('pull_request', { action: 'edited', pull_request: { number: 8 } }), { kind: 'cache', key: '8' });
  assert.deepEqual(wakeOfCache('pull_request_review', { action: 'submitted', pull_request: { number: 9 } }), { kind: 'cache', key: '9' });
});

test('M2 issue_comment and issues map to the issue number', async () => {
  const { wakeOfCache } = await mod();
  assert.deepEqual(wakeOfCache('issue_comment', { action: 'deleted', issue: { number: 7, pull_request: {} } }), { kind: 'cache', key: '7' });
  assert.deepEqual(wakeOfCache('issue_comment', { action: 'deleted', issue: { number: 9 } }), { kind: 'cache', key: '9' });
  assert.deepEqual(wakeOfCache('issues', { action: 'unlabeled', issue: { number: 9 } }), { kind: 'cache', key: '9' });
});

test('M3 check_run, check_suite, workflow_run and status map to the lowercase head sha', async () => {
  const { wakeOfCache } = await mod();
  const up = SHA.toUpperCase();
  assert.deepEqual(wakeOfCache('check_run', { action: 'created', check_run: { head_sha: up } }), { kind: 'cache', key: SHA });
  assert.deepEqual(wakeOfCache('check_suite', { action: 'requested', check_suite: { head_sha: SHA } }), { kind: 'cache', key: SHA });
  assert.deepEqual(wakeOfCache('workflow_run', { action: 'requested', workflow_run: { head_sha: SHA } }), { kind: 'cache', key: SHA });
  assert.deepEqual(wakeOfCache('status', { state: 'pending', sha: up }), { kind: 'cache', key: SHA });
});

test('M4 an invalid key gives null', async () => {
  const { wakeOfCache } = await mod();
  for (const n of [0, -1, 'abc', 1e9, 1.5, null, undefined]) {
    assert.equal(wakeOfCache('pull_request', { action: 'edited', number: n }), null, String(n));
  }
  for (const s of ['xyz', 'abcdef', '', 'g'.repeat(40), 'a'.repeat(65)]) {
    assert.equal(wakeOfCache('check_run', { action: 'created', check_run: { head_sha: s } }), null, s);
  }
  assert.equal(wakeOfCache('issue_comment', { action: 'deleted' }), null);
});

test('M5 events outside the watched list give null', async () => {
  const { wakeOfCache, WAKE_CACHE_EVENTS } = await mod();
  assert.deepEqual([...WAKE_CACHE_EVENTS].sort(), ['check_run', 'check_suite', 'issue_comment', 'issues',
    'pull_request', 'pull_request_review', 'status', 'workflow_run']);
  for (const e of ['push', 'deployment_status', 'repository', 'ping', 'merge_group', '', 'constructor', '__proto__']) {
    assert.equal(wakeOfCache(e, { action: 'x', number: 7, sha: SHA, after: SHA }), null, e);
  }
});

test('M6 never throws on a junk payload', async () => {
  const { wakeOfCache } = await mod();
  for (const p of [null, undefined, 'str', [], [1], 42, { pull_request: 'x', issue: 5, check_run: [] }]) {
    for (const e of ['pull_request', 'issue_comment', 'check_run', 'status', 'workflow_run']) {
      assert.equal(wakeOfCache(e, p), null, `${e} ${JSON.stringify(p)}`);
    }
  }
});

// ── R. the receiver ────────────────────────────────────────────────────────
test('R1 a signed pull_request.edited answers as before and writes ONE cache row', async (t) => {
  const o = await fresh(t); if (!o) return;
  const r = await hook(o.env, 'pull_request', prEv('edited'));
  assert.equal(r.status, 202);
  // The response fields the no-wake exit owns: unchanged, and no wake claimed.
  assert.equal(r.body.ok, true);
  assert.equal(r.body.ignored, 'pull_request');
  assert.equal(r.body.wake, undefined);
  assert.deepEqual(wakes(o.db), [{ repo: REPO, kind: 'cache', key: '7', event: 'pull_request.edited', minute: '2026-12-01T10:00:00Z' }]);
});

test('R2 issue_comment.deleted and check_run.created write a cache row each', async (t) => {
  const o = await fresh(t); if (!o) return;
  assert.equal((await hook(o.env, 'issue_comment', {
    action: 'deleted', repository: { full_name: REPO }, issue: { number: 9 }, comment: { id: 5 },
  })).status, 202);
  assert.equal((await hook(o.env, 'check_run', {
    action: 'created', repository: { full_name: REPO }, check_run: { head_sha: SHA, name: 'ci' },
  })).status, 202);
  assert.deepEqual(wakes(o.db).map((w) => [w.kind, w.key, w.event]), [
    ['cache', '9', 'issue_comment.deleted'],
    ['cache', SHA, 'check_run.created'],
  ]);
});

test('R3 the PR record of a pull_request.edited is still written', async (t) => {
  const o = await fresh(t); if (!o) return;
  await hook(o.env, 'pull_request', prEv('edited', 7, { pull_request: pr(7, { title: 'renamed' }) }));
  const row = o.db.prepare('SELECT title FROM pr_records WHERE repo = ? AND number = 7').get(REPO);
  assert.equal(row && row.title, 'renamed');
  assert.equal(wakes(o.db, 'cache').length, 1);
});

test('R4 a delivery that already writes a lane row writes no cache row', async (t) => {
  const o = await fresh(t); if (!o) return;
  await hook(o.env, 'pull_request', prEv('synchronize', 7));
  await hook(o.env, 'pull_request', prEv('labeled', 8, { label: { name: 'queued' } }));
  await hook(o.env, 'issue_comment', { action: 'created', repository: { full_name: REPO }, issue: { number: 9 }, comment: { id: 1 } });
  await hook(o.env, 'check_run', { action: 'completed', repository: { full_name: REPO }, check_run: { head_sha: SHA } });
  assert.deepEqual(wakes(o.db).map((w) => [w.kind, w.key]), [['pr', '7'], ['pr', '8'], ['issue', '9'], ['checks', SHA]]);
});

test('R5 an event outside the list, or a junk key, writes no row', async (t) => {
  const o = await fresh(t); if (!o) return;
  assert.equal((await hook(o.env, 'push', { ref: 'refs/heads/feature', after: SHA, repository: { full_name: REPO, default_branch: 'main' } })).status, 202);
  assert.equal((await hook(o.env, 'deployment_status', { deployment_status: { state: 'pending' }, repository: { full_name: REPO } })).status, 202);
  assert.equal((await hook(o.env, 'pull_request', prEv('edited', 0, { pull_request: undefined }))).status, 202);
  assert.equal((await hook(o.env, 'check_run', { action: 'created', repository: { full_name: REPO }, check_run: { head_sha: 'xyz' } })).status, 202);
  assert.equal((await hook(o.env, 'pull_request', { action: 'edited', number: 7 })).status, 202);
  assert.deepEqual(wakes(o.db), []);
});

test('R6 a D1 fault on the cache INSERT leaves the status and body as R1', async (t) => {
  let faults = 0;
  const o = await fresh(t, {
    beforeRun(sql, binds) {
      if (/INSERT INTO wakes/.test(sql) && binds[1] === 'cache') { faults += 1; throw new Error('D1_ERROR: overloaded'); }
    },
  });
  if (!o) return;
  t.mock.method(console, 'warn', () => {});
  const r = await hook(o.env, 'pull_request', prEv('edited'));
  assert.equal(faults, 1, 'the cache INSERT ran and faulted');
  assert.equal(r.status, 202);
  // The response fields the no-wake exit owns: unchanged, and no wake claimed.
  assert.equal(r.body.ok, true);
  assert.equal(r.body.ignored, 'pull_request');
  assert.equal(r.body.wake, undefined);
  assert.deepEqual(wakes(o.db), []);
});

test('R7 the minute dedupe: one pr row keeps the first event; two cache deliveries give one row', async (t) => {
  const o = await fresh(t); if (!o) return;
  await hook(o.env, 'pull_request_review', { action: 'submitted', repository: { full_name: REPO }, pull_request: pr(7), review: { id: 1, state: 'approved', user: { login: 'x' } } });
  await hook(o.env, 'pull_request', prEv('synchronize', 7));
  await hook(o.env, 'pull_request', prEv('edited', 7));
  await hook(o.env, 'pull_request', prEv('assigned', 7));
  assert.deepEqual(wakes(o.db).map((w) => [w.kind, w.key, w.event]), [
    ['pr', '7', 'pull_request_review.submitted'],
    ['cache', '7', 'pull_request.edited'],
  ]);
});

test('R8 a fleet App self-echo of a waking action writes no cache row (BH-9934 stays rowless)', async (t) => {
  const o = await fresh(t); if (!o) return;
  o.env.HARNESS_SELF_APPS = 'cromford';
  const bot = { login: 'cromford[bot]', type: 'Bot' };
  const r = await hook(o.env, 'pull_request', prEv('labeled', 7, { label: { name: 'queued' }, sender: bot }));
  assert.equal(r.status, 202, JSON.stringify(r.body));
  assert.equal(r.body.ignored, 'self-app');
  assert.deepEqual(wakes(o.db), []);
  // control: a self-echo of an action that wakes nothing still writes its cache row (A5)
  await hook(o.env, 'pull_request', prEv('labeled', 8, { label: { name: 'bug' }, sender: bot }));
  assert.deepEqual(wakes(o.db).map((w) => [w.kind, w.key]), [['cache', '8']]);
});

// ── C. the claim ───────────────────────────────────────────────────────────
function seed(db, rows) {
  const ins = db.prepare('INSERT INTO wakes (repo, kind, key, event, minute, at) VALUES (?,?,?,?,?,?) RETURNING id');
  return rows.map(([repo, kind, key], i) => Number(ins.get(repo, kind, key, `${kind}.e`, `2026-12-01T10:0${i}:00Z`, '2026-12-01T10:00:00Z').id));
}

test('C1 a repo claim returns pr and checks rows, never a cache row, and claims none for it', async (t) => {
  const o = await fresh(t); if (!o) return;
  const [p, c, k] = seed(o.db, [[REPO, 'pr', '7'], [REPO, 'cache', '7'], [REPO, 'checks', SHA]]);
  const r = await api(o.env, 'POST', '/api/wakes/claim', { box: 'boxc1', repos: [REPO], limit: 50 });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.deepEqual(r.body.wakes.map((w) => [w.id, w.kind]), [[p, 'pr'], [k, 'checks']]);
  const claimed = o.db.prepare('SELECT wake_id FROM wake_claims WHERE box = ? ORDER BY wake_id').all('boxc1').map((x) => Number(x.wake_id));
  assert.deepEqual(claimed, [p, k]);
  assert.ok(!claimed.includes(c));
});

test('C2 the hub claim by kind never returns a cache row', async (t) => {
  const o = await fresh(t); if (!o) return;
  const [p] = seed(o.db, [[REPO, 'pr', '7'], ['o/other', 'cache', '9'], [REPO, 'cache', SHA]]);
  const r = await api(o.env, 'POST', '/api/wakes/claim', { box: 'hubc2', repos: [], kinds_all_repos: ['pr', 'checks', 'lead-land', 'cache'], limit: 50 });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.deepEqual(r.body.wakes.map((w) => [w.id, w.kind]), [[p, 'pr']]);
});

test('C3 a claim below the limit answers scanned_top = MAX(id) when the top row is cache', async (t) => {
  const o = await fresh(t); if (!o) return;
  const ids = seed(o.db, [[REPO, 'pr', '7'], [REPO, 'cache', '7'], [REPO, 'cache', '8']]);
  const r = await api(o.env, 'POST', '/api/wakes/claim', { box: 'boxc3', repos: [REPO], limit: 50 });
  assert.equal(r.status, 200);
  assert.equal(r.body.scanned_top, ids[2]);
  assert.deepEqual(r.body.wakes.map((w) => w.id), [ids[0]]);
});

test('C4 the claim plan at volume still SEARCHes both indexes and never SCANs wakes', async (t) => {
  const vol = await openVolumeDb(20000 / 206176);
  if (!vol) return t.skip('node:sqlite unavailable');
  const ins = vol.db.prepare('INSERT INTO wakes (repo, kind, key, event, minute, at) VALUES (?,?,?,?,?,?)');
  for (let i = 0; i < 2000; i++) ins.run(`o/alpha`, 'cache', String(i), 'pull_request.edited', '2026-12-01T10:00:00Z', '2026-12-01T10:00:00Z');
  const n = Number(vol.db.prepare('SELECT COUNT(*) n FROM wakes').get().n);
  assert.ok(n >= 20000, `seeded ${n} rows`);
  const log = [];
  const res = await worker.fetch(new Request('https://jobs.test/api/wakes/claim', {
    method: 'POST',
    headers: { authorization: `Bearer ${SECRET}`, 'content-type': 'application/json' },
    body: JSON.stringify({ box: 'boxc4', repos: ['O/Alpha'], kinds_all_repos: ['lead-land'], limit: 50 }),
  }), { DB: capturingD1(vol.db, log), HARNESS_SECRET: SECRET });
  const body = await res.json();
  assert.equal(res.status, 200);
  assert.ok(body.wakes.every((w) => w.kind !== 'cache'));
  const hit = log.filter((r) => /SELECT \* FROM wakes WHERE id >/.test(r.sql));
  assert.equal(hit.length, 1);
  assert.match(hit[0].sql, /kind <> 'cache'/);
  const lines = plan(vol.db, hit[0].sql, ...hit[0].binds);
  assert.ok(lines.some((l) => /idx_wakes_repo_lc_id/.test(l)), lines.join(' | '));
  assert.ok(lines.some((l) => /idx_wakes_kind_id/.test(l)), lines.join(' | '));
  assert.deepEqual(fullScans(lines, ['wakes']), [], lines.join(' | '));
  vol.db.close();
});

// ── P. retention and the shim's read ───────────────────────────────────────
test('P1 prune deletes a cache row older than the window and keeps a new one', async (t) => {
  const o = await fresh(t); if (!o) return;
  const ins = o.db.prepare('INSERT INTO wakes (repo, kind, key, event, minute, at) VALUES (?,?,?,?,?,?)');
  ins.run(REPO, 'cache', '7', 'pull_request.edited', '2026-10-01T10:00:00Z', '2026-10-01T10:00:00Z');
  ins.run(REPO, 'cache', '8', 'pull_request.edited', '2026-11-30T10:00:00Z', '2026-11-30T10:00:00Z');
  const r = await api(o.env, 'POST', '/api/wakes/prune', { days: 30 });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.deepEqual(wakes(o.db).map((w) => w.key), ['8']);
});

test('P2 GET /api/wakes?since=0 returns a cache row written by a delivery, with its event', async (t) => { // determinism: ok since= is a wake-id cursor, not a time window
  const o = await fresh(t); if (!o) return;
  await hook(o.env, 'pull_request', prEv('edited', 12));
  const r = await api(o.env, 'GET', '/api/wakes?since=0'); // determinism: ok since= is a wake-id cursor (0 = from the first row), no clock read
  assert.equal(r.status, 200);
  const rows = r.body.wakes.map((w) => ({ repo: w.repo, kind: w.kind, key: w.key, event: w.event }));
  assert.deepEqual(rows, [{ repo: REPO, kind: 'cache', key: '12', event: 'pull_request.edited' }]);
});
