// BH-8922 T7: POST /api/hosted-board/<project>/adopt makes the board the owner
// of a mirrored project, once. The mirror comes from the real intake routes and
// every request goes through the REAL worker.fetch
// (test/lib/hosted-board-mirror.bh-8922.js).
//
//   D1 the tickets are the board's own, external_id stays, the switch is
//      `adopted`, begin is 409, `remaining` lists the connection rows not set
//   D2 a second adopt changes nothing; off by default; the operator only
//   D3 a live lease, an open write and an unfinished first copy are each a 409
//      with a reason and 0 changes; after the lease expires adopt works, and
//      the late tick writes nothing
//   D4 a tick, a write or a twin that lands between the check and the batch
//   D5 one way: the switch row set back to 1 starts no tick and stores nothing;
//      a mirror that was not adopted gets its next ticks
import test from 'node:test';
import assert from 'node:assert/strict';
import { recordHostedBoardPrLinks } from '../src/lib/hosted-board-pr-link.js';
import {
  SECRET, fresh, call, setting, rows, count, ticketRow, dump, issue, seat, begin, step, tk, cm, tick, at, P, BOARD,
} from './lib/hosted-board-mirror.bh-8922.js';

const adopt = (E, p, cred) => call(E, 'POST', `${P(p)}/adopt`, { ...cred, body: {}, headers: { 'idempotency-key': 'k-adopt' } });
const switchOf = (E, p) => rows(E, 'SELECT value FROM settings WHERE key=?', `tracker_mirror.${p}`)[0]?.value;
const registry = (E, project, prefix) => E.db.prepare(`INSERT INTO projects (project, repo, board_api_prefix, cron_offset, created_at, updated_at)
  VALUES (?,?,?,0,?,?)`).run(project, `Acme/${project}`, prefix, at(0), at(0));

// An operator, the adopt switch on, and one mirrored project of two tickets.
async function seed(t, p, hooks) {
  const E = await fresh(t, hooks); if (!E) return {};
  setting(E, 'hosted_board.adopt_enabled', '1');
  const op = { token: await issue(E, '*', null, 'operator') };
  await tick(E, p, [[tk('CROM-1'), [cm('1')]], [tk('CROM-2', { status: 'done' }), []]]);
  return { E, op };
}

async function refused(E, p, cred, error, reason) {
  const before = dump(E);
  const r = await adopt(E, p, cred);
  assert.deepEqual([r.status, r.body.error], [409, error], r.text);
  assert.match(r.body.reason, reason);
  assert.equal(dump(E), before, `${error}: nothing was written`);
  return r.body;
}

test('D1 adopt gives the tickets to the board and ends the mirror', async (t) => {
  const { E, op } = await seed(t, 'd1'); if (!E) return;
  await tick(E, 'd1other', [[tk('CROM-1'), []]]);
  const was = ticketRow(E, 'd1', 'CROM-1');
  const other = rows(E, "SELECT * FROM hosted_board_tickets WHERE project='d1other'");
  const r = await adopt(E, 'd1', op);
  assert.equal(r.status, 200, r.text);
  assert.deepEqual([r.body.adopted, r.body.tickets], [true, 2]);
  assert.equal('already' in r.body, false);

  assert.deepEqual(ticketRow(E, 'd1', 'CROM-1'), { ...was, source: 'hosted' }, 'only the source changes');
  assert.equal(ticketRow(E, 'd1', 'CROM-2').source, 'hosted', 'a finished ticket too');
  assert.equal(switchOf(E, 'd1'), 'adopted');
  assert.deepEqual(rows(E, "SELECT kind, actor, ticket_id, payload FROM hosted_board_events WHERE project='d1'"),
    [{ kind: 'adopted', actor: 'operator', ticket_id: '', payload: '{"source":"jira"}' }]);
  assert.deepEqual(rows(E, "SELECT * FROM hosted_board_tickets WHERE project='d1other'"), other, 'another project is not touched');
  assert.equal(switchOf(E, 'd1other'), '1');

  const b = await step(E, 'd1', 'begin', { source: 'jira', keyPrefix: 'CROM', box: 'box-a' });
  assert.deepEqual([b.status, b.body.error], [409, 'adopted']);
  const board = (await call(E, 'GET', `${P('d1')}/boards`, op)).body.boards[0];
  assert.equal(board.mirror.state, 'adopted');

  // The board owns it now: each write that was refused or recorded is direct.
  const post = (path, body) => call(E, 'POST', `${P('d1')}/tickets/CROM-1/${path}`, { ...op, body, headers: { 'idempotency-key': path } });
  assert.equal((await post('comments', { body: 'hi' })).status, 201);
  assert.equal((await post('assign', { kind: 'agent', id: 'builder' })).status, 200);
  assert.equal((await post('move', { toStatus: 'review' })).body.status, 'review');
  assert.equal(count(E, 'hosted_board_tracker_writes', 'd1'), 0);
  const made = await call(E, 'POST', BOARD('d1'), { ...op, body: { title: 'after' } });
  assert.deepEqual([made.status, made.body.key], [201, 'CROM-3'], made.text);
});

