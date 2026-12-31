// BH-11971 (BH-11951.1): the hmt1 verifier and GET /api/machine-token/self.
//   V1 the pass edges      V2 every refusal by claim or by time
//   V3 one changed byte in each part, 2 and 4 parts
//   V4 a rotated, blank or unset secret voids the token
//   V5 /self over the real worker.fetch: 200 own claims, 401, 400 for the fleet
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { verifyMachineToken } from '../src/lib/machine-token.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { b64, mint, sign } from './lib/machine-token.bh-11951.js';

const SECRET = 'tok-fixture-bh11951-harness';
const NOW = 1_800_000_000;
const DAY = 86400;
const base = { p: 'alpha', k: 'BH-1', r: 'build', iat: NOW, exp: NOW + 60 };
const check = (claims, opts = {}) => verifyMachineToken(mint({ ...base, ...claims }, opts.mintSecret ?? SECRET, opts.ver), opts.secret ?? SECRET, NOW);

test('V1 a good token answers its claims, at both edges of its life', async () => {
  assert.deepEqual(await check({}), base);
  assert.deepEqual(await check({ r: 'lane' }), { ...base, r: 'lane' });
  assert.equal((await check({ iat: NOW - 10, exp: NOW + 1 })).exp, NOW + 1);
  assert.equal((await check({ exp: NOW + DAY })).exp, NOW + DAY, 'a life of exactly 24 h');
  assert.equal((await check({ p: 'a'.repeat(64) })).p.length, 64);
  // Only the five claims come back: a sixth is signed but never trusted.
  assert.deepEqual(await check({ admin: true }), base);
});

test('V2 a bad claim or a bad time is null', async () => {
  const bad = {
    'exp = now': { exp: NOW }, 'exp 1 s ago': { iat: NOW - 60, exp: NOW - 1 },
    'life 24 h + 1 s': { exp: NOW + DAY + 1 }, 'an old iat, life over 24 h': { iat: NOW - DAY, exp: NOW + 1 },
    'future iat, exp over 24 h away': { iat: NOW + DAY, exp: NOW + DAY + 60 },
    'exp before iat': { iat: NOW + 100, exp: NOW + 50 },
    'role admin': { r: 'admin' }, 'no role': { r: undefined }, 'role array': { r: ['build'] },
    'empty p': { p: '' }, 'p with a slash': { p: 'alpha/x' }, 'p with a newline': { p: 'alpha\n' },
    'p 65 long': { p: 'a'.repeat(65) }, 'p array': { p: ['alpha'] }, 'no p': { p: undefined },
    'no k': { k: undefined }, 'k with a space': { k: 'BH 1' },
    'exp string': { exp: String(NOW + 60) }, 'exp fraction': { exp: NOW + 1.5 }, 'no iat': { iat: undefined },
    'iat null': { iat: null },
  };
  for (const [name, c] of Object.entries(bad)) assert.equal(await check(c), null, name);
  assert.equal(await check({}, { ver: 'hmt2' }), null, 'version hmt2');
  for (const raw of ['null', '[]', '"alpha"', '{not json', '']) {
    const part = b64(raw);
    assert.equal(await verifyMachineToken(`hmt1.${part}.${sign(part, SECRET)}`, SECRET, NOW), null, `payload ${raw}`);
  }
});

test('V2b the repo claim is optional; a bad one voids the token (BH-12113)', async () => {
  const at = (repo) => verifyMachineToken(mint({ p: 'alpha', k: 'BH-1', r: 'build', repo, iat: 1000, exp: 2000 }, 'tok-fixture-12113'), 'tok-fixture-12113', 1500);
  assert.equal((await at('Acme/alpha-app')).repo, 'Acme/alpha-app');
  assert.equal('repo' in (await at(undefined)), false);
  for (const bad of ['', 'alpha-app', 'Acme/', '/alpha-app', 'Acme/a/b', 'Acme/a b', 'Acme/a\n', null, 7, ['Acme/alpha-app']]) assert.equal(await at(bad), null, JSON.stringify(bad));
});

test('V3 one changed byte in any part, or a wrong part count, is null', async () => {
  const good = mint(base, SECRET);
  assert.ok(await verifyMachineToken(good, SECRET, NOW), 'not vacuous');
  const [v, part, sig] = good.split('.');
  const flip = (s, i) => s.slice(0, i) + (s[i] === 'a' ? 'b' : 'a') + s.slice(i + 1);
  for (const t of [`${flip(v, 0)}.${part}.${sig}`, `${v}.${flip(part, 5)}.${sig}`, `${v}.${part}.${flip(sig, 0)}`,
    `${v}.${part}.${flip(sig, 63)}`, `${v}.${part}.${sig.slice(0, 63)}`, `${v}.${part}.${sig.toUpperCase()}`,
    `${v}.${part}`, `${good}.x`, `${v}.${part}.`, 'hmt1..', 'hmt1', '', null, undefined]) {
    assert.equal(await verifyMachineToken(t, SECRET, NOW), null, String(t).slice(0, 12));
  }
  // Another project's payload under this token's signature.
  assert.equal(await verifyMachineToken(`hmt1.${b64({ ...base, p: 'beta' })}.${sig}`, SECRET, NOW), null);
});

test('V4 rotation voids every token; an unset or blank secret verifies nothing', async () => {
  assert.equal(await check({}, { secret: 'tok-fixture-rotated' }), null);
  for (const s of [undefined, null, '', '  \n']) assert.equal(await verifyMachineToken(mint(base, ''), s, NOW), null, `secret ${JSON.stringify(s)}`);
  assert.ok(await check({}, { secret: `${SECRET}\n` }), 'a trailing newline in the env value is trimmed');
});

async function self(t, auth, env = {}) {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  const res = await worker.fetch(new Request('https://jobs.test/api/machine-token/self', { headers: auth ? { authorization: auth } : {} }),
    { DB: o.DB, HARNESS_SECRET: SECRET, ...env });
  return { status: res.status, body: await res.json() };
}
const CLOCK_S = Date.parse('2026-12-28T10:00:00Z') / 1000;
const live = (c = {}) => ({ p: 'alpha', k: 'BH-1', r: 'build', iat: CLOCK_S, exp: CLOCK_S + 600, ...c });

test('V5 GET /self through the real worker', async (t) => {
  t.mock.timers.enable({ apis: ['Date'], now: CLOCK_S * 1000 }); // the worker reads this clock
  const c = live();
  const ok = await self(t, `Bearer ${mint(c, SECRET)}`); if (!ok) return;
  assert.equal(ok.status, 200);
  assert.deepEqual([ok.body.p, ok.body.k, ok.body.r, ok.body.iat, ok.body.exp], [c.p, c.k, c.r, c.iat, c.exp]);
  const fleet = await self(t, `Bearer ${SECRET}`);
  assert.equal(fleet.status, 400);
  assert.equal(fleet.body.error, 'not a machine token');
  const old = await self(t, 'Bearer tok-fixture-random');
  for (const a of [`Bearer ${mint(c, 'tok-fixture-other')}`, `Bearer ${mint(live({ exp: c.iat - 1 }), SECRET)}`, 'Bearer hmt1.x.y', null]) {
    assert.deepEqual(await self(t, a), old, String(a).slice(0, 14));
  }
  assert.equal(old.status, 401);
  assert.equal(old.body.error, 'unauthorized');
  assert.equal((await self(t, `Bearer ${mint(c, SECRET)}`, { HARNESS_SECRET: '' })).status, 401);
});
