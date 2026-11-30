// BH-9958 (BH-9924.10): the FLOW section of /p/<project>
// (console-ui/src/screens/FlowPanel.js).
//
// The real panel is mounted into the shared fake DOM (tests/helpers/
// fake-dom.bh-5750.js). Its two reads go through the real src/lib/flow-api.js
// against a routed fetch stub (no network). The answers have the shapes of the
// jobs worker's GET /api/flow-agent/panel and /actions
// (worker/jobs/src/routes/flow-agent-panel.js).
//   F1 a skeleton before the answer, then every row, visible (not hidden)
//   F2 OUTCOME prints the recorded word: would stays would; no cell says unblocked
//   F3 WAITING SINCE sorts, aria-sort flips, the rows move; all 6 headers sort
//   F4 the TICKET button: aria-expanded, 1 actions read, tr.tbl-expand with evidence + log
//   F5 a 500: ErrorBox with RETRY, no table; the same for the opened row
//   F6 /p/project-3 mounted from app.js ROUTES shows the panel (the entry-point test)
//   F7 0 rows: "no waiting tickets"; the table sits in .tablewrap (overflow-x:auto)
// determinism: ok every timestamp in this file is a literal; no assert reads the wall clock.

import test, { afterEach } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { h, render as mount } from 'preact';
import { flush } from './helpers/settle.js';

globalThis.window = globalThis.window || {
  location: { pathname: '/p/project-3', search: '' },
  dispatchEvent() {}, addEventListener() {}, removeEventListener() {},
  history: { pushState() {}, replaceState() {} }, scrollTo() {},
  localStorage: { getItem() { return null; }, setItem() {}, removeItem() {} },
  matchMedia() { return { matches: false, addEventListener() {}, removeEventListener() {} }; }
};

const { installDom, routedFetch, all, fire, byTestId } = await import('./helpers/fake-dom.bh-5750.js');
const { default: FlowPanel } = await import('../src/screens/FlowPanel.js');
const { ROUTES, FleetContext } = await import('../src/app.js');
const { matchRoute } = await import('../src/router.js');

const P = 'project-3';
const PANEL_URL = `/api/coord/flow-agent/panel?project=${P}`;
const row = (key, code, since, action, outcome, saved, evidence) => ({
  project: P, ticket_key: key, cause_code: code, since, episode: `ep-${key}`, evidence,
  seen_at: '2026-11-28T03:00:00Z', last_action: action, last_outcome: outcome,
  last_at: outcome ? '2026-11-28T02:00:00Z' : null, last_code: outcome ? code : null, saved_min_est: saved
});
const ROWS = [
  row('TK-30', 'ready_not_queued', '2026-11-27T01:00:00Z', 'enqueue', 'would', null, 'state:ready,queue:none'),
  row('TK-10', 'pr_red_same_test_as_main', '2026-11-27T03:00:00Z', 'comment', 'failed', null, 'pr:#9'),
  row('TK-20', 'pr_conflict', '2026-11-27T02:00:00Z', 'fix-round', 'done', 45, 'pr:#812 dirty,head:abc123def456,unread:board+gh'),
  row('TK-40', 'unknown', '2026-11-26T09:00:00Z', null, null, null, null),
  row('TK-50', 'ready_not_queued', '2026-11-27T04:00:00Z', 'enqueue', 'done', 120, 'state:ready')
];
const panel = (o = {}) => ({ project: P, rows: ROWS.map((r) => ({ ...r })), limit: 200, truncated: false, as_of: '2026-11-28T03:00:00Z', ...o });
const ACTIONS = {
  project: P, ticket: 'TK-20', limit: 50,
  rows: [
    { id: 7, code: 'pr_conflict', action: 'fix-round', outcome: 'done', before_state: 'dirty', after_state: 'round:3', detail: 'merge conflict in a.sh', created_at: '2026-11-28T02:20:00Z', updated_at: '2026-11-28T02:20:01Z' },
    { id: 5, code: 'pr_conflict', action: 'fix-round', outcome: 'would', before_state: 'dirty', after_state: null, detail: 'log mode', created_at: '2026-11-27T22:00:00Z', updated_at: '2026-11-27T22:00:00Z' }
  ]
};
const route = ({ list = () => [200, panel()], actions = () => [200, ACTIONS] } = {}) => (u) => {
  if (u.startsWith('/api/coord/flow-agent/panel?')) return list(u);
  if (u.startsWith('/api/coord/flow-agent/actions?')) return actions(u);
  return [404, { error: 'no fixture' }];
};

const mounted = [];
afterEach(() => { while (mounted.length) mount(null, mounted.pop()); });

