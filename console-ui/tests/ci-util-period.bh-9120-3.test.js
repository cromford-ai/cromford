// BH-9307 (BH-9120.3): the CI and UTIL screens follow the period. This file
// drives the console half through the REAL App: each screen is reached from
// its side-menu link with ?from=&to=, over a routed fake fetch that serves
// seeded rows filtered by the [from, to) each request asks for (the worker
// half is worker/jobs/test/ci-util-period.bh-9120-3.test.js).
//
// C1-C4 the CI screen. U1-U3 the UTIL screen. S1 the two report seams.
// H1 the pure helpers of src/lib/ci-util-period.js.
// Each test seeds its own rows; the clock is pinned (determinism lint).
import test from 'node:test';
import assert from 'node:assert/strict';
import { h, render as mount } from 'preact';
import { flush } from './helpers/settle.js';
import { installDom, routedFetch, all, fire } from './helpers/fake-dom.bh-5750.js';

const NOW = Date.parse('2026-10-20T12:00:00Z');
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
  scrollTo() {}, print() {},
  localStorage: { getItem: (k) => (store.has(k) ? store.get(k) : null), setItem: (k, v) => store.set(k, String(v)), removeItem: (k) => store.delete(k) },
  matchMedia: () => ({ matches: false, addEventListener() {}, removeEventListener() {} })
};

const { App } = await import('../src/app.js');
const { resetPeriodKnobs } = await import('../src/api.js');
const { REPORTS } = await import('../src/screens/period-report.d/index.js');
const CUP = await import('../src/lib/ci-util-period.js');

const FROM = '2026-10-01T00:00:00Z';
const TO = '2026-10-15T00:00:00Z';
const Q = `from=${FROM}&to=${TO}`;

// ------------------------------------------------------------ the fake worker

const inRange = (ts, sp) => {
  const f = sp.get('from');
  const t = sp.get('to') || new Date(NOW).toISOString().replace(/\.\d{3}Z$/, 'Z');
  return ts >= f && ts < t;
};
const prevOf = (sp) => {
  const f = Date.parse(sp.get('from'));
  const t = sp.get('to') ? Date.parse(sp.get('to')) : NOW;
  const iso = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, 'Z');
  return new URLSearchParams({ from: iso(f - (t - f)), to: sp.get('from') });
};
const daysOf = (sp) => {
  const out = [];
  const end = sp.get('to') ? Date.parse(sp.get('to')) : NOW;
  for (let ms = Date.parse(sp.get('from')); ms < end; ms += 86400e3) out.push(new Date(ms).toISOString().slice(0, 10));
  return out;
};
const seriesOf = (sp, rows, tsKey, valOf) => {
  if (!sp.get('series')) return null;
  const by = new Map();
  for (const r of rows) by.set(r[tsKey].slice(0, 10), (by.get(r[tsKey].slice(0, 10)) || 0) + valOf(r));
  return daysOf(sp).map((d) => ({ bucket: d, value: by.has(d) ? by.get(d) : null }));
};

function batchAnswer(seed, sp) {
  const pick = (s) => seed.filter((b) => inRange(b.completed_at, s) && (!sp.get('repo') || b.repo === sp.get('repo')));
  const totals = (rows) => ({ total: rows.length, billed_min: rows.reduce((a, r) => a + r.billed_min, 0),
    wall_s: rows.reduce((a, r) => a + r.wall_s, 0), failed: rows.filter((r) => r.conclusion === 'failure').length });
  const rows = pick(sp).sort((a, b) => (a.completed_at < b.completed_at ? 1 : -1));
  return { rows, as_of: 'x', truncated: false, next_cursor: null, range: { from: sp.get('from'), to: sp.get('to') },
    totals: totals(rows), previous: sp.get('compare') === '1' ? totals(pick(prevOf(sp))) : null,
    series: seriesOf(sp, rows, 'completed_at', (r) => r.billed_min), oldest: seed.map((b) => b.completed_at).sort()[0] || null };
}
function utilAnswer(seed, sp) {
  const V = ['starved', 'paused', 'blocked', 'saturated', 'busy', 'unknown'];
  const pick = (s) => seed.filter((x) => inRange(x.hour, s));
  const sums = (rows) => Object.fromEntries(V.map((v) => [v, rows.filter((r) => r.verdict === v).length]));
  const rows = pick(sp);
  const projects = [...new Set(rows.map((r) => r.project))].sort();
  return {
    rows: projects.map((p) => { const mine = rows.filter((r) => r.project === p); return { project: p, hours: mine.length, ...sums(mine) }; }),
    totals: { total: rows.length, ...sums(rows) },
    previous: sp.get('compare') === '1' ? { total: pick(prevOf(sp)).length, ...sums(pick(prevOf(sp))) } : null,
    series: seriesOf(sp, rows, 'hour', (r) => (['starved', 'paused', 'blocked'].includes(r.verdict) ? 1 : 0)),
    oldest: seed.map((x) => x.hour).sort()[0] || null, range: { from: sp.get('from'), to: sp.get('to') }, as_of: 'x'
  };
}

