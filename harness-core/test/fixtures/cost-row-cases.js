// The valid cost-row cases. tsc checks each input against CostRowInput
// (npm run typecheck), so a fixture can never pass a string for a number.
// Every expected value is a hand-computed literal.

/** @typedef {import('../../src/commands/cost-row.js').CostRowInput} CostRowInput */
/** @typedef {import('../../src/commands/cost-row.js').PriceRow} PriceRow */

/** @type {PriceRow} */
export const OPUS = { prompt: 0.000005, completion: 0.000025, cache_read: 5e-7, cache_write: 0.00000625 };
/** @type {PriceRow} xAI publishes no cache-write rate. */
export const GROK = { prompt: 0.000002, completion: 0.000006, cache_read: 5e-7, cache_write: null, cliff_tokens: 200000 };
/** @type {PriceRow} */
const GROK_NO_CLIFF = { prompt: 0.000002, completion: 0.000006, cache_read: 5e-7, cache_write: null };

/** @type {CostRowInput} */
export const BASE = {
  model: 'opus',
  input_tokens: null,
  output_tokens: null,
  cache_read_tokens: null,
  cache_write_tokens: null,
  cache_ttl: null,
  billing_mode: 'metered',
  price: OPUS,
};
const GROK_BASE = { ...BASE, model: 'grok', price: GROK };

/** @type {Array<{name: string, input: CostRowInput, expected: string, cliff?: boolean}>} */
export const VALID_CASES = [
  { name: 'P1 1,000,000 input', input: { ...BASE, input_tokens: 1000000 }, expected: '5.000000' },
  { name: 'P2 1,000,000 output', input: { ...BASE, output_tokens: 1000000 }, expected: '25.000000' },
  { name: 'P3 1,000,000 cache_read', input: { ...BASE, cache_read_tokens: 1000000 }, expected: '0.500000' },
  { name: 'P4 1,000,000 cache_write', input: { ...BASE, cache_write_tokens: 1000000 }, expected: '6.250000' },
  { name: 'P4b cache_write at 5m is the table rate', input: { ...BASE, cache_write_tokens: 1000000, cache_ttl: '5m' }, expected: '6.250000' },
  { name: 'P4c cache_write at mixed is the table rate', input: { ...BASE, cache_write_tokens: 1000000, cache_ttl: 'mixed' }, expected: '6.250000' },
  { name: 'P5 cache_write at 1h, derived from prompt x 2', input: { ...BASE, cache_write_tokens: 1000000, cache_ttl: '1h' }, expected: '10.000000' },
  { name: 'P6 cache_write at 1h, the published rate', input: { ...BASE, cache_write_tokens: 1000000, cache_ttl: '1h', price: { ...OPUS, cache_write_1h: 0.000009 } }, expected: '9.000000' },
  { name: 'P7 cache_write at 1h with prompt 0, cache_write x 1.6', input: { ...BASE, cache_write_tokens: 1000000, cache_ttl: '1h', price: { ...OPUS, prompt: 0 } }, expected: '10.000000' },
  { name: 'T1 all counts 0', input: { ...BASE, input_tokens: 0, output_tokens: 0, cache_read_tokens: 0, cache_write_tokens: 0 }, expected: '0.000000' },
  { name: 'T2 1 input token', input: { ...BASE, input_tokens: 1 }, expected: '0.000005' },
  { name: 'T3 1 grok cache_read token is half a micro-dollar', input: { ...GROK_BASE, cache_read_tokens: 1 }, expected: '0.000000' },
  { name: 'T4 3 grok cache_read tokens round once, half to even', input: { ...GROK_BASE, cache_read_tokens: 3 }, expected: '0.000002' },
  { name: 'T5 250,000,000 input tokens', input: { ...BASE, input_tokens: 250000000 }, expected: '1250.000000' },
  { name: 'L1 grok at the cliff', input: { ...GROK_BASE, input_tokens: 200000 }, expected: '0.400000', cliff: false },
  { name: 'L2 grok 1 token over the cliff', input: { ...GROK_BASE, input_tokens: 200001 }, expected: '0.800004', cliff: true },
  { name: 'L3 cache_read counts toward the cliff', input: { ...GROK_BASE, input_tokens: 200000, cache_read_tokens: 2 }, expected: '0.800002', cliff: true },
  // The largest under-recorded row of commit 121af37755
  // (docs/notes/2026-10-03-BH-3984-grok-cost-reprice.md): recorded as $1.99.
  { name: 'I1 the grok under-record incident', input: { ...GROK_BASE, input_tokens: 8051080, output_tokens: 78236, cache_read_tokens: 7067136 }, expected: '40.210288', cliff: true },
  { name: 'I2 four counts, no cliff, no cache-write rate', input: { ...GROK_BASE, price: GROK_NO_CLIFF, input_tokens: 402118, output_tokens: 11003, cache_read_tokens: 128044, cache_write_tokens: 2011 }, expected: '0.934276', cliff: false },
];
