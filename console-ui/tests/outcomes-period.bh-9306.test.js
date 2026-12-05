// BH-9306 (BH-9120.2): the OUTCOMES screen follows the period.
//
// F1-F4 drive the REAL Pages function (functions/api/outcomes/[[path]].js)
// over a fake harness-jobs that answers each read from seeded rows filtered by
// the [from, to) it was sent (the worker half and its real SQL are
// worker/jobs/test/outcomes-period.bh-9306.test.js).
// A1-A6 drive the REAL App: OUTCOMES is opened from its side-menu link, and
// the browser's /api/outcomes/summary read goes through that same function,
// so the screen renders what the function makes of the jobs answers.
// S1 the outcomes report seam.
// Each test seeds its own rows; the clock is pinned (determinism lint).
import test from 'node:test';
import assert from 'node:assert/strict';
import { h, render as mount } from 'preact';
import { flush } from './helpers/settle.js';
import { installDom, all, fire } from './helpers/fake-dom.bh-5750.js';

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
const { onRequest } = await import('../functions/api/outcomes/[[path]].js');

const FROM = '2026-10-01T00:00:00Z';
const TO = '2026-10-15T00:00:00Z';
const Q = `from=${FROM}&to=${TO}`;
const pr = (n, repo = 'o/a') => `https://github.com/${repo}/pull/${n}`;

// ------------------------------------------------------------ seeded rows

const SEED = {
  merges: [
    { kind: 'merge', key: pr(1), status: 'merged', job_id: 'build-1', created_at: '2026-09-30T23:00:00Z', updated_at: '2026-09-30T23:00:00Z' },
    { kind: 'merge', key: pr(2), status: 'merged', job_id: 'build-2', created_at: '2026-10-02T00:00:00Z', updated_at: '2026-10-02T00:00:00Z' },
    { kind: 'merge', key: pr(3, 'o/b'), status: 'merged', job_id: 'build-3', created_at: '2026-10-10T00:00:00Z', updated_at: '2026-10-10T00:00:00Z' },
    { kind: 'merge', key: pr(4), status: 'merged', job_id: 'build-4', created_at: '2026-10-15T00:00:00Z', updated_at: '2026-10-15T00:00:00Z' }
  ],
  outcomes: [
    { repo: 'o/a', pr: pr(1), outcome: 'reopened', day: '2026-09-25', evidence: 'reopened by hand', created_at: '2026-09-25T00:00:00Z' },
    { repo: 'o/a', pr: pr(2), outcome: 'reverted', day: '2026-10-05', evidence: 'revert commit abc', created_at: '2026-10-05T00:00:00Z' },
    { repo: 'o/a', pr: pr(4), outcome: 'reverted', day: '2026-10-16', evidence: 'revert commit def', created_at: '2026-10-16T00:00:00Z' }
  ],
  // The rollup stamp is the same on every row; the period is the merge time.
  pr_costs: [
    { pr_url: pr(1), cost_usd: 9, stage_breakdown: 'execute:9', updated_at: '2026-10-20T05:00:00Z' },
    { pr_url: pr(2), cost_usd: 3.5, stage_breakdown: 'execute:3.5', updated_at: '2026-10-20T05:00:00Z' },
    { pr_url: pr(3, 'o/b'), cost_usd: 1.25, stage_breakdown: 'execute:1.25', updated_at: '2026-10-20T05:00:00Z' },
    { pr_url: pr(4), cost_usd: 7, stage_breakdown: 'execute:7', updated_at: '2026-10-20T05:00:00Z' }
  ],
  burn_days: [
    { day: '2026-09-30', usd_equiv: 5, api_calls: 50, peak_cache_read: 10 },
    { day: '2026-10-01', usd_equiv: 2, api_calls: 20, peak_cache_read: 10 },
    { day: '2026-10-14', usd_equiv: 3, api_calls: 30, peak_cache_read: 10 },
    { day: '2026-10-15', usd_equiv: 8, api_calls: 80, peak_cache_read: 10 }
  ],
  gates: [{ repo: 'o/a', tightened: 0, rate: 0.1, bad: 1, merges: 10, tighten_rate: 0.2, clear_rate: 0.1, min_merges: 2, threshold_scope: '*', window_days: 14, decision: 'clear', evidence: 'x', updated_at: '2026-10-20T00:00:00Z' }]
};

// ------------------------------------------------------------ the fake jobs worker

