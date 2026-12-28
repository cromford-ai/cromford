// budget-for: each case runs through run() AND through the real CLI
// (bin/hc.mjs budget-for), so the module and its entry point agree.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';
import { run } from '../src/commands/budget-for.js';
import { InputError } from '../src/errors.js';
import { BASIS, VALID_CASES } from './fixtures/budget-for-cases.js';

const HC = join(dirname(fileURLToPath(import.meta.url)), '..', 'bin', 'hc.mjs');

/** @param {unknown} input */
function cli(input) {
  const r = spawnSync(process.execPath, [HC, 'budget-for'], { input: JSON.stringify(input), encoding: 'utf8' });
  let body = null;
  try { body = JSON.parse(r.stdout); } catch { /* left null: the assert names it */ }
  return { status: r.status, body, stdout: r.stdout };
}

for (const c of VALID_CASES) {
  test(`${c.name} -> ${c.expected}`, () => {
    assert.equal(run(c.input).budget_usd, c.expected);
    const r = cli(c.input);
    assert.equal(r.status, 0, r.stdout);
    assert.equal(r.body && r.body.budget_usd, c.expected);
  });
}

const BAD_CASES = [
  { name: 'B10 cap is a string', input: { cap_tokens: '400000', floor_usd: 25, prices: BASIS }, field: 'cap_tokens' },
  { name: 'B11 a missing price', input: { cap_tokens: 400000, floor_usd: 25, prices: { prompt_per_mtok: 15, output_share: 0.15 } }, field: 'prices.completion_per_mtok' },
  { name: 'B12 cap is negative', input: { cap_tokens: -1, floor_usd: 25, prices: BASIS }, field: 'cap_tokens' },
  { name: 'B13 floor is negative', input: { cap_tokens: 400000, floor_usd: -5, prices: BASIS }, field: 'floor_usd' },
  { name: 'B14 output share is negative', input: { cap_tokens: 400000, floor_usd: 25, prices: { ...BASIS, output_share: -0.15 } }, field: 'prices.output_share' },
  { name: 'B15 prices is null', input: { cap_tokens: 400000, floor_usd: 25, prices: null }, field: 'prices' },
  { name: 'B17 cap is true', input: { cap_tokens: true, floor_usd: 25, prices: BASIS }, field: 'cap_tokens' },
  { name: 'B18 cap is an object', input: { cap_tokens: {}, floor_usd: 25, prices: BASIS }, field: 'cap_tokens' },
  { name: 'B19 cap key is missing', input: { floor_usd: 25, prices: BASIS }, field: 'cap_tokens' },
  { name: 'B20 a price is a string', input: { cap_tokens: 400000, floor_usd: 25, prices: { ...BASIS, prompt_per_mtok: '15' } }, field: 'prices.prompt_per_mtok' },
  { name: 'B23 prices key is missing', input: { cap_tokens: 400000, floor_usd: 25 }, field: 'prices' },
  { name: 'B24 output share is a NaN-like string', input: { cap_tokens: 400000, floor_usd: 25, prices: { ...BASIS, output_share: 'NaN' } }, field: 'prices.output_share' },
];

for (const c of BAD_CASES) {
  test(`${c.name} -> exit 2 naming ${c.field}`, () => {
    assert.throws(() => run(c.input), (/** @type {any} */ e) => e instanceof InputError && e.field === c.field);
    const r = cli(c.input);
    assert.equal(r.status, 2, r.stdout);
    assert.equal(r.body && r.body.field, c.field);
    assert.equal(typeof (r.body && r.body.error), 'string');
  });
}
