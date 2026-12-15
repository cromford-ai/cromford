// BH-8919 (BH-7913 wave 2), T8: the Kanban BOARDS tab reads the hosted tables
// for a hosted project instead of the hub's ticket snapshot. The real
// KanbanScreen is mounted into the fake DOM under a FleetContext with two
// projects: `acme` (hosted) and `snap` (in the snapshot). globalThis.fetch
// answers the dash reads, the coord connections read and the same-origin
// hosted-board proxy paths, and keeps every call. No vendor call.
//
//   K1  the isHostedProject / hostedProjectSet table of 9 cases
//   K2  acme columns come from /api/hosted-board/acme/... (the snapshot's
//       different acme tickets are ignored); snap columns come from the
//       snapshot and no /api/hosted-board/snap call is made
//   K3  connections not loaded yet, or the connections read fails: every pane
//       uses the snapshot and no hosted call is made
//   K4  the hosted pane has a visible OPEN BOARD link to /board/acme;
//       following it mounts BoardScreen (the entry-point test)
//   K5  the hosted pane shows a .skel before its read resolves, and it renders
//       when the snapshot is {ok:false}
import test from 'node:test';
import assert from 'node:assert/strict';
import { h, render as mount } from 'preact';
import { flush } from './helpers/settle.js';
import { installDom, all, fire, buttonIn } from './helpers/fake-dom.bh-5750.js';

installDom();
const { KanbanScreen } = await import('../src/screens/Kanban.js');
const { FleetContext, resolveRoute } = await import('../src/app.js');
const { BoardScreen } = await import('../src/screens/Board.js');
const { isHostedProject, hostedProjectSet } = await import('../src/lib/hosted-board.js');

const HB = '/api/hosted-board/acme';
const BOARD = 'product-board';

const HOSTED_TICKETS = [
  { id: 'id-1', key: 'ACME-1', number: 1, title: 'hosted alpha', status: 'todo', waitingOn: 'team', triageVerdict: null, source: 'hosted', assignee: null, createdAt: '2026-12-10T10:00:00Z', updatedAt: '2026-12-10T10:00:00Z' },
  { id: 'id-2', key: 'ACME-2', number: 2, title: 'hosted beta', status: 'review', waitingOn: 'team', triageVerdict: 'ready', source: 'hosted', assignee: null, createdAt: '2026-12-11T10:00:00Z', updatedAt: '2026-12-11T10:00:00Z' }
];
const SNAPSHOT = {
  ok: true,
  generated_at_epoch: Math.floor(Date.now() / 1000), // determinism: ok only the age label reads it; no assertion depends on the value
  projects: {
    // A stale acme entry: it must never reach the acme pane.
    acme: { board_id: 'old', tickets: [{ key: 'ACME-99', title: 'stale snapshot ticket', status: 'todo', updatedAt: '2026-12-01T10:00:00Z' }] },
    snap: { board_id: 'b-snap', tickets: [{ key: 'SNAP-7', title: 'snapshot ticket', status: 'in_progress', updatedAt: '2026-12-01T10:00:00Z' }] }
  }
};
const PROJECTS = { projects: [
  { project: 'acme', repo: 'acme/app', board_api_prefix: HB },
  { project: 'snap', repo: 'snap/app', board_api_prefix: '/api' }
] };
const CONNS = { connections: [
  { project: 'acme', adapter: 'board', adapterSource: 'registry' },
  { project: 'snap', adapter: 'board', adapterSource: 'registry' }
] };

// kanbanFetch: every call kept. `holdConns` / `holdHosted` delay those answers;
// `connsFail` answers the connections read 500; `snapshot` overrides the body.
function kanbanFetch({ holdConns, holdHosted, connsFail = false, snapshot = SNAPSHOT } = {}) {
  const calls = [];
  globalThis.fetch = async (url, init = {}) => {
    const u = String(url);
    calls.push({ url: u, method: init.method || 'GET' });
    let a = [404, { error: 'not in this fixture' }];
    if (u === '/api/dash/tickets-snapshot') a = [200, snapshot];
    else if (u === '/api/dash/projects') a = [200, PROJECTS];
    else if (u === '/api/coord/connections') {
      if (holdConns) await holdConns;
      a = connsFail ? [500, { error: 'boom' }] : [200, CONNS];
    } else if (u === `${HB}/boards`) {
      if (holdHosted) await holdHosted;
      a = [200, { boards: [{ id: BOARD, name: 'Product board', keyPrefix: 'ACME' }] }];
    } else if (u === `${HB}/boards/${BOARD}/tickets`) a = [200, { tickets: HOSTED_TICKETS, nextCursor: null }];
    const [status, body] = a;
    return { ok: status >= 200 && status < 300, status, text: async () => JSON.stringify(body) };
  };
  return calls;
}

const mounted = new Set();
test.afterEach(() => { for (const root of mounted) mount(null, root); mounted.clear(); });