const BATCHES = [
  { run_id: 9001, repo: 'o/a', completed_at: '2026-09-30T23:00:00Z', billed_min: 40, wall_s: 600, conclusion: 'success' },
  { run_id: 9002, repo: 'o/a', completed_at: '2026-10-01T00:00:00Z', billed_min: 12, wall_s: 900, conclusion: 'success' },
  { run_id: 9003, repo: 'o/b', completed_at: '2026-10-14T23:59:59Z', billed_min: 8, wall_s: 300, conclusion: 'failure' },
  { run_id: 9004, repo: 'o/a', completed_at: '2026-10-15T00:00:00Z', billed_min: 70, wall_s: 600, conclusion: 'success' }
];
const SNAPS = [
  { project: 'alpha', hour: '2026-09-30T23:00:00Z', verdict: 'busy' },
  { project: 'alpha', hour: '2026-10-02T00:00:00Z', verdict: 'starved' },
  { project: 'alpha', hour: '2026-10-02T01:00:00Z', verdict: 'busy' },
  { project: 'bravo', hour: '2026-10-10T00:00:00Z', verdict: 'paused' },
  { project: 'charlie', hour: '2026-10-15T00:00:00Z', verdict: 'blocked' }
];

function appFetch({ batches = BATCHES, snaps = SNAPS, fail = null } = {}) {
  return routedFetch((u) => {
    const url = new URL(u, 'http://x');
    const sp = url.searchParams;
    if (fail && url.pathname === fail) return [503, { error: 'ci_batches unavailable' }];
    if (url.pathname === '/api/coord/period/knobs') return [200, { knobs: { default_preset: 'last_7_days', max_range_days: 366 } }];
    if (url.pathname === '/api/coord/ci-batches') return [200, sp.get('from') ? batchAnswer(batches, sp) : { rows: batches, as_of: 'x', truncated: false }];
    if (url.pathname === '/api/coord/ci-health') {
      const rows = [{ repo: 'o/in', metric: 'minutes', payload: { minutes_24h: 5 }, box: 'b', as_of: '2026-10-03T00:00:00Z' },
        { repo: 'o/out', metric: 'minutes', payload: { minutes_24h: 9 }, box: 'b', as_of: '2026-10-16T00:00:00Z' }];
      return [200, { rows: sp.get('from') ? rows.filter((r) => inRange(r.as_of, sp)) : rows, as_of: 'x', truncated: false }];
    }
    if (url.pathname === '/api/coord/queue-batch-minutes/daily') return [200, { days: [], as_of: 'x', truncated: false, totals: { total: 0 } }];
    if (url.pathname === '/api/coord/utilization') return [200, sp.get('from') ? utilAnswer(snaps, sp) : { rows: [], as_of: 'x' }];
    if (url.pathname.includes('flakes/quarantine')) return [200, { rows: [] }];
    if (url.pathname.includes('flakes')) return [200, { flakes: [] }];
    if (u.includes('/staff/roster')) return [200, { agents: [] }];
    if (u.includes('lanes')) return [200, { lanes: [] }];
    if (u.includes('burn')) return [200, { burn: [], days: 14 }];
    if (u.includes('flags')) return [200, { flags: [] }];
    return [200, {}];
  });
}

