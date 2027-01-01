// BH-12116: the token of a lead-review machine (role lead) does the review of
// one repo, one PR and one full head, and nothing else. A fix-round machine
// (role build, key FXR-<id>-<ck8>) ends its own round. Every case drives the
// REAL worker.fetch on node:sqlite with the composed schema.
//   L1 its own row: claim, heartbeat, result; claim, release
//   L2 another PR      L3 another head      L4 another repo
//   L5 a row that another token holds, and a row that was reset
//   L6 a build token with an LR- key does none of it
//   L7 a fix round: finish and requeue      L8 another id, cap key, project
//   L9 fix-round claim, enqueue and adopt stay closed
//   L10 the other calls of a review machine
//   L11 a box works as before, and its start clears an old holder
//   L12 a bad lead token is 401; each role lookup is a key SEARCH
// In every "refused" case the same call passes for the right token, so a policy
// that refuses everything is red too.
import test, { mock } from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { mint } from './lib/machine-token.bh-11951.js';

const SECRET = 'tok-fixture-bh12116-harness';
const LEAD_SECRET = 'tok-fixture-bh12116-lead';
const FLEET = `Bearer ${SECRET}`;
const T0 = '2026-12-31T10:00:00Z';
const NOW_S = Date.parse(T0) / 1000;
mock.timers.enable({ apis: ['Date'], now: NOW_S * 1000 }); // the worker reads this clock too
const REPO = 'Acme/alpha-app';
const SHA = 'a'.repeat(40);
const TWIN = `aaaaaaaa${'c'.repeat(32)}`; // another head with the same first 8 hex
const REFUSED = 'not allowed for this machine token';
const sha = (s) => createHash('sha256').update(s).digest('hex');
// The holder name, written from the design and not from the code.
const holderOf = (tok) => `machine:${sha(tok).slice(0, 24)}`;
const raw = (c = {}) => mint({ p: 'alpha', k: 'LR-7-aaaaaaaa', r: 'lead', repo: REPO, head: SHA, iat: NOW_S, exp: NOW_S + 3600, ...c }, SECRET);
const LEAD = raw();
const OTHER = raw({ iat: NOW_S - 5 }); // the same review, another machine
const build = (k, p = 'alpha') => mint({ p, k, r: 'build', repo: REPO, iat: NOW_S, exp: NOW_S + 3600 }, SECRET);
// A failure names the call, never the token.
const said = ({ body, tok } = {}) => `${JSON.stringify(body ?? null)}${tok ? ' (another token)' : ''}`;
const reviewKey = (pr, head) => `lr-${pr}-${head.slice(0, 12)}`;

