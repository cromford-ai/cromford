import test from 'node:test';
import assert from 'node:assert/strict';
import { render } from 'preact-render-to-string';
import { h } from 'preact';
import {
  accountRows, checkCeiling, keySecretName, keyStatusFor, loadKeyStatuses, makeAccountSetter, checkAccountLabel,
} from '../src/lib/project-accounts.js';
import { ProjectAccountsView } from '../src/screens/ProjectAccounts.js';

// BH-9473: PROJECT ACCOUNTS gets AUTH (claude_auth.<p>), RUNNER LOCK
// (runner_lock.<p>) and DAILY CEILING (cost_ceiling.<p>). An api-key project
// disables the account label and the pool choice. The key itself is never
// shown or typed: the screen reads only whether the Fly secret NAME is set.

const settings = [
  { key: 'account.project-3', value: 'own:project-3', actor: 'console', updated_at: '2026-12-01T10:00:00Z' },
  { key: 'claude_auth.alpha', value: 'api-key', actor: 'console', updated_at: '2026-12-01T11:00:00Z' },
  { key: 'runner_lock.alpha', value: 'claude', actor: 'console', updated_at: '2026-12-01T11:00:00Z' },
  { key: 'cost_ceiling.alpha', value: '20', actor: 'console', updated_at: '2026-12-01T11:00:00Z' },
  { key: 'cost_ceiling.ceiling-only', value: '5', actor: 'console', updated_at: '2026-12-01T11:00:00Z' },
  { key: 'claude_auth.project-3', value: 'oauth', actor: 'console', updated_at: '2026-12-01T11:00:00Z' },
];
const rowsFor = (projects = ['project-3', 'alpha', 'project-5-os']) => accountRows(settings, projects);
const by = (rows) => Object.fromEntries(rows.map((r) => [r.project, r]));

test('R1-R3 accountRows reads claude_auth., runner_lock. and cost_ceiling.; no row is oauth / null / null', () => {
  const rows = by(rowsFor());
  assert.equal(rows.alpha.auth, 'api-key', 'R1');
  assert.equal(rows['project-3'].auth, 'oauth');
  assert.equal(rows['project-5-os'].auth, 'oauth', 'R1 no row = oauth');
  assert.equal(rows.alpha.lock, 'claude', 'R2');
  assert.equal(rows['project-5-os'].lock, null, 'R2 no row = null');
  assert.equal(rows.alpha.ceiling, '20', 'R3');
  assert.equal(rows['project-5-os'].ceiling, null, 'R3 no row = null');
  assert.ok(rows['ceiling-only'], 'R3 a project with only a cost_ceiling. row still gets a row');
  assert.equal(rows['ceiling-only'].ceiling, '5');
  assert.equal(rows['project-3'].label, 'own:project-3', 'the BH-1657 field is unchanged');
});

test('A7 authOk follows the worker project rule; a dotted name cannot hold an auth row', () => {
  const rows = by(accountRows([], ['a.b', 'beta-two', 'x_1']));
  assert.equal(rows['a.b'].authOk, false);
  assert.equal(rows['beta-two'].authOk, true);
  assert.equal(rows.x_1.authOk, true);
  const html = view({ rows: [rows['a.b']] });
  assert.match(html, /<select[^>]*aria-label="auth for a\.b"[^>]*disabled/, 'AUTH disabled');
  assert.match(html, /<select[^>]*aria-label="runner lock for a\.b"[^>]*disabled/, 'RUNNER LOCK disabled');
  assert.ok(html.includes('this project name cannot hold an auth row'));
});

