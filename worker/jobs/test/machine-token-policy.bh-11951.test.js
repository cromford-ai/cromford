// BH-11971 (BH-11951.1): what a one-project machine token may do. Every case
// drives the REAL worker.fetch on node:sqlite with the composed schema.
//   P1 query bind      P2 body bind       P3 rows bind     P4 job, phase, guard
//   P5 ledger keys     P6 repo binds      P7 lead reviews: no forged verdict
//   P8 settings, flags, routing, shared   P9 the closed list
//   P10 ids that name another project's row    P11 the log line
//   P12 the fleet bearer, a random bearer and the suite ledger are as before
//   P13 each lookup is a SEARCH on a primary key
//   P14 the relay       P15 every row names a real route
//   P16 every call a builder can reach has a row or a reason
//   P17 a transcript write on its own job (BH-11972)
//   P18 cost rows of its own project, read (BH-11972)
import test, { mock } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import worker, { ROUTES } from '../src/index.js';
import { POLICY, LOOKUPS } from '../src/lib/machine-token-policy.js';
import { credentialClass } from '../src/lib/suite-results.js';
import { matcherSignature } from '../src/lib/router.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { mint } from './lib/machine-token.bh-11951.js';
import { builderCalls } from './lib/builder-calls.bh-11951.js';

const SECRET = 'tok-fixture-bh11951-harness';
const FLEET = `Bearer ${SECRET}`;
const PART = 'tok-fixture-participant';
const PART2 = 'tok-fixture-participant-two';
const T0 = '2026-12-28T10:00:00Z';
const NOW_S = Date.parse(T0) / 1000;
mock.timers.enable({ apis: ['Date'], now: NOW_S * 1000 }); // the worker reads this clock too
const SHA = 'a'.repeat(40);
const REFUSED = 'not allowed for this machine token';
const token = (p = 'alpha', c = {}) => mint({ p, k: 'BH-1', r: 'build', iat: NOW_S, exp: NOW_S + 3600, ...c }, SECRET);

async function world(t) {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  const { db, DB } = o;
  const run = (sql, ...b) => db.prepare(sql).run(...b);
  for (const [p, repo] of [['alpha', 'Acme/alpha-app'], ['beta', 'Acme/beta-app']]) {
    run(projectInsert(db), ...projectValues(db, p, repo));
    run(`INSERT INTO jobs (id, project, ticket_id, kind, box, stage, status, created_at, updated_at)
         VALUES (?, ?, 'BH-1', 'build', 'box-fixture', 'execute', 'running', ?, ?)`, `job-${p}`, p, T0, T0);
    run("INSERT INTO job_phases (id, job_id, phase, status, started_at) VALUES (?, ?, 'plan', 'running', ?)", p === 'alpha' ? 1 : 2, `job-${p}`, T0);
    run("INSERT INTO call_guard (call_id, project, stage, fp, status, at) VALUES (?, ?, 'review', 'fp', 'claimed', ?)", `call-${p}`, p, T0);
    run("INSERT INTO build_queue (project, ticket_key, status, enqueued_at, updated_at) VALUES (?, 'BH-1', 'queued', ?, ?)", p, T0, T0);
    run(`INSERT INTO lead_review_requests (id, repo, pr, head_sha, status, created_at, updated_at)
         VALUES (?, ?, 7, ?, 'requested', ?, ?)`, `lr-${p}`, repo, SHA, T0, T0);
    run("INSERT INTO alerts (id, project, line, severity, first_seen, last_seen) VALUES (?, ?, 'x', 'warn', ?, ?)", `al-${p}`, p, T0, T0);
  }
  for (const [name, tok] of [['mac-one', PART], ['mac-two', PART2]]) {
    run(`INSERT INTO participant_machines (id, name, requested_roles, granted_roles, token_sha256, status, requested_at)
         VALUES (?, ?, '["lead-review"]', '["lead-review"]', ?, 'approved', ?)`, `pm-${name}`, name, createHash('sha256').update(tok).digest('hex'), T0);
  }
  const call = async (method, path, { body, auth = `Bearer ${token()}`, headers = {}, env = {} } = {}) => {
    const init = { method, headers: { 'content-type': 'application/json', authorization: auth, ...headers } };
    if (method !== 'GET') init.body = typeof body === 'string' ? body : JSON.stringify(body ?? {});
    const warns = [], orig = console.warn;
    console.warn = (...a) => { warns.push(a.join(' ')); };
    let res;
    try { res = await worker.fetch(new Request(`https://jobs.test${path}`, init), { DB, HARNESS_SECRET: SECRET, ...env }); } finally { console.warn = orig; }
    const text = await res.text();
    let json = null; try { json = JSON.parse(text); } catch { /* not JSON */ }
    return { status: res.status, body: json, text, warns: warns.filter((w) => w.includes('machine-token')) };
  };
  // pass: the policy let it through, so the real route answered (any status of its own).
  const pass = async (method, path, o2, status) => {
    const r = await call(method, path, o2);
    assert.notEqual(r.body && r.body.error, REFUSED, `${method} ${path} ${JSON.stringify(o2 || {})} was refused`);
    if (status) assert.equal(r.status, status, `${method} ${path}: ${r.text}`);
    return r;
  };
  const refuse = async (method, path, o2) => {
    const r = await call(method, path, o2);
    assert.equal(r.status, 403, `${method} ${path} ${JSON.stringify(o2 || {})}: ${r.status} ${r.text.slice(0, 200)}`);
    assert.deepEqual(r.body, { error: REFUSED });
    assert.equal(r.warns.length, 1, 'one log line per refusal');
    return r;
  };
  return { db, DB, run, call, pass, refuse };
}
// registry_projects has NOT NULL columns this suite does not care about: fill them.
const projectCols = (db) => db.prepare('PRAGMA table_info(registry_projects)').all()
  .filter((c) => c.name === 'project' || c.name === 'repo' || (c.notnull && c.dflt_value === null));
