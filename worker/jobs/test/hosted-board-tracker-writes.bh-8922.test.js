// BH-8922 T4: a write on a mirrored ticket is recorded once, for the box lane
// to send. The tickets come from the real intake routes, the writes go through
// the REAL worker.fetch (test/lib/hosted-board-mirror.bh-8922.js).
//
//   W1 the decision table: source, verb, body and mirror state -> the answer
//   W2 a recorded write answers 202 and leaves the ticket and its comments as
//      they are; one write, one event and one wake; a replay adds none
//   W3 an unsupported turn and any assign: 409 with a reason, 0 write rows
//   W4 NEW TICKET on a mirrored board is 409, and works after an adopt
//   W5 a PR that names a mirrored ticket links nothing; a recorded write makes
//      no webhook delivery, and a hosted write still does
//   W6 the ticket page and the board list show the mirror
//   W7 one open move per ticket, also under a race; roles still apply; a ticket
//      adopted under the request is a 409 and records nothing
//   W8 a mirrored ticket never says that an assign starts a build (BH-8921)
//   W9 a mention of an agent on a mirrored ticket is one recorded write and no
//      mention wake
import test from 'node:test';
import assert from 'node:assert/strict';
import { MIRROR_SOURCES } from '../src/lib/tracker-mirror-sources.js';
import { recordHostedBoardPrLinks } from '../src/lib/hosted-board-pr-link.js';
import {
  fresh, call, setting, rows, count, ticketRow, dump, issue, seat, begin, step, tk, cm, tick, at, P, BOARD,
} from './lib/hosted-board-mirror.bh-8922.js';

const VERB_PATH = { comment: 'comments', move: 'move', turn: 'turn', assign: 'assign' };
const post = (E, p, key, verb, cred, body, idem = `k-${verb}-${key}`) =>
  call(E, 'POST', `${P(p)}/tickets/${key}/${VERB_PATH[verb]}`, { ...cred, body, headers: idem ? { 'idempotency-key': idem } : {} });
const writes = (E, p) => rows(E, 'SELECT * FROM hosted_board_tracker_writes WHERE project=? ORDER BY rowid', p);
const registry = (E, project, repo) => E.db.prepare(`INSERT INTO projects (project, repo, board_api_prefix, cron_offset, created_at, updated_at)
  VALUES (?,?,?,0,?,?)`).run(project, repo, `/api/hosted-board/${project}`, at(0), at(0));

// A mirrored project with one ticket, and its lane token.
async function seed(E, p, source = 'jira') {
  const ext = source === 'github-issues' ? '1' : 'CROM-1';
  await tick(E, p, [[tk(ext), [cm('1')]]], { source });
  return { token: await issue(E, p, 'CROM') };
}

