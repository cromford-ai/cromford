import test from 'node:test';
import assert from 'node:assert/strict';
import { onRequest as coord, ROUTES } from '../functions/api/coord/[[path]].js';
import { _resetCertsCache } from '../functions/_lib/access-identity.js';

// BH-9473: the console PROJECT ACCOUNTS screen writes claude_auth.<p> and
// runner_lock.<p>, which the worker accepts only with a person's proof. The
// fragment row PUT settings/owner (coord-writes.d/9473-settings-owner.js) is
// flagged boxOps, so Pages forwards the box-ops proof (x-box-ops-token + the
// Access-verified x-box-ops-identity) on it, and only when Access verified the
// identity. The WRITES row PUT settings has no flag; since BH-11974 the proxy
// sends the proof on every write, flag or not. Drives the REAL onRequest with a stubbed
// certs URL and jobs worker (the coord-box-ops.bh-9262 pattern): 0 network calls.

const JOBS = 'https://harness-jobs.operator.workers.dev';
const CONSOLE = 'https://harness-console.operator.workers.dev';
const TEAM = 'team.example.cloudflareaccess.com';
const CERTS = `https://${TEAM}/cdn-cgi/access/certs`;
const AUD = 'test-aud-9473';
const SECRET = 'test-harness-secret-fixture-9473';
const BOX = 'box-ops-token-fixture-9473';
const ENV_ON = { HARNESS_SECRET: SECRET, CF_ACCESS_TEAM_DOMAIN: TEAM, CF_ACCESS_AUD: AUD, BOX_OPS_TOKEN: BOX };

const b64u = (bytes) => Buffer.from(bytes).toString('base64url');
const enc = (obj) => b64u(Buffer.from(JSON.stringify(obj)));
const KEY = await crypto.subtle.generateKey(
  { name: 'RSASSA-PKCS1-v1_5', modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: 'SHA-256' },
  true, ['sign', 'verify']);
const KID = 'kid-9473';
const JWK = { ...(await crypto.subtle.exportKey('jwk', KEY.publicKey)), kid: KID, alg: 'RS256', use: 'sig' };

// determinism: ok-file clock-now-js the one clock read is NOW below, captured
// once at load. exp/iat are OFFSETS from it (the verifier checks exp against
// the real clock); no case asserts a calendar date.
const NOW = Date.now();
const nowS = () => Math.floor(NOW / 1000);
async function jwt() {
  const claims = { aud: [AUD], iss: `https://${TEAM}`, email: 'owner@example.com', exp: nowS() + 600, iat: nowS() - 5, sub: 'u1' };
  const input = `${enc({ alg: 'RS256', kid: KID, typ: 'JWT' })}.${enc(claims)}`;
  const sig = await crypto.subtle.sign('RSASSA-PKCS1-v1_5', KEY.privateKey, new TextEncoder().encode(input));
  return `${input}.${b64u(new Uint8Array(sig))}`;
}
const accessHeaders = async () => ({ 'cf-access-authenticated-user-email': 'owner@example.com', 'cf-access-jwt-assertion': await jwt() });

function stub() {
  const jobs = [];
  const real = globalThis.fetch;
  globalThis.fetch = async (input, init = {}) => {
    const url = typeof input === 'string' ? input : input.url;
    if (url === CERTS) return new Response(JSON.stringify({ keys: [JWK] }), { status: 200 });
    if (url.startsWith(CONSOLE)) return new Response('{}', { status: 200 });
    if (url.startsWith(JOBS)) {
      jobs.push({ url, method: init.method, headers: { ...init.headers }, body: init.body });
      return new Response('{"ok":true}', { status: 200, headers: { 'content-type': 'application/json' } });
    }
    throw new Error(`unexpected fetch ${url}`);
  };
  return { jobs, restore: () => { globalThis.fetch = real; } };
}

let seq = 0;
async function putSetting(body, headers = {}, path = 'settings/owner') {
  const s = stub();
  try {
    const res = await coord({
      request: new Request(`https://mc.example.com/api/coord/${path}`, {
        method: 'PUT',
        headers: { cookie: `dash=settings9473-${++seq}`, 'content-type': 'application/json', ...headers },
        body: JSON.stringify(body),
      }),
      env: ENV_ON,
      params: { path: path.split('/') },
    });
    return { status: res.status, jobs: s.jobs };
  } finally { s.restore(); }
}
const lower = (h) => Object.fromEntries(Object.entries(h).map(([k, v]) => [k.toLowerCase(), v]));

test.beforeEach(() => _resetCertsCache());

test('P1 the fragment row PUT settings/owner carries boxOps: true; PUT settings does not', () => {
  const rows = ROUTES.filter((r) => r.method === 'PUT' && r.path === 'settings/owner');
  assert.equal(rows.length, 1);
  assert.equal(rows[0].boxOps, true);
  assert.deepEqual(rows[0].body, ['key', 'value', 'note', 'reason'], 'the same body allow-list as PUT settings');
  const knob = ROUTES.filter((r) => r.method === 'PUT' && r.path === 'settings');
  assert.equal(knob.length, 1);
  assert.equal(knob[0].boxOps, undefined, 'the flag stays on the owner row only');
});

test('P2 with a verified Access identity, the forwarded PUT carries the token and the identity', async () => {
  const r = await putSetting({ key: 'claude_auth.alpha', value: 'api-key' }, await accessHeaders());
  assert.equal(r.status, 200);
  assert.equal(r.jobs.length, 1);
  assert.equal(r.jobs[0].method, 'PUT');
  assert.equal(r.jobs[0].url, `${JOBS}/api/settings/owner`);
  const h = lower(r.jobs[0].headers);
  assert.equal(h['x-box-ops-token'], BOX);
  assert.equal(h['x-box-ops-identity'], 'owner@example.com');
  const sent = JSON.parse(r.jobs[0].body);
  assert.equal(sent.key, 'claude_auth.alpha');
  assert.equal(sent.value, 'api-key');
});

test('P3 without an Access identity, the forwarded PUT carries neither header', async () => {
  const r = await putSetting({ key: 'claude_auth.alpha', value: 'api-key' });
  assert.equal(r.jobs.length, 1, `status ${r.status}`);
  const h = lower(r.jobs[0].headers);
  assert.equal(h['x-box-ops-token'], undefined);
  assert.equal(h['x-box-ops-identity'], undefined);
});

// TEST-CHANGE (BH-11974): this write carried neither header. Every coord write
// now carries the verified identity; the worker decides what it is worth.
test('P4 PUT settings (an ordinary knob) carries the owner proof with an Access identity', async () => {
  const r = await putSetting({ key: 'wip_limit', value: '3' }, await accessHeaders(), 'settings');
  assert.equal(r.jobs.length, 1, `status ${r.status}`);
  assert.equal(r.jobs[0].url, `${JOBS}/api/settings`);
  const h = lower(r.jobs[0].headers);
  assert.equal(h['x-box-ops-token'], BOX);
  assert.equal(h['x-box-ops-identity'], 'owner@example.com');
});