const projectInsert = (db) => { const c = projectCols(db); return `INSERT INTO registry_projects (${c.map((x) => x.name).join(',')}) VALUES (${c.map(() => '?').join(',')})`; };
const projectValues = (db, p, repo) => projectCols(db).map((c) => (c.name === 'project' ? p : c.name === 'repo' ? repo : /INT|REAL/i.test(c.type) ? 0 : 'x'));

test('P1 query bind: exactly one project, exactly p', async (t) => {
  const w = await world(t); if (!w) return;
  const r = await w.pass('GET', '/api/queue?project=alpha', {}, 200);
  assert.deepEqual(r.body.queue.map((q) => q.project), ['alpha']);
  await w.pass('GET', '/api/queue?project=%61lpha', {}, 200);
  for (const q of ['?project=beta', '?project=alpha2', '?project=ALPHA', '', '?project=', '?project=alpha&project=beta',
    '?project=beta&project=alpha', '?project=alpha&project=alpha', '?project=alph%62', '?project=alpha%20', '?project=%20alpha']) {
    await w.refuse('GET', `/api/queue${q}`);
  }
  for (const p of ['jobs', 'artifacts', 'machines', 'merge-queue', 'preplans', 'call-guard', 'route-shadow', 'metrics/llm-spend']) {
    await w.pass('GET', `/api/${p}?project=alpha`);
    await w.refuse('GET', `/api/${p}?project=beta`);
    await w.refuse('GET', `/api/${p}`);
  }
});

test('P2 body bind: the body names p, and a query that disagrees is refused', async (t) => {
  const w = await world(t); if (!w) return;
  await w.pass('POST', '/api/queue', { body: { project: 'alpha', key: 'BH-2' } }, 201);
  const n = () => w.db.prepare("SELECT COUNT(*) AS n FROM build_queue WHERE project<>'alpha'").get().n;
  const before = n();
  for (const body of [{ project: 'beta', key: 'BH-2' }, { project: ['alpha'], key: 'BH-2' }, { project: { a: 1 }, key: 'x' },
    { project: ' alpha', key: 'BH-2' }, { key: 'BH-2' }, { project: null, key: 'x' }, '{not json', 'null', '[]', '"alpha"']) {
    await w.refuse('POST', '/api/queue', { body });
  }
  await w.refuse('POST', '/api/queue?project=alpha', { body: { project: 'beta', key: 'BH-3' } });
  await w.refuse('POST', '/api/queue?project=beta', { body: { project: 'alpha', key: 'BH-3' } });
  await w.refuse('PATCH', '/api/queue', { body: { project: 'beta', key: 'BH-1', status: 'done' } });
  await w.refuse('POST', '/api/queue/claim', { body: { project: 'beta', box: 'b' } });
  assert.equal(n(), before, 'nothing was written for another project');
  assert.equal(w.db.prepare("SELECT status FROM build_queue WHERE project='beta'").get().status, 'queued');
});

test('P3 rows bind: every row names p', async (t) => {
  const w = await world(t); if (!w) return;
  const row = (project) => ({ project, row_hash: `h-${project}`, session_id: 's', cost_usd: 1, ts: T0, stage: 'plan' });
  await w.pass('POST', '/api/cost/live', { body: { box: 'b', rows: [row('alpha'), row('alpha')] } }, 200);
  for (const path of ['/api/cost/live', '/api/metrics/cost-rows']) {
    await w.pass('POST', path, { body: { box: 'b', rows: [row('alpha')] } });
    for (const rows of [[row('alpha'), row('beta')], [], [{ row_hash: 'h', session_id: 's' }], [null], 'alpha', undefined]) {
      await w.refuse('POST', path, { body: { box: 'b', rows } });
    }
    await w.refuse('POST', path, { body: { box: 'b', project: 'beta', rows: [row('alpha')] } });
  }
  // A batch on a body-bound route cannot carry a foreign row either.
  await w.refuse('PUT', '/api/triage-state', { body: { project: 'alpha', rows: [{ key: 'BH-1', project: 'beta' }] } });
});

