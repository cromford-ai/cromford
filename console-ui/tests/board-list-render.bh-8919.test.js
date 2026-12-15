// BH-8919 (BH-7913 wave 2): /board/<project>, the hosted product board list.
// The real BoardScreen is mounted into the fake DOM; globalThis.fetch answers
// the same-origin proxy paths (/api/hosted-board/<p>/...). No vendor call.
//
//   L1  3 seeded tickets -> 3 visible tbody rows in a table.tbl; no .card element
//   L2  each of the 8 headers: one click puts the rows in ascending order, a
//       second click in descending order (row keys compared)
//   L3  status filter `done` leaves only the done row, and "1 of 3 shown"
//   L4  the turn, source and text filters each hide the rows that do not match
//   L5  every row has a visible a[href="/t/<KEY>?project=acme"]
//   L6  a .skel is visible before the reads resolve; with nextCursor the "loaded
//       tickets" line and LOAD MORE are visible; LOAD MORE reads ?cursor= and
//       appends; with no board the empty state names the token issue command
//   L7  resolveRoute('/board/acme') returns BoardScreen with {project:'acme'},
//       and the KANBAN menu item lights for /board/acme
import test from 'node:test';
import assert from 'node:assert/strict';
import { h, render as mount } from 'preact';
import { flush } from './helpers/settle.js';
import { installDom, all, fire, buttonIn, byName, type } from './helpers/fake-dom.bh-5750.js';

installDom();
const { BoardScreen } = await import('../src/screens/Board.js');
const { resolveRoute, NAV } = await import('../src/app.js');

const P = 'acme';
const BOARD = 'product-board';
const LIST = `/api/hosted-board/${P}/boards/${BOARD}/tickets`;

// Three tickets whose every column orders differently, so a sort on any one
// column gives a distinct key order.
const T = [
  {
    id: 'id-1', key: 'ACME-1', number: 1, title: 'beta report', status: 'todo', waitingOn: 'team',
    triageVerdict: 'ready', source: 'hosted', assignee: { kind: 'agent', id: 'builder' },
    createdAt: '2026-12-10T10:00:00Z', updatedAt: '2026-12-10T10:00:00Z'
  },
  {
    id: 'id-2', key: 'ACME-2', number: 2, title: 'alpha export', status: 'done', waitingOn: 'client',
    triageVerdict: 'needs_clarification', source: 'github', assignee: { kind: 'person', id: 'ann' },
    createdAt: '2026-12-12T10:00:00Z', updatedAt: '2026-12-12T10:00:00Z'
  },
  {
    id: 'id-3', key: 'ACME-3', number: 3, title: 'gamma login', status: 'review', waitingOn: 'team',
    triageVerdict: null, source: 'hosted', assignee: null,
    createdAt: '2026-12-11T10:00:00Z', updatedAt: '2026-12-11T10:00:00Z'
  }
];

// fetch by path; every call is kept. `hold` returns a promise the test resolves.
function boardFetch({ boards = [{ id: BOARD, name: 'Product board', keyPrefix: 'ACME' }], pages, hold } = {}) {
  const calls = [];
  const pageList = pages || [{ tickets: T, nextCursor: null }];
  globalThis.fetch = async (url, init = {}) => {
    const u = String(url);
    calls.push({ url: u, method: init.method || 'GET' });
    if (hold) await hold;
    let status = 200;
    let body = { error: 'not found' };
    if (u === `/api/hosted-board/${P}/boards`) body = { boards };
    else if (u === LIST) body = pageList[0];
    else if (u.startsWith(`${LIST}?cursor=`)) {
      const c = decodeURIComponent(u.split('?cursor=')[1]);
      body = pageList.find((pg, i) => i > 0 && pg.after === c) || { tickets: [], nextCursor: null };
    } else status = 404;
    return { ok: status >= 200 && status < 300, status, text: async () => JSON.stringify(body) };
  };
  return calls;
}

