// BH-8921 (BH-7913 wave 4): agent members of a hosted board, driven through the
// REAL worker.fetch on node:sqlite with the composed jobs schema. Each test
// seeds its own project. No vendor call.
//
//   S1-S6  seeding from settings row hosted_board_agents.<project>
//   G1-G2  GET ticket resolves the assignee and the trigger; assign is activity
//   M1-M5  a mention wakes once per comment
//   R1     role and revoke refuse an agent member
//   E1     the agent read uses the members index at seeded volume
import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { d1tx } from './lib/d1-tx.bh-8918.js';
import { AGENT_MEMBERS_SQL, parseAgents, mentionsAgent } from '../src/lib/hosted-board-agents.js';

const SECRET = 'fixture-harness-secret';
const sha = (s) => createHash('sha256').update(s).digest('hex');
const P = (p) => `/api/hosted-board/${p}`;
const THREE = [
  { id: 'builder', role: 'builder', name: 'Builder' },
  { id: 'critic', role: 'reviewer' },
  { id: 'scout', role: 'researcher', name: 'Scout' },
];

async function fresh(t) {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  return { db: o.db, env: { DB: d1tx(o.db), HARNESS_SECRET: SECRET } };
}
async function call(E, method, path, { token, body, headers = {} } = {}) {
  const h = { ...headers };
  if (token !== undefined) h.authorization = `Bearer ${token}`;
  if (body !== undefined) h['content-type'] = 'application/json';
  const res = await worker.fetch(new Request(`https://jobs.test${path}`, {
    method, headers: h, body: body !== undefined ? JSON.stringify(body) : undefined,
  }), E.env);
  const text = await res.text();
  return { status: res.status, body: JSON.parse(text) };
}
async function token(E, project, prefix, role) {
  const tok = `tok-fixture-${role}-${project}`;
  const body = role === 'operator' ? { project: '*', tokenHash: sha(tok), role } : { project, keyPrefix: prefix, tokenHash: sha(tok), role };
  const r = await call(E, 'POST', '/api/hosted-board-admin/setup', { token: SECRET, body });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  return tok;
}
function row(E, project, value) {
  E.db.prepare(`INSERT INTO settings (key,value,actor,updated_at) VALUES (?,?,'fixture','2026-12-27T00:00:00Z')
    ON CONFLICT(key) DO UPDATE SET value=excluded.value`).run(`hosted_board_agents.${project}`, typeof value === 'string' ? value : JSON.stringify(value));
}
// A hosted project with one ticket, a system and an operator token.
async function seed(E, project, prefix, agents) {
  const sys = await token(E, project, prefix, 'system');
  const op = await token(E, project, prefix, 'operator');
  E.db.prepare('INSERT INTO projects (project, repo, board_api_prefix, cron_offset, created_at, updated_at) VALUES (?1,?2,?3,0,?4,?4)')
    .run(project, `acme/${project}`, `/api/hosted-board/${project}`, '2026-12-27T00:00:00Z');
  if (agents !== undefined) row(E, project, agents);
  const r = await call(E, 'POST', `${P(project)}/boards/product-board/tickets`, { token: sys, body: { title: 'one' } });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  return { sys, op, id: r.body.id, key: r.body.key };
}
const agents = (E, project) => E.db.prepare("SELECT id, role, display_name, email, revoked_at FROM hosted_board_members WHERE project=? AND kind='agent' ORDER BY id").all(project).map((r) => ({ ...r }));
const audit = (E, project) => E.db.prepare("SELECT kind, actor FROM hosted_board_events WHERE project=? AND kind LIKE 'agent_%' ORDER BY id").all(project).map((r) => ({ ...r }));
const wakes = (E, project) => E.db.prepare('SELECT kind, key, event, minute FROM wakes WHERE repo=?').all(`acme/${project}`).map((r) => ({ ...r }));
const read = (E, project, s) => call(E, 'GET', `${P(project)}/tickets/${s.id}`, { token: s.sys });