test('P4 job, phase and guard binds go through the primary key', async (t) => {
  const w = await world(t); if (!w) return;
  const art = { artifact_kind: 'plan_file', artifact_ref: 'plan.md' };
  await w.pass('PUT', '/api/jobs/job-alpha/artifacts', { body: art }, 200);
  await w.pass('PUT', '/api/jobs/job%2Dalpha/artifacts', { body: art }, 200);
  for (const id of ['job-beta', 'job-unknown', '%E0%A4%A']) {
    await w.refuse('PUT', `/api/jobs/${id}/artifacts`, { body: art });
    await w.refuse('PATCH', `/api/jobs/${id}`, { body: { stage: 'review' } });
    for (const c of ['events', 'heartbeat', 'retry', 'phases', 'phases/close']) await w.refuse('POST', `/api/jobs/${id}/${c}`, { body: { actor: 'x' } });
  }
  await w.refuse('PUT', '/api/jobs/job-alpha/artifacts', { body: { ...art, project: 'beta' } });
  await w.pass('POST', '/api/jobs/job-alpha/events', { body: { actor: 'x' } }, 201);
  await w.pass('PATCH', '/api/phases/1', { body: { status: 'done' } });
  for (const id of [2, 99]) await w.refuse('PATCH', `/api/phases/${id}`, { body: { status: 'done' } });
  await w.pass('POST', '/api/call-guard/settle', { body: { call_id: 'call-alpha', outcome: 'ok' } }, 200);
  for (const call_id of ['call-beta', 'call-none', undefined, ['call-alpha'], 'x'.repeat(129)]) {
    await w.refuse('POST', '/api/call-guard/settle', { body: { call_id, outcome: 'ok' } });
  }
  for (const c of ['take', 'settle']) {
    await w.pass('POST', `/api/steer/${c}`, { body: { job_id: 'job-alpha', ids: [1], read: true } }, 200);
    for (const job_id of ['job-beta', 'nope', undefined]) await w.refuse('POST', `/api/steer/${c}`, { body: { job_id, ids: [1], read: true } });
  }
  assert.equal(w.db.prepare("SELECT status FROM call_guard WHERE call_id='call-beta'").get().status, 'claimed');
  assert.equal(w.db.prepare("SELECT stage FROM jobs WHERE id='job-beta'").get().stage, 'execute');
});

test('P5 a ledger key belongs to p: <p>/, <p># or "<p> "', async (t) => {
  const w = await world(t); if (!w) return;
  for (const key of ['alpha/BH-1', 'alpha#7', 'alpha BH-1']) {
    await w.pass('PUT', '/api/ledger', { body: { kind: 'pool-result', key, status: 'DEFERRED' } }, 200);
    await w.pass('GET', `/api/ledger?kind=pool-result&key=${encodeURIComponent(key)}`, {}, 200);
    await w.pass('POST', '/api/ledger/claim', { body: { kind: 'k', key, status: 's', stale_s: 60 } }, 200);
  }
  for (const key of ['alpha2/BH-1', 'beta/BH-1', 'alpha', 'alpha-x/1', ' alpha/BH-1', ['alpha/BH-1'], undefined, '']) {
    await w.refuse('PUT', '/api/ledger', { body: { kind: 'pool-result', key, status: 'x' } });
    await w.refuse('POST', '/api/ledger/claim', { body: { kind: 'k', key, status: 's', stale_s: 60 } });
  }
  for (const q of ['?kind=pool-result', '?kind=pool-result&key=beta%2FBH-1', '?kind=k&key=alpha%2F1&key=beta%2F1', '?kind=k&key=']) await w.refuse('GET', `/api/ledger${q}`);
  await w.refuse('PUT', '/api/ledger', { body: { kind: 'k', key: 'alpha/BH-1', status: 'x', job_id: 'job-beta' } });
});

test('P6 repo binds go through registry_projects', async (t) => {
  const w = await world(t); if (!w) return;
  for (const p of ['pr-attempts', 'pr-records', 'pr-owners', 'verdicts', 'issue-records', 'pr-state', 'pr-state/needs-review', 'lead-reviews']) {
    await w.pass('GET', `/api/${p}?repo=Acme/alpha-app&number=7&pr=7`);
    await w.pass('GET', `/api/${p}?repo=acme/ALPHA-app&number=7&pr=7`);
    for (const q of ['?repo=Acme/beta-app&number=7&pr=7', '?number=7&pr=7', '?repo=Acme/alpha-app&repo=Acme/beta-app', '?repo=', '?repo=Acme/alpha-app2']) await w.refuse('GET', `/api/${p}${q}`);
    await w.refuse('GET', `/api/${p}?repo=Acme/alpha-app&number=7&pr=7`, { auth: `Bearer ${token('gamma')}` });
  }
  for (const p of ['verdict', 'verdict/history']) {
    await w.pass('GET', `/api/${p}?pr=${encodeURIComponent('https://github.com/Acme/alpha-app/pull/7')}`);
    for (const pr of ['https://github.com/Acme/beta-app/pull/7', 'https://evil.test/Acme/alpha-app/pull/7', 'https://github.com/Acme/alpha-app/pull/7/../../beta-app/pull/7', '7', '']) {
      await w.refuse('GET', `/api/${p}?pr=${encodeURIComponent(pr)}`);
    }
  }
  await w.pass('PUT', '/api/pr-attempts', { body: { repo: 'Acme/alpha-app', number: 7, kind: 'k', sha: SHA } }, 201);
  await w.refuse('PUT', '/api/pr-attempts', { body: { repo: 'Acme/beta-app', number: 7, kind: 'k', sha: SHA } });
  await w.refuse('PUT', '/api/pr-attempts?repo=Acme/alpha-app', { body: { number: 7, kind: 'k', sha: SHA } });
  await w.refuse('PUT', '/api/pr-owners', { body: { repo: 'Acme/alpha-app', project: 'beta', rows: [] } });
  await w.pass('POST', '/api/merge-queue', { body: { project: 'alpha', pr: 7, repo: 'Acme/alpha-app' } }, 201);
  await w.pass('POST', '/api/merge-queue', { body: { project: 'alpha', pr: 8 } }, 201);
  await w.refuse('POST', '/api/merge-queue', { body: { project: 'alpha', pr: 9, repo: 'Acme/beta-app' } });
});

