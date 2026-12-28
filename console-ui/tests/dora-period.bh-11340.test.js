// BH-11340 (the DORA part of #9306): the DORA screen reads a period.
//
// UI-D* the real App: DORA reached from its side-menu link (Reports > DORA)
//       and opened by URL, over a routed fetch. The worker answer is a
//       fixture in the shape of GET /api/metrics/dora's range path
//       (worker/jobs/test/dora-period.bh-11340.test.js drives the real route).
// SR1   the period-report seam period-report.d/dora.js.
// L*    the pure helpers of src/lib/dora.js.
// The clock is pinned (determinism lint); each test mounts its own tree.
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

const { REPORTS } = await import('../src/screens/period-report.d/index.js');
const { App } = await import('../src/app.js');
const { resetPeriodKnobs } = await import('../src/api.js');
const L = await import('../src/lib/dora.js');

const OCT = { from: '2026-10-01T00:00:00Z', to: '2026-11-01T00:00:00Z' };
const WEEK = { from: '2026-10-01T00:00:00Z', to: '2026-10-08T00:00:00Z', bucket: 'auto', compare: false };
const WQ = 'from=2026-10-01T00:00:00Z&to=2026-10-08T00:00:00Z';
const DORA = '/api/coord/metrics/dora';

// ── fixtures in the worker's range-path shape ─────────────────────────────
const PRU = (n) => `https://github.com/o/r1/pull/${n}`;
const slow = (project, n, lead) => ({
  pr: PRU(n), repo: 'o/r1', number: n, project, merged_at: '2026-10-03T00:00:00Z', deployed_at: null,
  job_id: `job-${n}`, ticket_id: `T-${n}`, lead_s: lead, lead_basis: 'job_created', lead_end: 'merged', approval_to_merge_s: null
});
const proj = (name, merged, slowest = []) => ({
  project: name, repos: ['o/r1'], merged,
  lead_time: { p50_s: 3600, p90_s: 7200, n: merged, from_job_n: merged, from_pr_seen_n: 0, unattributed_n: 0, to_deploy_n: 0, to_merge_n: merged, deploy_verified: false, evidence: 'jobs.created_at' },
  deployment_frequency: { per_day: 0.1, count: merged, days: 7, merges: merged, failed_departures: 0, deploy_verified: false, evidence: 'ledgers(kind=merge)' },
  change_failure: { rate: 0, bad: 0, merges: merged, main_red: 0, evidence: 'outcome_metrics' },
  time_to_restore: { p50_s: null, p90_s: null, n: 0, unrestored: 0 },
  merge_lane: { p50_s: null, p90_s: null, n: 0 },
  slowest
});
const series = (buckets, vals) => {
  const s = (v) => buckets.map((b, i) => ({ bucket: b, value: v[i] ?? null }));
  return { merges: s(vals), lead_time_p50_s: s(vals.map((v) => (v ? 3600 : null))), change_failure_rate: s(vals.map((v) => (v ? 0 : null))), time_to_restore_p50_s: s([]) };
};
const payload = ({ projects = [], merged = 0, bad = 0, range = WEEK, buckets = ['2026-10-01'], vals = [] } = {}) => ({
  window: { days: 7, since: range.from, project: null },
  projects,
  totals: { merged, projects: projects.length, lead_time: { p50_s: merged ? 3600 : null, p90_s: merged ? 7200 : null, n: merged }, merge_lane: { p50_s: null, p90_s: null, n: 0 }, deploys_per_day: merged / 7, departures: 0, departures_per_day: 0, failed_departures: 0, change_failure_rate: merged ? bad / merged : null, bad },
  gaps: [{ metric: 'lead time (to deploy) + deployment frequency', missing: 'x', why: 'y', would_need: 'z' }],
  range: { from: range.from, to: range.to }, oldest: '2026-03-01T08:00:00Z',
  series: series(buckets, vals),
  as_of: '2026-11-14T15:20:00Z'
});

