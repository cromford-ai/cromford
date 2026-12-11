// BH-8266 (BH-7978.1): the Fly and dedicated box choices in the console.
//
// H* drive the seam (src/api-fly.js) and the pure helpers
// (src/lib/fly-settings.js). H5 and H6 go through the real `api` object of
// src/api.js with a stubbed fetch, so they prove the request that leaves the
// page: method, URL, headers and body. 0 vendor calls: fetch is a local stub.

import test from 'node:test';
import assert from 'node:assert/strict';
import { installDom } from './helpers/fake-dom.bh-5750.js';

installDom();

const {
  flySettingsFrom, boxRunInputs, tailscaleScope, FLY_SCOPE, boxChoices, provisionGate,
  FLY_GATE_TEXT, FLY_TOKEN_HREF
} = await import('../src/lib/fly-settings.js');
const { saveFlyOrg, provisionBox } = await import('../src/api-fly.js');
const { api } = await import('../src/api.js');

// TEST-CHANGE (BH-11684): owned-field asserts in place of whole-object deep-equals (payload-pin lint).
// Every key the test pinned before is still pinned; only an extra key a later ticket adds no longer fails.
function assertOwned(actual, expected, msg = '') {
  assert.ok(actual && typeof actual === 'object', `${msg} is an object`);
  for (const [k, v] of Object.entries(expected)) assert.deepEqual(actual[k], v, `${msg} .${k}`);
}

const row = (key, value) => ({ key, value, note: null, updated_at: '2026-12-04T00:00:00Z' });

// A fetch stub that keeps the headers too (routedFetch does not).
function stubFetch(route) {
  const calls = [];
  globalThis.fetch = async (url, init = {}) => {
    const u = String(url);
    const method = init.method || 'GET';
    const body = init.body ? JSON.parse(init.body) : undefined;
    calls.push({ url: u, method, body, headers: { ...(init.headers || {}) } });
    const [status, payload] = route(u, method, body);
    return { ok: status >= 200 && status < 300, status, text: async () => JSON.stringify(payload) };
  };
  return calls;
}

// ------------------------------------------------------------- H1 settings read

test('H1 flySettingsFrom adds the trimmed box image; api.flySettings reads it through the seam', async () => {
  const s = flySettingsFrom({ settings: [
    row('fly.org', ' acme '), row('fly.token_present', '1'),
    row('tailscale.key_present', '0'), row('onboard.box_image', '  registry.fly.io/box:7  ')
  ] });
  assertOwned(s, { org: 'acme', tokenPresent: true, tailscalePresent: false, boxImage: 'registry.fly.io/box:7' }, 'flySettingsFrom');
  assert.equal(flySettingsFrom([]).boxImage, '');
  assert.equal(flySettingsFrom(null).boxImage, '');
  assert.equal(flySettingsFrom([row('onboard.box_image', null)]).boxImage, '');

  const calls = stubFetch((u, m) => (u === '/api/coord/settings' && m === 'GET'
    ? [200, { settings: [row('fly.token_present', '1'), row('onboard.box_image', 'img:1')] }]
    : [404, { error: 'unrouted' }]));
  const got = await api.flySettings();
  assertOwned(got, { org: '', tokenPresent: true, tailscalePresent: false, boxImage: 'img:1' }, 'api.flySettings');
  assert.deepEqual(calls.map((c) => `${c.method} ${c.url}`), ['GET /api/coord/settings']);
});

// ------------------------------------------------------------- H2 box choices

test('H2 boxChoices: shared always on; dedicated and fly closed with the gate text unless the token is present', () => {
  const ids = (cs) => cs.map((c) => c.id);
  const open = boxChoices({ tokenPresent: true });
  assert.deepEqual(ids(open), ['shared', 'dedicated', 'fly']);
  for (const c of open) {
    assert.equal(c.disabled, false, c.id);
    assert.equal(c.reason, undefined, c.id);
    assert.ok(c.label && c.hint, c.id);
  }
  // Closed: no row, '0', 'true', '11', ' 0 ', a failed read (no settings).
  const closedRows = [[], [row('fly.token_present', '0')], [row('fly.token_present', 'true')],
    [row('fly.token_present', '11')], [row('fly.token_present', ' 0 ')]];
  const closedInputs = [...closedRows.map((rows) => flySettingsFrom(rows)), {}, undefined, { tokenPresent: 'true' }];
  for (const input of closedInputs) {
    const cs = boxChoices(input);
    assert.deepEqual(ids(cs), ['shared', 'dedicated', 'fly']);
    assert.equal(cs[0].disabled, false);
    for (const c of cs.slice(1)) {
      assert.equal(c.disabled, true, `${c.id} ${JSON.stringify(input)}`);
      assert.equal(c.reason, FLY_GATE_TEXT);
      assert.equal(c.href, FLY_TOKEN_HREF);
    }
  }
  // Open: '1' and ' 1 '.
  for (const v of ['1', ' 1 ']) {
    assert.ok(boxChoices(flySettingsFrom([row('fly.token_present', v)])).every((c) => !c.disabled), v);
  }
});

// ------------------------------------------------------------- H3 provision gate

test('H3 provisionGate gives its reasons in order: no token, Tailscale off, no box image', () => {
  const full = { tokenPresent: true, boxImage: 'img:1', path: 'dedicated', tailscale: true };
  assert.deepEqual(provisionGate(full), { enabled: true });

  // No token wins over every other reason.
  const noToken = provisionGate({ ...full, tokenPresent: false, tailscale: false, boxImage: '' });
  assertOwned(noToken, { enabled: false, reason: FLY_GATE_TEXT, href: FLY_TOKEN_HREF }, 'provisionGate no token');

  // Tailscale off on dedicated wins over no box image.
  const tsOff = provisionGate({ ...full, tailscale: false, boxImage: '' });
  assert.equal(tsOff.enabled, false);
  assert.match(tsOff.reason, /Tailscale off needs a box you already have/);
  assert.equal(tsOff.href, undefined);

  for (const boxImage of ['', '   ', undefined]) {
    const g = provisionGate({ ...full, boxImage });
    assert.equal(g.enabled, false, JSON.stringify(boxImage));
    assert.equal(g.reason, 'Set the box image first');
    assert.equal(g.href, '/config/setting/onboard.box_image');
  }
  assert.equal(provisionGate({}).enabled, false);
  assert.equal(provisionGate().reason, FLY_GATE_TEXT);
});

// ------------------------------------------------------------- H4 fly path

test('H4 the fly path does not read the box image or Tailscale', () => {
  for (const boxImage of ['', '  ', undefined]) {
    assert.deepEqual(provisionGate({ tokenPresent: true, boxImage, path: 'fly', tailscale: false }), { enabled: true });
  }
  assert.equal(provisionGate({ tokenPresent: false, path: 'fly' }).reason, FLY_GATE_TEXT);
});

// ------------------------------------------------------------- scopes and run inputs

test('H4b the scope builders and boxRunInputs', () => {
  assert.equal(FLY_SCOPE('acme'), 'fleet:fly:acme');
  assert.equal(tailscaleScope('acme-os'), 'fleet:tailscale:acme-os');
  assert.equal(tailscaleScope(' acme-os '), 'fleet:tailscale:acme-os');
  for (const bad of ['', 'Acme', '-acme', 'a_b', 'a'.repeat(41), undefined, 'a/b']) {
    assert.equal(tailscaleScope(bad), null, String(bad));
  }
  assert.deepEqual(boxRunInputs({ project: 'acme', repo: 'o/acme', path: 'dedicated', tailscale: true }),
    { project: 'acme', repo: 'o/acme', box: 'dedicated', stations: 'box', tailscale: 'on' });
  assert.deepEqual(boxRunInputs({ project: 'acme', repo: 'o/acme', path: 'dedicated', tailscale: false }),
    { project: 'acme', repo: 'o/acme', box: 'dedicated', stations: 'box', tailscale: 'off' });
  // The pool path carries no tailscale field.
  assert.deepEqual(boxRunInputs({ project: 'acme', repo: 'o/acme', path: 'fly', tailscale: true }),
    { project: 'acme', repo: 'o/acme', box: 'fly', stations: 'box' });
});

