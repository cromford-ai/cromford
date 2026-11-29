import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';

// BH-10668 (slice C0): a registry project row carries seven optional fields
// (board_base_env, board_token_env, ticket_key_prefix, board_ui_path,
// requester_side, self_actor, short_name). The import, POST and PATCH routes
// validate them, GET returns them, and a null field is no key, so old readers
// see the old row and a row with no field set canonicalises as before (no
// audit row, no version bump). Driven through the worker's fetch handler
// against real SQLite. The schema from schema.d has no field columns: readAll
// must add them (ensureColumns) before it names them.

const SECRET = 'fixture-secret';
const ADMIN = 'fixture-admin-token';
const NOW_MS = Date.parse('2026-11-28T10:00:00Z');
const FIELDS = ['board_base_env', 'board_token_env', 'ticket_key_prefix', 'board_ui_path', 'requester_side', 'self_actor', 'short_name'];

async function open(t) {
  t.mock.timers.enable({ apis: ['Date'], now: NOW_MS });
  const env = await openDb();
  if (!env) t.skip('node:sqlite unavailable on this runtime');
  return env;
}

async function call(env, method, path, { body, admin = ADMIN } = {}) {
  const headers = { authorization: `Bearer ${SECRET}` };
  if (admin !== undefined) headers['x-registry-admin-token'] = admin;
  const init = { method, headers };
  if (body !== undefined) {
    init.body = JSON.stringify(body);
    headers['content-type'] = 'application/json';
  }
  const res = await worker.fetch(new Request(`https://jobs.test${path}`, init), env);
  return { status: res.status, body: await res.json() };
}

const envOf = (DB) => ({ DB, HARNESS_SECRET: SECRET, REGISTRY_ADMIN_TOKEN: ADMIN });
const importIt = (env, body) => call(env, 'POST', '/api/registry/import', { body });
const count = (db, table) => db.prepare(`SELECT COUNT(*) AS n FROM ${table}`).get().n;
const version = (db) => db.prepare('SELECT version FROM registry_meta WHERE id=1').get().version;
const cols = (db) => db.prepare('PRAGMA table_info(registry_projects)').all().map((c) => c.name);
const projOf = (g, name) => g.body.projects.find((p) => p.project === name);

const ZZ_FIELDS = {
  board_base_env: 'FIXZZ_API_BASE', board_token_env: 'FIXZZ_INTERNAL_API_TOKEN', ticket_key_prefix: 'ZZ',
  board_ui_path: '/fixture-board', requester_side: 'client', self_actor: 'Fixture Zz Harness', short_name: 'fixzz',
};

function fixture(zzExtra = {}) {
  return {
    actor: 'registry-seed',
    projects: [
      { project: 'fixture-proj-zz', repo: 'example-org/fixture-proj-zz', prod: 'https://zz.fixture.test', board_prefix: '/api/board', cron_offset: 1, box: 'box-fixture', position: 0, status: 'active', ...zzExtra },
      { project: 'fixture-proj-xx', repo: 'example-org/fixture-proj-xx', prod: '-', board_prefix: '-', cron_offset: 2, box: 'box-fixture', position: 1, status: 'active' },
    ],
    boxes: [{ box: 'box-fixture', box_id: 'fixture', tailnet_ip: null, cost_box: 'fixture', standby_hub_name: null, standby_hub_id: null }],
    lane_boxes: [],
    box_accounts: [],
  };
}

test('V1: an import with the seven fields comes back from GET; readAll added the columns', async (t) => {
  const { db, DB } = await open(t);
  const env = envOf(DB);
  for (const f of FIELDS) assert.equal(cols(db).includes(f), false, `schema.d starts without ${f}`);
  const r = await importIt(env, fixture(ZZ_FIELDS));
  assert.equal(r.status, 200, JSON.stringify(r.body));
  for (const f of FIELDS) assert.equal(cols(db).includes(f), true, `readAll added ${f}`);
  const g = await call(env, 'GET', '/api/registry');
  assert.equal(g.status, 200);
  const zz = projOf(g, 'fixture-proj-zz');
  for (const f of FIELDS) assert.equal(zz[f], ZZ_FIELDS[f], f);
});

