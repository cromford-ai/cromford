import test from 'node:test';
import assert from 'node:assert/strict';
import { onRequest as coord } from '../functions/api/coord/[[path]].js';
import { _resetCertsCache } from '../functions/_lib/access-identity.js';

// BH-11974 Scope 8: every coord write carries the owner proof when Cloudflare
// Access verified the identity, not only the rows flagged boxOps. A read never
// does. Drives the REAL onRequest; the certs URL and both workers are stubbed.
const JOBS = 'https://harness-jobs.operator.workers.dev';
const CONSOLE = 'https://harness-console.operator.workers.dev';
const TEAM = 'team.example.cloudflareaccess.com';
const AUD = 'test-aud-11974';
const BOX = 'box-ops-token-fixture-11974';
const ENV = { HARNESS_SECRET: 'harness-fixture-11974', CF_ACCESS_TEAM_DOMAIN: TEAM, CF_ACCESS_AUD: AUD, BOX_OPS_TOKEN: BOX };

const enc = (o) => Buffer.from(JSON.stringify(o)).toString('base64url');
const KEY = await crypto.subtle.generateKey(
  { name: 'RSASSA-PKCS1-v1_5', modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: 'SHA-256' }, true, ['sign', 'verify']);
const JWK = { ...(await crypto.subtle.exportKey('jwk', KEY.publicKey)), kid: 'kid-11974', alg: 'RS256', use: 'sig' };
// determinism: ok-file clock-now-js the verifier checks exp against the real clock; exp is an offset from this one read.
const NOW_S = Math.floor(Date.now() / 1000);
async function access() {
  const input = `${enc({ alg: 'RS256', kid: 'kid-11974', typ: 'JWT' })}.${enc({ aud: [AUD], iss: `https://${TEAM}`, email: 'owner@example.com', exp: NOW_S + 600, iat: NOW_S - 5, sub: 'u1' })}`;
  const sig = await crypto.subtle.sign('RSASSA-PKCS1-v1_5', KEY.privateKey, new TextEncoder().encode(input));
  return { 'cf-access-authenticated-user-email': 'owner@example.com', 'cf-access-jwt-assertion': `${input}.${Buffer.from(sig).toString('base64url')}` };
}

let seq = 0;
async function forward(method, path, body, headers = {}) {
  const jobs = [];
  const real = globalThis.fetch;
  globalThis.fetch = async (input, init = {}) => {
    const url = typeof input === 'string' ? input : input.url;
    if (url === `https://${TEAM}/cdn-cgi/access/certs`) return new Response(JSON.stringify({ keys: [JWK] }));
    if (url.startsWith(CONSOLE)) return new Response('{}');
    if (url.startsWith(JOBS)) { jobs.push(new Headers(init.headers)); return new Response('{"ok":true}'); }
    throw new Error(`unexpected fetch ${url}`);
  };
  try {
    const res = await coord({
      request: new Request(`https://mc.example.com/api/coord/${path}`, {
        method, headers: { cookie: `dash=bh11974-${++seq}`, 'content-type': 'application/json', ...headers }, ...(body ? { body: JSON.stringify(body) } : {}),
      }),
      env: ENV, params: { path: path.split('?')[0].split('/') },
    });
    assert.equal(jobs.length, 1, `${method} ${path}: status ${res.status}`);
    return [jobs[0].get('x-box-ops-token'), jobs[0].get('x-box-ops-identity')];
  } finally { globalThis.fetch = real; }
}
test.beforeEach(() => _resetCertsCache());

const WRITES = [
  ['PUT', 'flags', { name: 'pause', active: true, reason: 'x' }],
  ['PUT', 'settings', { key: 'wip_limit', value: '3' }],
  ['POST', 'box-commands', { box: 'hub', type: 'reboot' }],
  ['DELETE', 'flags?name=pause&reason=x', null],
];
test('W1 with a verified identity every write carries both headers', async () => {
  for (const [m, p, b] of WRITES) assert.deepEqual(await forward(m, p, b, await access()), [BOX, 'owner@example.com'], `${m} ${p}`);
});
test('W2 with no verified identity no write carries either, a typed header included', async () => {
  for (const [m, p, b] of WRITES) {
    const typed = { 'x-box-ops-token': 'typed-fixture', 'x-box-ops-identity': 'owner@example.com', 'cf-access-authenticated-user-email': 'owner@example.com' };
    assert.deepEqual(await forward(m, p, b, typed), [null, null], `${m} ${p}`);
  }
});
test('W3 a read carries neither', async () => {
  assert.deepEqual(await forward('GET', 'flags', null, await access()), [null, null]);
});