// ------------------------------------------------------------- H5 fly.org write

test('H5 saveFlyOrg refuses a bad slug with no PUT and sends one PUT for a good one', async () => {
  const calls = stubFetch((u, m) => (u === '/api/coord/settings' && m === 'PUT'
    ? [200, { ok: true }] : [404, { error: 'unrouted' }]));
  for (const bad of ['', 'Acme', '-acme', 'a b', 'a'.repeat(64)]) {
    await assert.rejects(saveFlyOrg(api, bad), /lower-case letters, digits and -/, bad);
  }
  assert.equal(calls.length, 0);

  await saveFlyOrg(api, '  acme-fly ');
  assert.equal(calls.length, 1);
  assert.equal(calls[0].method, 'PUT');
  assert.equal(calls[0].url, '/api/coord/settings');
  assert.deepEqual(calls[0].body, { key: 'fly.org', value: 'acme-fly', reason: 'fleet machines page: fly org' });
});

// ------------------------------------------------------------- H6 provision call

test('H6 provisionBox sends one keyed POST of a box-only run', async () => {
  const calls = stubFetch((u, m) => (u === '/api/coord/onboarding/runs' && m === 'POST'
    ? [201, { id: 'ob_1', state: 'queued', created: true }] : [404, { error: 'unrouted' }]));
  const res = await provisionBox(api, { project: 'acme', repo: 'o/acme', path: 'dedicated', tailscale: true }, 'key-12345678');
  assertOwned(res, { id: 'ob_1', state: 'queued', created: true }, 'provisionBox result');
  assert.equal(calls.length, 1);
  assert.equal(calls[0].method, 'POST');
  assert.equal(calls[0].url, '/api/coord/onboarding/runs');
  assert.equal(calls[0].headers['Idempotency-Key'], 'key-12345678');
  assert.deepEqual(calls[0].body, { project: 'acme', repo: 'o/acme', box: 'dedicated', stations: 'box', tailscale: 'on' });

  await provisionBox(api, { project: 'acme', repo: 'o/acme', path: 'fly' }, 'key-87654321');
  assert.deepEqual(calls[1].body, { project: 'acme', repo: 'o/acme', box: 'fly', stations: 'box' });
  assert.equal(calls[1].headers['Idempotency-Key'], 'key-87654321');
});

// ============================================================= O: Onboard step 1
// O* mount the real OnboardScreen in the fake DOM with a stubbed fetch. The
// seal is a stub prop (no hub key pair in a node test); every other request
// goes through the real `api` object, so the bodies asserted are the ones
// that leave the page.

const { h, render: mount } = await import('preact');
const { flush } = await import('./helpers/settle.js');
const { waitFor } = await import('./helpers/wait-for.js');
const { all, fire, isDisabled, type } = await import('./helpers/fake-dom.bh-5750.js');
const { OnboardScreen } = await import('../src/screens/Onboard.js');
const { resetSheetConfig } = await import('../src/lib/ai-accounts.js');
const { TAILSCALE_OFF_TEXT } = await import('../src/lib/fly-settings.js');

const O_RUN_ID = 'ob_0123456789abcdef0123';
const O_ENV_ID = '11111111-1111-1111-1111-111111111111';
const TS_SECRET = 'tskey-auth-fixture-0123';
const O_KNOBS = { 'onboarding.product_board_ready': '0', 'onboarding.detect_poll_ms': '1', 'onboarding.detect_poll_max_s': '120' };

// rows: the GET /api/coord/settings list (the fly read and loadSheetConfig
// share it). settings === null answers 500.
function onboardFetch({ rows = [], envelope = () => [201, { id: O_ENV_ID }] } = {}) {
  const calls = [];
  globalThis.fetch = async (url, init = {}) => {
    const u = String(url);
    const method = init.method || 'GET';
    calls.push({ url: u, method, headers: { ...(init.headers || {}) }, raw: init.body || '' });
    let status = 200;
    let body = {};
    const one = /^\/api\/coord\/settings\/(.+)$/.exec(u);
    if (u === '/api/coord/settings' && method === 'GET') {
      if (rows === null) [status, body] = [500, { error: 'down' }];
      else body = { settings: rows };
    } else if (one) {
      const key = decodeURIComponent(one[1]);
      body = { setting: key in O_KNOBS ? { key, value: O_KNOBS[key] } : null };
    } else if (u === '/api/coord/onboarding/repos') body = { state: 'ok', repos: ['example-org/project-11'] };
    else if (u.startsWith('/api/coord/onboarding/repo?')) body = { state: 'ok', visible: true, facts: { default_branch: 'main', has_issues: true } };
    else if (u === '/api/coord/secrets/envelope' && method === 'POST') [status, body] = envelope();
    else if (u === '/api/coord/onboarding/runs' && method === 'POST') [status, body] = [201, { id: O_RUN_ID, state: 'queued', created: true }];
    else [status, body] = [404, { error: 'unrouted' }];
    return { ok: status >= 200 && status < 300, status, text: async () => JSON.stringify(body) };
  };
  return calls;
}

const TOKEN_ROWS = [row('fly.token_present', '1'), row('onboard.box_image', 'registry.fly.io/box:7'),
  row('hub_envelope_public_key', '-----BEGIN PUBLIC KEY-----\nstub\n-----END PUBLIC KEY-----')];
const sealed = [];
const stubSeal = async (pem, value) => { sealed.push({ pem, len: value.length }); return 'Q0lQSEVSVEVYVA=='; };

const oPushed = [];
const oMounted = new Set();
test.afterEach(() => { for (const r of oMounted) mount(null, r); oMounted.clear(); });
async function mountOnboard() {
  const doc = installDom();
  globalThis.window.history.pushState = (_s, _t, to) => { oPushed.push(to); };
  resetSheetConfig();
  sealed.length = 0;
  oPushed.length = 0;
  const root = doc.createElement('div');
  doc.appendChild(root);
  mount(h(OnboardScreen, { seal: stubSeal }), root);
  oMounted.add(root);
  await flush();
  return root;
}
const oById = (root, id) => all(root).find((n) => n.attrs && n.attrs.id === id);
const oBtn = (root, label) => all(root).find((n) => n.localName === 'button' && n.textContent.trim() === label);
const oCls = (root, c) => all(root).filter((n) => n.attrs && (n.attrs.class || '').split(/\s+/).includes(c));
const boxRadios = (root) => all(root).filter((n) => n.attrs && n.attrs.name === 'onboard-box');
// The property wins once it is set (a click or preact set it); before that the
// attribute preact wrote on the first render.
const isChecked = (n) => (typeof n.checked === 'boolean' ? n.checked : ('checked' in n.attrs && n.attrs.checked !== 'false'));
async function pickBox(root, id) {
  const r = boxRadios(root).find((n) => n.attrs.value === id);
  r.checked = true;
  fire(r, 'change');
  await flush();
}
async function fillSlug(root) {
  type(oById(root, 'onboard-slug'), 'example-org/project-11');
  await waitFor(() => Boolean(oCls(root, 'onboard-facts')[0]), 'the detect facts');
  await flush();
}
async function continueToStep2(root) {
  fire(oBtn(root, 'Continue'), 'click');
  await flush();
}

test('O1 with fly.token_present=1: Dedicated and Fly pool are enabled, no gate text; the fly read runs on mount', async () => {
  const calls = onboardFetch({ rows: TOKEN_ROWS });
  const root = await mountOnboard();
  await waitFor(() => boxRadios(root).length === 3 && !isDisabled(boxRadios(root)[1]), 'the box choices open');
  assert.ok(calls.some((c) => c.method === 'GET' && c.url === '/api/coord/settings'), 'the fly settings read');
  assert.deepEqual(boxRadios(root).map((n) => [n.attrs.value, isDisabled(n)]), [['shared', false], ['dedicated', false], ['fly', false]]);
  assert.equal(isChecked(boxRadios(root)[0]), true, 'shared is the default pick');
  const adv = oCls(root, 'onboard-adv')[0];
  assert.doesNotMatch(adv.textContent, /Add your Fly API token first/);
  assert.doesNotMatch(adv.textContent, /wave 6/);
  // The Fly pool pick goes into the run inputs.
  await pickBox(root, 'fly');
  assert.equal(isChecked(boxRadios(root)[2]), true);
  assert.equal(oById(root, 'onboard-tailscale'), undefined, 'no Tailscale control on the pool path');
});

