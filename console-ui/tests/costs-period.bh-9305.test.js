// BH-9305 (BH-9120.1): the COSTS period section, console half.
//
// L1  loadCostsPeriod sends the period read to /api/coord/costs/period with
//     from, to, series, compare, project, sort, dir, cursor and limit.
// L2  deltaOf: up, down, prev 0 and prev null (pct null, never Infinity).
// C3  the section: SortableTable rows, a header click sends sort/dir to the
//     server, the ticket cell links to /t/<ticket>, the totals and deltas.
// C6  the real App: COSTS reached from its side-menu link with ?from=&to=;
//     the period read, rows and CSV link carry the range; ?agent= stays.
// C6b the "Period report" link carries screen=costs and the period.
// C6p a past range does not poll; an open range polls.
// C7u an empty period says "no data for this period"; C7e a 500 is an ErrorBox.
// The clock is pinned (determinism lint); each test builds its own fetch stub.
import test from 'node:test';
import assert from 'node:assert/strict';
import { h, render as mount } from 'preact';
import { flush } from './helpers/settle.js';
import { installDom, routedFetch, all, fire } from './helpers/fake-dom.bh-5750.js';

const NOW = Date.parse('2026-11-14T15:20:00Z');
Date.now = () => NOW;

const setUrl = (to) => {
  const u = new URL(to, 'http://console.test');
  Object.assign(window.location, { pathname: u.pathname, search: u.search, hash: u.hash });
};
const store = new Map();
globalThis.window = {
  location: { pathname: '/', search: '', hash: '' },
  dispatchEvent() { return true; }, addEventListener() {}, removeEventListener() {},
  history: { pushState(_s, _t, to) { setUrl(to); }, replaceState(_s, _t, to) { setUrl(to); } },
  scrollTo() {},
  print() {},
  localStorage: { getItem: (k) => (store.has(k) ? store.get(k) : null), setItem: (k, v) => store.set(k, String(v)), removeItem: (k) => store.delete(k) },
  matchMedia: () => ({ matches: false, addEventListener() {}, removeEventListener() {} })
};

const CP = await import('../src/lib/costs-period.js');
const { api: realApi, resetPeriodKnobs } = await import('../src/api.js');
const { CostsPeriodSection } = await import('../src/screens/CostsPeriod.js');
const { App } = await import('../src/app.js');
const { fmtUsdExact } = await import('../src/lib/spend.js');

// An api whose periodGet is the real one (the real periodQuery builds the
// query) and whose transport records the URL it was asked for.
function recordingApi() {
  const urls = [];
  const origFetch = globalThis.fetch;
  globalThis.fetch = async (url) => {
    urls.push(String(url));
    return new Response(JSON.stringify({ totals: { calls: 0 }, rows: [] }),
      { status: 200, headers: { 'content-type': 'application/json' } });
  };
  return { api: realApi, urls, restore: () => { globalThis.fetch = origFetch; } };
}

test('L1: loadCostsPeriod reads /api/coord/costs/period with the period and every filter', async () => {
  const r = recordingApi();
  try {
    const period = { from: '2026-10-01T00:00:00Z', to: '2026-10-08T00:00:00Z', bucket: 'auto', compare: true };
    await CP.loadCostsPeriod(r.api, period, { project: 'project-3', sort: 'cost_usd', dir: 'desc', cursor: 'abc', limit: 20 });
    assert.equal(r.urls.length, 1);
    const u = new URL(r.urls[0], 'http://console.test');
    assert.equal(u.pathname, '/api/coord/costs/period');
    const q = Object.fromEntries(u.searchParams);
    assert.equal(q.from, '2026-10-01T00:00:00Z');
    assert.equal(q.to, '2026-10-08T00:00:00Z');
    assert.equal(q.series, 'day', 'a 7-day auto range asks for day buckets');
    assert.equal(q.compare, '1');
    assert.equal(q.project, 'project-3');
    assert.equal(q.sort, 'cost_usd');
    assert.equal(q.dir, 'desc');
    assert.equal(q.cursor, 'abc');
    assert.equal(q.limit, '20');

    // No filter given: no empty keys are sent; an explicit bucket wins over auto.
    await CP.loadCostsPeriod(r.api, { from: '2026-10-01T00:00:00Z', to: null, bucket: 'week', compare: false });
    const q2 = new URL(r.urls[1], 'http://console.test').searchParams;
    assert.equal(q2.get('series'), 'week');
    for (const k of ['project', 'sort', 'dir', 'cursor', 'limit', 'compare', 'to']) assert.equal(q2.has(k), false, k);
  } finally { r.restore(); }
});

