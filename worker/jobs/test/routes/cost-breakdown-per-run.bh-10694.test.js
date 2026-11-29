// BH-10694: GET /api/metrics/cost-breakdown gains the 4 token sums on every
// group and on total, and the parameter per=run_id: one grouped read by
// project, stage and run_id over the hot store and the archive, merged per run,
// THEN one row per project and stage with the per-run median and p90.
//
// Every case drives the REAL worker.fetch over node:sqlite D1 stores built
// from the composed schema. Each test opens its own stores (no shared data),
// and the clock is pinned.
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../../src/index.js';
import { perRunSummary } from '../../src/routes/cost-breakdown.js';
import { openDb, d1 } from '../lib/d1-sqlite.bh-1030.js';

const SECRET = 'test-secret-fixture-bh-10694';
const NOW_MS = Date.parse('2099-06-15T12:00:00Z');
const DAY = 86400e3;
const iso = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, 'Z');
const ago = (days, h = 0) => iso(NOW_MS - days * DAY + h * 3600e3);
const SINCE = ago(30);

async function hotStore() {
  const o = await openDb();
  assert.ok(o, 'node:sqlite is required');
  return o.db;
}

// The archive shape of #6777: the hot columns, archived_at, PK (box, row_hash).
async function archiveStore() {
  const { DatabaseSync } = await import('node:sqlite');
  const hot = await hotStore();
  const db = new DatabaseSync(':memory:');
  const cols = hot.prepare('PRAGMA table_info(cost_rows)').all().map((c) => `${c.name} ${c.type || ''}`.trim());
  db.exec(`CREATE TABLE cost_rows (${cols.join(', ')}, archived_at TEXT NOT NULL, PRIMARY KEY (box, row_hash))`);
  db.exec('CREATE INDEX idx_cost_rows_ts ON cost_rows(ts)');
  return db;
}

let seq = 0;
function ins(db, r, archived = false) {
  seq += 1;
  const row = {
    box: r.box ?? 'box-a', row_hash: r.hash ?? `h${seq}`, line_no: seq, ts: r.ts ?? ago(1),
    project: r.project === undefined ? 'alpha' : r.project, stage: r.stage === undefined ? 'execute' : r.stage,
    runner: 'claude', run_id: r.run_id === undefined ? null : r.run_id,
    cost_usd: r.usd === undefined ? 0.5 : r.usd, billing_mode: r.billing ?? 'metered',
    input_toks: r.in === undefined ? null : r.in, output_toks: r.out === undefined ? null : r.out,
    cache_read: r.cr === undefined ? null : r.cr, cache_write: r.cw === undefined ? null : r.cw,
    inserted_at: r.ts ?? ago(1), ...(archived ? { archived_at: iso(NOW_MS) } : {}),
  };
  const cols = Object.keys(row);
  db.prepare(`INSERT INTO cost_rows (${cols.join(',')}) VALUES (${cols.map(() => '?').join(',')})`).run(...Object.values(row));
}

async function call(t, env, qs, auth = true) {
  t.mock.timers.enable({ apis: ['Date'], now: NOW_MS });
  try {
    const res = await worker.fetch(new Request(`https://jobs.test/api/metrics/cost-breakdown${qs}`, {
      headers: auth ? { authorization: `Bearer ${SECRET}` } : {},
    }), { HARNESS_SECRET: SECRET, ...env });
    return { status: res.status, body: await res.json().catch(() => null) };
  } finally {
    t.mock.timers.reset();
  }
}
async function ok(t, env, qs) {
  const r = await call(t, env, qs);
  assert.equal(r.status, 200, `${qs}: ${JSON.stringify(r.body)}`);
  return r.body;
}

// 2 projects x 2 stages x 5 runs. Each run's input total comes from TOKS, split
// over `calls` rows, so a run is several rows and the median is of run sums.
const TOKS = [100, 200, 300, 400, 1000];
const CALLS = [1, 2, 3, 4, 5];
function seed5(db, { project, stage, scale = 1, archiveOf = null, arch = null }) {
  TOKS.forEach((tok, i) => {
    const n = CALLS[i];
    for (let c = 0; c < n; c++) {
      // The last call of the run carries the remainder, so the run sums exactly.
      const part = c < n - 1 ? Math.floor((tok * scale) / n) : tok * scale - Math.floor((tok * scale) / n) * (n - 1);
      const r = { project, stage, run_id: `${project}-${stage}-r${i}`, in: part, out: 10, cr: 5, cw: 2, ts: ago(2, c) };
      // archiveOf(i, c) true: an older row, in `arch` when that is another store.
      const old = !!archiveOf && archiveOf(i, c);
      const row = old ? { ...r, ts: ago(20, c) } : r;
      if (old && arch && arch !== db) ins(arch, row, true);
      else ins(db, row);
    }
  });
}