const FLEET = { data: { projects: ['acme', 'snap'] }, loading: false, error: null, secondsLeft: 30 };
async function mountBoardsTab() {
  const doc = installDom();
  const root = doc.createElement('div');
  doc.appendChild(root);
  mount(h(FleetContext.Provider, { value: FLEET }, h(KanbanScreen, {})), root);
  mounted.add(root);
  await flush();
  fire(buttonIn(root, 'BOARDS'), 'click');
  await flush();
  return { doc, root };
}

function visible(root, n) {
  if (!n) return false;
  for (let p = n; p; p = p.parentNode) {
    if (p.attrs && ('hidden' in p.attrs || p.attrs['aria-hidden'] === 'true')) return false;
    if (p.style && p.style.display === 'none') return false;
    if (p === root) return true;
  }
  return false;
}
const cls = (n) => ((n.attrs && n.attrs.class) || '').split(/\s+/);
// A board pane: the Section whose title text starts "BOARD · <project>".
const paneOf = (root, project) => all(root).find((n) => cls(n).includes('section')
  && all(n).some((c) => cls(c).includes('section__title') && c.textContent.replace(/\s+/g, ' ').trim().startsWith(`BOARD · ${project}`)));
const hostedCalls = (calls, p) => calls.filter((c) => c.url.startsWith(`/api/hosted-board/${p}/`));
const linkIn = (n, text) => all(n).find((c) => c.localName === 'a' && c.textContent.trim() === text);

test('K1 isHostedProject and hostedProjectSet over the 9 decision cases', () => {
  const hp = (prefix) => ({ project: 'acme', board_api_prefix: prefix });
  const cn = (adapter) => ({ project: 'acme', adapter });
  const cases = [
    ['board + hosted prefix', hp(HB), cn('board'), true],
    ['board + in-app /api prefix', hp('/api'), cn('board'), false],
    ['github-issues override + hosted prefix', hp(HB), cn('github-issues'), false],
    ['adapter null (adapterError)', hp(HB), cn(null), false],
    ['prefix null', hp(null), cn('board'), false],
    ['prefix "-"', hp('-'), cn('board'), false],
    ['near-miss /api/hosted-boardx/acme', hp('/api/hosted-boardx/acme'), cn('board'), false],
    ['no projects row', null, cn('board'), false]
  ];
  for (const [label, prow, crow, want] of cases) {
    assert.equal(isHostedProject(prow, crow), want, label);
  }
  // Case 9: connections not loaded yet -> null (the snapshot for all).
  assert.equal(hostedProjectSet(PROJECTS, null), null, 'connections not loaded');
  assert.equal(hostedProjectSet(null, CONNS), null, 'projects not loaded');
  assert.deepEqual([...hostedProjectSet(PROJECTS, CONNS)], ['acme']);
});

test('K2 acme columns come from the hosted route; snap columns come from the snapshot', async () => {
  const calls = kanbanFetch();
  const { root } = await mountBoardsTab();
  await flush();
  assert.ok(calls.some((c) => c.url === `${HB}/boards`), 'the hosted boards read ran');
  assert.ok(calls.some((c) => c.url === `${HB}/boards/${BOARD}/tickets`), 'the hosted tickets read ran');
  assert.equal(hostedCalls(calls, 'snap').length, 0, 'no hosted call for the snapshot project');
  assert.ok(hostedCalls(calls, 'acme').every((c) => c.method === 'GET'), 'the pane only reads');

  const acme = paneOf(root, 'acme');
  assert.ok(acme && visible(root, acme), 'the acme pane is visible');
  assert.match(acme.textContent, /hosted alpha/);
  assert.match(acme.textContent, /hosted beta/);
  assert.doesNotMatch(acme.textContent, /stale snapshot ticket|ACME-99/, 'the acme snapshot entry is ignored');
  assert.match(acme.textContent, /live from the product board/);
  // The card key opens the hosted ticket page with its project.
  const key = all(acme).find((n) => n.localName === 'a' && n.textContent.trim() === 'ACME-1');
  assert.equal(key && key.attrs.href, '/t/ACME-1?project=acme');

  const snap = paneOf(root, 'snap');
  assert.ok(snap && visible(root, snap), 'the snap pane is visible');
  assert.match(snap.textContent, /snapshot ticket/);
  assert.doesNotMatch(snap.textContent, /live from the product board/);
  assert.equal(linkIn(snap, 'OPEN BOARD'), undefined, 'a snapshot pane has no OPEN BOARD link');
});

