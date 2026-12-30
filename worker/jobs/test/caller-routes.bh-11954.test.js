import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { d1, openDb } from './lib/d1-sqlite.bh-1030.js';

// BH-11974 (BH-11954 C0): POST /api/caller/tokens and GET /api/caller/whoami
// through worker.fetch over the real schema in node:sqlite.
const BEARER = 'bearer-fixture-11974';
const HUB = 'hub-token-fixture-11974';
const HUMAN = 'human-fixture-11974';
const BASE_ENV = {
  HARNESS_SECRET: BEARER, HUMAN_VERDICT_SIG_KEY: 'sig-key-fixture-11974', ENVELOPE_HUB_TOKEN: HUB, HUMAN_VERDICT_TOKEN: HUMAN,
  LEAD_VERDICT_TOKEN: 'lead-fixture-11974', BOX_OPS_TOKEN: 'boxops-fixture-11974', BOX_OPS_OWNERS: 'owner@example.test',
};

async function fixture(over = {}, hooks) {
  const opened = await openDb();
  assert.ok(opened, 'node:sqlite is required for this suite');
  const { db } = opened;
  const seen = [];
  const inner = d1(db, hooks);
  const DB = { ...inner, prepare: (sql) => { seen.push(sql); return inner.prepare(sql); } };
  const env = { ...BASE_ENV, DB, ...over };
  const call = async (method, path, { auth = BEARER, body, headers = {} } = {}) => {
    const res = await worker.fetch(new Request(`https://jobs.test${path}`, {
      method, headers: { authorization: `Bearer ${auth}`, 'content-type': 'application/json', ...headers },
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    }), env);
    const text = await res.text();
    return { status: res.status, text, body: JSON.parse(text), cache: res.headers.get('cache-control') };
  };
  const mint = (body, headers = { 'x-envelope-hub-token': HUB }, auth) => call('POST', '/api/caller/tokens', { body, headers, auth });
  const audit = () => db.prepare("SELECT * FROM config_changes WHERE kind='caller_token' ORDER BY id").all();
  return { db, call, mint, audit, seen };
}
const box = (over = {}) => ({ kind: 'box', name: 'box-a', projects: ['project-3'], ...over });

test('C1 mint then whoami for each kind, with one audit row that holds no token', async () => {
  const f = await fixture();
  const hours = { hub: 24, box: 168, builder: 72, lane: 24, operator: 720, enrol: 168 };
  for (const [kind, h] of Object.entries(hours)) {
    const projects = kind === 'hub' || kind === 'operator' ? ['*'] : ['project-3', 'project-4'];
    const job = kind === 'builder' ? 'job-7' : undefined;
    const m = await f.mint({ kind, name: `${kind}-1`, projects, job }, { 'x-envelope-hub-token': HUB, 'x-human-verdict-token': HUMAN });
    assert.equal(m.status, 201, m.text);
    assert.equal(m.cache, 'no-store');
    assert.deepEqual([m.body.kind, m.body.name, m.body.exp - m.body.iat], [kind, `${kind}-1`, h * 3600]);
    const w = await f.call('GET', '/api/caller/whoami', { auth: m.body.token });
    assert.deepEqual([w.status, w.body.kind, w.body.name, w.body.projects, w.body.job], [200, kind, `${kind}-1`, projects, job ?? null]);
    const rows = f.audit();
    const row = rows.at(-1);
    assert.equal(row.name, `${kind}:${kind}-1`);
    const after = JSON.parse(row.after_json);
    assert.deepEqual([after.kind, after.name, after.projects, after.job, after.iat, after.exp],
      [kind, `${kind}-1`, projects, job ?? null, m.body.iat, m.body.exp]);
    const [, claims, sig] = m.body.token.split('.');
    for (const part of ['hc1.', claims, sig, HUB]) assert.ok(!JSON.stringify(row).includes(part), `the audit row holds ${part}`);
  }
  assert.equal(f.audit().length, 6);
  const list = await f.call('GET', '/api/config-changes?kind=caller_token');
  assert.equal(list.status, 200, list.text);
  assert.equal(list.body.changes.length, 6, 'the existing audit read lists them');
});

test('C2 the old bearer reads back as legacy, lead, console or operator', async () => {
  const f = await fixture();
  const kind = async (headers) => (await f.call('GET', '/api/caller/whoami', { headers })).body.kind;
  const ops = { 'x-box-ops-token': BASE_ENV.BOX_OPS_TOKEN };
  assert.equal(await kind({}), 'legacy');
  assert.equal(await kind({ 'x-lead-verdict-token': BASE_ENV.LEAD_VERDICT_TOKEN }), 'lead');
  assert.equal(await kind({ ...ops, 'x-box-ops-identity': 'guest@example.test' }), 'console');
  assert.equal(await kind({ ...ops, 'x-box-ops-identity': 'owner@example.test' }), 'operator');
});

