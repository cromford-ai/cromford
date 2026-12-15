// BH-8919 (BH-7913 wave 2): the ticket actions of a hosted ticket
// (screens/board/ticket-actions.js). The real TicketActions is mounted into
// the fake DOM; globalThis.fetch answers the same-origin proxy paths and keeps
// a small ticket state, so a re-read shows what the "server" stored. No
// vendor call. A native dialog throws (fake-dom).
//
//   A1  a comment sends 1 keyed POST {body}, then a re-read, and the thread
//       shows the new comment
//   A2  move sends {toStatus}
//   A3  turn sends {to}
//   A4  assign sends {kind:'agent', id}; unassign sends the cleared assignee
//   A5  a 409 {error:'mirrored', reason} shows the reason in a visible
//       role=alert, and the status shown does not change
//   A8  a skeleton shows while the ticket read is pending
// A6 and A7 (the mount on /t/<KEY>) are T7 and join this file there.
import test from 'node:test';
import assert from 'node:assert/strict';
import { h, render as mount } from 'preact';
import { flush } from './helpers/settle.js';
import { installDom, all, fire, buttonIn, byName, type, isDisabled } from './helpers/fake-dom.bh-5750.js';

installDom();
const { TicketActions } = await import('../src/screens/board/ticket-actions.js');

const P = 'acme';
const KEY = 'ACME-1';
const ID = 'id-1';
const BASE = `/api/hosted-board/${P}`;

function seed(over = {}) {
  return {
    id: ID, key: KEY, number: 1, title: 'beta report', description: null, status: 'todo', waitingOn: 'team',
    triageVerdict: null, source: 'hosted', externalUrl: null, assignee: null,
    createdAt: '2026-12-10T10:00:00Z', updatedAt: '2026-12-10T10:00:00Z',
    comments: [
      { id: 'c2', author: { userId: 'u2', name: 'Bea' }, body: 'second note', createdAt: '2026-12-10T12:00:00Z', isInternal: false },
      { id: 'c1', author: { userId: 'u1', name: 'Ann' }, body: 'first note', createdAt: '2026-12-10T11:00:00Z', isInternal: false }
    ],
    ...over
  };
}

// fetch over one ticket. refuse(verb) -> [status, body] answers that write
// instead of applying it. `hold` delays every GET.
function ticketFetch({ ticket = seed(), refuse = () => null, hold } = {}) {
  const calls = [];
  const state = { t: ticket };
  globalThis.fetch = async (url, init = {}) => {
    const u = String(url);
    const method = init.method || 'GET';
    const headers = init.headers || {};
    const body = init.body ? JSON.parse(init.body) : undefined;
    calls.push({ url: u, method, body, key: headers['Idempotency-Key'] });
    let status = 200;
    let payload = { error: 'not found' };
    const w = u.match(new RegExp(`^${BASE}/tickets/${ID}/(comments|move|turn|assign)$`));
    if (method === 'GET' && u === `${BASE}/tickets/${KEY}`) {
      if (hold) await hold;
      payload = state.t;
    } else if (method === 'POST' && w) {
      const r = refuse(w[1]);
      if (r) [status, payload] = r;
      else {
        const t = state.t;
        if (w[1] === 'comments') {
          state.t = { ...t, comments: [...t.comments, { id: 'c3', author: { userId: 'op', name: 'Operator' }, body: body.body, createdAt: '2026-12-10T13:00:00Z', isInternal: false }] };
          status = 201; payload = { id: 'c3', ticketId: ID, createdAt: '2026-12-10T13:00:00Z' };
        } else if (w[1] === 'move') { state.t = { ...t, status: body.toStatus }; payload = state.t; }
        else if (w[1] === 'turn') { state.t = { ...t, waitingOn: body.to }; payload = state.t; }
        else { state.t = { ...t, assignee: body.kind ? { kind: body.kind, id: body.id } : null }; payload = state.t; }
      }
    } else status = 404;
    return { ok: status >= 200 && status < 300, status, text: async () => JSON.stringify(payload) };
  };
  return calls;
}
const writes = (calls) => calls.filter((c) => c.method === 'POST');
const reads = (calls) => calls.filter((c) => c.method === 'GET');

