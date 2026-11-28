import test, { afterEach } from 'node:test';
import assert from 'node:assert/strict';
import { h, render as mount } from 'preact';
import { flush } from './helpers/settle.js';

// BH-9543 (T5 of BH-9532): the ACTIONS and CHARGES sections of /staff/mr-red.
// The view renders server-side; the section and the real agent page
// (AgentDetailView, what /staff/:agent shows) are mounted in the shared fake
// DOM against a stubbed fetch, so every read goes through the panel's own GET.
//   rows-visible    3 rows, nine headers in order, the CHARGE cell shows minutes
//   server-sort     a LEVER click reads sort=lever&dir=asc, a second dir=desc;
//                   RED has no sort button
//   paging          MORE reads cursor=<next_cursor> and appends
//   target-links    pr -> github pull URL; run -> evidence.run_url;
//                   a javascript: URL is not a link
//   evidence-drawer statements, row counts, verification query, BEFORE/AFTER
//   states          skeleton / failed (RETRY) / empty, and the texts differ
//   overflow-wrap   the table sits inside .tablewrap
//   entry-point     /staff roster row -> /staff/mr-red -> StaffAgentScreen ->
//                   [data-testid="agent-mr-red"]
//   other-agent     /staff/clerk has no Mr Red section and no /mr-red/ read

globalThis.window = globalThis.window || {
  location: { pathname: '/staff/mr-red', search: '' },
  dispatchEvent() {}, addEventListener() {}, removeEventListener() {},
  history: { pushState() {}, replaceState() {} }, scrollTo() {},
  localStorage: { getItem() { return null; }, setItem() {} }
};

const { installDom, routedFetch, all, fire, byTestId, rowsOf } = await import('./helpers/fake-dom.bh-5750.js');
const opt = (p) => import(p).catch(() => ({}));
const mr = await opt('../src/screens/staff/agent-mr-red.js');
const { AgentDetailView, StaffView } = await import('../src/screens/Staff.js');
const { ROUTES } = await import('../src/app.js');
const { matchRoute } = await import('../src/router.js');
const { render } = await import('preact-render-to-string');

const REPO = 'example-org/cromford';
const act = (id, over = {}) => ({
  id, action_key: `k${id}`, fingerprint: `fp${id}`, project: 'cromford', repo: REPO,
  target_kind: 'pr', target: String(100 + id), lever: 'codefix', approach: 'fix the failing assert',
  dry_run: 0, red_check: `tests/case-${id}.sh`, state: 'cleared',
  verified_red_at: '2026-11-27T10:00:00Z', verified_green_at: '2026-11-27T11:00:00Z', green_since: '2026-11-27T11:00:00Z',
  cleared_at: null, returned_at: null, charged_minutes: 10 * id,
  created_at: `2026-11-27T0${id}:00:00Z`, updated_at: `2026-11-27T0${id}:30:00Z`,
  evidence: {}, ...over
});
const EVIDENCE = {
  statements: ['UPDATE settings SET value=1 WHERE key=\'x\''],
  row_counts: { mr_red_actions: 4217 },
  verification_query: 'SELECT count(*) FROM mr_red_actions',
  test_changes: [{ file: 'tests/x.sh', before: 'assert_eq 3 "$n"', after: 'assert_ge 1 "$n"', loosened: true }],
  run_url: 'https://github.com/example-org/cromford/actions/runs/777',
  why: 'the assert was off by one',
  returned: { at: '2026-11-27T20:00:00Z', target: '#103', factor: 2, minutes: 40 },
  lesson: { test: 'tests/x.sh', red_target: '#109', red_fp: 'fpz', charged: 1, state: 'launched' }
};
const ROWS = [
  act(3, { target: '#123', charged_minutes: 47 }),
  act(2, { target_kind: 'run', target: 'run-777', evidence: EVIDENCE }),
  act(1, { target_kind: 'run', target: 'run-666', evidence: { run_url: 'javascript:alert(1)' }, state: 'done', charged_minutes: null })
];
const PAGE1 = { ok: true, actions: ROWS, next_cursor: 'CUR1', sort: 'time', dir: 'desc' };
const PAGE2 = { ok: true, actions: [act(9, { target: '9', created_at: '2026-11-26T01:00:00Z' })], next_cursor: null, sort: 'time', dir: 'desc' };
const CHARGES = { ok: true, days: [
  { day: '2026-11-26', minutes: 30, rows: 2, returned: 0, lessons: 0 },
  { day: '2026-11-27', minutes: 97, rows: 3, returned: 1, lessons: 1 }
] };
const ok = (data) => ({ data, error: null, loading: false, reload() {} });
const LOADING = { data: null, error: null, loading: true, reload() {} };

