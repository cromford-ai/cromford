// BH-8920: the members client and the member shell through the REAL proxy
// (functions/api/hosted-board/[[path]].js). Only the console probe and the
// jobs worker are stubs; any other host throws (0 network).
//
//   M1 operator: invite, role, revoke and accept each reach upstream, keyed,
//      with a new key per action
//   M2 a member (hbm only) opens the board, members and ticket pages with no
//      operator call and no NOT SIGNED IN; navigation stays in the shell
//   M3 a viewer's move and create are refused in place; nothing locks
//   M4 the operator and a visitor with no session get the App
//   M5 the accept page links on to the board
import test from 'node:test';
import assert from 'node:assert/strict';
import { h, render as mount } from 'preact';
import { onRequest } from '../functions/api/hosted-board/[[path]].js';
import { flush } from './helpers/settle.js';
import { installDom, all, fire, buttonIn, byName, byTestId, dialogOf, confirmOf, type } from './helpers/fake-dom.bh-5750.js';

const ORIGIN = 'https://console.test';
const JOBS = 'https://harness-jobs.operator.workers.dev';
const CONSOLE = 'https://harness-console.operator.workers.dev';
const setUrl = (to) => {
  const u = new URL(to, ORIGIN);
  Object.assign(window.location, { pathname: u.pathname, search: u.search, hash: u.hash });
};
const listeners = {};
globalThis.window = {
  location: { pathname: '/', search: '', hash: '' },
  dispatchEvent(e) { (listeners[e.type] || new Set()).forEach((fn) => fn(e)); return true; },
  addEventListener(t, fn) { (listeners[t] = listeners[t] || new Set()).add(fn); },
  removeEventListener(t, fn) { if (listeners[t]) listeners[t].delete(fn); },
  history: { pushState(_s, _t, to) { setUrl(to); }, replaceState(_s, _t, to) { setUrl(to); } },
  scrollTo() {},
  localStorage: { getItem() { return null; }, setItem() {}, removeItem() {} },
  matchMedia: () => ({ matches: false, addEventListener() {}, removeEventListener() {} })
};

const { App } = await import('../src/app.js');
const { BoardEntry } = await import('../src/screens/board/member-shell.js');
const { AcceptInviteScreen } = await import('../src/screens/board/accept.js');
const client = await import('../src/lib/board-members-api.js');

const mounted = new Set();
test.afterEach(() => { for (const r of mounted) mount(null, r); mounted.clear(); });

const json = (status, body) => new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json' } });
const ROW = { id: 'm-1', kind: 'person', email: 'v@example.test', displayName: 'Vi', role: 'viewer', status: 'active' };
const TICKET = {
  id: 'id-1', key: 'AC-1', number: 1, title: 'beta report', status: 'todo', waitingOn: 'team', source: 'hosted',
  assignee: null, createdAt: '2026-12-10T10:00:00Z', comments: []
};

// The browser's fetch: a hosted-board path runs the real proxy with `cookie`;
// any other same-origin path is an operator read, refused as off-cookie.
function browser({ cookie, project }) {
  const upstream = [];
  const operatorCalls = [];
  const operator = /dash=/.test(cookie);
  const base = `${JOBS}/api/hosted-board/${project}`;
  const worker = (url, method) => {
    const p = url.slice(base.length);
    if (p === '/me') return json(200, operator ? { role: 'operator', member: null } : { role: 'viewer', member: { id: 'm-1', displayName: 'Vi' } });
    if (p === '/members') return json(200, { members: [ROW], truncated: false });
    if (p === '/boards') return json(200, { boards: [{ id: 'b1', name: 'Acme board' }] });
    if (p === '/boards/b1/tickets' && method === 'GET') return json(200, { tickets: [TICKET], nextCursor: null });
    if (p === '/tickets/AC-1') return json(200, TICKET);
    if (p.startsWith('/tickets/') || p.startsWith('/boards/')) {
      return json(403, { error: 'forbidden', role: 'viewer', need: p.endsWith('/move') ? 'move' : 'create' });
    }
    return json(200, {});
  };
  globalThis.fetch = async (input, init = {}) => {
    const url = String(input);
    if (url.startsWith('/api/hosted-board/')) {
      const { pathname } = new URL(url, ORIGIN);
      return onRequest({
        request: new Request(ORIGIN + url, { method: init.method, body: init.body, headers: { ...init.headers, cookie, origin: ORIGIN } }),
        env: { HOSTED_BOARD_OPERATOR_TOKEN: 'op-fixture' },
        params: { path: pathname.slice('/api/hosted-board/'.length).split('/').map(decodeURIComponent) }
      });
    }
    if (url.startsWith('/')) {
      operatorCalls.push(url);
      return operator ? json(200, {}) : json(403, { error: 'unauthorized' });
    }
    if (url.startsWith(`${CONSOLE}/`)) return new Response('', { status: operator ? 200 : 401 });
    if (url.startsWith(`${JOBS}/`)) {
      const method = init.method || 'GET';
      upstream.push({ path: url.slice(base.length), method, headers: new Headers(init.headers) });
      return worker(url, method);
    }
    throw new Error(`unexpected host in test: ${url}`);
  };
  return { upstream, operatorCalls };
}

