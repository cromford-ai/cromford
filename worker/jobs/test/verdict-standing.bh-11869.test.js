import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { jobsSchemaSql } from './lib/jobs-schema.js';

// BH-11869 — THE STANDING VERDICT WINS ON ITS HEAD. The kanban's overlay reads
// POST /api/verdict/current, which answered the newest round of ANY source. A
// builder APPROVE recorded after a lead BLOCK on the same head (#11851) showed
// APPROVE on a PR that the lead had blocked. Driven through worker.fetch over
// the real composed schema in node:sqlite. Each case has its own PR numbers.

const SCHEMA = jobsSchemaSql();
const SECRET = 'test-secret-fixture';
const LEAD = 'lead-token-fixture';
const REPO = 'example-org/demo-os';
const SHA_A = 'a'.repeat(40);
const SHA_B = 'b'.repeat(40);
const prUrl = (n) => `https://github.com/${REPO}/pull/${n}`;

let DatabaseSync = null;
try { ({ DatabaseSync } = await import('node:sqlite')); } catch { DatabaseSync = null; }

function d1(db) {
  const clean = (b) => b.map((v) => (v === undefined ? null : v));
  const stmt = (sql, binds = []) => ({
    bind: (...b) => stmt(sql, clean(b)),
    first: async (col) => {
      const row = db.prepare(sql).get(...binds) ?? null;
      return col ? (row ? row[col] : null) : row;
    },
    all: async () => ({ results: db.prepare(sql).all(...binds) }),
    run: async () => {
      const r = db.prepare(sql).run(...binds);
      return { meta: { changes: Number(r.changes) || 0, last_row_id: Number(r.lastInsertRowid) || 0 } };
    },
  });
  return { prepare: (sql) => stmt(sql), batch: async (ss) => { const o = []; for (const s of ss) o.push(await s.run()); return o; } };
}

function openDb(t) {
  if (!DatabaseSync) { t.skip('node:sqlite unavailable on this runtime'); return null; }
  const db = new DatabaseSync(':memory:');
  db.exec(SCHEMA);
  return db;
}

async function send(db, path, { method = 'GET', body, lead = false } = {}) {
  const headers = { authorization: `Bearer ${SECRET}`, 'content-type': 'application/json' };
  if (lead) headers['x-lead-verdict-token'] = LEAD;
  const res = await worker.fetch(new Request(`https://jobs.test${path}`, {
    method, headers, body: body === undefined ? undefined : JSON.stringify(body),
  }), { DB: d1(db), HARNESS_SECRET: SECRET, LEAD_VERDICT_TOKEN: LEAD });
  return { status: res.status, body: await res.json().catch(() => null) };
}

async function ledgerJob(db, id, pr) {
  db.prepare(`INSERT INTO jobs (id,project,kind,stage,box,ticket_id,status,created_at,updated_at)
              VALUES (?,'demo-os','build','review','b','BH-1','running','2026-12-24T00:00:00Z','2026-12-24T00:00:00Z')`).run(id);
  const r = await send(db, `/api/jobs/${id}/artifacts`, { method: 'PUT', body: { artifact_kind: 'pr_url', artifact_ref: pr, actor: 'test-box' } });
  assert.equal(r.status, 200, JSON.stringify(r.body));
}

async function builder(db, id, word, sha) {
  const r = await send(db, `/api/jobs/${id}/artifacts`, {
    method: 'PUT',
    body: { artifact_kind: 'verdict', artifact_ref: word, detail: JSON.stringify({ reviewed_sha: sha, source: 'run-build', tier: '2', provenance: 'review' }), actor: 'test-box' },
  });
  assert.equal(r.status, 200, JSON.stringify(r.body));
}

async function verdict(db, pr, word, sha, source = 'lead') {
  const r = await send(db, '/api/verdicts', { method: 'POST', lead: true, body: { repo: REPO, pr, head_sha: sha, verdict: word, source, reviewer: 'lead-fixture' } });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  return r.body.verdict.id;
}

// A standing row at an explicit time, for the cases that turn on order.
const row = (db, pr, word, sha, source, at) => Number(db.prepare(
  "INSERT INTO verdicts (repo,pr,head_sha,verdict,source,reviewer,created_at) VALUES (?,?,?,?,?,'fixture',?)",
).run(REPO, pr, sha, word, source, at).lastInsertRowid);
const round = (db, id, word, sha, source, at) => db.prepare(
  'INSERT INTO verdict_history (job_id,verdict,reviewed_sha,source,created_at) VALUES (?,?,?,?,?)',
).run(id, word, sha, source, at);

