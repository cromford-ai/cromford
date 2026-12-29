// SPDX-License-Identifier: Apache-2.0
// cost-row: token counts and one price row in, USD out. The typed port of
// cost_price_tokens in bin/lib/cost-row.sh, which prices the row that
// ac_cost_row_write in bin/agent-call.sh writes:
//   t = in*prompt + out*completion + cache_read*cache_read_rate + cache_write*write_rate
//   write_rate at ttl 1h = cache_write_1h, else prompt*2, else cache_write*1.6
//   t doubles when in + cache_read > cliff_tokens
// The sum is exact (BigInt over the decimal text of each price). It is rounded
// one time, half to even, to whole micro-dollars. It cannot be rounded per
// token: a cached grok token costs half a micro-dollar.
// The price row is an input: this file holds no price, no env read, no clock
// and no I/O.
import { InputError } from '../errors.js';

/**
 * One row of catalog/model-prices.json, USD per token. A null or absent
 * component counts as 0 (xAI publishes no cache-write rate).
 * @typedef {object} PriceRow
 * @property {number | null} [prompt]
 * @property {number | null} [completion]
 * @property {number | null} [cache_read]
 * @property {number | null} [cache_write]     the 5-minute rate
 * @property {number | null} [cache_write_1h]
 * @property {number | null} [cliff_tokens]    past this context the vendor bills the request 2 times
 */

/**
 * @typedef {object} CostRowInput
 * @property {string} model
 * @property {number | null} input_tokens        null = the vendor did not report it
 * @property {number | null} output_tokens
 * @property {number | null} cache_read_tokens
 * @property {number | null} cache_write_tokens
 * @property {null | '5m' | '1h' | 'mixed'} cache_ttl
 * @property {'metered' | 'subscription' | 'unknown'} billing_mode
 * @property {PriceRow | null} price             null = no row for this model: exit 2
 */

/**
 * Money is a string with 6 decimals. Each component is rounded on its own, so
 * the four can differ from cost_usd by a micro-dollar or two.
 * @typedef {object} CostRowOutput
 * @property {string} cost_usd        what the cost_usd column holds: the list value
 * @property {string} list_usd
 * @property {string | null} cash_usd list when metered, zero on a subscription, null when unknown
 * @property {string} input_usd
 * @property {string} output_usd
 * @property {string} cache_read_usd
 * @property {string} cache_write_usd
 * @property {boolean} cliff_applied
 */

/** An exact decimal: n / 10^scale. @typedef {{n: bigint, scale: number}} Dec */

/** @type {Dec} */
const ZERO = { n: 0n, scale: 0 };

/** @param {Dec} a @param {Dec} b @returns {Dec} */
function add(a, b) {
  const scale = Math.max(a.scale, b.scale);
  return { n: a.n * 10n ** BigInt(scale - a.scale) + b.n * 10n ** BigInt(scale - b.scale), scale };
}

/** @param {Dec} a @param {bigint} k @returns {Dec} */
const times = (a, k) => ({ n: a.n * k, scale: a.scale });

/** The exact decimal of a number's shortest text ("5e-7", "0.000025"). @param {number} x @returns {Dec} */
function decimal(x) {
  const [mantissa, exp = '0'] = String(x).split('e');
  const [int, frac = ''] = mantissa.split('.');
  const scale = frac.length - Number(exp);
  const n = BigInt(int + frac);
  return scale >= 0 ? { n, scale } : { n: n * 10n ** BigInt(-scale), scale: 0 };
}

/** Whole micro-dollars, half to even. @param {Dec} d @returns {bigint} */
function micros(d) {
  const num = d.n * 1000000n;
  const den = 10n ** BigInt(d.scale);
  const q = num / den;
  const twice = (num % den) * 2n;
  return twice > den || (twice === den && q % 2n === 1n) ? q + 1n : q;
}

/** @param {bigint} m micro-dollars, >= 0 @returns {string} USD with 6 decimals */
export function formatMicros(m) {
  const s = m.toString().padStart(7, '0');
  return `${s.slice(0, -6)}.${s.slice(-6)}`;
}

