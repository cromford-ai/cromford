// BH-8920 (BH-7913.3) T7: the members screen of a hosted product board
// (src/screens/board/members.js at /board/:project/members), its API module
// (src/lib/board-members-api.js), the accept-invite page
// (src/screens/board/accept.js, rendered bare by main.js) and the entry point
// (the BOARD MEMBERS link on /p/<project>).
//
//   U1 three members render as rows; the name cell is a button that opens the
//      row's detail (no dead identity cell); a skeleton shows before the reads
//      answer; me and list are read in parallel (both requested before either
//      answers)
//   U2 the status column: active, invited, invite expired, revoked
//   U3 every data header sorts; a second click reverses; aria-sort is set
//   U4 invite: one POST with the form body; a 409 invite_pending shows inline
//      in the form; a 201 with inviteUrl shows the link to copy
//   U5 the role select posts {role} once; a 403 shows "Your role (viewer)
//      cannot do this."
//   U6 REVOKE opens the in-app modal; CANCEL posts nothing; CONFIRM posts
//      once; Escape cancels; no native dialog in the new files
//   U7 a viewer: no invite form, no role select, no REVOKE
//   U8 a 404 board and a load failure each show their own text, not "no members"
//   E1 the entry point: /p/<project> through the real App, click BOARD
//      MEMBERS, and the real router opens the members screen
//   A1 accept: #invite=<token> posts once and shows the joined text
//   A2 410: the expired-or-used text. A3 400: the invalid text
//   A4 the hash is removed from the address bar; publicScreenFor matches the
//      accept path only; main.js renders it bare
//   A5 main.js keeps syncFleetDefault(api) unguarded at line start (the
//      round-1 red of tests/theme-engine-console.bh-4844-test.sh)
//
// Every mount uses the fake DOM of tests/helpers/fake-dom.bh-5750.js, whose
// native dialogs throw. Each test seeds its own project name and fixtures.

import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { h, render as mount } from 'preact';
import { flush } from './helpers/settle.js';
import { installDom, routedFetch, all, fire, dialogOf, buttonIn, byName, rowsOf } from './helpers/fake-dom.bh-5750.js';

// A window whose history really moves location, so a Link click lands on the
// next screen through the real router (the connections.bh-8674 pattern).
const setUrl = (to) => {
  const u = new URL(to, 'http://console.test');
  Object.assign(window.location, { pathname: u.pathname, search: u.search, hash: u.hash });
};
globalThis.window = globalThis.window || {
  location: { pathname: '/', search: '', hash: '' },
  dispatchEvent() { return true; }, addEventListener() {}, removeEventListener() {},
  history: { pushState(_s, _t, to) { setUrl(to); }, replaceState(_s, _t, to) { setUrl(to); } },
  scrollTo() {},
  localStorage: { getItem() { return null; }, setItem() {}, removeItem() {} },
  matchMedia: () => ({ matches: false, addEventListener() {}, removeEventListener() {} })
};

const { App, ROUTES } = await import('../src/app.js');
const { BoardMembersScreen } = await import('../src/screens/board/members.js');
const { AcceptInviteScreen, publicScreenFor } = await import('../src/screens/board/accept.js');
const membersApi = await import('../src/lib/board-members-api.js');

const mounted = new Set();
test.afterEach(() => { for (const r of mounted) mount(null, r); mounted.clear(); });

const FUTURE = '2999-01-01T00:00:00.000Z';
const PAST = '2000-01-01T00:00:00.000Z';
const memberRow = (o) => ({
  kind: 'person', invitedBy: 'operator', invitedAt: '2026-12-01T00:00:00.000Z', acceptedAt: null, revokedAt: null, invite: null, ...o
});
const FIXTURE = () => [
  memberRow({ id: 'm-ann', email: 'ann@example.test', displayName: 'Ann', role: 'owner', status: 'active', acceptedAt: '2026-12-02T00:00:00.000Z' }),
  memberRow({ id: 'm-bob', email: 'bob@example.test', displayName: 'Bob', role: 'member', status: 'invited', invite: { id: 'inv-b', expiresAt: FUTURE, mailStatus: 'sent' } }),
  memberRow({ id: 'm-cat', email: 'cat@example.test', displayName: 'Cat', role: 'viewer', status: 'invite_expired', invitedAt: '2026-11-01T00:00:00.000Z', invite: { id: 'inv-c', expiresAt: PAST, mailStatus: 'failed' } }),
  memberRow({ id: 'm-dan', email: 'dan@example.test', displayName: 'Dan', role: 'member', status: 'revoked', acceptedAt: '2026-12-03T00:00:00.000Z', revokedAt: '2026-12-04T00:00:00.000Z' }),
];