async function current(db, n) {
  const c = await send(db, '/api/verdict/current', { method: 'POST', body: { prs: [prUrl(n)] } });
  assert.equal(c.status, 200, JSON.stringify(c.body));
  return c.body.verdicts[prUrl(n)];
}

test('S1 lead BLOCK, then a builder APPROVE on the same sha: BLOCK by lead', async (t) => {
  const db = openDb(t); if (!db) return;
  await ledgerJob(db, 'j-s1', prUrl(1));
  await verdict(db, 1, 'BLOCK', SHA_A);
  await builder(db, 'j-s1', 'APPROVE', SHA_A);
  const v = await current(db, 1);
  assert.deepEqual(Object.keys(v).sort(), ['at', 'by', 'reviewed_sha', 'rounds', 'state', 'verdict'], 'the answer shape is unchanged');
  assert.deepEqual([v.verdict, v.by, v.state, v.reviewed_sha, v.rounds], ['BLOCK', 'lead', 'lead_blocked', SHA_A, 2]);
});

test('S2 a lead BLOCK posted before the ledger job exists stands, with and without a builder round', async (t) => {
  const db = openDb(t); if (!db) return;
  await verdict(db, 2, 'BLOCK', SHA_A);
  await ledgerJob(db, 'j-s2', prUrl(2));
  assert.equal(db.prepare('SELECT COUNT(*) AS n FROM verdict_history').get().n, 0, 'the lead row never reached the history');
  let v = await current(db, 2);
  assert.deepEqual([v && v.verdict, v && v.by, v && v.rounds], ['BLOCK', 'lead', 0]);
  await builder(db, 'j-s2', 'APPROVE', SHA_A);
  v = await current(db, 2);
  assert.deepEqual([v.verdict, v.by, v.state], ['BLOCK', 'lead', 'lead_blocked']);
});

test('S3 a builder APPROVE on a new head is current; the old BLOCK does not follow it', async (t) => {
  const db = openDb(t); if (!db) return;
  await ledgerJob(db, 'j-s3', prUrl(3));
  row(db, 3, 'BLOCK', SHA_A, 'lead', '2026-12-24T01:00:00Z');
  round(db, 'j-s3', 'BLOCK', SHA_A, 'lead', '2026-12-24T01:00:00Z');
  round(db, 'j-s3', 'APPROVE', SHA_B, 'run-build', '2026-12-24T02:00:00Z');
  const v = await current(db, 3);
  assert.deepEqual([v.verdict, v.by, v.reviewed_sha], ['APPROVE', 'builder', SHA_B]);
});

test('S4 a retracted lead BLOCK does not stand, before and after a builder round', async (t) => {
  const db = openDb(t); if (!db) return;
  await ledgerJob(db, 'j-s4', prUrl(4));
  await builder(db, 'j-s4', 'APPROVE', SHA_A);
  const id = await verdict(db, 4, 'BLOCK', SHA_A);
  assert.equal((await current(db, 4)).verdict, 'BLOCK');
  db.prepare("INSERT INTO verdict_retractions (verdict_id, reason, created_at) VALUES (?, 'fixture', '2026-12-24T00:00:00Z')").run(id);
  const v = await current(db, 4);
  assert.deepEqual([v.verdict, v.by], ['APPROVE', 'builder'], 'the retracted round must not come back through the history');
});

test('S5 a human row on the head outranks a newer lead row; a newer lead row outranks an older one', async (t) => {
  const db = openDb(t); if (!db) return;
  await ledgerJob(db, 'j-s5', prUrl(5));
  row(db, 5, 'MERGE', SHA_A, 'human', '2026-12-24T01:00:00Z');
  row(db, 5, 'BLOCK', SHA_A, 'lead', '2026-12-24T02:00:00Z');
  round(db, 'j-s5', 'APPROVE', SHA_A, 'run-build', '2026-12-24T03:00:00Z');
  let v = await current(db, 5);
  assert.deepEqual([v.verdict, v.by], ['MERGE', 'human']);
  await ledgerJob(db, 'j-s5b', prUrl(55));
  row(db, 55, 'BLOCK', SHA_A, 'lead', '2026-12-24T01:00:00Z');
  row(db, 55, 'MERGE', SHA_A, 'lead', '2026-12-24T02:00:00Z');
  round(db, 'j-s5b', 'APPROVE', SHA_A, 'run-build', '2026-12-24T03:00:00Z');
  v = await current(db, 55);
  assert.deepEqual([v.verdict, v.by, v.at], ['MERGE', 'lead', '2026-12-24T02:00:00Z']);
});

