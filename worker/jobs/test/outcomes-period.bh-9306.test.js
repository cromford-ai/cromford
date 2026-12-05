// BH-9306 (BH-9120.2): the four time-stamped OUTCOMES reads take a period.
//   GET /api/metrics/outcomes   (routes/outcomes.js, outcome_metrics.created_at)
//   GET /api/ledger             (routes/ledger.js list branch, ledgers.updated_at)
//   GET /api/metrics/pr-costs   (routes/cost.js, the merge time: ledgers kind=merge updated_at)
//   GET /api/metrics/burn       (routes/cost.js, burn_days.day, a UTC date)
// Driven through the REAL router (worker.fetch) over the node:sqlite D1, so
// the real SQL runs. Each test opens its own in-memory D1 and seeds its own
// rows. The assertions read rows, totals, CSV text and EXPLAIN QUERY PLAN lines.
//
// P1  refused params are a 400 after at most the settings read
// O*  outcomes   L*  ledger   C*  pr-costs   B*  burn
// N1  no range: the old SQL text, byte for byte, and the old answer keys
// E1  EXPLAIN QUERY PLAN at seeded volume, 30-day range: index, no full SCAN
// S1  10,000 seeded rows: one ranged answer is under 300 KB
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { capturingD1, plan } from './lib/d1-volume.bh-6727.js';

const SECRET = 'fixture-harness-secret';
const OCT = 'from=2026-10-01T00:00:00Z&to=2026-11-01T00:00:00Z';

async function get(DB, p) {
  const res = await worker.fetch(new Request(`https://jobs.test${p}`, {
    headers: { authorization: `Bearer ${SECRET}` },
  }), { DB, HARNESS_SECRET: SECRET });
  const text = await res.text();
  let body = null;
  try { body = JSON.parse(text); } catch { body = null; }
  return { status: res.status, body, text, type: res.headers.get('content-type') };
}

// ── seeds ─────────────────────────────────────────────────────────────────
const outcome = (db, repo, pr, o, at, evidence = 'ev') => db.prepare(
  'INSERT INTO outcome_metrics (repo, pr, outcome, day, evidence, repairs, created_at) VALUES (?,?,?,?,?,?,?)')
  .run(repo, pr, o, at.slice(0, 10), evidence, 0, at);
const ledger = (db, kind, key, status, at) => db.prepare(
  'INSERT INTO ledgers (kind, key, status, job_id, created_at, updated_at) VALUES (?,?,?,?,?,?)')
  .run(kind, key, status, `job-${key.slice(-4)}`, at, at);
const cost = (db, pr, usd, at = '2026-12-01T05:00:00Z') => db.prepare(
  'INSERT INTO pr_costs (pr_url, cost_usd, stage_breakdown, updated_at) VALUES (?,?,?,?)').run(pr, usd, 'execute:1', at);
const burn = (db, day, usd, calls = 10) => db.prepare(
  'INSERT INTO burn_days (day, api_calls, usd_equiv, peak_cache_read, updated_at) VALUES (?,?,?,?,?)')
  .run(day, calls, usd, 100, `${day}T23:00:00Z`);
const setting = (db, k, v) => db.prepare(
  "INSERT INTO settings (key,value,note,actor,updated_at) VALUES (?,?,'fixture','fixture','2026-11-26T00:00:00Z') ON CONFLICT(key) DO UPDATE SET value=excluded.value"
).run(k, v);
const pr = (n, repo = 'o/a') => `https://github.com/${repo}/pull/${n}`;
const csvLines = (text) => text.split('\r\n').filter((l) => l !== '');

const NODE_OK = (await openDb()) !== null;
const skip = !NODE_OK && 'node:sqlite is absent';

// ── P1 ────────────────────────────────────────────────────────────────────