async function open(Component, props, url) {
  const doc = installDom();
  setUrl(url);
  const el = doc.createElement('div');
  mounted.add(el);
  mount(h(Component, props), el);
  await flush();
  return el;
}
const text = (el) => el.textContent.replace(/\s+/g, ' ');
const linkTo = (el, href) => all(el).find((n) => n.localName === 'a' && n.attrs.href === href);

test('M1 every operator write of the members client passes the real proxy, one new key per action', async () => {
  const f = browser({ cookie: 'dash=ok', project: 'm1' });
  await client.inviteMember('m1', { email: 'a@example.test', displayName: 'A', role: 'owner' });
  await client.setMemberRole('m1', 'm-1', 'member');
  await client.revokeMember('m1', 'm-1');
  await client.acceptInvite('m1', 'v1.x.1.y');
  assert.deepEqual(f.upstream.map((c) => `${c.method} ${c.path}`),
    ['POST /members/invite', 'POST /members/m-1/role', 'POST /members/m-1/revoke', 'POST /invites/accept']);
  const keys = f.upstream.map((c) => c.headers.get('idempotency-key'));
  assert.ok(keys.every((k) => /^[A-Za-z0-9._:-]{8,128}$/.test(k || '')));
  assert.equal(new Set(keys).size, 4);
});

test('M2 a member opens the board, the ticket and the members page with no operator call', async () => {
  const f = browser({ cookie: 'hbm=s', project: 'm2' });
  const el = await open(BoardEntry, { App }, '/board/m2');
  assert.equal(byTestId(el, 'member-shell').length, 1);
  assert.match(text(el), /Vi · viewer/);
  assert.match(text(el), /beta report/);

  fire(linkTo(el, '/t/AC-1?project=m2'), 'click');
  await flush();
  assert.equal(byTestId(el, 'hb-move-block').length, 1, 'the ticket opens in the shell');

  fire(linkTo(el, '/board/m2/members'), 'click');
  await flush();
  assert.match(text(el), /v@example\.test/);
  assert.equal(linkTo(el, '/p/m2'), undefined, 'no link to an operator page');
  assert.doesNotMatch(text(el), /NOT SIGNED IN/);
  assert.deepEqual(f.operatorCalls, []);
  assert.equal(f.upstream.filter((c) => c.headers.get('authorization')).length, 0);
});

test('M3 a viewer\'s move and create are refused in place and nothing locks', async () => {
  const f = browser({ cookie: 'hbm=s', project: 'm3' });
  const fired = [];
  const onLock = () => fired.push(1);
  window.addEventListener('dash:unauthorized', onLock);
  try {
    const el = await open(BoardEntry, { App }, '/t/AC-1?project=m3');
    const block = byTestId(el, 'hb-move-block')[0];
    const sel = byName(block, 'hb-move');
    sel.value = 'done'; fire(sel, 'change');
    await flush();
    fire(buttonIn(block, 'MOVE'), 'click');
    await flush();
    assert.equal(f.upstream.filter((c) => c.path === '/tickets/id-1/move').length, 1);
    assert.match(text(block), /Your role \(viewer\) cannot do this\./);
    assert.match(byTestId(el, 'hb-status')[0].textContent, /todo/);

    fire(linkTo(el, '/board/m3'), 'click');
    await flush();
    fire(buttonIn(el, 'NEW TICKET'), 'click');
    await flush();
    type(byName(dialogOf(el), 'hb-new-title'), 'x');
    await flush();
    fire(confirmOf(dialogOf(el)), 'click');
    await flush();
    assert.match(text(dialogOf(el)), /Your role \(viewer\) cannot do this\./);
    assert.deepEqual(fired, []);
  } finally { window.removeEventListener('dash:unauthorized', onLock); }
});

test('M4 the operator gets the App; a visitor with no session gets NOT SIGNED IN', async () => {
  browser({ cookie: 'dash=ok', project: 'm4' });
  const op = await open(BoardEntry, { App }, '/board/m4');
  assert.equal(byTestId(op, 'member-shell').length, 0);
  assert.match(text(op), /beta report/);
  assert.ok(all(op).some((n) => n.localName === 'nav'), 'the operator shell');

  browser({ cookie: '', project: 'm4b' });
  assert.match(text(await open(BoardEntry, { App }, '/board/m4b')), /NOT SIGNED IN/);

  const f = browser({ cookie: 'dash=ok', project: 'm4c' });
  await open(BoardEntry, { App }, '/alerts');
  assert.deepEqual(f.upstream, [], 'no /me read on an operator page');
});

test('M5 the accept page links to the board after the join', async () => {
  browser({ cookie: '', project: 'm5' });
  const el = await open(AcceptInviteScreen, { project: 'm5' }, '/board/m5/accept#invite=v1.x.1.y');
  assert.match(text(el), /You joined the m5 product board/);
  assert.equal(linkTo(el, '/board/m5').textContent, 'OPEN THE BOARD');
});