test('S1 the first read seeds each agent of the row once, with one audit row each', async (t) => {
  const E = await fresh(t); if (!E) return;
  const s = await seed(E, 's1', 'SA', THREE);
  assert.equal(agents(E, 's1').length, 0);
  await read(E, 's1', s);
  assert.deepEqual(agents(E, 's1'), [
    { id: 'agent:s1:builder', role: 'builder', display_name: 'Builder', email: null, revoked_at: null },
    { id: 'agent:s1:critic', role: 'reviewer', display_name: 'critic', email: null, revoked_at: null },
    { id: 'agent:s1:scout', role: 'researcher', display_name: 'Scout', email: null, revoked_at: null },
  ]);
  await read(E, 's1', s);
  await Promise.all([read(E, 's1', s), read(E, 's1', s)]);
  assert.deepEqual(audit(E, 's1'), Array(3).fill({ kind: 'agent_set', actor: 'settings' }));
});

test('S2 a project with no row gets no agent and no write', async (t) => {
  const E = await fresh(t); if (!E) return;
  await seed(E, 's2other', 'SO', THREE);
  const s = await seed(E, 's2', 'SB');
  const r = await read(E, 's2', s);
  assert.equal(r.status, 200);
  assert.ok(!('assignTrigger' in r.body));
  assert.equal(agents(E, 's2').length, 0);
  assert.equal(audit(E, 's2').length, 0);
});

test('S3 an agent that leaves the row is revoked; one that comes back is live again', async (t) => {
  const E = await fresh(t); if (!E) return;
  const s = await seed(E, 's3', 'SC', THREE);
  await read(E, 's3', s);
  row(E, 's3', [THREE[0]]);
  await read(E, 's3', s);
  assert.deepEqual(agents(E, 's3').map((a) => a.revoked_at === null), [true, false, false]);
  row(E, 's3', THREE);
  await read(E, 's3', s);
  assert.ok(agents(E, 's3').every((a) => a.revoked_at === null));
  assert.deepEqual(audit(E, 's3').map((e) => e.kind), ['agent_set', 'agent_set', 'agent_set', 'agent_revoked', 'agent_revoked', 'agent_set', 'agent_set']);
});

test('S4 a deleted row or [] revokes the agents and leaves the people', async (t) => {
  const E = await fresh(t); if (!E) return;
  const s = await seed(E, 's4', 'SD', THREE);
  E.db.prepare(`INSERT INTO hosted_board_members (id, project, kind, email, display_name, role, invited_by, invited_at, accepted_at, updated_at)
    VALUES ('p1','s4','person','ann@example.test','Ann','viewer','op','2026-12-01T00:00:00Z','2026-12-01T00:00:00Z','2026-12-01T00:00:00Z')`).run();
  await read(E, 's4', s);
  assert.equal(agents(E, 's4').length, 3);
  E.db.prepare("DELETE FROM settings WHERE key='hosted_board_agents.s4'").run();
  const r = await read(E, 's4', s);
  assert.ok(!('assignTrigger' in r.body));
  assert.ok(agents(E, 's4').every((a) => a.revoked_at !== null));
  assert.equal(E.db.prepare("SELECT revoked_at FROM hosted_board_members WHERE id='p1'").get().revoked_at, null);
});

test('S5 a row that is not valid changes nothing', async (t) => {
  const E = await fresh(t); if (!E) return;
  const s = await seed(E, 's5', 'SE', THREE);
  await read(E, 's5', s);
  const before = agents(E, 's5');
  t.mock.method(console, 'warn', () => {});
  for (const bad of ['{not json', '{"id":"builder"}', [{ id: 'Builder', role: 'builder' }], [{ id: 'b', role: 'viewer' }],
    [{ id: 'b', role: 'owner' }], [THREE[0], THREE[0]], [{ id: 'b', role: 'builder', name: 'System' }], [{ id: 'system', role: 'builder' }], [null]]) {
    row(E, 's5', bad);
    const r = await read(E, 's5', s);
    assert.equal(r.body.assignTrigger, true, JSON.stringify(bad));
    assert.deepEqual(agents(E, 's5'), before, JSON.stringify(bad));
  }
});