test('P1 refused params are a 400 after at most the settings read; the fallbacks apply with no settings row', { skip }, async () => {
  const { db } = await openDb();
  const cases = [
    ['from=1', /from is not an ISO date/],
    [`from=${encodeURIComponent('2026-10-01;DROP')}`, /from is not an ISO date/],
    ['to=2026-10-08T00:00:00Z', /from is required when to is given/],
    ['from=2026-10-01T00:00:00Z&to=2026-10-01T00:00:00Z', /from must be before to/],
    // No settings row: PERIOD_FALLBACKS.max_range_days (366) applies.
    ['from=2025-01-01&to=2026-01-03', /range is over 366 days/],
    [`${OCT}&series=${encodeURIComponent("strftime('%s',x)")}`, /^series must be hour, day or week$/],
    [`${OCT}&compare=2`, /^compare must be 1$/],
    [`${OCT}&format=xml`, /^format must be csv$/],
    ['series=day', /^series needs a from\/to range$/],
    ['compare=1', /^compare needs a from\/to range$/],
    ['format=csv', /^format needs a from\/to range$/],
  ];
  const routes = {
    '/api/metrics/outcomes': cases,
    '/api/ledger?kind=merge&': [...cases,
      [`${OCT}&before=2026-10-20T00:00:00Z`, /^before and from\/to exclude each other$/]],
    '/api/metrics/pr-costs': cases,
    '/api/metrics/burn': [...cases, [`${OCT}&days=7`, /^days and from\/to exclude each other$/]],
  };
  for (const [route, list] of Object.entries(routes)) {
    for (const [qs, re] of list) {
      const p = route.endsWith('&') ? `${route}${qs}` : `${route}?${qs}`;
      const log = [];
      const r = await get(capturingD1(db, log), p);
      assert.equal(r.status, 400, `${p}: ${r.text}`);
      assert.match(r.body.error, re, p);
      assert.ok(log.every((s) => /FROM settings/.test(s.sql)), `${p}: a table read ran: ${log.map((s) => s.sql).join(' || ')}`);
      assert.ok(log.length <= 1, p);
    }
  }
  // A settings row moves the cap.
  setting(db, 'mc.period.max_range_days', '10');
  const r = await get(capturingD1(db, []), `/api/metrics/outcomes?${OCT}`);
  assert.equal(r.status, 400);
  assert.match(r.body.error, /range is over 10 days/);
});

// ── outcomes ──────────────────────────────────────────────────────────────

test('O1 outcomes range: only created_at in [from, to); totals count findings and distinct PRs that did not hold', { skip }, async () => {
  const { db } = await openDb();
  outcome(db, 'o/a', pr(1), 'reverted', '2026-09-30T23:59:59Z');
  outcome(db, 'o/a', pr(2), 'reverted', '2026-10-01T00:00:00Z');
  outcome(db, 'o/a', pr(2), 'reopened', '2026-10-05T00:00:00Z');
  outcome(db, 'o/b', pr(3, 'o/b'), 'merged_then_red', '2026-10-31T23:59:59Z');
  outcome(db, 'o/a', pr(4), 'reverted', '2026-11-01T00:00:00Z');
  const r = await get(capturingD1(db, []), `/api/metrics/outcomes?${OCT}`);
  assert.equal(r.status, 200, r.text);
  assert.deepEqual(r.body.outcomes.map((x) => `${x.pr.split('/').pop()}:${x.outcome}`), ['3:merged_then_red', '2:reopened', '2:reverted']);
  assert.deepEqual(r.body.totals, { total: 3, prs: 2, bad_prs: 1, reverted: 1, reopened: 1, merged_then_red: 1 });
  assert.equal(r.body.oldest, '2026-09-30T23:59:59Z');
  assert.deepEqual(r.body.range, { from: '2026-10-01T00:00:00Z', to: '2026-11-01T00:00:00Z' });
  assert.equal(r.body.previous, null);
  assert.equal(r.body.series, null);
});

