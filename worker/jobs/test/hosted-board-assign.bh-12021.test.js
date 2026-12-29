// BH-12021: a person's assign to a builder agent is readable on the ticket
// (buildRequestedAt), and a failed member sync does not fail the ticket read.
// The REAL worker.fetch on node:sqlite with the composed jobs schema. Each test
// has its own database and project. No vendor call.
//
//   W1  an operator, and an owner member, assign a builder: the event time
//   W2  a lane, a lane after a person, an unknown actor: no field
//   W3  a reviewer, a person named `builder`, an unassign: no field
//   W4  the member write fails: 200, agentsError, the trigger stays correct
//   W5  the members table is gone: 200, the thread, agentsError, no trigger
//   W6  the read of the last assign uses its index at 20,000 events
import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { d1tx } from './lib/d1-tx.bh-8918.js';
import { LAST_ASSIGN_SQL } from '../src/lib/hosted-board-agents.js';

const SECRET = 'fixture-harness-secret';
const sha = (s) => createHash('sha256').update(s).digest('hex');
const AGENTS = [{ id: 'builder', role: 'builder', name: 'Builder' }, { id: 'critic', role: 'reviewer' }];
const BUILDER = { kind: 'agent', id: 'builder' };

async function call(E, method, path, { token, cookie, body } = {}) {
  const h = {};
  if (token) h.authorization = `Bearer ${token}`;
  if (cookie) h.cookie = `hbm=${cookie}`;
  if (body !== undefined) h['content-type'] = 'application/json';
  const res = await worker.fetch(new Request(`https://jobs.test${path}`, {
    method, headers: h, body: body !== undefined ? JSON.stringify(body) : undefined,
  }), E.env);
  return { status: res.status, body: JSON.parse(await res.text()) };
}

// A hosted project with its agents, one ticket, a lane and an operator token.
async function seed(t, project, prefix) {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  const E = { db: o.db, env: { DB: d1tx(o.db), HARNESS_SECRET: SECRET }, project };
  for (const role of ['system', 'operator']) {
    const body = { tokenHash: sha(`tok-fixture-${role}`), role, ...(role === 'operator' ? { project: '*' } : { project, keyPrefix: prefix }) };
    assert.equal((await call(E, 'POST', '/api/hosted-board-admin/setup', { token: SECRET, body })).status, 200);
  }
  E.sys = 'tok-fixture-system'; E.op = 'tok-fixture-operator';
  E.db.prepare("INSERT INTO settings (key,value,actor,updated_at) VALUES (?,?,'fixture','2026-12-27T00:00:00Z')")
    .run(`hosted_board_agents.${project}`, JSON.stringify(AGENTS));
  const r = await call(E, 'POST', `/api/hosted-board/${project}/boards/product-board/tickets`, { token: E.sys, body: { title: 'one' } });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  E.id = r.body.id;
  E.path = `/api/hosted-board/${project}/tickets/${E.id}`;
  return E;
}
const read = (E) => call(E, 'GET', E.path, { token: E.sys });
async function assign(E, who, auth) {
  const r = await call(E, 'POST', `${E.path}/assign`, { ...auth, body: who });
  assert.equal(r.status, 200, JSON.stringify(r.body));
}
// The newest assigned event gets the time `at`, so a later write is later.
const stamp = (E, at) => E.db.prepare("UPDATE hosted_board_events SET at=? WHERE id=(SELECT MAX(id) FROM hosted_board_events WHERE kind='assigned')").run(at);
const none = async (E, what) => {
  const r = await read(E);
  assert.equal(r.status, 200, what);
  assert.ok(!('buildRequestedAt' in r.body), `${what}: ${r.body.buildRequestedAt}`);
  assert.ok(!('agentsError' in r.body), what);
};

test('W1 an operator and an owner member assign a builder: buildRequestedAt is the time of the event', async (t) => {
  const E = await seed(t, 'w1', 'WA'); if (!E) return;
  await none(E, 'not assigned');
  await assign(E, BUILDER, { token: E.op });
  stamp(E, '2026-12-02T00:00:00Z');
  assert.equal((await read(E)).body.buildRequestedAt, '2026-12-02T00:00:00Z');

  const cookie = 'ab'.repeat(32);
  E.db.prepare(`INSERT INTO hosted_board_members (id, project, kind, email, display_name, role, invited_by, invited_at, accepted_at, updated_at)
    VALUES ('m-ann','w1','person','ann@example.test','Ann','owner','op','2026-12-01T00:00:00Z','2026-12-01T00:00:00Z','2026-12-01T00:00:00Z')`).run();
  E.db.prepare(`INSERT INTO hosted_board_sessions (token_hash, id, project, member_id, created_at, expires_at)
    VALUES (?,'s-ann','w1','m-ann','2026-12-01T00:00:00Z','2099-01-01T00:00:00Z')`).run(sha(cookie));
  await assign(E, { kind: 'agent', id: 'agent:w1:builder' }, { cookie });
  assert.equal(E.db.prepare("SELECT actor FROM hosted_board_events WHERE kind='assigned' ORDER BY id DESC").get().actor, 'm-ann');
  stamp(E, '2026-12-03T00:00:00Z');
  assert.equal((await read(E)).body.buildRequestedAt, '2026-12-03T00:00:00Z');
});

