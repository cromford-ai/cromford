import test from 'node:test';
import assert from 'node:assert/strict';
import { onRequest as coord, ROUTES } from '../functions/api/coord/[[path]].js';
import { _resetCertsCache } from '../functions/_lib/access-identity.js';
import { stampOwner } from '../functions/_lib/coord-writes.js';
import { makeQuarantineAction } from '../src/lib/ci-health.js';

// BH-11760: the worker refuses an active=1 quarantine with no owner and never
// uses the actor in its place. The /ci QUARANTINE toggle's owner is stamped by
// the coord proxy from the Access-verified person, only on an ON with access
// 'on'; the browser never names it. With Access off no owner travels, the
// worker's 400 comes back, and the screen says why in words. Drives the REAL
// onRequest with a stubbed certs URL and jobs worker: 0 network calls.

const JOBS = 'https://harness-jobs.operator.workers.dev';
const CONSOLE = 'https://harness-console.operator.workers.dev';
const TEAM = 'team.example.cloudflareaccess.com';
const CERTS = `https://${TEAM}/cdn-cgi/access/certs`;
const AUD = 'test-aud-11760';
const SECRET = 'test-harness-secret-fixture-11760';
const ENV_ON = { HARNESS_SECRET: SECRET, CF_ACCESS_TEAM_DOMAIN: TEAM, CF_ACCESS_AUD: AUD };
const ENV_OFF = { HARNESS_SECRET: SECRET };
const EMAIL = 'dana@example.com';
const OWNER_400 = 'owner required on active=1: the person who answers for this quarantine';

const b64u = (bytes) => Buffer.from(bytes).toString('base64url');
const enc = (obj) => b64u(Buffer.from(JSON.stringify(obj)));
const KEY = await crypto.subtle.generateKey(
  { name: 'RSASSA-PKCS1-v1_5', modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: 'SHA-256' },
  true, ['sign', 'verify']);
const KID = 'kid-11760';
const JWK = { ...(await crypto.subtle.exportKey('jwk', KEY.publicKey)), kid: KID, alg: 'RS256', use: 'sig' };

// determinism: ok-file clock-now-js the one clock read is NOW below, captured
// once at load. exp/iat are OFFSETS from it (the verifier checks exp against
// the real clock); no case asserts a calendar date.
const NOW = Date.now();
const nowS = () => Math.floor(NOW / 1000);
async function jwt() {
  const claims = { aud: [AUD], iss: `https://${TEAM}`, email: EMAIL, exp: nowS() + 600, iat: nowS() - 5, sub: 'u1' };
  const input = `${enc({ alg: 'RS256', kid: KID, typ: 'JWT' })}.${enc(claims)}`;
  const sig = await crypto.subtle.sign('RSASSA-PKCS1-v1_5', KEY.privateKey, new TextEncoder().encode(input));
  return `${input}.${b64u(new Uint8Array(sig))}`;
}
const accessHeaders = async () => ({ 'cf-access-authenticated-user-email': EMAIL, 'cf-access-jwt-assertion': await jwt() });

// The jobs worker stub answers like the real route: an active=1 body with no
// owner is the 400, everything else is 200.
function stub() {
  const jobs = [];
  const real = globalThis.fetch;
  globalThis.fetch = async (input, init = {}) => {
    const url = typeof input === 'string' ? input : input.url;
    if (url === CERTS) return new Response(JSON.stringify({ keys: [JWK] }), { status: 200 });
    if (url.startsWith(CONSOLE)) return new Response('{}', { status: 200 });
    if (url.startsWith(JOBS)) {
      jobs.push({ url, method: init.method, body: init.body });
      const b = JSON.parse(init.body || '{}');
      if ((b.active === 1 || b.active === true) && !b.owner) {
        return new Response(JSON.stringify({ error: OWNER_400 }), { status: 400, headers: { 'content-type': 'application/json' } });
      }
      return new Response('{"ok":true}', { status: 200, headers: { 'content-type': 'application/json' } });
    }
    throw new Error(`unexpected fetch ${url}`);
  };
  return { jobs, restore: () => { globalThis.fetch = real; } };
}

let seq = 0;
async function putQ(body, env, headers = {}) {
  const s = stub();
  try {
    const res = await coord({
      request: new Request('https://mc.example.com/api/coord/metrics/flakes/quarantine', {
        method: 'PUT',
        headers: { cookie: `dash=q11760-${++seq}`, 'content-type': 'application/json', ...headers },
        body: JSON.stringify(body),
      }),
      env,
      params: { path: ['metrics', 'flakes', 'quarantine'] },
    });
    return { status: res.status, answer: await res.json(), jobs: s.jobs };
  } finally { s.restore(); }
}