test('P6b an empty registry: the repo in the token decides, for every bind that names a repo (BH-12113)', async (t) => {
  const w = await world(t); if (!w) return;
  w.run('DELETE FROM registry_projects');
  const own = { auth: `Bearer ${token('alpha', { repo: 'Acme/alpha-app' })}` };
  const pr = (r) => encodeURIComponent(`https://github.com/${r}/pull/7`);
  for (const p of ['pr-attempts', 'pr-records', 'pr-owners', 'verdicts', 'issue-records', 'pr-state', 'pr-state/needs-review', 'lead-reviews']) {
    await w.pass('GET', `/api/${p}?repo=acme/ALPHA-app&number=7&pr=7`, own);
    await w.refuse('GET', `/api/${p}?repo=Acme/beta-app&number=7&pr=7`, own);
    // No claim and no row: refused, as before.
    await w.refuse('GET', `/api/${p}?repo=Acme/alpha-app&number=7&pr=7`);
  }
  await w.pass('GET', `/api/verdict?pr=${pr('Acme/alpha-app')}`, own);
  await w.refuse('GET', `/api/verdict?pr=${pr('Acme/beta-app')}`, own);
  await w.pass('PUT', '/api/pr-attempts', { ...own, body: { repo: 'Acme/alpha-app', number: 7, kind: 'k', sha: SHA } }, 201);
  await w.refuse('PUT', '/api/pr-attempts', { ...own, body: { repo: 'Acme/beta-app', number: 7, kind: 'k', sha: SHA } });
  // The claim opens a repo, never another project.
  await w.refuse('PUT', '/api/pr-owners', { ...own, body: { repo: 'Acme/alpha-app', project: 'beta', rows: [] } });
  await w.pass('GET', '/api/lead-reviews/lr-alpha', own, 200);
  await w.refuse('GET', '/api/lead-reviews/lr-beta', own);
});

test('P7 a machine token never makes a lead verdict', async (t) => {
  const w = await world(t); if (!w) return;
  const h = { 'x-participant-token': PART };
  await w.pass('GET', '/api/lead-reviews/lr-alpha', {}, 200);
  for (const id of ['lr-beta', 'lr-none']) await w.refuse('GET', `/api/lead-reviews/${id}`);
  // No participant token: the route would read the caller as a trusted box.
  await w.refuse('POST', '/api/lead-reviews/lr-alpha/claim', { body: { job_id: 'job-alpha', box: 'b' } });
  // The route keeps its own check of the participant token.
  const bad = await w.pass('POST', '/api/lead-reviews/lr-alpha/claim', { body: { job_id: 'job-alpha' }, headers: { 'x-participant-token': 'tok-fixture-bad' } }, 403);
  assert.equal(bad.body.error, 'unknown participant token');
  w.run("UPDATE lead_review_requests SET head_authors='[\"someone-else\"]'"); // the route's own author check
  await w.refuse('POST', '/api/lead-reviews/lr-beta/claim', { body: { job_id: 'job-alpha' }, headers: h });
  await w.refuse('POST', '/api/lead-reviews/lr-alpha/claim', { body: { job_id: 'job-beta' }, headers: h });
  await w.pass('POST', '/api/lead-reviews/lr-alpha/claim', { body: { job_id: 'job-alpha' }, headers: h }, 200);
  // GET answers job_id, so job_id alone must not be enough to record a verdict.
  const result = { job_id: 'job-alpha', head_sha: SHA, outcome: 'done', verdict: 'MERGE' };
  for (const verb of ['result', 'heartbeat', 'release']) {
    await w.refuse('POST', `/api/lead-reviews/lr-alpha/${verb}`, { body: result });
    await w.refuse('POST', `/api/lead-reviews/lr-alpha/${verb}`, { body: result, headers: { 'x-participant-token': 'tok-fixture-bad' } });
    await w.refuse('POST', `/api/lead-reviews/lr-alpha/${verb}`, { body: result, headers: { 'x-participant-token': PART2 } });
  }
  assert.equal(w.db.prepare("SELECT status FROM lead_review_requests WHERE id='lr-alpha'").get().status, 'running');
  await w.pass('POST', '/api/lead-reviews/lr-alpha/heartbeat', { body: result, headers: h }, 200);
  // A row a box holds is not the participant's, whatever its project.
  w.run("UPDATE lead_review_requests SET participant=NULL WHERE id='lr-alpha'");
  await w.refuse('POST', '/api/lead-reviews/lr-alpha/result', { body: result, headers: h });
  w.run("UPDATE lead_review_requests SET participant='mac-one' WHERE id='lr-alpha'");
  await w.pass('POST', '/api/lead-reviews/lr-alpha/result', { body: result, headers: h }, 200);
  // The other ways to a lead verdict, or to the gate facts one leaves.
  const start = { repo: 'Acme/alpha-app', pr: 8, head_sha: SHA, job_id: 'job-alpha', box: 'b' };
  await w.refuse('POST', '/api/lead-reviews/start', { body: start });
  await w.refuse('POST', '/api/lead-reviews', { body: start });
  for (const v of ['reset', 'promoted']) await w.refuse('POST', `/api/lead-reviews/lr-alpha/${v}`, { body: {} });
  const v = { repo: 'Acme/alpha-app', pr: 7, head_sha: SHA, verdict: 'MERGE', source: 'lead' };
  await w.refuse('POST', '/api/verdicts', { body: v });
  await w.refuse('POST', '/api/lead-ticket-verdicts', { body: v });
  const gate = { repo: 'Acme/alpha-app', number: 7, state: 'gate', since: 's1' };
  await w.pass('POST', '/api/pr-state-events', { body: { ...gate, reviewing_sha: SHA } }, 201);
  await w.refuse('POST', '/api/pr-state-events', { body: { ...gate, lead_verdict_word: 'MERGE' } });
  await w.refuse('POST', '/api/pr-state-events', { body: { ...gate, lead_verdict_sha: SHA } });
  assert.equal(w.db.prepare('SELECT COUNT(*) AS n FROM verdicts').get().n, 0);
});