async function mountPanel(r) {
  const doc = installDom();
  const calls = routedFetch(r);
  const root = doc.createElement('div');
  mount(h(FlowPanel, { project: P }), root);
  mounted.push(root);
  await flush();
  await flush();
  return { root, calls };
}

const text = (n) => n.textContent.replace(/\s+/g, ' ').trim();
const cssOf = (n) => String((n.style && n.style.cssText) || n.attrs.style || '');
const classes = (n) => String((n.attrs && n.attrs.class) || '').split(/\s+/);
// Visible: no node from n up to the mount root is hidden or display:none.
function assertVisible(n, what) {
  for (let p = n; p; p = p.parentNode) {
    if (!p.attrs) continue;
    assert.ok(!('hidden' in p.attrs) && p.hidden !== true, `${what}: <${p.localName}> is hidden`);
    assert.doesNotMatch(cssOf(p), /display\s*:\s*none/, `${what}: <${p.localName}> is display:none`);
  }
}
const panelOf = (root) => { const n = byTestId(root, 'flow-panel')[0]; assert.ok(n, 'flow-panel renders'); return n; };
// The panel's own table: the first table in the panel (the action log is nested deeper).
const mainTable = (root) => all(panelOf(root)).find((n) => n.localName === 'table');
const isExpand = (tr) => classes(tr).includes('tbl-expand');
const bodyRows = (root) => {
  const tbody = mainTable(root).childNodes.find((n) => n.localName === 'tbody');
  return tbody.childNodes.filter((n) => n.localName === 'tr' && !isExpand(n));
};
const expandRows = (root) => all(panelOf(root)).filter((n) => n.localName === 'tr' && isExpand(n));
const keyOf = (tr) => text(tr.childNodes[0]).replace(/^[▸▾]\s*/, '');
const keysInOrder = (root) => bodyRows(root).map(keyOf);
const headerOf = (root, label) => {
  const thead = mainTable(root).childNodes.find((n) => n.localName === 'thead');
  const th = all(thead).find((n) => n.localName === 'th' && text(n).startsWith(label));
  assert.ok(th, `header ${label}`);
  return th;
};
const clickHeader = async (root, label) => {
  fire(headerOf(root, label).childNodes.find((n) => n.localName === 'button'), 'click');
  await flush();
};
const ticketButton = (root, key) => {
  const tr = bodyRows(root).find((r) => keyOf(r) === key);
  assert.ok(tr, `a row for ${key}`);
  const b = all(tr).find((n) => n.localName === 'button' && n.attrs && 'aria-expanded' in n.attrs);
  assert.ok(b, `the TICKET button of ${key}`);
  return b;
};
const retryIn = (n) => all(n).find((x) => x.localName === 'button' && text(x) === 'RETRY');
const actionCalls = (calls) => calls.filter((c) => c.url.startsWith('/api/coord/flow-agent/actions?'));
const panelCalls = (calls) => calls.filter((c) => c.url.startsWith('/api/coord/flow-agent/panel?'));
const LABELS = ['TICKET', 'CAUSE', 'WAITING SINCE', 'LAST ACTION', 'OUTCOME', 'SAVED (est.)'];

test('F1 a skeleton before the answer, then every row, visible', async () => {
  const doc = installDom();
  let answer = null;
  globalThis.fetch = () => new Promise((res) => { answer = res; });
  const root = doc.createElement('div');
  mount(h(FlowPanel, { project: P }), root);
  mounted.push(root);
  await flush();
  assert.ok(all(panelOf(root)).some((n) => classes(n).includes('skel')), 'a skeleton while loading');
  assert.equal(all(root).some((n) => n.localName === 'table'), false, 'no table before the answer');
  answer({ ok: true, status: 200, text: async () => JSON.stringify(panel()) });
  await flush();
  await flush();
  assert.equal(all(root).some((n) => classes(n).includes('skel')), false, 'the skeleton is gone');
  const rows = bodyRows(root);
  assert.equal(rows.length, ROWS.length);
  for (const tr of rows) assertVisible(tr, `row ${text(tr)}`);
  // Default order: WAITING SINCE ascending, the oldest wait first.
  assert.deepEqual(keysInOrder(root), ['TK-40', 'TK-30', 'TK-20', 'TK-10', 'TK-50']);
  // The ticket key links to the ticket page.
  const a = all(rows[0]).find((n) => n.localName === 'a');
  assert.equal(a.attrs.href, '/t/TK-40');
  assert.match(text(rows[2]), /pr_conflict/);
  assert.match(text(rows[2]), /fix-round/);
  assert.match(text(rows[2]), /45/);
});