test('W1 the decision table of a write on a mirrored ticket', async (t) => {
  const E = await fresh(t); if (!E) return;
  const table = [
    // source, verb, body, setup, status, error
    ['jira', 'comment', { body: 'hi' }, null, 202],
    ['jira', 'comment', { body: 'hi', isInternal: false }, null, 202],
    ['jira', 'comment', { body: 'hi', isInternal: true }, null, 409, 'mirrored'],
    ['linear', 'comment', { body: 'hi' }, null, 202],
    ['github-issues', 'comment', { body: 'hi' }, null, 202],
    ['jira', 'move', { toStatus: 'review' }, null, 202],
    ['linear', 'move', { toStatus: 'done' }, null, 202],
    ['jira', 'move', { toStatus: 'todo' }, null, 200],
    ['github-issues', 'move', { toStatus: 'closed' }, null, 202],
    ['github-issues', 'move', { toStatus: 'todo' }, 'closed', 202],
    ['github-issues', 'move', { toStatus: 'todo' }, null, 200],
    ['github-issues', 'move', { toStatus: 'in_progress' }, null, 409, 'mirrored'],
    ['github-issues', 'move', { toStatus: 'review' }, null, 409, 'mirrored'],
    ['github-issues', 'move', { toStatus: 'done' }, null, 409, 'mirrored'],
    ['jira', 'turn', { to: 'client' }, 'field', 202],
    ['jira', 'turn', { to: 'client' }, null, 409, 'mirrored'],
    ['linear', 'turn', { to: 'client' }, 'field', 409, 'mirrored'],
    ['github-issues', 'turn', { to: 'client' }, 'field', 409, 'mirrored'],
    ['jira', 'assign', { kind: 'agent', id: 'builder' }, 'field', 409, 'mirrored'],
    ['linear', 'assign', { kind: 'agent', id: 'builder' }, null, 409, 'mirrored'],
    ['github-issues', 'assign', { kind: 'agent', id: 'builder' }, null, 409, 'mirrored'],
    ['jira', 'comment', { body: 'hi' }, 'off', 409, 'mirrored'],
    ['jira', 'move', { toStatus: 'todo' }, 'off', 409, 'mirrored'],
    ['jira', 'comment', { body: 'hi' }, 'norow', 409, 'mirrored'],
    ['jira', 'comment', { body: 'hi' }, 'othersource', 409, 'mirrored'],
    // A bad body is a 400 before any of it.
    ['jira', 'comment', { body: ' ' }, null, 400, 'body'],
    ['jira', 'move', { toStatus: 'In Review' }, null, 400, 'toStatus'],
    ['jira', 'turn', { to: 'nobody' }, null, 400, 'to'],
    ['jira', 'assign', { kind: 'robot' }, null, 400, 'assignee'],
    // A write that would be recorded needs a key; a refused one does not.
    ['jira', 'comment', { body: 'hi' }, 'nokey', 400, 'idempotency_key'],
    ['jira', 'move', { toStatus: 'review' }, 'nokey', 400, 'idempotency_key'],
    ['jira', 'assign', { kind: 'agent', id: 'builder' }, 'nokey', 409, 'mirrored'],
    ['jira', 'move', { toStatus: 'todo' }, 'nokey', 200],
  ];
  for (const source of MIRROR_SOURCES.keys()) {
    for (const verb of ['comment', 'move', 'turn', 'assign']) {
      assert.ok(table.some((r) => r[0] === source && r[1] === verb), `the table has ${source} ${verb}`);
    }
  }
  for (const [i, [source, verb, body, setup, status, error]] of table.entries()) {
    const p = `w1-${i}`;
    const cred = await seed(E, p, source);
    if (setup === 'field') setting(E, `tracker_jira.${p}.waiting_on_field`, 'customfield_10');
    if (setup === 'off') setting(E, `tracker_mirror.${p}`, '0');
    if (setup === 'norow') E.db.prepare('DELETE FROM settings WHERE key=?').run(`tracker_mirror.${p}`);
    if (setup === 'othersource') E.db.prepare("UPDATE hosted_board_tickets SET source='linear' WHERE project=?").run(p);
    if (setup === 'closed') E.db.prepare("UPDATE hosted_board_tickets SET status='closed' WHERE project=?").run(p);
    const what = `${i} ${source} ${verb} ${JSON.stringify(body)} ${setup}`;
    const before = dump(E);
    const r = await post(E, p, 'CROM-1', verb, cred, body, setup === 'nokey' ? null : 'k1');
    assert.equal(r.status, status, `${what}: ${r.text}`);
    if (error) assert.equal(r.body.error, error, what);
    if (error === 'mirrored') {
      assert.match(r.body.reason, /^CROM-1 is mirrored from /, what);
      assert.match(r.body.reason, new RegExp(setup === 'othersource' ? 'linear' : source), what);
    }
    if (status === 202) {
      assert.deepEqual(r.body.write, { id: writes(E, p)[0].id, verb, status: 'pending' }, what);
      assert.equal(writes(E, p).length, 1, what);
    } else {
      assert.equal(dump(E), before, `${what} writes nothing`);
    }
  }
});