test('K1-K7 keyStatusFor reads the secret NAME only: set / missing / unknown', () => {
  const resp = (names) => ({ project: 'alpha', names });
  assert.equal(keySecretName('alpha'), 'ANTHROPIC_API_KEY_ALPHA');
  assert.equal(keySecretName('beta-two'), 'ANTHROPIC_API_KEY_BETA_TWO', 'K6 - becomes _');
  assert.equal(keyStatusFor(resp([{ name: 'ANTHROPIC_API_KEY_ALPHA', set_at: '2026-12-01T00:00:00Z' }]), 'alpha'), 'set', 'K1');
  assert.equal(keyStatusFor(resp([]), 'alpha'), 'missing', 'K2 no row');
  assert.equal(keyStatusFor(resp([{ name: 'ANTHROPIC_API_KEY_ALPHA', set_at: null }]), 'alpha'), 'missing', 'K3 set_at null');
  assert.equal(keyStatusFor(resp([{ name: 'ANTHROPIC_API_KEY', set_at: '2026-12-01T00:00:00Z' }]), 'alpha'), 'missing', 'K4 no suffix');
  assert.equal(keyStatusFor(resp([{ name: 'ANTHROPIC_API_KEY_ALPHA_OLD', set_at: '2026-12-01T00:00:00Z' }]), 'alpha'), 'missing', 'K5 prefix match');
  assert.equal(keyStatusFor(resp([{ name: 'ANTHROPIC_API_KEY_BETA_TWO', set_at: 'x' }]), 'beta-two'), 'set', 'K6');
  assert.equal(keyStatusFor(new Error('http_500'), 'alpha'), 'unknown', 'K7 the read threw');
  assert.equal(keyStatusFor({ project: 'alpha' }, 'alpha'), 'unknown', 'K7 no names array');
  assert.equal(keyStatusFor(null, 'alpha'), 'unknown', 'K7 null');
});

test('C1-C10 checkCeiling: a decimal >= 0 or off; refuses, never clamps, never echoes', () => {
  for (const [raw, value] of [['20', '20'], ['0', '0'], ['12.5', '12.5'], ['off', 'off'], [' 20 ', '20'], ['99999999.99', '99999999.99']]) {
    assert.deepEqual(checkCeiling(raw), { ok: true, value }, `accepts ${JSON.stringify(raw)}`);
  }
  for (const raw of ['-1', '1e3', '20usd', 'OFF', 'OFF ', 'sk-ant-api03-x', '', '   ', '123456789', '1.234', '.5', null, undefined]) {
    const r = checkCeiling(raw);
    assert.equal(r.ok, false, `refused ${JSON.stringify(raw)}`);
    assert.ok(r.message, 'a refusal has a message');
    if (raw && raw.trim()) assert.ok(!r.message.includes(raw.trim()), `the message does not repeat ${raw}`);
  }
});

const KEYS = { alpha: 'set' };
function view(over = {}) {
  return render(h(ProjectAccountsView, {
    rows: rowsFor(), keyStatus: KEYS,
    error: null, loading: false, busy: null, guard: (_k, fn) => fn(),
    onSet: () => {}, onAuth: () => {}, onLock: () => {}, onCeiling: () => {}, onChoose: () => {},
    ...over,
  }));
}

test('V1-V3 the view renders an AUTH select, a RUNNER LOCK cell and a DAILY CEILING input', () => {
  const html = view();
  assert.match(html, /<select[^>]*aria-label="auth for project-3"/, 'V1 AUTH select');
  assert.match(html, /<option[^>]*value="oauth"/);
  assert.match(html, /<option[^>]*value="api-key"/);
  assert.match(html, /<select[^>]*aria-label="runner lock for project-3"/, 'V2 an unlocked row has the select');
  assert.ok(html.includes('clear it with bin/protected-setting.sh'), 'V2 a locked row says how to clear it (A6)');
  assert.doesNotMatch(html, /<select[^>]*aria-label="runner lock for alpha"/, 'V2 a locked row has no select');
  assert.match(html, /<input[^>]*value="20"[^>]*aria-label="daily ceiling for alpha"/, 'V3 the stored ceiling');
  assert.ok(html.includes('lower of this and the project budget wins'));
  for (const col of ['PROJECT', 'AUTH', 'ACCOUNT', 'RUNNER LOCK', 'DAILY CEILING', 'SET BY', 'UPDATED']) {
    assert.ok(html.includes(`>${col}<`), `column ${col}`);
  }
});

test('V4 an api-key row disables the account input, SET and CHOOSE…, with one line why', () => {
  // A dirty draft would show SET; render the api-key row with a label stored so SET can be checked too.
  const rows = rowsFor().map((r) => (r.project === 'alpha' ? { ...r, label: null } : r));
  const html = view({ rows });
  assert.match(html, /<input[^>]*aria-label="account label for alpha"[^>]*disabled/, 'account input disabled');
  assert.match(html, /<button[^>]*disabled[^>]*aria-label="choose the AI account for alpha"/, 'CHOOSE… disabled');
  assert.ok(html.includes('API key project: it pays with its own key, so no account or pool applies'), 'the A8 note');
  assert.doesNotMatch(html, /<input[^>]*aria-label="account label for project-3"[^>]*disabled/, 'an oauth row is not disabled');
  assert.doesNotMatch(html, /<button[^>]*disabled[^>]*aria-label="choose the AI account for project-3"/);
});

