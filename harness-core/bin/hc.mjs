#!/usr/bin/env node
// SPDX-License-Identifier: Apache-2.0
// hc.mjs <command>: one JSON object on stdin, one JSON object on stdout.
//   exit 0   the answer
//   exit 2   bad input or a command that is not built: {"error", "field"}
//   exit 70  internal error: {"error": "internal: <name>"}
// Commands are the files in ../src/commands/, found by directory listing:
// a new command is a new file, with no edit here.
import { readdirSync, readFileSync } from 'node:fs';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { dirname, join } from 'node:path';
import { InputError } from '../src/errors.js';

const COMMANDS = join(dirname(fileURLToPath(import.meta.url)), '..', 'src', 'commands');

/** @param {number} code @param {Record<string, unknown>} body */
function answer(code, body) {
  process.stdout.write(`${JSON.stringify(body)}\n`);
  process.exitCode = code;
}

/** @param {string} field @param {string} message */
function badInput(field, message) {
  process.stderr.write(`hc: ${field}: ${message}\n`);
  answer(2, { error: message, field });
}

async function main() {
  const name = process.argv[2];
  const known = readdirSync(COMMANDS).filter((f) => f.endsWith('.js')).map((f) => f.slice(0, -3));
  if (!name) return badInput('command', `no command; known: ${known.join(', ')}`);
  if (!known.includes(name)) return badInput('command', `unknown command: ${name}`);

  let input;
  try {
    input = JSON.parse(readFileSync(0, 'utf8'));
  } catch {
    return badInput('stdin', 'stdin is not valid JSON');
  }
  if (input === null || typeof input !== 'object' || Array.isArray(input)) {
    return badInput('stdin', 'stdin must be one JSON object');
  }

  try {
    const mod = await import(pathToFileURL(join(COMMANDS, `${name}.js`)).href);
    answer(0, mod.run(input));
  } catch (e) {
    if (e instanceof InputError) return badInput(e.field, e.message);
    const err = /** @type {Error} */ (e);
    process.stderr.write(`hc: internal error in ${name}: ${err && err.stack ? err.stack : String(e)}\n`);
    answer(70, { error: `internal: ${err && err.name ? err.name : 'Error'}` });
  }
}

main();
