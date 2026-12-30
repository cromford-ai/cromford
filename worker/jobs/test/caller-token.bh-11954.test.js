import test from 'node:test';
import assert from 'node:assert/strict';
import { mintCaller, verifyCaller, callerOf, allowCaller, ownProject, ownBox, actorOf } from '../src/lib/caller.js';
import { noteLegacy, tokenRevoked } from '../src/lib/caller-policy.js';
import { participantCaller } from '../src/lib/caller-participant.js';
import { parseCallerRule } from '../src/lib/route-families.js';
import { hmacSha256Hex } from '../src/lib/core.js';
import { verdictSigMessage, settingSigMessage } from '../src/routes/verdicts.js';

// BH-11974 (BH-11954 C0): the signed caller token and the four checks on it.
// Pure: no D1 and no network. The clock is the fixed T0.

const T0 = '2026-12-28T10:00:00Z';
const S0 = Date.parse(T0) / 1000;
const KEY = 'sig-key-fixture-11974';
const BEARER = 'bearer-fixture-11974';
const ENV = {
  HUMAN_VERDICT_SIG_KEY: KEY, HARNESS_SECRET: BEARER, LEAD_VERDICT_TOKEN: 'lead-fixture-11974',
  HUMAN_VERDICT_TOKEN: 'human-fixture-11974', BOX_OPS_TOKEN: 'boxops-fixture-11974', BOX_OPS_OWNERS: 'owner@example.test',
};
const claims = (over = {}) => ({ k: 'hub', n: 'hub', p: ['*'], iat: S0, exp: S0 + 3600, ...over });
const box = (over = {}) => claims({ k: 'box', n: 'box-a', p: ['project-3'], ...over });
const req = (headers) => new Request('https://jobs.test/api/x', { headers });
const bearer = (tok, more = {}) => req({ authorization: `Bearer ${tok}`, ...more });
const b64u = (o) => Buffer.from(JSON.stringify(o)).toString('base64url');
// A token signed with the real key over whatever claims the case gives, so a
// refusal is the claim rule's and not the signature's.
const forge = async (c) => { const b = b64u(c); return `hc1.${b}.${await hmacSha256Hex(KEY, `bh-caller-v1\n${b}`)}`; };
const as = async (c, more) => callerOf(bearer(await mintCaller(ENV, c, T0), more), ENV, T0);
const refusal = async (res, error) => {
  assert.ok(res instanceof Response, `want a refusal, got ${JSON.stringify(res)}`);
  assert.equal(res.status, 403);
  assert.equal((await res.json()).error, error);
};

test('T1 a minted token has the hc1 form and verifies to its claims', async () => {
  const tok = await mintCaller(ENV, claims({ j: 'chat' }), T0);
  assert.match(tok, /^hc1\.[A-Za-z0-9_-]+\.[0-9a-f]{64}$/);
  const got = await verifyCaller(ENV, tok, T0);
  assert.deepEqual([got.k, got.n, got.p, got.j, got.iat, got.exp], ['hub', 'hub', ['*'], 'chat', S0, S0 + 3600]);
  assert.ok(await verifyCaller(ENV, await forge(claims()), T0), 'not vacuous: forge() signs a valid token');
});

test('T2 a broken, unsigned or foreign signature is refused', async () => {
  const tok = await mintCaller(ENV, claims(), T0);
  const [, body, sig] = tok.split('.');
  const flip = (s) => (s[0] === 'a' ? 'b' : 'a') + s.slice(1);
  const row = { repo: 'o/r', pr: 1, head_sha: 'a'.repeat(40), verdict: 'MERGE' };
  const bad = {
    'no signature': `hc1.${body}`,
    'empty signature': `hc1.${body}.`,
    'one changed signature byte': `hc1.${body}.${flip(sig)}`,
    'one changed claim byte': `hc1.${body.slice(0, -1)}${body.at(-1) === 'A' ? 'B' : 'A'}.${sig}`,
    'other claims under this signature': `hc1.${b64u(claims({ n: 'other' }))}.${sig}`,
    'a verdict signature': `hc1.${body}.${await hmacSha256Hex(KEY, verdictSigMessage(row, T0))}`,
    'a setting signature': `hc1.${body}.${await hmacSha256Hex(KEY, settingSigMessage('caller', body))}`,
    'no message prefix': `hc1.${body}.${await hmacSha256Hex(KEY, body)}`,
    'another key': `hc1.${body}.${await hmacSha256Hex('other-fixture-key', `bh-caller-v1\n${body}`)}`,
    'signed but not JSON': `hc1.AAAA.${await hmacSha256Hex(KEY, 'bh-caller-v1\nAAAA')}`,
  };
  for (const [why, t] of Object.entries(bad)) assert.equal(await verifyCaller(ENV, t, T0), null, why);
  assert.equal(await verifyCaller({ ...ENV, HUMAN_VERDICT_SIG_KEY: ' ' }, tok, T0), null, 'no signing key');
});