test('C3 who may mint', async () => {
  const f = await fixture();
  assert.equal((await f.mint(box(), {})).status, 403, 'no hub token');
  assert.equal((await f.mint(box(), { 'x-envelope-hub-token': `${HUB}x` })).status, 403);
  assert.equal((await f.mint(box(), { 'x-human-verdict-token': HUMAN })).status, 403, 'the human token is not the hub token');
  const op = { kind: 'operator', name: 'op', projects: ['*'] };
  assert.equal((await f.mint(op)).status, 403, 'operator without the human token');
  assert.equal(f.audit().length, 0, 'a refusal writes nothing');
  assert.equal((await f.mint(op, { 'x-envelope-hub-token': HUB, 'x-human-verdict-token': HUMAN })).status, 201);
  const b = (await f.mint(box())).body.token;
  assert.ok(b);
  assert.equal((await f.mint(box(), { 'x-envelope-hub-token': HUB }, b)).status, 403, 'a box token never mints');
  const h = (await f.mint({ kind: 'hub', name: 'hub', projects: ['*'] })).body.token;
  assert.equal((await f.mint(box(), { 'x-envelope-hub-token': HUB }, h)).status, 201, 'a hub token mints');
  assert.equal(f.audit().at(-1).actor, 'hub');

  const noHub = await fixture({ ENVELOPE_HUB_TOKEN: undefined });
  assert.equal((await noHub.mint(box())).status, 503);
  const noKey = await fixture({ HUMAN_VERDICT_SIG_KEY: undefined });
  assert.equal((await noKey.mint(box())).status, 503);
  assert.equal(noKey.audit().length, 0);
});

test('C4 bad claims are 400 and write nothing', async () => {
  const f = await fixture();
  for (const b of [{}, box({ kind: 'Box' }), box({ kind: 'legacy' }), box({ name: 'box a' }), box({ name: ' box-a' }), box({ projects: ['*'] }),
    box({ projects: 'project-3' }), box({ projects: undefined }), box({ job: 'A b' }), box({ job: 7 }), box({ kind: '__proto__' }),
    box({ projects: Array.from({ length: 41 }, (_, i) => `p${i}`) }), []]) {
    const r = await f.mint(b);
    assert.equal(r.status, 400, `${JSON.stringify(b)} -> ${r.text}`);
  }
  assert.equal(f.audit().length, 0);
});

test('C5 a failed audit write returns no token', async () => {
  const f = await fixture({}, { beforeRun: (sql) => { if (/INSERT INTO config_changes/.test(sql)) throw new Error('fixture: disk full'); } });
  const r = await f.mint(box());
  assert.equal(r.status, 503, r.text);
  assert.ok(!r.text.includes('hc1.'));
  assert.equal(f.audit().length, 0);
});

test('C6 the lifetime is the settings row, else the code fallback', async () => {
  const f = await fixture();
  const life = async () => { const m = (await f.mint(box())).body; return (m.exp - m.iat) / 3600; };
  const set = (v) => f.db.prepare("UPDATE settings SET value=? WHERE key='caller_auth.ttl_h.box'").run(v);
  assert.equal(f.db.prepare("SELECT COUNT(*) n FROM settings WHERE key LIKE 'caller_auth.ttl_h.%'").get().n, 6, 'the seed');
  assert.equal(await life(), 168);
  set('2'); assert.equal(await life(), 2);
  set('8760'); assert.equal(await life(), 8760);
  for (const bad of ['0', '8761', '1.5', '-3', 'ten', '']) { set(bad); assert.equal(await life(), 168, `row ${JSON.stringify(bad)}`); }
  f.db.prepare("DELETE FROM settings WHERE key='caller_auth.ttl_h.box'").run();
  assert.equal(await life(), 168, 'no row');
  f.db.exec('DROP TABLE settings');
  assert.equal((await f.mint(box())).status, 503, 'an unreadable lifetime mints nothing');
});

test('C7 the check adds 0 D1 statements', async () => {
  const f = await fixture();
  const tok = (await f.mint({ kind: 'hub', name: 'hub', projects: ['*'] })).body.token;
  assert.match(String(tok), /^hc1\./, 'not vacuous: a real token');
  await f.call('GET', '/api/box-console-commands/none');
  const count = async (auth) => { f.seen.length = 0; const r = await f.call('GET', '/api/box-console-commands/none', { auth }); assert.equal(r.status, 404); return f.seen.length; };
  const old = await count(BEARER);
  assert.ok(old > 0, 'not vacuous: the route reads D1');
  assert.equal(await count(tok), old);
  f.seen.length = 0;
  assert.equal((await f.call('GET', '/api/caller/whoami', { auth: tok })).status, 200);
  assert.equal(f.seen.length, 0);
});