test('D1 a PR links a ticket after the adopt', async (t) => {
  const { E, op } = await seed(t, 'd1p'); if (!E) return;
  registry(E, 'd1p', '/api/hosted-board/d1p');
  const pr = () => recordHostedBoardPrLinks(E.env, at(0), 'pull_request', {
    action: 'opened', number: 9, repository: { full_name: 'Acme/d1p' },
    pull_request: { number: 9, state: 'open', title: 'x', body: 'Fixes CROM-1', html_url: 'https://github.com/Acme/d1p/pull/9' },
  });
  assert.equal((await pr()).linked, 0);
  assert.equal((await adopt(E, 'd1p', op)).status, 200);
  assert.equal((await pr()).linked, 1);
});

test('D1 remaining lists the connection rows that are not set, and only those', async (t) => {
  const { E, op } = await seed(t, 'd1-r'); if (!E) return;
  const adapter = { where: 'settings', row: 'tracker_adapter.d1-r', value: 'board' };
  const prefix = { where: 'project registry', row: 'board_api_prefix', value: '/api/hosted-board/d1-r' };
  const token = { where: 'env/d1-r.env', row: 'D1_R_API_BASE and D1_R_INTERNAL_API_TOKEN', value: 'bin/jobs-client.sh hosted-board-token issue d1-r CROM' };
  setting(E, 'tracker_adapter.d1-r', 'jira');
  const remaining = async () => (await adopt(E, 'd1-r', op)).body.remaining;
  assert.deepEqual(await remaining(), [adapter, prefix, token], 'the first adopt');
  // Asked again, the answer follows the rows.
  registry(E, 'd1-r', '/api/internal');
  setting(E, 'tracker_adapter.d1-r', 'board');
  assert.deepEqual(await remaining(), [prefix, token]);
  E.db.prepare("UPDATE projects SET board_api_prefix='/api/hosted-board/d1-r' WHERE project='d1-r'").run();
  const lane = await issue(E, 'd1-r', 'CROM');
  assert.deepEqual(await remaining(), []);
  assert.equal((await call(E, 'GET', `${P('d1-r')}/boards`, { token: lane })).status, 200);
  E.db.prepare("UPDATE hosted_board_tokens SET revoked_at=? WHERE project='d1-r'").run(at(0));
  assert.deepEqual(await remaining(), [token], 'a revoked token is no token');
});

test('D1 the settings API shows the new switch at once', async (t) => {
  const { E, op } = await seed(t, 'd1s'); if (!E) return;
  E.env.SETTINGS_CACHE_TTL_S = '60';
  const read = async () => (await call(E, 'GET', '/api/settings', { token: SECRET })).body.settings
    .find((s) => s.key === 'tracker_mirror.d1s').value;
  assert.equal(await read(), '1');
  assert.equal((await adopt(E, 'd1s', op)).status, 200);
  assert.equal(await read(), 'adopted');
});

test('D2 a second adopt is 200 already and writes nothing', async (t) => {
  const { E, op } = await seed(t, 'd2'); if (!E) return;
  assert.equal((await adopt(E, 'd2', op)).status, 200);
  const before = dump(E);
  const r = await adopt(E, 'd2', op);
  assert.equal(r.status, 200, r.text);
  assert.deepEqual([r.body.adopted, r.body.already], [true, true]);
  assert.equal(dump(E), before);
});

test('D2 adopt is off until hosted_board.adopt_enabled is 1', async (t) => {
  const { E, op } = await seed(t, 'd2o'); if (!E) return;
  E.db.prepare("DELETE FROM settings WHERE key='hosted_board.adopt_enabled'").run();
  await refused(E, 'd2o', op, 'adopt_disabled', /hosted_board\.adopt_enabled/);
  for (const v of ['0', '', 'true', '11']) {
    setting(E, 'hosted_board.adopt_enabled', v);
    await refused(E, 'd2o', op, 'adopt_disabled', /hosted_board\.adopt_enabled/);
  }
});