test('S6 parseAgents: absent and blank are [], a bad value is null', () => {
  assert.deepEqual(parseAgents(null), []);
  assert.deepEqual(parseAgents(' '), []);
  assert.deepEqual(parseAgents('[]'), []);
  assert.equal(parseAgents('7'), null);
});

test('G1 GET ticket resolves the agent role and the trigger; the list and the assign answer do not change', async (t) => {
  const E = await fresh(t); if (!E) return;
  const s = await seed(E, 'g1', 'GA', THREE);
  assert.equal((await read(E, 'g1', s)).body.assignTrigger, true);
  const assign = (body) => call(E, 'POST', `${P('g1')}/tickets/${s.id}/assign`, { token: s.op, body });
  const a = await assign({ kind: 'agent', id: 'critic' });
  assert.deepEqual(a.body.assignee, { kind: 'agent', id: 'critic' });
  assert.deepEqual((await read(E, 'g1', s)).body.assignee, { kind: 'agent', id: 'critic', role: 'reviewer', name: 'critic' });
  await assign({ kind: 'agent', id: 'agent:g1:builder' });
  assert.equal((await read(E, 'g1', s)).body.assignee.role, 'builder');
  // A person whose id is an agent's handle is not the agent.
  await assign({ kind: 'person', id: 'builder' });
  assert.deepEqual((await read(E, 'g1', s)).body.assignee, { kind: 'person', id: 'builder' });
  // A revoked builder is no builder.
  await assign({ kind: 'agent', id: 'builder' });
  row(E, 'g1', [THREE[2]]);
  const r = await read(E, 'g1', s);
  assert.deepEqual(r.body.assignee, { kind: 'agent', id: 'builder' });
  assert.ok(!('assignTrigger' in r.body));
  const list = await call(E, 'GET', `${P('g1')}/boards/product-board/tickets`, { token: s.sys });
  assert.deepEqual(list.body.tickets[0].assignee, { kind: 'agent', id: 'builder' });
});

test('G2 an assign moves lastActivityAt, so the gate fingerprint sees it', async (t) => {
  const E = await fresh(t); if (!E) return;
  const s = await seed(E, 'g2', 'GB', THREE);
  E.db.prepare("UPDATE hosted_board_tickets SET last_activity_at='2026-01-01T00:00:00Z' WHERE id=?").run(s.id);
  const a = await call(E, 'POST', `${P('g2')}/tickets/${s.id}/assign`, { token: s.op, body: { kind: 'agent', id: 'builder' } });
  assert.notEqual(a.body.lastActivityAt, '2026-01-01T00:00:00Z');
  assert.equal((await read(E, 'g2', s)).body.lastActivityAt, a.body.lastActivityAt);
});

const say = (E, project, s, body, over = {}) => call(E, 'POST', `${P(project)}/tickets/${s.id}/comments`, { token: s.op, body: { body }, ...over });

test('M1 one comment with two mentions wakes once, named by the ticket id and the comment id', async (t) => {
  const E = await fresh(t); if (!E) return;
  const s = await seed(E, 'm1', 'MA', THREE);
  const c = await say(E, 'm1', s, '@builder please start. @scout and @Builder, look at the notes.');
  assert.equal(c.status, 201);
  assert.deepEqual(wakes(E, 'm1'), [{ kind: 'issue', key: s.id, event: 'nudge:mention', minute: `nudge:mention:${c.body.id}` }]);
  // Re-read: the ticket, twice, and the list.
  await read(E, 'm1', s); await read(E, 'm1', s);
  await call(E, 'GET', `${P('m1')}/boards/product-board/tickets`, { token: s.sys });
  assert.equal(wakes(E, 'm1').length, 1);
  await say(E, 'm1', s, 'again @builder');
  assert.equal(wakes(E, 'm1').length, 2);
});

test('M2 a retry with the same Idempotency-Key wakes zero more times', async (t) => {
  const E = await fresh(t); if (!E) return;
  const s = await seed(E, 'm2', 'MB', THREE);
  const headers = { 'idempotency-key': 'hb-m2-000001' };
  const a = await say(E, 'm2', s, 'go @builder', { headers });
  const b = await say(E, 'm2', s, 'go @builder', { headers });
  assert.equal(a.body.id, b.body.id);
  assert.equal(wakes(E, 'm2').length, 1);
});