test('P8 shared config is readable; a setting that guards a verdict is not', async (t) => {
  const w = await world(t); if (!w) return;
  const put = (k, v) => w.run('INSERT OR REPLACE INTO settings (key, value, actor, updated_at) VALUES (?,?,?,?)', k, v, 'fixture', T0);
  const closed = ['lead_authority.fixture', 'risk_tier.fixture', 'human_verdict_mode', 'human_verdict_mode.sig', 'other.sig', 'hub_envelope_public_key'];
  put('fixture_knob', '7'); closed.forEach((k) => put(k, 'opaque-fixture'));
  const one = await w.pass('GET', '/api/settings/fixture_knob', {}, 200);
  assert.equal(one.body.value ?? one.body.setting?.value, '7');
  const list = await w.pass('GET', '/api/settings', {}, 200);
  const keys = list.body.settings.map((s) => s.key);
  assert.ok(keys.includes('fixture_knob'));
  for (const k of closed) { assert.equal(keys.includes(k), false, k); await w.refuse('GET', `/api/settings/${k}`); }
  await w.refuse('GET', '/api/settings/human%5Fverdict_mode');
  await w.refuse('GET', '/api/settings/%E0%A4%A');
  assert.equal(list.text.includes('opaque-fixture'), false);
  await w.refuse('PUT', '/api/settings', { body: { key: 'fixture_knob', value: '8' } });
  await w.refuse('PUT', '/api/settings', { body: { key: 'fixture_knob', value: '8', project: 'alpha' } });
  for (const p of ['model-prices', 'route-rules', 'rules', 'contracts', 'review-gate', 'cooldowns', 'model-routes/execute', 'retry-policies/x', 'catalog/x/y']) {
    await w.pass('GET', `/api/${p}`);
    await w.refuse('GET', `/api/${p}?project=beta`);
  }
  await w.pass('GET', '/api/routing/alpha'); await w.refuse('GET', '/api/routing/beta');
  await w.pass('GET', '/api/triage-state/alpha/BH-1'); await w.refuse('GET', '/api/triage-state/beta/BH-1');
  for (const q of ['', '?scope=fleet', '?scope=alpha']) await w.pass('GET', `/api/flags/pause-fixture${q}`);
  for (const q of ['?scope=beta', '?scope=alpha&scope=beta', '?scope=']) await w.refuse('GET', `/api/flags/pause-fixture${q}`);
});

test('P9 the closed list: one case for each thing the ticket closes', async (t) => {
  const w = await world(t); if (!w) return;
  await w.refuse('GET', '/api/jobs/job-alpha/transcript');
  await w.refuse('GET', '/api/jobs/job-alpha/transcripts');
  await w.refuse('GET', '/api/jobs/job-alpha/transcript?phase_id=1&attempt=1');
  await w.refuse('GET', '/api/otp?to=a@otp.example.test');
  for (const sig of ROUTES.map(([m, x]) => [m, matcherSignature(x)]).filter(([m, s]) => m === 'GET' && !s.startsWith('re:') && /vault|secret|envelope|registry|prompt/.test(s))) {
    await w.refuse('GET', sig[1].replace(/^(prefix|any):/, '').split('|')[0]);
  }
  await w.refuse('GET', '/api/registry');
  await w.refuse('GET', '/api/prompts');
  await w.refuse('GET', '/api/flags');
  await w.refuse('PUT', '/api/flags', { body: { name: 'pause-x', active: false } });
  await w.refuse('GET', '/api/queue?project=beta');
  await w.refuse('POST', '/api/verdicts', { body: {} });
  await w.refuse('GET', '/api/no-such-route');
  await w.refuse('DELETE', '/api/queue');
});