const BAD_CLAIMS = {
  'kind Hub': claims({ k: 'Hub' }),
  'kind with a space': claims({ k: ' hub' }),
  'kind legacy': claims({ k: 'legacy' }),
  'kind __proto__': claims({ k: '__proto__' }),
  'no name': claims({ n: '' }),
  'padded name': box({ n: ' box-a' }),
  'name not a string': box({ n: 7 }),
  '* in a box token': box({ p: ['*'] }),
  '* in a lane token': claims({ k: 'lane', n: 'l', p: ['*'] }),
  '* beside a name': claims({ p: ['*', 'project-3'] }),
  'p not a list': box({ p: 'project-3' }),
  'padded project': box({ p: ['project-3 '] }),
  '41 projects': box({ p: Array.from({ length: 41 }, (_, i) => `p${i}`) }),
  'job in upper case': claims({ j: 'Chat' }),
  'job over 64': claims({ j: 'a'.repeat(65) }),
  'exp not an integer': claims({ exp: S0 + 0.5 }),
  'iat a string': claims({ iat: String(S0) }),
  'exp before iat': claims({ exp: S0 - 1 }),
};
test('T3 mint and verify apply the same claim rules', async () => {
  for (const [why, c] of Object.entries(BAD_CLAIMS)) {
    await assert.rejects(mintCaller(ENV, c, T0), `mint: ${why}`);
    assert.equal(await verifyCaller(ENV, await forge(c), T0), null, `verify: ${why}`);
  }
  assert.ok(await mintCaller(ENV, box({ p: Array.from({ length: 40 }, (_, i) => `p${i}`) }), T0), '40 projects pass');
  await assert.rejects(mintCaller({ HARNESS_SECRET: BEARER }, claims(), T0), 'no signing key');
});

test('T4 a token is dead at exp, alive one second before', async () => {
  const tok = await mintCaller(ENV, claims({ exp: S0 + 60 }), T0);
  assert.ok(await verifyCaller(ENV, tok, '2026-12-28T10:00:59Z'));
  assert.equal(await verifyCaller(ENV, tok, '2026-12-28T10:01:00Z'), null);
});

test('T5 a bad hc1 token never falls back, whatever else the request carries', async () => {
  const tok = await mintCaller(ENV, claims({ exp: S0 + 60 }), T0);
  const more = { 'x-human-verdict-token': ENV.HUMAN_VERDICT_TOKEN, 'x-lead-verdict-token': ENV.LEAD_VERDICT_TOKEN };
  assert.equal(await callerOf(bearer(tok, more), ENV, '2026-12-28T11:00:00Z'), null, 'expired');
  assert.equal(await callerOf(bearer('hc1.x.y', more), ENV, T0), null, 'malformed');
  // Even when the fleet secret itself has the token's prefix.
  assert.equal(await callerOf(bearer('hc1.x.y'), { ...ENV, HARNESS_SECRET: 'hc1.x.y' }, T0), null);
});

test('T6 the old bearer reads as legacy, lead, console or operator', async () => {
  const kind = async (more, tok = BEARER) => (await callerOf(bearer(tok, more), ENV, T0))?.kind ?? null;
  const ops = { 'x-box-ops-token': ENV.BOX_OPS_TOKEN };
  assert.equal(await kind({}), 'legacy');
  assert.equal(await kind({ 'x-lead-verdict-token': ENV.LEAD_VERDICT_TOKEN }), 'lead');
  assert.equal(await kind({ 'x-lead-verdict-token': 'wrong' }), 'legacy');
  assert.equal(await kind(ops), 'console', 'the token with no identity');
  assert.equal(await kind({ ...ops, 'x-box-ops-identity': 'guest@example.test' }), 'console');
  assert.equal(await kind({ ...ops, 'x-box-ops-identity': 'owner@example.test' }), 'operator');
  assert.equal(await kind({ 'x-human-verdict-token': ENV.HUMAN_VERDICT_TOKEN }), 'operator');
  assert.equal(await kind({ 'x-box-ops-token': BEARER }), 'legacy', 'the fleet secret is not the console token');
  assert.equal(await kind({ ...ops }, BEARER.toUpperCase()), null, 'the bearer in upper case');
  assert.equal(await callerOf(req({ ...ops }), ENV, T0), null, 'no bearer at all');
});