test('O2 with no token row, or a failed fly read: both disabled, the gate text and the link show', async () => {
  for (const rows of [[], [row('fly.token_present', '0')], null]) {
    onboardFetch({ rows });
    const root = await mountOnboard();
    await flush();
    assert.deepEqual(boxRadios(root).map((n) => [n.attrs.value, isDisabled(n)]), [['shared', false], ['dedicated', true], ['fly', true]], JSON.stringify(rows));
    const adv = oCls(root, 'onboard-adv')[0];
    assert.match(adv.textContent, /Add your Fly API token first/);
    const link = all(adv).find((n) => n.localName === 'a' && n.attrs.href === FLY_TOKEN_HREF);
    assert.ok(link, 'the link to the Machines page');
    assert.doesNotMatch(adv.textContent, /wave 6/);
    mount(null, root);
  }
});

test('O3 pick Dedicated: the Tailscale checkbox is checked by default; the key field is an optional password input', async () => {
  onboardFetch({ rows: TOKEN_ROWS });
  const root = await mountOnboard();
  await waitFor(() => !isDisabled(boxRadios(root)[1]), 'the box choices open');
  assert.equal(oById(root, 'onboard-tailscale'), undefined, 'no Tailscale control before Dedicated');
  await pickBox(root, 'dedicated');
  const ts = oById(root, 'onboard-tailscale');
  assert.ok(ts, 'the Tailscale checkbox');
  assert.equal(ts.attrs.type, 'checkbox');
  assert.equal(isChecked(ts), true, 'Tailscale is ON by default');
  const key = oById(root, 'onboard-ts-key');
  assert.equal(key.attrs.type, 'password');
  assert.equal(key.attrs.autocomplete, 'off');
  assert.match(oCls(root, 'onboard-adv')[0].textContent, /Tailscale auth key for this project \(optional\)/);
});

test('O4 Start with a key: the envelope POST (scope fleet:tailscale:<p>, no plaintext), then the run POST (dedicated, tailscale on, no key)', async () => {
  const calls = onboardFetch({ rows: TOKEN_ROWS });
  const root = await mountOnboard();
  await waitFor(() => !isDisabled(boxRadios(root)[1]), 'the box choices open');
  await fillSlug(root);
  await pickBox(root, 'dedicated');
  type(oById(root, 'onboard-ts-key'), TS_SECRET);
  await flush();
  await continueToStep2(root);
  assert.match(oCls(root, 'onboard-review')[0].textContent, /Dedicated/);
  const start = oBtn(root, 'Start setup');
  assert.equal(isDisabled(start), false);
  fire(start, 'click');
  fire(start, 'click');
  await waitFor(() => oPushed.length === 1, 'the navigate');
  await flush();
  const posts = calls.filter((c) => c.method === 'POST');
  assert.deepEqual(posts.map((c) => c.url), ['/api/coord/secrets/envelope', '/api/coord/onboarding/runs'], 'envelope first, then one run');
  const env = JSON.parse(posts[0].raw);
  assert.equal(env.scope, 'fleet:tailscale:project-11');
  assert.equal(env.ciphertext, 'Q0lQSEVSVEVYVA==');
  assert.deepEqual(sealed, [{ pem: TOKEN_ROWS[2].value, len: TS_SECRET.length }], 'the key was sealed once with the hub key');
  const run = JSON.parse(posts[1].raw);
  assert.equal(run.box, 'dedicated');
  assert.equal(run.tailscale, 'on');
  assert.equal(run.project, 'project-11');
  assert.equal(run.tracker, 'github-issues');
  assert.equal('stations' in run, false, 'a full run, not a box-only run');
  for (const c of calls) {
    assert.doesNotMatch(c.url, /tskey/, c.url);
    assert.doesNotMatch(c.raw, /tskey|fixture-0123/, `no plaintext key in ${c.method} ${c.url}`);
  }
  assert.deepEqual(oPushed, [`/projects/project-11/setup/${O_RUN_ID}`]);
});

test('O4b no key typed: no envelope POST, the run carries dedicated and tailscale on', async () => {
  const calls = onboardFetch({ rows: TOKEN_ROWS });
  const root = await mountOnboard();
  await waitFor(() => !isDisabled(boxRadios(root)[1]), 'the box choices open');
  await fillSlug(root);
  await pickBox(root, 'dedicated');
  await continueToStep2(root);
  fire(oBtn(root, 'Start setup'), 'click');
  await waitFor(() => oPushed.length === 1, 'the navigate');
  const posts = calls.filter((c) => c.method === 'POST');
  assert.deepEqual(posts.map((c) => c.url), ['/api/coord/onboarding/runs']);
  const run = JSON.parse(posts[0].raw);
  assert.equal(run.box, 'dedicated');
  assert.equal(run.tailscale, 'on');
});

test('O5 envelope 500: no run POST, the error shows, the key is cleared', async () => {
  const calls = onboardFetch({ rows: TOKEN_ROWS, envelope: () => [500, { error: 'store down' }] });
  const root = await mountOnboard();
  await waitFor(() => !isDisabled(boxRadios(root)[1]), 'the box choices open');
  await fillSlug(root);
  await pickBox(root, 'dedicated');
  type(oById(root, 'onboard-ts-key'), TS_SECRET);
  await flush();
  await continueToStep2(root);
  fire(oBtn(root, 'Start setup'), 'click');
  await waitFor(() => Boolean(oCls(root, 'onboard-review__err')[0]), 'the error line');
  await flush();
  assert.match(oCls(root, 'onboard-review__err')[0].textContent, /Tailscale key/);
  assert.equal(calls.filter((c) => c.url === '/api/coord/onboarding/runs').length, 0, 'no run is filed');
  assert.equal(oPushed.length, 0);
  // Back on step 1 the key field is empty.
  fire(oBtn(root, 'Back'), 'click');
  await flush();
  const adv = oCls(root, 'onboard-adv')[0];
  adv.attrs.open = 'true';
  const key = oById(root, 'onboard-ts-key');
  assert.ok(key, 'the key field is still there (dedicated kept)');
  assert.equal(String(key.value ?? key.attrs.value ?? ''), '', 'the key is cleared after a failed Start');
});

test('O5b no hub key row: nothing is sent and the form says so', async () => {
  const calls = onboardFetch({ rows: TOKEN_ROWS.slice(0, 2) });
  const root = await mountOnboard();
  await waitFor(() => !isDisabled(boxRadios(root)[1]), 'the box choices open');
  await fillSlug(root);
  await pickBox(root, 'dedicated');
  type(oById(root, 'onboard-ts-key'), TS_SECRET);
  await flush();
  await continueToStep2(root);
  fire(oBtn(root, 'Start setup'), 'click');
  await waitFor(() => Boolean(oCls(root, 'onboard-review__err')[0]), 'the error line');
  assert.match(oCls(root, 'onboard-review__err')[0].textContent, /hub key is not set yet, so nothing was sent/);
  assert.equal(calls.filter((c) => c.method === 'POST').length, 0);
  assert.equal(sealed.length, 0);
});

test('O5c the seal fails: nothing is sent, the error says the key could not be sealed', async () => {
  const calls = onboardFetch({ rows: TOKEN_ROWS });
  const doc = installDom();
  globalThis.window.history.pushState = (_s, _t, to) => { oPushed.push(to); };
  resetSheetConfig();
  oPushed.length = 0;
  const root = doc.createElement('div');
  doc.appendChild(root);
  mount(h(OnboardScreen, { seal: async () => { throw new Error('the hub public key is not a usable RSA-OAEP key'); } }), root);
  oMounted.add(root);
  await flush();
  await waitFor(() => !isDisabled(boxRadios(root)[1]), 'the box choices open');
  await fillSlug(root);
  await pickBox(root, 'dedicated');
  type(oById(root, 'onboard-ts-key'), TS_SECRET);
  await flush();
  await continueToStep2(root);
  fire(oBtn(root, 'Start setup'), 'click');
  await waitFor(() => Boolean(oCls(root, 'onboard-review__err')[0]), 'the error line');
  assert.match(oCls(root, 'onboard-review__err')[0].textContent, /could not be sealed .*No setup run was filed/);
  assert.equal(calls.filter((c) => c.method === 'POST').length, 0);
  assert.equal(isDisabled(oBtn(root, 'Start setup')), false, 'Start setup is enabled again');
});

