import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { cpSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import worker, { ROUTES } from '../src/index.js';
import { mintCaller } from '../src/lib/caller.js';
import { matcherSignature } from '../src/lib/router.js';
import { parseCallerRule, callerTable, parseFragments, renderRoutesModule } from '../src/lib/route-families.js';
import { CALLERS, PENDING } from './lib/routes.node.js';

// BH-11974 (BH-11954 C0): one `#@ <METHOD> <path> => <callers>` line per gated
// route, deny by default, and how index.js applies it.
const JOBS = fileURLToPath(new URL('..', import.meta.url));
const FRAGS = join(JOBS, 'test', 'route-table.d');
const PEND = join(JOBS, 'test', 'route-callers-pending.d');
const read = (n) => readFileSync(join(FRAGS, n), 'utf8');
const pendingFiles = () => readdirSync(PEND).map((file) => ({ file, text: readFileSync(join(PEND, file), 'utf8') }));

// table({<fragment>: text}, {<pending file>: text})
const table = (frags, pend = {}) => callerTable(Object.keys(frags), (n) => frags[n],
  Object.entries(pend).map(([file, text]) => ({ file, text })));

test('R1 every live fragment and pending file parses; a gated route has a rule or a pending family', () => {
  const { CALLERS: C, PENDING: P } = callerTable(readdirSync(FRAGS), read, pendingFiles());
  const sigs = ROUTES.map(([m, matcher]) => `${m} ${matcherSignature(matcher)}`);
  assert.deepEqual(Object.keys(C).sort(), [...sigs].sort(), 'CALLERS has exactly one entry per gated route');
  for (const [k, v] of Object.entries(C)) assert.equal(v.rule === null, P.includes(v.family), k);
  assert.deepEqual(C['POST /api/box-console-commands'].rule, { enforce: false, allow: [{ kind: 'hub' }] }, 'unmarked until the hub has its token (BH-11978)');
  assert.equal(C['POST /api/box-console-commands/claim'].rule.enforce, false);
  assert.ok(!P.includes('caller') && !P.includes('box-console-commands'));
  assert.deepEqual(readdirSync(PEND).sort(), ['claims.txt', 'dispatch.txt', 'guarded-settings.txt', 'hosted-board.txt',
    'other-families.txt', 'otp-inbox.txt', 'output-safety.txt', 'owner-decisions.txt', 'participants.txt',
    'project-binding.txt', 'switches.txt', 'verdicts.txt'].filter((f) => readdirSync(PEND).includes(f)),
    'a pending file no slice owns');
  for (const f of pendingFiles()) assert.match(f.text, /^# .*BH-11954/, `${f.file}: the first line names the owner slice`);
});

test('R2 parseCallerRule: the grammar', () => {
  assert.deepEqual(parseCallerRule('!hub'), { enforce: true, allow: [{ kind: 'hub' }] });
  assert.deepEqual(parseCallerRule('box:own,hub:chat,console'),
    { enforce: false, allow: [{ kind: 'box', own: true }, { kind: 'hub', purpose: 'chat' }, { kind: 'console' }] });
  assert.deepEqual(parseCallerRule('open:github-hmac'), { enforce: false, allow: [], open: 'github-hmac' });
  for (const bad of ['', '!', 'Hub', 'legacy', 'hub,', ',hub', 'hub, box', 'hub hub', 'hub,hub', '!!hub', 'box:chat', 'hub:own',
    'hub:', 'hub:Chat', 'open:', '!open:x', 'open:x,hub', 'hub,open:x', 'nobody', '__proto__', '*']) {
    assert.throws(() => parseCallerRule(bad), /bad caller rule/, JSON.stringify(bad));
  }
});

const A = 'GET /api/a\n#@ GET /api/a => hub\n';
test('R3 each build error fires', () => {
  assert.equal(table({ '010-a.txt': A }).CALLERS['GET /api/a'].family, 'a', 'not vacuous: the base fixture builds');
  const cases = [
    [/no such route.*GET \/api\/b/, { '010-a.txt': `${A}#@ GET /api/b => hub\n` }],
    [/two directives.*GET \/api\/a/, { '010-a.txt': `${A}#@ GET /api/a => box\n` }],
    [/bad caller rule/, { '010-a.txt': 'GET /api/a\n#@ GET /api/a => boss\n' }],
    [/not a .* directive/, { '010-a.txt': `${A}#@ GET /api/a hub\n` }],
    [/not a .* directive/, { '010-a.txt': `${A}#@GET /api/a => hub\n` }],
    [/no directive.*POST \/api\/a/, { '010-a.txt': `${A}POST /api/a\n` }],
    [/pending.*directive/, { '010-a.txt': A }, { 'x.txt': '# x\na\n' }],
    [/x\.txt.*zz/, { '010-a.txt': A }, { 'x.txt': '# x\nzz\n' }],
    [/twice.*b|b.*twice/, { '010-a.txt': A, '020-b.txt': 'GET /api/b\n' }, { 'x.txt': 'b\n', 'y.txt': 'b\n' }],
    [/open:/, { '000-webhooks.txt': '* /webhooks/x\n#@ * /webhooks/x => hub\n' }],
    [/no directive/, { '000-webhooks.txt': '* /webhooks/x\n' }],
    [/open:/, { '010-a.txt': 'GET /api/a\n#@ GET /api/a => open:x\n' }],
  ];
  for (const [re, frags, pend] of cases) {
    assert.throws(() => table(frags, pend), (e) => re.test(e.message) && !e.message.includes('\n'), `${re} for ${JSON.stringify([frags, pend])}`);
  }
  const open = table({ '000-webhooks.txt': '* /webhooks/x\n#@ * /webhooks/x => open:github-hmac\n', '010-a.txt': A });
  assert.deepEqual(Object.keys(open.CALLERS), ['GET /api/a'], 'an open route is not in the gated table');
  const p = table({ '010-a.txt': 'GET /api/a\n' }, { 'x.txt': '# x\n\na\n' });
  assert.deepEqual([p.CALLERS['GET /api/a'].rule, p.PENDING], [null, ['a']]);
});

// A copy of the generator with the real fragments. No node_modules needed.
function scratch() {
  const root = mkdtempSync(join(tmpdir(), 'bh11974-'));
  for (const d of ['src', 'scripts']) cpSync(join(JOBS, d), join(root, d), { recursive: true });
  mkdirSync(join(root, 'test'));
  cpSync(FRAGS, join(root, 'test', 'route-table.d'), { recursive: true });
  cpSync(PEND, join(root, 'test', 'route-callers-pending.d'), { recursive: true });
  return root;
}
const build = (root, ...args) => spawnSync(process.execPath, [join(root, 'scripts', 'routes-build.mjs'), ...args], { encoding: 'utf8', maxBuffer: 1 << 26 });

test('R4 routes-build.mjs writes the table the Node loader builds, and refuses a route with no rule', () => {
  const root = scratch();
  try {
    const r = build(root, '--print');
    assert.equal(r.status, 0, r.stderr);
    const got = (name) => JSON.parse(new RegExp(`^export const ${name} = (.*);$`, 'm').exec(r.stdout)[1]);
    assert.deepEqual(got('CALLERS'), CALLERS);
    assert.deepEqual(got('PENDING'), PENDING);
    assert.ok(CALLERS['POST /api/caller/tokens'] && PENDING.length > 0);

    writeFileSync(join(root, 'src', 'routes', 'zz-probe.js'), 'export const routes = [];\n');
    writeFileSync(join(root, 'test', 'route-table.d', 'bh-1-zz-probe.txt'), 'GET /api/zz-probe\n');
    const no = build(root);
    assert.equal(no.status, 1);
    assert.match(no.stderr, /^routes-build: .*bh-1-zz-probe\.txt.*GET \/api\/zz-probe.*\n$/);
    assert.ok(!readdirSync(join(root, 'src')).includes('routes.gen.js'), 'a refused build wrote the module');

    rmSync(join(root, 'test', 'route-table.d', 'bh-1-zz-probe.txt'));
    rmSync(join(root, 'test', 'route-callers-pending.d'), { recursive: true });
    assert.match(build(root).stderr, /^routes-build: no pending directory: .*route-callers-pending\.d\n$/);
  } finally { rmSync(root, { recursive: true, force: true }); }
  assert.ok(!renderRoutesModule(['010-a.txt']).includes('CALLERS'), 'one argument gives the bytes it gave before');
});

const ENV = { HARNESS_SECRET: 'bearer-fixture-11974', HUMAN_VERDICT_SIG_KEY: 'sig-key-fixture-11974', LEAD_VERDICT_TOKEN: 'lead-fixture-11974' };
const T = new Date().toISOString(); // determinism: ok worker.fetch reads the real clock, and every token here lives 1 h from it
const S = Math.floor(Date.parse(T) / 1000);
const token = (k, p = []) => mintCaller(ENV, { k, n: `${k}-1`, p, iat: S, exp: S + 3600 }, T);

// Mounts one probe row with the CALLERS entry the case names, and drives it
// through the real worker.fetch. The probe answers the caller it was given.
async function ask(entry, auth, more = {}) {
  const row = ['GET', '/api/zz-11974-probe', ({ caller }) => new Response(JSON.stringify(caller), { status: 200 })];
  ROUTES.push(row);
  if (entry !== undefined) CALLERS['GET /api/zz-11974-probe'] = entry;
  try {
    const res = await worker.fetch(new Request('https://jobs.test/api/zz-11974-probe', { headers: { authorization: `Bearer ${auth}`, ...more } }), ENV);
    return { status: res.status, body: await res.json() };
  } finally {
    ROUTES.splice(ROUTES.indexOf(row), 1);
    delete CALLERS['GET /api/zz-11974-probe'];
  }
}

test('R5 the six rows of the decision table, through worker.fetch', async () => {
  const hub = await token('hub', ['*']); const builder = await token('builder', ['project-3']);
  const old = ENV.HARNESS_SECRET; const lead = { 'x-lead-verdict-token': ENV.LEAD_VERDICT_TOKEN };
  const rule = (r) => ({ family: 'zz', rule: parseCallerRule(r) });

  for (const a of [hub, old]) assert.deepEqual(await ask(undefined, a), { status: 403, body: { error: 'route_not_in_caller_table' } });

  assert.equal((await ask({ family: 'zz', rule: null }, builder)).body.kind, 'builder', 'pending: any token runs');
  assert.equal((await ask({ family: 'zz', rule: null }, old, lead)).body.kind, 'lead', 'pending: the old bearer keeps its kind');

  const pass = await ask(rule('!hub'), hub);
  assert.deepEqual([pass.status, pass.body.kind, pass.body.name], [200, 'hub', 'hub-1']);
  assert.equal((await ask(rule('lead'), old, lead)).body.kind, 'lead');

  for (const [a, m] of [[builder, {}], [old, {}], [old, lead]]) {
    const r = await ask(rule('!hub'), a, m);
    assert.deepEqual([r.status, r.body.error], [403, 'caller_not_allowed']);
  }
  assert.equal((await ask(rule('hub'), builder)).status, 403, 'unmarked: a scoped token is held to the rule');
  for (const m of [{}, lead]) {
    const r = await ask(rule('hub'), old, m);
    assert.deepEqual([r.status, r.body.kind], [200, 'legacy'], 'unmarked: the old bearer runs as legacy');
  }
});

test('R6 a bad token is 401, an unknown path is the same 404', async () => {
  const hub = await token('hub', ['*']);
  const get = async (path, auth, more = {}) => {
    const r = await worker.fetch(new Request(`https://jobs.test${path}`, { headers: { authorization: `Bearer ${auth}`, ...more } }), ENV);
    return { status: r.status, body: await r.json() };
  };
  assert.deepEqual(await get('/api/zz-none', hub), { status: 404, body: { error: 'unknown endpoint', worker: 'harness-jobs' } });
  assert.deepEqual(await get('/api/zz-none', ENV.HARNESS_SECRET), { status: 404, body: { error: 'unknown endpoint', worker: 'harness-jobs' } });
  assert.deepEqual(await get('/api/caller/whoami', `${hub}0`), { status: 401, body: { error: 'unauthorized' } });
  assert.equal((await get('/api/caller/whoami', 'wrong')).status, 401);
});

test('R7 the fragment lines index.js looks up are the live routes, byte for byte', () => {
  for (const f of parseFragments(readdirSync(FRAGS))) assert.ok(!/\r|[ \t]\n/.test(read(f.file)), `${f.file}: trailing space or CR`);
});