test('W2 a recorded write leaves the ticket as the tracker has it; a replay adds nothing', async (t) => {
  const E = await fresh(t); if (!E) return;
  const cred = await seed(E, 'w2');
  registry(E, 'w2', 'Acme/w2');
  setting(E, 'tracker_jira.w2.waiting_on_field', 'customfield_10');
  const ticket = JSON.stringify(ticketRow(E, 'w2', 'CROM-1'));
  const comments = JSON.stringify(rows(E, "SELECT * FROM hosted_board_comments WHERE project='w2'"));
  const cases = [
    ['comment', { body: 'fixture-comment-text' }, { body: 'fixture-comment-text' }],
    ['move', { toStatus: 'review' }, { from: 'todo', to: 'review' }],
    ['turn', { to: 'client' }, { from: 'team', to: 'client' }],
  ];
  for (const [i, [verb, body, payload]] of cases.entries()) {
    const r = await post(E, 'w2', 'CROM-1', verb, cred, body);
    assert.equal(r.status, 202, r.text);
    assert.deepEqual([r.body.key, r.body.status, r.body.waitingOn, r.body.commentCount], ['CROM-1', 'todo', 'team', 1], 'the unchanged ticket');
    const again = await post(E, 'w2', 'CROM-1', verb, cred, body);
    assert.equal(again.status, 202);
    assert.equal(again.text, r.text, 'the stored answer');
    assert.equal(writes(E, 'w2').length, i + 1);
    const w = writes(E, 'w2')[i];
    assert.deepEqual([w.id, w.verb, w.status, w.source, w.external_id, w.actor_id, w.actor_name, JSON.parse(w.payload)],
      [r.body.write.id, verb, 'pending', 'jira', 'CROM-1', 'system', 'System Harness', payload]);
    const ev = rows(E, "SELECT kind, actor, payload FROM hosted_board_events WHERE project='w2' ORDER BY id");
    assert.equal(ev.length, i + 1);
    assert.equal(ev[i].kind, 'write_requested');
    const said = JSON.parse(ev[i].payload);
    assert.deepEqual([said.writeId, said.verb], [w.id, verb]);
    assert.ok(!ev[i].payload.includes('fixture-comment-text'), 'the event has no comment text');
    const wk = rows(E, "SELECT repo, kind, key FROM wakes WHERE repo='Acme/w2' ORDER BY id");
    assert.equal(wk.length, i + 1);
    assert.deepEqual(wk[i], { repo: 'Acme/w2', kind: 'board-intake', key: w.id });
  }
  assert.equal(JSON.stringify(ticketRow(E, 'w2', 'CROM-1')), ticket);
  assert.equal(JSON.stringify(rows(E, "SELECT * FROM hosted_board_comments WHERE project='w2'")), comments);
  // The same key for another request is refused, as for a hosted ticket.
  const reused = await post(E, 'w2', 'CROM-1', 'comment', cred, { body: 'other' });
  assert.deepEqual([reused.status, reused.body.error], [409, 'idempotency_key_reused']);
  // The lane gets what was recorded.
  assert.deepEqual((await begin(E, 'w2')).writes.map((w) => [w.verb, w.payload]), cases.map((c) => [c[0], c[2]]));
});

test('W2 a project with no repo row records the write and rings no wake', async (t) => {
  const E = await fresh(t); if (!E) return;
  const cred = await seed(E, 'w2n');
  const wakes = rows(E, 'SELECT * FROM wakes').length;
  assert.equal((await post(E, 'w2n', 'CROM-1', 'comment', cred, { body: 'hi' })).status, 202);
  assert.equal(writes(E, 'w2n').length, 1);
  assert.equal(rows(E, 'SELECT * FROM wakes').length, wakes);
});

test('W2 two requests with one key at the same time record one write', async (t) => {
  const E = await fresh(t); if (!E) return;
  const cred = await seed(E, 'w2r');
  const both = await Promise.all([1, 2].map(() => post(E, 'w2r', 'CROM-1', 'comment', cred, { body: 'hi' })));
  assert.deepEqual(both.map((r) => r.status), [202, 202]);
  assert.equal(both[0].text, both[1].text);
  assert.equal(writes(E, 'w2r').length, 1);
});

test('W3 an unsupported turn and any assign record nothing and name the key and the source', async (t) => {
  const E = await fresh(t); if (!E) return;
  for (const source of ['jira', 'linear', 'github-issues']) {
    const p = `w3-${source}`;
    const cred = await seed(E, p, source);
    for (const [verb, body] of [['turn', { to: 'client' }], ['assign', { kind: 'agent', id: 'builder' }], ['assign', {}]]) {
      const r = await post(E, p, 'CROM-1', verb, cred, body);
      assert.deepEqual([r.status, r.body.error], [409, 'mirrored'], r.text);
      assert.match(r.body.reason, /CROM-1/);
      assert.match(r.body.reason, new RegExp(source));
      assert.equal(/waiting_on_field/.test(r.body.reason), verb === 'turn' && source === 'jira', 'only a tracker with a turn asks for the setting');
    }
    assert.equal(writes(E, p).length, 0);
    assert.equal(count(E, 'hosted_board_idem', p), 0);
  }
});

