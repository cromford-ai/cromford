// BH-8921 (BH-7913 wave 4): agent members on the board screens. The real
// TicketActions and BoardMembersScreen are mounted into the fake DOM. No
// vendor call. A native dialog throws (fake-dom).
//
//   C1  the assignee chip names the kind, the id, the member name and the role
//   C2  the trigger note shows when the project has a builder agent and the
//       ticket is not assigned to one; not in the other cases
//   C3  assigned to a builder: the green chip and no note
//   C5  assigned to a builder, newest comment by a lane: the note asks for a comment
//   C4  the members table: an agent row has its role as text and no REVOKE
import test from 'node:test';
import assert from 'node:assert/strict';
import { h, render as mount } from 'preact';
import { flush } from './helpers/settle.js';
import { installDom, routedFetch, all, rowsOf } from './helpers/fake-dom.bh-5750.js';

installDom();
const { TicketActions } = await import('../src/screens/board/ticket-actions.js');
const { BoardMembersScreen } = await import('../src/screens/board/members.js');

const mounted = new Set();
test.afterEach(() => { for (const r of mounted) mount(null, r); mounted.clear(); });
const byTest = (root, id) => all(root).find((n) => n.attrs && n.attrs['data-testid'] === id);

async function show(project, vnode, answer) {
  const doc = installDom();
  routedFetch((u, method) => (method === 'GET' ? answer(u) : [500, {}]));
  const el = doc.createElement('div');
  doc.appendChild(el);
  mounted.add(el);
  mount(vnode, el);
  await flush();
  return el;
}
const ticket = (project, over) => show(project, h(TicketActions, { project, ticket: 'ACME-1' }), () => [200, {
  id: 'id-1', key: 'ACME-1', number: 1, title: 'beta', status: 'todo', waitingOn: 'team', triageVerdict: null, source: 'hosted',
  assignee: null, comments: [], ...over
}]);

test('C1 the chip names the kind, the id, the name and the role', async () => {
  const el = await ticket('c1', { assignee: { kind: 'agent', id: 'scout', role: 'researcher', name: 'Field notes' }, assignTrigger: true });
  assert.match(byTest(el, 'hb-assignee').textContent, /agent: scout \(Field notes\)/);
  assert.match(byTest(el, 'hb-assignee-role').textContent, /researcher/);
  // An assignee the server did not resolve shows no role.
  const plain = await ticket('c1b', { assignee: { kind: 'agent', id: 'nobody' } });
  assert.match(byTest(plain, 'hb-assignee').textContent, /agent: nobody/);
  assert.ok(!byTest(plain, 'hb-assignee-role'));
});

test('C2 the trigger note shows only when a build waits for an assign', async () => {
  for (const assignee of [null, { kind: 'person', id: 'ann' }, { kind: 'agent', id: 'scout', role: 'researcher', name: 'Scout' }]) {
    const el = await ticket('c2', { assignee, assignTrigger: true });
    assert.match(byTest(el, 'hb-assign-note').textContent, /Assign it to a builder agent/, JSON.stringify(assignee));
  }
  const off = await ticket('c2b', { assignee: null });
  assert.ok(!byTest(off, 'hb-assign-note'));
});

test('C3 assigned to a builder: a green chip and no note', async () => {
  const el = await ticket('c3', { assignee: { kind: 'agent', id: 'builder', role: 'builder', name: 'Builder' }, assignTrigger: true });
  assert.match(byTest(el, 'hb-assignee').attrs.class, /tag--green/);
  assert.ok(!byTest(el, 'hb-assign-note'));
});

test('C5 a builder has the ticket and the newest comment is by a lane: the screen asks for a comment', async () => {
  const over = { assignee: { kind: 'agent', id: 'builder', role: 'builder', name: 'Builder' }, assignTrigger: true };
  const say = (id, name, at) => ({ id, body: 'x', author: { userId: id, name }, createdAt: at, isInternal: false });
  const lane = say('system', 'System Harness', '2026-12-02T00:00:00Z');
  const wait = await ticket('c5', { ...over, comments: [lane, say('p', 'Ann', '2026-12-01T00:00:00Z')] });
  assert.match(byTest(wait, 'hb-comment-note').textContent, /Add a comment to start the build/);
  const go = await ticket('c5b', { ...over, comments: [lane, say('p', 'Ann', '2026-12-03T00:00:00Z')] });
  assert.ok(!byTest(go, 'hb-comment-note'));
});

test('C4 an agent row has its role as text and no REVOKE; a person row keeps both', async () => {
  const base = { invitedBy: 'x', invitedAt: '2026-12-01T00:00:00Z', acceptedAt: '2026-12-01T00:00:00Z', revokedAt: null, invite: null, status: 'active' };
  const el = await show('c4', h(BoardMembersScreen, { project: 'c4' }), (u) => (u.endsWith('/me')
    ? [200, { role: 'operator', member: null }]
    : [200, { truncated: false, members: [
      { ...base, id: 'agent:c4:builder', kind: 'agent', email: null, displayName: 'Builder', role: 'builder' },
      { ...base, id: 'm-ann', kind: 'person', email: 'ann@example.test', displayName: 'Ann', role: 'member' }] }]));
  const row = (name) => rowsOf(el).find((tr) => tr.textContent.includes(name) && byTest(tr, 'member-name'));
  const agent = row('Builder');
  assert.ok(!byTest(agent, 'role-select'));
  assert.match(agent.textContent, /builder/);
  assert.match(agent.textContent, /agent/);
  assert.doesNotMatch(agent.textContent, /REVOKE/);
  assert.ok(byTest(row('Ann'), 'role-select'));
  assert.match(row('Ann').textContent, /REVOKE/);
});