// The body the worker got, as the fields this ticket owns. JSON carries no
// undefined, so an undefined slot means the key was not sent.
const sent = (job) => {
  const b = JSON.parse(job.body);
  return [b.repo, b.test, b.active, b.reason, b.owner, b.actor];
};

const ON = { repo: 'example-org/x', test: 't1', active: 1, reason: 'flaky on arm' };

test.beforeEach(() => _resetCertsCache());

test('Q1 the quarantine row is flagged stampOwner and its allowlist still has no owner', () => {
  const row = ROUTES.find((w) => w.method === 'PUT' && w.path === 'metrics/flakes/quarantine');
  assert.equal(row.stampOwner, true);
  assert.deepEqual(row.body, ['repo', 'test', 'active', 'reason']);
  assert.equal(ROUTES.filter((w) => w.stampOwner).length, 1, 'no other row stamps an owner');
});

test('Q2 Access on: an ON forwards owner = the verified person; a forged owner never travels', async () => {
  const r = await putQ({ ...ON, owner: 'forged', actor: 'forged' }, ENV_ON, await accessHeaders());
  assert.equal(r.status, 200, JSON.stringify(r.answer));
  assert.equal(r.jobs.length, 1);
  assert.deepEqual(sent(r.jobs[0]), [ON.repo, ON.test, 1, ON.reason, EMAIL, EMAIL]);
  const t = await putQ({ ...ON, active: true }, ENV_ON, await accessHeaders());
  assert.equal(JSON.parse(t.jobs[0].body).owner, EMAIL, 'active true is an ON too');
});

test('Q3 Access on: an OFF carries no owner (the worker keeps the row\'s owner)', async () => {
  const r = await putQ({ ...ON, active: 0, owner: 'forged' }, ENV_ON, await accessHeaders());
  assert.equal(r.status, 200);
  assert.deepEqual(sent(r.jobs[0]), [ON.repo, ON.test, 0, ON.reason, undefined, EMAIL]);
});

test('Q4 Access off (or unverified): an ON carries no owner and the 400 reaches the browser', async () => {
  for (const [env, headers] of [[ENV_OFF, {}], [ENV_ON, { 'cf-access-authenticated-user-email': EMAIL }]]) {
    const r = await putQ({ ...ON, owner: 'forged' }, env, headers);
    assert.equal(r.jobs.length, 1);
    assert.deepEqual(sent(r.jobs[0]), [ON.repo, ON.test, 1, ON.reason, undefined, 'console'], 'no owner, never "console"');
    assert.equal(r.status, 400);
    assert.equal(r.answer.error, OWNER_400);
  }
  const off = await putQ({ ...ON, active: 0 }, ENV_OFF);
  assert.equal(off.status, 200, 'an OFF still works with Access off');
});

test('Q5 stampOwner: only a flagged row, only an ON, only access on', () => {
  const on = { access: 'on', actor: EMAIL };
  assert.deepEqual(stampOwner({ stampOwner: true }, on, { active: 1 }), { active: 1, owner: EMAIL });
  assert.deepEqual(stampOwner({}, on, { active: 1, owner: 'x' }), { active: 1, owner: 'x' }, 'an unflagged row is untouched');
  for (const access of ['off', 'unverified', 'unrecordable']) {
    assert.deepEqual(stampOwner({ stampOwner: true }, { access, actor: 'console' }, { active: 1, owner: 'x' }), { active: 1 }, access);
  }
  assert.deepEqual(stampOwner({ stampOwner: true }, on, { active: 0 }), { active: 0 });
  assert.deepEqual(stampOwner({ stampOwner: true }, null, { active: 1 }), { active: 1 });
});

test('Q6 the toggle: the browser payload has no owner, and the owner 400 is a clear in-app message', async () => {
  const msgs = [];
  const puts = [];
  const err = Object.assign(new Error(OWNER_400), { status: 400 });
  const act = makeQuarantineAction({
    confirm: async (opts) => { opts.form.reason = 'flaky on arm'; return true; },
    put: async (b) => { puts.push(b); throw err; },
    reload: () => assert.fail('no reload on a refusal'),
    onMsg: (m) => msgs.push(m),
  });
  await act('example-org/x', { test: 't1', quarantined: false, toggleable: true });
  assert.deepEqual(puts, [{ repo: 'example-org/x', test: 't1', active: 1, reason: 'flaky on arm' }]);
  assert.equal(msgs.length, 1);
  assert.equal(msgs[0].ok, false);
  assert.match(msgs[0].text, /^quarantine ON for t1 refused — it needs an owner/);
  assert.match(msgs[0].text, /Cloudflare Access is not on/);
});
