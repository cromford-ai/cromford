// SPDX-License-Identifier: Apache-2.0
// budget-for: the manifest-cap branch of _budget_for in bin/agent-call.sh,
// typed. The shell line it ports:
//   b = c/1e6*<prompt> + (c*<share>)/1e6*<completion>; if (b < f) b = f; printf "%.2f"
// Prices are inputs (the caller reads catalog/model-prices.json budget_basis);
// this file holds no price, no env read, no clock and no I/O.
import { InputError } from '../errors.js';
import { formatCents } from '../cents.js';

/**
 * @typedef {object} BudgetBasis
 * @property {number} prompt_per_mtok      USD per million input tokens
 * @property {number} completion_per_mtok  USD per million output tokens
 * @property {number} output_share         output allowance as a share of the ceiling
 */

/**
 * @typedef {object} BudgetForInput
 * @property {number | null} cap_tokens  the lane's ceiling in tokens; null = no manifest lane
 * @property {number} floor_usd          the stage floor in USD (the caller's stage table)
 * @property {BudgetBasis} prices
 */

/**
 * @typedef {object} BudgetForOutput
 * @property {string} budget_usd  two decimals, as printf "%.2f" prints it
 */

/**
 * @param {unknown} v
 * @param {string} field
 * @returns {number}
 */
function nonNegative(v, field) {
  if (typeof v !== 'number' || !Number.isFinite(v)) throw new InputError(field, `${field} must be a finite number`);
  if (v < 0) throw new InputError(field, `${field} must be >= 0`);
  return v;
}

/**
 * @param {Record<string, unknown>} input
 * @returns {BudgetForOutput}
 */
export function run(input) {
  const cap = input.cap_tokens === null ? null : nonNegative(input.cap_tokens, 'cap_tokens');
  const floor = nonNegative(input.floor_usd, 'floor_usd');
  const p = input.prices;
  if (p === null || typeof p !== 'object' || Array.isArray(p)) throw new InputError('prices', 'prices must be an object');
  const px = /** @type {Record<string, unknown>} */ (p);
  const prompt = nonNegative(px.prompt_per_mtok, 'prices.prompt_per_mtok');
  const completion = nonNegative(px.completion_per_mtok, 'prices.completion_per_mtok');
  const share = nonNegative(px.output_share, 'prices.output_share');

  let b = floor;
  if (cap !== null) {
    // Same operation order as the awk line, so the double is bit-equal.
    b = cap / 1e6 * prompt + (cap * share) / 1e6 * completion;
    if (b < floor) b = floor;
  }
  return { budget_usd: formatCents(b) };
}