test('F2 OUTCOME prints the recorded word: would stays would, never "unblocked"', async () => {
  const { root } = await mountPanel(route());
  const idx = all(mainTable(root)).filter((n) => n.localName === 'th').findIndex((n) => text(n).startsWith('OUTCOME'));
  const byKey = Object.fromEntries(bodyRows(root).map((tr) => [keyOf(tr), text(tr.childNodes[idx])]));
  assert.equal(byKey['TK-30'], 'would');
  assert.equal(byKey['TK-10'], 'failed');
  assert.equal(byKey['TK-20'], 'done');
  assert.equal(byKey['TK-40'], '—');
  for (const td of all(root).filter((n) => n.localName === 'td')) assert.notEqual(text(td), 'unblocked');
  assert.doesNotMatch(text(root), /unblocked/i);
  // SAVED (est.): minutes on a done row, a dash otherwise.
  const sIdx = all(mainTable(root)).filter((n) => n.localName === 'th').findIndex((n) => text(n).startsWith('SAVED'));
  const saved = Object.fromEntries(bodyRows(root).map((tr) => [keyOf(tr), text(tr.childNodes[sIdx])]));
  assert.equal(saved['TK-20'], '45');
  assert.equal(saved['TK-30'], '—');
});

test('F3 WAITING SINCE sorts and flips aria-sort; all 6 headers sort', async () => {
  const { root } = await mountPanel(route());
  const ths = all(mainTable(root)).filter((n) => n.localName === 'th');
  assert.deepEqual(ths.map((n) => text(n).replace(/[↑↓]/g, '').replace(/min$/, '').trim()), LABELS);
  for (const th of ths) assert.ok(th.attrs['aria-sort'], `${text(th)} has aria-sort`);
  assert.equal(headerOf(root, 'WAITING SINCE').attrs['aria-sort'], 'ascending');
  const asc = keysInOrder(root);
  await clickHeader(root, 'WAITING SINCE');
  assert.equal(headerOf(root, 'WAITING SINCE').attrs['aria-sort'], 'descending');
  assert.deepEqual(keysInOrder(root), [...asc].reverse(), 'the second click reverses the rows');
  // Every other header: first click ascending, the rows move on the second click.
  for (const label of LABELS.filter((l) => l !== 'WAITING SINCE')) {
    await clickHeader(root, label);
    assert.equal(headerOf(root, label).attrs['aria-sort'], 'ascending', label);
    const a = keysInOrder(root);
    await clickHeader(root, label);
    assert.equal(headerOf(root, label).attrs['aria-sort'], 'descending', label);
    assert.notDeepEqual(keysInOrder(root), a, `${label}: the rows move`);
  }
  await clickHeader(root, 'TICKET');
  assert.deepEqual(keysInOrder(root), ['TK-10', 'TK-20', 'TK-30', 'TK-40', 'TK-50']);
});

test('F4 the TICKET button opens tr.tbl-expand with the evidence and the action log, one read', async () => {
  const { root, calls } = await mountPanel(route());
  assert.equal(actionCalls(calls).length, 0, 'no actions read before a row opens');
  assert.equal(ticketButton(root, 'TK-20').attrs['aria-expanded'], 'false');
  assert.equal(expandRows(root).length, 0);
  fire(ticketButton(root, 'TK-20'), 'click');
  await flush();
  await flush();
  assert.equal(ticketButton(root, 'TK-20').attrs['aria-expanded'], 'true');
  const ex = expandRows(root);
  assert.equal(ex.length, 1, 'exactly one expanded row');
  assertVisible(ex[0], 'the expanded row');
  const own = bodyRows(root).find((r) => keyOf(r) === 'TK-20');
  assert.equal(own.nextSibling, ex[0], 'the expanded row sits under its own row');
  const ev = byTestId(ex[0], 'flow-evidence');
  assert.equal(ev.length, 1);
  assert.deepEqual(all(ev[0]).filter((n) => n.localName === 'li').map(text), ['pr:#812 dirty', 'head:abc123def456', 'unread:board+gh']);
  const log = byTestId(ex[0], 'flow-actions');
  assert.equal(log.length, 1);
  const logRows = all(log[0]).filter((n) => n.localName === 'tr' && n.parentNode.localName === 'tbody');
  assert.equal(logRows.length, 2);
  const cells = (tr) => tr.childNodes.filter((n) => n.localName === 'td').map(text);
  assert.deepEqual(cells(logRows[0]).slice(1), ['pr_conflict', 'fix-round', 'done', 'merge conflict in a.sh']);
  assert.deepEqual(cells(logRows[1]).slice(1), ['pr_conflict', 'fix-round', 'would', 'log mode']);
  const ac = actionCalls(calls);
  assert.equal(ac.length, 1, 'exactly one actions read');
  assert.equal(ac[0].url, `/api/coord/flow-agent/actions?project=${P}&ticket=TK-20`);
  // A second click closes it.
  fire(ticketButton(root, 'TK-20'), 'click');
  await flush();
  assert.equal(ticketButton(root, 'TK-20').attrs['aria-expanded'], 'false');
  assert.equal(expandRows(root).length, 0);
  // A row with no evidence shows a dash, not an empty list.
  fire(ticketButton(root, 'TK-40'), 'click');
  await flush();
  await flush();
  assert.match(text(byTestId(expandRows(root)[0], 'flow-evidence')[0]), /^—$/);
});