test('O6 Tailscale off on Dedicated: the reason shows and Start setup is disabled', async () => {
  const calls = onboardFetch({ rows: TOKEN_ROWS });
  const root = await mountOnboard();
  await waitFor(() => !isDisabled(boxRadios(root)[1]), 'the box choices open');
  await fillSlug(root);
  await pickBox(root, 'dedicated');
  const ts = oById(root, 'onboard-tailscale');
  ts.checked = false;
  fire(ts, 'change');
  await flush();
  assert.equal(isChecked(oById(root, 'onboard-tailscale')), false);
  assert.ok(oCls(root, 'onboard-adv')[0].textContent.includes(TAILSCALE_OFF_TEXT), 'the reason line');
  await continueToStep2(root);
  assert.equal(isDisabled(oBtn(root, 'Start setup')), true, 'Start setup is disabled');
  fire(oBtn(root, 'Start setup'), 'click');
  await flush();
  assert.equal(calls.filter((c) => c.method === 'POST').length, 0);
});

test('O6b Dedicated with no box image row: the reason and the link show, Start setup is disabled; Fly pool needs no image', async () => {
  onboardFetch({ rows: [row('fly.token_present', '1')] });
  const root = await mountOnboard();
  await waitFor(() => !isDisabled(boxRadios(root)[1]), 'the box choices open');
  await fillSlug(root);
  await pickBox(root, 'dedicated');
  const adv = oCls(root, 'onboard-adv')[0];
  assert.match(adv.textContent, /Set the box image first/);
  assert.ok(all(adv).find((n) => n.localName === 'a' && n.attrs.href === '/config/setting/onboard.box_image'));
  await continueToStep2(root);
  assert.equal(isDisabled(oBtn(root, 'Start setup')), true);
  fire(oBtn(root, 'Back'), 'click');
  await flush();
  await pickBox(root, 'fly');
  await continueToStep2(root);
  assert.equal(isDisabled(oBtn(root, 'Start setup')), false, 'the pool path does not read the box image');
});

test('O7 lib: runInputs sends the box and tailscale (dedicated only); canStart refuses dedicated with Tailscale off; makeStarter takes inputsOf', async () => {
  const { runInputs, canStart, reviewLines, makeStarter } = await import('../src/lib/onboard.js');
  const base = { segment: 'existing', slug: 'example-org/project-11', project: 'project-11', prefix: 'RA', tracker: 'github-issues' };
  assert.equal(runInputs(base).box, 'shared');
  assert.equal('tailscale' in runInputs(base), false);
  assert.deepEqual([runInputs({ ...base, box: 'dedicated' }).box, runInputs({ ...base, box: 'dedicated' }).tailscale], ['dedicated', 'on']);
  assert.equal(runInputs({ ...base, box: 'dedicated', tailscale: false }).tailscale, 'off');
  assert.equal('tailscale' in runInputs({ ...base, box: 'fly', tailscale: true }), false);
  assert.equal(runInputs({ ...base, box: 'bogus' }).box, 'shared');
  assert.equal(canStart({ ...base, box: 'dedicated' }), true);
  assert.equal(canStart({ ...base, box: 'dedicated', tailscale: false }), false);
  assert.equal(canStart({ ...base, box: 'fly', tailscale: false }), true);
  assert.equal(reviewLines({ ...base, box: 'fly' }).find((l) => l.label === 'Box').value, 'Fly pool');
  assert.match(reviewLines({ ...base, box: 'dedicated' }).find((l) => l.label === 'Box').value, /^Dedicated/);
  const sent = [];
  const start = makeStarter({ run: async (i, k) => { sent.push([i, k]); return { id: 'r1' }; }, navigate() {}, uuid: () => 'k1', inputsOf: (s) => ({ project: s.project, custom: true }) });
  await start(base);
  assert.deepEqual(sent, [[{ project: 'project-11', custom: true }, 'k1']]);
});


// ============================================================= S: the box sheet
// S* mount the real BoxSheet (src/ui/BoxSheet.js) in the fake DOM. Every
// request goes through the real `api` object with a stubbed fetch; the seal
// is a stub prop. 0 vendor calls.

const { BoxSheet } = await import('../src/ui/BoxSheet.js');
const S_RUN_ID = 'ob_fedcba9876543210fedc';
const S_PROJECTS = [
  { project: 'alpha-fixture', repo: 'example-org/alpha-fixture' },
  { project: 'beta-fixture', repo: 'example-org/beta-fixture' },
  { project: 'norepo-fixture' }
];
const S_FLY = { org: 'acme', tokenPresent: true, tailscalePresent: true, boxImage: 'registry.fly.io/box:7' };

// run: () => [status, body] of the run POST.
function sheetFetch({ rows = TOKEN_ROWS, run = () => [201, { id: S_RUN_ID, state: 'queued', created: true }] } = {}) {
  const calls = [];
  globalThis.fetch = async (url, init = {}) => {
    const u = String(url);
    const method = init.method || 'GET';
    calls.push({ url: u, method, headers: { ...(init.headers || {}) }, raw: init.body || '' });
    let status = 200;
    let body = {};
    if (u === '/api/coord/settings' && method === 'GET') body = { settings: rows };
    else if (u === '/api/dash/projects' && method === 'GET') body = { projects: S_PROJECTS, projects_source: 'fleet_status' };
    else if (u === '/api/coord/secrets/envelope' && method === 'POST') [status, body] = [201, { id: O_ENV_ID }];
    else if (u === '/api/coord/onboarding/runs' && method === 'POST') [status, body] = run();
    else [status, body] = [404, { error: 'unrouted' }];
    return { ok: status >= 200 && status < 300, status, text: async () => JSON.stringify(body) };
  };
  return calls;
}

const sDone = [];
async function mountSheet(props) {
  const doc = installDom();
  globalThis.window.history.pushState = (_s, _t, to) => { oPushed.push(to); };
  resetSheetConfig();
  sealed.length = 0;
  oPushed.length = 0;
  sDone.length = 0;
  const root = doc.createElement('div');
  doc.appendChild(root);
  mount(h(BoxSheet, { seal: stubSeal, onDone: (r) => sDone.push(r), ...props }), root);
  oMounted.add(root);
  await flush();
  return { doc, root };
}
const sDialog = (root) => all(root).find((n) => n.attrs && n.attrs.role === 'dialog');
const sAction = (root) => all(root).find((n) => n.localName === 'button' && n.attrs && n.attrs['data-action'] === 'provision');
const runPosts = (calls) => calls.filter((c) => c.method === 'POST' && c.url === '/api/coord/onboarding/runs');

test('S1 fly sheet with the token: "Put <p> on the Fly pool" files one keyed box-only run and opens its setup line', async () => {
  const calls = sheetFetch();
  const { root } = await mountSheet({ kind: 'fly', project: 'alpha-fixture', repo: 'example-org/alpha-fixture' });
  await waitFor(() => sAction(root) && !isDisabled(sAction(root)), 'the action opens');
  assert.deepEqual(calls.map((c) => `${c.method} ${c.url}`), ['GET /api/coord/settings'], 'one read: the fly settings, no projects read');
  const btn = sAction(root);
  assert.equal(btn.textContent.trim(), 'Put alpha-fixture on the Fly pool');
  assert.equal(oById(root, 'box-sheet-project'), undefined, 'no picker with a project prop');
  assert.equal(oById(root, 'box-sheet-tailscale'), undefined, 'no Tailscale control on the pool path');
  fire(btn, 'click');
  await waitFor(() => oPushed.length === 1, 'the navigate');
  const posts = runPosts(calls);
  assert.equal(posts.length, 1);
  assertOwned(JSON.parse(posts[0].raw), { project: 'alpha-fixture', repo: 'example-org/alpha-fixture', box: 'fly', stations: 'box' }, 'fly run body');
  assert.match(String(posts[0].headers['Idempotency-Key'] || ''), /^[0-9a-f-]{8,}$/);
  assert.deepEqual(oPushed, [`/projects/alpha-fixture/setup/${S_RUN_ID}`]);
  assert.deepEqual(sDone, [{ status: 'filed', id: S_RUN_ID, project: 'alpha-fixture' }]);
});