test('K3 while connections are not loaded, or the read fails, every pane uses the snapshot', async () => {
  // Not loaded yet: the connections answer is held.
  let release;
  const holdConns = new Promise((r) => { release = r; });
  let calls = kanbanFetch({ holdConns });
  let { root } = await mountBoardsTab();
  await flush();
  assert.equal(hostedCalls(calls, 'acme').length, 0, 'no hosted call before connections load');
  let acme = paneOf(root, 'acme');
  assert.ok(acme && visible(root, acme));
  assert.match(acme.textContent, /stale snapshot ticket/, 'acme shows its snapshot entry while unknown');
  release();
  await flush();
  for (const r of mounted) mount(null, r);
  mounted.clear();

  // The read fails.
  calls = kanbanFetch({ connsFail: true });
  ({ root } = await mountBoardsTab());
  await flush();
  assert.equal(hostedCalls(calls, 'acme').length, 0, 'no hosted call when connections fail');
  acme = paneOf(root, 'acme');
  assert.match(acme.textContent, /stale snapshot ticket/);
  assert.doesNotMatch(root.textContent, /live from the product board/);
  assert.match(paneOf(root, 'snap').textContent, /snapshot ticket/);
});

test('K4 the hosted pane OPEN BOARD link goes to /board/acme and mounts BoardScreen', async () => {
  const calls = kanbanFetch();
  const { doc, root } = await mountBoardsTab();
  await flush();
  const acme = paneOf(root, 'acme');
  const open = linkIn(acme, 'OPEN BOARD');
  assert.ok(open && visible(root, open), 'OPEN BOARD is visible on the hosted pane');
  assert.equal(open.attrs.href, '/board/acme');
  const route = resolveRoute(open.attrs.href);
  assert.equal(route.Component, BoardScreen);
  assert.deepEqual(route.params, { project: 'acme' });

  const before = calls.length;
  const boardRoot = doc.createElement('div');
  doc.appendChild(boardRoot);
  mount(h(route.Component, route.params), boardRoot);
  mounted.add(boardRoot);
  await flush();
  assert.ok(calls.slice(before).some((c) => c.url === `${HB}/boards`), 'BoardScreen read the boards');
  assert.match(boardRoot.textContent, /PRODUCT BOARD/);
  assert.match(boardRoot.textContent, /hosted alpha/);
});

test('K5 the hosted pane shows a skeleton first and renders when the snapshot is {ok:false}', async () => {
  let release;
  const holdHosted = new Promise((r) => { release = r; });
  kanbanFetch({ holdHosted, snapshot: { ok: false, unavailable: 'watchdog read failed' } });
  const { root } = await mountBoardsTab();
  await flush();
  const acme = paneOf(root, 'acme');
  assert.ok(acme && visible(root, acme), 'the hosted pane renders with an unusable snapshot');
  assert.ok(all(acme).some((n) => n.nodeType === 1 && cls(n).includes('skel') && visible(root, n)), 'a .skel shows while the hosted read is pending');
  // The snapshot banner still shows, for the non-hosted project.
  assert.match(root.textContent, /No ticket snapshot to show/);
  assert.match(root.textContent, /watchdog read failed/);
  release();
  await flush();
  const after = paneOf(root, 'acme');
  assert.match(after.textContent, /hosted alpha/);
  assert.equal(all(after).some((n) => n.nodeType === 1 && cls(n).includes('skel')), false, 'the skeleton is gone');
});

// K6 (D62: the new branches): the ALL filter on a hosted project alone shows no
// snapshot banner or footnote, and a failed hosted read shows its error inside
// the pane, beside OPEN BOARD, with no snapshot tickets in it.
test('K6 a hosted-only list needs no snapshot, and a hosted read error stays in its pane', async () => {
  kanbanFetch({ snapshot: { ok: false, unavailable: 'watchdog read failed' } });
  let { root } = await mountBoardsTab();
  fire(buttonIn(root, 'acme'), 'click');
  await flush();
  assert.match(paneOf(root, 'acme').textContent, /hosted alpha/);
  assert.doesNotMatch(root.textContent, /No ticket snapshot to show/, 'no snapshot banner for a hosted-only list');
  assert.equal(paneOf(root, 'snap'), undefined);
  for (const r of mounted) mount(null, r);
  mounted.clear();

  const calls = kanbanFetch();
  const base = globalThis.fetch;
  globalThis.fetch = async (url, init) => (String(url) === `${HB}/boards`
    ? { ok: false, status: 503, text: async () => JSON.stringify({ error: 'hosted board not configured: HOSTED_BOARD_OPERATOR_TOKEN' }) }
    : base(url, init));
  ({ root } = await mountBoardsTab());
  await flush();
  const acme = paneOf(root, 'acme');
  assert.ok(acme && visible(root, acme));
  assert.match(acme.textContent, /HOSTED_BOARD_OPERATOR_TOKEN/, 'the 503 reason shows in the hosted pane');
  assert.ok(linkIn(acme, 'OPEN BOARD'), 'OPEN BOARD stays on the error pane');
  assert.doesNotMatch(acme.textContent, /stale snapshot ticket/, 'a failed hosted read never falls back to the snapshot entry');
  assert.equal(calls.filter((c) => c.url.startsWith(`${HB}/boards/`)).length, 0, 'no tickets read without a board');
});