function appFetch(extra) {
  return routedFetch((u) => {
    const hit = extra(u);
    if (hit) return hit;
    if (u.startsWith('/api/coord/period/knobs')) return [200, { knobs: { default_preset: 'last_7_days', report_top_rows: 20 } }];
    if (u.includes('/staff/roster')) return [200, { agents: [] }];
    return [200, {}];
  });
}

const mounted = new Set();
test.afterEach(() => { for (const r of mounted) mount(null, r); mounted.clear(); resetPeriodKnobs(); });
function mountInto(vnode) {
  const doc = installDom();
  const el = doc.createElement('div');
  mounted.add(el);
  mount(vnode, el);
  return el;
}
const byTag = (r, t) => all(r).filter((n) => n.localName === t);
const cls = (n) => ((n.attrs && n.attrs.class) || '').split(/\s+/).filter(Boolean);
const byCls = (r, c) => all(r).filter((n) => n.nodeType === 1 && cls(n).includes(c));
const text = (r) => r.textContent.replace(/\s+/g, ' ');
const link = (r, label) => byTag(r, 'a').find((a) => a.textContent.trim() === label);
const params = (u) => Object.fromEntries(new URL(u, 'http://x').searchParams);
const doraCalls = (calls) => calls.map((c) => c.url).filter((u) => u.startsWith(`${DORA}?`) || u === DORA);
const statTile = (el, re) => byCls(el, 'stat').find((s) => re.test(text(byCls(s, 'stat__label')[0] || s)));

async function openAt(url, extra) {
  setUrl(url);
  const calls = appFetch(extra);
  const el = mountInto(h(App));
  await flush();
  return { el, calls };
}

// ── UI ────────────────────────────────────────────────────────────────────

test('UI-D1 Reports > DORA from the side menu keeps ?from=&to=; the read sends them with series=day; only in-range rows render', async () => {
  setUrl(`/nowhere?from=${OCT.from}&to=${OCT.to}`);
  const calls = appFetch((u) => {
    if (!u.startsWith(`${DORA}?`)) return null;
    return params(u).from === OCT.from
      ? [200, payload({ projects: [proj('p-in', 2, [slow('p-in', 7, 9000)])], merged: 2, range: OCT })]
      : [200, payload({ projects: [proj('p-out', 4)], merged: 4 })];
  });
  const el = mountInto(h(App));
  await flush();
  const nav = all(el).find((n) => n.localName === 'nav' && n.attrs.id === 'sidemenu');
  const a = byTag(nav, 'a').find((x) => x.textContent.trim() === 'DORA');
  assert.ok(a, 'the DORA side-menu link');
  fire(a, 'click');
  await flush();
  assert.equal(window.location.pathname, '/dora');
  assert.equal(params(window.location.search).from, OCT.from);
  const sent = doraCalls(calls);
  assert.ok(sent.length >= 1, 'a dora read');
  assert.deepEqual(params(sent[0]), { from: OCT.from, to: OCT.to, series: 'day' });
  const rows = byTag(el, 'tr').filter((tr) => byTag(tr, 'td').length > 0);
  assert.ok(rows.some((tr) => link(tr, 'p-in')), 'the in-range project row is in the rendered table');
  assert.ok(!link(el, 'p-out'), 'no row of another period');
  assert.match(text(el), /2026-10-01 to 2026-11-01/, 'the copy names the period');
  assert.equal(byCls(el, 'period-picker').length >= 1, true, 'the period picker');
  assert.match(text(el), /data from 2026-03-01/, 'the picker shows oldest');
  assert.equal(byCls(el, 'period-chart').length, 4, 'four charts');
});

test('UI-D2 an empty period says "no data for this period" and shows no 0 MERGED tile', async () => {
  const { el } = await openAt(`/dora?${WQ}`, (u) => (u.startsWith(`${DORA}?`) ? [200, payload({ merged: 0 })] : null));
  assert.match(text(el), /no data for this period/);
  assert.equal(statTile(el, /^MERGED/), undefined, 'no MERGED tile');
});