const mounted = new Set();
test.afterEach(() => { for (const root of mounted) mount(null, root); mounted.clear(); });
async function mountBoard(project = P) {
  const doc = installDom();
  const root = doc.createElement('div');
  doc.appendChild(root);
  mount(h(BoardScreen, { project }), root);
  mounted.add(root);
  await flush();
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
const table = (root) => all(root).find((n) => n.localName === 'table' && cls(n).includes('tbl'));
const bodyRows = (root) => {
  const t = table(root);
  if (!t) return [];
  const tbody = all(t).find((n) => n.localName === 'tbody');
  return tbody.childNodes.filter((n) => n.localName === 'tr' && visible(root, n));
};
const rowKeys = (root) => bodyRows(root).map((tr) => {
  const a = all(tr).find((n) => n.localName === 'a' && /^\/t\//.test(n.attrs.href || ''));
  return a ? a.textContent.trim() : null;
});
const header = (root, label) => all(table(root)).find((n) => n.localName === 'th' &&
  all(n).some((b) => b.localName === 'button' && b.childNodes.some((c) => c.nodeType === 3 && String(c.data).trim() === label)));
const headerButton = (root, label) => all(header(root, label)).find((n) => n.localName === 'button');
const withText = (root, re) => all(root).find((n) => n.nodeType === 1 && re.test(n.textContent) &&
  !n.childNodes.some((c) => c.nodeType === 1 && re.test(c.textContent)));
const change = (el, value) => { el.value = value; fire(el, 'change'); };

// ── L1 ──────────────────────────────────────────────────────────────────
test('L1 three seeded tickets render as three visible rows of a table.tbl, no card', async () => {
  boardFetch();
  const root = await mountBoard();
  assert.ok(visible(root, table(root)), 'a table.tbl is visible');
  assert.equal(bodyRows(root).length, 3);
  assert.equal(all(root).filter((n) => n.nodeType === 1 && cls(n).some((c) => c === 'card' || c.startsWith('card--'))).length, 0, 'no card element');
  const heads = all(table(root)).filter((n) => n.localName === 'th').map((n) => n.textContent.replace(/[↑↓]/g, '').trim());
  assert.deepEqual(heads, ['STATUS', 'KEY', 'TITLE', 'ASSIGNEE', 'TURN', 'VERDICT', 'SOURCE', 'AGE']);
  const r3 = bodyRows(root).find((tr) => tr.textContent.includes('ACME-3'));
  assert.match(r3.textContent, /unassigned/);
  assert.match(r3.textContent, /not assessed/);
  const r1 = bodyRows(root).find((tr) => tr.textContent.includes('ACME-1'));
  assert.match(r1.textContent, /agent: builder/);
});

// ── L2 ──────────────────────────────────────────────────────────────────
test('L2 each of the 8 headers sorts ascending, then descending', async () => {
  boardFetch();
  const root = await mountBoard();
  // Default: age, newest first.
  assert.deepEqual(rowKeys(root), ['ACME-2', 'ACME-3', 'ACME-1']);
  const expectAsc = {
    STATUS: ['ACME-2', 'ACME-3', 'ACME-1'],           // done, review, todo
    KEY: ['ACME-1', 'ACME-2', 'ACME-3'],
    TITLE: ['ACME-2', 'ACME-1', 'ACME-3'],            // alpha, beta, gamma
    ASSIGNEE: ['ACME-1', 'ACME-2', 'ACME-3'],         // agent: builder, person: ann, (none last)
    TURN: ['ACME-2', 'ACME-1', 'ACME-3'],             // client, team, team (stable)
    VERDICT: ['ACME-2', 'ACME-1', 'ACME-3'],          // needs_clarification, ready, (none last)
    SOURCE: ['ACME-2', 'ACME-1', 'ACME-3'],           // github, hosted, hosted (stable)
    AGE: ['ACME-1', 'ACME-3', 'ACME-2']               // oldest first
  };
  const expectDesc = {
    STATUS: ['ACME-1', 'ACME-3', 'ACME-2'],
    KEY: ['ACME-3', 'ACME-2', 'ACME-1'],
    TITLE: ['ACME-3', 'ACME-1', 'ACME-2'],
    ASSIGNEE: ['ACME-2', 'ACME-1', 'ACME-3'],         // missing sinks in both directions
    TURN: ['ACME-1', 'ACME-3', 'ACME-2'],
    VERDICT: ['ACME-1', 'ACME-2', 'ACME-3'],
    SOURCE: ['ACME-1', 'ACME-3', 'ACME-2'],
    AGE: ['ACME-2', 'ACME-3', 'ACME-1']
  };
  for (const label of Object.keys(expectAsc)) {
    // A header that is already active (AGE, desc) flips to asc on its first
    // click; any other header starts at asc. Click a different header first so
    // every column starts from "not active".
    const other = label === 'KEY' ? 'TITLE' : 'KEY';
    fire(headerButton(root, other), 'click');
    await flush();
    fire(headerButton(root, label), 'click');
    await flush();
    assert.equal(header(root, label).attrs['aria-sort'], 'ascending', `${label} aria-sort asc`);
    assert.deepEqual(rowKeys(root), expectAsc[label], `${label} ascending`);
    fire(headerButton(root, label), 'click');
    await flush();
    assert.equal(header(root, label).attrs['aria-sort'], 'descending', `${label} aria-sort desc`);
    assert.deepEqual(rowKeys(root), expectDesc[label], `${label} descending`);
  }
});

// ── L3 ──────────────────────────────────────────────────────────────────
test('L3 status filter done leaves only the done row and says 1 of 3 shown', async () => {
  boardFetch();
  const root = await mountBoard();
  assert.ok(visible(root, withText(root, /^3 of 3 shown$/)), 'the count line starts at 3 of 3');
  change(byName(root, 'hb-filter-status'), 'done');
  await flush();
  assert.deepEqual(rowKeys(root), ['ACME-2']);
  assert.ok(visible(root, withText(root, /^1 of 3 shown$/)), '1 of 3 shown');
  change(byName(root, 'hb-filter-status'), 'all');
  await flush();
  assert.equal(bodyRows(root).length, 3, 'all restores every row');
});

// ── L4 ──────────────────────────────────────────────────────────────────
test('L4 turn, source and text filters each hide the rows that do not match', async () => {
  boardFetch();
  const root = await mountBoard();
  change(byName(root, 'hb-filter-turn'), 'client');
  await flush();
  assert.deepEqual(rowKeys(root), ['ACME-2'], 'turn client');
  change(byName(root, 'hb-filter-turn'), 'all');
  change(byName(root, 'hb-filter-source'), 'hosted');
  await flush();
  assert.deepEqual(rowKeys(root).sort(), ['ACME-1', 'ACME-3'], 'source hosted');
  const sourceOpts = all(byName(root, 'hb-filter-source')).filter((n) => n.localName === 'option').map((o) => o.attrs.value);
  assert.deepEqual(sourceOpts, ['all', 'github', 'hosted'], 'the source options come from the loaded rows');
  change(byName(root, 'hb-filter-source'), 'all');
  type(byName(root, 'hb-filter-text'), 'GAMMA');
  await flush();
  assert.deepEqual(rowKeys(root), ['ACME-3'], 'text matches the title, any case');
  type(byName(root, 'hb-filter-text'), 'acme-1');
  await flush();
  assert.deepEqual(rowKeys(root), ['ACME-1'], 'text matches the key');
  type(byName(root, 'hb-filter-text'), 'nothing-matches');
  await flush();
  assert.equal(bodyRows(root).length, 0);
  assert.ok(visible(root, withText(root, /^0 of 3 shown$/)));
});

// ── L5 ──────────────────────────────────────────────────────────────────
test('L5 every row has a visible link to /t/<KEY>?project=acme', async () => {
  boardFetch();
  const root = await mountBoard();
  const rows = bodyRows(root);
  assert.equal(rows.length, 3);
  for (const tr of rows) {
    const key = T.find((t) => tr.textContent.includes(t.key)).key;
    const a = all(tr).find((n) => n.localName === 'a' && n.attrs.href === `/t/${key}?project=acme`);
    assert.ok(visible(root, a), `${key} has a visible drill link`);
  }
});

// ── L6 ──────────────────────────────────────────────────────────────────
test('L6 a skeleton shows before the reads resolve', async () => {
  let release;
  const hold = new Promise((r) => { release = r; });
  boardFetch({ hold });
  const root = await mountBoard();
  const skel = all(root).find((n) => cls(n).includes('skel'));
  assert.ok(visible(root, skel), 'a .skel is visible while the reads are pending');
  assert.equal(table(root), undefined, 'no table yet');
  release();
  await flush();
  assert.equal(all(root).filter((n) => cls(n).includes('skel')).length, 0, 'the skeleton is gone');
  assert.equal(bodyRows(root).length, 3);
});

test('L6 the skeleton stays while the tickets read is pending after the boards read', async () => {
  let release;
  const held = new Promise((r) => { release = r; });
  globalThis.fetch = async (url) => {
    const u = String(url);
    if (u === LIST) await held;
    const body = u.endsWith('/boards') ? { boards: [{ id: BOARD, name: 'Product board' }] } : { tickets: T, nextCursor: null };
    return { ok: true, status: 200, text: async () => JSON.stringify(body) };
  };
  const root = await mountBoard();
  assert.ok(visible(root, all(root).find((n) => cls(n).includes('skel'))), 'a .skel while the tickets read is pending');
  assert.equal(table(root), undefined);
  release();
  await flush();
  assert.equal(bodyRows(root).length, 3);
});

test('L6 with nextCursor: the loaded-tickets line and LOAD MORE; LOAD MORE appends the next page', async () => {
  const more = {
    id: 'id-4', key: 'ACME-4', number: 4, title: 'delta', status: 'todo', waitingOn: 'team', triageVerdict: null,
    source: 'hosted', assignee: null, createdAt: '2026-12-09T10:00:00Z', updatedAt: '2026-12-09T10:00:00Z'
  };
  const calls = boardFetch({ pages: [{ tickets: T, nextCursor: 'id-3' }, { after: 'id-3', tickets: [more], nextCursor: null }] });
  const root = await mountBoard();
  assert.ok(visible(root, withText(root, /sorted and filtered over the 3 loaded tickets/)), 'the loaded-tickets line');
  const btn = buttonIn(root, 'LOAD MORE');
  assert.ok(visible(root, btn), 'LOAD MORE is visible');
  fire(btn, 'click');
  await flush();
  assert.ok(calls.some((c) => c.url === `${LIST}?cursor=id-3`), 'LOAD MORE reads ?cursor=');
  assert.equal(bodyRows(root).length, 4, 'the page is appended');
  assert.equal(buttonIn(root, 'LOAD MORE'), undefined, 'no LOAD MORE after the last page');
  assert.equal(withText(root, /loaded tickets/), undefined, 'no loaded-tickets line after the last page');
  assert.ok(visible(root, withText(root, /^4 of 4 shown$/)));
});

test('L6 with no nextCursor there is no loaded-tickets line and no LOAD MORE', async () => {
  boardFetch();
  const root = await mountBoard();
  assert.equal(buttonIn(root, 'LOAD MORE'), undefined);
  assert.equal(withText(root, /loaded tickets/), undefined);
});

test('L6 a project with no board shows the empty state with the token issue command', async () => {
  const calls = boardFetch({ boards: [] });
  const root = await mountBoard();
  assert.ok(visible(root, withText(root, /no product board for acme/)));
  assert.ok(visible(root, withText(root, /bin\/jobs-client\.sh hosted-board-token issue acme <KEY_PREFIX>/)));
  assert.equal(calls.filter((c) => c.url.includes('/tickets')).length, 0, 'no tickets read without a board');
});

test('L6 a failed read shows the error with RETRY, and RETRY reads again', async () => {
  let fail = true;
  const calls = [];
  globalThis.fetch = async (url) => {
    calls.push(String(url));
    if (fail) return { ok: false, status: 503, text: async () => JSON.stringify({ error: 'hosted board not configured: HOSTED_BOARD_OPERATOR_TOKEN' }) };
    const u = String(url);
    const body = u.endsWith('/boards') ? { boards: [{ id: BOARD }] } : { tickets: T, nextCursor: null };
    return { ok: true, status: 200, text: async () => JSON.stringify(body) };
  };
  const root = await mountBoard();
  assert.ok(visible(root, withText(root, /could not load/)), 'the error box is visible');
  fail = false;
  fire(buttonIn(root, 'RETRY'), 'click');
  await flush();
  assert.equal(bodyRows(root).length, 3, 'RETRY loads the board');
});

// ── L7 ──────────────────────────────────────────────────────────────────
test('L7 resolveRoute(/board/acme) returns BoardScreen and KANBAN lights for it', () => {
  const r = resolveRoute('/board/acme');
  assert.equal(r.Component, BoardScreen);
  assert.deepEqual(r.params, { project: 'acme' });
  const kanban = NAV.find((n) => n.to === '/kanban');
  assert.ok(kanban.match('/board/acme'), 'KANBAN is the active menu item on /board/<p>');
});