// The hosted-board API for one project. Overrides per route; every call kept.
function boardFake(project, { me = [200, { role: 'operator', member: null }], list, invite, role, revoke, accept } = {}) {
  const base = `/api/hosted-board/${project}`;
  const members = list || [200, { members: FIXTURE(), truncated: false }];
  return routedFetch((u, method) => {
    if (u === `${base}/me` && method === 'GET') return me;
    if (u === `${base}/members` && method === 'GET') return members;
    if (u === `${base}/members/invite` && method === 'POST') return invite || [201, { memberId: 'm-new', inviteId: 'inv-new', expiresAt: FUTURE, mail: 'sent' }];
    if (/\/members\/[^/]+\/role$/.test(u) && method === 'POST') return role || [200, {}];
    if (/\/members\/[^/]+\/revoke$/.test(u) && method === 'POST') return revoke || [200, {}];
    if (u === `${base}/invites/accept` && method === 'POST') return accept || [200, { project, role: 'viewer', memberId: 'm-x' }];
    // The Project screen and the shell read the operator API; an empty answer is enough.
    if (u.startsWith('/api/dash/projects')) return [200, { projects: [{ project }] }];
    if (u.startsWith('/api/dash/p/')) return [200, { runs: [], builds: [], alerts: [], board: {} }];
    return [200, {}];
  });
}

async function mountMembers(project, fake = {}, { settle = true } = {}) {
  const doc = installDom();
  setUrl(`/board/${project}/members`);
  const calls = boardFake(project, fake);
  const el = doc.createElement('div');
  mounted.add(el);
  mount(h(BoardMembersScreen, { project }), el);
  if (settle) await flush();
  return { el, calls, doc };
}

const tbodyRows = (root) => rowsOf(root).filter((tr) => tr.parentNode && tr.parentNode.localName === 'tbody');
const nameOf = (tr) => {
  const b = all(tr).find((n) => n.localName === 'button' && n.attrs['data-testid'] === 'member-name');
  return b ? b.textContent.trim() : null;
};
const order = (root) => tbodyRows(root).map(nameOf).filter(Boolean);
const rowOf = (root, name) => tbodyRows(root).find((tr) => nameOf(tr) === name);
const headerOf = (root, label) => all(root).find((n) => n.localName === 'th'
  && all(n).some((b) => b.localName === 'button' && b.textContent.replace(/[↑↓]/g, '').trim() === label));
const headerButton = (th) => all(th).find((n) => n.localName === 'button');
const text = (root) => root.textContent.replace(/\s+/g, ' ');
const posts = (calls) => calls.filter((c) => c.method === 'POST');
const selectsIn = (root) => all(root).filter((n) => n.localName === 'select' && n.attrs['data-testid'] === 'role-select');

// ------------------------------------------------------------------ U1