test('S1b dedicated sheet: Tailscale checked by default, the key goes as an envelope first, then the run', async () => {
  const calls = sheetFetch();
  const { root } = await mountSheet({ kind: 'dedicated', project: 'alpha-fixture', repo: 'example-org/alpha-fixture' });
  await waitFor(() => sAction(root) && !isDisabled(sAction(root)), 'the action opens');
  assert.equal(sAction(root).textContent.trim(), 'Provision a dedicated box');
  const ts = oById(root, 'box-sheet-tailscale');
  assert.equal(ts.attrs.type, 'checkbox');
  assert.equal(isChecked(ts), true, 'Tailscale is ON by default');
  const key = oById(root, 'box-sheet-ts-key');
  assert.equal(key.attrs.type, 'password');
  assert.equal(key.attrs.autocomplete, 'off');
  type(key, TS_SECRET);
  await flush();
  fire(sAction(root), 'click');
  await waitFor(() => oPushed.length === 1, 'the navigate');
  const posts = calls.filter((c) => c.method === 'POST');
  assert.deepEqual(posts.map((c) => c.url), ['/api/coord/secrets/envelope', '/api/coord/onboarding/runs']);
  assertOwned(JSON.parse(posts[0].raw), { scope: 'fleet:tailscale:alpha-fixture', ciphertext: 'Q0lQSEVSVEVYVA==' }, 'tailscale envelope body');
  assertOwned(JSON.parse(posts[1].raw), { project: 'alpha-fixture', repo: 'example-org/alpha-fixture', box: 'dedicated', stations: 'box', tailscale: 'on' }, 'dedicated run body');
  for (const c of calls) assert.doesNotMatch(c.raw + c.url, /tskey|fixture-0123/, `no plaintext key in ${c.method} ${c.url}`);
  assert.equal(sealed.length, 1);
});

test('S2 no Fly token: the action is disabled with the gate text and the link; a click sends nothing', async () => {
  for (const kind of ['fly', 'dedicated']) {
    const calls = sheetFetch({ rows: [row('fly.token_present', '0'), row('onboard.box_image', 'img:1')] });
    const { root } = await mountSheet({ kind, project: 'alpha-fixture', repo: 'example-org/alpha-fixture' });
    await waitFor(() => Boolean(sAction(root)), 'the action');
    await flush();
    assert.equal(isDisabled(sAction(root)), true, kind);
    const dlg = sDialog(root);
    assert.match(dlg.textContent, /Add your Fly API token first/, kind);
    assert.ok(all(dlg).find((n) => n.localName === 'a' && n.attrs.href === FLY_TOKEN_HREF), `${kind}: the link`);
    fire(sAction(root), 'click');
    await flush();
    assert.equal(calls.filter((c) => c.method === 'POST').length, 0, kind);
    mount(null, root);
  }
  // Dedicated also closes on Tailscale off and on an empty box image.
  sheetFetch({ rows: [row('fly.token_present', '1')] });
  const { root } = await mountSheet({ kind: 'dedicated', project: 'alpha-fixture', repo: 'example-org/alpha-fixture' });
  await waitFor(() => Boolean(sAction(root)) && /Set the box image first/.test(sDialog(root).textContent), 'the image reason');
  assert.equal(isDisabled(sAction(root)), true);
  mount(null, root);
  sheetFetch();
  const r2 = (await mountSheet({ kind: 'dedicated', project: 'alpha-fixture', repo: 'example-org/alpha-fixture' })).root;
  await waitFor(() => sAction(r2) && !isDisabled(sAction(r2)), 'the action opens');
  const ts = oById(r2, 'box-sheet-tailscale');
  ts.checked = false;
  fire(ts, 'change');
  await flush();
  assert.equal(isDisabled(sAction(r2)), true);
  assert.ok(sDialog(r2).textContent.includes(TAILSCALE_OFF_TEXT));
});

test('S3 Machines picker: lists the projects; no pick or no repo keeps the action disabled; a pick files the run', async () => {
  const calls = sheetFetch();
  const { root } = await mountSheet({ kind: 'dedicated', fly: S_FLY });
  await waitFor(() => Boolean(oById(root, 'box-sheet-project')) && all(oById(root, 'box-sheet-project')).filter((n) => n.localName === 'option').length > 1, 'the picker');
  assert.deepEqual(calls.map((c) => `${c.method} ${c.url}`), ['GET /api/dash/projects'], 'the fly prop is used, no settings read');
  const sel = oById(root, 'box-sheet-project');
  const opts = all(sel).filter((n) => n.localName === 'option').map((n) => n.attrs.value);
  assert.deepEqual(opts, ['', 'alpha-fixture', 'beta-fixture', 'norepo-fixture']);
  assert.equal(isDisabled(sAction(root)), true, 'no project picked');
  assert.match(sDialog(root).textContent, /Pick a project first/);
  fire(sAction(root), 'click');
  await flush();
  assert.equal(runPosts(calls).length, 0);

  sel.value = 'norepo-fixture';
  fire(sel, 'change');
  await flush();
  assert.equal(isDisabled(sAction(root)), true, 'a project with no repo');
  assert.match(sDialog(root).textContent, /No repo is known for norepo-fixture/);

  sel.value = 'beta-fixture';
  fire(sel, 'change');
  await flush();
  assert.equal(isDisabled(sAction(root)), false);
  fire(sAction(root), 'click');
  await waitFor(() => oPushed.length === 1, 'the navigate');
  assert.deepEqual(JSON.parse(runPosts(calls)[0].raw), { project: 'beta-fixture', repo: 'example-org/beta-fixture', box: 'dedicated', stations: 'box', tailscale: 'on' });
  assert.deepEqual(oPushed, [`/projects/beta-fixture/setup/${S_RUN_ID}`]);
});

test('S4 409 run_in_flight: the message and the link to the run in flight; no navigate', async () => {
  const calls = sheetFetch({ run: () => [409, { error: 'run_in_flight', id: 'ob_inflight0000000000' }] });
  const { root } = await mountSheet({ kind: 'fly', project: 'alpha-fixture', repo: 'example-org/alpha-fixture' });
  await waitFor(() => sAction(root) && !isDisabled(sAction(root)), 'the action opens');
  fire(sAction(root), 'click');
  await waitFor(() => /already going/.test(sDialog(root).textContent), 'the in-flight message');
  assert.match(sDialog(root).textContent, /A setup run for alpha-fixture is already going\./);
  assert.ok(all(sDialog(root)).find((n) => n.localName === 'a' && n.attrs.href === '/projects/alpha-fixture/setup/ob_inflight0000000000'), 'the setup link');
  assert.equal(oPushed.length, 0);
  assert.equal(runPosts(calls).length, 1);
  assert.equal(sDone.length, 0, 'the sheet stays open');
});

test('S5 a double click sends one POST; a retry after a failure keeps the same Idempotency-Key', async () => {
  let n = 0;
  const calls = sheetFetch({ run: () => (++n === 1 ? [500, { error: 'store down' }] : [201, { id: S_RUN_ID, state: 'queued', created: true }]) });
  const { root } = await mountSheet({ kind: 'fly', project: 'alpha-fixture', repo: 'example-org/alpha-fixture' });
  await waitFor(() => sAction(root) && !isDisabled(sAction(root)), 'the action opens');
  fire(sAction(root), 'click');
  fire(sAction(root), 'click');
  await waitFor(() => /store down/.test(sDialog(root).textContent), 'the error');
  assert.equal(runPosts(calls).length, 1, 'a double click is one POST');
  fire(sAction(root), 'click');
  await waitFor(() => oPushed.length === 1, 'the navigate');
  const posts = runPosts(calls);
  assert.equal(posts.length, 2);
  assert.equal(posts[0].headers['Idempotency-Key'], posts[1].headers['Idempotency-Key'], 'same inputs, same key');
});