async function world(t) {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  const { db, DB } = o;
  const run = (sql, ...b) => db.prepare(sql).run(...b);
  const job = (id, project, ticket, kind = 'lead_review') => run(
    `INSERT INTO jobs (id, project, ticket_id, kind, box, stage, status, created_at, updated_at)
     VALUES (?, ?, ?, ?, 'pool-fixture', 'review', 'running', ?, ?)`, id, project, ticket, kind, T0, T0);
  job('job-own', 'alpha', reviewKey(7, SHA));
  const call = async (method, path, { body, tok = LEAD, auth = `Bearer ${tok}`, headers = {} } = {}) => {
    const init = { method, headers: { 'content-type': 'application/json', authorization: auth, ...headers } };
    if (method !== 'GET') init.body = JSON.stringify(body ?? {});
    const warn = console.warn;
    console.warn = () => {}; // a refusal logs one line; P11 of BH-11971 pins it
    let res;
    try {
      res = await worker.fetch(new Request(`https://jobs.test${path}`, init), { DB, HARNESS_SECRET: SECRET, LEAD_VERDICT_TOKEN: LEAD_SECRET });
    } finally { console.warn = warn; }
    const text = await res.text();
    let json = null; try { json = JSON.parse(text); } catch { /* not JSON */ }
    return { status: res.status, body: json, text };
  };
  const pass = async (method, path, o2, status = 200) => {
    const r = await call(method, path, o2);
    assert.equal(r.status, status, `${method} ${path} ${said(o2)}: ${r.text.slice(0, 300)}`);
    return r;
  };
  // The policy's own refusal, never a 403 of a handler.
  const refuse = async (method, path, o2) => {
    const r = await call(method, path, o2);
    assert.deepEqual([r.status, r.body && r.body.error], [403, REFUSED], `${method} ${path} ${said(o2)}: ${r.text.slice(0, 300)}`);
    return r;
  };
  const request = (id, { repo = REPO, pr = 7, head = SHA, holder = null } = {}) => run(
    `INSERT INTO lead_review_requests (id, repo, pr, head_sha, status, job_id, box, participant, heartbeat_at, created_at, updated_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
    id, repo, pr, head, holder ? 'running' : 'requested', holder ? 'job-own' : null, holder ? 'pool-fixture' : null, holder, holder ? T0 : null, T0, T0);
  const row = (id) => ({ ...db.prepare('SELECT status, job_id, participant, verdict FROM lead_review_requests WHERE id=?').get(id) });
  // Any lead-review call adds the columns that the schema file does not have.
  await pass('GET', '/api/lead-reviews', { auth: FLEET });
  return { db, run, job, call, pass, refuse, request, row };
}

const claimBody = { job_id: 'job-own', box: 'pool-fixture' };
const resultBody = (head = SHA) => ({ job_id: 'job-own', head_sha: head, outcome: 'done', verdict: 'MERGE' });
const verb = (id, v) => `/api/lead-reviews/${id}/${v}`;
const HELD = ['heartbeat', 'release', 'result'];

// The four calls on a row that is not the token's: the claim on a free row, and
// the other three on a row that names THIS token as its holder, so only the
// repo, the PR or the head can be the reason.
async function foreign(w, id, where) {
  w.request('lr-own');
  await w.pass('POST', verb('lr-own', 'claim'), { body: claimBody }); // not vacuous
  w.request(id, where);
  await w.refuse('POST', verb(id, 'claim'), { body: claimBody });
  assert.deepEqual(w.row(id), { status: 'requested', job_id: null, participant: null, verdict: null });
  w.run("UPDATE lead_review_requests SET status='running', job_id='job-own', participant=? WHERE id=?", holderOf(LEAD), id);
  for (const v of HELD) await w.refuse('POST', verb(id, v), { body: resultBody(where.head) });
  assert.deepEqual(w.row(id), { status: 'running', job_id: 'job-own', participant: holderOf(LEAD), verdict: null });
}

test('L1 a lead token does its own review from the claim to the result', async (t) => {
  const w = await world(t); if (!w) return;
  w.request('lr-own');
  await w.pass('POST', verb('lr-own', 'claim'), { body: claimBody });
  assert.equal(w.row('lr-own').participant, holderOf(LEAD), 'the row names the machine that holds it');
  await w.pass('POST', verb('lr-own', 'heartbeat'), { body: claimBody });
  // Given back and taken again by the same machine.
  await w.pass('POST', verb('lr-own', 'release'), { body: { job_id: 'job-own', detail: 'fixture' } });
  assert.deepEqual(w.row('lr-own'), { status: 'requested', job_id: null, participant: null, verdict: null });
  await w.pass('POST', verb('lr-own', 'claim'), { body: claimBody });
  await w.pass('POST', verb('lr-own', 'result'), { body: resultBody() });
  assert.deepEqual(w.row('lr-own'), { status: 'done', job_id: 'job-own', participant: holderOf(LEAD), verdict: 'MERGE' });
  // A retried post of the same result is answered with the sealed row.
  await w.pass('POST', verb('lr-own', 'result'), { body: resultBody() });
  // A job id in the claim must not name another project's job.
  const v = await world(t);
  v.request('lr-own');
  v.job('job-beta', 'beta', reviewKey(7, SHA));
  await v.refuse('POST', verb('lr-own', 'claim'), { body: { ...claimBody, job_id: 'job-beta' } });
  // Another project in the body, and a participant header, are refused.
  await v.refuse('POST', verb('lr-own', 'claim'), { body: { ...claimBody, project: 'beta' } });
  await v.refuse('POST', verb('lr-own', 'claim'), { body: claimBody, headers: { 'x-participant-token': 'tok-fixture-any' } });
});

test('L2 another PR is refused', async (t) => {
  const w = await world(t); if (!w) return;
  await foreign(w, 'lr-pr8', { pr: 8 });
  await w.refuse('POST', verb('lr-none', 'claim'), { body: claimBody });
});

test('L3 another head is refused, also one with the same first 8 hex', async (t) => {
  for (const head of ['b'.repeat(40), TWIN]) {
    const w = await world(t); if (!w) return;
    await foreign(w, 'lr-head', { head });
  }
});

test('L4 another repo is refused', async (t) => {
  const w = await world(t); if (!w) return;
  await foreign(w, 'lr-repo', { repo: 'Acme/beta-app' });
});

test('L5 only the machine that holds the row ends it', async (t) => {
  const w = await world(t); if (!w) return;
  w.request('lr-own');
  await w.pass('POST', verb('lr-own', 'claim'), { body: claimBody });
  // GET answers job_id, so the other machine knows it.
  for (const v of HELD) await w.refuse('POST', verb('lr-own', v), { tok: OTHER, body: resultBody() });
  assert.equal(w.row('lr-own').participant, holderOf(LEAD));
  // The other machine may ask for the claim. The handler answers: a live claim stands.
  await w.pass('POST', verb('lr-own', 'claim'), { tok: OTHER, body: { ...claimBody, job_id: 'job-other' } }, 409);
  // Not with the job id of the holder either: for a box that id is a re-claim.
  const start = { repo: REPO, pr: 7, head_sha: SHA, ...claimBody };
  await w.pass('POST', verb('lr-own', 'claim'), { tok: OTHER, body: claimBody }, 409);
  await w.pass('POST', '/api/lead-reviews/start', { tok: OTHER, body: start }, 409);
  assert.equal(w.row('lr-own').participant, holderOf(LEAD));
  // The holder may repeat both.
  await w.pass('POST', verb('lr-own', 'claim'), { body: claimBody });
  await w.pass('POST', '/api/lead-reviews/start', { body: start });
  await w.pass('POST', verb('lr-own', 'result'), { body: resultBody() });
  // A reset takes the row from the machine: its job is still a live job of this
  // head, so without this a second result would land through rebindResult.
  await w.pass('POST', verb('lr-own', 'reset'), { auth: FLEET, headers: { 'x-lead-verdict-token': LEAD_SECRET } });
  for (const v of HELD) await w.refuse('POST', verb('lr-own', v), { body: resultBody() });
  assert.deepEqual(w.row('lr-own'), { status: 'requested', job_id: null, participant: null, verdict: null });
});

test('L6 a build token does none of it, also with the key of a review', async (t) => {
  const w = await world(t); if (!w) return;
  w.request('lr-own');
  const start = { repo: REPO, pr: 7, head_sha: SHA, ...claimBody };
  for (const k of ['LR-7-aaaaaaaa', 'BH-1']) {
    const tok = build(k);
    await w.refuse('POST', verb('lr-own', 'claim'), { tok, body: claimBody });
    await w.refuse('POST', '/api/lead-reviews/start', { tok, body: start });
    w.run("UPDATE lead_review_requests SET status='running', job_id='job-own', participant=? WHERE id='lr-own'", holderOf(tok));
    for (const v of HELD) await w.refuse('POST', verb('lr-own', v), { tok, body: resultBody() });
    w.run("UPDATE lead_review_requests SET status='requested', job_id=NULL, participant=NULL WHERE id='lr-own'");
  }
  await w.pass('POST', '/api/lead-reviews/start', { body: start });
});

// ── fix rounds ────────────────────────────────────────────────────────────
const CAP = 'https://github.com/Acme/alpha-app/pull/7@fixture';
const CK8 = sha(CAP).slice(0, 8);
const BOX = 'box-fixture';
const round = (w, id, { project = 'alpha', cap = CAP } = {}) => w.run(
  `INSERT INTO fix_round_jobs (id, project, cap_key, box, args, status, attempt, claimed_by, claimed_at, enqueued_at, updated_at)
   VALUES (?, ?, ?, ?, '["a","b","c","d","e","f"]', 'claimed', 1, ?, ?, ?, ?)`, id, project, cap, BOX, BOX, T0, T0, T0);
const roundStatus = (w, id) => w.db.prepare('SELECT status FROM fix_round_jobs WHERE id=?').get(id).status;
const finish = (id) => ({ id, box: BOX, result: 'done' });

test('L7 a fix-round machine finishes and requeues its own round', async (t) => {
  for (const k of [`FXR-4971-${CK8}`, `FXR-4971-${CK8}-r2`]) {
    for (const [path, body, end] of [['finish', finish(4971), 'done'], ['requeue', { id: 4971, box: BOX }, 'queued']]) {
      const w = await world(t); if (!w) return;
      round(w, 4971);
      await w.pass('POST', `/api/fix-rounds/${path}`, { tok: build(k), body });
      assert.equal(roundStatus(w, 4971), end);
    }
  }
});

test('L8 another round, another cap key and another project are refused', async (t) => {
  const w = await world(t); if (!w) return;
  round(w, 4971);
  round(w, 4972, { cap: `${CAP}-2` });
  round(w, 4973, { project: 'beta' });
  // An earlier round of the same cap key: only the id tells it from the token's.
  round(w, 4970, { cap: 'other' });
  w.run("UPDATE fix_round_jobs SET status='adopted', cap_key=? WHERE id=4970", CAP);
  const own = build(`FXR-4971-${CK8}`);
  const lane = mint({ p: 'alpha', k: `FXR-4971-${CK8}`, r: 'lane', repo: REPO, iat: NOW_S, exp: NOW_S + 3600 }, SECRET);
  for (const path of ['finish', 'requeue']) {
    const post = (tok, id, more = {}) => w.refuse('POST', `/api/fix-rounds/${path}`, { tok, body: { ...finish(id), ...more } });
    await post(own, 4970);
    await post(own, 4972);
    await post(lane, 4971); // the pool gives role build to a fix round
    await post(own, 9999);
    await post(own, '4971');
    await post(own, 4971, { project: 'beta' });
    await post(build(`FXR-4971-${'0'.repeat(8)}`), 4971);
    await post(build(`FXR-9999-${CK8}`), 9999); // the key names a round that is not there
    await post(build(`FXR-4973-${CK8}`), 4973); // the row is another project's
    await post(build(`FXR-4971-${CK8}`, 'beta'), 4971);
    for (const k of ['BH-4971', `FXR-4971-${CK8}-x2`, `FXR-04971-${CK8}`]) await post(build(k), 4971);
  }
  for (const id of [4971, 4972, 4973]) assert.equal(roundStatus(w, id), 'claimed');
  await w.pass('POST', '/api/fix-rounds/finish', { tok: own, body: finish(4971) });
});

test('L9 a fix-round machine takes, adds and adopts no round', async (t) => {
  const w = await world(t); if (!w) return;
  round(w, 4971);
  const tok = build(`FXR-4971-${CK8}`);
  const closed = async () => {
    await w.refuse('POST', '/api/fix-rounds/claim', { tok, body: { box: BOX, id: 4971 } });
    await w.refuse('POST', '/api/fix-rounds', { tok, body: { project: 'alpha', box: BOX, cap_key: 'fixture', args: ['a', 'b', 'c', 'd', 'e', 'f'] } });
    await w.refuse('POST', '/api/fix-rounds/adopt', { tok, body: { id: 4971 } });
  };
  await closed();
  await w.pass('POST', '/api/fix-rounds/finish', { tok, body: finish(4971) });
  await closed(); // a done round is the one that adopt would take
  assert.equal(roundStatus(w, 4971), 'done');
});

test('L10 the other calls of a review machine, each on its own review only', async (t) => {
  const w = await world(t); if (!w) return;
  // start, for a worklist item with no request id; then the row is its own.
  const start = { repo: REPO, pr: 7, head_sha: SHA, ...claimBody };
  for (const other of [{ repo: 'Acme/beta-app' }, { pr: 8 }, { head_sha: TWIN }, { head_sha: undefined }]) {
    await w.refuse('POST', '/api/lead-reviews/start', { body: { ...start, ...other } });
  }
  // Another project's job, also with a blank that the handler trims, and a participant header.
  w.job('job-beta', 'beta', reviewKey(7, SHA));
  for (const job_id of ['job-beta', ' job-beta', 'job-beta ']) {
    await w.refuse('POST', '/api/lead-reviews/start', { body: { ...start, job_id } });
  }
  await w.refuse('POST', '/api/lead-reviews/start', { body: start, headers: { 'x-participant-token': 'tok-fixture-any' } });
  const { id } = (await w.pass('POST', '/api/lead-reviews/start', { body: start })).body.request;
  assert.equal(w.row(id).participant, holderOf(LEAD));
  await w.pass('POST', verb(id, 'heartbeat'), { body: claimBody });
  await w.pass('GET', `/api/lead-reviews/${id}`);

  // The ticket word: gate 52 replays a stored MERGE onto another PR of the ticket
  // key, so this token stores a BLOCK only.
  const word = { repo: REPO, ticket_key: 'BH-1', patch_fp: `v1-${'d'.repeat(64)}`, pr: 7, head_sha: SHA, verdict: 'BLOCK' };
  await w.pass('POST', '/api/lead-ticket-verdicts', { body: word });
  for (const other of [{ repo: 'Acme/beta-app' }, { pr: 8 }, { head_sha: TWIN },
    { verdict: 'MERGE' }, { verdict: 'MERGE-WITH-NOTES' }, { verdict: ' MERGE' }, { verdict: ['MERGE'] }, { verdict: undefined }]) {
    await w.refuse('POST', '/api/lead-ticket-verdicts', { body: { ...word, ...other } });
  }
  // The word of another PR's ticket: a MERGE does not replace its BLOCK.
  const theirs = { ...word, ticket_key: 'BH-999', patch_fp: `v1-${'e'.repeat(64)}` };
  await w.pass('POST', '/api/lead-ticket-verdicts', { auth: FLEET, body: { ...theirs, pr: 8, head_sha: 'b'.repeat(40) } });
  await w.refuse('POST', '/api/lead-ticket-verdicts', { body: { ...theirs, verdict: 'MERGE' } });
  const stored = await w.pass('GET', `/api/lead-ticket-verdicts?repo=${encodeURIComponent(REPO)}&ticket_key=BH-999&patch_fp=${theirs.patch_fp}&window_s=86400`, { auth: FLEET });
  assert.deepEqual([stored.body.row.pr, stored.body.row.verdict], [8, 'BLOCK']);

  // The review plan, with the queries of review-specialists.sh and review-ready.sh.
  const repo = encodeURIComponent(REPO);
  const plan = { repo: REPO, pr: 7, head_sha: SHA, project: 'alpha', mode: 'shadow',
    router: { status: 'done', reason: 'fixture' }, lenses: [{ lens: 'access', reason: 'fixture' }] };
  const lens = { repo: REPO, pr: 7, head_sha: SHA, lens: 'access' };
  await w.pass('GET', `/api/review-plan/context?repo=${repo}&pr=7&head=${SHA}&project=alpha&ticket=BH-1`);
  await w.pass('POST', '/api/review-plan', { body: plan });
  await w.pass('POST', '/api/review-plan/claim', { body: lens });
  await w.pass('POST', '/api/review-plan/result', { body: { ...lens, runs: 1, outcome: 'done', verdict: 'MERGE' } });
  await w.pass('GET', `/api/review-plan/ready?repo=${repo}&head=${SHA}&pr=7&project=alpha`);
  await w.pass('GET', `/api/review-plan?repo=${repo}&pr=7&head=${SHA}`);
  await w.pass('GET', `/api/review-plan?repo=${repo}&pr=7`); // _rsp_stored: the heads a lens was carried from
  for (const [path, body] of [['', plan], ['/claim', lens], ['/result', { ...lens, runs: 1, outcome: 'done', verdict: 'BLOCK' }]]) {
    for (const other of [{ repo: 'Acme/beta-app' }, { pr: 8 }, { head_sha: TWIN }]) {
      await w.refuse('POST', `/api/review-plan${path}`, { body: { ...body, ...other } });
    }
  }
  for (const path of ['/context', '/ready', '']) {
    for (const q of [`repo=Acme%2Fbeta-app&pr=7&head=${SHA}`, `repo=${repo}&pr=8&head=${SHA}`, `repo=${repo}&pr=7&head=${TWIN}`,
      `repo=${repo}&pr=7&pr=8&head=${SHA}`, `repo=${repo}&pr=7&head=${SHA}&head=${TWIN}`]) {
      await w.refuse('GET', `/api/review-plan${path}?${q}`);
    }
  }
  await w.refuse('GET', `/api/review-plan/owed?repo=${repo}&project=alpha`);

  // The base rows: cost, transcript, artifact, gate facts, lane wake.
  const cost = { project: 'alpha', line_no: 1, row_hash: 'h-fixture', session_id: 's', cost_usd: 1, ts: T0, stage: 'lead-review' };
  await w.pass('POST', '/api/metrics/cost-rows', { body: { box: 'b', rows: [cost] } });
  for (const project of ['beta', undefined]) {
    await w.refuse('POST', '/api/metrics/cost-rows', { body: { box: 'b', rows: [cost, { ...cost, project }] } });
  }
  await w.pass('POST', '/api/jobs/job-own/transcript', { body: { body: 'fixture transcript', phase_id: 1, attempt: 1 } });
  await w.pass('PUT', '/api/jobs/job-own/artifacts', { body: { artifact_kind: 'review_file', artifact_ref: 'review.md' } });
  const gate = { repo: REPO, number: 7, state: 'gate', since: 's1' };
  await w.pass('POST', '/api/pr-state-events', { body: { ...gate, reviewing_sha: SHA } }, 201);
  await w.refuse('POST', '/api/pr-state-events', { body: { ...gate, lead_verdict_word: 'MERGE' } });
  await w.pass('POST', '/api/wakes/lane', { body: { repo: REPO, kind: 'lead-land', key: 7, dedupe: 'pr7@fixture' } });

  // It reads back the transcript of its own review, for the report check.
  assert.equal((await w.pass('GET', '/api/jobs/job-own/transcripts')).body.transcripts.length, 1);
  assert.equal((await w.pass('GET', '/api/jobs/job-own/transcript?phase_id=1&attempt=1')).body.transcript.body, 'fixture transcript');
  w.job('job-build', 'alpha', 'BH-1', 'build');
  w.job('job-disguise', 'alpha', reviewKey(7, SHA), 'build');
  w.job('job-pr8', 'alpha', reviewKey(8, SHA));
  w.job('job-head', 'alpha', reviewKey(7, TWIN));
  for (const job of ['job-build', 'job-disguise', 'job-pr8', 'job-head', 'job-beta', 'job-none']) {
    await w.refuse('GET', `/api/jobs/${job}/transcripts`);
    await w.refuse('GET', `/api/jobs/${job}/transcript?phase_id=1&attempt=1`);
  }
  // A build token still reads none, not even of its own job.
  await w.refuse('GET', '/api/jobs/job-own/transcripts', { tok: build('LR-7-aaaaaaaa') });

  // Merge authority stays closed.
  await w.refuse('POST', '/api/review-disprove', { body: { repo: REPO, pr: 7, head_sha: SHA } });
  await w.refuse('GET', `/api/lead-protected-paths?repo=${repo}`);
  await w.refuse('POST', '/api/verdicts', { body: { repo: REPO, pr: 7, head_sha: SHA, verdict: 'MERGE', source: 'lead' } });
  await w.refuse('POST', '/api/lead-reviews', { body: { repo: REPO, pr: 7, head_sha: SHA } });
  for (const v of ['reset', 'promoted']) await w.refuse('POST', verb(id, v), { body: {} });
});

test('L11 a box reviews as before, and its start clears an old holder', async (t) => {
  const w = await world(t); if (!w) return;
  const start = { repo: REPO, pr: 7, head_sha: SHA, job_id: 'job-box', box: 'box-fixture' };
  w.request('lr-own');
  // A row that a machine left superseded still names that machine.
  w.run("UPDATE lead_review_requests SET status='superseded', participant=? WHERE id='lr-own'", holderOf(LEAD));
  await w.pass('POST', '/api/lead-reviews/start', { auth: FLEET, body: start });
  assert.deepEqual(w.row('lr-own'), { status: 'running', job_id: 'job-box', participant: null, verdict: null });
  await w.pass('POST', verb('lr-own', 'result'), { auth: FLEET, body: { ...resultBody(), job_id: 'job-box' } });
  w.request('lr-pr8', { pr: 8 });
  await w.pass('POST', verb('lr-pr8', 'claim'), { auth: FLEET, body: { job_id: 'job-box', box: 'box-fixture' } });
  assert.equal(w.row('lr-pr8').participant, null);
  await w.pass('POST', verb('lr-pr8', 'result'), { auth: FLEET, body: { ...resultBody(), job_id: 'job-box' } });
  assert.equal(w.row('lr-pr8').verdict, 'MERGE');
});

test('L12a a lead token names a repo, a full head and the key of that head', async (t) => {
  const w = await world(t); if (!w) return;
  const self = (tok) => w.call('GET', '/api/machine-token/self', { tok });
  const good = await self(LEAD);
  assert.deepEqual([good.status, good.body], [200, { p: 'alpha', k: 'LR-7-aaaaaaaa', r: 'lead', repo: REPO, head: SHA, iat: NOW_S, exp: NOW_S + 3600 }]);
  const bad = {
    'no repo': { repo: undefined }, 'no head': { head: undefined }, 'null head': { head: null },
    'a short head': { head: 'a'.repeat(39) }, 'a long head': { head: 'a'.repeat(41) }, 'an upper-case head': { head: 'A'.repeat(40) },
    'a head array': { head: [SHA] }, 'a head with a newline': { head: `${SHA}\n` },
    'a head of another key': { head: 'b'.repeat(40) },
    'a ticket key': { k: 'BH-1' }, 'a fix-round key': { k: 'FXR-7-aaaaaaaa' }, 'no pr': { k: 'LR--aaaaaaaa' }, 'pr 0': { k: 'LR-0-aaaaaaaa' },
    'pr 07': { k: 'LR-07-aaaaaaaa' }, '7 hex': { k: 'LR-7-aaaaaaa' }, '9 hex': { k: 'LR-7-aaaaaaaaa' }, 'a tail': { k: 'LR-7-aaaaaaaa-r1' },
    'a prefix': { k: 'xLR-7-aaaaaaaa' },
  };
  for (const [name, c] of Object.entries(bad)) assert.equal((await self(raw(c))).status, 401, name);
  // Only role lead has a head: another role's is signed and never trusted.
  assert.equal('head' in (await self(raw({ r: 'build' }))).body, false);
});

test('L12b each role lookup is a SEARCH on a key, never a SCAN', async (t) => {
  const w = await world(t); if (!w) return;
  const { ROLE_LOOKUPS } = await import('../src/lib/machine-token-roles.js');
  assert.ok(Object.keys(ROLE_LOOKUPS).length >= 2, 'the job read and the fix-round read');
  w.run(`INSERT INTO jobs (id, project, kind, box, stage, status, created_at, updated_at)
         WITH RECURSIVE s(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM s WHERE n<5000)
         SELECT 'bulk-'||n, 'beta', 'build', 'b', 'plan', 'done', '${T0}', '${T0}' FROM s`);
  w.run(`INSERT INTO fix_round_jobs (project, cap_key, box, args, status, enqueued_at, updated_at)
         SELECT 'beta', id, 'b', '[]', 'adopted', '${T0}', '${T0}' FROM jobs WHERE id LIKE 'bulk-%'`);
  w.run('ANALYZE');
  for (const [name, sql] of Object.entries(ROLE_LOOKUPS)) {
    const plan = w.db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all('1').map((r) => r.detail);
    assert.ok(plan.length && plan.every((d) => /^SEARCH .*(PRIMARY KEY|sqlite_autoindex)/.test(d)), `${name}: ${plan.join(' | ')}`);
  }
});