// ------------------------------------------------------------------ DOM bits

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
const reqs = (calls, p) => calls.map((c) => c.url).filter((u) => new URL(u, 'http://x').pathname === p);

async function viaMenu(label, start, opts, beforeClick) {
  setUrl(start);
  const calls = appFetch(opts);
  const el = mountInto(h(App));
  await flush();
  if (beforeClick) beforeClick();
  const nav = all(el).find((n) => n.localName === 'nav' && n.attrs.id === 'sidemenu');
  const a = byTag(nav, 'a').find((x) => x.textContent.trim() === label);
  assert.ok(a, `side menu link ${label}`);
  fire(a, 'click');
  await flush();
  return { el, calls };
}
// The PERIOD block of a screen: the section whose title starts with PERIOD ·.
const periodBlock = (el, title) => byCls(el, 'section').find((s) => text(s).includes(`PERIOD · ${title}`));

// ------------------------------------------------------------------------ CI

test('C1 CI from the side menu with ?from=&to=: every ranged read carries the range; only in-range batches render', async () => {
  const { el, calls } = await viaMenu('CI', `/costs?${Q}`);
  assert.equal(window.location.pathname, '/ci');
  assert.equal(params(window.location.search).from, FROM);
  assert.equal(params(window.location.search).to, TO);
  for (const p of ['/api/coord/ci-batches', '/api/coord/ci-health', '/api/coord/queue-batch-minutes/daily']) {
    const sent = reqs(calls, p);
    assert.ok(sent.length >= 1, `${p} was read`);
    for (const u of sent) {
      assert.equal(params(u).from, FROM, u);
      assert.equal(params(u).to, TO, u);
    }
  }
  assert.equal(params(reqs(calls, '/api/coord/ci-batches')[0]).series, 'day');
  // The unranged panels keep their own windows.
  for (const u of calls.map((c) => c.url).filter((x) => x.includes('/metrics/flakes'))) assert.equal(params(u).from, undefined, u);
  // The batch table: in-range runs only.
  assert.ok(link(el, '#9002') && link(el, '#9003'), 'the in-range batches');
  assert.ok(!link(el, '#9001') && !link(el, '#9004'), 'a batch outside [from, to) is not shown');
  // CI HEALTH: the in-range snapshot only.
  assert.ok(text(el).includes('o/in') && !text(el).includes('o/out'));
  const block = periodBlock(el, 'CI');
  assert.ok(block, 'the PERIOD · CI block');
  assert.equal(byCls(block, 'period-chart').length, 1, 'the chart');
  assert.match(text(block), /BATCHES\s*2/);
  assert.match(text(block), /BILLED\s*20/);
  const csv = link(block, 'Download CSV');
  assert.equal(new URL(csv.attrs.href, 'http://x').pathname, '/api/coord/ci-batches');
  assert.equal(params(csv.attrs.href).format, 'csv');
  assert.equal(params(csv.attrs.href).from, FROM);
  assert.equal(params(csv.attrs.href).to, TO);
  assert.ok(byCls(el, 'period-picker').length >= 1, 'the period picker');
  assert.match(text(el), /data from 2026-09-30/, 'the picker shows the oldest batch');
});

test('C2 the compare box puts a delta under each tile; Period report opens the CI seam in place', async () => {
  const { el, calls } = await viaMenu('CI', `/costs?${Q}`);
  // The menu link carries from/to only; the picker's compare box adds compare=1.
  const box = byCls(el, 'period-picker__compare')[0];
  assert.ok(box, 'the compare box');
  box.checked = true;
  fire(box, 'change');
  await flush();
  assert.equal(params(window.location.search).compare, '1');
  assert.ok(reqs(calls, '/api/coord/ci-batches').some((u) => params(u).compare === '1'), 'the ranged read asks for compare');
  const block = periodBlock(el, 'CI');
  // The previous period [2026-09-17, 2026-10-01) holds run 9001 only.
  assert.match(text(block), /BATCHES\s*2\s*\+1 vs previous period/);
  assert.match(text(block), /BILLED\s*20\s*min\s*−20 vs previous period/);
  assert.match(text(block), /FAILED\s*1\s*\+1 vs previous period/);
  assert.equal(byCls(block, 'period-tile__delta').length, CUP.CI_TILES.length);
  fire(link(block, 'Period report'), 'click');
  await flush();
  assert.equal(params(window.location.search).report, '1');
  assert.match(text(el), /PERIOD REPORT · CI/);
  const report = byCls(el, 'section').find((s) => text(s).includes('PERIOD REPORT · CI'));
  assert.ok(link(report, '9002'), 'the seam lists run 9002');
  assert.equal(link(report, '9002').attrs.href, '/ci?repo=o%2Fa');
});

