// SPDX-License-Identifier: Apache-2.0
// The one error a command throws on bad input. bin/hc.mjs turns it into
// exit 2 and {"error": message, "field": field} on stdout. Any other throw is
// an internal error (exit 70).

export class InputError extends Error {
  /**
   * @param {string} field the dotted input path that is wrong, e.g. "prices.prompt_per_mtok"
   * @param {string} message what is wrong with it
   */
  constructor(field, message) {
    super(message);
    this.name = 'InputError';
    /** @type {string} */
    this.field = field;
  }
}

/**
 * The shape of one file in src/commands/.
 * @typedef {object} CommandModule
 * @property {(input: Record<string, unknown>) => Record<string, unknown>} run
 */