test('V2: GET leaves a null field out of the row', async (t) => {
  const { DB } = await open(t);
  const env = envOf(DB);
  assert.equal((await importIt(env, fixture({ short_name: 'fixzz' }))).status, 200);
  const g = await call(env, 'GET', '/api/registry');
  const xx = projOf(g, 'fixture-proj-xx');
  for (const f of FIELDS) assert.equal(Object.hasOwn(xx, f), false, `xx has no ${f} key: ${JSON.stringify(xx)}`);
  const zz = projOf(g, 'fixture-proj-zz');
  assert.equal(zz.short_name, 'fixzz');
  for (const f of FIELDS.filter((x) => x !== 'short_name')) assert.equal(Object.hasOwn(zz, f), false, f);
});

test('V3: secret-shaped and malformed values are refused on import, POST and PATCH, the field named', async (t) => {
  const { db, DB } = await open(t);
  const env = envOf(DB);
  const refused = [
    ['board_token_env', 'sk-ant-api03-fixture'], ['board_token_env', 'ghp_fixture'], ['board_token_env', 'Bearer fixture'],
    ['board_token_env', 'fixture0a3f9c2d1e8b7a6f5c4d3e2f1a0b9c8d7e6f5'], ['board_base_env', 'https://zz.fixture.test'],
    ['board_base_env', ''], ['board_base_env', 'lower_case'], ['ticket_key_prefix', 'zz'], ['ticket_key_prefix', 'ABCDEFGHI'],
    ['board_ui_path', 'board'], ['board_ui_path', '/a b'], ['requester_side', 'Client'], ['short_name', '9zz'],
    ['self_actor', 'Fixture\tHarness'], ['self_actor', 'Fixture\nHarness'], ['self_actor', ' Fixture Harness'],
    ['self_actor', 'Fixture Harness '], ['self_actor', 'Fixture  Harness'], ['self_actor', 7],
  ];
  for (const [f, v] of refused) {
    const r = await importIt(env, fixture({ [f]: v }));
    assert.equal(r.status, 400, `${f}=${JSON.stringify(v)} must be refused on import: ${JSON.stringify(r.body)}`);
    assert.match(r.body.error, new RegExp(`projects\\[0\\]\\.${f}`), `${f}=${JSON.stringify(v)}: ${r.body.error}`);
  }
  assert.equal(count(db, 'registry_projects'), 0);
  assert.equal(version(db), 0);

  assert.equal((await importIt(env, fixture())).status, 200);
  const v1 = version(db);
  const p = await call(env, 'PATCH', '/api/registry/projects/fixture-proj-zz', { body: { board_token_env: 'sk-ant-api03-fixture' } });
  assert.equal(p.status, 400, JSON.stringify(p.body));
  assert.match(p.body.error, /board_token_env/);
  const post = await call(env, 'POST', '/api/registry/projects', {
    body: { project: 'fixture-proj-ww', repo: 'example-org/fixture-proj-ww', prod: '-', board_prefix: '-', cron_offset: 3, box: 'box-fixture', board_base_env: 'Bearer x' },
  });
  assert.equal(post.status, 400, JSON.stringify(post.body));
  assert.match(post.body.error, /board_base_env/);
  assert.equal(version(db), v1, 'nothing written');

  const ok = await call(env, 'PATCH', '/api/registry/projects/fixture-proj-zz', { body: { self_actor: 'system-board Harness' } });
  assert.equal(ok.status, 200, `a value with single spaces and a dash is a name: ${JSON.stringify(ok.body)}`);
});

