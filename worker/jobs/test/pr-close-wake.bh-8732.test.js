// BH-8732 rebuild (after #9341): a person's close of a PR is a WAKING
// `pull_request.closed` delivery. Since BH-9934 its PR record rides the wake
// batch (routes/webhooks.js recordWake, prRecordStmts), so recordPrRecord's
// hook never runs for it. recordWake calls the close hook AFTER that batch
// commits (prCloseAfterWake, lib/pr-record-intake.js). Driven through the REAL
// worker.fetch, signed, on node:sqlite with the composed jobs schema.
//   WK1  a closed unmerged delivery moves the ticket to abandoned, one event, one record row
//   WK2  the same delivery again (duplicate) and a second close delivery move nothing more
//   WK3  a merged close writes merged and abandons nothing
//   WK4  a hook failure leaves the delivery 200, one record row, no event
//   WK5  a non-closed waking delivery (labeled) runs no hook
//   WK6  a reopened delivery undoes this hook's own abandon (back to pr_open);
//        a reopen of a PR whose ticket this hook did not abandon moves nothing
import test from 'node:test';
import assert from 'node:assert/strict';
import { createHmac } from 'node:crypto';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { ensureColumns } from '../src/lib/core.js';
import { ROWS_SQL } from '../src/lib/pr-close-lifecycle.js';

const SECRET = 'tok-fixture-bh8732-wake';
const GH = 'gh-fixture-secret-bh8732';
const NOW = '2026-11-27T12:00:00Z';
const P = 'cromford';
const SKIP = (await openDb()) === null && 'node:sqlite unavailable in this runtime';

const sign = (body) => 'sha256=' + createHmac('sha256', GH).update(body).digest('hex');
let dn = 0;
const did = () => `dlv-8732-${++dn}`;
async function hook(env, event, payload, delivery = did()) {
  const body = JSON.stringify(payload);
  const headers = {
    'content-type': 'application/json', 'x-github-event': event,
    'x-hub-signature-256': sign(body), 'x-github-delivery': delivery,
  };
  const res = await worker.fetch(new Request('https://jobs.test/webhooks/github', { method: 'POST', headers, body }), env);
  return { status: res.status, body: await res.json().catch(() => null) };
}
async function fresh(tt) {
  tt.mock.timers.enable({ apis: ['Date'], now: Date.parse(NOW) });
  const o = await openDb();
  await ensureColumns({ DB: o.DB }, 'build_queue');
  await ensureColumns({ DB: o.DB }, 'pr_records');
  return { ...o, env: { DB: o.DB, HARNESS_SECRET: SECRET, GITHUB_WEBHOOK_SECRET: GH } };
}
function seedRow(db, key, phase) {
  db.prepare(`INSERT INTO build_queue (project, ticket_key, status, enqueued_at, updated_at, phase, phase_at, phase_actor)
    VALUES (?, ?, 'done', '2026-11-01T00:00:00Z', '2026-11-01T00:00:00Z', ?, ?, ?)`)
    .run(P, key, phase, phase ? '2026-11-01T00:00:00Z' : null, phase ? 'seed' : null);
}
const phaseOf = (db, key) => db.prepare('SELECT phase FROM build_queue WHERE project = ? AND ticket_key = ?').get(P, key).phase;
const events = (db, key) => db.prepare('SELECT actor, to_phase, pr, reason FROM ticket_events WHERE ticket_key = ? ORDER BY id').all(key).map((r) => ({ ...r }));
const prRows = (db, n) => db.prepare('SELECT state FROM pr_records WHERE number = ?').all(n).map((r) => ({ ...r }));
const closed = (n, key, o = {}, action = 'closed') => ({
  action, number: n, repository: { full_name: 'example-org/cromford', default_branch: 'main' },
  pull_request: {
    number: n, state: 'closed', merged: false, merged_at: null, draft: false, updated_at: '2026-11-27T11:58:00Z',
    head: { ref: `ticket/${key.toLowerCase()}`, sha: 'a'.repeat(40) }, base: { ref: 'main', sha: 'b'.repeat(40) },
    labels: [{ name: 'ai-build' }], ...o,
  },
});

test('WK1 a waking closed-unmerged delivery abandons the ticket', { skip: SKIP }, async (tt) => {
  const { db, env } = await fresh(tt);
  seedRow(db, 'BH-7941', 'pr_open');
  const r = await hook(env, 'pull_request', closed(8701, 'BH-7941'));
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.duplicate, false);
  assert.ok(r.body.wake, 'the delivery woke (the record rode the wake batch)');
  assert.deepEqual(prRows(db, 8701), [{ state: 'closed' }]);
  assert.equal(phaseOf(db, 'BH-7941'), 'abandoned');
  assert.deepEqual(events(db, 'BH-7941'), [
    { actor: 'pr-records', to_phase: 'abandoned', pr: 8701, reason: 'PR #8701 closed unmerged (webhook)' },
  ]);
});