test('exact sums: the 4 token sums on each group and on total', async (t) => {
  const db = await hotStore();
  ins(db, { project: 'alpha', in: 100, out: 7, cr: 50, cw: 3 });
  ins(db, { project: 'alpha', in: 23, out: 1, cr: 0, cw: 0 });
  ins(db, { project: 'beta', in: 5, out: 2, cr: 9, cw: 11 });
  ins(db, { project: 'beta' });  // no tokens: a null part, not a zero
  ins(db, { project: 'gamma' }); // only nulls: the sums stay null
  const b = await ok(t, { DB: d1(db) }, `?since=${SINCE}`);
  const g = Object.fromEntries(b.groups.map((x) => [x.project, x]));
  assert.deepEqual([g.alpha.input_toks, g.alpha.output_toks, g.alpha.cache_read, g.alpha.cache_write], [123, 8, 50, 3]);
  assert.deepEqual([g.beta.input_toks, g.beta.output_toks, g.beta.cache_read, g.beta.cache_write], [5, 2, 9, 11]);
  assert.deepEqual([g.gamma.input_toks, g.gamma.output_toks, g.gamma.cache_read, g.gamma.cache_write], [null, null, null, null]);
  assert.deepEqual([b.total.input_toks, b.total.output_toks, b.total.cache_read, b.total.cache_write], [128, 10, 59, 14]);
  const empty = await ok(t, { DB: d1(await hotStore()) }, `?since=${SINCE}`);
  assert.equal(empty.total.input_toks, null, 'absent is not zero');
});

test('no per: earlier fields equal the base answer, plus the 4 sums', async (t) => {
  const db = await hotStore();
  ins(db, { project: 'alpha', stage: 'plan', usd: 1.5, in: 10, billing: 'subscription' });
  ins(db, { project: 'alpha', stage: 'execute', usd: 2.25, in: 20 });
  ins(db, { project: 'beta', stage: 'review', usd: null, in: 30 });
  for (const qs of [`?since=${SINCE}`, `?since=${SINCE}&group=project,stage`, `?since=${SINCE}&group=stage&project=alpha`]) {
    const b = await ok(t, { DB: d1(db) }, qs);
    const NEW = ['input_toks', 'output_toks', 'cache_read', 'cache_write'];
    // The base field set and values, computed here by hand from the rows.
    const strip = (o) => Object.fromEntries(Object.entries(o).filter(([k]) => !NEW.includes(k)));
    assert.deepEqual(Object.keys(b.total).sort(), ['calls', 'cash_usd', 'equiv_usd', 'unpriced_calls', 'usd', ...NEW].sort(), qs);
    for (const g of b.groups) {
      for (const k of NEW) assert.ok(k in g, `${qs}: group lacks ${k}`);
      assert.deepEqual(Object.keys(strip(g)).sort(),
        [...b.group, 'calls', 'usd', 'cash_usd', 'equiv_usd', 'unpriced_calls', 'last_ts'].sort(), qs);
    }
    assert.equal('per' in b, false, qs);
  }
  const b = await ok(t, { DB: d1(db) }, `?since=${SINCE}`);
  assert.deepEqual({ ...b.total, input_toks: undefined, output_toks: undefined, cache_read: undefined, cache_write: undefined },
    { usd: 3.75, cash_usd: 2.25, equiv_usd: 1.5, calls: 3, unpriced_calls: 1,
      input_toks: undefined, output_toks: undefined, cache_read: undefined, cache_write: undefined });
  assert.equal(b.total.input_toks, 60);
});