const iso = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, 'Z');
const prevOf = (r) => ({ from: iso(2 * Date.parse(r.from) - Date.parse(r.to)), to: r.from });
const dayKeys = (r) => {
  const out = [];
  for (let ms = Date.parse(r.from); ms < Date.parse(r.to); ms += 86400e3) out.push(iso(ms).slice(0, 10));
  return out;
};
// One table's ranged answer, in the worker's shape (lib/outcomes-period.js).
function ranged(seed, sp, { rowsKey, ts, totals, value, old = ts }) {
  const r = { from: sp.get('from'), to: sp.get('to') || iso(NOW) };
  const pick = (w) => seed.filter((x) => ts(x) >= w.from && ts(x) < w.to);
  const rows = pick(r).sort((a, b) => (ts(a) < ts(b) ? 1 : -1));
  let series = null;
  if (sp.get('series')) {
    const by = new Map();
    for (const x of rows) by.set(ts(x).slice(0, 10), (by.get(ts(x).slice(0, 10)) || 0) + value(x));
    series = dayKeys(r).map((d) => ({ bucket: d, value: by.has(d) ? by.get(d) : null }));
  }
  return {
    [rowsKey]: rows, as_of: iso(NOW), range: r, totals: totals(rows),
    previous: sp.get('compare') === '1' ? totals(pick(prevOf(r))) : null,
    series, oldest: seed.map(old).sort()[0] || null
  };
}
const mergedAt = (seed) => new Map(seed.merges.map((m) => [m.key, m.updated_at]));
function jobsAnswer(seed, path, sp, knobs) {
  if (path === '/api/period/knobs') return [200, { knobs }];
  if (path === '/api/review-gate') return [200, { gates: seed.gates, thresholds: [{ scope: '*', tighten_rate: 0.2 }] }];
  const has = sp.has('from');
  if (path === '/api/metrics/outcomes') {
    if (!has) return [200, { outcomes: seed.outcomes, as_of: 'x' }];
    return [200, ranged(seed.outcomes, sp, {
      rowsKey: 'outcomes', ts: (x) => x.created_at, value: () => 1,
      totals: (rows) => ({
        total: rows.length, prs: new Set(rows.map((x) => x.pr)).size,
        bad_prs: new Set(rows.filter((x) => x.outcome !== 'merged_then_red').map((x) => x.pr)).size,
        reverted: rows.filter((x) => x.outcome === 'reverted').length,
        reopened: rows.filter((x) => x.outcome === 'reopened').length,
        merged_then_red: rows.filter((x) => x.outcome === 'merged_then_red').length
      })
    })];
  }
  if (path === '/api/ledger') {
    if (!has) return [200, { ledgers: seed.merges, as_of: 'x' }];
    return [200, ranged(seed.merges, sp, {
      rowsKey: 'ledgers', ts: (x) => x.updated_at, value: () => 1,
      totals: (rows) => ({ total: rows.length, merged: rows.filter((x) => x.status === 'merged').length })
    })];
  }
  if (path === '/api/metrics/pr-costs') {
    if (!has) return [200, { pr_costs: seed.pr_costs, as_of: 'x' }];
    const at = mergedAt(seed);
    const rows = seed.pr_costs.filter((c) => at.has(c.pr_url)).map((c) => ({ ...c, merged_at: at.get(c.pr_url) }));
    return [200, ranged(rows, sp, {
      rowsKey: 'pr_costs', ts: (x) => x.merged_at, value: (x) => x.cost_usd,
      totals: (rs) => ({ total: rs.length, cost_usd: rs.reduce((a, x) => a + x.cost_usd, 0) })
    })];
  }
  if (path === '/api/metrics/burn') {
    if (!has) return [200, { burn_days: seed.burn_days, as_of: 'x' }];
    return [200, ranged(seed.burn_days, sp, {
      rowsKey: 'burn_days', ts: (x) => `${x.day}T00:00:00Z`, old: (x) => x.day, value: (x) => x.usd_equiv,
      totals: (rows) => ({ total: rows.length, usd_equiv: rows.reduce((a, x) => a + x.usd_equiv, 0), api_calls: rows.reduce((a, x) => a + x.api_calls, 0) })
    })];
  }
  return [404, { error: 'not found' }];
}

const jsonRes = (status, body) => new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json' } });