test('U1 three members render as rows; the name opens the detail; skeleton first; reads in parallel', async () => {
  const project = 'u1-board';
  const doc = installDom();
  setUrl(`/board/${project}/members`);
  // Hold both answers until the test lets them go, so the skeleton is seen
  // and both requests are proven to be in flight together.
  const pending = [];
  const calls = [];
  globalThis.fetch = (url, init = {}) => {
    calls.push({ url: String(url), method: init.method || 'GET' });
    return new Promise((resolve) => pending.push({ url: String(url), resolve }));
  };
  const el = doc.createElement('div');
  mounted.add(el);
  mount(h(BoardMembersScreen, { project }), el);
  await flush();
  assert.ok(all(el).some((n) => (n.attrs && String(n.attrs.class || '')).includes('skel')), 'a skeleton before the reads answer');
  assert.equal(tbodyRows(el).length, 0);
  assert.deepEqual(calls.map((c) => `${c.method} ${c.url}`).sort(), [
    `GET /api/hosted-board/${project}/me`, `GET /api/hosted-board/${project}/members`,
  ], 'me and list are both requested before either answers');
  const answer = (status, body) => ({ ok: status < 300, status, text: async () => JSON.stringify(body) });
  for (const p of pending) {
    p.resolve(p.url.endsWith('/me')
      ? answer(200, { role: 'owner', member: { id: 'm-ann', kind: 'person', displayName: 'Ann', email: 'ann@example.test' } })
      : answer(200, { members: FIXTURE().slice(0, 3), truncated: false }));
  }
  await flush();
  assert.deepEqual(order(el), ['Ann', 'Bob', 'Cat']);
  assert.ok(!all(el).some((n) => (n.attrs && String(n.attrs.class || '')).includes('skel')), 'the skeleton is gone');
  // A member session whose role is owner (not only the operator) manages the board.
  assert.ok(all(el).some((n) => n.localName === 'form' && n.attrs['data-testid'] === 'invite-form'), 'an owner sees the invite form');
  assert.equal(selectsIn(el).length, 3, 'an owner sees a role select per live row');
  assert.ok(buttonIn(rowOf(el, 'Bob'), 'REVOKE'), 'an owner sees REVOKE');
  // The identity cell opens the row's detail in place: every field, by click.
  const name = all(rowOf(el, 'Bob')).find((n) => n.attrs && n.attrs['data-testid'] === 'member-name');
  assert.equal(name.localName, 'button');
  fire(name, 'click');
  await flush();
  const detail = all(el).find((n) => n.attrs && n.attrs['data-testid'] === 'member-detail');
  assert.ok(detail, 'the detail row opens');
  assert.match(text(detail), /m-bob/);
  assert.match(text(detail), /bob@example\.test/);
  assert.match(text(detail), /invite mail: sent/);
  assert.match(text(detail), new RegExp(`invite expires: ${FUTURE.slice(0, 10)}`));
  assert.ok(all(el).some((n) => String(n.attrs && n.attrs.class || '').includes('tablewrap')), 'the table sits in its own overflow-x container');
});

// ------------------------------------------------------------------ U2

test('U2 the status column shows active, invited, invite expired and revoked', async () => {
  const { el } = await mountMembers('u2-board');
  const statusOf = (name) => {
    const s = all(rowOf(el, name)).find((n) => n.attrs && n.attrs['data-testid'] === 'member-status');
    return s && s.textContent.trim();
  };
  assert.equal(statusOf('Ann'), 'active');
  assert.equal(statusOf('Bob'), 'invited');
  assert.equal(statusOf('Cat'), 'invite expired');
  assert.equal(statusOf('Dan'), 'revoked');
});

// ------------------------------------------------------------------ U3

test('U3 every data header sorts; a second click reverses; aria-sort is set', async () => {
  const { el } = await mountMembers('u3-board');
  const expected = {
    NAME: ['Ann', 'Bob', 'Cat', 'Dan'],
    EMAIL: ['Ann', 'Bob', 'Cat', 'Dan'],
    ROLE: ['Bob', 'Dan', 'Ann', 'Cat'], // member, member, owner, viewer
    STATUS: ['Ann', 'Bob', 'Cat', 'Dan'], // active, invited, invite expired, revoked
    INVITED: ['Cat', 'Ann', 'Bob', 'Dan'],
    JOINED: ['Ann', 'Dan'],
  };
  for (const [label, asc] of Object.entries(expected)) {
    const th = headerOf(el, label);
    assert.ok(th, `${label} header`);
    fire(headerButton(th), 'click');
    await flush();
    // NAME is the default sort (already ascending), so its first click is
    // descending: the shared toggle. Click once more to reach ascending.
    if (headerOf(el, label).attrs['aria-sort'] === 'descending') {
      assert.equal(label, 'NAME', 'only the default column starts at descending');
      fire(headerButton(headerOf(el, label)), 'click');
      await flush();
    }
    assert.equal(headerOf(el, label).attrs['aria-sort'], 'ascending', `${label} asc aria-sort`);
    const a = order(el);
    if (label === 'JOINED') assert.deepEqual(a.filter((n) => asc.includes(n)), asc, `${label} asc`);
    else assert.deepEqual(a, asc, `${label} asc`);
    fire(headerButton(headerOf(el, label)), 'click');
    await flush();
    assert.equal(headerOf(el, label).attrs['aria-sort'], 'descending', `${label} desc aria-sort`);
    assert.notDeepEqual(order(el), a, `${label} reverses`);
  }
});

// ------------------------------------------------------------------ U4