test('W4 a mirrored board takes no new ticket until it is adopted', async (t) => {
  const E = await fresh(t); if (!E) return;
  const cred = await seed(E, 'w4');
  const create = () => call(E, 'POST', BOARD('w4'), { ...cred, body: { title: 'mine' } });
  for (const state of ['1', '0']) {
    setting(E, 'tracker_mirror.w4', state);
    const r = await create();
    assert.deepEqual([r.status, r.body.error], [409, 'mirrored'], `state ${state}: ${r.text}`);
    assert.match(r.body.reason, /Create the ticket in jira\./);
    assert.equal(count(E, 'hosted_board_tickets', 'w4'), 1);
  }
  setting(E, 'tracker_mirror.w4', 'adopted');
  assert.equal((await create()).status, 201);
  // The switch alone, with no tick yet, does not close a board.
  const own = { token: await issue(E, 'w4own', 'OWN') };
  setting(E, 'tracker_mirror.w4own', '1');
  assert.equal((await call(E, 'POST', BOARD('w4own'), { ...own, body: { title: 'mine' } })).status, 201);
});

test('W5 no PR link and no webhook delivery for a mirrored ticket', async (t) => {
  const E = await fresh(t); if (!E) return;
  const cred = await seed(E, 'w5');
  registry(E, 'w5', 'Acme/w5');
  const before = dump(E);
  const linked = await recordHostedBoardPrLinks(E.env, at(0), 'pull_request', {
    action: 'opened', number: 9, repository: { full_name: 'Acme/w5' },
    pull_request: { number: 9, state: 'open', title: 'x', body: 'Fixes CROM-1', html_url: 'https://github.com/Acme/w5/pull/9' },
  });
  assert.deepEqual([linked.linked, linked.failed], [0, 0]);
  assert.equal(dump(E), before);

  const hook = (p) => E.db.prepare(`INSERT INTO hosted_board_webhooks (id, project, url, events, secret, created_by, created_at)
    VALUES (?,?,'https://recv.example/hook','["*"]','sec-fixture','test',?)`).run(`h-${p}`, p, at(0));
  hook('w5');
  // An event and its deliveries exist, so a fan-out that read a wrong row id would show.
  const own = { token: await issue(E, 'w5own', 'OWN') };
  hook('w5own');
  const c = await call(E, 'POST', BOARD('w5own'), { ...own, body: { title: 'mine' } });
  assert.equal(count(E, 'hosted_board_deliveries', 'w5own'), 1);
  assert.equal((await post(E, 'w5', 'CROM-1', 'comment', cred, { body: 'hi' })).status, 202);
  assert.equal(count(E, 'hosted_board_deliveries', 'w5'), 0);
  // With no wake row the event is the last insert, the row a fan-out reads.
  const bare = await seed(E, 'w5n');
  hook('w5n');
  assert.equal((await post(E, 'w5n', 'CROM-1', 'comment', bare, { body: 'hi' })).status, 202);
  assert.equal(count(E, 'hosted_board_deliveries', 'w5n'), 0);
  assert.equal((await post(E, 'w5own', c.body.key, 'comment', own, { body: 'hi' })).status, 201);
  assert.equal(count(E, 'hosted_board_deliveries', 'w5own'), 2);
});