test('P10 an id in a body cannot reach another project\'s row', async (t) => {
  const w = await world(t); if (!w) return;
  const job = { project: 'alpha', kind: 'qa', box: 'b' };
  await w.pass('POST', '/api/jobs', { body: { ...job, id: 'job-new-alpha' } });
  await w.refuse('POST', '/api/jobs', { body: { ...job, id: 'job-beta' } });
  assert.equal(w.db.prepare("SELECT project FROM jobs WHERE id='job-beta'").get().project, 'beta');
  const note = { project: 'alpha', line: 'fixture', severity: 'warn', reminder_s: 3600, close_s: 86400 };
  await w.pass('POST', '/api/alerts/note', { body: { ...note, id: 'al-new' } });
  await w.pass('POST', '/api/alerts/note', { body: { ...note, id: 'al-alpha' } });
  await w.refuse('POST', '/api/alerts/note', { body: { ...note, id: 'al-beta' } });
  await w.refuse('POST', '/api/alerts/note', { body: note });
  const guard = { project: 'alpha', stage: 'review', fp: 'f', max: 3 };
  await w.pass('POST', '/api/call-guard/claim', { body: { ...guard, call_id: 'call-new' } }, 200);
  await w.refuse('POST', '/api/call-guard/claim', { body: { ...guard, call_id: 'call-beta' } });
  await w.pass('GET', '/api/fix-rounds?project=alpha', {}, 200);
  await w.refuse('GET', '/api/fix-rounds?project=alpha&box=b');
  // GET /api/verdict finds a PR's build through its pr_url artifact, so alpha's
  // job must not say that it built beta's PR.
  const url = (r) => ({ artifact_kind: 'pr_url', artifact_ref: `https://github.com/Acme/${r}/pull/7` });
  await w.pass('PUT', '/api/jobs/job-alpha/artifacts', { body: url('alpha-app') }, 200);
  await w.refuse('PUT', '/api/jobs/job-alpha/artifacts', { body: url('beta-app') });
  await w.refuse('PUT', '/api/jobs/job-alpha/artifacts', { body: { ...url('beta-app'), artifact_kind: ' pr_url ' } });
  await w.refuse('PUT', '/api/jobs/job-alpha/artifacts', { body: { ...url('beta-app'), artifact_kind: ['pr_url'] } });
  // A hub probe runs on the hub: only what a build may file, on its own repo.
  const probe = (name, args) => ({ body: { project: 'alpha', ticket_key: 'BH-1', probe: name, args } });
  await w.pass('POST', '/api/hub-probe', probe('app-status-write', ['Acme/alpha-app', SHA]));
  await w.pass('POST', '/api/hub-probe', probe('d1-count', ['jobs', 'all']));
  await w.refuse('POST', '/api/hub-probe', probe('app-status-write', ['Acme/beta-app', SHA]));
  await w.refuse('POST', '/api/hub-probe', probe('app-status-write', 'Acme/alpha-app'));
  for (const p of ['repo-create', 'repo-detect', 'ready-facts', 'tracker-test', undefined]) await w.refuse('POST', '/api/hub-probe', probe(p, ['Acme', 'x', 'empty']));
});

test('P11 a refusal logs method, route pattern and project, and nothing else', async (t) => {
  const w = await world(t); if (!w) return;
  const a = await w.refuse('PUT', '/api/jobs/job-beta/artifacts?q=opaque-query-fixture', { body: {} });
  assert.deepEqual(a.warns, [String.raw`machine-token refused PUT re:/^\/api\/jobs\/([^/]+)\/artifacts$/ project=alpha`]);
  const b = await w.refuse('GET', '/api/opaque-path-fixture');
  assert.deepEqual(b.warns, ['machine-token refused GET unknown project=alpha']);
  const ok = await w.pass('GET', '/api/queue?project=alpha');
  assert.deepEqual(ok.warns, []);
});

test('P12 every other credential keeps its answer', async (t) => {
  const w = await world(t); if (!w) return;
  assert.equal((await w.call('GET', '/api/queue?project=beta', { auth: FLEET })).body.queue.length, 1);
  assert.equal((await w.call('GET', '/api/registry', { auth: FLEET })).status, 200);
  assert.equal((await w.call('GET', '/api/no-such-route', { auth: FLEET })).status, 404);
  for (const auth of ['Bearer tok-fixture-random', 'Bearer hmt1.a.b', `Bearer ${mint({ p: 'alpha', k: 'BH-1', r: 'build', iat: NOW_S - 9, exp: NOW_S - 1 }, SECRET)}`, '']) {
    const r = await w.call('GET', '/api/queue?project=alpha', { auth });
    assert.deepEqual([r.status, r.body, r.warns], [401, { error: 'unauthorized' }, []]);
  }
  const req = (auth) => new Request('https://jobs.test/api/ci/suite-results', { headers: { authorization: auth } });
  const env = { HARNESS_SECRET: SECRET };
  assert.ok(credentialClass(req(FLEET), env), 'not vacuous');
  assert.equal(Boolean(credentialClass(req(`Bearer ${token()}`), env)), false);
  // The hook sits above callerOf (BH-11974): no other header is read first.
  const src = readFileSync(new URL('../src/index.js', import.meta.url), 'utf8');
  const hook = src.indexOf('const mt = await machineTokenDispatch(');
  assert.ok(hook > 0 && hook < src.indexOf('const caller = await callerOf('));
});

test('P12b a machine token stays one beside another credential, and mints no caller token', async (t) => {
  const w = await world(t); if (!w) return;
  const env = { HUMAN_VERDICT_SIG_KEY: 'tok-fixture-sig-key', ENVELOPE_HUB_TOKEN: 'tok-fixture-hub', QA_READ_TOKEN: 'tok-fixture-qa' };
  const headers = { 'x-participant-token': PART, 'x-envelope-hub-token': 'tok-fixture-hub', 'x-box-ops-identity': 'owner-fixture' };
  await w.refuse('GET', '/api/queue?project=beta', { headers, env });
  await w.refuse('POST', '/api/caller/tokens', { headers, env, body: { kind: 'hub', name: 'x', projects: ['*'] } });
  await w.pass('GET', '/api/queue?project=alpha', { headers, env }, 200);
  assert.equal((await w.call('GET', '/api/queue?project=alpha', { auth: 'Bearer hmt1.a.b', headers, env })).status, 401);
  // The fleet bearer reaches the two token routes and has no claims there.
  assert.equal((await w.call('GET', '/api/machine-token/self', { auth: FLEET })).status, 400);
});

