// BH-10531 item 12 (BH-10555 G9): the poll that hands an answer to the
// web-task run re-checks the step's site against the project's allow-list
// (lane.web-task.<project>.allowed_domains) before anything is consumed.
//
// S1  the site left the allow-list after the ask: 403 site_not_allowed, the
//     step row stays 'answered' with its ciphertext, and no code leaves
// S2  the site is still allowed: 200 with the code, the step is consumed
// S3  STEP_SQL selects site, and the poll still reads in ONE parallel batch
//     (the settings read rides in runCheck: no new sequential read)
//
// Driven through the REAL worker.fetch over a node:sqlite D1 with the composed
// jobs schema. The clock is pinned. Each case seeds its own run, project and
// step; no vendor call.
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { capturingD1 } from './lib/d1-volume.bh-6727.js';
import { createHash } from 'node:crypto';

const HUMAN = await import('../src/routes/web-task-human.js').catch(() => null);

const SECRET = 'fixture-harness-secret';
const KEY1 = Buffer.from('fixture-key-web-vault-bh7595-001').toString('base64');
const NOW_MS = Date.parse('2026-11-28T12:00:00Z');
const iso = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, 'Z');
const NOW = iso(NOW_MS);
const SITE = 'app.recheck-10531.example.com';
const RUN_TOKEN = 'fixture-run-token-10531';
const CODE = '271828';
const sha = (x) => createHash('sha256').update(x).digest('hex');

async function store(t) {
  t.mock.timers.enable({ apis: ['Date'], now: NOW_MS });
  const o = await openDb({});
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  return { db: o.db, env: { DB: o.DB, HARNESS_SECRET: SECRET, WEB_VAULT_KEY_1: KEY1 } };
}

async function call(env, path, body, runToken = null) {
  const headers = { 'content-type': 'application/json', authorization: `Bearer ${SECRET}` };
  if (runToken !== null) headers['x-web-vault-run-token'] = runToken;
  const res = await worker.fetch(new Request(`https://jobs.test${path}`, { method: 'POST', headers, body: JSON.stringify(body) }), env);
  const text = await res.text();
  let parsed = null;
  try { parsed = JSON.parse(text); } catch { parsed = { raw: text }; }
  return { status: res.status, body: parsed };
}

function setting(db, key, value) {
  db.prepare(`INSERT INTO settings (key,value,note,actor,updated_at) VALUES (?,?,'',?,?)
              ON CONFLICT(key) DO UPDATE SET value=excluded.value`).run(key, String(value), 'test', NOW);
}
function run(db, project) {
  const id = Number(db.prepare(`INSERT INTO lane_runs (lane, project, args_json, enqueued_at, claimed_at, claimed_by, lease_until, attempts, status)
                            VALUES ('web-task', ?, '[]', ?, ?, 'm1', ?, 1, 'claimed')`)
    .run(project, NOW, NOW, iso(NOW_MS + 3600e3)).lastInsertRowid);
  db.prepare('INSERT INTO web_vault_run_token (run_id, machine, token_hash, created_at) VALUES (?, ?, ?, ?)').run(id, 'm1', sha(RUN_TOKEN), NOW);
  return id;
}
const step = (db, id) => ({ ...db.prepare('SELECT * FROM web_task_human_step WHERE id=?').get(id) });

// A run of its own project with one answered code step: {s, id, stepId, project}.
async function answered(t, project) {
  const s = await store(t); if (!s) return null;
  setting(s.db, `lane.web-task.${project}.allowed_domains`, `other.example.com,${SITE}`);
  const id = run(s.db, project);
  const a = await call(s.env, '/api/web-task/human/ask', { run_id: id, machine: 'm1', project, site: SITE, kind: 'code', prompt: 'Enter the code' }, RUN_TOKEN);
  assert.equal(a.status, 200, JSON.stringify(a.body));
  const r = await call(s.env, '/api/web-task/answer', { run_id: id, step_id: a.body.step_id, nonce: a.body.nonce, action: 'code', code: CODE });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  return { s, id, stepId: a.body.step_id, project };
}
const poll = (env, id, stepId) => call(env, '/api/web-task/human/poll', { run_id: id, machine: 'm1', step_id: stepId }, RUN_TOKEN);

test('S1 the site left the allow-list after the ask: 403 site_not_allowed, the step is not consumed', async (t) => {
  const o = await answered(t, 'p-10531-s1'); if (!o) return;
  const { s, id, stepId, project } = o;
  setting(s.db, `lane.web-task.${project}.allowed_domains`, 'other.example.com');
  const p = await poll(s.env, id, stepId);
  assert.deepEqual([p.status, p.body.refused, 'code' in p.body], [403, 'site_not_allowed', false], JSON.stringify(p.body));
  const row = step(s.db, stepId);
  assert.equal(row.status, 'answered', 'a refused poll consumes nothing');
  assert.ok(row.code_ct, 'the ciphertext stays');
  assert.equal(row.consumed_at, null);
});

test('S2 the site is still allowed: 200 with the code, and the step is consumed', async (t) => {
  const o = await answered(t, 'p-10531-s2'); if (!o) return;
  const { s, id, stepId } = o;
  const p = await poll(s.env, id, stepId);
  assert.deepEqual([p.status, p.body.state, p.body.code], [200, 'answered', CODE], JSON.stringify(p.body));
  assert.equal(step(s.db, stepId).status, 'consumed');
});

test('S3 STEP_SQL selects site; the poll reads run, token, step and settings in one parallel batch', async (t) => {
  assert.ok(HUMAN, 'src/routes/web-task-human.js exists');
  assert.match(HUMAN.STEP_SQL, /\bsite\b/, 'STEP_SQL selects site');
  const o = await answered(t, 'p-10531-s3'); if (!o) return;
  const { s, id, stepId } = o;
  const log = [];
  const env = { ...s.env, DB: capturingD1(s.db, log) };
  const p = await poll(env, id, stepId);
  assert.equal(p.status, 200, JSON.stringify(p.body));
  // capturingD1 logs reads only (first/all): run, token, step and settings.
  const reads = log.map((x) => x.sql);
  assert.ok(reads.includes(HUMAN.STEP_SQL), 'the step read');
  assert.ok(reads.length <= 4, `at most 4 reads in the poll: ${reads.join(' | ')}`);
  assert.equal(step(s.db, stepId).status, 'consumed');
});
