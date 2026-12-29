// cost-row: each case runs through run() AND through the real CLI
// (bin/hc.mjs cost-row), so the module and its entry point agree.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';
import { run } from '../src/commands/cost-row.js';
import { InputError } from '../src/errors.js';
import { BASE, OPUS, VALID_CASES } from './fixtures/cost-row-cases.js';

const HC = join(dirname(fileURLToPath(import.meta.url)), '..', 'bin', 'hc.mjs');

/** @param {unknown} input */
function cli(input) {
  const r = spawnSync(process.execPath, [HC, 'cost-row'], { input: JSON.stringify(input), encoding: 'utf8' });
  let body = null;
  try { body = JSON.parse(r.stdout); } catch { /* left null: the assert names it */ }
  return { status: r.status, body, stdout: r.stdout };
}

for (const c of VALID_CASES) {
  test(`${c.name} -> ${c.expected}`, () => {
    const out = run(c.input);
    assert.equal(out.cost_usd, c.expected);
    assert.equal(out.list_usd, c.expected);
    if (c.cliff !== undefined) assert.equal(out.cliff_applied, c.cliff);
    const r = cli(c.input);
    assert.equal(r.status, 0, r.stdout);
    assert.equal(r.body && r.body.cost_usd, c.expected);
  });
}

test('P8 each component is on its own field', () => {
  const out = run({ ...BASE, input_tokens: 1000000, output_tokens: 1000000, cache_read_tokens: 1000000, cache_write_tokens: 1000000 });
  assert.equal(out.input_usd, '5.000000');
  assert.equal(out.output_usd, '25.000000');
  assert.equal(out.cache_read_usd, '0.500000');
  assert.equal(out.cache_write_usd, '6.250000');
  assert.equal(out.cost_usd, '36.750000');
});

for (const [name, mode, cash] of [
  ['M1 metered: cash is the list value', 'metered', '5.000000'],
  ['M2 subscription: cash is zero', 'subscription', '0.000000'],
  ['M3 unknown: cash is null, never 0', 'unknown', null],
]) {
  test(/** @type {string} */ (name), () => {
    const r = cli({ ...BASE, input_tokens: 1000000, billing_mode: mode });
    assert.equal(r.status, 0, r.stdout);
    assert.equal(r.body.list_usd, '5.000000');
    assert.equal(r.body.cash_usd, cash);
  });
}

const NO_PRICE = [
  ['X1 price null', null],
  ['X2 a price row with no prompt and no completion', { cache_read: 5e-7, cache_write: null }],
];
for (const [name, price] of NO_PRICE) {
  test(`${name}: exit 2 naming the model, no price printed`, () => {
    const r = cli({ ...BASE, model: 'no-such-model-9', input_tokens: 10, price });
    assert.equal(r.status, 2);
    assert.equal(r.body.error, 'no price row for model no-such-model-9');
    assert.equal(r.body.field, 'price');
    assert.equal(r.body.cost_usd, undefined);
  });
}

/** @type {Array<[string, Record<string, unknown>, string]>} */
const BAD = [
  ['a string count', { input_tokens: '10' }, 'input_tokens'],
  ['a negative count', { output_tokens: -1 }, 'output_tokens'],
  ['a fraction', { cache_read_tokens: 1.5 }, 'cache_read_tokens'],
  ['a count past the safe integers', { cache_write_tokens: 2 ** 53 }, 'cache_write_tokens'],
  ['all counts null', { input_tokens: null }, 'input_tokens'],
  ['a string price', { price: { ...OPUS, prompt: '0.000005' } }, 'price.prompt'],
  ['a negative price', { price: { ...OPUS, cache_read: -1e-7 } }, 'price.cache_read'],
  ['a fractional cliff', { price: { ...OPUS, cliff_tokens: 0.5 } }, 'price.cliff_tokens'],
  ['a price that is an array', { price: [] }, 'price'],
  ['an unknown TTL', { cache_ttl: '2h' }, 'cache_ttl'],
  ['an unknown billing mode', { billing_mode: 'free' }, 'billing_mode'],
  ['no model', { model: '' }, 'model'],
];
for (const [name, patch, field] of BAD) {
  test(`X3 ${name}: exit 2 naming ${field}`, () => {
    const input = { ...BASE, input_tokens: 10, ...patch };
    assert.throws(() => run(input), (e) => e instanceof InputError && e.field === field);
    const r = cli(input);
    assert.equal(r.status, 2);
    assert.equal(r.body.field, field);
  });
}
