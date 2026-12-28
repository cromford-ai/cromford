// The valid budget-for cases. tsc checks each input against BudgetForInput
// (npm run typecheck), so a fixture can never pass a string for a number.
// The expected strings were computed once with the awk line in
// bin/agent-call.sh _budget_for and pasted here as literals.

/** @type {import('../../src/commands/budget-for.js').BudgetBasis} */
export const BASIS = { prompt_per_mtok: 15, completion_per_mtok: 75, output_share: 0.15 };

/** @type {Array<{name: string, input: import('../../src/commands/budget-for.js').BudgetForInput, expected: string}>} */
export const VALID_CASES = [
  { name: 'B1 cap 400000 floor 150 (derived 10.50 is under the floor)', input: { cap_tokens: 400000, floor_usd: 150, prices: BASIS }, expected: '150.00' },
  { name: 'B2 cap 2000000 floor 25', input: { cap_tokens: 2000000, floor_usd: 25, prices: BASIS }, expected: '52.50' },
  { name: 'B3 cap 1234567 floor 25', input: { cap_tokens: 1234567, floor_usd: 25, prices: BASIS }, expected: '32.41' },
  { name: 'B4 cap 8000000 floor 150', input: { cap_tokens: 8000000, floor_usd: 150, prices: BASIS }, expected: '210.00' },
  { name: 'B5 cap null floor 25', input: { cap_tokens: null, floor_usd: 25, prices: BASIS }, expected: '25.00' },
  { name: 'B6 cap null floor 150', input: { cap_tokens: null, floor_usd: 150, prices: BASIS }, expected: '150.00' },
  { name: 'B7 cap below the floor', input: { cap_tokens: 100000, floor_usd: 25, prices: BASIS }, expected: '25.00' },
  { name: 'B8 cap equal to the floor', input: { cap_tokens: 1000000, floor_usd: 26.25, prices: BASIS }, expected: '26.25' },
  { name: 'B9 cap 0', input: { cap_tokens: 0, floor_usd: 50, prices: BASIS }, expected: '50.00' },
  { name: 'B21 cap 1000000 floor 3', input: { cap_tokens: 1000000, floor_usd: 3, prices: BASIS }, expected: '26.25' },
  { name: 'B22 cap 400000 floor 3', input: { cap_tokens: 400000, floor_usd: 3, prices: BASIS }, expected: '10.50' },
  { name: 'B16 tie rounds half to even like C printf', input: { cap_tokens: null, floor_usd: 3.125, prices: BASIS }, expected: '3.12' },
];