/** @param {unknown} v @param {string} field @returns {number | null} */
function count(v, field) {
  if (v === null) return null;
  if (typeof v !== 'number' || !Number.isSafeInteger(v) || v < 0) {
    throw new InputError(field, `${field} must be a non-negative integer or null`);
  }
  return v;
}

/** @param {unknown} v @param {string} field @returns {Dec | null} null when the row has no such rate */
function rate(v, field) {
  if (v === null || v === undefined) return null;
  if (typeof v !== 'number' || !Number.isFinite(v) || v < 0) {
    throw new InputError(field, `${field} must be a number >= 0 or null`);
  }
  return decimal(v);
}

/**
 * @template {string} T
 * @param {unknown} v
 * @param {readonly T[]} words
 * @param {string} field
 * @returns {T}
 */
function oneOf(v, words, field) {
  const w = words.find((x) => x === v);
  if (w === undefined) throw new InputError(field, `${field} must be one of ${words.join(', ')}`);
  return w;
}

/**
 * @param {Record<string, unknown> | CostRowInput} input
 * @returns {CostRowOutput}
 */
export function run(input) {
  const model = input.model;
  if (typeof model !== 'string' || model === '') throw new InputError('model', 'model must be a non-empty string');
  const inTok = count(input.input_tokens, 'input_tokens');
  const outTok = count(input.output_tokens, 'output_tokens');
  const crTok = count(input.cache_read_tokens, 'cache_read_tokens');
  const cwTok = count(input.cache_write_tokens, 'cache_write_tokens');
  if (inTok === null && outTok === null && crTok === null && cwTok === null) {
    throw new InputError('input_tokens', 'no token count was reported, so there is nothing to price');
  }
  const ttl = input.cache_ttl === null ? null : oneOf(input.cache_ttl, /** @type {const} */ (['5m', '1h', 'mixed']), 'cache_ttl');
  const mode = oneOf(input.billing_mode, /** @type {const} */ (['metered', 'subscription', 'unknown']), 'billing_mode');

  const noPrice = () => new InputError('price', `no price row for model ${model}`);
  if (input.price === null || input.price === undefined) throw noPrice();
  if (typeof input.price !== 'object' || Array.isArray(input.price)) throw new InputError('price', 'price must be an object or null');
  const row = /** @type {Record<string, unknown>} */ (input.price);
  const prompt = rate(row.prompt, 'price.prompt');
  const completion = rate(row.completion, 'price.completion');
  if (prompt === null && completion === null) throw noPrice();
  const cacheRead = rate(row.cache_read, 'price.cache_read') ?? ZERO;
  const cacheWrite = rate(row.cache_write, 'price.cache_write') ?? ZERO;
  const cacheWrite1h = rate(row.cache_write_1h, 'price.cache_write_1h');
  const cliff = count(row.cliff_tokens ?? null, 'price.cliff_tokens');

  let write = cacheWrite;
  if (ttl === '1h') {
    if (cacheWrite1h !== null) write = cacheWrite1h;
    else if (prompt !== null && prompt.n > 0n) write = times(prompt, 2n);
    else write = { n: cacheWrite.n * 16n, scale: cacheWrite.scale + 1 };
  }
  const cliffApplied = cliff !== null && (inTok ?? 0) + (crTok ?? 0) > cliff;
  const factor = cliffApplied ? 2n : 1n;
  /** @param {number | null} tokens @param {Dec | null} price */
  const part = (tokens, price) => times(price ?? ZERO, BigInt(tokens ?? 0) * factor);

  const parts = [part(inTok, prompt), part(outTok, completion), part(crTok, cacheRead), part(cwTok, write)];
  const list = formatMicros(micros(parts.reduce(add)));
  const [inputUsd, outputUsd, cacheReadUsd, cacheWriteUsd] = parts.map((p) => formatMicros(micros(p)));
  return {
    cost_usd: list,
    list_usd: list,
    cash_usd: mode === 'metered' ? list : mode === 'subscription' ? formatMicros(0n) : null,
    input_usd: inputUsd,
    output_usd: outputUsd,
    cache_read_usd: cacheReadUsd,
    cache_write_usd: cacheWriteUsd,
    cliff_applied: cliffApplied,
  };
}