test('C3 an empty period says "no data for this period" with no 0 tile; a failed read shows the ErrorBox', async () => {
  const { el } = await viaMenu('CI', `/costs?from=2026-06-01T00:00:00Z&to=2026-06-08T00:00:00Z`);
  const block = periodBlock(el, 'CI');
  assert.match(text(block), /no data for this period/);
  assert.doesNotMatch(text(block), /BATCHES\s*0/);
  assert.equal(byCls(block, 'stat').length, 0, 'no tiles');
  const { el: el2 } = await viaMenu('CI', `/costs?${Q}`, { fail: '/api/coord/ci-batches' });
  const b2 = periodBlock(el2, 'CI');
  assert.match(text(b2), /ci_batches unavailable/);
  assert.doesNotMatch(text(b2), /no data for this period/);
});

test('C4 a past range stops the ranged polls; an open range keeps them at 60000 ms', async () => {
  const real = globalThis.setTimeout;
  const count = async (start) => {
    let n = 0;
    globalThis.setTimeout = (fn, ms, ...a) => { if (ms === 60000) n++; return real(fn, ms, ...a); };
    try {
      // Count only what CI arms: the /costs start page has its own open-range
      // poll since BH-9305 (COSTS · IN PERIOD), which is not a CI read.
      await viaMenu('CI', start, undefined, () => { n = 0; });
      return n;
    } finally {
      globalThis.setTimeout = real;
      for (const r of mounted) mount(null, r);
      mounted.clear();
      resetPeriodKnobs();
    }
  };
  const past = await count(`/costs?${Q}`);
  const open = await count('/costs?from=2026-10-14T00:00:00Z');
  // ci-health, ci-batches and queue waste are the 3 ranged reads.
  assert.equal(open - past, 3, `open ${open}, past ${past}`);
});

// ---------------------------------------------------------------------- UTIL

test('U1 UTIL from the side menu: per-project period rows from in-range hours only; PROJECT links to /p/<project>', async () => {
  const { el, calls } = await viaMenu('UTIL', `/costs?${Q}`);
  assert.equal(window.location.pathname, '/utilization');
  const sent = reqs(calls, '/api/coord/utilization').filter((u) => params(u).from);
  assert.ok(sent.length >= 1);
  assert.equal(params(sent[0]).from, FROM);
  assert.equal(params(sent[0]).to, TO);
  const block = periodBlock(el, 'UTIL');
  assert.ok(block, 'the PERIOD · UTIL block');
  assert.ok(link(block, 'alpha') && link(block, 'bravo'), 'the in-range projects');
  assert.equal(link(block, 'alpha').attrs.href, '/p/alpha');
  assert.ok(!link(block, 'charlie'), 'an hour at exactly `to` is outside the period');
  const alphaRow = byTag(block, 'tr').find((tr) => text(tr).includes('alpha'));
  assert.deepEqual(byTag(alphaRow, 'td').map((td) => td.textContent.trim()).slice(1, 4), ['2', '1', '1']);
  assert.match(text(block), /PROJECT-HOURS\s*3/);
  assert.equal(byCls(block, 'period-chart').length, 1);
  assert.equal(params(link(block, 'Download CSV').attrs.href).format, 'csv');
  // The compare box: the previous period [2026-09-17, 2026-10-01) holds 1 hour.
  const box = byCls(el, 'period-picker__compare')[0];
  box.checked = true;
  fire(box, 'change');
  await flush();
  assert.match(text(periodBlock(el, 'UTIL')), /PROJECT-HOURS\s*3\s*\+2 vs previous period/);
});

