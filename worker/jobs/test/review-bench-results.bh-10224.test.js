// BH-10224 (BH-10210.5): review_bench_results, its two routes and its
// retention rule. Driven through the REAL worker.fetch on node:sqlite with the
// composed jobs schema (schema.d/ applied), so the table, its indexes and its
// settings rows are the ones the deploy applies.
//
//   PV1 each invalid field -> 400 and 0 rows written (one bad row in a batch
//       of good rows also writes nothing)
//   PV2 21 rows (post_rows_max 20) -> 400, 0 rows; 0 rows -> 400
//   PV3 the same row twice -> {inserted:1} then {deduped:1}
//   PV4 no bearer -> 401 on both routes (the route is gated, not open)
//   GB1 GET: limit 9999 -> 200 rows (get_limit_max), default 50, the model
//       filter, newest first
//   EX1 EXPLAIN QUERY PLAN at 5,000 seeded rows: GET by model and the gate read
//       use idx_review_bench_results_model_run_at; GET newest and the
//       retention id read use idx_review_bench_results_inserted_at; no full
//       SCAN review_bench_results
//   RT1 retention rule review_bench_results.age: a 200-day row goes, a 10-day
//       row stays, and the seeded dry run deletes nothing
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import {
  RESULTS_BY_MODEL_SQL, RESULTS_NEWEST_SQL, BENCH_FRESH_SQL,
} from '../src/routes/review-bench.js';

const SECRET = 'test-secret';
const NOW = Date.now();  // determinism: ok the single anchor; every seeded time is an offset from it
const ago = (days) => new Date(NOW - days * 86400e3).toISOString().replace(/\.\d{3}Z$/, 'Z');

async function call(DB, method, path, body, auth = true) {
  const headers = { 'content-type': 'application/json' };
  if (auth) headers.authorization = `Bearer ${SECRET}`;
  const res = await worker.fetch(new Request(`https://jobs.test${path}`, {
    method, headers, body: body === undefined ? undefined : JSON.stringify(body),
  }), { DB, HARNESS_SECRET: SECRET });
  return { status: res.status, body: await res.json().catch(() => null) };
}

function row(over = {}) {
  return {
    run_id: 'rb-20261219-0101', model: 'sample-model-a', runner: 'claude', lane: 'review.trivial',
    complete: 1, cases: 10, defect_cases: 6, clean_cases: 4, null_cells: 0,
    recall: 0.5, false_block_rate: 0.25, precision: 0.75, f1: 0.6,
    usd_per_review: 0.12, s_per_review: 30.5, timeouts: 0, host: 'box-1',
    run_at: ago(1), ...over,
  };
}
const count = (db) => db.prepare('SELECT COUNT(*) n FROM review_bench_results').get().n;
function seed(db, n, { models = 1, insertedDaysAgo = null } = {}) {
  const st = db.prepare(`INSERT INTO review_bench_results
    (run_id, model, runner, lane, complete, cases, defect_cases, clean_cases, null_cells, run_at, inserted_at)
    VALUES (?, ?, 'claude', 'review.trivial', 1, 10, 6, 4, 0, ?, ?)`);
  db.exec('BEGIN');
  for (let i = 0; i < n; i++) {
    const at = new Date(NOW - i * 60e3).toISOString().replace(/\.\d{3}Z$/, 'Z');
    st.run(`run-${i}`, `model-${i % models}`, at, insertedDaysAgo === null ? at : ago(insertedDaysAgo));
  }
  db.exec('COMMIT');
}

test('PV1 each invalid field is a 400 and writes nothing', async (t) => {
  const o = await openDb(); if (!o) return t.skip('node:sqlite unavailable');
  const { db, DB } = o;
  const bad = [
    ['run_id', 'has space'], ['run_id', ''], ['run_id', 'x'.repeat(65)], ['run_id', 7],
    ['model', ''], ['model', 'm'.repeat(257)], ['model', null],
    ['runner', 'gpt'], ['lane', 'Review.Trivial'], ['lane', 'review..x'],
    ['complete', 2], ['complete', true],
    ['cases', -1], ['cases', 1.5], ['defect_cases', '3'], ['clean_cases', null], ['null_cells', -2],
    ['recall', 1.5], ['false_block_rate', -0.1], ['precision', 'x'], ['f1', 2],
    ['usd_per_review', -1], ['s_per_review', 'fast'], ['timeouts', -1],
    ['host', 5], ['run_at', 'yesterday'], ['run_at', null],
  ];
  for (const [field, value] of bad) {
    const r = await call(DB, 'POST', '/api/review-bench/results', { rows: [row(), row({ run_id: 'other', [field]: value })] });
    assert.equal(r.status, 400, `${field}=${JSON.stringify(value)}: ${JSON.stringify(r.body)}`);
    assert.equal(r.body.field, field, JSON.stringify(r.body));
    assert.equal(r.body.row, 1, JSON.stringify(r.body));
    assert.equal(count(db), 0, `${field}: a bad row wrote nothing`);
  }
  // Nulls are allowed on the rates, usd, s, timeouts and host.
  const ok = await call(DB, 'POST', '/api/review-bench/results', {
    rows: [row({ recall: null, false_block_rate: null, precision: null, f1: null, usd_per_review: null, s_per_review: null, timeouts: null, host: null })],
  });
  assert.equal(ok.status, 200, JSON.stringify(ok.body));
  const r = await call(DB, 'POST', '/api/review-bench/results', { nope: 1 });
  assert.equal(r.status, 400);
});