test('U4 invite: one POST with the form body; 409 inline; 201 with inviteUrl shows the link', async () => {
  const project = 'u4-board';
  let answer = [409, { error: 'invite_pending', expiresAt: FUTURE }];
  const { el, calls } = await mountMembers(project, { invite: null });
  // Route the invite answer through a closure so the test can switch it.
  const route = globalThis.fetch;
  globalThis.fetch = async (url, init = {}) => {
    if (String(url).endsWith('/members/invite')) {
      calls.push({ url: String(url), method: init.method, body: JSON.parse(init.body) });
      return { ok: answer[0] < 300, status: answer[0], text: async () => JSON.stringify(answer[1]) };
    }
    return route(url, init);
  };
  const form = all(el).find((n) => n.localName === 'form' && n.attrs['data-testid'] === 'invite-form');
  assert.ok(form, 'the owner sees the invite form');
  const email = byName(form, 'email');
  const display = byName(form, 'displayName');
  const role = byName(form, 'role');
  assert.equal(role.localName, 'select');
  email.value = ' New@Example.test '; fire(email, 'input');
  display.value = 'Newt'; fire(display, 'input');
  role.value = 'viewer'; fire(role, 'change');
  await flush();
  fire(form, 'submit');
  await flush();
  const invites = posts(calls).filter((c) => c.url === `/api/hosted-board/${project}/members/invite`);
  assert.equal(invites.length, 1, 'one POST');
  assert.deepEqual(invites[0].body, { email: 'New@Example.test', displayName: 'Newt', role: 'viewer' });
  const err = all(form).find((n) => n.attrs && n.attrs['data-testid'] === 'invite-error');
  assert.ok(err, 'the 409 shows inside the form');
  assert.match(err.textContent, /already has a pending invite/);
  assert.match(err.textContent, /revoke them first/, 'a lost link has a way back');

  answer = [201, { memberId: 'm-new', inviteId: 'inv-new', expiresAt: FUTURE, mail: 'not-configured', inviteUrl: 'https://console.test/board/u4-board/accept#invite=v1.x.y.z' }];
  fire(form, 'submit');
  await flush();
  assert.equal(posts(calls).filter((c) => c.url.endsWith('/members/invite')).length, 2);
  const link = all(el).find((n) => n.attrs && n.attrs['data-testid'] === 'invite-link');
  assert.ok(link, 'the link to copy is shown');
  assert.equal(link.value ?? link.attrs.value, 'https://console.test/board/u4-board/accept#invite=v1.x.y.z');
  assert.match(text(el), /mail was not sent \(not-configured\)/i);
  assert.ok(!all(form).some((n) => n.attrs && n.attrs['data-testid'] === 'invite-error'), 'the old error is cleared');
});

// ------------------------------------------------------------------ U5

test('U5 the role select posts {role} once; a 403 shows the role text', async () => {
  const project = 'u5-board';
  const { el, calls } = await mountMembers(project, { role: [200, memberRow({ id: 'm-bob', email: 'bob@example.test', displayName: 'Bob', role: 'viewer', status: 'invited' })] });
  const sel = selectsIn(rowOf(el, 'Bob'))[0];
  assert.ok(sel, 'Bob has a role select');
  sel.value = 'viewer';
  fire(sel, 'change');
  await flush();
  const rp = posts(calls).filter((c) => c.url === `/api/hosted-board/${project}/members/m-bob/role`);
  assert.equal(rp.length, 1);
  assert.deepEqual(rp[0].body, { role: 'viewer' });

  const second = await mountMembers('u5-board-b', { role: [403, { error: 'forbidden', role: 'viewer', need: 'members.manage' }] });
  const s2 = selectsIn(rowOf(second.el, 'Ann'))[0];
  s2.value = 'member';
  fire(s2, 'change');
  await flush();
  assert.equal(posts(second.calls).length, 1);
  assert.match(text(second.el), /Your role \(viewer\) cannot do this\./);
});

// ------------------------------------------------------------------ U6