test('WK2 a redelivered or repeated close does not double-transition', { skip: SKIP }, async (tt) => {
  const { db, env } = await fresh(tt);
  seedRow(db, 'BH-7942', null);
  const id = did();
  const a = await hook(env, 'pull_request', closed(8702, 'BH-7942'), id);
  assert.equal(a.status, 200);
  const b = await hook(env, 'pull_request', closed(8702, 'BH-7942'), id);
  assert.equal(b.status, 200);
  assert.equal(b.body.duplicate, true);
  // a second, distinct close delivery of the same PR
  const c = await hook(env, 'pull_request', closed(8702, 'BH-7942', { updated_at: '2026-11-27T11:59:00Z' }));
  assert.equal(c.status, 200);
  assert.equal(phaseOf(db, 'BH-7942'), 'abandoned');
  assert.equal(events(db, 'BH-7942').length, 1);
  assert.equal(prRows(db, 8702).length, 1);
});

test('WK3 a merged close writes merged and abandons nothing', { skip: SKIP }, async (tt) => {
  const { db, env } = await fresh(tt);
  seedRow(db, 'BH-7943', 'pr_open');
  const r = await hook(env, 'pull_request', closed(8703, 'BH-7943', { merged: true, merged_at: '2026-11-27T11:58:00Z' }));
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.deepEqual(prRows(db, 8703), [{ state: 'merged' }]);
  assert.equal(phaseOf(db, 'BH-7943'), 'pr_open');
  assert.equal(events(db, 'BH-7943').length, 0);
});

test('WK4 a hook failure never fails the delivery', { skip: SKIP }, async (tt) => {
  const { db, env } = await fresh(tt);
  seedRow(db, 'BH-7944', 'pr_open');
  // The close path's first read (ROWS_SQL) throws; every other statement is real.
  const inner = env.DB;
  const DB = {
    prepare: (sql) => {
      if (sql === ROWS_SQL) throw new Error('fixture: lifecycle read fails');
      return inner.prepare(sql);
    },
    batch: (stmts) => inner.batch(stmts),
  };
  const warn = tt.mock.method(console, 'warn', () => {});
  const r = await hook({ ...env, DB }, 'pull_request', closed(8704, 'BH-7944'));
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.duplicate, false);
  assert.deepEqual(prRows(db, 8704), [{ state: 'closed' }]);
  assert.equal(phaseOf(db, 'BH-7944'), 'pr_open');
  assert.equal(events(db, 'BH-7944').length, 0);
  assert.ok(warn.mock.callCount() >= 1);
  assert.equal(db.prepare("SELECT count(*) AS n FROM webhook_deliveries WHERE vendor = 'github:dead'").get().n, 0);
});

test('WK5 a waking delivery that is not a close runs no hook', { skip: SKIP }, async (tt) => {
  const { db, env } = await fresh(tt);
  seedRow(db, 'BH-7945', 'pr_open');
  const p = closed(8705, 'BH-7945', { state: 'closed', labels: [{ name: 'ai-build' }, { name: 'dequeued' }] }, 'labeled');
  p.label = { name: 'dequeued' };
  const r = await hook(env, 'pull_request', p);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.ok(r.body.wake, 'the labeled delivery woke');
  assert.deepEqual(prRows(db, 8705), [{ state: 'closed' }]);
  assert.equal(phaseOf(db, 'BH-7945'), 'pr_open');
  assert.equal(events(db, 'BH-7945').length, 0);
});

test('WK6 a waking reopened delivery undoes only this hook\'s own abandon', { skip: SKIP }, async (tt) => {
  const { db, env } = await fresh(tt);
  seedRow(db, 'BH-7946', 'pr_open');
  const c = await hook(env, 'pull_request', closed(8706, 'BH-7946'));
  assert.equal(c.status, 200);
  assert.equal(phaseOf(db, 'BH-7946'), 'abandoned');
  const open = (n, key) => closed(n, key, { state: 'open', updated_at: '2026-11-27T11:59:00Z' }, 'reopened');
  const r = await hook(env, 'pull_request', open(8706, 'BH-7946'));
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.ok(r.body.wake, 'the reopened delivery woke');
  assert.deepEqual(prRows(db, 8706), [{ state: 'open' }]);
  assert.equal(phaseOf(db, 'BH-7946'), 'pr_open');
  assert.deepEqual(events(db, 'BH-7946').map((e) => [e.actor, e.to_phase, e.pr]),
    [['pr-records', 'abandoned', 8706], ['pr-records', 'pr_open', 8706]]);
  // the same reopen again: nothing more
  await hook(env, 'pull_request', open(8706, 'BH-7946'));
  assert.equal(events(db, 'BH-7946').length, 2);
  // a ticket abandoned by someone else (the resolver): a reopen moves nothing
  seedRow(db, 'BH-7947', 'abandoned');
  const o = await hook(env, 'pull_request', open(8707, 'BH-7947'));
  assert.equal(o.status, 200);
  assert.equal(phaseOf(db, 'BH-7947'), 'abandoned');
  assert.equal(events(db, 'BH-7947').length, 0);
});