test('O2 outcomes series=week starts on Monday, a gap is null; compare gives September in previous', { skip }, async () => {
  const { db } = await openDb();
  outcome(db, 'o/a', pr(1), 'reverted', '2026-09-10T00:00:00Z');
  outcome(db, 'o/a', pr(2), 'reverted', '2026-10-04T12:00:00Z'); // Sunday: week of Mon 2026-09-28
  outcome(db, 'o/a', pr(3), 'reverted', '2026-10-05T00:00:00Z'); // Monday
  outcome(db, 'o/a', pr(4), 'reopened', '2026-10-06T00:00:00Z');
  const r = await get(capturingD1(db, []), `/api/metrics/outcomes?${OCT}&series=week&compare=1`);
  assert.equal(r.status, 200, r.text);
  assert.deepEqual(r.body.series.slice(0, 3), [
    { bucket: '2026-09-28', value: 1 }, { bucket: '2026-10-05', value: 2 }, { bucket: '2026-10-12', value: null },
  ]);
  assert.equal(r.body.previous.total, 1);
  assert.equal(r.body.previous.reverted, 1);
  const d = await get(capturingD1(db, []), `/api/metrics/outcomes?${OCT}&series=day`);
  assert.equal(d.body.series.length, 31);
  assert.deepEqual(d.body.series.find((s) => s.bucket === '2026-10-04'), { bucket: '2026-10-04', value: 1 });
  assert.equal(d.body.series.find((s) => s.bucket === '2026-10-07').value, null);
});

test('O3 outcomes CSV: the header, then the JSON rows in order; csv_row_cap truncates', { skip }, async () => {
  const { db } = await openDb();
  for (let i = 1; i <= 5; i++) outcome(db, 'o/a', pr(i), 'reverted', `2026-10-0${i}T00:00:00Z`, i === 3 ? 'has, a comma' : 'ev');
  const j = await get(capturingD1(db, []), `/api/metrics/outcomes?${OCT}`);
  const c = await get(capturingD1(db, []), `/api/metrics/outcomes?${OCT}&format=csv`);
  assert.equal(c.status, 200);
  assert.match(c.type, /text\/csv/);
  const lines = csvLines(c.text);
  const cols = ['repo', 'pr', 'outcome', 'day', 'created_at', 'repairs', 'evidence'];
  assert.equal(lines[0], cols.join(','));
  assert.deepEqual(lines.slice(1).map((l) => l.split(',')[1]), j.body.outcomes.map((x) => x.pr));
  assert.ok(lines.includes(`o/a,${pr(3)},reverted,2026-10-03,2026-10-03T00:00:00Z,0,"has, a comma"`));
  setting(db, 'mc.period.csv_row_cap', '2');
  const t = csvLines((await get(capturingD1(db, []), `/api/metrics/outcomes?${OCT}&format=csv`)).text);
  assert.equal(t.length, 4);
  assert.equal(t[3], '# truncated at 2');
  assert.deepEqual(t.slice(1, 3).map((l) => l.split(',')[1]), j.body.outcomes.slice(0, 2).map((x) => x.pr));
});

// ── ledger ────────────────────────────────────────────────────────────────

test('L1 ledger kind=merge range: updated_at in [from, to), other kinds absent; totals; status filter; CSV', { skip }, async () => {
  const { db } = await openDb();
  ledger(db, 'merge', pr(1), 'merged', '2026-09-30T23:59:59Z');
  ledger(db, 'merge', pr(2), 'merged', '2026-10-01T00:00:00Z');
  ledger(db, 'merge', pr(3), 'parked', '2026-10-15T00:00:00Z');
  ledger(db, 'merge', pr(4), 'merged', '2026-11-01T00:00:00Z');
  ledger(db, 'deploy', 'o/a@abc', 'verified', '2026-10-10T00:00:00Z');
  const r = await get(capturingD1(db, []), `/api/ledger?kind=merge&${OCT}&compare=1`);
  assert.equal(r.status, 200, r.text);
  assert.deepEqual(r.body.ledgers.map((x) => x.key), [pr(3), pr(2)]);
  assert.deepEqual(r.body.totals, { total: 2, merged: 1 });
  assert.deepEqual(r.body.previous, { total: 1, merged: 1 });
  assert.equal(r.body.oldest, '2026-09-30T23:59:59Z');
  const s = await get(capturingD1(db, []), `/api/ledger?kind=merge&status=merged&${OCT}`);
  assert.deepEqual(s.body.ledgers.map((x) => x.key), [pr(2)]);
  assert.deepEqual(s.body.totals, { total: 1, merged: 1 });
  const c = csvLines((await get(capturingD1(db, []), `/api/ledger?kind=merge&${OCT}&format=csv`)).text);
  assert.equal(c[0], 'kind,key,status,job_id,actor,created_at,updated_at,detail');
  assert.deepEqual(c.slice(1).map((l) => l.split(',')[1]), [pr(3), pr(2)]);
});