const mounted = new Set();
test.afterEach(() => { for (const root of mounted) mount(null, root); mounted.clear(); });
async function mountActions({ settle = true } = {}) {
  const doc = installDom();
  const root = doc.createElement('div');
  doc.appendChild(root);
  mount(h(TicketActions, { project: P, ticket: KEY }), root);
  mounted.add(root);
  if (settle) await flush();
  return root;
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
const change = (el, value) => { el.value = value; fire(el, 'change'); };
const alerts = (root) => all(root).filter((n) => n.attrs && n.attrs.role === 'alert' && visible(root, n));
const byTest = (root, id) => all(root).find((n) => n.attrs && n.attrs['data-testid'] === id);
const thread = (root) => all(byTest(root, 'hb-thread')).filter((n) => n.localName === 'li').map((li) => li.textContent);
const keyOk = (k) => typeof k === 'string' && /^[A-Za-z0-9._:-]{8,128}$/.test(k);

// ── A1 ──────────────────────────────────────────────────────────────────
test('A1 a comment sends 1 keyed POST {body}, re-reads, and the thread shows it', async () => {
  const calls = ticketFetch();
  const root = await mountActions();
  const t0 = thread(root);
  assert.equal(t0.length, 2);
  assert.match(t0[0], /first note/, 'oldest first');
  assert.match(t0[0], /Ann/, 'the author shows');
  const send = buttonIn(root, 'SEND');
  assert.equal(isDisabled(send), true, 'SEND is disabled while the box is blank');
  type(byName(root, 'hb-comment'), 'third note');
  await flush();
  fire(buttonIn(root, 'SEND'), 'click');
  fire(buttonIn(root, 'SEND'), 'click');
  await flush();
  const w = writes(calls);
  assert.equal(w.length, 1, 'one POST for a double click');
  assert.equal(w[0].url, `${BASE}/tickets/${ID}/comments`);
  assert.deepEqual(w[0].body, { body: 'third note' });
  assert.ok(keyOk(w[0].key), 'the POST is keyed');
  assert.equal(reads(calls).length, 2, 'the panel re-read the ticket');
  const t1 = thread(root);
  assert.equal(t1.length, 3);
  assert.match(t1[2], /third note/);
  assert.equal(byName(root, 'hb-comment').value, '', 'the composer is cleared');
});

// ── A2 ──────────────────────────────────────────────────────────────────
test('A2 move sends {toStatus} and the re-read shows the new status', async () => {
  const calls = ticketFetch();
  const root = await mountActions();
  assert.match(byTest(root, 'hb-status').textContent, /todo/);
  change(byName(root, 'hb-move'), 'review');
  await flush();
  fire(buttonIn(root, 'MOVE'), 'click');
  await flush();
  const w = writes(calls);
  assert.equal(w.length, 1);
  assert.equal(w[0].url, `${BASE}/tickets/${ID}/move`);
  assert.deepEqual(w[0].body, { toStatus: 'review' });
  assert.ok(keyOk(w[0].key));
  assert.match(byTest(root, 'hb-status').textContent, /review/);
});

// ── A3 ──────────────────────────────────────────────────────────────────
test('A3 turn sends {to}', async () => {
  const calls = ticketFetch();
  const root = await mountActions();
  change(byName(root, 'hb-turn'), 'client');
  await flush();
  fire(buttonIn(root, 'SET TURN'), 'click');
  await flush();
  const w = writes(calls);
  assert.equal(w.length, 1);
  assert.equal(w[0].url, `${BASE}/tickets/${ID}/turn`);
  assert.deepEqual(w[0].body, { to: 'client' });
  assert.ok(keyOk(w[0].key));
  assert.match(byTest(root, 'hb-turn-now').textContent, /client/);
});

// ── A4 ──────────────────────────────────────────────────────────────────
test('A4 assign sends {kind:"agent", id}; unassign sends the cleared assignee', async () => {
  const calls = ticketFetch();
  const root = await mountActions();
  change(byName(root, 'hb-assign-kind'), 'agent');
  type(byName(root, 'hb-assign-id'), 'builder');
  await flush();
  fire(buttonIn(root, 'ASSIGN'), 'click');
  await flush();
  let w = writes(calls);
  assert.equal(w.length, 1);
  assert.equal(w[0].url, `${BASE}/tickets/${ID}/assign`);
  assert.deepEqual(w[0].body, { kind: 'agent', id: 'builder' });
  assert.ok(keyOk(w[0].key));
  assert.match(byTest(root, 'hb-assignee').textContent, /agent: builder/);
  fire(buttonIn(root, 'UNASSIGN'), 'click');
  await flush();
  w = writes(calls);
  assert.equal(w.length, 2);
  assert.deepEqual(w[1].body, { kind: null, id: null });
  assert.notEqual(w[1].key, w[0].key, 'each action has its own key');
  assert.match(byTest(root, 'hb-assignee').textContent, /unassigned/);
});

// ── A5 ──────────────────────────────────────────────────────────────────
test('A5 a 409 mirrored shows the reason in a visible alert and the status does not change', async () => {
  const reason = 'GH-7 is mirrored from github. Writes to mirrored tickets are not enabled yet.';
  const calls = ticketFetch({
    ticket: seed({ source: 'github', externalUrl: 'https://github.com/acme/app/issues/7' }),
    refuse: () => [409, { error: 'mirrored', reason }]
  });
  const root = await mountActions();
  // The mirrored chip names the stored source and links out.
  const chip = byTest(root, 'hb-mirrored');
  assert.ok(chip && visible(root, chip), 'a mirrored chip');
  assert.match(chip.textContent, /mirrored from github/);
  assert.ok(all(chip).some((n) => n.localName === 'a' && n.attrs.href === 'https://github.com/acme/app/issues/7'));
  change(byName(root, 'hb-move'), 'done');
  await flush();
  fire(buttonIn(root, 'MOVE'), 'click');
  await flush();
  assert.equal(writes(calls).length, 1);
  const a = alerts(root).find((n) => n.textContent.includes(reason));
  assert.ok(a, 'the reason shows in a visible role=alert');
  assert.ok(all(byTest(root, 'hb-move-block')).includes(a), 'the alert sits next to the MOVE control');
  assert.match(byTest(root, 'hb-status').textContent, /todo/, 'the status shown did not change');
  assert.equal(reads(calls).length, 1, 'no re-read after a refusal');
});

// ── A8 ──────────────────────────────────────────────────────────────────
test('A8 a skeleton shows while the ticket read is pending', async () => {
  let release;
  const hold = new Promise((r) => { release = r; });
  ticketFetch({ hold });
  const root = await mountActions({ settle: false });
  await flush();
  const skel = all(root).find((n) => n.nodeType === 1 && cls(n).includes('skel'));
  assert.ok(skel && visible(root, skel), 'a visible .skel while the read is pending');
  assert.equal(buttonIn(root, 'SEND'), undefined, 'no composer yet');
  release();
  await flush();
  assert.ok(buttonIn(root, 'SEND'), 'the composer shows after the read');
  assert.equal(all(root).some((n) => n.nodeType === 1 && cls(n).includes('skel')), false);
});

// ── A6 and A7: the mount on /t/<KEY> (T7) ───────────────────────────────
// The real ticket page (screens/Ticket.js TicketScreen) reached from a board
// list row link. fetch answers the coord jobs read (no job rows), the projects
// read, the connections read and the hosted ticket read.
const { TicketScreen } = await import('../src/screens/Ticket.js');
const { ListView } = await import('../src/screens/board/list-view.js');
const { resolveRoute } = await import('../src/app.js');
const { boardRows } = await import('../src/lib/hosted-board.js');

// pageFetch: `hosted` picks the projects and connections rows of acme.
// `holdProjects` delays the projects answer (the parallel-read proof).
function pageFetch({ prefix = `/api/hosted-board/${P}`, adapter = 'board', holdProjects } = {}) {
  const calls = [];
  globalThis.fetch = async (url, init = {}) => {
    const u = String(url);
    const method = init.method || 'GET';
    calls.push({ url: u, method });
    let a = [404, { error: 'nope' }];
    if (u.startsWith('/api/coord/jobs?')) a = [200, { as_of: '2026-12-14T10:00:00Z', jobs: [] }];
    else if (u === '/api/dash/projects') {
      if (holdProjects) await holdProjects;
      a = [200, { projects: [{ project: P, repo: 'acme/app', board_api_prefix: prefix }] }];
    } else if (u === '/api/coord/connections') a = [200, { connections: [{ project: P, adapter, adapterSource: 'registry' }] }];
    else if (method === 'GET' && u === `${BASE}/tickets/${KEY}`) a = [200, seed()];
    else if (u.startsWith('/api/coord/steer?')) a = [200, { notes: [] }];
    const [status, body] = a;
    return { ok: status >= 200 && status < 300, status, text: async () => JSON.stringify(body) };
  };
  return calls;
}

// Follow a list row link: mount the board list, read the row's href, put it
// in the address bar and resolve the route the app would mount.
async function followRowLink(doc) {
  const listRoot = doc.createElement('div');
  doc.appendChild(listRoot);
  mount(h(ListView, { project: P, rows: boardRows([seed()]) }), listRoot);
  mounted.add(listRoot);
  await flush();
  const a = all(listRoot).find((n) => n.localName === 'a' && String(n.attrs.href || '').startsWith(`/t/${KEY}`));
  assert.ok(a && visible(listRoot, a), 'the list row has a visible ticket link');
  const href = a.attrs.href;
  const [path, q = ''] = href.split('?');
  const search = q ? `?${q}` : '';
  window.location.pathname = path;
  window.location.search = search;
  return { href, route: resolveRoute(path, search) };
}

async function mountTicketPage(doc, params) {
  const root = doc.createElement('div');
  doc.appendChild(root);
  mount(h(TicketScreen, params), root);
  mounted.add(root);
  return root;
}
// A tree dump (tag, attributes, text) to compare two renders of one page.
const dump = (n) => (n.nodeType === 3 ? String(n.data)
  : `<${n.localName || '#'}${JSON.stringify(n.attrs || {})}>${n.childNodes.map(dump).join('')}</>`);
const actionsPanel = (root) => all(root).find((n) => n.nodeType === 1 && cls(n).includes('hb-actions'));

test('A6 a list row link opens TicketScreen with ?project=acme and no job rows, and TicketActions is visible', async () => {
  let release;
  const holdProjects = new Promise((r) => { release = r; });
  const calls = pageFetch({ holdProjects });
  const doc = installDom();
  const { href, route } = await followRowLink(doc);
  assert.equal(href, `/t/${KEY}?project=${P}`);
  assert.equal(route.Component, TicketScreen, 'the link resolves to the ticket page');
  const root = await mountTicketPage(doc, route.params);
  await flush();
  // The projects and connections reads run in parallel: the connections read
  // is on the wire while the projects answer is still held.
  assert.ok(calls.some((c) => c.url === '/api/dash/projects'), 'the projects read started');
  assert.ok(calls.some((c) => c.url === '/api/coord/connections'), 'the connections read started before the projects answer');
  release();
  await flush();
  await flush();
  assert.ok(calls.some((c) => c.url === `${BASE}/tickets/${KEY}`), 'the panel read the hosted ticket');
  const panel = actionsPanel(root);
  assert.ok(panel && visible(root, panel), 'TicketActions is visible on the ticket page');
  assert.ok(buttonIn(root, 'SEND') && visible(root, buttonIn(root, 'SEND')), 'the comment composer is visible');
  assert.match(byTest(root, 'hb-status').textContent, /todo/);
  assert.match(root.textContent, /NOTHING ON FILE/, 'the no-jobs branch still renders');
});

test('A7 a non-hosted project gets no TicketActions, and the NOTHING ON FILE output does not change', async () => {
  for (const [label, opts] of [
    ['in-app board prefix', { prefix: '/api' }],
    ['github-issues adapter', { adapter: 'github-issues' }],
    ['near-miss prefix', { prefix: '/api/hosted-boardx/acme' }]
  ]) {
    // The page with ?project= for a non-hosted project.
    const calls = pageFetch(opts);
    const doc = installDom();
    window.location.pathname = `/t/${KEY}`;
    window.location.search = `?project=${P}`;
    const root = await mountTicketPage(doc, { ticket: KEY });
    await flush();
    await flush();
    assert.equal(Boolean(actionsPanel(root)), false, `${label}: no TicketActions`);
    assert.equal(calls.some((c) => c.url.startsWith(BASE)), false, `${label}: no hosted-board call`);
    const withQuery = dump(root);
    assert.ok(withQuery.length > 200, `${label}: the page rendered`);
    // The same page with no query: the output is the same.
    pageFetch(opts);
    const doc2 = installDom();
    window.location.pathname = `/t/${KEY}`;
    window.location.search = '';
    const root2 = await mountTicketPage(doc2, { ticket: KEY });
    await flush();
    await flush();
    assert.match(root2.textContent, /NOTHING ON FILE/);
    assert.equal(withQuery, dump(root2), `${label}: the NOTHING ON FILE output does not change`);
  }
  // A bad ?project= is ignored: no projects, connections or hosted read for it.
  const calls = pageFetch();
  const doc = installDom();
  window.location.search = '?project=ACME/../x';
  const root = await mountTicketPage(doc, { ticket: KEY });
  await flush();
  await flush();
  assert.equal(Boolean(actionsPanel(root)), false, 'an invalid ?project= mounts nothing');
  assert.equal(calls.some((c) => c.url === '/api/coord/connections' || c.url.startsWith(BASE)), false);
});
