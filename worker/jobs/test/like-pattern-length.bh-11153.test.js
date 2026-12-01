// BH-11153: D1 refuses a LIKE or GLOB pattern over 50 bytes
// (SQLITE_LIMIT_LIKE_PATTERN_LENGTH: "LIKE or GLOB pattern too complex"). A
// 79-byte GLOB in routes/unblock-change-marks.js failed every change-gate
// check with a wake row on the hub (HTTP 503, D1_ERROR), and node:sqlite has
// no setLimit, so no route test here can see the refusal. This guard reads the
// SQL text of every worker/*/src/**/*.js file instead.
//
//   G1  no LIKE/GLOB pattern literal in worker/*/src is over
//       D1_LIKE_PATTERN_MAX_BYTES (UTF-8 bytes, '' counted as one byte); a
//       literal that holds ${ cannot be measured and fails too
//   G2  likeLiterals() on fixtures: a 51-byte GLOB is flagged, a 50-byte one
//       is not; NOT LIKE 51 is flagged; '' is one byte; a literal in a //
//       comment is not read; LIKE ?3 (a bind) is not a literal; a // inside
//       a string ('https://...') is not a comment
//
// A bound pattern (LIKE ?n) is not a literal: its length is the route's job
// (lib/log-query.js searchParam, tested in unblock-change-marks.bh-11153.test.js).
import test from 'node:test';
import assert from 'node:assert/strict';
import { readdirSync, readFileSync, statSync } from 'node:fs';
import { join, relative } from 'node:path';
import { fileURLToPath } from 'node:url';
import { D1_LIKE_PATTERN_MAX_BYTES } from '../src/lib/log-query.js';

const WORKER_ROOT = fileURLToPath(new URL('../../', import.meta.url));
const bytes = (s) => new TextEncoder().encode(s).length;

// likeLiterals(text) -> [{line, pattern, bytes, interpolated}]. A `//` comment
// starts at the line start or after white space (so 'https://x' stays code).
export function likeLiterals(text) {
  const out = [];
  const re = /\b(?:NOT\s+)?(?:LIKE|GLOB)\s+'((?:[^']|'')*)'/gi;
  text.split('\n').forEach((raw, i) => {
    const line = raw.replace(/(^|\s)\/\/.*$/, '$1');
    for (const m of line.matchAll(re)) {
      const pattern = m[1].replace(/''/g, "'");
      out.push({ line: i + 1, pattern, bytes: bytes(pattern), interpolated: pattern.includes('${') });
    }
  });
  return out;
}

const over = (lits) => lits.filter((l) => l.interpolated || l.bytes > D1_LIKE_PATTERN_MAX_BYTES);

function jsFiles(dir) {
  const out = [];
  for (const name of readdirSync(dir)) {
    const p = join(dir, name);
    const st = statSync(p);
    if (st.isDirectory()) out.push(...jsFiles(p));
    else if (name.endsWith('.js')) out.push(p);
  }
  return out;
}

test('G1 no LIKE/GLOB pattern literal in worker/*/src is over the D1 limit', () => {
  assert.equal(D1_LIKE_PATTERN_MAX_BYTES, 50);
  const srcDirs = readdirSync(WORKER_ROOT)
    .map((w) => join(WORKER_ROOT, w, 'src'))
    .filter((d) => { try { return statSync(d).isDirectory(); } catch { return false; } });
  assert.ok(srcDirs.length >= 2, `expected worker src dirs under ${WORKER_ROOT}, got ${srcDirs.length}`);
  let seen = 0;
  const bad = [];
  for (const d of srcDirs) {
    for (const f of jsFiles(d)) {
      const lits = likeLiterals(readFileSync(f, 'utf8'));
      seen += lits.length;
      for (const l of over(lits)) {
        bad.push(`${relative(WORKER_ROOT, f)}:${l.line} ${l.interpolated ? 'interpolated, cannot measure' : `${l.bytes} bytes`}: ${l.pattern}`);
      }
    }
  }
  // The scan must find the literals it guards (25 today), else it reads nothing.
  assert.ok(seen >= 20, `the scan found only ${seen} LIKE/GLOB literals`);
  assert.deepEqual(bad, [], `LIKE/GLOB pattern literal over ${D1_LIKE_PATTERN_MAX_BYTES} bytes (D1 refuses it):\n${bad.join('\n')}`);
});

test('G2 likeLiterals fixtures: 51 flagged, 50 not, comments and binds not read', () => {
  const p50 = 'x'.repeat(48) + '%%';
  const p51 = 'x'.repeat(49) + '%%';
  assert.equal(bytes(p50), 50);
  assert.equal(over(likeLiterals(`SELECT 1 WHERE a GLOB '${p51}'`)).length, 1);
  assert.equal(over(likeLiterals(`SELECT 1 WHERE a GLOB '${p50}'`)).length, 0);
  assert.equal(over(likeLiterals(`WHERE a NOT LIKE '${p51}'`)).length, 1);
  assert.equal(over(likeLiterals(`WHERE a not like '${p51}'`)).length, 1);
  // '' is one byte: a 50-byte pattern written with one '' is 51 source chars
  const esc = likeLiterals(`WHERE a LIKE '${'y'.repeat(48)}''%'`);
  assert.equal(esc.length, 1);
  assert.equal(esc[0].bytes, 50);
  assert.equal(over(esc).length, 0);
  // a literal in a // comment is not SQL
  assert.equal(likeLiterals(`  // WHERE a GLOB '${'z'.repeat(60)}'`).length, 0);
  assert.equal(likeLiterals(`const q = 1; // a GLOB '${'z'.repeat(60)}'`).length, 0);
  // a // inside a string is not a comment
  assert.equal(likeLiterals(`AND key LIKE 'https://github.com/%/pull/%'`).length, 1);
  // a bind is not a literal
  assert.equal(likeLiterals('WHERE error LIKE ?3 AND x GLOB ?4').length, 0);
  // an interpolated literal cannot be measured
  assert.equal(over(likeLiterals("WHERE a LIKE '${pfx}%'")).length, 1);
  // multibyte: 17 three-byte chars = 51 bytes
  assert.equal(over(likeLiterals(`WHERE a LIKE '${'€'.repeat(17)}'`)).length, 1);
  assert.equal(over(likeLiterals(`WHERE a LIKE '${'€'.repeat(16)}%%'`)).length, 0);
});