test('L2: deltaOf gives abs and pct; pct is null when prev is 0 or null', () => {
  assert.deepEqual(CP.deltaOf(15, 10), { abs: 5, pct: 50 });
  assert.deepEqual(CP.deltaOf(5, 10), { abs: -5, pct: -50 });
  assert.deepEqual(CP.deltaOf(7, 0), { abs: 7, pct: null });
  assert.deepEqual(CP.deltaOf(7, null), { abs: null, pct: null });
  assert.deepEqual(CP.deltaOf(null, 4), { abs: null, pct: null });
});

test('L3: costsCsvHref and COSTS_PERIOD_COLUMNS', () => {
  const href = CP.costsCsvHref({ from: '2026-10-01T00:00:00Z', to: '2026-10-08T00:00:00Z' }, { project: 'project-3', sort: null });
  const u = new URL(href, 'http://console.test');
  assert.equal(u.pathname, '/api/coord/costs/period');
  assert.equal(u.searchParams.get('format'), 'csv');
  assert.equal(u.searchParams.get('project'), 'project-3');
  assert.equal(u.searchParams.has('sort'), false);
  assert.deepEqual(CP.COSTS_PERIOD_COLUMNS.map((c) => c.key),
    ['ts', 'box', 'row_hash', 'project', 'ticket', 'run_id', 'stage', 'model', 'input_toks', 'output_toks', 'cost_usd']);
});

// ------------------------------------------------------------ the section

const WEEK = { from: '2026-10-01T00:00:00Z', to: '2026-10-08T00:00:00Z' };
const WQ = `from=${WEEK.from}&to=${WEEK.to}`;
const ROW = (n, extra = {}) => ({
  ts: `2026-10-0${n}T10:00:00Z`, box: 'b1', row_hash: `h${n}`, id: `b1/h${n}`, project: 'project-3',
  ticket: `TK-${n}`, run_id: `r${n}`, stage: 'execute', model: 'm', input_toks: 100 * n, output_toks: 10 * n,
  cost_usd: 0.5 * n, ...extra
});
// Three rows of 0.5, 1.0 and 1.5 USD: totals 3.00; the previous period 2.00.
const ANSWER = (extra = {}) => ({
  range: WEEK, totals: { calls: 3, usd: 3, input_toks: 600, output_toks: 60 },
  previous: { calls: 2, usd: 2, input_toks: 400, output_toks: 40 },
  series: [{ bucket: '2026-10-01', value: 0.5 }, { bucket: '2026-10-02', value: null }, { bucket: '2026-10-03', value: 2.5 }],
  bucket: 'day', oldest: '2026-01-01T00:00:00Z', rows: [ROW(1), ROW(2), ROW(3)], next_cursor: null,
  archive: 'unbound', ...extra
});

const mounted = new Set();
test.afterEach(() => { for (const r of mounted) mount(null, r); mounted.clear(); resetPeriodKnobs(); });
function mountInto(vnode) {
  const doc = installDom();
  const el = doc.createElement('div');
  mounted.add(el);
  mount(vnode, el);
  return el;
}
const cls = (n) => ((n.attrs && n.attrs.class) || '').split(/\s+/).filter(Boolean);
const byCls = (r, c) => all(r).filter((n) => n.nodeType === 1 && cls(n).includes(c));
const byTag = (r, t) => all(r).filter((n) => n.localName === t);
const text = (r) => r.textContent.replace(/\s+/g, ' ');
const link = (r, label) => byTag(r, 'a').find((a) => a.textContent.trim() === label);
const params = (u) => Object.fromEntries(new URL(u, 'http://x').searchParams);
const periodReads = (calls) => calls.map((c) => c.url).filter((u) => u.startsWith('/api/coord/costs/period?'));

// The knobs, the agent spend reads and every other COSTS panel answer
// something harmless; `costs` answers the period read.
function costsFetch(costs) {
  return routedFetch((u) => {
    if (u.startsWith('/api/coord/costs/period?')) return costs(u);
    if (u.startsWith('/api/coord/period/knobs')) return [200, { knobs: { default_preset: 'last_7_days' } }];
    if (u.includes('cost-anchored')) return [200, { disabled: true, reason: 'off in this test' }];
    if (u === '/api/dash/costs') return [200, { window_days: 7, volume: [], readouts: [], gaps: [] }];
    if (u.includes('/staff/roster')) return [200, { agents: [{ name: 'ada', label: 'Ada' }] }];
    if (u.includes('lanes')) return [200, { lanes: [] }];
    if (u.includes('burn')) return [200, { burn: [], days: 14 }];
    if (u.includes('flags')) return [200, { flags: [] }];
    return [200, {}];
  });
}
const sectionOf = (el) => all(el).find((n) => n.nodeType === 1 && n.attrs && n.attrs['data-section'] === 'costs-period');

