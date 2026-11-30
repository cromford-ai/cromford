// BH-10651: the custody vocabulary word dead_letter, over the REAL composed
// schema (the node:sqlite D1 shim), driven through the REAL worker.fetch.
//
//   D1 the claim dequeue-watch writes on a dead-letter (state ejected,
//      next_action dead_letter, lease 1 s, the dqw-requeue token) is 200, and
//      GET /api/custody/row reads back dead_letter and the token
//   D2 the hyphen form "dead-letter" is a 400 next_action and writes 0 rows
//   D3 a person's clear (operator, ejected, wait) takes the row once the 1 s
//      lease has ended, and drops the token
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { CUSTODY_ACTIONS } from '../src/routes/custody.js';

const SECRET = 'test-secret-fixture';
const HEAD = 'ab00000000000000000000000000000000000004';
const TOKEN = `dqw-requeue pr=101 n=3 head=${HEAD} at=1800001800 dead-letter`;

const call = (DB, path, { method = 'GET', body } = {}) => {
  const req = new Request(`https://jobs.test${path}`, {
    method,
    headers: { authorization: `Bearer ${SECRET}`, 'content-type': 'application/json' },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  return worker.fetch(req, { DB, HARNESS_SECRET: SECRET }).then(async (res) => ({
    status: res.status, body: await res.json().catch(() => null),
  }));
};
const claim = (DB, body) => call(DB, '/api/custody/claim', { method: 'POST', body });
const deadClaim = (ticket, next_action = 'dead_letter') => ({
  project: 'cromford', ticket, lane: 'dequeue-watch', state: 'ejected', next_action,
  pr: 101, lease_s: 1, evidence: TOKEN,
});

test('D1 a dead_letter claim is taken and reads back', async (t) => {
  const o = await openDb(); if (!o) return t.skip('node:sqlite unavailable');
  const { DB } = o;
  assert.ok(CUSTODY_ACTIONS.includes('dead_letter'));
  const r = await claim(DB, deadClaim('BH-101'));
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.ok, true);
  const row = await call(DB, '/api/custody/row?project=cromford&ticket=BH-101');
  assert.equal(row.status, 200);
  assert.equal(row.body.row.next_action, 'dead_letter');
  assert.equal(row.body.row.last_evidence, TOKEN);
  assert.equal(row.body.row.pr_number, 101);
  assert.equal(row.body.row.owner_lane, 'dequeue-watch');
});

test('D2 the hyphen form is a 400 and writes nothing', async (t) => {
  const o = await openDb(); if (!o) return t.skip('node:sqlite unavailable');
  const { db, DB } = o;
  const r = await claim(DB, deadClaim('BH-102', 'dead-letter'));
  assert.equal(r.status, 400);
  assert.equal(r.body.error, 'next_action');
  assert.equal(db.prepare('SELECT count(*) AS n FROM ticket_custody').get().n, 0);
});

test("D3 a person's clear takes the row after the 1 s lease and drops the token", async (t) => {
  const o = await openDb(); if (!o) return t.skip('node:sqlite unavailable');
  const { db, DB } = o;
  assert.equal((await claim(DB, deadClaim('BH-103'))).status, 200);
  // the 1 s lease has ended (set it in the past instead of sleeping)
  db.prepare("UPDATE ticket_custody SET lease_expires_at = '2000-01-01T00:00:00Z' WHERE ticket = 'BH-103'").run();
  const r = await claim(DB, {
    project: 'cromford', ticket: 'BH-103', lane: 'operator', state: 'ejected', next_action: 'wait',
    lease_s: 1, evidence: 'dqw cleared by a person',
  });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  const row = await call(DB, '/api/custody/row?project=cromford&ticket=BH-103');
  assert.equal(row.body.row.next_action, 'wait');
  assert.equal(row.body.row.last_evidence, 'dqw cleared by a person');
});