test('2 projects x 2 stages x 5 runs: exact runs, median, p90 and calls median', async (t) => {
  const db = await hotStore();
  for (const project of ['alpha', 'beta']) {
    for (const stage of ['plan', 'execute']) seed5(db, { project, stage, scale: project === 'beta' ? 2 : 1 });
  }
  const b = await ok(t, { DB: d1(db) }, `?since=${SINCE}&per=run_id`);
  assert.equal(b.per, 'run_id');
  assert.deepEqual(b.group, ['project', 'stage']);
  assert.equal(b.groups.length, 4);
  for (const g of b.groups) {
    const s = g.project === 'beta' ? 2 : 1;
    assert.equal(g.runs, 5, `${g.project}/${g.stage}`);
    assert.equal(g.runs_unkeyed, 0);
    assert.equal(g.runs_no_tokens, 0);
    assert.equal(g.input_toks_p50, 300 * s);
    assert.equal(g.input_toks_p90, 1000 * s);
    assert.equal(g.calls_p50, 3);
    assert.equal(g.calls, 15);
    assert.equal(g.input_toks, 2000 * s);
  }
  // Sorted by median desc, then project, then stage.
  assert.deepEqual(b.groups.map((g) => `${g.project}/${g.stage}`),
    ['beta/execute', 'beta/plan', 'alpha/execute', 'alpha/plan']);
  assert.deepEqual(b.total, { runs: 20, runs_unkeyed: 0, runs_no_tokens: 0, calls: 60 });
  assert.equal(b.truncated, false);
  // One row per project and stage reaches the client, never one per run.
  for (const g of b.groups) assert.equal('run_id' in g, false);
});

test('unkeyed and split runs: NULL, empty and blank run_id are runs_unkeyed calls; a trimmed id is one run', async (t) => {
  const db = await hotStore();
  ins(db, { stage: 'plan', run_id: null, in: 999 });
  ins(db, { stage: 'plan', run_id: '', in: 999 });
  ins(db, { stage: 'plan', run_id: '  ', in: 999 });
  ins(db, { stage: 'plan', run_id: 'r1', in: 10 });
  ins(db, { stage: 'plan', run_id: ' r1 ', in: 20 });
  ins(db, { stage: 'plan', run_id: '0', in: 40 });
  ins(db, { stage: 'plan', run_id: 'r-none' });            // keyed, no tokens
  ins(db, { stage: 'execute', run_id: 'r1', in: 7 });       // same id, another stage: another run
  const b = await ok(t, { DB: d1(db) }, `?since=${SINCE}&per=run_id`);
  const plan = b.groups.find((g) => g.stage === 'plan');
  assert.equal(plan.runs_unkeyed, 3);
  assert.equal(plan.runs, 3, 'r1, 0 and r-none');
  assert.equal(plan.runs_no_tokens, 1);
  assert.equal(plan.input_toks_p50, 35, 'median of 30 and 40 (r-none has no tokens)');
  assert.equal(plan.calls, 7);
  const ex = b.groups.find((g) => g.stage === 'execute');
  assert.equal(ex.runs, 1);
  assert.equal(ex.input_toks_p50, 7);
  assert.deepEqual(b.total, { runs: 4, runs_unkeyed: 3, runs_no_tokens: 1, calls: 8 });
});

test('split across live and archive equals one table', async (t) => {
  const all = await hotStore(), hot = await hotStore(), arch = await archiveStore();
  // A run's rows split over both stores: the even calls are archived.
  const archiveOf = (i, c) => c % 2 === 1 || i === 0;
  for (const project of ['alpha', 'beta']) {
    for (const stage of ['plan', 'execute']) {
      seed5(all, { project, stage, archiveOf, arch: all });
      seed5(hot, { project, stage, archiveOf, arch });
    }
  }
  const want = await ok(t, { DB: d1(all) }, `?since=${SINCE}&per=run_id`);
  const got = await ok(t, { DB: d1(hot), ARCHIVE: d1(arch) }, `?since=${SINCE}&per=run_id`);
  assert.equal(got.archive, 'read');
  assert.ok(Number(arch.prepare('SELECT COUNT(*) AS n FROM cost_rows').get().n) > 10, 'the archive holds part of every run');
  assert.deepEqual(got.groups, want.groups);
  assert.deepEqual(got.total, want.total);
  for (const g of got.groups) {
    assert.equal(g.runs, 5);
    assert.equal(g.input_toks_p50, 300, 'the median of merged run sums, not of store sums');
  }
});