test('C3: the period table renders the rows; a header click asks the server to sort; ticket links; totals and deltas', async () => {
  setUrl(`/costs?${WQ}&compare=1`);
  const calls = costsFetch(() => [200, ANSWER()]);
  const el = mountInto(h(CostsPeriodSection));
  await flush();
  const sec = sectionOf(el);
  assert.ok(sec, 'the COSTS period section');
  // The rows of the answer, each ticket a link to its ticket page.
  for (const n of [1, 2, 3]) {
    const a = link(sec, `TK-${n}`);
    assert.ok(a, `row TK-${n}`);
    assert.equal(a.attrs.href, `/t/TK-${n}`);
  }
  // The USD tile is the formatted sum of the answer's rows, and the delta
  // against the previous period is shown when compare is on.
  const sum = ANSWER().rows.reduce((n, r) => n + r.cost_usd, 0);
  assert.equal(sum, ANSWER().totals.usd);
  const usdTile = byCls(sec, 'stat').find((s) => /USD/.test(text(s)));
  assert.ok(usdTile, 'a USD tile');
  assert.match(text(usdTile), new RegExp(fmtUsdExact(sum).replace('$', '\\$')));
  assert.match(text(usdTile), /\+\$1\.00/);
  assert.match(text(usdTile), /\+50%/);
  const callsTile = byCls(sec, 'stat').find((s) => /CALLS/.test(text(s)));
  assert.match(text(callsTile), /^CALLS\s*3\s*\+1 \(\+50%\) vs previous$/);
  // The first read carries the period and compare.
  const first = periodReads(calls)[0];
  assert.equal(params(first).from, WEEK.from);
  assert.equal(params(first).compare, '1');
  assert.equal(params(first).sort, undefined, 'no sort until a header is clicked');
  // A header click writes sort/dir to the URL, and the server read follows it.
  const head = byTag(sec, 'button').find((b) => /^cost/.test(b.textContent.trim()));
  assert.ok(head, 'the cost header');
  fire(head, 'click');
  await flush();
  const q = params(window.location.search);
  assert.equal(q.sort, 'cost_usd');
  assert.ok(['asc', 'desc'].includes(q.dir));
  assert.equal(q.from, WEEK.from, 'the period stays');
  const sorted = periodReads(calls).filter((u) => params(u).sort === 'cost_usd');
  assert.ok(sorted.length >= 1, 'the read carries sort=cost_usd');
  assert.equal(params(sorted[0]).dir, q.dir);
  // A column the server cannot sort (ticket) leaves the URL alone.
  const before = window.location.search;
  const tk = byTag(sectionOf(el), 'button').find((b) => /^ticket/.test(b.textContent.trim()));
  if (tk) { fire(tk, 'click'); await flush(); }
  assert.equal(window.location.search, before);
});

test('C3b: "Load more" reads the next page by cursor and appends its rows', async () => {
  setUrl(`/costs?${WQ}`);
  const calls = costsFetch((u) => (params(u).cursor === 'c2'
    ? [200, ANSWER({ rows: [ROW(4)], next_cursor: null })]
    : [200, ANSWER({ rows: [ROW(1), ROW(2)], next_cursor: 'c2' })]));
  const el = mountInto(h(CostsPeriodSection));
  await flush();
  const more = byTag(sectionOf(el), 'button').find((b) => /LOAD MORE/.test(b.textContent));
  assert.ok(more, 'a Load more button');
  fire(more, 'click');
  await flush();
  assert.ok(periodReads(calls).some((u) => params(u).cursor === 'c2'));
  for (const n of [1, 2, 4]) assert.ok(link(sectionOf(el), `TK-${n}`), `row TK-${n}`);
});

async function viaMenu(start, costs) {
  setUrl(start);
  const calls = costsFetch(costs);
  const el = mountInto(h(App));
  await flush();
  const nav = all(el).find((n) => n.localName === 'nav' && n.attrs.id === 'sidemenu');
  const a = byTag(nav, 'a').find((x) => x.textContent.trim() === 'COSTS');
  assert.ok(a, 'side menu link COSTS');
  fire(a, 'click');
  await flush();
  return { el, calls };
}

