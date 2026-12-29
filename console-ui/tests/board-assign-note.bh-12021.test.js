// BH-12021: an assign by a person starts the build, so the ticket page asks for
// a comment only when no such assign is newer than the harness comment. The
// real TicketActions is mounted into the fake DOM. No vendor call.
//   C1  a later buildRequestedAt: no note. An earlier one, the same second, or
//       none: the note shows.
import test from 'node:test';
import assert from 'node:assert/strict';
import { h, render as mount } from 'preact';
import { flush } from './helpers/settle.js';
import { installDom, routedFetch, all } from './helpers/fake-dom.bh-5750.js';

installDom();
const { TicketActions } = await import('../src/screens/board/ticket-actions.js');

async function note(t, project, over) {
  const doc = installDom();
  routedFetch((u, method) => (method === 'GET' ? [200, {
    id: 'id-1', key: 'ACME-1', number: 1, title: 'beta', status: 'todo', waitingOn: 'team', triageVerdict: null, source: 'hosted',
    assignee: { kind: 'agent', id: 'builder', role: 'builder', name: 'Builder' }, assignTrigger: true,
    comments: [{ id: 'c', body: 'x', author: { userId: 'system', name: 'System Harness' }, createdAt: '2026-12-02T00:00:00Z', isInternal: false }],
    ...over,
  }] : [500, {}]));
  const el = doc.createElement('div');
  doc.appendChild(el);
  t.after(() => mount(null, el));
  mount(h(TicketActions, { project, ticket: 'ACME-1' }), el);
  await flush();
  const find = (id) => all(el).find((n) => n.attrs && n.attrs['data-testid'] === id);
  assert.ok(find('hb-assignee'), 'the panel is on the screen');
  return find('hb-comment-note');
}

test('C1 the note asks for a comment only when no later assign by a person starts the build', async (t) => {
  assert.ok(!(await note(t, 'n1', { buildRequestedAt: '2026-12-02T00:00:01Z' })), 'a later assign');
  for (const [name, over] of [['n2', { buildRequestedAt: '2026-12-01T00:00:00Z' }], ['n3', { buildRequestedAt: '2026-12-02T00:00:00Z' }], ['n4', {}]]) {
    const n = await note(t, name, over);
    assert.ok(n, name);
    assert.match(n.textContent, /Add a comment to start the build/, name);
  }
});