test('UI-D3 a failed read shows the ErrorBox', async () => {
  const { el } = await openAt(`/dora?${WQ}`, (u) => (u.startsWith(`${DORA}?`) ? [500, { error: 'dora boom' }] : null));
  assert.match(text(el), /could not load/);
  assert.ok(byTag(el, 'button').some((b) => b.textContent.trim() === 'RETRY'), 'a RETRY button');
  assert.doesNotMatch(text(el), /no data for this period/);
});

test('UI-D4 compare=1: two reads start, the second on the previous period; the MERGED tile shows the delta', async () => {
  const { el, calls } = await openAt(`/dora?${WQ}&compare=1`, (u) => {
    if (!u.startsWith(`${DORA}?`)) return null;
    const p = params(u);
    if (p.from === WEEK.from) return [200, payload({ projects: [proj('p1', 5)], merged: 5 })];
    if (p.from === '2026-09-24T00:00:00Z') return [200, payload({ projects: [proj('p1', 3)], merged: 3, range: { from: '2026-09-24T00:00:00Z', to: WEEK.from } })];
    return [404, {}];
  });
  const sent = doraCalls(calls).map(params);
  assert.ok(sent.some((p) => p.from === WEEK.from && p.series === 'day'), 'the period read');
  const prev = sent.find((p) => p.from === '2026-09-24T00:00:00Z');
  assert.ok(prev, 'the previous-period read');
  assert.equal(prev.to, WEEK.from);
  assert.equal(prev.series, undefined, 'the compare read asks no series');
  const tile = statTile(el, /^MERGED/);
  assert.ok(tile, 'a MERGED tile');
  assert.match(text(tile), /\+2/);
});

test('UI-D5 Download CSV is the same read with format=csv; Period report opens the DORA panel in place', async () => {
  const { el, calls } = await openAt(`/dora?${WQ}&project=p1`, (u) => {
    if (!u.startsWith(`${DORA}?`)) return null;
    return [200, payload({ projects: [proj('p1', 2, [slow('p1', 3, 500), slow('p1', 4, 900)])], merged: 2 })];
  });
  const csv = link(el, 'Download CSV');
  assert.ok(csv, 'a Download CSV link');
  assert.ok('download' in csv.attrs, 'a[download]');
  assert.equal(new URL(csv.attrs.href, 'http://x').pathname, DORA);
  assert.deepEqual(params(csv.attrs.href), { project: 'p1', from: WEEK.from, to: WEEK.to, format: 'csv' });
  const before = doraCalls(calls).length;
  fire(link(el, 'Period report'), 'click');
  await flush();
  assert.equal(params(window.location.search).report, '1');
  assert.match(text(el), /PERIOD REPORT · DORA/);
  assert.ok(doraCalls(calls).length > before, 'the seam read the route');
  // The report's top rows: slowest first, the first column links to the project.
  const panel = byCls(el, 'section').find((s) => /PERIOD REPORT · DORA/.test(text(s))) || el;
  const projLinks = byTag(panel, 'a').filter((a) => a.attrs.href === '/p/p1');
  assert.ok(projLinks.length >= 1, 'a top row links to its project');
});

test('UI-D6 a legacy /dora?days=30 reads from 30 days before now; a closed range does not poll, an open one does', async () => {  // determinism: ok Date.now is pinned to NOW at the top of this file
  const delays = [];
  const realSet = globalThis.setTimeout;
  globalThis.setTimeout = (fn, ms, ...rest) => { delays.push(ms); return realSet(fn, ms, ...rest); };
  try {
    const { calls } = await openAt('/dora?days=30', (u) => (u.startsWith(`${DORA}?`) ? [200, payload({ merged: 1, projects: [proj('p1', 1)] })] : null));  // determinism: ok Date.now is pinned to NOW at the top of this file
    const sent = doraCalls(calls).map(params);
    assert.ok(sent.length >= 1);
    assert.equal(sent[0].from, '2026-10-15T15:20:00Z');
    assert.equal(sent[0].to, undefined, 'an open range');
    const openPolls = delays.filter((d) => d === 60000).length;
    for (const r of mounted) mount(null, r);
    mounted.clear();
    delays.length = 0;
    await openAt(`/dora?${WQ}`, (u) => (u.startsWith(`${DORA}?`) ? [200, payload({ merged: 1, projects: [proj('p1', 1)] })] : null));
    const closedPolls = delays.filter((d) => d === 60000).length;
    assert.ok(openPolls > closedPolls, `open range polls (${openPolls}) and a closed one does not (${closedPolls})`);
  } finally {
    globalThis.setTimeout = realSet;
  }
});