test('D2 only the operator adopts', async (t) => {
  const { E } = await seed(t, 'd2r'); if (!E) return;
  const lane = { token: await issue(E, 'd2r', 'CROM') };
  const seats = ['owner', 'member', 'viewer'].map((r) => [r, seat(E, 'd2r', r)]);
  const before = dump(E);
  for (const [role, cred] of [['system', lane], ...seats]) {
    const r = await adopt(E, 'd2r', cred);
    assert.deepEqual([r.status, r.body], [403, { error: 'forbidden', role, need: 'adopt' }]);
  }
  for (const cred of [{}, { token: SECRET }, { token: 'tok-fixture-none' }]) assert.equal((await adopt(E, 'd2r', cred)).status, 401);
  assert.equal(dump(E), before);
});

test('D2 a project with no mirror is 409', async (t) => {
  const { E, op } = await seed(t, 'd2n'); if (!E) return;
  await refused(E, 'nosuch', op, 'not_mirrored', /nosuch/);
  await issue(E, 'd2own', 'OWN');
  await refused(E, 'd2own', op, 'not_mirrored', /d2own/);
});

test('D3 a live lease is 409 mid_tick; when it expires adopt works and the late tick writes nothing', async (t) => {
  const { E, op } = await seed(t, 'd3'); if (!E) return;
  const { lease } = await begin(E, 'd3');
  const until = rows(E, "SELECT mirror_lease_until u FROM hosted_board_boards WHERE project='d3'")[0].u;
  const body = await refused(E, 'd3', op, 'mid_tick', /tick/);
  assert.equal(body.until, until);
  assert.ok(body.reason.includes(until));

  E.db.prepare("UPDATE hosted_board_boards SET mirror_lease_until=? WHERE project='d3'").run(at(-1));
  assert.equal((await adopt(E, 'd3', op)).status, 200);
  const after = dump(E);
  for (const [name, b] of [
    ['diff', { rows: [] }], ['apply', { ticket: tk('CROM-1', { title: 'late' }), comments: [cm('9')] }],
    ['write', { id: 'w', to: 'sending' }], ['end', { ok: true, watermark: at(0) }],
  ]) {
    const r = await step(E, 'd3', name, { lease, ...b });
    assert.deepEqual([r.status, r.body.error], [409, 'lease_lost'], name);
  }
  assert.equal(dump(E), after);
});

test('D3 an open write is 409 writes_open in each open state; a finished one is not', async (t) => {
  const { E, op } = await seed(t, 'd3w'); if (!E) return;
  const w = await call(E, 'POST', `${P('d3w')}/tickets/CROM-1/comments`, { ...op, body: { body: 'hi' }, headers: { 'idempotency-key': 'c' } });
  assert.equal(w.status, 202, w.text);
  const to = (s) => E.db.prepare('UPDATE hosted_board_tracker_writes SET status=? WHERE id=?').run(s, w.body.write.id);
  for (const s of ['pending', 'sending', 'sent']) {
    to(s);
    await refused(E, 'd3w', op, 'writes_open', /^1 write/);
  }
  // Paused, with the write still open: the same.
  setting(E, 'tracker_mirror.d3w', '0');
  await refused(E, 'd3w', op, 'writes_open', /tracker_mirror\.d3w/);
  to('failed');
  assert.equal((await adopt(E, 'd3w', op)).status, 200, 'a paused mirror can be adopted');
  assert.equal(switchOf(E, 'd3w'), 'adopted');
});

test('D3 a first copy that is not complete is 409 first_copy', async (t) => {
  const { E, op } = await seed(t, 'd3x'); if (!E) return;
  setting(E, 'tracker_mirror.d3f', '1');
  const { lease } = await begin(E, 'd3f');
  assert.equal((await step(E, 'd3f', 'apply', { lease, ticket: tk('CROM-1'), comments: [] })).status, 200);
  // A good tick with tickets left to read ends with no watermark.
  assert.equal((await step(E, 'd3f', 'end', { lease, ok: true })).status, 200);
  await refused(E, 'd3f', op, 'first_copy', /first copy/);
});