test('S6 a lead BLOCK on a head newer than every round is current', async (t) => {
  const db = openDb(t); if (!db) return;
  await ledgerJob(db, 'j-s6', prUrl(6));
  round(db, 'j-s6', 'APPROVE', SHA_A, 'run-build', '2026-12-24T01:00:00Z');
  row(db, 6, 'BLOCK', SHA_B, 'lead', '2026-12-24T02:00:00Z');
  const v = await current(db, 6);
  assert.deepEqual([v.verdict, v.by, v.reviewed_sha], ['BLOCK', 'lead', SHA_B]);
});

test('S7 a builder round with no sha does not hide the standing BLOCK', async (t) => {
  const db = openDb(t); if (!db) return;
  await ledgerJob(db, 'j-s7', prUrl(7));
  row(db, 7, 'BLOCK', SHA_A, 'lead', '2026-12-24T01:00:00Z');
  round(db, 'j-s7', 'APPROVE', null, 'run-build', '2026-12-24T02:00:00Z');
  const v = await current(db, 7);
  assert.deepEqual([v.verdict, v.by], ['BLOCK', 'lead']);
});

test('S8 a box row never stands, and a PR with another number or repo is not read', async (t) => {
  const db = openDb(t); if (!db) return;
  await ledgerJob(db, 'j-s8', prUrl(8));
  row(db, 8, 'BLOCK', SHA_A, 'box', '2026-12-24T01:00:00Z');
  row(db, 80, 'BLOCK', SHA_A, 'lead', '2026-12-24T01:00:00Z');
  db.prepare("INSERT INTO verdicts (repo,pr,head_sha,verdict,source,created_at) VALUES ('example-org/other',8,?,'BLOCK','lead','2026-12-24T01:00:00Z')").run(SHA_A);
  round(db, 'j-s8', 'APPROVE', SHA_A, 'run-build', '2026-12-24T02:00:00Z');
  const v = await current(db, 8);
  assert.deepEqual([v.verdict, v.by], ['APPROVE', 'builder']);
});

test('S10 a risk-tier MERGE is no reviewer: a newer builder BLOCK on its head shows, an older one does not', async (t) => {
  const db = openDb(t); if (!db) return;
  await ledgerJob(db, 'j-s10', prUrl(10));
  row(db, 10, 'MERGE', SHA_A, 'risk-tier', '2026-12-24T01:00:00Z');
  round(db, 'j-s10', 'BLOCK', SHA_A, 'run-build', '2026-12-24T02:00:00Z');
  let v = await current(db, 10);
  assert.deepEqual([v.verdict, v.by], ['BLOCK', 'builder']);
  row(db, 10, 'MERGE', SHA_A, 'risk-tier', '2026-12-24T03:00:00Z');
  v = await current(db, 10);
  assert.deepEqual([v.verdict, v.by], ['MERGE', 'risk-tier']);
});

test('S9 the standing select uses idx_verdicts_pr_head at 100,000 rows and scans no table', async (t) => {
  const db = openDb(t); if (!db) return;
  const { STANDING_ROWS_SQL } = await import('../src/lib/verdict-rounds.js');
  assert.equal(typeof STANDING_ROWS_SQL, 'string');
  db.exec('BEGIN');
  const iv = db.prepare("INSERT INTO verdicts (repo,pr,head_sha,verdict,source,created_at) VALUES ('o/r',?,?,?,?,'2026-12-24T00:00:00Z')");
  for (let i = 0; i < 100000; i++) iv.run(i % 10000, SHA_A, i % 2 ? 'BLOCK' : 'MERGE', i % 3 ? 'lead' : 'box');
  const ia = db.prepare("INSERT INTO job_artifacts (job_id, artifact_kind, artifact_ref, created_at, updated_at) VALUES (?,'pr_url',?,'t','t')");
  for (let i = 0; i < 10000; i++) ia.run(`j${i}`, `https://github.com/o/r/pull/${i}`);
  db.exec('COMMIT');
  db.exec('ANALYZE');
  const asked = JSON.stringify([1, 2].map((pr) => ({ url: `https://github.com/o/r/pull/${pr}`, repo: 'o/r', pr })));
  const plan = db.prepare(`EXPLAIN QUERY PLAN ${STANDING_ROWS_SQL}`).all(asked).map((r) => r.detail).join('\n');
  assert.match(plan, /idx_verdicts_pr_head/, plan);
  assert.doesNotMatch(plan, /SCAN (v|verdicts|a|job_artifacts|verdict_retractions)\b/, plan);
  const rows = db.prepare(STANDING_ROWS_SQL).all(asked);
  assert.equal(rows.length, 2, 'one row per PR, head and source');
});
