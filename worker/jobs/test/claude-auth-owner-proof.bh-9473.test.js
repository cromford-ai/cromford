import test from 'node:test';
import assert from 'node:assert/strict';
import { DatabaseSync } from 'node:sqlite';
import worker from '../src/index.js';
import { jobsSchemaSql } from './lib/jobs-schema.js';

// BH-9473: the console PROJECT ACCOUNTS screen writes claude_auth.<project> and
// runner_lock.<project>. The PUT accepts, in place of the human verdict token,
// the BH-9262 owner proof (x-box-ops-token = BOX_OPS_TOKEN and an
// x-box-ops-identity in BOX_OPS_OWNERS), for those two prefixes only, strictly:
// owner_proof_mode=shadow does NOT let an unproven write through. An accepted
// write is signed into setting_sigs as before. Driven through worker.fetch
// against schema.sql; each case its own DB.
const SECRET = 'test-secret-fixture-9473';
const HUMAN = 'human-test-token-fixture-9473';
const BOX = 'box-ops-token-fixture-9473';
const OWNER = 'owner@example.com';
const SCHEMA = jobsSchemaSql();
const ENV = {
  HARNESS_SECRET: SECRET, HUMAN_VERDICT_TOKEN: HUMAN, HUMAN_VERDICT_SIG_KEY: 'sig-test-key-fixture',
  BOX_OPS_TOKEN: BOX, BOX_OPS_OWNERS: OWNER,
};