// What lands between the check and the batch: the hook runs before the first
// write of the batch.
for (const [name, race, status, error] of [
  ['a tick', (E) => E.db.prepare("UPDATE hosted_board_boards SET mirror_lease_id='box-b.1', mirror_lease_until=? WHERE project='d4'").run(at(300)), 409, 'mid_tick'],
  ['a recorded write', (E) => E.db.prepare(`INSERT INTO hosted_board_tracker_writes (id, project, ticket_id, source, external_id, verb, payload,
    actor_id, status, created_at) VALUES ('w1','d4','x','jira','CROM-1','comment','{}','op','pending',?)`).run(at(0)), 409, 'writes_open'],
  ['a twin', (E) => setting(E, 'tracker_mirror.d4', 'adopted'), 200, undefined],
]) {
  test(`D4 ${name} that lands under the adopt wins, and the adopt changes nothing`, async (t) => {
    let run = null;
    const { E, op } = await seed(t, 'd4', { beforeRun: () => { if (run) run(); } }); if (!E) return;
    let after = null;
    run = () => { run = null; race(E); after = dump(E); };
    const r = await adopt(E, 'd4', op);
    assert.ok(after, 'the race ran');
    assert.deepEqual([r.status, r.body.error], [status, error], r.text);
    if (status === 200) assert.equal(r.body.already, true);
    assert.equal(dump(E), after);
  });
}

// The switch row is a settings row, so anyone who can set one can write 1 again.
for (const [name, change] of [
  ['set to 1', () => {}],
  ['deleted, then set to 1', (E, p) => E.db.prepare('DELETE FROM settings WHERE key=?').run(`tracker_mirror.${p}`)],
]) {
  test(`D5 after an adopt the switch row ${name} does not start the mirror again`, async (t) => {
    const { E, op } = await seed(t, 'd5'); if (!E) return;
    assert.equal((await adopt(E, 'd5', op)).status, 200);
    const body = { source: 'jira', keyPrefix: 'CROM', box: 'box-a' };
    const { reason } = (await step(E, 'd5', 'begin', body)).body;
    assert.match(reason, /was adopted/);
    change(E, 'd5');
    setting(E, 'tracker_mirror.d5', '1');
    const before = dump(E);
    const r = await step(E, 'd5', 'begin', body);
    assert.deepEqual([r.status, r.body], [409, { error: 'adopted', reason }], r.text);
    // With no lease there is no apply: the next ticket of the tracker stays out.
    const late = await step(E, 'd5', 'apply', { lease: r.body.lease ?? 'none', ticket: tk('CROM-9'), comments: [] });
    assert.deepEqual([late.status, late.body.error], [409, 'lease_lost']);
    assert.equal(dump(E), before, 'nothing was written');
    assert.equal(rows(E, "SELECT id FROM hosted_board_tickets WHERE project='d5' AND source='jira'").length, 0);
  });
}

test('D5 an adopted board takes a new ticket, also when its settings row is changed or gone', async (t) => {
  const { E, op } = await seed(t, 'd5c'); if (!E) return;
  assert.equal((await adopt(E, 'd5c', op)).status, 200);
  const create = (n) => call(E, 'POST', `${P('d5c')}/boards/product-board/tickets`, { ...op, body: { title: `mine ${n}` } });
  for (const state of ['adopted', '0', '1']) {
    setting(E, 'tracker_mirror.d5c', state);
    const r = await create(state);
    assert.equal(r.status, 201, `${state}: ${r.text}`);
  }
  E.db.prepare("DELETE FROM settings WHERE key='tracker_mirror.d5c'").run();
  assert.equal((await create('gone')).status, 201);
});

test('D5 a mirror that was not adopted gets its second and third tick, beside an adopted one', async (t) => {
  const { E, op } = await seed(t, 'd5n'); if (!E) return;
  await tick(E, 'd5other', [[tk('CROM-1'), []]]);
  assert.equal((await adopt(E, 'd5other', op)).status, 200);
  await tick(E, 'd5n', [[tk('CROM-3'), []]]);
  setting(E, 'tracker_mirror.d5n', '0');
  await tick(E, 'd5n', [[tk('CROM-4'), []]]);
  assert.deepEqual(rows(E, "SELECT key, source FROM hosted_board_tickets WHERE project='d5n' ORDER BY number"),
    [1, 2, 3, 4].map((n) => ({ key: `CROM-${n}`, source: 'jira' })));
});
