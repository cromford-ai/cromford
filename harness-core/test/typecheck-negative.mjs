// The second half of `npm run typecheck`: tsc MUST refuse
// test/typecheck-negative/bad-fixture.js with TS2322. If tsc accepts it, the
// types gate nothing, and this script exits 1.
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const tsc = join(root, 'node_modules', 'typescript', 'bin', 'tsc');
const r = spawnSync(process.execPath, [tsc, '--noEmit', '-p', 'tsconfig.negative.json'], { cwd: root, encoding: 'utf8' });
const out = `${r.stdout || ''}${r.stderr || ''}`;
if (r.error) {
  console.error(`typecheck-negative: could not run tsc: ${r.error.message}`);
  process.exit(1);
}
if (r.status === 0) {
  console.error('typecheck-negative: tsc ACCEPTED bad-fixture.js (a string for a number field); the typecheck gates nothing');
  process.exit(1);
}
if (!/bad-fixture\.js[^\n]*error TS2322/.test(out)) {
  console.error(`typecheck-negative: tsc failed (rc=${r.status}) but not with TS2322 on bad-fixture.js:\n${out}`);
  process.exit(1);
}
console.log('typecheck-negative: refused as expected');