test('S6 the sheet is an in-app dialog: role=dialog aria-modal=true, .aisheet; Escape and CLOSE close it', async () => {
  sheetFetch();
  const { doc, root } = await mountSheet({ kind: 'fly', project: 'alpha-fixture', repo: 'example-org/alpha-fixture' });
  const dlg = sDialog(root);
  assert.ok(dlg, 'a dialog');
  assert.equal(dlg.attrs['aria-modal'], 'true');
  assert.ok((dlg.attrs.class || '').split(/\s+/).includes('aisheet'), 'the bottom sheet class');
  assert.ok(oCls(root, 'aisheet__scrim')[0], 'the scrim');
  fire(doc, 'keydown', { key: 'Escape' });
  await flush();
  assert.deepEqual(sDone, [{ status: 'closed' }]);
  mount(null, root);
  sheetFetch();
  const r2 = (await mountSheet({ kind: 'dedicated', project: 'alpha-fixture', repo: 'example-org/alpha-fixture' })).root;
  fire(oBtn(r2, 'CLOSE'), 'click');
  await flush();
  assert.deepEqual(sDone, [{ status: 'closed' }]);
});

// ------------------------------------------------------------- R1-R3 Project Ready
// R* drive lib/ready-cards.js and the mounted ProjectReadyScreen with the real
// api object of src/api.js and a routed fetch stub. 0 vendor calls.

const { readyCards } = await import('../src/lib/ready-cards.js');
const { ProjectReadyScreen } = await import('../src/screens/ProjectReady.js');
const R_ANSWER = {
  project: 'alpha-fixture', repo: 'example-org/alpha-fixture', prod: 'https://alpha.example', box: null, tailnet: false,
  account: 'shared', fly: false, facts: { state: 'pending' }
};

function readyFetch({ rows = TOKEN_ROWS } = {}) {
  const calls = [];
  globalThis.fetch = async (url, init = {}) => {
    const u = String(url);
    const method = init.method || 'GET';
    calls.push({ url: u, method, raw: init.body || '' });
    let status = 200;
    let body = {};
    if (u === '/api/coord/onboarding/ready/alpha-fixture' && method === 'GET') body = R_ANSWER;
    else if (u === '/api/coord/settings' && method === 'GET') body = { settings: rows };
    else if (u.startsWith('/api/coord/ai-accounts') && method === 'GET') body = { accounts: [] };
    else if (u === '/api/coord/onboarding/runs' && method === 'POST') [status, body] = [201, { id: S_RUN_ID, state: 'queued', created: true }];
    else [status, body] = [404, { error: 'unrouted' }];
    return { ok: status >= 200 && status < 300, status, text: async () => JSON.stringify(body) };
  };
  return calls;
}

async function mountReady() {
  const doc = installDom();
  doc.contains = (n) => all(doc).includes(n);
  globalThis.window.history.pushState = (_s, _t, to) => { oPushed.push(to); };
  resetSheetConfig();
  oPushed.length = 0;
  const root = doc.createElement('div');
  doc.appendChild(root);
  mount(h(ProjectReadyScreen, { project: 'alpha-fixture', api }), root);
  oMounted.add(root);
  await flush();
  return { doc, root };
}
const rCard = (root, id) => all(root).find((n) => n.localName === 'article' && n.attrs['data-card'] === id);

test('R1 readyCards: six cards link to /config; fly, box and account open sheets with their ids', () => {
  const actions = Object.fromEntries(readyCards(R_ANSWER).map((c) => [c.id, c.action]));
  assert.deepEqual(actions.fly, { kind: 'sheet', sheet: 'fly' });
  assert.deepEqual(actions.box, { kind: 'sheet', sheet: 'dedicated' });
  assert.deepEqual(actions.account, { kind: 'sheet', sheet: 'account' });
  const links = Object.entries(actions).filter(([, a]) => a.kind === 'link');
  assert.deepEqual(links.map(([id]) => id), ['prod', 'vercel', 'qa', 'alerts', 'migrations', 'tracker']);
  for (const [id, a] of links) assertOwned(a, { kind: 'link', href: '/config' }, id);
});

test('R2 Ready screen: Fly builder pool opens the fly sheet; Dedicated box opens the dedicated sheet with Tailscale on', async () => {
  const calls = readyFetch();
  const { doc, root } = await mountReady();
  await waitFor(() => Boolean(rCard(root, 'fly')), 'the cards');
  assert.equal(sDialog(root), undefined, 'no sheet before a click');
  fire(oBtn(rCard(root, 'fly'), 'Choose'), 'click');
  await waitFor(() => sAction(root) && !isDisabled(sAction(root)), 'the fly sheet action opens');
  const fly = sDialog(root);
  assert.ok((fly.attrs.class || '').split(/\s+/).includes('aisheet'), 'the bottom sheet class');
  assert.equal(fly.attrs['aria-label'], 'FLY BUILDER POOL');
  assert.equal(sAction(root).textContent.trim(), 'Put alpha-fixture on the Fly pool');
  assert.equal(oById(root, 'box-sheet-project'), undefined, 'the screen gives the project: no picker');
  fire(doc, 'keydown', { key: 'Escape' });
  await flush();
  assert.equal(sDialog(root), undefined, 'Escape closes it');

  fire(oBtn(rCard(root, 'box'), 'Choose'), 'click');
  await waitFor(() => Boolean(oById(root, 'box-sheet-tailscale')), 'the dedicated sheet');
  assert.equal(sDialog(root).attrs['aria-label'], 'DEDICATED BOX AND TAILSCALE');
  assert.equal(isChecked(oById(root, 'box-sheet-tailscale')), true, 'Tailscale ON by default');
  await waitFor(() => sAction(root) && !isDisabled(sAction(root)), 'the dedicated action opens');
  fire(sAction(root), 'click');
  await waitFor(() => oPushed.length === 1, 'the navigate');
  const run = calls.find((c) => c.method === 'POST' && c.url === '/api/coord/onboarding/runs');
  assertOwned(JSON.parse(run.raw), { project: 'alpha-fixture', repo: 'example-org/alpha-fixture', box: 'dedicated', stations: 'box', tailscale: 'on' }, 'dedicated run body');
  await flush();
  assert.equal(sDialog(root), undefined, 'a filed run closes the sheet');
});

test('R3 the Ready screen makes one read on mount; the box sheets read only when opened', async () => {
  const calls = readyFetch();
  const { root } = await mountReady();
  await waitFor(() => Boolean(rCard(root, 'fly')), 'the cards');
  await flush();
  assert.deepEqual(calls.map((c) => `${c.method} ${c.url}`), ['GET /api/coord/onboarding/ready/alpha-fixture']);
  fire(oBtn(rCard(root, 'account'), 'Choose'), 'click');
  await flush();
  assert.match(sDialog(root).attrs['aria-label'], /AI account for alpha-fixture/, 'the AI account card still opens its own sheet');
  fire(oBtn(sDialog(root), 'CLOSE'), 'click');
  await flush();
  const before = calls.length;
  fire(oBtn(rCard(root, 'fly'), 'Choose'), 'click');
  await waitFor(() => Boolean(sAction(root)), 'the fly sheet');
  await flush();
  assert.deepEqual(calls.slice(before).map((c) => `${c.method} ${c.url}`), ['GET /api/coord/settings'], 'the fly sheet reads the settings once, on open');
});

// ------------------------------------------------------------- K1-K5 the key sheet
// K* mount src/ui/FleetKeySheet.js with the real `api` object of src/api.js
// and a routed fetch stub. The seal is a stub; 0 vendor calls.

const { FleetKeySheet } = await import('../src/ui/FleetKeySheet.js');
const K_SECRET = 'fo1_fixture-fly-token-0123';