test('C6: COSTS from the side menu reads the URL period; rows and CSV follow it; ?agent= survives a preset click', async () => {
  const { el, calls } = await viaMenu(`/nowhere?${WQ}`, (u) => (params(u).from === WEEK.from
    ? [200, ANSWER({ rows: [ROW(2)] })]
    : [200, ANSWER({ rows: [ROW(9, { ticket: 'TK-OUT' })] })]));
  assert.equal(window.location.pathname, '/costs');
  const sent = periodReads(calls);
  assert.ok(sent.length >= 1, 'a period read');
  assert.equal(params(sent[0]).from, WEEK.from);
  assert.equal(params(sent[0]).to, WEEK.to);
  const sec = sectionOf(el);
  assert.ok(sec, `the period section on /costs: ${text(el).slice(text(el).indexOf("FAILED"), text(el).indexOf("FAILED") + 600)}`);
  assert.ok(link(sec, 'TK-2'), 'the in-range row');
  assert.ok(!link(sec, 'TK-OUT'), 'no row from another range');
  assert.equal(byTag(sec, 'svg').length, 1, 'the PeriodChart');
  const csv = link(sec, 'Download CSV');
  assert.ok(csv, 'a CSV link');
  const cq = params(csv.attrs.href);
  assert.equal(new URL(csv.attrs.href, 'http://x').pathname, '/api/coord/costs/period');
  assert.equal(cq.format, 'csv');
  assert.equal(cq.from, WEEK.from);
  assert.equal(cq.to, WEEK.to);

  // ?agent= keeps its section, and a picker preset keeps the agent.
  for (const r of mounted) mount(null, r);
  mounted.clear();
  setUrl(`/costs?agent=ada&${WQ}`);
  costsFetch(() => [200, ANSWER()]);
  const el2 = mountInto(h(App));
  await flush();
  assert.match(text(el2), /LANE SPEND/, 'the agent section');
  const preset = byTag(sectionOf(el2), 'button').find((b) => b.textContent.trim() === 'Last 30 days');
  assert.ok(preset, 'the picker in the section');
  fire(preset, 'click');
  await flush();
  const q = params(window.location.search);
  assert.equal(q.agent, 'ada');
  assert.notEqual(q.from, WEEK.from, 'the preset moved the range');
  assert.match(text(el2), /LANE SPEND/, 'the agent section after the preset');
});

test('C6b: the "Period report" link opens /reports/period for costs with the period', async () => {
  setUrl(`/costs?${WQ}&bucket=week`);
  costsFetch(() => [200, ANSWER()]);
  const el = mountInto(h(CostsPeriodSection));
  await flush();
  const a = link(sectionOf(el), 'Period report');
  assert.ok(a, 'a Period report link');
  const u = new URL(a.attrs.href, 'http://x');
  assert.equal(u.pathname, '/reports/period');
  assert.deepEqual(Object.fromEntries(u.searchParams), { screen: 'costs', from: WEEK.from, to: WEEK.to, bucket: 'week' });
});

test('C6p: a past range does not poll; an open range polls at the COSTS interval', async () => {
  const real = globalThis.setTimeout;
  const count = async (start) => {
    let n = 0;
    globalThis.setTimeout = (fn, ms, ...a) => { if (ms === 60000) n++; return real(fn, ms, ...a); };
    try {
      setUrl(start);
      costsFetch(() => [200, ANSWER()]);
      mountInto(h(CostsPeriodSection));
      await flush();
      return n;
    } finally {
      globalThis.setTimeout = real;
      for (const r of mounted) mount(null, r);
      mounted.clear();
      resetPeriodKnobs();
    }
  };
  assert.equal(await count(`/costs?${WQ}`), 0, 'a past range');
  assert.equal(await count('/costs?from=2026-11-14T00:00:00Z'), 1, 'an open range');
});

test('C7u/C7e: an empty period says "no data for this period", never 0; a 500 shows the ErrorBox', async () => {
  setUrl(`/costs?${WQ}`);
  costsFetch(() => [200, ANSWER({ totals: { calls: 0, usd: null, input_toks: null, output_toks: null }, previous: null, rows: [],
    series: [{ bucket: '2026-10-01', value: null }] })]);
  const el = mountInto(h(CostsPeriodSection));
  await flush();
  const sec = sectionOf(el);
  assert.match(text(sec), /no data for this period/);
  assert.equal(byCls(sec, 'stat').length, 0, 'no 0 tiles');
  assert.doesNotMatch(text(sec), /CALLS\s*0/);

  for (const r of mounted) mount(null, r);
  mounted.clear();
  costsFetch(() => [500, { error: 'boom costs' }]);
  const el2 = mountInto(h(CostsPeriodSection));
  await flush();
  const sec2 = sectionOf(el2);
  assert.ok(byTag(sec2, 'button').some((b) => /RETRY/i.test(b.textContent)), 'an ErrorBox with retry');
  assert.doesNotMatch(text(sec2), /no data for this period/);
});