test('P13 each lookup is a SEARCH, never a SCAN', async (t) => {
  const w = await world(t); if (!w) return;
  assert.deepEqual(Object.keys(LOOKUPS).sort(), ['alert', 'guard', 'job', 'leadreq', 'phase', 'repo']);
  w.run(`INSERT INTO jobs (id, project, kind, box, stage, status, created_at, updated_at)
         WITH RECURSIVE s(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM s WHERE n<5000)
         SELECT 'bulk-'||n, 'beta', 'build', 'b', 'plan', 'done', '${T0}', '${T0}' FROM s`);
  w.run("INSERT INTO job_phases (job_id, phase, status, started_at) SELECT id, 'plan', 'done', created_at FROM jobs WHERE id LIKE 'bulk-%'");
  w.run('ANALYZE');
  for (const [name, sql] of Object.entries(LOOKUPS)) {
    const plan = w.db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all('x').map((r) => r.detail);
    assert.ok(plan.length && plan.every((d) => /^SEARCH .*(PRIMARY KEY|sqlite_autoindex)/.test(d)), `${name}: ${plan.join(' | ')}`);
  }
});

const CONFIG = readFileSync(new URL('../wrangler.jsonc', import.meta.url), 'utf8');
test('P14 relay: forwards p\'s own beat once, to the configured console only', async (t) => {
  const w = await world(t); if (!w) return;
  const CONSOLE_URL = (CONFIG.match(/"CONSOLE_URL":\s*"([^"]+)"/) || [])[1];
  assert.match(CONSOLE_URL || '', /^https:\/\/[^/]+$/, 'wrangler.jsonc sets the var');
  assert.match(CONFIG, /"compatibility_flags":[^\]]*"global_fetch_strictly_public"/);
  const PATH = '/api/machine-token/console/api/beat';
  const real = globalThis.fetch;
  let seen = [], answer = () => new Response('{"ok":true,"n":1}', { status: 200, headers: { 'content-type': 'application/json' } });
  globalThis.fetch = async (u, init) => {
    seen.push([String(u), init]);
    if (String(u) !== `${CONSOLE_URL}/api/beat`) throw new Error(`relay test: unexpected fetch ${u}`);
    return answer();
  };
  try {
    const beat = { project: 'alpha', lane: 'build', detail: 'beat-fixture', console_url: 'https://evil.test' };
    const env = { CONSOLE_URL };
    const ok = await w.pass('POST', `${PATH}?console_url=https://evil.test`, { body: beat, env, headers: { 'x-console-url': 'https://evil.test' } }, 200);
    assert.deepEqual(ok.body, { ok: true, n: 1 });
    assert.equal(seen.length, 1);
    assert.equal(seen[0][1].method, 'POST');
    assert.equal(seen[0][1].redirect, 'manual');
    assert.equal(new Headers(seen[0][1].headers).get('authorization'), FLEET);
    assert.deepEqual(JSON.parse(seen[0][1].body), beat);
    // Refused before any forward.
    seen = [];
    for (const body of [{ ...beat, project: 'beta' }, { lane: 'build' }, '{no']) await w.refuse('POST', PATH, { body, env });
    for (const CU of [undefined, '', '  ', 'http://console.test', 'not a url']) {
      const r = await w.pass('POST', PATH, { body: beat, env: { CONSOLE_URL: CU } }, 503);
      assert.deepEqual(r.body, { error: 'console_url_not_set' });
    }
    const fleet = await w.call('POST', PATH, { body: beat, env, auth: FLEET });
    assert.deepEqual([fleet.status, fleet.body], [400, { error: 'not a machine token' }]);
    assert.equal(seen.length, 0);
    // A trailing slash on the base is cut.
    await w.pass('POST', PATH, { body: beat, env: { CONSOLE_URL: `${CONSOLE_URL}/` } }, 200);
    // Not a 2xx, a redirect or a throw: 502, once, with no upstream text.
    for (const [status, mk] of [[401, () => new Response('opaque-upstream-fixture', { status: 401 })], [500, () => new Response('x', { status: 500 })],
      [302, () => new Response(null, { status: 302, headers: { location: 'https://evil.test' } })], [null, () => { throw new Error(`opaque-upstream-fixture ${SECRET}`); }]]) {
      seen = []; answer = mk;
      const r = await w.pass('POST', PATH, { body: beat, env }, 502);
      assert.deepEqual(r.body, { error: 'console_beat_failed', upstream_status: status });
      assert.equal(seen.length, 1, 'no retry');
    }
    answer = () => new Response(null, { status: 204 });
    await w.pass('POST', PATH, { body: beat, env }, 204);
  } finally { globalThis.fetch = real; }
});

const SIGS = new Set(ROUTES.map(([m, x]) => `${m} ${matcherSignature(x)}`));
const DECIDED = new Set(POLICY.map(([m, pattern]) => `${m} ${pattern}`));
test('P15 every policy row names a real route, once, with a known bind', () => {
  assert.ok(POLICY.length > 60, `${POLICY.length} rows`);
  assert.equal(DECIDED.size, POLICY.length, 'no row twice');
  for (const k of DECIDED) assert.ok(SIGS.has(k), `no such route: ${k}`);
  // No row writes shared config.
  for (const [m, pattern] of POLICY) {
    if (m !== 'GET') assert.doesNotMatch(pattern, /settings|flags|rules|routing|catalog|contracts|model-|registry|prompts|policies|review-gate|otp|vault|secret/, `${m} ${pattern}`);
  }
});