test('M3 no wake: no mention, an unknown or revoked handle, an address, a project with no row', async (t) => {
  const E = await fresh(t); if (!E) return;
  const s = await seed(E, 'm3', 'MC', THREE);
  row(E, 'm3', [THREE[0]]);
  for (const text of ['builder, go', '@nobody go', '@scout go', 'mail ann@builder.test', 'ann@builder', '@builders go', '@builder-two go', '@builder.test']) {
    assert.equal((await say(E, 'm3', s, text)).status, 201);
    assert.equal(wakes(E, 'm3').length, 0, text);
  }
  const n = await seed(E, 'm3none', 'MN');
  await say(E, 'm3none', n, '@builder go');
  assert.equal(wakes(E, 'm3none').length, 0);
});

test('M4 a lane comment never wakes; the event row keeps its webhook fan-out place', async (t) => {
  const E = await fresh(t); if (!E) return;
  const s = await seed(E, 'm4', 'MD', THREE);
  await say(E, 'm4', s, 'handing to @builder', { token: s.sys });
  assert.equal(wakes(E, 'm4').length, 0);
  E.db.prepare("DELETE FROM projects WHERE project='m4'").run();
  assert.equal((await say(E, 'm4', s, '@builder')).status, 201, 'no registry row: the comment still lands');
  assert.equal(E.db.prepare("SELECT COUNT(*) AS n FROM hosted_board_events WHERE project='m4' AND kind='commented'").get().n, 2);
});

test('M5 mentionsAgent: the text around a handle', () => {
  const live = [{ handle: 'builder' }];
  for (const y of ['@builder', '(@builder)', 'hi @BUILDER.', '@builder, go', 'a\n@builder:', '**@builder**']) assert.equal(mentionsAgent(y, live), true, y);
  for (const n of ['x@builder', '@@builder', '@builder_x', '@builder.io', '@build']) assert.equal(mentionsAgent(n, live), false, n);
  assert.equal(mentionsAgent('@builder', []), false);
});

test('R1 the members list shows agents; role and revoke refuse them', async (t) => {
  const E = await fresh(t); if (!E) return;
  const s = await seed(E, 'r1', 'RA', THREE);
  const l = await call(E, 'GET', `${P('r1')}/members`, { token: s.op });
  assert.deepEqual(l.body.members.map((m) => [m.kind, m.displayName, m.role, m.status]),
    [['agent', 'Builder', 'builder', 'active'], ['agent', 'critic', 'reviewer', 'active'], ['agent', 'Scout', 'researcher', 'active']]);
  const id = encodeURIComponent('agent:r1:builder');
  for (const [verb, body] of [['role', { role: 'owner' }], ['revoke', {}]]) {
    const r = await call(E, 'POST', `${P('r1')}/members/${id}/${verb}`, { token: s.op, body });
    assert.equal(r.status, 409, verb);
    assert.equal(r.body.error, 'managed_by_settings');
  }
  assert.equal(agents(E, 'r1')[0].role, 'builder');
  assert.equal(agents(E, 'r1')[0].revoked_at, null);
});

test('E1 the agent read searches the members index, not the table', async (t) => {
  const E = await fresh(t); if (!E) return;
  const ins = E.db.prepare(`INSERT INTO hosted_board_members (id, project, kind, email, display_name, role, invited_by, invited_at, updated_at)
    VALUES (?,?,?,?,?,?,'op','2026-12-01T00:00:00Z','2026-12-01T00:00:00Z')`);
  E.db.exec('BEGIN');
  for (let i = 0; i < 5000; i++) ins.run(`p${i}`, `e${i % 50}`, 'person', `u${i}@example.test`, `U${i}`, 'viewer');
  E.db.exec('COMMIT; ANALYZE;');
  const plan = E.db.prepare(`EXPLAIN QUERY PLAN ${AGENT_MEMBERS_SQL}`).all('e1').map((r) => r.detail).join('\n');
  assert.match(plan, /SEARCH hosted_board_members USING INDEX \S+ \(project=\?/);
  assert.doesNotMatch(plan, /SCAN/);
});
