import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';

// BH-11974 F2 and F57: of the caller tokens only the hub's queues a console
// command (the old bearer still can, until BH-11978), and a box token
// reads, claims and answers only its own box's rows. Every token here is
// minted by the real route.
const BEARER = 'bearer-fixture-11974';
const HUB = 'hub-token-fixture-11974';
const BASE = '/api/box-console-commands';

async function fixture() {
  const opened = await openDb();
  assert.ok(opened, 'node:sqlite is required for this suite');
  const { db, DB } = opened;
  const env = { DB, HARNESS_SECRET: BEARER, ENVELOPE_HUB_TOKEN: HUB, HUMAN_VERDICT_SIG_KEY: 'sig-key-fixture-11974' };
  const call = async (auth, method, path, body, headers = {}) => {
    const r = await worker.fetch(new Request(`https://jobs.test${path}`, {
      method, headers: { authorization: `Bearer ${auth}`, 'content-type': 'application/json', ...headers },
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    }), env);
    return { status: r.status, body: await r.json() };
  };
  const mint = async (kind, name, projects) => {
    const r = await call(BEARER, 'POST', '/api/caller/tokens', { kind, name, projects }, { 'x-envelope-hub-token': HUB });
    assert.equal(r.status, 201, JSON.stringify(r.body));
    return r.body.token;
  };
  const create = (auth, id, box) => call(auth, 'POST', BASE, { command_id: id, box, type: 'chat', project: 'project-3', payload: '{}' });
  const row = (id) => db.prepare('SELECT * FROM box_console_commands WHERE command_id=?').get(id) ?? null;
  const count = () => db.prepare('SELECT COUNT(*) n FROM box_console_commands').get().n;
  return { call, mint, create, row, count, hub: await mint('hub', 'hub', ['*']) };
}

test('F2 the hub creates, that box claims and answers; a builder and a box cannot create', async () => {
  const f = await fixture();
  assert.equal((await f.call(f.hub, 'GET', '/api/caller/whoami')).body.kind, 'hub');
  const others = { builder: await f.mint('builder', 'b-1', ['project-3']), box: await f.mint('box', 'box-a', ['project-3']) };
  for (const [who, auth] of Object.entries(others)) {
    const r = await f.create(auth, 'c1', 'box-a');
    assert.deepEqual([r.status, r.body.error], [403, 'caller_not_allowed'], who);
  }
  assert.equal(f.count(), 0, 'no refused create wrote a row');
  const old = await f.create(BEARER, 'c0', 'box-z');
  assert.equal(old.status, 201, 'unmarked: a hub with no hub token still queues with the old bearer (BH-11978)');

  const made = await f.create(f.hub, 'c1', 'box-a');
  assert.deepEqual([made.status, made.body.created], [201, true]);
  assert.equal(f.row('c1').status, 'queued');

  const claimed = await f.call(others.box, 'POST', `${BASE}/claim`, { limit: 5 });
  assert.deepEqual([claimed.status, claimed.body.map((r) => r.command_id)], [200, ['c1']], 'the box comes from the token');
  const done = await f.call(others.box, 'POST', `${BASE}/c1/result`, { ok: 1, result: 'done' });
  assert.equal(done.status, 200, JSON.stringify(done.body));
  assert.deepEqual([f.row('c1').status, f.row('c1').actor], ['done', 'box-a']);
});

test('F57 box-a cannot claim, read or answer a box-b row', async () => {
  const f = await fixture();
  const a = await f.mint('box', 'box-a', ['project-3']); const b = await f.mint('box', 'box-b', ['project-4']);
  await f.create(f.hub, 'cb', 'box-b');
  const mine = [403, 'not_your_name'];
  let r = await f.call(a, 'POST', `${BASE}/claim`, { box: 'box-b', limit: 5 });
  assert.deepEqual([r.status, r.body.error], mine);
  r = await f.call(a, 'POST', `${BASE}/claim`, { limit: 5 });
  assert.deepEqual([r.status, r.body], [200, []], 'its own claim finds nothing');
  r = await f.call(a, 'GET', `${BASE}/cb`);
  assert.deepEqual([r.status, r.body.error, r.body.command], [...mine, undefined]);
  assert.equal(f.row('cb').status, 'queued', 'nothing was claimed');

  assert.equal((await f.call(b, 'POST', `${BASE}/claim`, { box: 'box-b', limit: 5 })).body.length, 1);
  r = await f.call(a, 'POST', `${BASE}/cb/result`, { box: 'box-b', ok: 1 });
  assert.deepEqual([r.status, r.body.error], mine);
  r = await f.call(a, 'POST', `${BASE}/cb/result`, { ok: 1 });
  assert.equal(r.status, 409, 'as itself, box-a does not own the row');
  assert.equal(r.body.command, undefined, 'and the refusal does not show it the row');
  assert.equal(f.row('cb').status, 'claimed');
  assert.equal((await f.call(b, 'GET', `${BASE}/cb`)).body.command.command_id, 'cb');
  assert.equal((await f.call(a, 'GET', `${BASE}/none`)).status, 404);
});

test('a malformed box name is a 400, never read as the token\'s own box', async () => {
  const f = await fixture();
  const a = await f.mint('box', 'box-a', []);
  for (const box of ['box a', 7.5e30, {}, '*']) {
    const r = await f.call(a, 'POST', `${BASE}/claim`, { box, limit: 5 });
    assert.ok(r.status === 400 || r.status === 403, `${JSON.stringify(box)} -> ${r.status}`);
  }
});

test('a builder token never acts for a box; the hub does; the bare bearer still claims (BH-11978)', async () => {
  const f = await fixture();
  await f.create(f.hub, 'c1', 'box-a'); await f.create(f.hub, 'c2', 'box-a');
  const builder = await f.mint('builder', 'b-1', ['project-3']);
  assert.equal((await f.call(builder, 'POST', `${BASE}/claim`, { box: 'box-a', limit: 1 })).status, 403);
  assert.equal((await f.call(builder, 'GET', `${BASE}/c1`)).status, 403);
  assert.equal((await f.call(f.hub, 'POST', `${BASE}/claim`, { box: 'box-a', limit: 1 })).body[0].command_id, 'c1');
  assert.equal((await f.call(BEARER, 'POST', `${BASE}/claim`, { box: 'box-a', limit: 1 })).body[0].command_id, 'c2');
  assert.equal((await f.call(BEARER, 'GET', `${BASE}/c1`)).status, 200, 'the console reads a row through the old bearer');
});

test('expire is the hub\'s: a box token gets 403', async () => {
  const f = await fixture();
  const a = await f.mint('box', 'box-a', []);
  assert.equal((await f.call(a, 'POST', `${BASE}/expire`, { ttl_s: 60 })).status, 403);
  assert.equal((await f.call(f.hub, 'POST', `${BASE}/expire`, { ttl_s: 60 })).status, 200);
  assert.equal((await f.call(BEARER, 'POST', `${BASE}/expire`, { ttl_s: 60 })).status, 200, 'unmarked');
});