test('PV2 more than post_rows_max rows (or none) is a 400 and writes nothing', async (t) => {
  const o = await openDb(); if (!o) return t.skip('node:sqlite unavailable');
  const { db, DB } = o;
  const rows = Array.from({ length: 21 }, (_, i) => row({ run_id: `r${i}` }));
  const r = await call(DB, 'POST', '/api/review-bench/results', { rows });
  assert.equal(r.status, 400, JSON.stringify(r.body));
  assert.equal(count(db), 0);
  assert.equal((await call(DB, 'POST', '/api/review-bench/results', { rows: [] })).status, 400);
  const r20 = await call(DB, 'POST', '/api/review-bench/results', { rows: rows.slice(0, 20) });
  assert.equal(r20.status, 200, JSON.stringify(r20.body));
  assert.deepEqual(r20.body, { inserted: 20, deduped: 0 });
  // The knob is read: post_rows_max 2 refuses 3 rows (a fresh db, so no
  // settings snapshot from the calls above is reused).
  const o2 = await openDb(); const { db: db2, DB: DB2 } = o2;
  db2.prepare("UPDATE settings SET value='2' WHERE key='review_bench.results.post_rows_max'").run();
  assert.equal((await call(DB2, 'POST', '/api/review-bench/results', { rows: rows.slice(0, 3) })).status, 400);
  assert.equal((await call(DB2, 'POST', '/api/review-bench/results', { rows: rows.slice(0, 2) })).status, 200);
});

test('PV3 the same row twice is inserted once, then deduped', async (t) => {
  const o = await openDb(); if (!o) return t.skip('node:sqlite unavailable');
  const { db, DB } = o;
  const a = await call(DB, 'POST', '/api/review-bench/results', { rows: [row()] });
  assert.equal(a.status, 200, JSON.stringify(a.body));
  assert.deepEqual(a.body, { inserted: 1, deduped: 0 });
  const b = await call(DB, 'POST', '/api/review-bench/results', { rows: [row({ recall: 0.9 })] });
  assert.deepEqual(b.body, { inserted: 0, deduped: 1 });
  const got = db.prepare('SELECT recall, complete, inserted_at FROM review_bench_results').all();
  assert.equal(got.length, 1);
  assert.equal(got[0].recall, 0.5, 'the first row stays (DO NOTHING)');
  assert.match(got[0].inserted_at, /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$/);
  // Another lane for the same run, model and runner is a new row.
  const c = await call(DB, 'POST', '/api/review-bench/results', { rows: [row({ lane: 'review-intent' }), row()] });
  assert.deepEqual(c.body, { inserted: 1, deduped: 1 });
});

test('PV4 no bearer is a 401 on both routes', async (t) => {
  const o = await openDb(); if (!o) return t.skip('node:sqlite unavailable');
  const { db, DB } = o;
  assert.equal((await call(DB, 'POST', '/api/review-bench/results', { rows: [row()] }, false)).status, 401);
  assert.equal((await call(DB, 'GET', '/api/review-bench/results', undefined, false)).status, 401);
  assert.equal(count(db), 0);
});

test('GB1 GET is bounded by the knobs, filters by model, newest first', async (t) => {
  const o = await openDb(); if (!o) return t.skip('node:sqlite unavailable');
  const { db, DB } = o;
  seed(db, 300, { models: 2 });
  const big = await call(DB, 'GET', '/api/review-bench/results?limit=9999');
  assert.equal(big.status, 200, JSON.stringify(big.body));
  assert.equal(big.body.rows.length, 200);
  const def = await call(DB, 'GET', '/api/review-bench/results');
  assert.equal(def.body.rows.length, 50);
  assert.equal(def.body.rows[0].run_id, 'run-0', 'newest inserted first');
  const ins = def.body.rows.map((r) => r.inserted_at);
  assert.deepEqual(ins, [...ins].sort().reverse());
  const m = await call(DB, 'GET', '/api/review-bench/results?model=model-1&limit=5');
  assert.equal(m.body.rows.length, 5);
  assert.ok(m.body.rows.every((r) => r.model === 'model-1'));
  assert.deepEqual(m.body.rows.map((r) => r.run_id), ['run-1', 'run-3', 'run-5', 'run-7', 'run-9']);
  assert.deepEqual(Object.keys(m.body.rows[0]).sort(), [
    'cases', 'clean_cases', 'complete', 'defect_cases', 'f1', 'false_block_rate', 'host', 'id', 'inserted_at',
    'lane', 'model', 'null_cells', 'precision', 'recall', 'run_at', 'run_id', 'runner', 's_per_review',
    'timeouts', 'usd_per_review',
  ]);
  assert.equal((await call(DB, 'GET', '/api/review-bench/results?limit=abc')).status, 400);
  assert.equal((await call(DB, 'GET', `/api/review-bench/results?model=${'m'.repeat(257)}`)).status, 400);
  const o2 = await openDb(); const { db: db2, DB: DB2 } = o2;
  seed(db2, 20);
  db2.prepare("UPDATE settings SET value='7' WHERE key='review_bench.results.get_limit_default'").run();
  db2.prepare("UPDATE settings SET value='9' WHERE key='review_bench.results.get_limit_max'").run();
  assert.equal((await call(DB2, 'GET', '/api/review-bench/results')).body.rows.length, 7);
  assert.equal((await call(DB2, 'GET', '/api/review-bench/results?limit=50')).body.rows.length, 9);
});

