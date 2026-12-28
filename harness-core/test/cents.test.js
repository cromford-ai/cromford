// formatCents ports C printf("%.2f") on a double: exact decimal expansion,
// half to even only on an exact tie.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { formatCents } from '../src/cents.js';

const CASES = [
  [3.125, '3.12'],      // exact tie, round to even (toFixed says 3.13)
  [3.375, '3.38'],      // exact tie, round to even (up)
  [0, '0.00'],
  [52.5, '52.50'],
  [0.005, '0.01'],      // not exact in binary, just above the tie
  [1e9, '1000000000.00'],
  [26.25, '26.25'],
  [32.4073875, '32.41'],
  // Not exact in binary: glibc printf rounds the exact value (checked with printf '%.2f').
  [3.135, '3.13'],
  [2.675, '2.67'],
  [99.995, '100.00'],   // carry into the integer part
];
for (const [x, want] of CASES) {
  test(`formatCents(${x}) = ${want}`, () => { assert.equal(formatCents(/** @type {number} */ (x)), want); });
}
test('formatCents refuses a non-finite number', () => {
  assert.throws(() => formatCents(NaN));
  assert.throws(() => formatCents(Infinity));
});