// ── pr-costs ──────────────────────────────────────────────────────────────

test('C1 pr-costs range is the MERGE time, not the rollup stamp: only PRs merged in [from, to)', { skip }, async () => {
  const { db } = await openDb();
  // Every pr_costs row carries the last rollup's stamp (the rollup re-pushes
  // all of them), so the period is read off the merge ledger.
  ledger(db, 'merge', pr(1), 'merged', '2026-09-20T00:00:00Z');
  ledger(db, 'merge', pr(2), 'merged', '2026-10-02T00:00:00Z');
  ledger(db, 'merge', pr(3), 'merged', '2026-10-20T00:00:00Z');
  ledger(db, 'merge', pr(5), 'merged', '2026-10-21T00:00:00Z'); // merged, never priced
  ledger(db, 'migration', pr(4), 'applied', '2026-10-03T00:00:00Z'); // not a merge
  cost(db, pr(1), 9);
  cost(db, pr(2), 2.5);
  cost(db, pr(3), 4);
  cost(db, pr(4), 100);
  const r = await get(capturingD1(db, []), `/api/metrics/pr-costs?${OCT}&compare=1&series=day`);
  assert.equal(r.status, 200, r.text);
  assert.deepEqual(r.body.pr_costs.map((x) => [x.pr_url, x.cost_usd, x.merged_at]),
    [[pr(3), 4, '2026-10-20T00:00:00Z'], [pr(2), 2.5, '2026-10-02T00:00:00Z']]);
  assert.deepEqual(r.body.totals, { total: 2, cost_usd: 6.5 });
  assert.deepEqual(r.body.previous, { total: 1, cost_usd: 9 });
  assert.equal(r.body.oldest, '2026-09-20T00:00:00Z');
  assert.equal(r.body.series.find((x) => x.bucket === '2026-10-20').value, 4);
  assert.equal(r.body.series.find((x) => x.bucket === '2026-10-21').value, null);
  const c = csvLines((await get(capturingD1(db, []), `/api/metrics/pr-costs?${OCT}&format=csv`)).text);
  assert.equal(c[0], 'pr_url,cost_usd,merged_at,input_toks,output_toks,cache_read,cache_write,auth_account,stage_breakdown,updated_at');
  assert.deepEqual(c.slice(1).map((l) => l.split(',').slice(0, 3).join(',')),
    [`${pr(3)},4,2026-10-20T00:00:00Z`, `${pr(2)},2.5,2026-10-02T00:00:00Z`]);
});

// ── burn ──────────────────────────────────────────────────────────────────

