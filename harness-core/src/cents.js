// SPDX-License-Identifier: Apache-2.0
// formatCents(x): the string C printf("%.2f", x) prints for a double, which is
// what awk prints in bin/agent-call.sh _budget_for. Number.prototype.toFixed
// rounds an exact tie up ((3.125).toFixed(2) is "3.13"); glibc printf rounds
// the exact binary value, half to even on an exact tie ("3.12"). So this reads
// the exact decimal expansion of the double and rounds it by hand.

/**
 * @param {number} x a finite number
 * @returns {string}
 */
export function formatCents(x) {
  if (typeof x !== 'number' || !Number.isFinite(x)) throw new TypeError(`formatCents: not a finite number: ${x}`);
  const neg = x < 0 || Object.is(x, -0);
  // toFixed(100) is the exact expansion of every double >= 2^-48 (at most 100
  // fractional digits). A smaller nonzero value is far below a tie, so its
  // rounded digits still give "0.00".
  const s = Math.abs(x).toFixed(100);
  const dot = s.indexOf('.');
  let intPart = s.slice(0, dot);
  const frac = s.slice(dot + 1);
  let cents = Number(frac.slice(0, 2));
  const rest = frac.slice(2);
  const half = '5'.padEnd(rest.length, '0');
  let up;
  if (rest > half) up = true;
  else if (rest < half) up = false;
  else up = cents % 2 === 1; // exact tie: half to even
  if (up) {
    cents += 1;
    if (cents === 100) {
      cents = 0;
      intPart = (BigInt(intPart) + 1n).toString();
    }
  }
  const out = `${intPart}.${String(cents).padStart(2, '0')}`;
  return neg ? `-${out}` : out;
}