test('EX1 every read uses its index at 5,000 seeded rows, no full scan', async (t) => {
  const o = await openDb(); if (!o) return t.skip('node:sqlite unavailable');
  const { db } = o;
  seed(db, 5000, { models: 50 });
  db.exec('ANALYZE');
  const { RULES } = await import('#retention-rules');
  const rule = RULES.find((r) => r.rule === 'review_bench_results.age');
  assert.ok(rule, 'the retention rule is composed');
  const plan = (sql, ...binds) => db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all(...binds).map((r) => r.detail).join(' | ');
  const cases = [
    ['GET by model', plan(RESULTS_BY_MODEL_SQL, 'model-3', 50), 'idx_review_bench_results_model_run_at'],
    ['gate read', plan(BENCH_FRESH_SQL, 'model-3', ago(30)), 'idx_review_bench_results_model_run_at'],
    ['GET newest', plan(RESULTS_NEWEST_SQL, 50), 'idx_review_bench_results_inserted_at'],
    ['retention ids', plan(rule.ids, ago(180), 500), 'idx_review_bench_results_inserted_at'],
  ];
  for (const [name, detail, idx] of cases) {
    assert.ok(detail.includes(idx), `${name}: ${detail}`);
    assert.ok(!/SCAN review_bench_results(?! USING (COVERING )?INDEX)/.test(detail), `${name} full scan: ${detail}`);
    assert.ok(!/TEMP B-TREE/.test(detail), `${name} sorts in a temp b-tree: ${detail}`);
  }
});

test('RT1 retention: a 200-day row goes, a 10-day row stays, the dry run deletes nothing', async (t) => {
  const o = await openDb(); if (!o) return t.skip('node:sqlite unavailable');
  const { db, DB } = o;
  const val = (k) => db.prepare('SELECT value FROM settings WHERE key=?').get(k)?.value;
  assert.equal(val('retention.review_bench_results.days'), '180');
  const ins = db.prepare(`INSERT INTO review_bench_results
    (run_id, model, runner, lane, complete, cases, defect_cases, clean_cases, null_cells, run_at, inserted_at)
    VALUES (?, 'm', 'claude', 'review.trivial', 1, 1, 1, 0, 0, ?, ?)`);
  ins.run('old', ago(200), ago(200));
  ins.run('new', ago(10), ago(10));
  const runIds = () => db.prepare('SELECT run_id FROM review_bench_results ORDER BY run_id').all().map((r) => r.run_id);
  const retention = async () => {
    const r = await call(DB, 'POST', '/api/retention/run', {});
    assert.equal(r.status, 200, JSON.stringify(r.body));
    return { body: r.body, rule: r.body.rules.find((x) => x.rule === 'review_bench_results.age') };
  };
  const dry = await retention();
  assert.equal(dry.body.dry_run, true);
  assert.ok(dry.rule, JSON.stringify(dry.body.rules.map((x) => x.rule)));
  assert.equal(dry.rule.counted, 1, JSON.stringify(dry.rule));
  assert.equal(dry.rule.removed, 0);
  assert.deepEqual(runIds(), ['new', 'old'], 'the dry run deletes nothing');
  db.prepare("UPDATE settings SET value='0' WHERE key='retention.dry_run'").run();
  const live = await retention();
  assert.equal(live.rule.removed, 1, JSON.stringify(live.rule));
  assert.deepEqual(runIds(), ['new']);
  // 0 = off: nothing is counted or removed.
  ins.run('old2', ago(400), ago(400));
  db.prepare("UPDATE settings SET value='0' WHERE key='retention.review_bench_results.days'").run();
  const off = await retention();
  assert.equal(off.rule.off, true, JSON.stringify(off.rule));
  assert.deepEqual(runIds(), ['new', 'old2']);
});
