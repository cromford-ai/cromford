// BH-9305 (BH-9120.1): the COSTS period report seam and the printable
// /reports/period page.
//
// PR0 REPORTS.costs.load reads /api/coord/costs/period with limit =
//     mc.period.report_top_rows, sort cost_usd desc, and returns totals (with
//     `total`), series, at most report_top_rows topRows with ids, the columns
//     on each row and a ticket rowHref.
// PR1 the real App: COSTS reached from the side menu, its "Period report"
//     link opens /reports/period?screen=costs with the period; the page
//     renders the totals, the PeriodChart, the top rows (ticket links) and a
//     Print button that calls window.print; a back link returns to /costs with
//     the period; period-report.css holds @media print and main.js loads it.
//     With no `from`, the page uses the default period (useLogPeriod).
// PR2 a null seam (dora, set to null by the test: BH-11340 filled the last
//     one), screen=junk and no screen show "No period report for this screen
//     yet" and send no period read.
// Each test seeds its own rows; the clock is pinned (determinism lint).
import test from 'node:test';
import assert from 'node:assert/strict';

const NOW = Date.parse('2026-10-20T12:00:00Z');
Date.now = () => NOW;

const setUrl = (to) => {
  const u = new URL(to, 'http://console.test');
  Object.assign(window.location, { pathname: u.pathname, search: u.search, hash: u.hash });
};
const store = new Map();
let printed = 0;
globalThis.window = {
  location: { pathname: '/', search: '', hash: '' },
  dispatchEvent() { return true; }, addEventListener() {}, removeEventListener() {},
  history: { pushState(_s, _t, to) { setUrl(to); }, replaceState(_s, _t, to) { setUrl(to); } },
  scrollTo() {},
  print() { printed++; },
  localStorage: { getItem: (k) => (store.has(k) ? store.get(k) : null), setItem: (k, v) => store.set(k, String(v)), removeItem: (k) => store.delete(k) },
  matchMedia: () => ({ matches: false, addEventListener() {}, removeEventListener() {} })
};

const { REPORTS } = await import('../src/screens/period-report.d/index.js');

const FROM = '2026-10-01T00:00:00Z';
const TO = '2026-10-15T00:00:00Z';

// The worker route's answer shape (worker/jobs/src/routes/costs-period.js).
function costsAnswer(rows) {
  const sum = (k) => rows.reduce((a, r) => a + r[k], 0);
  return {
    range: { from: FROM, to: TO },
    totals: { calls: rows.length, usd: sum('cost_usd'), input_toks: sum('input_toks'), output_toks: sum('output_toks') },
    previous: null,
    series: [{ bucket: '2026-10-01', value: sum('cost_usd') }, { bucket: '2026-10-02', value: null }],
    bucket: 'day',
    oldest: FROM,
    rows,
    next_cursor: null,
    archive: 'unbound'
  };
}

const row = (i, ticket) => ({
  ts: `2026-10-0${1 + (i % 9)}T10:00:00Z`, box: `pr0-box-${i}`, row_hash: `h${i}`, project: 'cromford',
  ticket, run_id: `run-${i}`, stage: 'execute', model: 'm', input_toks: 100 * i, output_toks: 10 * i, cost_usd: 1.5 * i
});