// One fetch for the whole stack: the console worker's session probe, the
// harness-jobs reads (from SEED), the Pages function itself for the
// browser's /api/outcomes/summary, and the App's other reads.
let cookieN = 0;
function installFetch({ seed = SEED, knobs = { max_range_days: 366, csv_row_cap: 100000, max_buckets: 2000 }, csv = null, fail = null } = {}) {
  const calls = [];
  const cookie = `dash=t${cookieN++}`;
  globalThis.fetch = async (url, init = {}) => {
    const u = String(url);
    calls.push({ url: u, init });
    const parsed = new URL(u, 'http://console.test');
    if (u.startsWith('https://harness-console')) return new Response('', { status: 200 });
    if (u.startsWith('https://harness-jobs')) {
      if (csv && parsed.searchParams.get('format') === 'csv') {
        return new Response(csv, { status: 200, headers: { 'content-type': 'text/csv; charset=utf-8' } });
      }
      if (fail === parsed.pathname) return jsonRes(503, { error: 'D1 overloaded' });
      const [status, body] = jobsAnswer(seed, parsed.pathname, parsed.searchParams, knobs);
      // The worker's page cap: `limit` rows, newest first; totals count them all.
      const lim = Number(parsed.searchParams.get('limit'));
      if (lim && status === 200) for (const k of ['outcomes', 'ledgers', 'pr_costs']) if (body[k]) body[k] = body[k].slice(0, lim);
      return jsonRes(status, body);
    }
    if (parsed.pathname.startsWith('/api/outcomes/')) {
      return onRequest({ request: new Request(`https://console.test${parsed.pathname}${parsed.search}`, { headers: { cookie } }), env: { HARNESS_SECRET: 's' } });
    }
    if (parsed.pathname === '/api/coord/period/knobs') return jsonRes(200, { knobs: { default_preset: 'last_7_days' } });
    if (u.includes('/staff/roster')) return jsonRes(200, { agents: [] });
    if (u.includes('lanes')) return jsonRes(200, { lanes: [] });
    if (u.includes('burn')) return jsonRes(200, { burn: [], days: 14 });
    if (u.includes('flags')) return jsonRes(200, { flags: [] });
    return jsonRes(200, {});
  };
  return { calls, cookie };
}
const jobsCalls = (calls) => calls.map((c) => c.url).filter((u) => u.startsWith('https://harness-jobs'));
const jobsPath = (calls, p) => jobsCalls(calls).filter((u) => new URL(u).pathname === p);
const params = (u) => Object.fromEntries(new URL(u, 'http://x').searchParams);
const fnReq = (qs, cookie) => onRequest({
  request: new Request(`https://console.test/api/outcomes/summary${qs ? `?${qs}` : ''}`, { headers: { cookie } }),
  env: { HARNESS_SECRET: 's' }
});

// ------------------------------------------------------------ the function

test('F1 ?from=&to= reaches the 4 time-stamped reads with the same range; review-gate stays unranged', async () => {
  const { calls, cookie } = installFetch();
  const res = await fnReq(`${Q}&series=day&compare=1`, cookie);
  assert.equal(res.status, 200);
  const body = await res.json();
  for (const p of ['/api/metrics/outcomes', '/api/ledger', '/api/metrics/pr-costs', '/api/metrics/burn']) {
    const sent = jobsPath(calls, p);
    assert.equal(sent.length, 1, p);
    const q = params(sent[0]);
    assert.equal(q.from, FROM, p);
    assert.equal(q.to, TO, p);
    assert.equal(q.series, 'day', p);
    assert.equal(q.compare, '1', p);
    assert.equal(q.days, undefined, `${p}: no days window beside a range`);
  }
  assert.equal(params(jobsPath(calls, '/api/ledger')[0]).kind, 'merge');
  const gate = jobsPath(calls, '/api/review-gate');
  assert.equal(gate.length, 1);
  assert.deepEqual(params(gate[0]), {}, 'review_gate is current state: no range');
  assert.deepEqual(body.range, { from: FROM, to: TO });
  assert.deepEqual(body.merges.map((m) => m.key), [pr(3, 'o/b'), pr(2)]);
  assert.deepEqual(body.totals.merges, { total: 2, merged: 2 });
  assert.deepEqual(body.previous.merges, { total: 1, merged: 1 });
  assert.deepEqual(body.totals.pr_costs, { total: 2, cost_usd: 4.75 });
  assert.equal(body.oldest.burn_days, '2026-09-30');
  assert.equal(body.series.outcomes.length, 14);
  assert.deepEqual(body.degraded, []);
});