test('V5 the key chip shows set / missing / unknown and never a key', () => {
  for (const status of ['set', 'missing', 'unknown']) {
    const html = view({ keyStatus: { alpha: status } });
    assert.ok(html.includes(`secret ${status}`), status);
    assert.ok(!html.includes('sk-ant-'), 'no key string in the HTML');
  }
  const none = view({ keyStatus: {} });
  assert.ok(!none.includes('secret set') && !none.includes('secret missing'), 'no read yet is not set or missing');
  // An oauth row shows no chip.
  const oauthOnly = view({ rows: rowsFor(['project-3']).filter((r) => r.project === 'project-3') });
  assert.ok(!oauthOnly.includes('secret '), 'an oauth row has no key chip');
});

test('V6 every input is the account label or the ceiling, and each refuses a key', () => {
  const html = view();
  const inputs = html.match(/<input[^>]*>/g) || [];
  assert.ok(inputs.length >= 2);
  for (const tag of inputs) {
    assert.match(tag, /aria-label="(account label|daily ceiling) for /, tag);
  }
  assert.equal(checkAccountLabel('sk-ant-api03-abc').ok, false);
  const c = checkCeiling('sk-ant-api03-abc');
  assert.equal(c.ok, false);
  assert.ok(!c.message.includes('sk-ant'), 'the ceiling refusal does not repeat the input');
});

test('V7 seven sortable headers; V8 the table scrolls in its own box', () => {
  const html = view();
  assert.equal((html.match(/aria-sort=/g) || []).length, 7, 'V7');
  assert.match(html, /class="tablewrap/, 'V8');
});

function setter(answer = true, write = async (b) => ({ setting: b })) {
  const writes = []; const asked = []; const notes = [];
  const s = makeAccountSetter({
    confirm: async (o) => { asked.push(o); return answer; },
    writeSetting: async (b) => { writes.push(b); return write(b); },
    onNote: (n) => notes.push(n),
  });
  return { s, writes, asked, notes };
}

test('W1 setAuth opens the confirm and sends claude_auth.<p>; cancel sends nothing', async () => {
  const row = { project: 'alpha', auth: 'oauth', authOk: true };
  const no = setter(false);
  assert.equal((await no.s.setAuth(row, 'api-key')).status, 'cancelled');
  assert.equal(no.writes.length, 0);
  assert.equal(no.asked.length, 1, 'the in-app confirm was asked');
  const yes = setter(true);
  assert.equal((await yes.s.setAuth(row, 'api-key')).status, 'written');
  assert.deepEqual(yes.writes, [{ key: 'claude_auth.alpha', value: 'api-key', actor: 'console' }]);
  assert.match(String(yes.asked[0].body), /own key/);
  assert.equal((await yes.s.setAuth(row, 'API-KEY')).status, 'invalid', 'only the worker enum');
  assert.equal((await yes.s.setAuth(row, 'sk-ant-api03-x')).status, 'invalid');
  assert.equal((await yes.s.setAuth({ ...row, project: 'a.b', authOk: false }, 'oauth')).status, 'invalid', 'A7');
  assert.equal(yes.writes.length, 1, 'an invalid value never reaches the worker');
});

test('W2 setLock sends runner_lock.<p>=claude; W3 a 0 ceiling uses the "refuses every call" confirm', async () => {
  const w = setter(true);
  assert.equal((await w.s.setLock({ project: 'alpha', authOk: true })).status, 'written');
  assert.deepEqual(w.writes.at(-1), { key: 'runner_lock.alpha', value: 'claude', actor: 'console' });
  assert.equal((await w.s.setLock({ project: 'a.b', authOk: false })).status, 'invalid');
  assert.equal((await w.s.setCeiling({ project: 'alpha' }, '0')).status, 'written');
  assert.deepEqual(w.writes.at(-1), { key: 'cost_ceiling.alpha', value: '0', actor: 'console' });
  assert.match(String(w.asked.at(-1).body), /refuses every call/);
  await w.s.setCeiling({ project: 'alpha' }, '12.5');
  assert.doesNotMatch(String(w.asked.at(-1).body), /refuses every call/);
  assert.deepEqual(w.writes.at(-1), { key: 'cost_ceiling.alpha', value: '12.5', actor: 'console' });
  const n = w.writes.length;
  assert.equal((await w.s.setCeiling({ project: 'alpha' }, 'sk-ant-api03-x')).status, 'invalid');
  assert.equal(w.writes.length, n, 'a refused ceiling sends nothing');
});

test('W4 a 403 from the worker is failed, with the owner-proof message', async () => {
  const err = Object.assign(new Error('human_proof_required'), { status: 403 });
  const f = setter(true, async () => { throw err; });
  const r = await f.s.setAuth({ project: 'alpha', authOk: true }, 'api-key');
  assert.equal(r.status, 'failed');
  assert.match(r.message, /needs the owner proof: sign in through Cloudflare Access as an owner, or use bin\/protected-setting\.sh/);
  assert.equal(f.notes.at(-1).ok, false);
  const e400 = Object.assign(new Error('claude_auth.<project> must be oauth or api-key'), { status: 400 });
  const g = setter(true, async () => { throw e400; });
  const r2 = await g.s.setAuth({ project: 'alpha', authOk: true }, 'oauth');
  assert.equal(r2.status, 'failed');
  assert.match(r2.message, /must be oauth or api-key/, 'other errors keep the worker text');
});

test('W5 the real api: a billing 403 (code human_proof_required) is a refusal with status 403, not a lost session', async () => {
  const { api, AuthError } = await import('../src/api.js');
  const real = globalThis.fetch;
  const answer = (status, body) => { globalThis.fetch = async () => new Response(JSON.stringify(body), { status }); };
  try {
    answer(403, { error: 'claude_auth.alpha changes billing and vendor routing and needs the human verdict token', code: 'human_proof_required', key: 'claude_auth.alpha' });
    const e = await api.setCoordSetting({ key: 'claude_auth.alpha', value: 'api-key', actor: 'console' }).then(() => null, (x) => x);
    assert.ok(e, 'the 403 throws');
    assert.ok(!(e instanceof AuthError), 'not an AuthError: the session stays');
    assert.equal(e.status, 403);
    // Through the setter, that error is the owner-proof message.
    const f = setter(true, async (b) => api.setCoordSetting(b));
    const r = await f.s.setAuth({ project: 'alpha', authOk: true }, 'api-key');
    assert.equal(r.status, 'failed');
    assert.match(r.message, /needs the owner proof/);
    // A plain 403 with no code is still the lost-session answer, as before.
    answer(403, { error: 'unauthorized' });
    const e2 = await api.setCoordSetting({ key: 'x', value: 'y' }).then(() => null, (x) => x);
    assert.ok(e2 instanceof AuthError, 'a plain 403 is still an AuthError');
  } finally { globalThis.fetch = real; }
});

test('K8 loadKeyStatuses reads api-key projects only, in parallel, and one failure is unknown for that row only', async () => {
  const calls = []; let inflight = 0; let peak = 0;
  const fetchNames = async (p) => {
    calls.push(p); inflight++; peak = Math.max(peak, inflight);
    await null; // one microtask yield: parallel reads all start before any one ends
    inflight--;
    if (p === 'bad-fixture') throw new Error('http_500');
    return { project: p, names: p === 'good-fixture' ? [{ name: 'ANTHROPIC_API_KEY_GOOD_FIXTURE', set_at: '2026-12-01T00:00:00Z' }] : [] };
  };
  const rows = accountRows([
    { key: 'claude_auth.good-fixture', value: 'api-key' },
    { key: 'claude_auth.bad-fixture', value: 'api-key' },
    { key: 'claude_auth.none-fixture', value: 'api-key' },
    { key: 'claude_auth.oauth-fixture', value: 'oauth' },
  ], []);
  const out = await loadKeyStatuses(rows, fetchNames);
  assert.deepEqual([...calls].sort(), ['bad-fixture', 'good-fixture', 'none-fixture'], 'api-key rows only');
  assert.equal(peak, 3, 'the reads run in parallel');
  assert.equal(out['good-fixture'], 'set');
  assert.equal(out['bad-fixture'], 'unknown', 'a failed read is unknown, never missing');
  assert.equal(out['none-fixture'], 'missing');
  assert.equal(out['oauth-fixture'], undefined, 'an oauth row gets no read');
  assert.deepEqual(await loadKeyStatuses(accountRows([], ['oauth-only']), fetchNames), {});
});