test('PR0 REPORTS.costs.load reads the costs period route and returns totals, series and the top rows', async () => {
  const seam = REPORTS.costs;
  assert.ok(seam, 'REPORTS.costs is filled');
  assert.equal(seam.title, 'COSTS');
  const rows = Array.from({ length: 25 }, (_, i) => row(25 - i, i % 2 ? `BH-${9000 + i}` : null));
  const asked = [];
  const api = {
    periodGet: async (p, q) => {
      asked.push([p, q]);
      const limit = q.keep.limit;
      return costsAnswer(limit ? rows.slice(0, limit) : rows);
    }
  };
  const period = { from: FROM, to: TO, bucket: 'auto', compare: false };

  // The knob fallback: no knob row -> 20.
  const out = await seam.load(api, period, {});
  assert.equal(asked.length, 1);
  assert.equal(asked[0][0], '/api/coord/costs/period');
  assert.equal(asked[0][1].from, FROM);
  assert.equal(asked[0][1].to, TO);
  assert.equal(asked[0][1].keep.limit, 20);
  assert.equal(asked[0][1].keep.sort, 'cost_usd');
  assert.equal(asked[0][1].keep.dir, 'desc');
  assert.equal(asked[0][1].keep.series, 'day');
  assert.ok(out.topRows.length <= 20);
  assert.equal(out.topRows.length, 20);

  // totals: `total` is the key LogReportPanel reads for "no data".
  const sent = rows.slice(0, 20);
  assert.equal(out.totals.total, 20);
  assert.equal(out.totals.usd, sent.reduce((a, r) => a + r.cost_usd, 0));
  assert.equal(out.totals.input_toks, sent.reduce((a, r) => a + r.input_toks, 0));
  assert.equal(out.totals.output_toks, sent.reduce((a, r) => a + r.output_toks, 0));
  assert.deepEqual(out.series, costsAnswer(sent).series);

  // ids are box/row_hash, unique, and every column is on every row.
  assert.equal(out.topRows[0].id, `${sent[0].box}/${sent[0].row_hash}`);
  assert.equal(new Set(out.topRows.map((r) => r.id)).size, 20);
  assert.ok(Array.isArray(out.columns) && out.columns.length > 0);
  for (const r of out.topRows) for (const c of out.columns) assert.ok(c in r, `column ${c} on row ${r.id}`);
  assert.ok(out.columns.includes('cost_usd') && out.columns.includes('ticket'));

  // rowHref: a ticket row goes to /t/<ticket>; a row with no ticket goes to
  // the COSTS screen of the same period (the panel links every id cell).
  const withTicket = out.topRows.find((r) => r.ticket);
  assert.equal(out.rowHref(withTicket), `/t/${encodeURIComponent(withTicket.ticket)}`);
  const noTicket = out.topRows.find((r) => !r.ticket);
  const href = new URL(out.rowHref(noTicket), 'http://console.test');
  assert.equal(href.pathname, '/costs');
  assert.equal(href.searchParams.get('from'), FROM);
  assert.equal(href.searchParams.get('to'), TO);

  // The knob value rides as limit.
  asked.length = 0;
  const three = await seam.load(api, period, { report_top_rows: 3 });
  assert.equal(asked[0][1].keep.limit, 3);
  assert.equal(three.topRows.length, 3);
  assert.equal(three.totals.total, 3);
});

// ------------------------------------------------------------ the page

const { h, render: mount } = await import('preact');
const { readFileSync } = await import('node:fs');
const { flush } = await import('./helpers/settle.js');
const { installDom, routedFetch, all, fire } = await import('./helpers/fake-dom.bh-5750.js');
const { resetPeriodKnobs } = await import('../src/api.js');
const { App } = await import('../src/app.js');

const WQ = `from=${FROM}&to=${TO}`;
const mounted = new Set();
test.afterEach(() => { for (const r of mounted) mount(null, r); mounted.clear(); resetPeriodKnobs(); });
function mountApp() {
  const doc = installDom();
  const el = doc.createElement('div');
  mounted.add(el);
  mount(h(App), el);
  return el;
}
const byTag = (r, t) => all(r).filter((n) => n.localName === t);
const text = (r) => r.textContent.replace(/\s+/g, ' ');
const link = (r, label) => byTag(r, 'a').find((a) => a.textContent.trim() === label);
const params = (u) => Object.fromEntries(new URL(u, 'http://x').searchParams);
const reportOf = (el) => all(el).find((n) => n.nodeType === 1 && n.attrs && n.attrs['data-screen'] === 'period-report');
const periodReads = (calls) => calls.map((c) => c.url).filter((u) => u.startsWith('/api/coord/costs/period?'));

const PR_ROWS = [row(3, 'PR-3'), row(2, null), row(1, 'PR-1')];
function pageFetch() {
  return routedFetch((u) => {
    if (u.startsWith('/api/coord/costs/period?')) return [200, costsAnswer(PR_ROWS)];
    if (u.startsWith('/api/coord/period/knobs')) return [200, { knobs: { default_preset: 'last_7_days', report_top_rows: 20 } }];
    if (u.includes('cost-anchored')) return [200, { disabled: true, reason: 'off in this test' }];
    if (u === '/api/dash/costs') return [200, { window_days: 7, volume: [], readouts: [], gaps: [] }];
    if (u.includes('lanes')) return [200, { lanes: [] }];
    if (u.includes('burn')) return [200, { burn: [], days: 14 }];
    if (u.includes('flags')) return [200, { flags: [] }];
    return [200, {}];
  });
}