test('U2 a range that starts before UTIL\'s oldest hour says "data from <oldest>"', async () => {
  const snaps = SNAPS.filter((s) => s.hour >= '2026-10-02');
  const { el } = await viaMenu('UTIL', `/costs?from=2026-09-01T00:00:00Z&to=${TO}`, { snaps });
  assert.match(text(el), /data from 2026-10-02; older hours were pruned by the UTIL retention window/);
  const { el: el2 } = await viaMenu('UTIL', `/costs?from=2026-10-05T00:00:00Z&to=${TO}`, { snaps });
  assert.doesNotMatch(text(el2), /older hours were pruned/);
});

test('U3 an empty UTIL period says "no data for this period"', async () => {
  const { el } = await viaMenu('UTIL', '/costs?from=2026-06-01T00:00:00Z&to=2026-06-08T00:00:00Z');
  const block = periodBlock(el, 'UTIL');
  assert.match(text(block), /no data for this period/);
  assert.equal(byCls(block, 'stat').length, 0);
});

// --------------------------------------------------------------------- seams

test('S1 REPORTS.ci and REPORTS.utilization are {title, load}; load reads its path and maps ids', async () => {
  const period = { from: FROM, to: TO, bucket: 'auto', compare: false };
  const cases = {
    ci: ['/api/coord/ci-batches', batchAnswer(BATCHES, new URLSearchParams({ from: FROM, to: TO, series: 'day' })), 'CI'],
    utilization: ['/api/coord/utilization', utilAnswer(SNAPS, new URLSearchParams({ from: FROM, to: TO, series: 'day' })), 'UTIL']
  };
  for (const [name, [p, body, title]] of Object.entries(cases)) {
    const seam = REPORTS[name];
    assert.equal(seam.title, title);
    const asked = [];
    const api = { periodGet: async (pp, q) => { asked.push([pp, q]); return body; } };
    const out = await seam.load(api, period, { report_top_rows: 1 });
    assert.equal(asked[0][0], p);
    assert.equal(asked[0][1].from, FROM);
    assert.equal(asked[0][1].keep.series, 'day');
    assert.deepEqual(out.totals, body.totals);
    assert.equal(out.series.length, 14);
    for (const c of out.columns) assert.ok(c in out.topRows[0], `${name}: column ${c}`);
    if (name === 'ci') {
      assert.equal(asked[0][1].keep.limit, 1);
      assert.deepEqual(out.topRows.map((r) => r.id), [9003, 9002]);
      assert.equal(out.rowHref(out.topRows[0]), '/ci?repo=o%2Fb');
    } else {
      assert.deepEqual(out.topRows.map((r) => r.id), ['alpha'], 'the most idle project, report_top_rows = 1');
      assert.equal(out.rowHref(out.topRows[0]), '/p/alpha');
    }
  }
});

// ------------------------------------------------------------------- helpers

test('H1 deltaTiles, deltaText and retentionNote', () => {
  const t = CUP.deltaTiles({ total: 5, billed_min: 10 }, { total: 7, billed_min: 10 }, CUP.CI_TILES.slice(0, 2));
  assert.deepEqual(t.map((x) => [x.key, x.value, x.delta]), [['total', 5, -2], ['billed_min', 10, 0]]);
  assert.equal(CUP.deltaText(t[0]), '−2 vs previous period');
  assert.equal(CUP.deltaText(t[1]), 'same as previous period');
  assert.equal(CUP.deltaTiles({ total: 1 }, null, CUP.CI_TILES)[0].delta, null);
  assert.equal(CUP.deltaText({ delta: null }), null);
  assert.equal(CUP.retentionNote({ from: '2026-09-01T00:00:00Z' }, '2026-10-02T00:00:00Z', 'x'), 'data from 2026-10-02; x');
  assert.equal(CUP.retentionNote({ from: '2026-10-03T00:00:00Z' }, '2026-10-02T00:00:00Z', 'x'), null);
  assert.equal(CUP.retentionNote({ from: '2026-09-01T00:00:00Z' }, null, 'x'), null);
});