test('V4: PATCH sets a field and null clears it, one audit row each; an unknown field is still 400', async (t) => {
  const { db, DB } = await open(t);
  const env = envOf(DB);
  assert.equal((await importIt(env, fixture())).status, 200);
  const a0 = count(db, 'registry_audit');
  const set = await call(env, 'PATCH', '/api/registry/projects/fixture-proj-xx', { body: { board_ui_path: '/fixture-board', actor: 'fixture-actor' } });
  assert.equal(set.status, 200, JSON.stringify(set.body));
  assert.equal(set.body.changed, 1);
  assert.equal(projOf(await call(env, 'GET', '/api/registry'), 'fixture-proj-xx').board_ui_path, '/fixture-board');
  assert.equal(count(db, 'registry_audit'), a0 + 1);
  const au = db.prepare("SELECT new_value FROM registry_audit WHERE actor='fixture-actor'").all();
  assert.equal(JSON.parse(au[0].new_value).board_ui_path, '/fixture-board');

  const clr = await call(env, 'PATCH', '/api/registry/projects/fixture-proj-xx', { body: { board_ui_path: null } });
  assert.equal(clr.status, 200, JSON.stringify(clr.body));
  assert.equal(clr.body.changed, 1);
  assert.equal(Object.hasOwn(projOf(await call(env, 'GET', '/api/registry'), 'fixture-proj-xx'), 'board_ui_path'), false);
  assert.equal(count(db, 'registry_audit'), a0 + 2);

  const nope = await call(env, 'PATCH', '/api/registry/projects/fixture-proj-xx', { body: { nope: 'x' } });
  assert.equal(nope.status, 400);
  assert.match(nope.body.error, /nope/);
  assert.equal(count(db, 'registry_audit'), a0 + 2);
});

test('V5: re-import of rows with no field set changes nothing; import without fields over set fields clears them', async (t) => {
  const { db, DB } = await open(t);
  const env = envOf(DB);
  assert.equal((await importIt(env, fixture())).status, 200);
  const v1 = version(db);
  const a1 = count(db, 'registry_audit');
  const again = await importIt(env, fixture());
  assert.equal(again.body.changed, 0);
  assert.equal(version(db), v1);
  assert.equal(count(db, 'registry_audit'), a1);
  // The audit new_value of a row with no field carries no field key.
  const nv = JSON.parse(db.prepare("SELECT new_value FROM registry_audit WHERE key='fixture-proj-xx'").get().new_value);
  for (const f of FIELDS) assert.equal(Object.hasOwn(nv, f), false, `audit new_value has no ${f}`);

  assert.equal((await importIt(env, fixture({ short_name: 'fixzz' }))).body.changed, 1);
  // Restore semantics: the import body is the whole row.
  const back = await importIt(env, fixture());
  assert.equal(back.body.changed, 1);
  assert.equal(Object.hasOwn(projOf(await call(env, 'GET', '/api/registry'), 'fixture-proj-zz'), 'short_name'), false);
});

test('V6: a POST retry without fields over a row with fields is 200 changed 0; POST takes the fields', async (t) => {
  const { db, DB } = await open(t);
  const env = envOf(DB);
  assert.equal((await importIt(env, fixture())).status, 200);
  const body = { project: 'fixture-proj-ww', repo: 'example-org/fixture-proj-ww', prod: '-', board_prefix: '-', cron_offset: 3, box: 'box-fixture' };
  const add = await call(env, 'POST', '/api/registry/projects', { body: { ...body, short_name: 'fixww', board_ui_path: '/b' } });
  assert.equal(add.status, 200, JSON.stringify(add.body));
  assert.equal(add.body.changed, 1);
  const g = projOf(await call(env, 'GET', '/api/registry'), 'fixture-proj-ww');
  assert.deepEqual([g.short_name, g.board_ui_path], ['fixww', '/b']);
  const v = version(db);
  const retry = await call(env, 'POST', '/api/registry/projects', { body });
  assert.equal(retry.status, 200, JSON.stringify(retry.body));
  assert.equal(retry.body.changed, 0);
  assert.equal(version(db), v);
  const diff = await call(env, 'POST', '/api/registry/projects', { body: { ...body, short_name: 'other' } });
  assert.equal(diff.status, 409);
});