test('F2 a bad range or param is a 400 before any harness-jobs table read', async () => {
  const cases = [
    ['from=1', /from is not an ISO date/],
    [`from=${encodeURIComponent('2026-10-01;DROP')}`, /from is not an ISO date/],
    ['to=2026-10-08T00:00:00Z', /from is required when to is given/],
    ['from=2025-01-01&to=2026-01-03', /range is over 366 days/],
    [`${Q}&series=${encodeURIComponent("strftime('%s',x)")}`, /series must be/],
    [`${Q}&compare=2`, /compare must be 1/],
    [`${Q}&format=csv&table=jobs`, /table must be one of/],
    [`${Q}&format=xml&table=outcomes`, /format must be csv/],
    ['format=csv&table=outcomes', /needs a from\/to range/]
  ];
  for (const [qs, re] of cases) {
    const { calls, cookie } = installFetch();
    const res = await fnReq(qs, cookie);
    assert.equal(res.status, 400, qs);
    assert.match((await res.json()).error, re, qs);
    const reads = jobsCalls(calls).filter((u) => !u.includes('/api/period/knobs'));
    assert.deepEqual(reads, [], `${qs}: a jobs read ran`);
  }
  // The knob row moves the cap.
  const { cookie } = installFetch({ knobs: { max_range_days: 10 } });
  const res = await fnReq(Q, cookie);
  assert.equal(res.status, 400);
  assert.match((await res.json()).error, /range is over 10 days/);
});

test('F3 format=csv&table=burn_days proxies one jobs CSV as text/csv', async () => {
  const csv = 'day,usd_equiv\r\n2026-10-14,3\r\n';
  const { calls, cookie } = installFetch({ csv });
  const res = await fnReq(`${Q}&format=csv&table=burn_days`, cookie);
  assert.equal(res.status, 200);
  assert.match(res.headers.get('content-type'), /text\/csv/);
  assert.match(res.headers.get('content-disposition') || '', /attachment/);
  assert.equal(await res.text(), csv);
  const sent = jobsCalls(calls).filter((u) => !u.includes('/api/period/knobs'));
  assert.equal(sent.length, 1);
  assert.equal(new URL(sent[0]).pathname, '/api/metrics/burn');
  assert.equal(params(sent[0]).format, 'csv');
  assert.equal(params(sent[0]).from, FROM);
});

test('F4 no range param: the five reads and the answer keys are today\'s', async () => {
  const { calls, cookie } = installFetch();
  const res = await fnReq('', cookie);
  const body = await res.json();
  assert.deepEqual(jobsCalls(calls).map((u) => new URL(u).pathname + new URL(u).search), [
    '/api/metrics/outcomes?limit=500', '/api/ledger?kind=merge&limit=500', '/api/metrics/pr-costs?limit=500',
    '/api/metrics/burn?days=90', '/api/review-gate'
  ]);
  assert.deepEqual(Object.keys(body).sort(), ['as_of', 'burn_days', 'degraded', 'gates', 'merges', 'outcomes', 'pr_costs', 'thresholds']);
});

// ------------------------------------------------------------ DOM bits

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
const links = (r, label) => byTag(r, 'a').filter((a) => a.textContent.trim() === label);
const link = (r, label) => links(r, label)[0];
const section = (el, title) => byCls(el, 'section').find((s) => text(s).includes(title));
const summaryReads = (calls) => calls.map((c) => c.url).filter((u) => new URL(u, 'http://x').pathname === '/api/outcomes/summary');

async function viaMenu(start, opts) {
  setUrl(start);
  const { calls } = installFetch(opts);
  const el = mountInto(h(App));
  await flush();
  const nav = all(el).find((n) => n.localName === 'nav' && n.attrs.id === 'sidemenu');
  const a = byTag(nav, 'a').find((x) => x.textContent.trim() === 'OUTCOMES');
  assert.ok(a, 'side menu link OUTCOMES');
  fire(a, 'click');
  await flush();
  return { el, calls };
}

// ------------------------------------------------------------ the screen