test('U6 REVOKE opens the in-app modal; cancel and Escape post nothing; confirm posts once', async () => {
  const project = 'u6-board';
  const { el, calls, doc } = await mountMembers(project);
  const revokeBtn = () => buttonIn(rowOf(el, 'Bob'), 'REVOKE');
  assert.ok(revokeBtn(), 'an owner sees REVOKE');
  assert.equal(buttonIn(rowOf(el, 'Dan'), 'REVOKE'), undefined, 'a revoked row has no REVOKE');

  fire(revokeBtn(), 'click');
  await flush();
  let dialog = dialogOf(el);
  assert.ok(dialog, 'the in-app modal opens');
  assert.match(text(dialog), /Bob/);
  fire(buttonIn(dialog, 'CANCEL'), 'click');
  await flush();
  assert.equal(dialogOf(el), undefined);
  assert.equal(posts(calls).length, 0, 'CANCEL posts nothing');

  fire(revokeBtn(), 'click');
  await flush();
  assert.ok(dialogOf(el));
  doc.listeners.keydown({ key: 'Escape', preventDefault() {} });
  await flush();
  assert.equal(dialogOf(el), undefined, 'Escape closes it');
  assert.equal(posts(calls).length, 0, 'Escape posts nothing');

  fire(revokeBtn(), 'click');
  await flush();
  dialog = dialogOf(el);
  fire(buttonIn(dialog, 'REVOKE'), 'click');
  await flush();
  const rv = posts(calls);
  assert.equal(rv.length, 1, 'CONFIRM posts once');
  assert.equal(rv[0].url, `/api/hosted-board/${project}/members/m-bob/revoke`);

  for (const f of ['src/screens/board/members.js', 'src/screens/board/accept.js', 'src/lib/board-members-api.js']) {
    const src = fs.readFileSync(new URL(`../${f}`, import.meta.url), 'utf8');
    assert.doesNotMatch(src, /window\.confirm|\bconfirm\(\s*['"`]|\balert\(|\bprompt\(/, `${f} has no native dialog`);
  }
});

// ------------------------------------------------------------------ U7

test('U7 a viewer: no invite form, no role select, no REVOKE; the role is named', async () => {
  const { el } = await mountMembers('u7-board', { me: [200, { role: 'viewer', member: { id: 'm-cat', kind: 'person', displayName: 'Cat', email: 'cat@example.test' } }] });
  assert.deepEqual(order(el), ['Ann', 'Bob', 'Cat', 'Dan'], 'the viewer still sees the table');
  assert.ok(!all(el).some((n) => n.localName === 'form'), 'no invite form');
  assert.equal(selectsIn(el).length, 0, 'no role select');
  assert.ok(!all(el).some((n) => n.localName === 'button' && n.textContent.trim() === 'REVOKE'), 'no REVOKE');
  assert.match(text(el), /Your role on this board is viewer\./);
});

// ------------------------------------------------------------------ U8

test('U8 a 404 board and a load failure each show their own text', async () => {
  const nob = await mountMembers('u8-none', { list: [404, { error: 'unknown endpoint' }], me: [404, { error: 'unknown endpoint' }] });
  assert.match(text(nob.el), /This project has no product board\./);
  assert.doesNotMatch(text(nob.el), /No members yet/);
  const boom = await mountMembers('u8-boom', { list: [500, { error: 'boom' }] });
  assert.match(text(boom.el), /could not load/i);
  assert.match(text(boom.el), /boom/);
  assert.doesNotMatch(text(boom.el), /No members yet/);
  const empty = await mountMembers('u8-empty', { list: [200, { members: [], truncated: false }] });
  assert.match(text(empty.el), /No members yet/);
  const trunc = await mountMembers('u8-trunc', { list: [200, { members: FIXTURE(), truncated: true }] });
  assert.match(text(trunc.el), /Showing the first 4 members/);
});

// ------------------------------------------------------------------ E1

test('E1 the Project page BOARD MEMBERS link opens the members screen through the real router', async () => {
  const project = 'e1-board';
  assert.ok(ROUTES.some(([p, C]) => p === '/board/:project/members' && C === BoardMembersScreen), 'one ROUTES row');
  const doc = installDom();
  setUrl(`/p/${project}`);
  const calls = boardFake(project);
  const el = doc.createElement('div');
  mounted.add(el);
  mount(h(App), el);
  await flush();
  const link = all(el).find((n) => n.localName === 'a' && n.attrs.href === `/board/${project}/members`);
  assert.ok(link, 'the Project page links to its board members');
  assert.equal(link.textContent.trim(), 'BOARD MEMBERS');
  fire(link, 'click');
  await flush();
  assert.equal(window.location.pathname, `/board/${project}/members`);
  assert.deepEqual(order(el), ['Ann', 'Bob', 'Cat', 'Dan'], 'the members screen renders in the shell');
  assert.ok(calls.some((c) => c.url === `/api/hosted-board/${project}/members`));
});

// ------------------------------------------------------------------ A1-A4

async function mountAccept(project, hash, fake = {}) {
  const doc = installDom();
  setUrl(`/board/${project}/accept${hash}`);
  const calls = boardFake(project, fake);
  const el = doc.createElement('div');
  mounted.add(el);
  mount(h(AcceptInviteScreen, { project }), el);
  await flush();
  return { el, calls };
}

test('A1 #invite=<token> posts once and shows the joined text', async () => {
  const { el, calls } = await mountAccept('a1-board', '#invite=v1.inv-a.123.sig', { accept: [200, { project: 'a1-board', role: 'viewer', memberId: 'm-a' }] });
  const ap = posts(calls);
  assert.equal(ap.length, 1, 'one POST');
  assert.equal(ap[0].url, '/api/hosted-board/a1-board/invites/accept');
  assert.deepEqual(ap[0].body, { token: 'v1.inv-a.123.sig' });
  assert.match(text(el), /You joined the a1-board product board as viewer\./);
});

test('A2 410: the expired-or-used text', async () => {
  const { el } = await mountAccept('a2-board', '#invite=v1.inv-b.1.sig', { accept: [410, { error: 'used' }] });
  assert.match(text(el), /This invite link has expired or was already used\. Ask the board owner for a new one\./);
  assert.doesNotMatch(text(el), /You joined/);
});

test('A3 400 and a missing token: the invalid text', async () => {
  const { el } = await mountAccept('a3-board', '#invite=garbage', { accept: [400, { error: 'invite' }] });
  assert.match(text(el), /This invite link is not valid\./);
  const none = await mountAccept('a3-none', '');
  assert.equal(posts(none.calls).length, 0, 'no token, no POST');
  assert.match(text(none.el), /This invite link is not valid\./);
});

test('A4 the hash leaves the address bar; publicScreenFor matches accept only; main.js renders it bare', async () => {
  await mountAccept('a4-board', '#invite=v1.inv-c.1.sig');
  assert.equal(window.location.hash, '', 'the token is gone from the address bar');
  assert.equal(window.location.pathname, '/board/a4-board/accept');
  const hit = publicScreenFor('/board/x/accept');
  assert.ok(hit, 'the accept path is public');
  assert.equal(hit.Component, AcceptInviteScreen);
  assert.deepEqual(hit.params, { project: 'x' });
  assert.equal(publicScreenFor('/board/x/members'), null);
  assert.equal(publicScreenFor('/'), null);
  assert.equal(publicScreenFor('/board/x/accept/y'), null);
  const main = fs.readFileSync(new URL('../src/main.js', import.meta.url), 'utf8');
  assert.match(main, /publicScreenFor\(window\.location\.pathname\)/);
  assert.match(main, /import \{ publicScreenFor \} from '\.\/screens\/board\/accept\.js';/);
});

test('A5 main.js keeps syncFleetDefault(api) at line start with no guard (round-1 regression pin)', () => {
  // Round 1 wrapped the call in `if (!publicScreen) ...`; the static pin
  // tests/theme-engine-console.bh-4844-test.sh greps ^syncFleetDefault\(api\).
  const main = fs.readFileSync(new URL('../src/main.js', import.meta.url), 'utf8');
  const lines = main.split('\n').filter((l) => /syncFleetDefault\(api\)/.test(l));
  assert.ok(lines.length >= 1, 'main.js calls syncFleetDefault(api)');
  for (const l of lines) {
    assert.match(l, /^syncFleetDefault\(api\)/, `the call starts the line: ${l}`);
    assert.doesNotMatch(l, /\bif \(/, `no guard on the line: ${l}`);
  }
});

// ------------------------------------------------------------------ API

test('API the module uses same-origin fetch and never fires the operator sign-in event', async () => {
  const fired = [];
  const prev = window.dispatchEvent;
  window.dispatchEvent = (e) => { fired.push(e && e.type); return true; };
  try {
    routedFetch(() => [401, { error: 'unauthorized' }]);
    await assert.rejects(membersApi.listMembers('api-board'), (e) => e.status === 401);
    assert.deepEqual(fired, [], 'no dash:unauthorized from a member call');
    routedFetch(() => [403, { error: 'forbidden', role: 'member', need: 'members.manage' }]);
    const err = await membersApi.revokeMember('api-board', 'm 1').catch((e) => e);
    assert.equal(membersApi.errorText(err), 'Your role (member) cannot do this.');
    const calls = routedFetch(() => [200, {}]);
    await membersApi.setMemberRole('a b', 'm/1', 'viewer');
    assert.equal(calls[0].url, '/api/hosted-board/a%20b/members/m%2F1/role');
  } finally {
    window.dispatchEvent = prev;
  }
});
