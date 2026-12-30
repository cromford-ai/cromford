// BH-8922 T8: a mirrored project in the console. The real App and the real
// screens are mounted into the fake DOM; globalThis.fetch plays the same-origin
// API of one project per test, and any other host throws. No vendor call.
//
//   U1 isHostedProject for mirror on, adopted, off and absent, per adapter
//   U2 KANBAN menu item -> BOARDS -> OPEN BOARD -> a key -> the ticket actions
//   U3 a recorded write shows as waiting, the status does not change, and
//      REFRESH shows a failed write with its reason
//   U4 the source badge and its link; no link for a URL that is not https;
//      SOURCE sorts
//   U5 adopt: the in-app modal, Escape, one POST, the reason of a 409, what is
//      left to set; never for a member
//   U6 the banner says only what is true in each mirror state, and NEW TICKET
//      shows only when the board owns the tickets
//   U7 a mirrored ticket shows no build note (BH-8921), and an ASSIGN there
//      shows the reason of the 409
import test from 'node:test';
import assert from 'node:assert/strict';
import { h, render as mount } from 'preact';
import { flush } from './helpers/settle.js';
import {
  installDom, all, fire, buttonIn, buttonsIn, byName, byTestId, dialogOf, confirmOf, type
} from './helpers/fake-dom.bh-5750.js';

