import test from 'node:test';
import assert from 'node:assert/strict';
import { createHmac } from 'node:crypto';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';

// BH-12122: a PR comment writes the `held` gate fact only when GitHub says its
// author is OWNER, MEMBER or COLLABORATOR. Before, any non-bot did. Each case is
// a signed delivery to /webhooks/github over the real schema in node:sqlite.
// The worker makes no permission read: an author whose association does not
// settle it writes nothing and leaves one console.warn.

const REPO = 'example-org/cromford';
const GH = 'fixture-gh-secret';

async function setup(t) {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable on this runtime'); return null; }
  const env = { DB: o.DB, HARNESS_SECRET: 'fixture-bearer', GITHUB_WEBHOOK_SECRET: GH };
  const warns = [];
  t.mock.method(console, 'warn', (...a) => { warns.push(a.map(String).join(' ')); });
  let n = 0;
  const say = async (association, body, user = { login: 'fixture-person', type: 'User' }) => {
    n += 1;
    const raw = JSON.stringify({
      action: 'created', repository: { full_name: REPO },
      issue: { number: 7, pull_request: { url: `https://github.com/${REPO}/pull/7` } }, // soak-ok: a URL as data; no call is made
      comment: { body, user, ...(association === undefined ? {} : { author_association: association }) },
    });
    const res = await worker.fetch(new Request('https://jobs.test/webhooks/github', {
      method: 'POST', body: raw,
      headers: { 'content-type': 'application/json', 'x-github-event': 'issue_comment', 'x-github-delivery': `dlv-${n}`,
        'x-hub-signature-256': 'sha256=' + createHmac('sha256', GH).update(raw).digest('hex') },
    }), env);
    assert.ok(res.status < 300, `the delivery answers ${res.status}`);
  };
  // SELECT *: the first gate write adds the held column.
  const held = () => o.db.prepare("SELECT * FROM pr_state_events WHERE state='gate' ORDER BY id").all().map((r) => r.held);
  const gate = async () => {
    const res = await worker.fetch(new Request(`https://jobs.test/api/pr-state/gate?repo=${REPO}`, {
      headers: { authorization: 'Bearer fixture-bearer' } }), env);
    return (await res.json()).rows;
  };
  const gateWarns = () => warns.filter((w) => w.includes('[pr-gate-intake]'));
  return { say, held, gate, gateWarns };
}

for (const a of ['OWNER', 'MEMBER', 'COLLABORATOR', 'owner']) {
  test(`P1: ${a}: HOLD records held 1, RESUME records held 0`, async (t) => {
    const c = await setup(t); if (!c) return;
    await c.say(a, 'HOLD: wait');
    await c.say(a, 'RESUME');
    assert.deepEqual(c.held(), [1, 0]);
    assert.equal(c.gateWarns().length, 0);
  });
}

for (const a of ['NONE', 'FIRST_TIMER', 'FIRST_TIME_CONTRIBUTOR', 'MANNEQUIN']) {
  test(`P2: ${a} records nothing and warns nothing`, async (t) => {
    const c = await setup(t); if (!c) return;
    for (const b of ['HOLD: wait', 'RESUME', 'ABANDON']) await c.say(a, b);
    assert.deepEqual(c.held(), []);
    assert.equal(c.gateWarns().length, 0);
  });
}

for (const [name, a] of [['absent', undefined], ['null', null], ['empty', ''], ['numeric', 7], ['CONTRIBUTOR', 'CONTRIBUTOR']]) {
  test(`P3: ${name} association records nothing and leaves one warn`, async (t) => {
    const c = await setup(t); if (!c) return;
    await c.say(a, 'RESUME fixture-body-text');
    assert.deepEqual(c.held(), []);
    assert.equal(c.gateWarns().length, 1);
    const w = c.gateWarns()[0];
    assert.match(w, /example-org\/cromford#7/);
    assert.match(w, /fixture-person/);
    assert.ok(!w.includes('fixture-body-text'), 'the warn holds no comment text');
  });
}

test('P3: an unknown author with no hold word, and a bot, warn nothing', async (t) => {
  const c = await setup(t); if (!c) return;
  await c.say(undefined, 'please HOLD: this');
  await c.say('MEMBER', 'HOLD: x', { login: 'relay[bot]', type: 'Bot' });
  await c.say(undefined, 'HOLD: x', { login: 'relay[bot]', type: 'Bot' });
  await c.say('NONE', 'HOLD: x', { login: 'cromford', type: 'User' });
  assert.deepEqual(c.held(), []);
  assert.equal(c.gateWarns().length, 0);
});

test('P3: a comment with no user records nothing and still leaves one warn', async (t) => {
  const c = await setup(t); if (!c) return;
  await c.say(undefined, 'RESUME', null);
  assert.deepEqual(c.held(), []);
  assert.equal(c.gateWarns().length, 1);
});

test("P4: an owner's HOLD, then an outsider's RESUME: the PR stays held", async (t) => {
  const c = await setup(t); if (!c) return;
  await c.say('OWNER', 'HOLD: wait');
  await c.say('NONE', 'RESUME');
  await c.say('CONTRIBUTOR', 'RESUME');
  const rows = await c.gate();
  assert.equal(rows.length, 1);
  assert.equal(rows[0].held, 1);
});
