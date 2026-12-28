// INTENTIONALLY WRONG. npm run typecheck must refuse this file (TS2322):
// floor_usd is a string where BudgetForInput wants a number.
// test/typecheck-negative.mjs asserts that tsc names this file.

/** @type {import('../../src/commands/budget-for.js').BudgetForInput} */
export const BAD = {
  cap_tokens: 400000,
  floor_usd: "25",
  prices: { prompt_per_mtok: 15, completion_per_mtok: 75, output_share: 0.15 },
};