test('T7 allowCaller: kinds, hub purposes, operator over console', async () => {
  const ok = (c, rule) => allowCaller(c, parseCallerRule(rule)) === null;
  const hub = await as(claims()); const chat = await as(claims({ j: 'chat' })); const chatter = await as(claims({ j: 'chatter' }));
  const op = await as(claims({ k: 'operator', n: 'op' })); const b = await as(box({ j: 'chat' }));
  assert.ok(ok(hub, '!hub') && ok(chat, 'hub'), 'plain hub takes any hub token');
  assert.ok(ok(chat, 'hub:chat') && !ok(hub, 'hub:chat') && !ok(chatter, 'hub:chat') && !ok(b, 'hub:chat'));
  assert.ok(ok(b, 'box:own,hub') && !ok(b, 'hub,builder'));
  assert.ok(ok(op, 'console') && ok(op, 'operator') && !ok(op, 'hub'));
  assert.ok(!ok({ kind: 'console', name: 'console', projects: ['*'] }, 'operator'), 'console is not operator');
  await refusal(allowCaller(b, parseCallerRule('hub')), 'caller_not_allowed');
  await refusal(allowCaller(null, parseCallerRule('hub')), 'caller_not_allowed');
});

test('T8 ownProject compares whole names', async () => {
  // Fixture names: the public copy gives a client's two names (x and x-os) one
  // alias, so a real pair cannot show the difference there.
  const b = await as(box({ p: ['fixture', 'sample-os'] }));
  assert.equal(ownProject(b, 'fixture'), null);
  for (const p of ['fixture-os', 'sample', 'FIXTURE', '*', '', undefined, null]) await refusal(ownProject(b, p), 'project_not_yours');
  assert.equal(ownProject(await as(claims()), 'any-project'), null);
  assert.equal(ownProject({ kind: 'legacy' }, 'any-project'), null);
  await refusal(ownProject(null, 'fixture'), 'project_not_yours');
});

test('T9 ownBox: a box is its own name; hub, operator and console may name one', async () => {
  const b = await as(box({ n: 'box-ab' }));
  assert.equal(ownBox(b, 'box-ab'), 'box-ab');
  assert.equal(ownBox(b, ''), 'box-ab');
  assert.equal(ownBox(b, undefined), 'box-ab');
  for (const n of ['box-a', 'box-abc', 'BOX-AB', 'hub']) await refusal(ownBox(b, n), 'not_your_name');
  const hub = await as(claims());
  assert.equal(ownBox(hub, 'hub'), 'hub');
  assert.equal(ownBox(hub, 'box-a'), 'box-a');
  assert.equal(ownBox(await as(claims({ k: 'operator', n: 'op' })), 'box-a'), 'box-a');
  assert.equal(ownBox({ kind: 'console', name: 'console' }, 'box-a'), 'box-a');
  assert.equal(ownBox({ kind: 'legacy' }, 'box-a'), 'box-a');
  for (const k of ['builder', 'lane', 'enrol']) await refusal(ownBox(await as(box({ k })), 'box-a'), 'not_your_name');
  await refusal(ownBox(null, 'box-a'), 'not_your_name');
});

test('T10 actorOf is the proven name, the body value only for legacy', async () => {
  assert.equal(actorOf(await as(box()), 'someone-else'), 'box-a');
  assert.equal(actorOf({ kind: 'legacy', name: null }, 'typed'), 'typed');
  const op = await callerOf(bearer(BEARER, { 'x-box-ops-token': ENV.BOX_OPS_TOKEN, 'x-box-ops-identity': 'Owner@Example.test' }), ENV, T0);
  assert.equal(actorOf(op, 'typed'), 'owner@example.test');
});

test('T11 the seams of the later slices are inert', async () => {
  assert.equal(noteLegacy({}, { kind: 'legacy' }, 'jobs'), undefined);
  assert.equal(await tokenRevoked(ENV, claims()), false);
  assert.equal(await participantCaller(bearer('x'), ENV, T0), null);
});