test('B1 burn range by UTC day: from day in, to day out; an open "today" range holds today\'s row', { skip }, async () => {
  const { db } = await openDb();
  burn(db, '2026-09-30', 1);
  burn(db, '2026-10-01', 2);
  burn(db, '2026-10-31', 3);
  burn(db, '2026-11-01', 4);
  const r = await get(capturingD1(db, []), `/api/metrics/burn?${OCT}&compare=1&series=week`);
  assert.equal(r.status, 200, r.text);
  assert.deepEqual(r.body.burn_days.map((x) => x.day), ['2026-10-31', '2026-10-01']);
  assert.deepEqual(r.body.totals, { total: 2, usd_equiv: 5, api_calls: 20 });
  assert.deepEqual(r.body.previous, { total: 1, usd_equiv: 1, api_calls: 10 });
  assert.equal(r.body.oldest, '2026-09-30');
  assert.deepEqual(r.body.series[0], { bucket: '2026-09-28', value: 2 });
  // A sub-day range ("today" up to noon): `to` minus 1 ms is still that day,
  // so the day's row is in. A range that ends at 00:00Z of a day leaves it out.
  const t = await get(capturingD1(db, []), '/api/metrics/burn?from=2026-10-31T00:00:00Z&to=2026-10-31T12:00:00Z');
  assert.equal(t.status, 200, t.text);
  assert.deepEqual(t.body.burn_days.map((x) => x.day), ['2026-10-31']);
  const c = csvLines((await get(capturingD1(db, []), `/api/metrics/burn?${OCT}&format=csv`)).text);
  assert.equal(c[0], 'day,usd_equiv,api_calls,fresh_in,output,cache_read,cache_write,peak_cache_read,avg_cache_read');
  assert.deepEqual(c.slice(1).map((l) => l.split(',')[0]), ['2026-10-31', '2026-10-01']);
});

// ── N1 ────────────────────────────────────────────────────────────────────

test('N1 no range: each GET sends the old SQL text byte for byte and answers the old keys', { skip }, async () => {
  const { db } = await openDb();
  outcome(db, 'o/a', pr(1), 'reverted', '2026-10-02T00:00:00Z');
  ledger(db, 'merge', pr(1), 'merged', '2026-10-02T00:00:00Z');
  cost(db, pr(1), 3);
  burn(db, '2026-10-02', 2);
  const cases = [
    ['/api/metrics/outcomes?limit=500', ['SELECT * FROM outcome_metrics ORDER BY created_at DESC LIMIT 500'], ['as_of', 'outcomes']],
    ['/api/ledger?kind=merge&limit=500', ['SELECT * FROM ledgers WHERE kind=?1 ORDER BY updated_at DESC, key DESC LIMIT 500'], ['as_of', 'ledgers']],
    ['/api/ledger?kind=merge&before=2026-10-03T00:00:00Z', ['SELECT * FROM ledgers WHERE kind=?1 AND updated_at<?2 ORDER BY updated_at DESC, key DESC LIMIT 200'], ['as_of', 'ledgers']],
    ['/api/metrics/pr-costs?limit=500', ['SELECT * FROM pr_costs ORDER BY cost_usd DESC LIMIT 500'], ['as_of', 'pr_costs']],
    ['/api/metrics/burn?days=90', ['SELECT * FROM burn_days ORDER BY day DESC LIMIT 90'], ['as_of', 'burn_days']],
  ];
  for (const [p, sql, keys] of cases) {
    const log = [];
    const r = await get(capturingD1(db, log), p);
    assert.equal(r.status, 200, `${p}: ${r.text}`);
    assert.deepEqual(log.map((s) => s.sql.replace(/\s+/g, ' ').trim()), sql, p);
    assert.deepEqual(Object.keys(r.body).sort(), keys, p);
  }
});

// ── E1 / S1 ───────────────────────────────────────────────────────────────

const E_NOW = Date.parse('2026-11-30T00:00:00Z');
const iso = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, 'Z');
const at = (i, n, days) => iso(E_NOW - Math.floor(((n - 1 - i) / n) * days * 86400e3));
const N = 10000;

async function volumeDb() {
  const { db } = await openDb();
  db.exec('BEGIN');
  for (let i = 0; i < N; i++) {
    const repo = `o/r${i % 7}`;
    const url = pr(i + 1, repo);
    outcome(db, repo, url, ['reverted', 'reopened', 'merged_then_red'][i % 3], at(i, N, 365), `evidence for ${i}`);
    ledger(db, 'merge', url, i % 5 ? 'merged' : 'parked', at(i, N, 365));
    ledger(db, i % 2 ? 'pr_state' : 'deploy', `k-${i}`, 'open', at(i, N, 365));
    cost(db, url, (i % 40) + 0.25);
  }
  for (let d = 0; d < 400; d++) burn(db, iso(E_NOW - d * 86400e3).slice(0, 10), d % 9);
  db.exec('COMMIT');
  db.exec('ANALYZE');
  return db;
}

