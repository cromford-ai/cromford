// BH-11901: the invite form of a hosted board's members screen names the real
// cause when the worker refuses a reserved display name (400 displayName). The
// old text, "The display name is too long.", was false for `System`.
//
//   A9 the owner submits the name System: one POST, and the visible error says
//      the name is too long or reserved
//
// The mount is the fake DOM of tests/helpers/fake-dom.bh-5750.js.

import test from 'node:test';
import assert from 'node:assert/strict';
import { h, render as mount } from 'preact';
import { flush } from './helpers/settle.js';
import { installDom, routedFetch, all, fire, byName } from './helpers/fake-dom.bh-5750.js';

globalThis.window = globalThis.window || {
  location: { pathname: '/', search: '', hash: '' },
  dispatchEvent() { return true; }, addEventListener() {}, removeEventListener() {},
  history: { pushState() {}, replaceState() {} },
  scrollTo() {},
  localStorage: { getItem() { return null; }, setItem() {}, removeItem() {} },
  matchMedia: () => ({ matches: false, addEventListener() {}, removeEventListener() {} })
};

const { BoardMembersScreen } = await import('../src/screens/board/members.js');

test('A9 a refused display name shows that it is too long or reserved', async (t) => {
  const project = 'a9-board';
  const base = `/api/hosted-board/${project}`;
  const doc = installDom();
  const calls = routedFetch((u, method) => {
    if (u === `${base}/me`) return [200, { role: 'owner', member: { id: 'm-ann', kind: 'person', displayName: 'Ann', email: 'ann@example.test' } }];
    if (u === `${base}/members` && method === 'GET') return [200, { members: [], truncated: false }];
    if (u === `${base}/members/invite` && method === 'POST') return [400, { error: 'displayName' }];
    return [200, {}];
  });
  const el = doc.createElement('div');
  t.after(() => mount(null, el));
  mount(h(BoardMembersScreen, { project }), el);
  await flush();
  const form = all(el).find((n) => n.localName === 'form' && n.attrs['data-testid'] === 'invite-form');
  assert.ok(form, 'the owner sees the invite form');
  const email = byName(form, 'email');
  email.value = 'new@example.test'; fire(email, 'input');
  const name = byName(form, 'displayName');
  name.value = 'System'; fire(name, 'input');
  await flush();
  fire(form, 'submit');
  await flush();
  const posts = calls.filter((c) => c.method === 'POST');
  assert.equal(posts.length, 1);
  assert.equal(posts[0].body.displayName, 'System');
  const err = all(form).find((n) => n.attrs && n.attrs['data-testid'] === 'invite-error');
  assert.ok(err, 'the refusal shows inside the form');
  assert.equal(err.textContent.trim(), 'This display name is too long or reserved. Use another name.');
});
