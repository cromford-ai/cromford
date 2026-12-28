// hc.mjs: dispatch by directory listing and the 0/2/70 exit contract.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';
import { cpSync, mkdtempSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const HC = join(ROOT, 'bin', 'hc.mjs');
const BASIS = { prompt_per_mtok: 15, completion_per_mtok: 75, output_share: 0.15 };

/** @param {string[]} args @param {string} stdin @param {string} [hc] */
function hc(args, stdin, hc = HC) {
  const r = spawnSync(process.execPath, [hc, ...args], { input: stdin, encoding: 'utf8' });
  let body = null;
  try { body = JSON.parse(r.stdout); } catch { /* null: the assert names it */ }
  return { status: r.status, body, stdout: r.stdout, stderr: r.stderr };
}

/** A temp copy of the package (src/ and bin/ only), so the real tree carries no extra command. */
function tempPackage() {
  const d = mkdtempSync(join(tmpdir(), 'hc-test-'));
  cpSync(join(ROOT, 'bin'), join(d, 'bin'), { recursive: true });
  cpSync(join(ROOT, 'src'), join(d, 'src'), { recursive: true });
  return d;
}

test('C1 budget-for answers exit 0 with one JSON object holding budget_usd', () => {
  const r = hc(['budget-for'], JSON.stringify({ cap_tokens: 2000000, floor_usd: 25, prices: BASIS }));
  assert.equal(r.status, 0, r.stderr);
  assert.equal(r.body.budget_usd, '52.50');
  assert.equal(r.stdout.trim().split('\n').length, 1);
});

test('C2 an unknown command exits 2 naming the field command', () => {
  const r = hc(['no-such-command'], '{}');
  assert.equal(r.status, 2);
  assert.equal(r.body.field, 'command');
});

test('C2b a path-shaped command name is not a command', () => {
  const r = hc(['../errors'], '{}');
  assert.equal(r.status, 2);
  assert.equal(r.body.field, 'command');
});

for (const name of ['cost-row', 'classify']) {
  test(`C3 ${name} exits 2 "not built"`, () => {
    const r = hc([name], '{}');
    assert.equal(r.status, 2);
    assert.equal(r.body.error, 'not built');
  });
}

test('C4 invalid JSON on stdin exits 2 naming stdin', () => {
  const r = hc(['budget-for'], '{not json');
  assert.equal(r.status, 2);
  assert.equal(r.body.field, 'stdin');
});

test('C4b a JSON array on stdin exits 2 naming stdin', () => {
  const r = hc(['budget-for'], '[]');
  assert.equal(r.status, 2);
  assert.equal(r.body.field, 'stdin');
});

test('C5 no command argument exits 2 naming command', () => {
  const r = hc([], '{}');
  assert.equal(r.status, 2);
  assert.equal(r.body.field, 'command');
});

test('C6 an internal error exits 70', () => {
  const d = tempPackage();
  try {
    writeFileSync(join(d, 'src', 'commands', 'boom.js'),
      'export function run() { const o = /** @type {any} */ (null); return o.x; }\n');
    const r = hc(['boom'], '{}', join(d, 'bin', 'hc.mjs'));
    assert.equal(r.status, 70, r.stdout + r.stderr);
    assert.equal(r.body.error, 'internal: TypeError');
  } finally { rmSync(d, { recursive: true, force: true }); }
});

test('C7 a new command file is found by directory listing, with no edit to hc.mjs', () => {
  const d = tempPackage();
  try {
    writeFileSync(join(d, 'src', 'commands', 'echo.js'),
      'export function run(input) { return { echoed: input }; }\n');
    const r = hc(['echo'], '{"a":1}', join(d, 'bin', 'hc.mjs'));
    assert.equal(r.status, 0, r.stderr);
    assert.deepEqual(r.body.echoed, { a: 1 });
  } finally { rmSync(d, { recursive: true, force: true }); }
});

test('C8 one budget-for call takes under HC_CLI_MAX_MS (median of 3)', () => {
  // HC_CLI_MAX_MS: the ticket's 300 ms bound. The env lets a slow box raise it.
  const max = Number(process.env.HC_CLI_MAX_MS || 300);
  const input = JSON.stringify({ cap_tokens: 2000000, floor_usd: 25, prices: BASIS });
  const ms = [];
  for (let i = 0; i < 3; i++) {
    const t0 = process.hrtime.bigint();
    const r = hc(['budget-for'], input);
    ms.push(Number(process.hrtime.bigint() - t0) / 1e6);
    assert.equal(r.status, 0);
  }
  ms.sort((a, b) => a - b);
  assert.ok(ms[1] < max, `median ${ms[1].toFixed(1)} ms >= ${max} ms (${ms.map((m) => m.toFixed(1)).join(', ')})`);
});
