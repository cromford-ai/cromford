// BH-8919 (BH-7913 wave 2): the create modal of /board/<project>.
// The real BoardScreen is mounted into the fake DOM, NEW TICKET opens the
// modal (ui/Modal.js), and globalThis.fetch answers the same-origin proxy
// paths. No vendor call. A native dialog throws (fake-dom).
//
//   B1  fill the 6 fields, click confirm twice -> exactly 1 POST to
//       /api/hosted-board/acme/boards/product-board/tickets, one
//       Idempotency-Key of >= 8 chars, body {title, description, type,
//       priority, parentId, dependsOn} with ids, not keys
//   B2  a 400 {error:"title"} keeps the dialog visible and shows role=alert
//       "title is not valid" under the title field
//   B3  a blank title keeps confirm disabled
//   B4  a network error and a retry send the same key; after a 201 the dialog
//       closes, the list reloads, and the next open has a new key
//   B5  Escape closes the dialog with no POST
//   B6  grep ratchet: no confirm/alert/prompt call in the new console files
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, readdirSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';
import { h, render as mount } from 'preact';
import { flush } from './helpers/settle.js';
import {
  installDom, all, fire, buttonIn, byName, type, dialogOf, confirmOf, isDisabled
} from './helpers/fake-dom.bh-5750.js';

installDom();
const { BoardScreen } = await import('../src/screens/Board.js');

const HERE = dirname(fileURLToPath(import.meta.url));
const UI = join(HERE, '..');
const P = 'acme';
const BOARD = 'product-board';
const LIST = `/api/hosted-board/${P}/boards/${BOARD}/tickets`;

const T = [
  { id: 'id-1', key: 'ACME-1', number: 1, title: 'beta report', status: 'todo', waitingOn: 'team', triageVerdict: null,
    source: 'hosted', assignee: null, createdAt: '2026-12-10T10:00:00Z', updatedAt: '2026-12-10T10:00:00Z' },
  { id: 'id-2', key: 'ACME-2', number: 2, title: 'alpha export', status: 'done', waitingOn: 'client', triageVerdict: null,
    source: 'hosted', assignee: null, createdAt: '2026-12-12T10:00:00Z', updatedAt: '2026-12-12T10:00:00Z' },
  { id: 'id-3', key: 'ACME-3', number: 3, title: 'gamma login', status: 'review', waitingOn: 'team', triageVerdict: null,
    source: 'hosted', assignee: null, createdAt: '2026-12-11T10:00:00Z', updatedAt: '2026-12-11T10:00:00Z' }
];

// fetch by path. `post(n, body, headers)` answers the n-th create POST:
// [status, body], a promise of that, or 'network' (fetch rejects).
function boardFetch({ post = () => [201, { id: 'id-new', key: 'ACME-4' }] } = {}) {
  const calls = [];
  let posts = 0;
  const rows = [...T];
  globalThis.fetch = async (url, init = {}) => {
    const u = String(url);
    const method = init.method || 'GET';
    const headers = init.headers || {};
    const body = init.body ? JSON.parse(init.body) : undefined;
    calls.push({ url: u, method, body, key: headers['Idempotency-Key'] });
    let status = 200;
    let payload = { error: 'not found' };
    if (u === `/api/hosted-board/${P}/boards` && method === 'GET') {
      payload = { boards: [{ id: BOARD, name: 'Product board', keyPrefix: 'ACME' }] };
    } else if (u === LIST && method === 'GET') payload = { tickets: rows, nextCursor: null };
    else if (u === LIST && method === 'POST') {
      posts += 1;
      const ans = await post(posts, body, headers);
      if (ans === 'network') throw new TypeError('fetch failed');
      [status, payload] = ans;
      if (status === 201) rows.push({ ...T[0], id: payload.id, key: payload.key, number: 4, title: body.title });
    } else status = 404;
    return { ok: status >= 200 && status < 300, status, text: async () => JSON.stringify(payload) };
  };
  return calls;
}
const postsOf = (calls) => calls.filter((c) => c.method === 'POST');