test('PR1: COSTS -> "Period report" opens a printable report of the same period', async () => {
  setUrl(`/nowhere?${WQ}`);
  const calls = pageFetch();
  const el = mountApp();
  await flush();
  // The existing entry point: the side menu, then the COSTS section's link.
  const nav = all(el).find((n) => n.localName === 'nav' && n.attrs.id === 'sidemenu');
  const costs = byTag(nav, 'a').find((x) => x.textContent.trim() === 'COSTS');
  assert.ok(costs, 'side menu link COSTS');
  fire(costs, 'click');
  await flush();
  const open = link(el, 'Period report');
  assert.ok(open, 'the Period report link on COSTS');
  fire(open, 'click');
  await flush();
  assert.equal(window.location.pathname, '/reports/period');
  assert.deepEqual(params(window.location.search), { screen: 'costs', from: FROM, to: TO });

  const page = reportOf(el);
  assert.ok(page, `the report page: ${text(el).slice(0, 300)}`);
  assert.match(text(page), /PERIOD REPORT · COSTS/);
  // The read the report sent carries the period, the top-rows knob and the sort.
  const sent = periodReads(calls).filter((u) => params(u).limit === '20');
  assert.ok(sent.length >= 1, 'the report read');
  assert.equal(params(sent[0]).from, FROM);
  assert.equal(params(sent[0]).to, TO);
  assert.equal(params(sent[0]).sort, 'cost_usd');
  // Totals, the chart and the top rows.
  const stats = all(page).filter((n) => n.nodeType === 1 && ((n.attrs && n.attrs.class) || '').split(/\s+/).includes('stat'));
  assert.ok(stats.length >= 4, 'a tile per total');
  assert.match(text(page), /TOTAL\s*3/i);
  assert.equal(byTag(page, 'svg').length, 1, 'the PeriodChart');
  for (const r of PR_ROWS) assert.ok(link(page, `${r.box}/${r.row_hash}`), `top row ${r.box}/${r.row_hash}`);
  assert.equal(link(page, 'pr0-box-3/h3').attrs.href, '/t/PR-3');
  // Print calls window.print.
  const print = byTag(page, 'button').find((b) => b.textContent.trim() === 'Print');
  assert.ok(print, 'a Print button');
  const before = printed;
  fire(print, 'click');
  assert.equal(printed, before + 1, 'Print calls window.print');
  // The back link returns to COSTS with the period.
  const back = byTag(page, 'a').find((a) => /^← COSTS/.test(a.textContent.trim()));
  assert.ok(back, 'a back link');
  assert.equal(new URL(back.attrs.href, 'http://x').pathname, '/costs');
  assert.deepEqual(params(back.attrs.href), { from: FROM, to: TO });

  // The print stylesheet exists and is loaded.
  const css = readFileSync(new URL('../src/period-report.css', import.meta.url), 'utf8');
  assert.match(css, /@media print/);
  assert.match(css, /#sidemenu/);
  assert.match(css, /\.topbar/);
  assert.match(css, /break-inside:\s*avoid/);
  const main = readFileSync(new URL('../src/main.js', import.meta.url), 'utf8');
  assert.match(main, /import '\.\/period-picker\.css';\nimport '\.\/period-report\.css';/);
});

test('PR1d: with no from, the page uses the default period', async () => {
  setUrl('/reports/period?screen=costs');
  const calls = pageFetch();
  const el = mountApp();
  await flush();
  const page = reportOf(el);
  assert.ok(page, 'the report page');
  const sent = periodReads(calls);
  assert.ok(sent.length >= 1, 'a period read');
  // last_7_days at the pinned clock: from is 7 days back.
  const from = Date.parse(params(sent[0]).from);
  assert.ok(Number.isFinite(from) && from < NOW && NOW - from <= 8 * 86400000, `from ${params(sent[0]).from}`);
  assert.match(text(page), /PERIOD REPORT · COSTS/);
});

test('PR2: a null seam, an unknown screen and no screen say "No period report for this screen yet"', async (t) => {
  // Every seam is filled since BH-11340, so the null seam is made here.
  const filled = REPORTS.dora;
  t.after(() => { REPORTS.dora = filled; });
  REPORTS.dora = null;
  for (const q of [`screen=dora&${WQ}`, `screen=junk&${WQ}`, WQ]) {
    setUrl(`/reports/period?${q}`);
    const calls = pageFetch();
    const el = mountApp();
    await flush();
    const page = reportOf(el);
    assert.ok(page, `the report page for ${q}`);
    assert.match(text(page), /No period report for this screen yet/, q);
    assert.equal(byTag(page, 'button').filter((b) => b.textContent.trim() === 'Print').length, 0, q);
    assert.equal(periodReads(calls).length, 0, `no period read for ${q}`);
    for (const r of mounted) mount(null, r);
    mounted.clear();
    resetPeriodKnobs();
  }
});