test('A1 OUTCOMES from the side menu with ?from=&to=: the summary read carries the range; only in-range rows render', async () => {
  const { el, calls } = await viaMenu(`/costs?${Q}`);
  assert.equal(window.location.pathname, '/outcomes');
  const sent = summaryReads(calls);
  assert.ok(sent.length >= 1, 'the summary was read');
  for (const u of sent) {
    assert.equal(params(u).from, FROM, u);
    assert.equal(params(u).to, TO, u);
    assert.equal(params(u).series, 'day', u);
  }
  // Per repo: pr 2 (o/a) and pr 3 (o/b) merged in the period; pr 1 and pr 4 did not.
  const perRepo = section(el, 'PER REPO');
  assert.ok(link(perRepo, 'o/a') && link(perRepo, 'o/b'));
  const oa = byTag(perRepo, 'tr').find((tr) => text(tr).includes('o/a'));
  assert.equal(byTag(oa, 'td')[1].textContent.trim(), '1', 'o/a merged 1 in the period');
  // What came back: the finding of 2026-10-05 only.
  const back = section(el, 'WHAT CAME BACK');
  assert.ok(link(back, 'a #2'), 'the in-range finding');
  assert.ok(!link(back, 'a #1') && !link(back, 'a #4'), 'findings outside [from, to) are absent');
  // The landings' costs: pr 2 and pr 3, by merge time.
  const costs = section(el, 'WHAT THE LANDINGS COST');
  assert.ok(link(costs, 'a #2') && link(costs, 'b #3'));
  assert.ok(!link(costs, 'a #1') && !link(costs, 'a #4'));
  // The burn: 2026-10-01 and 2026-10-14 only, in weeks of 09-28 and 10-12.
  const burn = section(el, 'WEEKLY BURN');
  assert.match(text(burn), /2026-09-28/);
  assert.match(text(burn), /2026-10-12/);
  assert.doesNotMatch(text(burn), /2026-10-15|\$8\.00/);
  // The period block: server totals.
  const block = section(el, 'PERIOD · OUTCOMES');
  assert.ok(block, 'the PERIOD · OUTCOMES block');
  assert.match(text(block), /MERGED\s*2/);
  assert.match(text(block), /FINDINGS\s*1/);
  assert.match(text(block), /DID NOT HOLD\s*1/);
  assert.equal(byCls(block, 'period-chart').length, 2, 'the findings chart and the burn chart');
  assert.ok(byCls(el, 'period-picker').length >= 1, 'the period picker');
  assert.match(text(el), /data from 2026-09-25/, 'oldest = the oldest row of the four tables');
  assert.doesNotMatch(text(el), /LAST 14D/, 'the day chips gave way to the picker');
});

test('A2 the compare box adds compare=1 and a delta under each period tile', async () => {
  const { el, calls } = await viaMenu(`/costs?${Q}`);
  const box = byCls(el, 'period-picker__compare')[0];
  assert.ok(box, 'the compare box');
  box.checked = true;
  fire(box, 'change');
  await flush();
  assert.equal(params(window.location.search).compare, '1');
  assert.ok(summaryReads(calls).some((u) => params(u).compare === '1'));
  const block = section(el, 'PERIOD · OUTCOMES');
  // Previous period [2026-09-17, 2026-10-01): merge 1, finding 1 (reopened).
  assert.match(text(block), /MERGED\s*2\s*\+1 vs previous period/);
  assert.match(text(block), /FINDINGS\s*1\s*same as previous period/);
  assert.ok(byCls(block, 'period-tile__delta').length >= 4);
});

test('A3 an empty period says "no data for this period", with no 0 tile and no "0 merged" line', async () => {
  const { el } = await viaMenu('/costs?from=2026-06-01T00:00:00Z&to=2026-06-08T00:00:00Z');
  const block = section(el, 'PERIOD · OUTCOMES');
  assert.match(text(block), /no data for this period/);
  assert.equal(byCls(block, 'stat').length, 0, 'no tiles');
  assert.doesNotMatch(text(el), /\b0 merged\b/);
  assert.doesNotMatch(text(el), /MERGED · PERIOD\s*0/);
});

test('A4 a repo link keeps from/to; one "Download CSV" per ranged table with its table and the range', async () => {
  const { el } = await viaMenu(`/costs?${Q}`);
  const repo = link(section(el, 'PER REPO'), 'o/b');
  const href = new URL(repo.attrs.href, 'http://x');
  assert.equal(href.pathname, '/outcomes');
  assert.deepEqual([href.searchParams.get('repo'), href.searchParams.get('from'), href.searchParams.get('to')], ['o/b', FROM, TO]);
  fire(repo, 'click');
  await flush();
  assert.equal(params(window.location.search).from, FROM, 'the repo filter keeps the period');
  assert.ok(!link(section(el, 'PER REPO'), 'o/a'), 'filtered to o/b');
  const csv = links(el, 'Download CSV');
  assert.equal(csv.length, 4);
  assert.deepEqual(csv.map((a) => params(a.attrs.href).table).sort(), ['burn_days', 'merges', 'outcomes', 'pr_costs']);
  for (const a of csv) {
    assert.equal(new URL(a.attrs.href, 'http://x').pathname, '/api/outcomes/summary');
    assert.equal(params(a.attrs.href).format, 'csv');
    assert.equal(params(a.attrs.href).from, FROM);
    assert.equal(params(a.attrs.href).to, TO);
  }
});