// Calls a builder's scripts can reach that a machine token must not make.
// `METHOD pattern: reason`. #11972 (the builder slice) reads this list.
const REFUSED_ON_PURPOSE = readFileSync(new URL('./fixtures/machine-token-refused.bh-11951.txt', import.meta.url), 'utf8')
  .split('\n').filter((l) => l && !l.startsWith('#')).map((l) => l.match(/^((?:GET|POST|PUT|PATCH|DELETE) .*?): (\S.*)$/) || assert.fail(`bad line: ${l}`));
test('P16 every call a builder can reach has a policy row or a reason', () => {
  const { calls, unresolved } = builderCalls(ROUTES);
  assert.ok(calls.size >= 100, `the walk found ${calls.size} calls`);
  for (const k of ['PUT /api/ledger', String.raw`POST re:/^\/api\/lead-reviews\/([^/]+)\/claim$/`]) assert.ok(calls.has(k), `the walk lost ${k}`);
  assert.deepEqual([...calls.get('PUT /api/ledger')].some((c) => c.startsWith('fly/entrypoint.sh:')), true);
  // Two calls have no gated route: a path in a variable, and a dead one.
  assert.deepEqual([...unresolved.keys()].sort(), ['GET /api/*', 'POST /api/wakes']);
  const refused = new Map(REFUSED_ON_PURPOSE.map((m) => [m[1], m[2]]));
  assert.equal(refused.size, REFUSED_ON_PURPOSE.length, 'no line twice');
  assert.deepEqual([...refused].filter(([, why]) => why.includes('BH-11972')), [], 'BH-11972 decided each line');
  // These three decide who may merge, so no row may open them.
  for (const k of ['GET /api/lead-protected-paths', 'POST /api/contract-changes', 'POST /api/review-disprove']) assert.match(refused.get(k) || '', /merge authority/, k);
  const open = [...calls.keys()].filter((k) => !DECIDED.has(k) && !refused.has(k));
  assert.deepEqual(open, [], `no policy row and no reason:\n${open.map((k) => `${k}  <- ${[...calls.get(k)][0]}`).join('\n')}`);
  for (const k of refused.keys()) {
    assert.ok(SIGS.has(k), `stale line, no such route: ${k}`);
    assert.ok(!DECIDED.has(k), `stale line, it has a policy row: ${k}`);
    assert.ok(calls.has(k), `stale line, no builder script reaches it: ${k}`);
  }
});

test('P17 a build writes the transcript of its own job, and reads none', async (t) => {
  const w = await world(t); if (!w) return;
  const path = (id) => `/api/jobs/${id}/transcript`;
  const body = { body: 'fixture transcript', phase_id: 1, attempt: 1, stage: 'plan' };
  const stored = () => w.db.prepare('SELECT job_id, body FROM job_transcripts ORDER BY job_id').all().map((r) => ({ ...r }));
  const r = await w.pass('POST', path('job-alpha'), { body }, 200);
  assert.equal(r.body.transcript.job_id, 'job-alpha');
  await w.pass('POST', path('job-alpha'), { body: { ...body, project: 'alpha' } }, 200);
  for (const id of ['job-beta', 'job-unknown', '%E0%A4%A']) await w.refuse('POST', path(id), { body });
  await w.refuse('POST', path('job-alpha'), { body: { ...body, project: 'beta' } });
  await w.refuse('POST', `${path('job-alpha')}?project=beta`, { body });
  // The row is keyed on the path. A job id in the body moves nothing.
  await w.pass('POST', path('job-alpha'), { body: { ...body, job_id: 'job-beta' } }, 200);
  assert.deepEqual(stored(), [{ job_id: 'job-alpha', body: 'fixture transcript' }]);
  for (const q of ['', '?phase_id=1&attempt=1']) await w.refuse('GET', path('job-alpha') + q);
  await w.refuse('GET', `${path('job-alpha')}s`);
});

test('P18 cost rows: a read names exactly its own project', async (t) => {
  const w = await world(t); if (!w) return;
  const row = (project) => ({ project, line_no: 1, ticket: 'BH-1', row_hash: `h-${project}`, session_id: 's', cost_usd: 1, ts: T0, stage: 'plan' });
  for (const p of ['alpha', 'beta']) {
    const seed = await w.call('POST', '/api/metrics/cost-rows', { auth: FLEET, body: { box: 'b', rows: [row(p)] } });
    assert.equal(seed.status, 200, seed.text);
  }
  const all = await w.call('GET', '/api/metrics/cost-rows?ticket=BH-1', { auth: FLEET });
  assert.deepEqual(all.body.cost_rows.map((r) => r.project).sort(), ['alpha', 'beta'], 'the fleet bearer sees both');
  // The query of bin/lib/child-plan-tripwire.sh.
  const own = await w.pass('GET', '/api/metrics/cost-rows?project=alpha&ticket=BH-1&stage=plan&limit=2000', {}, 200);
  assert.deepEqual(own.body.cost_rows.map((r) => r.project), ['alpha']);
  for (const q of ['?project=beta', '', '?ticket=BH-1', '?box=b', '?project=', '?project=alpha&project=beta', '?project=alpha&project=alpha']) {
    await w.refuse('GET', `/api/metrics/cost-rows${q}`);
  }
});