const setUrl = (to) => {
  const u = new URL(to, 'https://console.test');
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
const { BoardScreen } = await import('../src/screens/Board.js');
const { TicketActions } = await import('../src/screens/board/ticket-actions.js');
const { isHostedProject } = await import('../src/lib/hosted-board.js');

const mounted = new Set();
test.afterEach(() => { for (const r of mounted) mount(null, r); mounted.clear(); });

const ago = (min) => new Date(Date.now() - min * 60000).toISOString(); // determinism: ok only the "5m ago" label reads it
const MIRROR = { source: 'jira', state: 'on', lastOkAt: ago(5), error: null };
const ticket = (n, over = {}) => ({
  id: `id-${n}`, key: `CROM-${n}`, number: n, title: `title ${n}`, status: 'todo', waitingOn: 'team', triageVerdict: null,
  source: 'jira', externalUrl: `https://acme.example/browse/CROM-${n}`, assignee: null,
  createdAt: `2026-12-1${n}T10:00:00Z`, comments: [], externalStatus: 'QA Check', writes: [], ...over
});

// One project behind the API. `me`: null is the operator, else the member.
// adopt(srv) -> [status, body].
function serve(project, { mirror = MIRROR, tickets = [ticket(1), ticket(2)], me = null, adopt, onWrite } = {}) {
  const srv = { mirror, tickets, calls: [] };
  const HB = `/api/hosted-board/${project}`;
  const answer = (u, method, body) => {
    if (u === '/api/dash/fleet') return [200, { projects: [project] }];
    if (u === '/api/dash/projects') return [200, { projects: [{ project, repo: 'acme/app', board_api_prefix: null }] }];
    if (u === '/api/coord/connections') return [200, { connections: [{ project, adapter: 'jira', mirror: srv.mirror ? srv.mirror.state : 'off' }] }];
    if (u === `${HB}/me`) return [200, me ? { role: me, member: { id: 'm-1', displayName: 'Vi' } } : { role: 'operator', member: null }];
    if (u === `${HB}/boards`) return [200, { boards: [{ id: 'b1', name: 'Board', keyPrefix: 'CROM', ...(srv.mirror ? { mirror: srv.mirror } : {}) }] }];
    if (u === `${HB}/boards/b1/tickets`) return [200, { tickets: srv.tickets, nextCursor: null }];
    if (u === `${HB}/adopt` && method === 'POST') return adopt(srv);
    const m = u.match(new RegExp(`^${HB}/tickets/([^/]+)(?:/(\\w+))?$`));
    const t = m && srv.tickets.find((x) => x.key === m[1] || x.id === m[1]);
    if (t && method === 'GET') return [200, t];
    if (t && method === 'POST') return onWrite(t, m[2], body);
    return [200, {}];
  };
  globalThis.fetch = async (input, init = {}) => {
    const u = String(input);
    if (!u.startsWith('/')) throw new Error(`unexpected host in test: ${u}`);
    const method = init.method || 'GET';
    const body = init.body ? JSON.parse(init.body) : undefined;
    srv.calls.push({ url: u, method, body, key: (init.headers || {})['Idempotency-Key'] });
    const [status, payload] = answer(u, method, body);
    return { ok: status >= 200 && status < 300, status, text: async () => JSON.stringify(payload) };
  };
  srv.posts = () => srv.calls.filter((c) => c.method === 'POST');
  return srv;
}

async function open(Component, props, url = '/') {
  const doc = installDom();
  setUrl(url);
  const root = doc.createElement('div');
  doc.appendChild(root);
  mount(h(Component, props), root);
  mounted.add(root);
  await flush();
  return root;
}
// A node is only ever tested for truth: assert.equal on one prints its whole tree.
function visible(root, n) {
  if (!n) return false;
  for (let p = n; p; p = p.parentNode) {
    if (p.attrs && ('hidden' in p.attrs || p.attrs['aria-hidden'] === 'true')) return false;
    if (p.style && p.style.display === 'none') return false;
    if (p === root) return true;
  }
  return false;
}
const text = (n) => n.textContent.replace(/\s+/g, ' ').trim();
const link = (root, label) => all(root).find((n) => n.localName === 'a' && text(n) === label && visible(root, n));
const seen = (root, id) => byTestId(root, id).find((n) => visible(root, n));
const click = async (n) => { fire(n, 'click'); await flush(); };
const keysOf = (root) => all(root).filter((n) => n.localName === 'a' && /^\/t\//.test(n.attrs.href || '')).map(text);

test('U1 a mirrored or adopted project is a hosted one, whatever its adapter', () => {
  const row = { project: 'u1', board_api_prefix: null };
  for (const adapter of ['jira', 'linear', 'github-issues']) {
    for (const [mirror, want] of [['on', true], ['adopted', true], ['off', false], [undefined, false], ['ON', false]]) {
      assert.equal(isHostedProject(row, { project: 'u1', adapter, mirror }), want, `${adapter}, mirror ${mirror}`);
    }
  }
  assert.equal(isHostedProject(null, { adapter: 'jira', mirror: 'on' }), false, 'no registry row');
  assert.equal(isHostedProject(row, null), false, 'no connection row');
  assert.equal(isHostedProject({ board_api_prefix: '/api/hosted-board/u1' }, { adapter: 'board', mirror: 'off' }), true, 'a hosted board stays one');
});

test('U2 from the KANBAN menu item to the actions of a mirrored ticket', async () => {
  serve('u2');
  const root = await open(BoardEntry, { App }, '/alerts');
  await click(all(root).find((n) => n.localName === 'a' && n.attrs.href === '/kanban' && visible(root, n)));
  await click(buttonIn(root, 'BOARDS'));
  await click(link(root, 'OPEN BOARD'));
  assert.equal(window.location.pathname, '/board/u2');
  assert.match(text(seen(root, 'hb-mirror')), /Mirrored from jira/);
  await click(link(root, 'CROM-1'));
  assert.equal(window.location.pathname, '/t/CROM-1');
  await flush();
  assert.ok(seen(root, 'hb-move-block'), 'the ticket actions are visible');
  assert.match(text(seen(root, 'hb-external-status')), /QA Check/, 'the raw tracker status shows');
});

test('U3 a recorded write is waiting, the status stays, and REFRESH shows a failure', async () => {
  const srv = serve('u3', {
    onWrite: (t, path) => {
      const verb = path === 'comments' ? 'comment' : path; // the worker stores the verb, not the path
      const write = { id: `w-${verb}`, verb, status: 'pending', error: null, createdAt: '2026-12-28T01:00:00Z' };
      t.writes = [write, ...t.writes];
      return [202, { ...t, write }];
    }
  });
  const root = await open(TicketActions, { project: 'u3', ticket: 'CROM-1' });
  assert.ok(!seen(root, 'hb-writes'), 'nothing to say with no write');
  assert.ok(!buttonIn(root, 'REFRESH'));

  const sel = byName(root, 'hb-move');
  sel.value = 'review'; fire(sel, 'change');
  await flush();
  await click(buttonIn(root, 'MOVE'));
  assert.deepEqual(srv.posts().map((c) => c.body), [{ toStatus: 'review' }]);
  assert.match(text(seen(root, 'hb-writes')), /move waiting to be sent to jira/);
  assert.match(text(seen(root, 'hb-status')), /status: todo/, 'the row does not change until the re-read');

  type(byName(root, 'hb-comment'), 'hello');
  await flush();
  await click(buttonIn(root, 'SEND'));
  assert.match(text(seen(root, 'hb-writes')), /comment waiting to be sent to jira/);
  assert.match(text(seen(root, 'hb-thread')), /no comments yet/, 'a waiting comment is not in the thread');

  const reads = srv.calls.length;
  await flush();
  assert.equal(srv.calls.length, reads, 'the panel does not poll');
  srv.tickets[0].writes = [
    { id: 'w-comment', verb: 'comment', status: 'done', error: null, createdAt: '2026-12-28T01:00:01Z' },
    { id: 'w-move', verb: 'move', status: 'failed', error: 'no such transition', createdAt: '2026-12-28T01:00:00Z' }
  ];
  await click(buttonIn(root, 'REFRESH'));
  assert.equal(text(seen(root, 'hb-writes').childNodes[0]), 'move failed: no such transition');
  assert.doesNotMatch(text(seen(root, 'hb-writes')), /comment/, 'a finished write is not listed');
  assert.match(text(seen(root, 'hb-status')), /status: todo/);
});

test('U3 each open state has its own text; a newer move ends an old failure, a newer comment does not', async () => {
  const w = (id, verb, status, error = null) => ({ id, verb, status, error, createdAt: '2026-12-28T01:00:00Z' });
  serve('u3b', { tickets: [ticket(1, { writes: [
    w('5', 'turn', 'sent'), w('4', 'move', 'sending'), w('3', 'comment', 'done'), w('2', 'move', 'failed', 'old move'), w('1', 'comment', 'failed', null)
  ] })] });
  const root = await open(TicketActions, { project: 'u3b', ticket: 'CROM-1' });
  const lines = all(seen(root, 'hb-writes')).filter((n) => n.localName === 'li').map(text);
  assert.deepEqual(lines, [
    'turn sent to jira, not read back yet',
    'move is being sent to jira',
    'comment failed: no reason was given'
  ]);
});

test('U4 the source badge links to the tracker, only over https, and SOURCE sorts', async () => {
  serve('u4', { tickets: [
    ticket(1), ticket(2, { externalUrl: 'javascript:alert(1)' }),
    ticket(3, { source: 'hosted', externalUrl: 'https://acme.example/browse/CROM-3' }), ticket(4, { externalUrl: null })
  ] });
  const root = await open(BoardScreen, { project: 'u4' });
  const rowOf = (key) => all(root).find((n) => n.localName === 'tr' && keysOf(n).includes(key));
  const out = link(rowOf('CROM-1'), 'open in jira') || all(rowOf('CROM-1')).find((n) => text(n) === 'open in jira' && n.localName === 'a');
  assert.ok(visible(root, out));
  assert.equal(out.attrs.href, 'https://acme.example/browse/CROM-1');
  assert.equal(out.attrs.rel, 'noopener noreferrer');
  for (const key of ['CROM-2', 'CROM-3', 'CROM-4']) {
    assert.equal(all(rowOf(key)).filter((n) => n.localName === 'a').length, 1, `${key}: only the key is a link`);
  }
  assert.ok(all(rowOf('CROM-2')).some((n) => n.localName === 'span' && text(n) === 'jira'), 'the badge stays with no link');
  const sort = () => click(buttonsIn(root).find((b) => /^SOURCE/.test(text(b))));
  await sort();
  assert.equal(keysOf(root)[0], 'CROM-3', 'hosted before jira');
  await sort();
  assert.equal(keysOf(root).at(-1), 'CROM-3');
});

const REMAINING = [
  { where: 'settings', row: 'tracker_adapter.u5', value: 'board' },
  { where: 'project registry', row: 'board_api_prefix', value: '/api/hosted-board/u5' }
];

test('U5 adopt asks in the app, Escape sends nothing, a refusal shows its reason, a success lists what is left', async () => {
  let refuse = true;
  const srv = serve('u5', { adopt: (s) => {
    if (refuse) return [409, { error: 'mid_tick', reason: 'A tick is copying u5 now.' }];
    s.mirror = { ...s.mirror, state: 'adopted' };
    s.tickets = s.tickets.map((t) => ({ ...t, source: 'hosted' }));
    return [200, { adopted: true, tickets: 2, remaining: REMAINING }];
  } });
  const root = await open(BoardScreen, { project: 'u5' });
  await click(buttonIn(root, 'ADOPT'));
  assert.match(text(dialogOf(root)), /one way/i);
  assert.match(text(dialogOf(root)), /jira is not changed/);
  fire(document, 'keydown', { key: 'Escape' });
  await flush();
  assert.ok(!dialogOf(root));
  assert.equal(srv.posts().length, 0, 'Escape sends nothing');

  await click(buttonIn(root, 'ADOPT'));
  await click(confirmOf(dialogOf(root)));
  const alert = all(dialogOf(root)).find((n) => n.attrs && n.attrs.role === 'alert');
  assert.equal(text(alert), 'A tick is copying u5 now.');
  assert.equal(srv.posts().length, 1);

  refuse = false;
  fire(confirmOf(dialogOf(root)), 'click');
  fire(confirmOf(dialogOf(root)), 'click');
  await flush();
  assert.equal(srv.posts().length, 2, 'a double click is one POST');
  assert.equal(srv.posts()[1].url, '/api/hosted-board/u5/adopt');
  assert.match(srv.posts()[1].key, /^[A-Za-z0-9._:-]{8,128}$/);
  const done = text(dialogOf(root));
  assert.match(done, /The board owns 2 tickets now/);
  for (const r of REMAINING) assert.ok(done.includes(r.row) && done.includes(r.value), r.row);
  assert.equal(all(dialogOf(root)).some((n) => n.attrs && n.attrs.role === 'alert'), false, 'the old refusal is gone');

  await click(confirmOf(dialogOf(root)));
  assert.ok(!dialogOf(root));
  assert.equal(srv.posts().length, 2, 'the last button only closes');
  assert.match(text(seen(root, 'hb-mirror')), /Adopted from jira/);
  assert.ok(buttonIn(root, 'NEW TICKET'), 'the board takes new tickets now');
  assert.ok(!link(root, 'open in jira'), 'the list was read again');
});

test('U5 an adopted project shows what is left again, and says so when nothing is', async () => {
  let remaining = REMAINING;
  serve('u5b', { mirror: { ...MIRROR, state: 'adopted' }, adopt: () => [200, { adopted: true, already: true, remaining }] });
  const root = await open(BoardScreen, { project: 'u5b' });
  assert.ok(!buttonIn(root, 'ADOPT'));
  await click(buttonIn(root, 'WHAT IS LEFT TO SET'));
  assert.match(text(dialogOf(root)), /tracker_adapter\.u5 → board/);
  await click(confirmOf(dialogOf(root)));
  remaining = [];
  await click(buttonIn(root, 'WHAT IS LEFT TO SET'));
  assert.match(text(dialogOf(root)), /Every connection setting is set/);
});

test('U5 a member sees the mirror and no adopt, in each state', async () => {
  for (const state of ['on', 'off', 'adopted']) {
    const srv = serve('u5m', { me: 'owner', mirror: { ...MIRROR, state } });
    const root = await open(BoardEntry, { App }, '/board/u5m');
    assert.equal(byTestId(root, 'member-shell').length, 1);
    assert.ok(seen(root, 'hb-mirror'), state);
    assert.ok(!buttonIn(root, 'ADOPT'), state);
    assert.ok(!buttonIn(root, 'WHAT IS LEFT TO SET'), state);
    assert.equal(srv.posts().length, 0);
  }
});

test('U6 the banner of each mirror state, and NEW TICKET', async () => {
  const cases = [
    [MIRROR, /^Mirrored from jira · last copy 5m ago$/, false],
    [{ ...MIRROR, lastOkAt: ago(0) }, /last copy just now$/, false],
    [{ ...MIRROR, lastOkAt: null }, /Mirrored from jira · The first copy is not finished yet\./, false],
    [{ ...MIRROR, error: 'jira answered 401' }, /last copy 5m ago · The last try failed: jira answered 401/, false],
    [{ ...MIRROR, state: 'off' }, /^The mirror from jira is off · last copy 5m ago/, false],
    [{ ...MIRROR, state: 'adopted', error: 'old error' }, /^Adopted from jira · The board owns the tickets\.(?!.*old error)/, true],
    [null, null, true]
  ];
  for (const [mirror, want, create] of cases) {
    serve('u6', { mirror });
    const root = await open(BoardScreen, { project: 'u6' });
    const label = JSON.stringify(mirror);
    if (want) assert.match(text(seen(root, 'hb-mirror').childNodes[0]), want, label);
    else assert.ok(!seen(root, 'hb-mirror'), label);
    assert.equal(Boolean(buttonIn(root, 'NEW TICKET')), create, label);
  }
});

test('U7 a mirrored ticket shows no build note, and an ASSIGN there shows the reason', async () => {
  const reason = 'CROM-1 is mirrored from jira. Assign it in jira.';
  const builder = { kind: 'agent', id: 'builder', role: 'builder', name: 'Builder' };
  const byLane = [{ id: 'c1', body: 'x', author: { userId: 'system', name: 'System Harness' }, createdAt: '2026-12-20T00:00:00Z', isInternal: false }];
  const srv = serve('u7', {
    tickets: [
      ticket(1), ticket(2, { assignee: builder, comments: byLane }),
      // The near misses: the same two tickets when the board owns them.
      ticket(3, { source: 'hosted', assignTrigger: true }),
      ticket(4, { source: 'hosted', assignTrigger: true, assignee: builder, comments: byLane })
    ],
    onWrite: () => [409, { error: 'mirrored', reason }]
  });
  const notes = async (key) => {
    const root = await open(TicketActions, { project: 'u7', ticket: key });
    assert.ok(seen(root, 'hb-assign-block'), `${key}: the page is on screen`);
    return [root, ['hb-assign-note', 'hb-comment-note'].filter((id) => seen(root, id))];
  };
  assert.deepEqual((await notes('CROM-2'))[1], []);
  assert.deepEqual((await notes('CROM-3'))[1], ['hb-assign-note']);
  assert.deepEqual((await notes('CROM-4'))[1], ['hb-comment-note']);
  const [root, none] = await notes('CROM-1');
  assert.deepEqual(none, []);

  type(byName(root, 'hb-assign-id'), 'ann');
  await flush();
  await click(buttonIn(root, 'ASSIGN'));
  assert.deepEqual(srv.posts().map((c) => [c.url, c.body]), [['/api/hosted-board/u7/tickets/id-1/assign', { kind: 'person', id: 'ann' }]]);
  const alert = all(seen(root, 'hb-assign-block')).find((n) => n.attrs && n.attrs.role === 'alert');
  assert.ok(visible(root, alert));
  assert.equal(text(alert), reason);
  assert.match(text(seen(root, 'hb-assignee')), /^unassigned$/, 'a refused assign changes nothing');
  assert.ok(!seen(root, 'hb-writes'), 'a refused assign is not a waiting write');
});
