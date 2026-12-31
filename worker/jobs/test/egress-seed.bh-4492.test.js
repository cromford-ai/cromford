import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { jobsSchemaSql } from './lib/jobs-schema.js';

// BH-4492: the egress allowlist is one settings row per stage, seeded by schema.sql.
// bin/lib/egress.sh reads egress.stage.<stage>.hosts per build-stage call:
// execute may reach the model APIs and the package registries, review the
// model APIs only. Applied, not grepped: the rows must exist after the file is
// applied, and a re-apply (every deploy) must not reset an operator's edit.

const SCHEMA = jobsSchemaSql();
const AGENT_CALL = readFileSync(fileURLToPath(new URL('../../../bin/agent-call.sh', import.meta.url)), 'utf8');

async function db(t) {
  let DatabaseSync;
  try {
    ({ DatabaseSync } = await import('node:sqlite'));
  } catch {
    t.skip('node:sqlite unavailable on this runtime');
    return null;
  }
  const d = new DatabaseSync(':memory:');
  d.exec(SCHEMA);
  return d;
}

const row = (d, k) => d.prepare('SELECT value, actor, note FROM settings WHERE key=?').get(k);
const hosts = (v) => String(v).split(/[\s,]+/).filter(Boolean);

test('S1: execute gets registries + model APIs, review gets model APIs only', async (t) => {
  const d = await db(t);
  if (!d) return;
  const ex = row(d, 'egress.stage.execute.hosts');
  const rv = row(d, 'egress.stage.review.hosts');
  assert.ok(ex, 'no egress.stage.execute.hosts row after applying schema.sql');
  assert.ok(rv, 'no egress.stage.review.hosts row after applying schema.sql');
  for (const r of [ex, rv]) {
    assert.equal(r.actor, 'seed');
    assert.match(String(r.note), /BH-4492/);
    assert.ok(r.value.length <= 256, 'a seeded value must fit the PUT /api/settings 256-char bound');
  }
  assert.ok(hosts(ex.value).includes('registry.npmjs.org'));
  assert.ok(hosts(ex.value).includes('api.anthropic.com'));
  assert.ok(hosts(rv.value).includes('api.anthropic.com'));
  assert.deepEqual(hosts(rv.value).filter((h) => /registry\.|pypi|pythonhosted/.test(h)), [],
    'the review row must not carry a package registry');
  d.close();
});

// BH-11957 (F223): plan, fix, triage and qa read untrusted text, so each has a row.
const ENTRY_RE = /^(\*\.)?[a-z0-9]([a-z0-9.-]{0,251})(:[0-9]{1,5})?$/; // EG_ENTRY_RE, bin/lib/egress.sh
const GITHUB = ['github.com', 'api.github.com', 'codeload.github.com', '*.githubusercontent.com']; // soak-ok: a host name as data; no call is made
// fleet.conf: [prod host, serves a product board] per project with a prod URL.
const FLEET = readFileSync(fileURLToPath(new URL('../../../fleet.conf', import.meta.url)), 'utf8').split('\n')
  .filter((l) => l && !l.startsWith('#')).map((l) => l.trim().split(/\s+/))
  .filter((c) => c[2]?.startsWith('https://')).map((c) => [new URL(c[2]).host, c[3] !== '-']);
const covers = (list, h) => list.some((e) => e === h || (e.startsWith('*.') && h.endsWith(e.slice(1))));

test('S4: plan, fix, triage and qa carry the execute list, GitHub and every board host', async (t) => {
  const d = await db(t);
  if (!d) return;
  const boards = FLEET.filter(([, b]) => b).map(([h]) => h);
  assert.ok(boards.length >= 6 && boards.includes('os.project-3.example'), `fleet.conf gave ${boards}`);
  const ex = hosts(row(d, 'egress.stage.execute.hosts').value);
  for (const s of ['plan', 'fix', 'triage', 'qa']) {
    const r = row(d, `egress.stage.${s}.hosts`);
    assert.ok(r, `no egress.stage.${s}.hosts row`);
    assert.equal(r.actor, 'seed');
    const have = hosts(r.value);
    for (const h of have) assert.match(h, ENTRY_RE, `${s}: one bad entry voids the row`);
    for (const h of [...ex, ...GITHUB, ...boards]) assert.ok(have.includes(h), `${s} is missing ${h}`);
    // triage reads the shipped screen before a close-out, so it also has each production host.
    // prompts/project-3.md checks a merge on staging, a host fleet.conf does not name.
    const prod = s === 'triage' ? [...FLEET.map(([h]) => h), 'staging.project-3.life'] : [];
    for (const h of prod) assert.ok(have.includes(h), `${s} is missing ${h}`);
    if (s !== 'qa') assert.deepEqual([...have].sort(), [...new Set([...ex, ...GITHUB, ...boards, ...prod])].sort(), `${s} carries nothing else`);
  }
  const qa = hosts(row(d, 'egress.stage.qa.hosts').value);
  for (const h of ['x-preview.vercel.app', 'pr-1.x.pages.dev', 'api.clerk.com', 'a.clerk.accounts.dev', ...FLEET.map(([h]) => h)]) { // soak-ok: a host name as data; no call is made
    assert.ok(h === 'github.com' || covers(qa, h), `qa is missing ${h}`);
  }
  d.close();
});

test('S5: only the two ssh lanes have an off row, and no stage row is off', async (t) => {
  const d = await db(t);
  if (!d) return;
  const off = d.prepare("SELECT key FROM settings WHERE key LIKE 'egress.stage.%' AND value='off' ORDER BY key").all().map((r) => r.key);
  assert.deepEqual(off, ['egress.stage.triage.hosts.alert-triage', 'egress.stage.triage.hosts.medic']);
  d.close();
});

test('S2: a re-apply keeps an operator edit', async (t) => {
  const d = await db(t);
  if (!d) return;
  d.prepare("UPDATE settings SET value='api.anthropic.com github.com', actor='console' WHERE key='egress.stage.execute.hosts'").run();
  d.exec(SCHEMA);
  assert.equal(row(d, 'egress.stage.execute.hosts').value, 'api.anthropic.com github.com',
    're-applying schema.sql reset the execute egress row');
  d.close();
});

// Every runner run_attempt launches is wrapped in the fence, so every host a
// runner is pointed at must be in EVERY row. Read from agent-call, not a hand
// list: a new base_url that no row carries is a rung that 403s in a fenced
// stage (Fireworks, the tier-3b survival lane, was missed exactly that way).
// Plus the token-refresh hosts of the two OAuth logins the fleet runs on.
test('S3: every row carries every runner base_url host and the OAuth refresh hosts', async (t) => {
  const d = await db(t);
  if (!d) return;
  const base = [...AGENT_CALL.matchAll(/base_url="https?:\/\/([^/:"]+)/g)].map((m) => m[1]);
  assert.ok(base.includes('api.fireworks.ai') && base.includes('openrouter.ai'),
    `the base_url scan found only [${base}] in bin/agent-call.sh`);
  const want = [...new Set([...base, 'api.anthropic.com', 'platform.claude.com', 'auth.openai.com', 'chatgpt.com'])];
  for (const k of ['execute', 'review', 'plan', 'fix', 'triage', 'qa'].map((s) => `egress.stage.${s}.hosts`)) {
    const have = hosts(row(d, k).value);
    for (const h of want) assert.ok(have.includes(h), `${k} is missing ${h}`);
  }
  d.close();
});