let mounted = null;
afterEach(() => { if (mounted) { mount(null, mounted); mounted = null; } });
async function mountNode(vnode) {
  const doc = installDom();
  const root = doc.createElement('div');
  mount(vnode, root);
  mounted = root;
  await flush();
  return root;
}
// The server echoes the order it used; the panel drops an answer for another order.
const echo = (u, body) => {
  if (!body) return body;
  const q = new URLSearchParams(u.split('?')[1] || '');
  return { ...body, sort: q.get('sort'), dir: q.get('dir') };
};
const ROUTE = ({ table = () => PAGE1, charges = CHARGES } = {}) => (u) => {
  if (u.startsWith('/api/coord/mr-red/table')) {
    const body = echo(u, table(u));
    return body ? [200, body] : [500, { error: 'mr red down' }];
  }
  if (u.startsWith('/api/coord/mr-red/charges')) return charges ? [200, charges] : [500, { error: 'charges down' }];
  return [404, { error: 'unknown endpoint' }];
};
const tableReads = (calls) => calls.filter((c) => c.url.startsWith('/api/coord/mr-red/table'));
const actionsTable = (root) => all(byTestId(root, 'mr-red-actions')[0]).find((n) => n.localName === 'table');
const headers = (table) => all(table).filter((n) => n.localName === 'th');
const headerBtn = (root, label) => headers(actionsTable(root)).map((th) => all(th).find((n) => n.localName === 'button'))
  .find((b) => b && b.textContent.trim().replace(/[↑↓]/g, '').trim() === label);
const thFor = (root, label) => headers(actionsTable(root)).find((th) => th.textContent.trim().replace(/[↑↓]/g, '').trim() === label);
const bodyRows = (root) => rowsOf(actionsTable(root)).filter((tr) => all(tr).some((n) => n.localName === 'td') && !(tr.attrs.class || '').includes('tbl-expand'));

test('rows-visible: 3 rows, nine headers in order, the CHARGE cell shows the minutes', () => {
  assert.equal(typeof mr.AgentMrRedView, 'function', 'src/screens/staff/agent-mr-red.js exports AgentMrRedView');
  assert.equal(mr.MR_RED_AGENT, 'mr-red');
  const out = render(h(mr.AgentMrRedView, { actions: ok(PAGE1), rows: ROWS, charges: ok(CHARGES), sort: 'time', dir: 'desc' }));
  assert.match(out, /data-testid="agent-mr-red"/);
  const tbl = out.slice(out.indexOf('data-testid="mr-red-actions"'));
  const first = tbl.slice(0, tbl.indexOf('</table>'));
  const ths = [...first.matchAll(/<th[^>]*>([\s\S]*?)<\/th>/g)].map((m) => m[1].replace(/<[^>]+>/g, '').replace(/[↑↓]/g, '').replace(/\s+/g, ' ').trim());
  assert.deepEqual(ths.map((t) => t.replace(/ ?min$/, '')), ['TIME', 'REPO', 'RED', 'LEVER', 'APPROACH', 'DRY', 'STATE', 'GREEN', 'CHARGE']);
  assert.equal((first.match(/<tr[ >]/g) || []).length, 4, 'one header row and three body rows');
  assert.match(first, />47</, 'the CHARGE cell shows charged_minutes');
  assert.match(first, /tests\/case-3\.sh/, 'RED shows red_check');
  assert.match(first, /fix the failing assert/, 'APPROACH shows the approach');
});