test('W6 the ticket page lists the newest writes with no text; the board list names the mirror', async (t) => {
  const E = await fresh(t); if (!E) return;
  const cred = await seed(E, 'w6');
  for (const n of [1, 2, 3]) assert.equal((await post(E, 'w6', 'CROM-1', 'comment', cred, { body: `fixture-text-${n}` }, `c${n}`)).status, 202);
  const all = writes(E, 'w6');
  const { lease } = await begin(E, 'w6');
  await step(E, 'w6', 'write', { lease, id: all[2].id, to: 'sending' });
  await step(E, 'w6', 'write', { lease, id: all[2].id, to: 'failed', error: 'jira answered 403' });
  const page = async (who = cred) => (await call(E, 'GET', `${P('w6')}/tickets/CROM-1`, who));
  const r = await page();
  assert.equal(r.body.externalStatus, 'To Do');
  assert.deepEqual(r.body.writes.map((w) => [w.id, w.verb, w.status, w.error]),
    [[all[2].id, 'comment', 'failed', 'jira answered 403'], [all[1].id, 'comment', 'pending', null], [all[0].id, 'comment', 'pending', null]]);
  assert.equal(r.body.writes[0].createdAt, all[2].created_at);
  assert.ok(!r.text.includes('fixture-text'), 'the text of a write is not on the page');
  assert.ok(!(await page(seat(E, 'w6', 'viewer'))).text.includes('fixture-text'));
  setting(E, 'hosted_board.tracker_writes_shown', '2');
  assert.equal((await page()).body.writes.length, 2);
  for (const bad of ['0', 'many', '-1', '2x', '']) {
    setting(E, 'hosted_board.tracker_writes_shown', bad);
    assert.equal((await page()).body.writes.length, 3, `[${bad}] is the fallback`);
  }

  const boards = async (p, who) => (await call(E, 'GET', `${P(p)}/boards`, who)).body.boards[0];
  await step(E, 'w6', 'end', { lease, ok: false, error: 'jira answered 503' });
  const okAt = rows(E, "SELECT mirror_ok_at FROM hosted_board_boards WHERE project='w6'")[0].mirror_ok_at;
  for (const [value, state] of [['1', 'on'], ['0', 'off'], ['adopted', 'adopted']]) {
    setting(E, 'tracker_mirror.w6', value);
    assert.deepEqual((await boards('w6', cred)).mirror, { source: 'jira', state, lastOkAt: okAt, error: 'jira answered 503' });
  }
  const own = { token: await issue(E, 'w6own', 'OWN') };
  assert.ok(!('mirror' in await boards('w6own', own)), 'a hosted board has no mirror key');
  const c = await call(E, 'POST', BOARD('w6own'), { ...own, body: { title: 'mine' } });
  const mine = (await call(E, 'GET', `${P('w6own')}/tickets/${c.body.key}`, own)).body;
  assert.ok(!('writes' in mine) && !('externalStatus' in mine), 'a hosted ticket has neither key');
});

test('W6 the hosted board works on a database that has no mirror column yet', async (t) => {
  const E = await fresh(t); if (!E) return;
  const own = { token: await issue(E, 'w6old', 'OWN') };
  assert.ok(!rows(E, 'PRAGMA table_info(hosted_board_boards)').some((c) => c.name === 'mirror_source'));
  assert.equal((await call(E, 'GET', `${P('w6old')}/boards`, own)).status, 200);
  const c = await call(E, 'POST', BOARD('w6old'), { ...own, body: { title: 'mine' } });
  assert.equal(c.status, 201, c.text);
  E.db.prepare("UPDATE hosted_board_tickets SET source='jira', external_id='X-1' WHERE project='w6old'").run();
  const r = await call(E, 'GET', `${P('w6old')}/tickets/${c.body.key}`, own);
  assert.deepEqual([r.status, r.body.externalStatus, r.body.writes], [200, null, []]);
  assert.equal((await post(E, 'w6old', c.body.key, 'comment', own, { body: 'hi' })).status, 409);
});

test('W7 one open move per ticket, and the next one after it ends', async (t) => {
  const E = await fresh(t); if (!E) return;
  const cred = await seed(E, 'w7');
  const both = await Promise.all(['review', 'done'].map((s) => post(E, 'w7', 'CROM-1', 'move', cred, { toStatus: s }, `m-${s}`)));
  assert.deepEqual(both.map((r) => r.status).sort(), [202, 409]);
  const refused = both.find((r) => r.status === 409);
  assert.equal(refused.body.error, 'write_pending');
  assert.match(refused.body.reason, /CROM-1/);
  assert.match(refused.body.reason, /jira/);
  assert.equal(writes(E, 'w7').length, 1);
  assert.equal(count(E, 'hosted_board_idem', 'w7'), 1, 'the refused key can be used again');
  assert.equal((await post(E, 'w7', 'CROM-1', 'comment', cred, { body: 'hi' })).status, 202, 'a comment is not held up');
  const { lease } = await begin(E, 'w7');
  const [{ id }] = writes(E, 'w7');
  for (const to of ['sending', 'sent', 'done']) assert.equal((await step(E, 'w7', 'write', { lease, id, to })).status, 200);
  assert.equal((await post(E, 'w7', 'CROM-1', 'move', cred, { toStatus: 'closed' }, 'm2')).status, 202);
});

