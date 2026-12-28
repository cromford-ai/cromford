// SPDX-License-Identifier: Apache-2.0
// classify: a placeholder for wave 3 and 4 of #10660. It answers exit 2 "not built"
// until that wave lands its port here.
import { InputError } from '../errors.js';

/** @returns {Record<string, unknown>} */
export function run() {
  throw new InputError('command', 'not built');
}