// Opens `url`, then runs the 60 s poll `polls` times with the clock 61 s further
// each time. Returns the DORA reads and whether the page fell back to loading.
async function pollAt(url, polls) {
  const timers = [];
  const realSet = globalThis.setTimeout, realNow = Date.now;
  let blanked = false, hold = null;
  globalThis.setTimeout = (fn, ms, ...rest) => { if (ms === 60000) { timers.push(fn); return 0; } return realSet(fn, ms, ...rest); };
  try {
    let now = NOW;
    Date.now = () => now;
    const { el, calls } = await openAt(url, (u) => (u.startsWith(`${DORA}?`)
      ? [200, payload({ merged: 5, projects: [proj('p1', 5)] })] : null));
    assert.ok(statTile(el, /^MERGED/), 'the first read rendered');
    for (let i = 0; i < polls; i++) {
      now += 61000;
      const due = timers.splice(0);
      assert.ok(due.length >= 1, 'a 60 s poll is armed');
      const obs = () => { if (/…/.test(text(statTile(el, /^MERGED/) || el))) blanked = true; };
      hold = setInterval(obs, 0);
      for (const fn of due) fn();
      await flush();
      clearInterval(hold);
      obs();
    }
    return { sent: doraCalls(calls).map(params), blanked };
  } finally {
    clearInterval(hold);
    globalThis.setTimeout = realSet;
    Date.now = realNow;
  }
}

test('UI-D7 /dora?days=30 keeps its `from` across the 60 s poll, so the page never blanks', async () => {  // determinism: ok Date.now is pinned and moved by the test
  const { sent, blanked } = await pollAt('/dora?days=30', 3);  // determinism: ok Date.now is pinned and moved by the test
  assert.deepEqual([...new Set(sent.map((p) => p.from))], ['2026-10-15T15:20:00Z']);
  assert.equal(sent.length, 4, 'one read, then one per poll: no extra read from a moved `from`');
  assert.equal(blanked, false);
});

test('UI-D8 compare on an open range keeps its previous period across the poll', async () => {
  const { sent } = await pollAt('/dora?from=2026-11-10T00:00:00Z&compare=1', 3);
  const prev = sent.filter((p) => p.from !== '2026-11-10T00:00:00Z');
  assert.equal(prev.length, 1, 'the previous period is read once');
  assert.equal(prev[0].to, '2026-11-10T00:00:00Z');
});

test('UI-D9 a picked project keeps every project chip, while it loads and after', async () => {
  const { el } = await openAt(`/dora?${WQ}`, (u) => {
    if (!u.startsWith(`${DORA}?`)) return null;
    const one = params(u).project;
    const projects = [proj('p1', 2), proj('p2', 3)].filter((p) => !one || p.project === one);
    return [200, { ...payload({ projects, merged: 5 }), project_names: ['p1', 'p2'] }];
  });
  const chips = () => byCls(el, 'tab').map((c) => c.textContent.trim()).filter((t) => /^(ALL PROJECTS|p\d)$/.test(t));
  assert.deepEqual(chips(), ['ALL PROJECTS', 'p1', 'p2']);
  // Hold the filtered read open, so the page is seen while it loads.
  const realFetch = globalThis.fetch;
  let release;
  const held = new Promise((res) => { release = res; });
  globalThis.fetch = async (u, init) => { if (params(String(u)).project === 'p1') await held; return realFetch(u, init); };
  fire(byCls(el, 'tab').find((c) => c.textContent.trim() === 'p1'), 'click');
  await flush();
  assert.match(text(statTile(el, /^MERGED/)), /…/, 'the filtered read is still open');
  const during = chips();
  release();
  await flush();
  assert.equal(params(window.location.search).project, 'p1');
  assert.deepEqual(during, ['ALL PROJECTS', 'p1', 'p2']);
  assert.deepEqual(chips(), ['ALL PROJECTS', 'p1', 'p2']);
  assert.ok(!byTag(el, 'tr').some((tr) => link(tr, 'p2')), 'the table is the picked project');
});