test('F5 a failed read is an ErrorBox with RETRY, never an empty table', async () => {
  let fail = true;
  const { root, calls } = await mountPanel(route({ list: () => (fail ? [500, { error: 'flow_waiting unavailable' }] : [200, panel()]) }));
  assert.equal(all(root).some((n) => n.localName === 'table'), false, 'no table on a failed read');
  assert.doesNotMatch(text(root), /no waiting tickets/);
  assert.match(text(root), /flow_waiting unavailable/);
  assert.ok(retryIn(root), 'a RETRY button');
  fail = false;
  fire(retryIn(root), 'click');
  await flush();
  await flush();
  assert.equal(panelCalls(calls).length, 2, 'RETRY reads again');
  assert.equal(bodyRows(root).length, ROWS.length);

  let failA = true;
  const r2 = await mountPanel(route({ actions: () => (failA ? [503, { error: 'flow_actions unavailable' }] : [200, ACTIONS]) }));
  fire(ticketButton(r2.root, 'TK-20'), 'click');
  await flush();
  await flush();
  const ex = expandRows(r2.root)[0];
  assert.match(text(ex), /flow_actions unavailable/);
  assert.ok(retryIn(ex), 'a RETRY in the expanded row');
  assert.equal(byTestId(ex, 'flow-actions').some((n) => all(n).some((x) => x.localName === 'table')), false, 'no action log on a failed read');
  failA = false;
  fire(retryIn(ex), 'click');
  await flush();
  await flush();
  assert.equal(actionCalls(r2.calls).length, 2);
  assert.equal(all(byTestId(expandRows(r2.root)[0], 'flow-actions')[0]).filter((n) => n.localName === 'tr' && n.parentNode.localName === 'tbody').length, 2);
});

test('F6 /p/project-3 from app.js ROUTES shows the FLOW panel after QUEUES', async () => {
  const doc = installDom();
  const calls = routedFetch((u) => {
    if (u.startsWith('/api/dash/p/')) return [200, { board: {}, runs: [], builds: [], alerts: [], events: [] }];
    if (u.startsWith('/api/coord/flow-agent/')) return route()(u);
    return [200, {}];
  });
  window.location.pathname = `/p/${P}`;
  const hit = ROUTES.map(([p, C]) => [matchRoute(p, `/p/${P}`), C]).find(([params]) => params);
  assert.ok(hit, 'a route for /p/project-3');
  const root = doc.createElement('div');
  const fleet = { data: { projects: [P] }, error: null, loading: false, reload() {} };
  mount(h(FleetContext.Provider, { value: fleet }, h(hit[1], hit[0])), root);
  mounted.push(root);
  await flush();
  await flush();
  const p = byTestId(root, 'flow-panel');
  assert.equal(p.length, 1, 'one FLOW panel on the Project page');
  assertVisible(p[0], 'the FLOW panel');
  const titles = all(root).filter((n) => classes(n).includes('section__title')).map(text);
  assert.ok(titles.includes('FLOW'), titles.join(', '));
  assert.equal(titles.indexOf('FLOW'), titles.indexOf('QUEUES') + 1, `FLOW comes after QUEUES: ${titles.join(', ')}`);
  assert.deepEqual(panelCalls(calls).map((c) => c.url), [PANEL_URL]);
  fire(ticketButton(root, 'TK-20'), 'click');
  await flush();
  await flush();
  assert.equal(expandRows(root).length, 1, 'a row opens on the Project page too');
});

test('F7 0 rows: "no waiting tickets"; the table scrolls inside .tablewrap (overflow-x:auto)', async () => {
  const { root } = await mountPanel(route({ list: () => [200, panel({ rows: [] })] }));
  assert.match(text(panelOf(root)), /no waiting tickets/);
  assert.equal(all(root).some((n) => n.localName === 'table'), false);

  const r2 = await mountPanel(route());
  const t = mainTable(r2.root);
  assert.ok(classes(t.parentNode).includes('tablewrap'), 'the table sits in .tablewrap');
  const css = readFileSync(new URL('../src/styles.css', import.meta.url), 'utf8');
  const rule = css.match(/\n\.tablewrap\s*\{([^}]*)\}/);
  assert.ok(rule, 'styles.css has a .tablewrap rule');
  assert.match(rule[1], /overflow-x\s*:\s*auto/);
});