// status: () => the envelope status state the hub answers.
function keyFetch({ rows = TOKEN_ROWS, status = () => 'applied' } = {}) {
  const calls = [];
  globalThis.fetch = async (url, init = {}) => {
    const u = String(url);
    const method = init.method || 'GET';
    calls.push({ url: u, method, raw: init.body || '' });
    let code = 200;
    let body = {};
    if (u === '/api/coord/settings' && method === 'GET') body = { settings: rows };
    else if (u === '/api/coord/secrets/envelope' && method === 'POST') [code, body] = [201, { id: O_ENV_ID }];
    else if (u === `/api/coord/secrets/envelope/${O_ENV_ID}/status` && method === 'GET') body = { state: status() };
    else [code, body] = [404, { error: 'unrouted' }];
    return { ok: code >= 200 && code < 300, status: code, text: async () => JSON.stringify(body) };
  };
  return calls;
}
const kApplied = [];
const kClosed = [];
async function mountKey(props) {
  const doc = installDom();
  resetSheetConfig();
  sealed.length = 0;
  kApplied.length = 0;
  kClosed.length = 0;
  const root = doc.createElement('div');
  doc.appendChild(root);
  mount(h(FleetKeySheet, { seal: stubSeal, sleep: async () => {}, onApplied: () => kApplied.push(1),
    onClose: () => kClosed.push(1), ...props }), root);
  oMounted.add(root);
  await flush();
  return { doc, root };
}
const kSave = (root) => all(root).find((n) => n.localName === 'button' && n.attrs && n.attrs['data-action'] === 'save');
const envPosts = (calls) => calls.filter((c) => c.method === 'POST' && c.url === '/api/coord/secrets/envelope');

test('K1 fly key sheet with no org: Save is disabled with "Save the Fly org first"; nothing is sent', async () => {
  const calls = keyFetch();
  const { root } = await mountKey({ target: 'fly', org: '' });
  const dlg = sDialog(root);
  assert.ok(dlg, 'a dialog');
  assert.equal(dlg.attrs['aria-modal'], 'true');
  assert.ok(oById(root, 'fleet-key-fly'), 'the password input');
  assert.equal(oById(root, 'fleet-key-fly').attrs.type, 'password');
  assert.match(dlg.textContent, /Save the Fly org first/);
  type(oById(root, 'fleet-key-fly'), K_SECRET);
  await flush();
  assert.equal(isDisabled(kSave(root)), true);
  fire(kSave(root), 'click');
  await flush();
  assert.equal(envPosts(calls).length, 0);
});

test('K2+K3 fly key: Save sends one envelope (scope fleet:fly:<org>, ciphertext, no plaintext); applied -> "Added." and onApplied', async () => {
  const calls = keyFetch();
  const { root } = await mountKey({ target: 'fly', org: 'acme' });
  type(oById(root, 'fleet-key-fly'), K_SECRET);
  await flush();
  assert.equal(isDisabled(kSave(root)), false);
  fire(kSave(root), 'click');
  fire(kSave(root), 'click');
  await waitFor(() => /Added\./.test(sDialog(root).textContent), 'Added.');
  const posts = envPosts(calls);
  assert.equal(posts.length, 1, 'one envelope POST, a double click included');
  const env = JSON.parse(posts[0].raw);
  assertOwned(env, { scope: 'fleet:fly:acme', ciphertext: 'Q0lQSEVSVEVYVA==' }, 'fly token envelope');
  assert.deepEqual(sealed, [{ pem: TOKEN_ROWS[2].value, len: K_SECRET.length }]);
  for (const c of calls) {
    assert.doesNotMatch(c.url, /fixture-fly-token/);
    assert.doesNotMatch(c.raw, /fixture-fly-token/, `no plaintext in ${c.method} ${c.url}`);
  }
  assert.ok(calls.some((c) => c.url === `/api/coord/secrets/envelope/${O_ENV_ID}/status`), 'it polled the status');
  assert.deepEqual(kApplied, [1], 'onApplied once');
  assert.equal(oById(root, 'fleet-key-fly').value || '', '', 'the value is cleared');
});

test('K3b apply_failed -> "The hub could not apply it."; no onApplied', async () => {
  keyFetch({ status: () => 'apply_failed' });
  const { root } = await mountKey({ target: 'fly', org: 'acme' });
  type(oById(root, 'fleet-key-fly'), K_SECRET);
  await flush();
  fire(kSave(root), 'click');
  await waitFor(() => /The hub could not apply it\./.test(sDialog(root).textContent), 'failed text');
  assert.deepEqual(kApplied, []);
});

test('K4 tailscale target: scope fleet:tailscale, input #fleet-key-tailscale, no org needed', async () => {
  const calls = keyFetch();
  const { root } = await mountKey({ target: 'tailscale' });
  assert.doesNotMatch(sDialog(root).textContent, /Save the Fly org first/);
  type(oById(root, 'fleet-key-tailscale'), 'tskey-auth-fixture-0123');
  await flush();
  fire(kSave(root), 'click');
  await waitFor(() => /Added\./.test(sDialog(root).textContent), 'Added.');
  const posts = envPosts(calls);
  assert.equal(posts.length, 1);
  assert.equal(JSON.parse(posts[0].raw).scope, 'fleet:tailscale');
  for (const c of calls) assert.doesNotMatch(c.raw, /tskey/);
});

test('K5 no hub key row: "nothing was sent", 0 POSTs, Escape closes', async () => {
  const calls = keyFetch({ rows: TOKEN_ROWS.filter((r) => r.key !== 'hub_envelope_public_key') });
  const { doc, root } = await mountKey({ target: 'fly', org: 'acme' });
  type(oById(root, 'fleet-key-fly'), K_SECRET);
  await flush();
  fire(kSave(root), 'click');
  await waitFor(() => /The hub key is not set yet, so nothing was sent\./.test(sDialog(root).textContent), 'no-key text');
  assert.equal(calls.filter((c) => c.method === 'POST').length, 0);
  assert.deepEqual(sealed, []);
  fire(doc, 'keydown', { key: 'Escape' });
  await flush();
  assert.deepEqual(kClosed, [1]);
});

// ============================================================= M: the Machines page
// M* mount the real FleetMachinesScreen in the fake DOM. The page reads its
// settings through api.flySettings(); the sheets it opens are the real
// FleetKeySheet and BoxSheet. The seal is a stub prop.

const { FleetMachinesScreen } = await import('../src/screens/settings/fleet/Machines.js');

// rows: the GET /api/coord/settings list. put(body, state) answers the PUT.
function machinesFetch({ rows = TOKEN_ROWS, put = () => [200, { ok: true }] } = {}) {
  const state = { rows: [...rows] };
  const calls = [];
  globalThis.fetch = async (url, init = {}) => {
    const u = String(url);
    const method = init.method || 'GET';
    calls.push({ url: u, method, raw: init.body || '' });
    let code = 200;
    let body = {};
    if (u === '/api/coord/settings' && method === 'GET') body = { settings: state.rows };
    else if (u === '/api/coord/settings' && method === 'PUT') [code, body] = put(JSON.parse(init.body), state);
    else if (u === '/api/dash/projects' && method === 'GET') body = { projects: S_PROJECTS };
    else [code, body] = [404, { error: 'unrouted' }];
    return { ok: code >= 200 && code < 300, status: code, text: async () => JSON.stringify(body) };
  };
  return { calls, state };
}
async function mountMachines() {
  const doc = installDom();
  // The sheets' focus restore asks document.contains on close.
  doc.contains = (n) => all(doc).includes(n);
  resetSheetConfig();
  const root = doc.createElement('div');
  doc.appendChild(root);
  mount(h(FleetMachinesScreen, { seal: stubSeal }), root);
  oMounted.add(root);
  await flush();
  return { doc, root };
}
const mRow = (root, id) => oById(root, id);
const mBtnIn = (node, label) => all(node).find((n) => n.localName === 'button' && n.textContent.trim() === label);
const mDialog = (root) => all(root).find((n) => n.attrs && n.attrs.role === 'dialog');