test('per parsing table', async (t) => {
  const db = await hotStore();
  seed5(db, { project: 'alpha', stage: 'plan' });
  for (const qs of ['per=run_id', 'per=run_id&group=project,stage', 'per=run_id&project=alpha', 'per=run_id&project=']) {
    const b = await ok(t, { DB: d1(db) }, `?since=${SINCE}&${qs}`);
    assert.equal(b.per, 'run_id', qs);
  }
  const drill = await ok(t, { DB: d1(db) }, `?since=${SINCE}&per=run_id&project=`);
  assert.deepEqual(drill.groups, [], 'project= is the no-project group, and alpha is not in it');
  assert.deepEqual(drill.filters, { project: '' });
  for (const [qs, err] of [
    ['per=', 'per must be run_id'], ['per=RUN_ID', 'per must be run_id'], ['per=job_id', 'per must be run_id'],
    ['per=run_id%20', 'per must be run_id'],
    ['per=run_id&group=rows', 'per=run_id groups by project,stage'],
    ['per=run_id&group=project', 'per=run_id groups by project,stage'],
  ]) {
    const r = await call(t, { DB: d1(db) }, `?since=${SINCE}&${qs}`);
    assert.equal(r.status, 400, qs);
    assert.equal(r.body.error, err, qs);
  }
  const arr = await ok(t, { DB: d1(db) }, `?since=${SINCE}&per[]=run_id`);
  assert.equal('per' in arr, false, 'per[] is not per: the default branch');
});

test('cap knob: absent uses 20000; 3 truncates', async (t) => {
  const db = await hotStore();
  seed5(db, { project: 'alpha', stage: 'plan' });
  db.prepare("DELETE FROM settings WHERE key='cost_breakdown.per_run_cap'").run();
  const full = await ok(t, { DB: d1(db) }, `?since=${SINCE}&per=run_id`);
  assert.equal(full.truncated, false);
  assert.equal(full.groups[0].runs, 5);
  db.prepare("INSERT INTO settings (key,value,note,actor,updated_at) VALUES ('cost_breakdown.per_run_cap','3','t','test',?)").run(iso(NOW_MS));
  const cut = await ok(t, { DB: d1(db) }, `?since=${SINCE}&per=run_id`);
  assert.equal(cut.truncated, true);
  assert.equal(cut.groups[0].runs, 3);
  db.prepare("UPDATE settings SET value='x' WHERE key='cost_breakdown.per_run_cap'").run();
  const bad = await ok(t, { DB: d1(db) }, `?since=${SINCE}&per=run_id`);
  assert.equal(bad.truncated, false, 'a value that is not a positive integer is the fallback');
});

test('bad since is 400; unauthenticated is 401', async (t) => {
  const db = await hotStore();
  const r = await call(t, { DB: d1(db) }, '?since=yesterday&per=run_id');
  assert.equal(r.status, 400);
  const u = await call(t, { DB: d1(db) }, `?since=${SINCE}&per=run_id`, false);
  assert.equal(u.status, 401);
});

test('perRunSummary exact median, p90, runs_unkeyed, odd and even n, n=0', () => {
  const row = (run_id, input_toks, calls, stage = 's') => ({ project: 'p', stage, run_id, input_toks, calls });
  const odd = perRunSummary([row('a', 5, 1), row('b', 1, 3), row('c', 3, 2)]);
  assert.deepEqual(odd, [{ project: 'p', stage: 's', runs: 3, runs_unkeyed: 0, runs_no_tokens: 0,
    input_toks_p50: 3, input_toks_p90: 5, calls_p50: 2, input_toks: 9, calls: 6 }]);
  const even = perRunSummary([row('a', 1, 1), row('b', 2, 2), row('c', 4, 2), row('d', 8, 4)]);
  assert.equal(even[0].input_toks_p50, 3, 'mean of 2 and 4');
  assert.equal(even[0].calls_p50, 2);
  assert.equal(even[0].input_toks_p90, 8, 'ceil(0.9*4)-1 = 3');
  assert.equal(perRunSummary([row('a', 1, 1), row('b', 2, 1)])[0].input_toks_p50, 2, 'mean 1.5 rounds to 2');
  const ten = perRunSummary(Array.from({ length: 10 }, (_, i) => row(`r${i}`, (i + 1) * 10, 1)));
  assert.equal(ten[0].input_toks_p90, 90, 'nearest rank: index 8');
  const none = perRunSummary([row(null, 50, 4), row('k', null, 2)]);
  assert.deepEqual(none, [{ project: 'p', stage: 's', runs: 1, runs_unkeyed: 4, runs_no_tokens: 1,
    input_toks_p50: null, input_toks_p90: null, calls_p50: 2, input_toks: 50, calls: 6 }]);
  const only = perRunSummary([row(null, null, 2)]);
  assert.equal(only[0].runs, 0);
  assert.equal(only[0].calls_p50, null);
  assert.equal(only[0].input_toks, null);
  assert.deepEqual(perRunSummary([]), []);
});