test('E1 EXPLAIN at seeded volume, 30-day range: every statement uses an index, no full SCAN, no CORRELATED, <= 6 statements', { skip }, async () => {
  const db = await volumeDb();
  const range = `from=${iso(E_NOW - 30 * 86400e3)}&to=${iso(E_NOW)}`;
  const TABLES = ['outcome_metrics', 'ledgers', 'pr_costs', 'burn_days', 'l', 'p'];
  const checks = [
    ['/api/metrics/outcomes', `?${range}&series=day&compare=1&limit=500`, 'outcome_metrics'],
    ['/api/metrics/outcomes', `?${range}&format=csv`, 'outcome_metrics'],
    ['/api/ledger', `?kind=merge&${range}&series=day&compare=1&limit=500`, 'ledgers'],
    ['/api/ledger', `?kind=merge&status=merged&${range}&compare=1`, 'ledgers'],
    ['/api/ledger', `?kind=merge&${range}&format=csv`, 'ledgers'],
    // pr-costs leads with the merge ledger (alias l), then pr_costs by its key.
    ['/api/metrics/pr-costs', `?${range}&series=day&compare=1&limit=500`, 'l'],
    ['/api/metrics/pr-costs', `?${range}&format=csv`, 'l'],
    ['/api/metrics/burn', `?${range}&series=day&compare=1`, 'burn_days'],
    ['/api/metrics/burn', `?${range}&format=csv`, 'burn_days'],
  ];
  for (const [route, qs, lead] of checks) {
    const log = [];
    const r = await get(capturingD1(db, log), `${route}${qs}`);
    assert.equal(r.status, 200, `${route}${qs}: ${r.text.slice(0, 200)}`);
    assert.ok(log.length <= 6, `${route}${qs}: ${log.length} statements`);
    const reads = log.filter((s) => !/FROM settings/.test(s.sql));
    assert.ok(reads.length >= 1, `${route}${qs}: no table read`);
    for (const s of reads) {
      const lines = plan(db, s.sql, ...s.binds);
      const label = `${route}${qs}: ${s.sql} => ${lines.join(' | ')}`;
      assert.ok(!lines.some((l) => TABLES.some((tb) => new RegExp(`^SCAN ${tb}\\b`).test(l))), `full scan: ${label}`);
      assert.ok(!lines.some((l) => /CORRELATED/.test(l)), `correlated: ${label}`);
      assert.ok(lines.some((l) => /USING (COVERING )?(INDEX|PRIMARY KEY|INTEGER PRIMARY KEY)/.test(l)), `no index: ${label}`);
      assert.ok(lines.some((l) => new RegExp(`^SEARCH ${lead}\\b`).test(l)) || /MIN\(/.test(s.sql), `${lead} leads: ${label}`);
    }
    if (!/format/.test(qs)) {
      const page = reads[0];
      console.log(`E1 ${route} page plan: ${plan(db, page.sql, ...page.binds).join(' | ')}`);
    }
  }
});

test('S1 10,000 seeded rows: each ranged JSON answer at limit 500 is under 300 KB', { skip }, async () => {
  const db = await volumeDb();
  const range = `from=${iso(E_NOW - 365 * 86400e3)}&to=${iso(E_NOW)}&series=week&compare=1`;
  for (const p of [`/api/metrics/outcomes?${range}&limit=500`, `/api/ledger?kind=merge&${range}&limit=500`,
    `/api/metrics/pr-costs?${range}&limit=500`, `/api/metrics/burn?${range}`]) {
    const r = await get(capturingD1(db, []), p);
    assert.equal(r.status, 200, p);
    assert.ok(r.body.totals && r.body.totals.total > 0, `${p}: a ranged answer with totals`);
    const kb = Buffer.byteLength(r.text) / 1024;
    console.log(`S1 ${p.split('?')[0]}: ${kb.toFixed(1)} KB`);
    assert.ok(kb < 300, `${p}: ${kb} KB`);
  }
});