test('W7 the roles of a hosted board hold on a mirrored ticket', async (t) => {
  const E = await fresh(t); if (!E) return;
  await seed(E, 'w7m');
  const [viewer, member, owner] = ['viewer', 'member', 'owner'].map((r) => seat(E, 'w7m', r));
  assert.equal((await post(E, 'w7m', 'CROM-1', 'comment', viewer, { body: 'hi' })).status, 403);
  assert.equal((await post(E, 'w7m', 'CROM-1', 'move', member, { toStatus: 'review' })).status, 403);
  assert.equal((await post(E, 'w7m', 'CROM-1', 'comment', member, { body: 'hi', isInternal: true })).status, 400);
  assert.equal(writes(E, 'w7m').length, 0);
  assert.equal((await post(E, 'w7m', 'CROM-1', 'comment', member, { body: 'hi' })).status, 202);
  assert.equal((await post(E, 'w7m', 'CROM-1', 'move', owner, { toStatus: 'review' })).status, 202);
  assert.deepEqual(writes(E, 'w7m').map((w) => w.actor_name), ['Pat member', 'Pat owner']);
});

test('W7 a ticket adopted while the request runs records nothing', async (t) => {
  let adopt = null;
  const E = await fresh(t, { beforeRun: (sql) => { if (adopt && /INTO hosted_board_tracker_writes/.test(sql)) adopt(); } }); if (!E) return;
  const cred = await seed(E, 'w7a');
  adopt = () => { adopt = null; E.db.prepare("UPDATE hosted_board_tickets SET source='hosted' WHERE project='w7a'").run(); };
  const r = await post(E, 'w7a', 'CROM-1', 'comment', cred, { body: 'hi' });
  assert.equal(adopt, null, 'the race ran');
  assert.deepEqual([r.status, r.body.error], [409, 'mirrored'], r.text);
  assert.equal(writes(E, 'w7a').length, 0);
  assert.equal(count(E, 'hosted_board_idem', 'w7a'), 0);
});

// A project with a repo row and a live builder agent (BH-8921).
function builder(E, p) {
  registry(E, p, `Acme/${p}`);
  setting(E, `hosted_board_agents.${p}`, '[{"id":"builder","role":"builder","name":"Builder"}]');
}
// A hosted project with a builder agent and one ticket. -> its lane token and the ticket's key.
async function hostedWithBuilder(E, p) {
  const cred = { token: await issue(E, p, 'OWN') };
  builder(E, p);
  const c = await call(E, 'POST', BOARD(p), { ...cred, body: { title: 'mine' } });
  assert.equal(c.status, 201, c.text);
  return { cred, key: c.body.key };
}

test('W8 a mirrored ticket has no assignTrigger; a hosted ticket of a project with a builder has it', async (t) => {
  const E = await fresh(t); if (!E) return;
  const cred = await seed(E, 'w8');
  builder(E, 'w8');
  const mirrored = await call(E, 'GET', `${P('w8')}/tickets/CROM-1`, cred);
  assert.deepEqual([mirrored.status, mirrored.body.source], [200, 'jira']);
  assert.ok(!('assignTrigger' in mirrored.body), mirrored.text);
  const own = await hostedWithBuilder(E, 'w8own');
  const hosted = await call(E, 'GET', `${P('w8own')}/tickets/${own.key}`, own.cred);
  assert.deepEqual([hosted.status, hosted.body.source, hosted.body.assignTrigger], [200, 'hosted', true]);
});

test('W9 a mention on a mirrored ticket makes one write and no mention wake; on a hosted ticket it makes one', async (t) => {
  const E = await fresh(t); if (!E) return;
  await seed(E, 'w9');
  builder(E, 'w9');
  const own = await hostedWithBuilder(E, 'w9own');
  const wakes = (p) => rows(E, 'SELECT kind, event FROM wakes WHERE repo=? ORDER BY id', `Acme/${p}`);
  // A member writes: the lane's own token never makes a mention wake.
  const say = (p, key) => post(E, p, key, 'comment', seat(E, p, 'owner'), { body: '@builder please start' });
  const mirrored = await say('w9', 'CROM-1');
  assert.equal(mirrored.status, 202, mirrored.text);
  assert.equal(writes(E, 'w9').length, 1);
  assert.deepEqual(wakes('w9').map((w) => w.kind), ['board-intake']);
  assert.equal(wakes('w9').filter((w) => w.event === 'nudge:mention').length, 0);
  const hosted = await say('w9own', own.key);
  assert.equal(hosted.status, 201, hosted.text);
  assert.equal(writes(E, 'w9own').length, 0);
  assert.deepEqual(wakes('w9own'), [{ kind: 'issue', event: 'nudge:mention' }]);
});