// ── SR1 the seam ──────────────────────────────────────────────────────────

test('SR1 REPORTS.dora reads the dora route with series; totals, top rows by lead time, project links', async () => {
  const asked = [];
  const body = payload({
    projects: [proj('p1', 2, [slow('p1', 1, 100), slow('p1', 2, 900)]), proj('p2', 1, [slow('p2', 3, 500)]),
      proj(null, 1, [slow(null, 4, 700)])],
    merged: 4, bad: 1, vals: [4]
  });
  const api = { periodGet: async (p, q) => { asked.push([p, q]); return body; } };
  const seam = REPORTS.dora;
  assert.equal(seam.title, 'DORA');
  const out = await seam.load(api, WEEK, { report_top_rows: 2 });
  assert.equal(asked.length, 1);
  assert.equal(asked[0][0], DORA);
  assert.equal(asked[0][1].from, WEEK.from);
  assert.equal(asked[0][1].to, WEEK.to);
  assert.equal(asked[0][1].keep.series, 'day');
  assert.deepEqual(out.totals, { total: 4, merged: 4, failed_changes: 1, departures: 0 });
  assert.deepEqual(out.series, body.series.merges);
  assert.deepEqual(out.columns, ['project', 'pr', 'lead_s', 'merged_at']);
  assert.deepEqual(out.topRows.map((r) => r.lead_s), [900, 700]);
  for (const r of out.topRows) for (const c of out.columns) assert.ok(c in r, c);
  assert.equal(out.rowHref(out.topRows[0]), '/p/p1');
  assert.equal(out.rowHref(out.topRows[1]), '/dora', 'an unattributed row opens DORA');
  // No knob: the documented fallback of mc.period.report_top_rows (20).
  const all4 = await seam.load(api, WEEK);
  assert.equal(all4.topRows.length, 4);
});

test('SR2 the report takes the worker\'s `slowest` over all projects, not the per-project top 10', async () => {
  const many = Array.from({ length: 15 }, (_, i) => slow('p1', 100 + i, 9000 - i));
  const body = { ...payload({ projects: [proj('p1', 15, many.slice(0, 10)), proj('p2', 1, [slow('p2', 3, 5)])], merged: 16 }), slowest: many };
  const out = await REPORTS.dora.load({ periodGet: async () => body }, WEEK, { report_top_rows: 12 });
  assert.deepEqual(out.topRows.map((r) => r.lead_s), many.slice(0, 12).map((r) => r.lead_s));
});

// ── L* pure helpers ───────────────────────────────────────────────────────

test('L1 doraDelta, legacyDaysPeriod and doraSeriesCharts', () => {
  assert.equal(L.doraDelta(5, 3), 2);
  assert.equal(L.doraDelta(0.1, 0.25), -0.15);
  for (const [a, b] of [[null, 1], [1, null], [undefined, 1], [1, NaN]]) assert.equal(L.doraDelta(a, b), null);
  assert.deepEqual(L.legacyDaysPeriod('30', NOW), { from: '2026-10-15T15:20:00Z', to: null, bucket: 'auto', compare: false });
  for (const bad of [null, '', '0', '91', 'x', '7.5']) assert.equal(L.legacyDaysPeriod(bad, NOW), null, String(bad));
  const charts = L.doraSeriesCharts(series(['a', 'b'], [2, null]));
  assert.deepEqual(charts.map((c) => c.key), ['merges', 'lead_time_p50_s', 'change_failure_rate', 'time_to_restore_p50_s']);
  assert.equal(charts[0].series[1].value, null);
  assert.equal(charts[1].format(3600), '1h');
  assert.deepEqual(L.doraSeriesCharts(null).map((c) => c.series), [[], [], [], []]);
});