test('M1 Machines: ADD on each key row opens the key sheet for its target; REPLACE when added; no org keeps the Fly one closed', async () => {
  const withOrg = [row('fly.org', 'acme-fleet'), ...TOKEN_ROWS];
  const { calls } = machinesFetch({ rows: withOrg });
  const { root } = await mountMachines();
  await waitFor(() => Boolean(mRow(root, 'fly-token')), 'the page');
  assert.deepEqual(calls.map((c) => `${c.method} ${c.url}`), ['GET /api/coord/settings'], 'one read on mount');
  assert.doesNotMatch(root.textContent, /comes with the fleet accounts update/);
  assert.equal(mDialog(root), undefined, 'no sheet before a click');

  // fly.token_present is 1 in TOKEN_ROWS, so the Fly row says REPLACE.
  const flyBtn = mBtnIn(mRow(root, 'fly-token'), 'REPLACE');
  assert.ok(flyBtn, 'the Fly row has REPLACE');
  assert.equal(isDisabled(flyBtn), false);
  fire(flyBtn, 'click');
  await flush();
  assert.equal(mDialog(root).attrs['aria-label'], 'FLY API TOKEN');
  assert.ok(oById(root, 'fleet-key-fly'), 'the fly key input');
  fire(mBtnIn(mDialog(root), 'CLOSE'), 'click');
  await flush();
  assert.equal(mDialog(root), undefined, 'CLOSE closes the sheet');

  const tsBtn = mBtnIn(mRow(root, 'tailscale-key'), 'ADD');
  assert.ok(tsBtn, 'the Tailscale row has ADD');
  fire(tsBtn, 'click');
  await flush();
  assert.equal(mDialog(root).attrs['aria-label'], 'FLEET TAILSCALE KEY');
  assert.ok(oById(root, 'fleet-key-tailscale'), 'the tailscale key input');
  mount(null, root);

  machinesFetch({ rows: [] });
  const r2 = (await mountMachines()).root;
  await waitFor(() => Boolean(mRow(r2, 'fly-token')), 'the page');
  const add = mBtnIn(mRow(r2, 'fly-token'), 'ADD');
  assert.equal(isDisabled(add), true, 'no saved org');
  assert.match(mRow(r2, 'fly-token').textContent, /Save the Fly org first/);
  fire(add, 'click');
  await flush();
  assert.equal(mDialog(r2), undefined);
  assert.equal(isDisabled(mBtnIn(mRow(r2, 'tailscale-key'), 'ADD')), false, 'the Tailscale key needs no org');
});

test('M1b Machines: a key the hub applied reloads the read, so the row says added', async () => {
  const withOrg = [row('fly.org', 'acme-fleet'), row('hub_envelope_public_key', TOKEN_ROWS[2].value)];
  const calls = [];
  let applied = false;
  globalThis.fetch = async (url, init = {}) => {
    const u = String(url);
    const method = init.method || 'GET';
    calls.push({ url: u, method, raw: init.body || '' });
    let code = 200;
    let body = {};
    if (u === '/api/coord/settings' && method === 'GET') body = { settings: applied ? [...withOrg, row('fly.token_present', '1')] : withOrg };
    else if (u === '/api/coord/secrets/envelope' && method === 'POST') [code, body] = [201, { id: O_ENV_ID }];
    else if (u === `/api/coord/secrets/envelope/${O_ENV_ID}/status`) { applied = true; body = { state: 'applied' }; }
    else [code, body] = [404, { error: 'unrouted' }];
    return { ok: code >= 200 && code < 300, status: code, text: async () => JSON.stringify(body) };
  };
  const { root } = await mountMachines();
  await waitFor(() => Boolean(mRow(root, 'fly-token')), 'the page');
  assert.match(mRow(root, 'fly-token').textContent, /not added/);
  fire(mBtnIn(mRow(root, 'fly-token'), 'ADD'), 'click');
  await flush();
  type(oById(root, 'fleet-key-fly'), K_SECRET);
  await flush();
  fire(kSave(root), 'click');
  await waitFor(() => /Added\./.test(mDialog(root).textContent), 'the sheet end state');
  await waitFor(() => !/not added/.test(mRow(root, 'fly-token').textContent), 'the row reloads');
  const posts = calls.filter((c) => c.method === 'POST');
  assert.equal(posts.length, 1);
  assertOwned(JSON.parse(posts[0].raw), { scope: 'fleet:fly:acme-fleet', ciphertext: 'Q0lQSEVSVEVYVA==' }, 'fly token envelope');
  assert.ok(calls.every((c) => !String(c.raw).includes(K_SECRET)), "no plaintext token in any request");
  assert.equal(calls.filter((c) => c.method === 'GET' && c.url === '/api/coord/settings').length >= 2, true, 'the page read again');
});

test('M2 Machines: the org SAVE goes through saveFlyOrg (one PUT fly.org) and reloads', async () => {
  const { calls } = machinesFetch({
    rows: [row('fly.org', 'old-org')],
    put: (body, state) => { state.rows = [row('fly.org', body.value)]; return [200, { ok: true }]; }
  });
  const { root } = await mountMachines();
  await waitFor(() => Boolean(oById(root, 'fly-org')), 'the org field');
  type(oById(root, 'fly-org'), '  new-org ');
  await flush();
  fire(mBtnIn(root, 'SAVE'), 'click');
  await waitFor(() => /saved/.test(oById(root, 'fly-org-status').textContent), 'saved');
  const puts = calls.filter((c) => c.method === 'PUT');
  assert.equal(puts.length, 1);
  assertOwned(JSON.parse(puts[0].raw), { key: 'fly.org', value: 'new-org', reason: 'fleet machines page: fly org' }, 'fly.org PUT body');
  assert.equal(calls.filter((c) => c.method === 'GET' && c.url === '/api/coord/settings').length, 2);
});

test('M3 Machines: with the token PROVISION A BOX is enabled and opens the dedicated box sheet with the project picker', async () => {
  const { calls } = machinesFetch();
  const { root } = await mountMachines();
  await waitFor(() => Boolean(mBtnIn(root, 'PROVISION A BOX')), 'the page');
  const btn = mBtnIn(root, 'PROVISION A BOX');
  assert.equal(isDisabled(btn), false);
  assert.doesNotMatch(root.textContent, /Not built yet/);
  fire(btn, 'click');
  await waitFor(() => Boolean(oById(root, 'box-sheet-project')), 'the picker');
  assert.equal(mDialog(root).attrs['aria-label'], 'DEDICATED BOX AND TAILSCALE');
  assert.ok(oById(root, 'box-sheet-tailscale'), 'the Tailscale checkbox');
  // The page hands its Fly settings to the sheet: one settings read, one projects read.
  assert.deepEqual(calls.map((c) => `${c.method} ${c.url}`), ['GET /api/coord/settings', 'GET /api/dash/projects']);
  fire(mBtnIn(mDialog(root), 'CLOSE'), 'click');
  await flush();
  assert.equal(mDialog(root), undefined, 'CLOSE closes the box sheet');
});

test('M4 Machines: with no token PROVISION A BOX is disabled with the gate text and the link; a click opens nothing', async () => {
  machinesFetch({ rows: [row('fly.token_present', '0')] });
  const { root } = await mountMachines();
  await waitFor(() => Boolean(mBtnIn(root, 'PROVISION A BOX')), 'the page');
  const btn = mBtnIn(root, 'PROVISION A BOX');
  assert.equal(isDisabled(btn), true);
  const reason = oById(root, btn.attrs['aria-describedby']);
  assert.match(reason.textContent, new RegExp(FLY_GATE_TEXT));
  const link = all(reason).find((n) => n.localName === 'a');
  assert.equal(link.attrs.href, FLY_TOKEN_HREF);
  fire(btn, 'click');
  await flush();
  assert.equal(mDialog(root), undefined);
});

test('N1 no native dialog in the new and changed source files', async () => {
  const fs = await import('node:fs');
  const path = await import('node:path');
  const { fileURLToPath } = await import('node:url');
  const base = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', 'src');
  const files = ['api-fly.js', 'lib/fly-settings.js', 'lib/onboard.js', 'lib/ready-cards.js', 'screens/Onboard.js',
    'screens/ProjectReady.js', 'screens/settings/fleet/Machines.js', 'ui/FleetKeySheet.js', 'ui/BoxSheet.js'];
  for (const f of files) {
    const code = fs.readFileSync(path.join(base, f), 'utf8').split('\n').filter((l) => !/^\s*\/\//.test(l)).join('\n');
    assert.ok(code.length > 0, `read ${f}`);
    assert.doesNotMatch(code, /\b(?:window\.)?(confirm|alert|prompt)\s*\(/, `${f} calls a native dialog`);
  }
});