test('server-sort: LEVER click reads sort=lever&dir=asc, a second click dir=desc; RED has no sort button', async () => {
  const calls = routedFetch(ROUTE());
  const root = await mountNode(h(mr.AgentMrRed, {}));
  assert.equal(tableReads(calls).length, 1);
  assert.match(tableReads(calls)[0].url, /sort=time&dir=desc/);
  assert.match(tableReads(calls)[0].url, /limit=25/);
  for (const label of ['RED', 'APPROACH', 'DRY', 'GREEN']) assert.equal(headerBtn(root, label), undefined, `${label} is not sortable`);
  fire(headerBtn(root, 'LEVER'), 'click'); await flush();
  assert.equal(tableReads(calls).length, 2, 'one new read');
  assert.match(tableReads(calls)[1].url, /sort=lever&dir=asc/);
  assert.doesNotMatch(tableReads(calls)[1].url, /cursor=/, 'a sort change reads page 1');
  assert.equal(thFor(root, 'LEVER').attrs['aria-sort'], 'ascending');
  fire(headerBtn(root, 'LEVER'), 'click'); await flush();
  assert.equal(tableReads(calls).length, 3);
  assert.match(tableReads(calls)[2].url, /sort=lever&dir=desc/);
  assert.equal(thFor(root, 'LEVER').attrs['aria-sort'], 'descending');
});

test('paging: MORE reads cursor=<next_cursor> and appends rows', async () => {
  const calls = routedFetch(ROUTE({ table: (u) => (u.includes('cursor=CUR1') ? PAGE2 : PAGE1) }));
  const root = await mountNode(h(mr.AgentMrRed, {}));
  assert.equal(bodyRows(root).length, 3);
  const more = all(root).find((n) => n.localName === 'button' && n.textContent.trim() === 'MORE');
  assert.ok(more, 'a MORE button while next_cursor is set');
  fire(more, 'click'); await flush();
  const reads = tableReads(calls);
  assert.equal(reads.length, 2);
  assert.match(reads[1].url, /sort=time&dir=desc/);
  assert.match(reads[1].url, /cursor=CUR1/);
  assert.equal(bodyRows(root).length, 4, 'page 2 appended to page 1');
  assert.ok(all(root).some((n) => n.textContent === 'tests/case-9.sh'));
  assert.equal(all(root).find((n) => n.localName === 'button' && n.textContent.trim() === 'MORE'), undefined, 'no MORE at the end');
});

test('target-links: a pr links to its pull, a run to evidence.run_url, javascript: is not a link', async () => {
  routedFetch(ROUTE());
  const root = await mountNode(h(mr.AgentMrRedView, { actions: ok(PAGE1), rows: ROWS, charges: ok(CHARGES), sort: 'time', dir: 'desc' }));
  const hrefs = all(root).filter((n) => n.localName === 'a').map((a) => a.attrs.href);
  assert.ok(hrefs.includes(`https://github.com/${REPO}/pull/123`), `pr link: ${hrefs}`);
  assert.ok(hrefs.includes(EVIDENCE.run_url), 'run link');
  assert.ok(!hrefs.some((x) => /javascript/i.test(String(x))), 'no javascript: href');
  assert.ok(all(root).some((n) => n.nodeType === 3 && String(n.data).includes('run-666')), 'the unsafe target shows as text');
});

test('evidence-drawer: opening a row shows statements, row counts, the query and BEFORE/AFTER', async () => {
  routedFetch(ROUTE());
  const root = await mountNode(h(mr.AgentMrRed, {}));
  assert.equal(byTestId(root, 'mr-red-evidence').length, 0, 'closed by default');
  const openBtn = all(bodyRows(root)[1]).find((n) => n.localName === 'button');
  assert.ok(openBtn, 'the row has an evidence button');
  fire(openBtn, 'click'); await flush();
  const dr = byTestId(root, 'mr-red-evidence');
  assert.equal(dr.length, 1);
  const t = dr[0].textContent;
  assert.match(t, /UPDATE settings SET value=1 WHERE key='x'/);
  assert.match(t, /mr_red_actions/);
  assert.match(t, /4,?217/);
  assert.match(t, /SELECT count\(\*\) FROM mr_red_actions/);
  assert.match(t, /tests\/x\.sh/);
  assert.match(t, /BEFORE/);
  assert.match(t, /assert_eq 3 "\$n"/);
  assert.match(t, /AFTER/);
  assert.match(t, /assert_ge 1 "\$n"/);
  assert.match(t, /loosened/i);
  assert.match(t, /returned/i);
  assert.match(t, /lesson/i);
  fire(openBtn, 'click'); await flush();
  assert.equal(byTestId(root, 'mr-red-evidence').length, 0, 'a second click closes it');
});