const mounted = new Set();
test.afterEach(() => { for (const root of mounted) mount(null, root); mounted.clear(); });
async function mountBoard() {
  const doc = installDom();
  const root = doc.createElement('div');
  doc.appendChild(root);
  mount(h(BoardScreen, { project: P }), root);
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
const change = (el, value) => { el.value = value; fire(el, 'change'); };
const check = (el) => { el.checked = true; fire(el, 'change'); };
const alerts = (root) => all(root).filter((n) => n.attrs && n.attrs.role === 'alert' && visible(root, n));

async function openModal(root) {
  const btn = buttonIn(root, 'NEW TICKET');
  assert.ok(btn && visible(root, btn), 'a visible NEW TICKET button');
  fire(btn, 'click');
  await flush();
  const d = dialogOf(root);
  assert.ok(d && visible(root, d), 'the create dialog is visible');
  return d;
}
function fillAll(d) {
  type(byName(d, 'hb-new-title'), 'delta import');
  type(byName(d, 'hb-new-description'), 'import the delta feed');
  type(byName(d, 'hb-new-type'), 'bug');
  type(byName(d, 'hb-new-priority'), 'high');
  change(byName(d, 'hb-new-parent'), 'id-1');
  check(all(d).find((n) => n.attrs && n.attrs.name === 'hb-new-depends' && n.attrs.value === 'id-2'));
  check(all(d).find((n) => n.attrs && n.attrs.name === 'hb-new-depends' && n.attrs.value === 'id-3'));
}

// ── B1 ──────────────────────────────────────────────────────────────────
test('B1 the 6 fields and a double click send exactly 1 keyed POST with ids', async () => {
  let release;
  const gate = new Promise((r) => { release = r; });
  const calls = boardFetch({ post: async () => { await gate; return [201, { id: 'id-new', key: 'ACME-4' }]; } });
  const root = await mountBoard();
  const d = await openModal(root);
  // The parent and dependsOn options show keys.
  assert.ok(all(byName(d, 'hb-new-parent')).some((o) => o.localName === 'option' && /ACME-1/.test(o.textContent)));
  fillAll(d);
  await flush();
  const ok = confirmOf(d);
  assert.equal(isDisabled(ok), false, 'confirm is enabled once the title is set');
  fire(ok, 'click');
  fire(ok, 'click');
  await flush();
  fire(confirmOf(dialogOf(root)), 'click');
  release();
  await flush();
  const posts = postsOf(calls);
  assert.equal(posts.length, 1, 'one POST');
  assert.equal(posts[0].url, LIST);
  assert.ok(typeof posts[0].key === 'string' && posts[0].key.length >= 8, 'an Idempotency-Key of 8+ chars');
  assert.match(posts[0].key, /^[A-Za-z0-9._:-]{8,128}$/);
  assert.deepEqual(posts[0].body, {
    title: 'delta import', description: 'import the delta feed', type: 'bug', priority: 'high',
    parentId: 'id-1', dependsOn: ['id-2', 'id-3']
  });
});

// ── B2 ──────────────────────────────────────────────────────────────────
test('B2 a 400 {error:"title"} keeps the dialog and shows the field error under title', async () => {
  boardFetch({ post: () => [400, { error: 'title' }] });
  const root = await mountBoard();
  const d = await openModal(root);
  type(byName(d, 'hb-new-title'), 'x');
  await flush();
  fire(confirmOf(d), 'click');
  await flush();
  const d2 = dialogOf(root);
  assert.ok(d2 && visible(root, d2), 'the dialog stays open');
  const a = alerts(d2).find((n) => n.textContent.trim() === 'title is not valid');
  assert.ok(a, 'a visible role=alert "title is not valid"');
  // It sits in the title field's block.
  const fieldBlock = a.parentNode;
  const inputs = all(fieldBlock).filter((n) => ['input', 'textarea', 'select'].includes(n.localName));
  assert.deepEqual(inputs, [byName(d2, 'hb-new-title')], 'the alert is in the title field block, not the form');
});

test('B2b a 400 on a field the form does not show is a form-level alert', async () => {
  boardFetch({ post: () => [400, { error: 'labels' }] });
  const root = await mountBoard();
  const d = await openModal(root);
  type(byName(d, 'hb-new-title'), 'x');
  await flush();
  fire(confirmOf(d), 'click');
  await flush();
  const d2 = dialogOf(root);
  assert.ok(alerts(d2).some((n) => /labels is not valid/.test(n.textContent)), 'a form alert names labels');
});

// ── B3 ──────────────────────────────────────────────────────────────────
test('B3 a blank title keeps confirm disabled and sends nothing', async () => {
  const calls = boardFetch();
  const root = await mountBoard();
  const d = await openModal(root);
  assert.equal(isDisabled(confirmOf(d)), true, 'disabled when opened');
  type(byName(d, 'hb-new-description'), 'only a description');
  type(byName(d, 'hb-new-title'), '   ');
  await flush();
  assert.equal(isDisabled(confirmOf(dialogOf(root))), true, 'disabled with a blank title');
  fire(confirmOf(dialogOf(root)), 'click');
  await flush();
  assert.equal(postsOf(calls).length, 0);
});

// ── B4 ──────────────────────────────────────────────────────────────────
test('B4 a retry after a network error sends the same key; after 201 the next open has a new key', async () => {
  const calls = boardFetch({ post: (n) => (n === 1 ? 'network' : [201, { id: 'id-new', key: 'ACME-4' }]) });
  const root = await mountBoard();
  let d = await openModal(root);
  type(byName(d, 'hb-new-title'), 'delta import');
  await flush();
  fire(confirmOf(d), 'click');
  await flush();
  d = dialogOf(root);
  assert.ok(d && visible(root, d), 'the dialog stays open after a network error');
  assert.ok(alerts(d).length >= 1, 'a form alert shows the failure');
  fire(confirmOf(d), 'click');
  await flush();
  const posts = postsOf(calls);
  assert.equal(posts.length, 2);
  assert.equal(posts[1].key, posts[0].key, 'the retry reuses the key');
  assert.equal(dialogOf(root), undefined, 'the dialog closed after the 201');
  // The list reloaded and shows the new row.
  const gets = calls.filter((c) => c.method === 'GET' && c.url === LIST);
  assert.equal(gets.length, 2, 'the list is read again after the create');
  assert.ok(all(root).some((n) => n.localName === 'a' && n.textContent.trim() === 'ACME-4'), 'the new ticket is listed');
  // The next open makes a new key.
  d = await openModal(root);
  type(byName(d, 'hb-new-title'), 'epsilon');
  await flush();
  fire(confirmOf(d), 'click');
  await flush();
  const p3 = postsOf(calls)[2];
  assert.ok(p3 && p3.key && p3.key !== posts[0].key, 'a new key on the next open');
});

// ── B5 ──────────────────────────────────────────────────────────────────
test('B5 Escape closes the dialog with no POST', async () => {
  const calls = boardFetch();
  const root = await mountBoard();
  const d = await openModal(root);
  type(byName(d, 'hb-new-title'), 'delta import');
  await flush();
  const onKey = globalThis.document.listeners.keydown;
  assert.ok(onKey, 'the dialog listens for keys');
  onKey({ key: 'Escape', preventDefault() {} });
  await flush();
  assert.equal(dialogOf(root), undefined, 'the dialog is closed');
  assert.equal(postsOf(calls).length, 0);
});

// ── B6 ──────────────────────────────────────────────────────────────────
test('B6 no native dialog call in the new console files', () => {
  const files = [
    'src/screens/Board.js',
    ...readdirSync(join(UI, 'src/screens/board')).filter((f) => f.endsWith('.js')).map((f) => `src/screens/board/${f}`),
    'src/lib/hosted-board.js',
    'functions/api/hosted-board/[[path]].js'
  ];
  assert.ok(files.includes('src/screens/board/create-modal.js'), 'the create modal file is scanned');
  for (const f of files) {
    const src = readFileSync(join(UI, f), 'utf8');
    assert.doesNotMatch(src, /\b(window\.)?(confirm|alert|prompt)\s*\(/, `${f} calls a native dialog`);
  }
});