test('A5 Period report opens the OUTCOMES seam in place with the findings', async () => {
  const { el } = await viaMenu(`/costs?${Q}`);
  fire(link(section(el, 'PERIOD · OUTCOMES'), 'Period report'), 'click');
  await flush();
  assert.equal(params(window.location.search).report, '1');
  const panel = section(el, 'PERIOD REPORT · OUTCOMES');
  assert.ok(panel, 'the report panel');
  assert.match(text(panel), /FINDINGS\s*1/);
  const row = byTag(panel, 'a').find((a) => a.textContent.includes('#2'));
  assert.ok(row, 'the finding of pr 2');
  const href = new URL(row.attrs.href, 'http://x');
  assert.equal(href.searchParams.get('repo'), 'o/a');
  assert.equal(href.searchParams.get('from'), FROM);
});

test('A6 an old ?days=30 link reads the last 30 days', async () => {
  setUrl('/outcomes?days=30');
  const { calls } = installFetch();
  mountInto(h(App));
  await flush();
  const sent = summaryReads(calls);
  assert.ok(sent.length >= 1);
  assert.equal(params(sent[0]).from, '2026-09-21T00:00:00Z');
  assert.equal(params(sent[0]).to, undefined, 'an open range: until now');
});

test('A7 a failed table read leaves its tile out (never a 0); a capped page says it shows the newest rows only', async () => {
  const { el } = await viaMenu(`/costs?${Q}`, { fail: '/api/metrics/pr-costs' });
  assert.match(text(el), /pr_costs: http 503/, 'the degraded banner names the read');
  const block = section(el, 'PERIOD · OUTCOMES');
  assert.match(text(block), /MERGED\s*2/);
  assert.doesNotMatch(text(block), /LANDING COST/, 'no tile for the table that was not read');
  assert.match(text(block), /BURN/);
  // 520 more merges in the period: the page holds 500 of 522.
  const many = Array.from({ length: 520 }, (_, i) => ({
    kind: 'merge', key: pr(1000 + i, 'o/c'), status: 'merged', job_id: null,
    created_at: '2026-10-03T00:00:00Z', updated_at: `2026-10-03T00:${String(Math.floor(i / 60)).padStart(2, '0')}:${String(i % 60).padStart(2, '0')}Z`
  }));
  const { el: el2 } = await viaMenu(`/costs?${Q}`, { seed: { ...SEED, merges: [...SEED.merges, ...many] } });
  assert.match(text(el2), /newest rows only: merges 500 of 522/);
  assert.match(text(section(el2, 'PERIOD · OUTCOMES')), /MERGED\s*522/, 'the tile counts every merge of the period');
  const { el: el3 } = await viaMenu(`/costs?${Q}`);
  assert.doesNotMatch(text(el3), /newest rows only/);
});

// ------------------------------------------------------------ the seam

test('S1 REPORTS.outcomes is {title, load}; load reads the summary with compare and lists the findings', async () => {
  const seam = REPORTS.outcomes;
  assert.ok(seam, 'the outcomes seam is filled');
  assert.equal(seam.title, 'OUTCOMES');
  const { cookie } = installFetch();
  const body = await (await fnReq(`${Q}&series=day&compare=1`, cookie)).json();
  const asked = [];
  const api = { periodGet: async (p, q) => { asked.push([p, q]); return body; } };
  const period = { from: FROM, to: TO, bucket: 'auto', compare: false };
  const out = await seam.load(api, period, { report_top_rows: 5 });
  assert.equal(asked[0][0], '/api/outcomes/summary');
  assert.equal(asked[0][1].from, FROM);
  assert.equal(asked[0][1].compare, true);
  assert.equal(asked[0][1].keep.series, 'day');
  assert.equal(out.totals.findings, 1);
  assert.equal(out.totals.merged, 2);
  assert.ok(out.totals.total > 0);
  assert.equal(out.series.length, 14);
  assert.equal(out.topRows.length, 1);
  for (const c of out.columns) assert.ok(c in out.topRows[0], `column ${c}`);
  assert.match(out.rowHref(out.topRows[0]), /^\/outcomes\?repo=o%2Fa&from=/);
});
