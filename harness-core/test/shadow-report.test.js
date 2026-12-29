// shadow-report: the answer of GET /api/metrics/cost-rows in, the shadow
// verdicts out. Every case runs through the real CLI.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

const HC = join(dirname(fileURLToPath(import.meta.url)), '..', 'bin', 'hc.mjs');

/** @param {unknown} input */
function report(input) {
  const r = spawnSync(process.execPath, [HC, 'shadow-report'], { input: JSON.stringify(input), encoding: 'utf8' });
  let body = null;
  try { body = JSON.parse(r.stdout); } catch { /* left null: the assert names it */ }
  return { status: r.status, body, stdout: r.stdout };
}

/** @param {string | null} note @param {Record<string, unknown>} [over] */
const row = (note, over = {}) => ({
  model: 'm1', input_toks: 1200, output_toks: 300, cache_read: 0, cache_write: null, cost_usd: 1, note, ...over,
});

test('H1 3 equal, 2 different, 1 failed', () => {
  const r = report({ cost_rows: [
    row('hc_cost:eq'), row('hc_cost:eq;price_v:3'), row('hc_budget:eq'),
    row('hc_cost:diff:typed=1.010000'), row('hc_cost:diff:typed=0.500000'),
    row('hc_cost:fail:no-node'), row('price_v:3'), row(null),
  ] });
  assert.equal(r.status, 0, r.stdout);
  assert.equal(r.body.rows, 8);
  assert.equal(r.body.cases, 5);
  assert.equal(r.body.differences, 2);
  assert.equal(r.body.failed, 1);
  assert.equal(r.body.unreadable, 0);
  assert.equal(r.body.largest_difference_usd, '0.500000');
});

test('H2 7 differences: the 5 largest in order, with their inputs', () => {
  const r = report({ cost_rows: [
    row('hc_cost:diff:typed=1.010000'),
    row('hc_cost:diff:typed=1.070000;cache_ttl=1h;price_v:4', { cost_usd: '1.000000', input_toks: '7' }),
    row('hc_cost:diff:typed=1.020000'),
    row('sub_usd:0.1;hc_budget:diff:shell=52.50:typed=52.56:cap=2000000:floor=25'),
    row('hc_cost:diff:typed=0.950000'),
    row('hc_cost:diff:typed=1.040000'),
    row('hc_cost:diff:typed=2.000000', { cost_usd: null }),
  ] });
  assert.equal(r.status, 0, r.stdout);
  assert.equal(r.body.differences, 7);
  const l = r.body.largest;
  assert.deepEqual(l.map((/** @type {any} */ x) => x.difference_usd), ['2.000000', '0.070000', '0.060000', '0.050000', '0.040000']);
  assert.equal(l[0].kind, 'cost');
  assert.equal(l[0].shell_usd, null);
  assert.equal(l[0].typed_usd, '2.000000');
  assert.equal(l[1].shell_usd, '1.000000');
  assert.deepEqual(l[1].inputs, {
    model: 'm1', input_tokens: 7, output_tokens: 300, cache_read_tokens: 0, cache_write_tokens: null, cache_ttl: '1h', price_v: 4,
  });
  assert.equal(l[2].kind, 'budget');
  assert.equal(l[2].shell_usd, '52.500000');
  assert.equal(l[2].typed_usd, '52.560000');
  assert.deepEqual(l[2].inputs, { cap_tokens: 2000000, floor_usd: 25 });
});

/** @type {Array<[string, 'eq' | 'diff' | 'fail' | 'unreadable' | 'none']>} */
const TOKENS = [
  ['hc_cost:eq', 'eq'],
  ['hc_budget:eq', 'eq'],
  ['x;hc_cost:diff:typed=1.000000;y', 'diff'],
  ['hc_cost:fail:rc=2', 'fail'],
  ['hc_budget:fail:no-prices', 'fail'],
  ['xhc_cost:eq', 'none'],
  ['hc_cost_usd:1', 'none'],
  ['UNPRICED:no-price:m', 'none'],
  ['hc_cost:diff:typed=', 'unreadable'],
  ['hc_cost:diff:typed=1.0', 'unreadable'],
  ['hc_cost:', 'unreadable'],
  ['hc_cost:fail:', 'unreadable'],
  ['hc_cost:equal', 'unreadable'],
  ['hc_budget:diff:shell=52.50:typed=52.51:cap=20', 'unreadable'],
];
for (const [note, want] of TOKENS) {
  test(`H3 ${note} is ${want}`, () => {
    const b = report({ cost_rows: [row(note)] }).body;
    assert.equal(b.cases, want === 'eq' || want === 'diff' ? 1 : 0);
    assert.equal(b.differences, want === 'diff' ? 1 : 0);
    assert.equal(b.failed, want === 'fail' ? 1 : 0);
    assert.equal(b.unreadable, want === 'unreadable' ? 1 : 0);
  });
}

test('H3b a diff on a row whose cost_usd is not a number is unreadable', () => {
  const b = report({ cost_rows: [row('hc_cost:diff:typed=1.000000', { cost_usd: 'abc' })] }).body;
  assert.equal(b.unreadable, 1);
  assert.equal(b.differences, 0);
});

test('H4 an empty array: all counts 0, no largest difference', () => {
  const r = report({ cost_rows: [] });
  assert.equal(r.status, 0, r.stdout);
  for (const k of ['rows', 'cases', 'differences', 'failed', 'unreadable']) assert.equal(r.body[k], 0, k);
  assert.equal(r.body.largest_difference_usd, null);
  assert.deepEqual(r.body.largest, []);
});

test('H5 no cost_rows array, or a row that is not an object: exit 2', () => {
  for (const bad of [{}, { cost_rows: {} }, { cost_rows: ['x'] }]) {
    const r = report(bad);
    assert.equal(r.status, 2, r.stdout);
    assert.match(r.body.field, /^cost_rows/);
  }
});