test('W2 a lane, a lane after a person, and an unknown actor give no field', async (t) => {
  const E = await seed(t, 'w2', 'WB'); if (!E) return;
  await assign(E, BUILDER, { token: E.sys });
  stamp(E, '2026-12-01T00:00:00Z');
  await none(E, 'a lane');
  await assign(E, BUILDER, { token: E.op });
  stamp(E, '2026-12-02T00:00:00Z');
  assert.equal((await read(E)).body.buildRequestedAt, '2026-12-02T00:00:00Z');
  await assign(E, BUILDER, { token: E.sys });
  stamp(E, '2026-12-02T00:00:00Z'); // the same second: the later write counts
  await none(E, 'a lane after a person');
  for (const actor of ['ghost', 'settings', 'agent:w2:builder', '']) {
    E.db.prepare("UPDATE hosted_board_events SET actor=? WHERE id=(SELECT MAX(id) FROM hosted_board_events WHERE kind='assigned')").run(actor);
    await none(E, `actor [${actor}]`);
  }
  // A person of another project is not a person here.
  E.db.prepare(`INSERT INTO hosted_board_members (id, project, kind, email, display_name, role, invited_by, invited_at, updated_at)
    VALUES ('m-far','other','person','far@example.test','Far','owner','op','2026-12-01T00:00:00Z','2026-12-01T00:00:00Z')`).run();
  E.db.prepare("UPDATE hosted_board_events SET actor='m-far' WHERE id=(SELECT MAX(id) FROM hosted_board_events WHERE kind='assigned')").run();
  await none(E, 'a member of another project');
});

test('W3 a reviewer, a person named builder, an unassign, and an event for another assignee give no field', async (t) => {
  const E = await seed(t, 'w3', 'WC'); if (!E) return;
  for (const who of [{ kind: 'agent', id: 'critic' }, { kind: 'person', id: 'builder' }, { kind: 'agent', id: 'nobody' }, { kind: null, id: null }]) {
    await assign(E, who, { token: E.op });
    await none(E, JSON.stringify(who));
  }
  await assign(E, BUILDER, { token: E.op });
  assert.ok((await read(E)).body.buildRequestedAt);
  E.db.prepare("UPDATE hosted_board_events SET payload='{\"kind\":\"agent\",\"id\":\"critic\"}' WHERE id=(SELECT MAX(id) FROM hosted_board_events WHERE kind='assigned')").run();
  await none(E, 'the event names another agent');
});

test('W4 a member write that fails: 200, the ticket, agentsError, and the trigger is still right', async (t) => {
  const E = await seed(t, 'w4', 'WD'); if (!E) return;
  E.db.exec("CREATE TRIGGER w4_fail BEFORE INSERT ON hosted_board_members BEGIN SELECT RAISE(ABORT, 'fixture write failure'); END");
  const warn = t.mock.method(console, 'warn', () => {});
  await assign(E, BUILDER, { token: E.op });
  const r = await read(E);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.id, E.id);
  assert.equal(r.body.agentsError, true);
  assert.equal(r.body.assignTrigger, true);
  assert.equal(r.body.assignee.role, 'builder');
  assert.ok(r.body.buildRequestedAt);
  assert.equal(warn.mock.callCount(), 1);
  assert.match(warn.mock.calls[0].arguments[0], /w4.*fixture write failure/);
  E.db.exec('DROP TRIGGER w4_fail');
  const ok = await read(E);
  assert.ok(!('agentsError' in ok.body));
  assert.equal(ok.body.assignTrigger, true);
});

test('W5 a member read that fails: 200, the ticket and its comments, agentsError, no trigger', async (t) => {
  const E = await seed(t, 'w5', 'WE'); if (!E) return;
  assert.equal((await call(E, 'POST', `${E.path}/comments`, { token: E.sys, body: { body: 'a note' } })).status, 201);
  await assign(E, BUILDER, { token: E.op });
  assert.ok(!('agentsError' in (await read(E)).body));
  E.db.exec('ALTER TABLE hosted_board_members RENAME TO gone');
  const warn = t.mock.method(console, 'warn', () => {});
  const r = await read(E);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.title, 'one');
  assert.equal(r.body.comments.length, 1);
  assert.equal(r.body.agentsError, true);
  assert.ok(!('assignTrigger' in r.body));
  assert.ok(!('buildRequestedAt' in r.body));
  assert.equal(warn.mock.callCount(), 1);
});

test('W6 the last assign is read through its index at 20,000 events', async (t) => {
  const E = await seed(t, 'w6', 'WF'); if (!E) return;
  const ins = E.db.prepare("INSERT INTO hosted_board_events (project, ticket_id, kind, actor, payload, at) VALUES (?,?,?,'operator','{}',?)");
  E.db.exec('BEGIN');
  for (let i = 0; i < 20000; i++) ins.run(`e${i % 10}`, `t${i % 400}`, i % 3 ? 'commented' : 'assigned', `2026-12-01T00:00:${String(i % 60).padStart(2, '0')}Z`);
  E.db.exec('COMMIT; ANALYZE;');
  const plan = E.db.prepare(`EXPLAIN QUERY PLAN ${LAST_ASSIGN_SQL}`).all('e1', 't1').map((r) => r.detail).join('\n');
  assert.match(plan, /SEARCH e USING INDEX idx_hosted_board_events_ticket \(project=\? AND ticket_id=\?\)/);
  assert.doesNotMatch(plan, /SCAN|TEMP B-TREE/);
});
