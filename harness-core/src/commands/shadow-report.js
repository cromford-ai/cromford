// SPDX-License-Identifier: Apache-2.0
// shadow-report: what the shadow mode of HC_COST_IMPL and HC_BUDGET_IMPL
// recorded. The input is the answer of GET /api/metrics/cost-rows as it is
// ({"cost_rows": [...]}). The verdicts are tokens in each row's note, joined
// with ";". bin/lib/harness-core.sh hc_shadow_token writes them:
//   hc_cost:eq | hc_cost:diff:typed=<usd> | hc_cost:fail:<why>
//   hc_budget:eq | hc_budget:diff:shell=<usd>:typed=<usd>:cap=<n>:floor=<n> | hc_budget:fail:<why>
// A cost difference is against the row's own cost_usd, because in shadow the
// shell value is the one on the row.
import { InputError } from '../errors.js';
import { formatMicros } from './cost-row.js';

const LARGEST = 5; // the report's shape (BH-10692), not a limit on work

/**
 * @typedef {object} Difference
 * @property {'cost' | 'budget'} kind
 * @property {string | null} shell_usd  null = the shell had no price
 * @property {string} typed_usd
 * @property {string} difference_usd
 * @property {Record<string, unknown>} inputs
 */

/**
 * @typedef {object} ShadowReport
 * @property {number} rows
 * @property {number} cases        both sides answered
 * @property {number} differences  the cases that differ by more than the threshold
 * @property {number} failed       the typed side gave no answer; not a case
 * @property {number} unreadable   an hc_ token this report cannot parse
 * @property {string | null} largest_difference_usd
 * @property {Difference[]} largest at most 5, largest first
 */

/** A number, a numeric string, or null (D1 gives numbers, a CSV gives strings). @param {unknown} v @returns {number | null} */
function numeric(v) {
  if (typeof v === 'number') return Number.isFinite(v) ? v : null;
  return typeof v === 'string' && /^\d+(\.\d+)?(e[-+]?\d+)?$/i.test(v) ? Number(v) : null;
}

/** @param {number} usd */
const toMicros = (usd) => BigInt(Math.round(usd * 1e6));

/** The value of `<prefix><value>` among the note's tokens. @param {string[]} tokens @param {string} prefix */
const tagged = (tokens, prefix) => tokens.find((t) => t.startsWith(prefix))?.slice(prefix.length) ?? null;

/**
 * @param {string} token
 * @param {Record<string, unknown>} row
 * @param {string[]} tokens
 * @returns {{shell: number | null, typed: number, kind: 'cost' | 'budget', inputs: Record<string, unknown>} | null} null = unreadable
 */
function difference(token, row, tokens) {
  const cost = /^hc_cost:diff:typed=(\d+\.\d{6})$/.exec(token);
  if (cost) {
    const blank = row.cost_usd === null || row.cost_usd === undefined || row.cost_usd === '';
    const shell = numeric(row.cost_usd);
    if (shell === null && !blank) return null;
    return {
      kind: 'cost',
      shell,
      typed: Number(cost[1]),
      inputs: {
        model: row.model ?? null,
        input_tokens: numeric(row.input_toks),
        output_tokens: numeric(row.output_toks),
        cache_read_tokens: numeric(row.cache_read),
        cache_write_tokens: numeric(row.cache_write),
        cache_ttl: tagged(tokens, 'cache_ttl='),
        price_v: numeric(tagged(tokens, 'price_v:')),
      },
    };
  }
  const budget = /^hc_budget:diff:shell=(\d+\.\d{2}):typed=(\d+\.\d{2}):cap=(\d+(?:\.\d+)?):floor=(\d+(?:\.\d+)?)$/.exec(token);
  if (!budget) return null;
  return {
    kind: 'budget',
    shell: Number(budget[1]),
    typed: Number(budget[2]),
    inputs: { cap_tokens: Number(budget[3]), floor_usd: Number(budget[4]) },
  };
}

/**
 * @param {Record<string, unknown>} input
 * @returns {ShadowReport}
 */
export function run(input) {
  const rows = input.cost_rows;
  if (!Array.isArray(rows)) throw new InputError('cost_rows', 'cost_rows must be an array');
  let equal = 0;
  let failed = 0;
  let unreadable = 0;
  /** @type {Array<{micros: bigint, item: Difference}>} */
  const diffs = [];
  rows.forEach((r, i) => {
    if (r === null || typeof r !== 'object' || Array.isArray(r)) throw new InputError(`cost_rows.${i}`, 'a cost row must be an object');
    const row = /** @type {Record<string, unknown>} */ (r);
    const tokens = typeof row.note === 'string' ? row.note.split(';') : [];
    for (const token of tokens) {
      if (!/^hc_(cost|budget):/.test(token)) continue;
      if (/^hc_(cost|budget):eq$/.test(token)) { equal += 1; continue; }
      if (/^hc_(cost|budget):fail:./.test(token)) { failed += 1; continue; }
      const d = difference(token, row, tokens);
      if (!d) { unreadable += 1; continue; }
      const shell = d.shell === null ? null : toMicros(d.shell);
      const typed = toMicros(d.typed);
      const gap = typed - (shell ?? 0n);
      const micros = gap < 0n ? -gap : gap;
      diffs.push({
        micros,
        item: {
          kind: d.kind,
          shell_usd: shell === null ? null : formatMicros(shell),
          typed_usd: formatMicros(typed),
          difference_usd: formatMicros(micros),
          inputs: d.inputs,
        },
      });
    }
  });
  diffs.sort((a, b) => (a.micros < b.micros ? 1 : a.micros > b.micros ? -1 : 0));
  return {
    rows: rows.length,
    cases: equal + diffs.length,
    differences: diffs.length,
    failed,
    unreadable,
    largest_difference_usd: diffs.length ? diffs[0].item.difference_usd : null,
    largest: diffs.slice(0, LARGEST).map((d) => d.item),
  };
}