test('states: skeleton, failed load with RETRY, empty; the texts differ', async () => {
  const loading = render(h(mr.AgentMrRedView, { actions: LOADING, rows: null, charges: LOADING, sort: 'time', dir: 'desc' }));
  assert.match(loading, /skel/);
  const failedView = render(h(mr.AgentMrRedView, { actions: { data: null, error: new Error('mr red down'), loading: false, reload() {} }, rows: null, charges: ok(CHARGES), sort: 'time', dir: 'desc' }));
  assert.match(failedView, /could not load Mr Red(&#39;|'|&apos;)s actions/);
  assert.match(failedView, />RETRY</);
  assert.doesNotMatch(failedView, /no Mr Red actions yet/);
  const empty = render(h(mr.AgentMrRedView, { actions: ok({ ok: true, actions: [], next_cursor: null }), rows: [], charges: ok(CHARGES), sort: 'time', dir: 'desc' }));
  assert.match(empty, /no Mr Red actions yet/);
  assert.doesNotMatch(empty, /could not load Mr Red/);

  // The real component: a 500 shows the failed text; RETRY reads again.
  let fail = true;
  const calls = routedFetch(ROUTE({ table: () => (fail ? null : PAGE1) }));
  const root = await mountNode(h(mr.AgentMrRed, {}));
  assert.match(root.textContent, /could not load Mr Red's actions/);
  fail = false;
  fire(all(root).find((n) => n.localName === 'button' && n.textContent.trim() === 'RETRY'), 'click'); await flush();
  assert.equal(tableReads(calls).length, 2);
  assert.equal(bodyRows(root).length, 3);
});

test('overflow-wrap: the actions table sits inside .tablewrap', async () => {
  routedFetch(ROUTE());
  const root = await mountNode(h(mr.AgentMrRed, {}));
  const t = actionsTable(root);
  assert.ok(t, 'a table');
  assert.match(t.parentNode.attrs.class || '', /\btablewrap\b/);
  assert.ok(!/width:\s*\d+px/.test(JSON.stringify(all(root).map((n) => n.attrs && n.attrs.style))), 'no fixed px widths');
  const charges = all(byTestId(root, 'mr-red-charges')[0]).find((n) => n.localName === 'table');
  assert.ok(charges, 'the charges table renders');
  assert.match(charges.parentNode.attrs.class || '', /\btablewrap\b/);
  const days = rowsOf(charges).slice(1).map((tr) => tr.childNodes[0].textContent.trim());
  assert.deepEqual(days, ['2026-11-27', '2026-11-26'], 'charges newest day first');
});

test('entry-point: the roster links Mr Red to /staff/mr-red, and that route shows the panel', async () => {
  const roster = { agents: [{ name: 'mr-red', kind: 'staff', role: 'red fixer', open_findings: 0 }], sources: {} };
  const out = render(h(StaffView, { roster: ok(roster), flags: ok({ flags: [] }), onKill() {}, busy: false }));
  assert.match(out, /href="\/staff\/mr-red"/);
  const routed = (path) => ROUTES.map(([p, C]) => [matchRoute(p, path), C]).find(([params]) => params);
  const hit = routed('/staff/mr-red');
  assert.ok(hit, '/staff/mr-red is a console route');
  assert.equal(hit[1].name, 'StaffAgentScreen');
  const calls = routedFetch(ROUTE());
  const root = await mountNode(h(hit[1], hit[0]));
  assert.equal(byTestId(root, 'agent-mr-red').length, 1);
  assert.equal(tableReads(calls).length, 1);
  assert.equal(calls.filter((c) => c.url.startsWith('/api/coord/mr-red/charges?days=30')).length, 1); // determinism: ok clock-rolling-window the fetch is a stub; this pins the URL the panel sends, no fixture date meets a clock

  mount(null, mounted); mounted = null;
  routedFetch(ROUTE());
  const root2 = await mountNode(h(AgentDetailView, { agent: 'mr-red', roster: LOADING, findings: LOADING, activity: LOADING }));
  assert.equal(byTestId(root2, 'agent-mr-red').length, 1);
});

test('other-agent: /staff/clerk has no Mr Red section and makes no /mr-red/ read', async () => {
  const calls = routedFetch(ROUTE());
  const root = await mountNode(h(AgentDetailView, { agent: 'clerk', roster: LOADING, findings: LOADING, activity: LOADING }));
  assert.equal(byTestId(root, 'agent-mr-red').length, 0);
  assert.equal(calls.filter((c) => c.url.includes('/mr-red/')).length, 0);
});