function sqliteDB(db) {
  const bindAndRun = (sql, binds) => ({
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
  return {
    prepare: (sql) => ({ ...bindAndRun(sql, []), bind: (...b) => bindAndRun(sql, b.map((v) => (v === undefined ? null : v))) }),
    batch: async (stmts) => { const out = []; for (const s of stmts) out.push(await s.run()); return out; },
  };
}

const openDb = () => { const db = new DatabaseSync(':memory:'); db.exec(SCHEMA); return db; };
const setting = (db, k) => db.prepare('SELECT value FROM settings WHERE key=?').get(k)?.value ?? null;
const count = (db, table, k) => db.prepare(`SELECT COUNT(*) AS n FROM ${table} WHERE key=?`).get(k).n;
const auditRows = (db, k) => db.prepare('SELECT COUNT(*) AS n FROM config_changes WHERE name=?').get(k).n;

const send = (db, method, body, extra = {}, env = ENV) => {
  const req = new Request('https://jobs.test/api/settings', {
    method,
    headers: { authorization: `Bearer ${SECRET}`, 'content-type': 'application/json', ...extra },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  return worker.fetch(req, { DB: sqliteDB(db), ...env })
    .then(async (res) => ({ status: res.status, body: await res.json().catch(() => null) }));
};
const PROOF = { 'x-box-ops-token': BOX, 'x-box-ops-identity': OWNER };
const put = (db, key, value, headers = {}, env = ENV) => send(db, 'PUT', { key, value, actor: 'console' }, headers, env);

const nothingWritten = (db, key) => {
  assert.equal(setting(db, key), null, `settings row for ${key}`);
  assert.equal(count(db, 'setting_sigs', key), 0, `setting_sigs for ${key}`);
  assert.equal(auditRows(db, key), 0, `config_changes for ${key}`);
};

test('S1-S3 claude_auth.<p>=api-key with the owner proof: 200, read back, signed and proven', async () => {
  const db = openDb();
  const r = await put(db, 'claude_auth.alpha', 'api-key', PROOF);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.signed, true, 'S3 signed');
  assert.equal(setting(db, 'claude_auth.alpha'), 'api-key');
  assert.equal(count(db, 'setting_sigs', 'claude_auth.alpha'), 1);
  assert.equal(auditRows(db, 'claude_auth.alpha'), 1, 'one audit row');
  const g = await send(db, 'GET');
  const row = g.body.settings.find((s) => s.key === 'claude_auth.alpha');
  assert.equal(row.value, 'api-key', 'S2 read back');
  assert.equal(row.proven, true, 'S3 the signature verifies');
});

test('S1b runner_lock.<p>=claude with the owner proof is 200 and signed; the identity is trimmed and case-folded', async () => {
  const db = openDb();
  const r = await put(db, 'runner_lock.alpha', 'claude', { 'x-box-ops-token': BOX, 'x-box-ops-identity': '  Owner@Example.com ' });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.signed, true);
  assert.equal(setting(db, 'runner_lock.alpha'), 'claude');
});

test('S1c the human token still works', async () => {
  const db = openDb();
  const r = await put(db, 'claude_auth.p2', 'oauth', { 'x-human-verdict-token': HUMAN });
  assert.equal(r.status, 200, JSON.stringify(r.body));
});

const N_CASES = [
  ['N1 bearer only', {}, ENV],
  ['N2 a forged identity without the token', { 'x-box-ops-identity': OWNER }, ENV],
  ['N3 the right token, a non-owner identity', { 'x-box-ops-token': BOX, 'x-box-ops-identity': 'someone@example.net' }, ENV],
  ['N4 a wrong token, the owner identity', { 'x-box-ops-token': BOX + 'x', 'x-box-ops-identity': OWNER }, ENV],
  ['N4b the right token, no identity', { 'x-box-ops-token': BOX }, ENV],
  ['N5 BOX_OPS_TOKEN equal to HARNESS_SECRET', { 'x-box-ops-token': SECRET, 'x-box-ops-identity': OWNER }, { ...ENV, BOX_OPS_TOKEN: SECRET }],
  ['N5b BOX_OPS_TOKEN unset', PROOF, { ...ENV, BOX_OPS_TOKEN: undefined }],
];

for (const [name, headers, env] of N_CASES) {
  test(`${name}: 403 human_proof_required, nothing written`, async () => {
    for (const [k, v] of [['claude_auth.alpha', 'api-key'], ['runner_lock.alpha', 'claude']]) {
      const db = openDb();
      const r = await put(db, k, v, headers, env);
      assert.equal(r.status, 403, `${k}: ${JSON.stringify(r.body)}`);
      assert.equal(r.body.code, 'human_proof_required', 'the code the console shows as a refusal, not a lost session');
      assert.match(r.body.error, /x-human-verdict-token/);
      assert.match(r.body.error, /owner proof/);
      nothingWritten(db, k);
    }
  });
}

test('N6 owner_proof_mode=shadow with no proof is still 403 (shadow never lets a billing write through)', async () => {
  const db = openDb();
  db.prepare("INSERT INTO settings (key,value,note,actor,updated_at) VALUES ('owner_proof_mode','shadow','t','t','t')").run();
  const r = await put(db, 'claude_auth.alpha', 'api-key');
  assert.equal(r.status, 403, JSON.stringify(r.body));
  nothingWritten(db, 'claude_auth.alpha');
});

test('B1 a bad value with a valid owner proof is 400 and the body does not echo the value', async () => {
  for (const [k, v] of [['claude_auth.x', 'foo'], ['claude_auth.x', 'API-KEY'], ['runner_lock.x', 'codex'],
    ['claude_auth.a.b', 'oauth'], ['claude_auth.x', 'sk-ant-api03-fixture-9473']]) {
    const db = openDb();
    const r = await put(db, k, v, PROOF);
    assert.equal(r.status, 400, `${k}=${v}: ${JSON.stringify(r.body)}`);
    assert.ok(!JSON.stringify(r.body).includes(v === 'oauth' ? 'never-matches' : v), `the body echoes ${v}`);
    nothingWritten(db, k);
  }
});

test('X1 a non-billing key with box-ops headers behaves the same as without them', async () => {
  for (const [k, v] of [['account.x', 'own:x'], ['lane.merge-conductor.mc_max_prs', '8']]) {
    const a = openDb(); const b = openDb();
    const with_ = await put(a, k, v, PROOF);
    const without = await put(b, k, v);
    assert.equal(with_.status, without.status, k);
    assert.equal(setting(a, k), setting(b, k), k);
    assert.equal(count(a, 'setting_sigs', k), 0, `${k} is not signed`);
  }
  // A protected switch still needs the human token: the owner proof does not widen it.
  const db = openDb();
  const r = await put(db, 'owner_proof_mode', 'shadow', PROOF);
  assert.equal(r.status, 403, JSON.stringify(r.body));
});

test('X2 the owner proof does not pass the BH-4090 lead_* loosening gate: only a billing key reads it', async () => {
  const db = openDb();
  const K = 'lead_authority.fixture-org.fixture-repo';
  const first = await put(db, K, 'human', { 'x-human-verdict-token': HUMAN });
  assert.equal(first.status, 200, JSON.stringify(first.body));
  const no = await put(db, K, 'lane', PROOF);
  assert.equal(no.status, 403, JSON.stringify(no.body));
  assert.equal(setting(db, K), 'human', 'the loosening wrote nothing');
});

// The console sends these two prefixes to PUT /api/settings/owner, the one path
// on which the coord proxy forwards the owner proof (coord-writes.d/9473-settings-owner.js).
const putOwner = (db, key, value, headers = {}) => worker.fetch(new Request('https://jobs.test/api/settings/owner', {
  method: 'PUT',
  headers: { authorization: `Bearer ${SECRET}`, 'content-type': 'application/json', ...headers },
  body: JSON.stringify({ key, value, actor: 'console' }),
}), { DB: sqliteDB(db), ...ENV }).then(async (res) => ({ status: res.status, body: await res.json().catch(() => null) }));

test('O1 PUT /api/settings/owner writes claude_auth.<p> with the owner proof, signed', async () => {
  const db = openDb();
  const r = await putOwner(db, 'claude_auth.alpha', 'api-key', PROOF);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.signed, true);
  assert.equal(setting(db, 'claude_auth.alpha'), 'api-key');
  assert.equal(auditRows(db, 'claude_auth.alpha'), 1, 'one audit row');
});

test('O2 PUT /api/settings/owner without a proof is 403 human_proof_required and writes nothing', async () => {
  const db = openDb();
  const r = await putOwner(db, 'runner_lock.alpha', 'claude');
  assert.equal(r.status, 403);
  assert.equal(r.body.code, 'human_proof_required');
  nothingWritten(db, 'runner_lock.alpha');
});

test('O3 PUT /api/settings/owner refuses any other key with 400, even with the owner proof', async () => {
  const db = openDb();
  const r = await putOwner(db, 'wip_limit', '3', PROOF);
  assert.equal(r.status, 400, JSON.stringify(r.body));
  assert.equal(setting(db, 'wip_limit'), null);
});
