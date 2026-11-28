// BH-8732 (lifecycle 2/6): a PR closed unmerged moves its ticket to
// `abandoned`; a move to merged or closed needs a merged PR record. Driven
// through the REAL worker.fetch over the REAL composed schema (the node:sqlite
// D1 shim), as test/ticket-lifecycle.bh-8731.test.js.
//
//   K1  the new edges and owners in lib/lifecycle.js
//   K2  a move to merged/closed needs a merged PR record on a branch that names
//       the ticket (mc_ticket_of_branch grammar) or a train branch: 6 accepted,
//       6 refused 409 no_merged_pr, nothing written
//   K3  check order: illegal stays illegal_transition, no row stays 404, a
//       warm accepted merged move is 3 statements
//   R1  the reproduction: PUT /api/pr-records closed on ticket/bh-8533-r2
//       moves the done/NULL-phase row to abandoned with one pr-records event
//   H1  the PUT answer, the reason and the phase columns of an abandon
//   H2  the close decision table (18 cases), each through the PUT
//   H3  the reopen undo: ours -> pr_open; not_ours x3 writes nothing
//   H5  rebuild-fresh from pr_open and ejected: building, then the close skips
//   H4  the hook never throws: a failing lifecycle read leaves the PUT 200
//   W1  the webhook writer (recordPrRecord) abandons on a closed unmerged PR
//   W2  the same delivery with merged: true writes merged and abandons nothing
//   W3  a newer write of an unchanged `closed` (issue_comment webhook, PUT
//       refresh) on a train member outside the window abandons nothing
//   X1  EXPLAIN QUERY PLAN at 10 000 build_queue / 20 000 pr_records rows
//   T1  wrong tenant: a close for a key with no row writes 0 rows anywhere
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb, d1 } from './lib/d1-sqlite.bh-1030.js';
import { ensureColumns } from '../src/lib/core.js';
import { recordPrRecord } from '../src/lib/pr-record-intake.js';
import { READ_MERGED_SQL, mergedHeadNames } from '../src/routes/ticket-lifecycle.js';
import { ROWS_SQL, SIBLING_SQL, TRAIN_SQL, ticketKeyOf, trainNames } from '../src/lib/pr-close-lifecycle.js';

const SECRET = 'test-secret-fixture';
const REPO = 'example-org/cromford';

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
const move = (DB, body) => call(DB, '/api/lifecycle/transition', { method: 'POST', body });
const putPr = (DB, number, fields, extra = {}) =>
  call(DB, '/api/pr-records', { method: 'PUT', body: { repo: REPO, number, source: 'fleet', fields, ...extra } });

async function fresh(hooks) {
  const o = await openDb(hooks);
  await ensureColumns({ DB: d1(o.db) }, 'build_queue');
  await ensureColumns({ DB: d1(o.db) }, 'pr_records');
  return o;
}
function seedRow(db, project, key, phase = null, status = 'done') {
  db.prepare(`INSERT INTO build_queue (project, ticket_key, status, enqueued_at, updated_at, phase, phase_at, phase_actor)
    VALUES (?, ?, ?, '2026-10-01T00:00:00Z', '2026-10-01T00:00:00Z', ?, ?, ?)`)
    .run(project, key, status, phase, phase ? '2026-10-01T00:00:00Z' : null, phase ? 'seed' : null);
}
const rowOf = (db, project, key) => db.prepare(
  'SELECT phase, phase_actor FROM build_queue WHERE project = ? AND ticket_key = ?').get(project, key);
const eventsOf = (db, project, key) => db.prepare(
  'SELECT * FROM ticket_events WHERE project = ? AND ticket_key = ? ORDER BY id').all(project, key);
const eventCount = (db) => db.prepare('SELECT count(*) AS n FROM ticket_events').get().n;
const setting = (db, key, value) => db.prepare(
  "INSERT INTO settings (key,value,note,actor,updated_at) VALUES (?,?,'t','test','2026-11-02T00:00:00Z') ON CONFLICT(key) DO UPDATE SET value=excluded.value"
).run(key, String(value));
// A pr_records row written straight to the table (a record some earlier write left).
function seedPr(db, number, head_ref, state, { repo = REPO, body = null, merged_at = null } = {}) {
  db.prepare(`INSERT INTO pr_records (repo, number, head_ref, state, body, merged_at, fields_at, last_source, created_at, refreshed_at)
    VALUES (?, ?, ?, ?, ?, ?, '{}', 'fleet', '2026-10-01T00:00:00Z', '2026-10-01T00:00:00Z')`)
    .run(repo, number, head_ref, state, body, merged_at);
}
// The worker clock, pinned (D60): the train window is read against it.
const NOW = '2026-11-02T12:00:00Z';
const pin = (tt) => tt.mock.timers.enable({ apis: ['Date'], now: Date.parse(NOW) });
const P = 'cromford';

const SKIP = (await openDb()) === null && 'node:sqlite unavailable in this runtime';

test('R1 a PR closed unmerged moves its done/NULL-phase ticket to abandoned', { skip: SKIP }, async () => {
  const { db, DB } = await fresh();
  seedRow(db, 'cromford', 'BH-8533');
  const r = await putPr(DB, 8601, { head_ref: 'ticket/bh-8533-r2', state: 'closed' });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.row.state, 'closed');
  assert.equal(rowOf(db, 'cromford', 'BH-8533').phase, 'abandoned');
  const ev = eventsOf(db, 'cromford', 'BH-8533');
  assert.equal(ev.length, 1);
  assert.equal(ev[0].actor, 'pr-records');
  assert.equal(ev[0].pr, 8601);
});

test('K1 the new edges and owners', { skip: SKIP }, async () => {
  const M = await import('../src/lib/lifecycle.js');
  for (const a of ['pr-records', 'resolver', 'reconcile']) assert.deepEqual(M.lifecycleCheck('', 'abandoned', a), { ok: true }, `''->abandoned by ${a}`);
  assert.equal(M.lifecycleCheck('', 'abandoned', 'pool').error, 'wrong_owner');
  for (const a of ['pool', 'resolver']) assert.deepEqual(M.lifecycleCheck('pr_open', 'building', a), { ok: true }, `pr_open->building by ${a}`);
  assert.deepEqual(M.lifecycleCheck('ejected', 'building', 'resolver'), { ok: true });
  for (const a of ['pool', 'lifecycle', 'conductor', 'pr-records']) {
    const r = M.lifecycleCheck('ejected', 'building', a);
    assert.equal(r.error, 'wrong_owner', `ejected->building by ${a}`);
    assert.deepEqual(r.owners, ['resolver']);
  }
  assert.deepEqual(M.lifecycleCheck('abandoned', 'pr_open', 'pr-records'), { ok: true });
  const lc = M.lifecycleCheck('abandoned', 'pr_open', 'lifecycle');
  assert.equal(lc.error, 'wrong_owner');
  assert.deepEqual(lc.owners, ['pr-records']);
  assert.deepEqual(M.lifecycleCheck('', 'triaged', 'reconcile'), { ok: true });
  assert.deepEqual(M.lifecycleCheck('', 'closed', 'reconcile'), { ok: true });
  assert.deepEqual(M.lifecycleOwners('abandoned', 'planned'), ['lifecycle']);
  assert.equal(M.lifecycleCheck('abandoned', 'planned', 'pr-records').error, 'wrong_owner');
  assert.ok(M.LIFECYCLE_ACTORS.has('reconcile'));
});

test('K2 merged/closed need a merged PR record of this ticket or a train', { skip: SKIP }, async () => {
  const { db, DB } = await fresh();
  const cases = [
    // [pr number, head_ref, state, pr sent, accepted?]
    [9101, 'ticket/bh-8732', 'merged', 9101, true],
    [9102, 'ticket/bh-8732-r4', 'merged', 9102, true],
    [9103, 'batch/2026-11-02-a', 'merged', 9103, true],
    [9104, 'ticket/bh-8732', 'closed', 9104, false],
    [9105, 'ticket/bh-87320', 'merged', 9105, false],
    // the merge conductor's grammar (mc_ticket_of_branch): the last path
    // segment starts with the key, then '-' or the end
    [9107, 'fix/bh-8732-gh-identity', 'merged', 9107, true],
    [9108, 'ticket/bh-8732-mac', 'merged', 9108, true],
    [9109, 'hotfix/bh-8732', 'merged', 9109, true],
    [9110, 'fix/bh-87321-x', 'merged', 9110, false],
    [9111, 'ticket/bh-8732.1', 'merged', 9111, false],
    [null, null, null, 9106, false],
    [null, null, null, undefined, false],
  ];
  let i = 0;
  for (const [n, head, state, pr, ok] of cases) {
    const project = `k2-${++i}`;
    seedRow(db, project, 'BH-8732', 'in_queue');
    if (n !== null) seedPr(db, n, head, state, { repo: `example-org/k2-${i}` });
    const before = rowOf(db, project, 'BH-8732');
    const n0 = eventCount(db);
    const body = { project, ticket_key: 'BH-8732', to_phase: 'merged', actor: 'conductor', reason: 'landed' };
    if (pr !== undefined) body.pr = pr;
    const r = await move(DB, body);
    if (ok) {
      assert.equal(r.status, 200, `case ${i}: ${JSON.stringify(r.body)}`);
      assert.equal(rowOf(db, project, 'BH-8732').phase, 'merged');
      assert.equal(eventCount(db), n0 + 1);
    } else {
      assert.equal(r.status, 409, `case ${i}: ${JSON.stringify(r.body)}`);
      assert.equal(r.body.error, 'no_merged_pr', `case ${i}`);
      assert.equal(r.body.current, 'in_queue');
      assert.equal(r.body.pr, pr ?? null);
      assert.equal(eventCount(db), n0, `case ${i}: no event`);
      assert.deepEqual(rowOf(db, project, 'BH-8732'), before, `case ${i}: phase unchanged`);
    }
  }
  // closed by the board: the same rule
  seedRow(db, 'k2-c', 'BH-77', 'pr_open');
  const no = await move(DB, { project: 'k2-c', ticket_key: 'BH-77', to_phase: 'closed', actor: 'board', reason: 'done', pr: 9201 });
  assert.equal(no.body.error, 'no_merged_pr');
  seedPr(db, 9201, 'ticket/bh-77-r2', 'merged', { repo: 'example-org/k2-c' });
  const yes = await move(DB, { project: 'k2-c', ticket_key: 'BH-77', to_phase: 'closed', actor: 'board', reason: 'done', pr: 9201 });
  assert.equal(yes.status, 200, JSON.stringify(yes.body));
  // a non-terminal move needs no PR
  seedRow(db, 'k2-c', 'BH-78', 'building');
  assert.equal((await move(DB, { project: 'k2-c', ticket_key: 'BH-78', to_phase: 'pr_open', actor: 'pool', reason: 'r' })).status, 200);
});

test('K3 check order and the warm statement count', { skip: SKIP }, async () => {
  const { db, DB: inner } = await fresh();
  const seen = [];
  const DB = { prepare(sql) { seen.push(sql); return inner.prepare(sql); }, batch: (s) => inner.batch(s) };
  seedRow(db, 'k3', 'BH-1', 'triaged');
  const ill = await move(DB, { project: 'k3', ticket_key: 'BH-1', to_phase: 'merged', actor: 'conductor', reason: 'r' });
  assert.equal(ill.status, 409);
  assert.equal(ill.body.error, 'illegal_transition');
  const own = await move(DB, { project: 'k3', ticket_key: 'BH-1', to_phase: 'closed', actor: 'pool', reason: 'r' });
  assert.equal(own.body.error, 'wrong_owner');
  const nf = await move(DB, { project: 'k3', ticket_key: 'BH-404', to_phase: 'merged', actor: 'conductor', reason: 'r', pr: 1 });
  assert.equal(nf.status, 404);
  assert.equal(nf.body.error, 'no_row');
  seedRow(db, 'k3', 'BH-2', 'in_queue');
  seedPr(db, 9301, 'ticket/bh-2', 'merged', { repo: 'example-org/k3' });
  seen.length = 0;
  const ok = await move(DB, { project: 'k3', ticket_key: 'BH-2', to_phase: 'merged', actor: 'conductor', reason: 'r', pr: 9301 });
  assert.equal(ok.status, 200, JSON.stringify(ok.body));
  assert.equal(seen.length, 3, seen.join(' | '));
});

test('H1 the PUT answer, reason and phase columns of an abandon', { skip: SKIP }, async (tt) => {
  pin(tt);
  const { db, DB } = await fresh();
  seedRow(db, P, 'BH-8533');
  const r = await putPr(DB, 8601, { head_ref: 'ticket/bh-8533-r2', state: 'closed' });
  assert.equal(r.status, 200);
  assert.equal(r.body.lifecycle.action, 'abandoned');
  assert.equal(r.body.lifecycle.ticket_key, 'BH-8533');
  assert.deepEqual(r.body.applied.sort(), ['head_ref', 'state']);
  const row = rowOf(db, P, 'BH-8533');
  assert.deepEqual({ ...row }, { phase: 'abandoned', phase_actor: 'pr-records' });
  const [ev] = eventsOf(db, P, 'BH-8533');
  assert.equal(ev.reason, 'PR #8601 closed unmerged (fleet)');
  assert.equal(ev.from_phase, null);
  assert.equal(ev.at, NOW);
  assert.equal(r.body.lifecycle.event_id, ev.id);
  // a PUT that does not write state answers as before: no lifecycle key
  const other = await putPr(DB, 8601, { title: 'x' });
  assert.equal(other.status, 200);
  assert.equal(Object.hasOwn(other.body, 'lifecycle'), false);
});

// The close decision table (plan.md Failure modes). Each case: a fresh db,
// its own seed, one close PUT, then the action, the why and the event delta.
const H2 = [
  ['1 done/NULL, no sibling', (db) => seedRow(db, P, 'BH-8533'), 8601, 'ticket/bh-8533-r2', 'abandoned', null, 1],
  ['2 phase pr_open', (db) => seedRow(db, P, 'BH-7876', 'pr_open'), 8602, 'ticket/bh-7876', 'abandoned', null, 1],
  ['3 phase ejected', (db) => seedRow(db, P, 'BH-7941', 'ejected'), 8603, 'ticket/bh-7941', 'abandoned', null, 1],
  ['4 train member', (db) => { seedRow(db, P, 'BH-666'); seedPr(db, 896, 'batch/2026-11-02-x', 'merged', { merged_at: '2026-11-02T11:59:00Z', body: 'Train body\n\nHarness-Job: train:batch/2026-11-02-x\nHarness-Ticket: none\nHarness-Train: batch/2026-11-02-x #890 #893\n' }); },
    893, 'ticket/bh-666-r2', 'skipped', 'train_member', 0],
  ['5 train near miss #8930', (db) => { seedRow(db, P, 'BH-667'); seedPr(db, 897, 'batch/2026-11-02-y', 'merged', { merged_at: '2026-11-02T11:59:00Z', body: 'Harness-Train: batch/2026-11-02-y #8930' }); },
    893, 'ticket/bh-667', 'abandoned', null, 1],
  ['6 open sibling (re-plan)', (db) => { seedRow(db, P, 'BH-8217'); seedPr(db, 8700, 'ticket/bh-8217-r3', 'open'); }, 8604, 'ticket/bh-8217-r2', 'skipped', 'sibling_open', 0],
  ['7 merged sibling', (db) => { seedRow(db, P, 'BH-8417'); seedPr(db, 8701, 'ticket/bh-8417', 'merged'); }, 8605, 'ticket/bh-8417-r2', 'skipped', 'sibling_merged', 0],
  ['8 prefix near-miss sibling', (db) => { seedRow(db, P, 'BH-8732'); seedPr(db, 8702, 'ticket/bh-87320', 'open'); }, 8606, 'ticket/bh-8732', 'abandoned', null, 1],
  ['9 phase building', (db) => seedRow(db, P, 'BH-9', 'building'), 8607, 'ticket/bh-9', 'skipped', 'phase_building', 0],
  ['10 phase in_queue', (db) => seedRow(db, P, 'BH-10', 'in_queue'), 8608, 'ticket/bh-10', 'skipped', 'phase_in_queue', 0],
  ['11 phase merged', (db) => seedRow(db, P, 'BH-11', 'merged'), 8609, 'ticket/bh-11', 'skipped', 'phase_merged', 0],
  ['12a batch head', (db) => seedRow(db, P, 'BH-12'), 8610, 'batch/2026-11-02-z', 'skipped', 'not_ticket_branch', 0],
  ['12b hotfix head', (db) => seedRow(db, P, 'BH-12'), 8611, 'hotfix/x', 'skipped', 'not_ticket_branch', 0],
  ['12c -local head', (db) => seedRow(db, P, 'BH-1510'), 8612, 'ticket/bh-1510-local', 'skipped', 'not_ticket_branch', 0],
  ['12d NULL head', (db) => seedRow(db, P, 'BH-12'), 8613, undefined, 'skipped', 'not_ticket_branch', 0],
  ['15 key in 2 projects', (db) => { seedRow(db, P, 'BH-15'); seedRow(db, 'project-6-os', 'BH-15'); }, 8614, 'ticket/bh-15', 'skipped', 'ambiguous_key', 0],
  ['16 no row', () => {}, 8615, 'ticket/bh-16', 'skipped', 'no_row', 0],
  ['17a enabled 0', (db) => { seedRow(db, P, 'BH-17'); setting(db, 'lifecycle.pr_close.enabled', '0'); }, 8616, 'ticket/bh-17', 'skipped', 'disabled', 0],
  ['17b enabled yes', (db) => { seedRow(db, P, 'BH-17'); setting(db, 'lifecycle.pr_close.enabled', 'yes'); }, 8617, 'ticket/bh-17', 'skipped', 'disabled', 0],
  ['17c enabled missing', (db) => { seedRow(db, P, 'BH-17'); db.prepare("DELETE FROM settings WHERE key = 'lifecycle.pr_close.enabled'").run(); }, 8618, 'ticket/bh-17', 'abandoned', null, 1],
  ['decimal child key', (db) => seedRow(db, P, 'BH-8250.2'), 8619, 'ticket/bh-8250.2-r3', 'abandoned', null, 1],
  ['train outside the window', (db) => { seedRow(db, P, 'BH-668'); seedPr(db, 898, 'batch/2026-10-30-x', 'merged', { merged_at: '2026-10-31T11:00:00Z', body: 'Harness-Train: batch/2026-10-30-x #899' }); },
    899, 'ticket/bh-668', 'abandoned', null, 1],
];

test('H2 the close decision table', { skip: SKIP }, async (tt) => {
  pin(tt);
  for (const [name, seed, n, head, action, why, delta] of H2) {
    const { db, DB } = await fresh();
    seed(db);
    const n0 = eventCount(db);
    const fields = head === undefined ? { state: 'closed' } : { head_ref: head, state: 'closed' };
    const r = await putPr(DB, n, fields);
    assert.equal(r.status, 200, `${name}: ${JSON.stringify(r.body)}`);
    assert.equal(r.body.lifecycle.action, action, `${name}: ${JSON.stringify(r.body.lifecycle)}`);
    if (why) assert.equal(r.body.lifecycle.why, why, name);
    assert.equal(eventCount(db) - n0, delta, `${name}: event delta`);
  }
  // 13: state merged runs no close
  {
    const { db, DB } = await fresh();
    seedRow(db, P, 'BH-13', 'pr_open');
    const r = await putPr(DB, 8620, { head_ref: 'ticket/bh-13', state: 'merged' });
    assert.equal(r.body.lifecycle.action, 'skipped');
    assert.equal(r.body.lifecycle.why, 'state');
    assert.equal(rowOf(db, P, 'BH-13').phase, 'pr_open');
    assert.equal(eventCount(db), 0);
  }
  // 14: a stale closed replay is not applied, so no hook
  {
    const { db, DB } = await fresh();
    seedRow(db, P, 'BH-14', 'pr_open');
    await putPr(DB, 8621, { head_ref: 'ticket/bh-14', state: 'open' }, { at: '2026-11-02T11:00:00Z' });
    const r = await putPr(DB, 8621, { state: 'closed' }, { at: '2026-11-02T10:00:00Z' });
    assert.deepEqual(r.body.stale, ['state']);
    assert.equal(r.body.lifecycle.why, 'not_applied');
    assert.equal(rowOf(db, P, 'BH-14').phase, 'pr_open');
    assert.equal(eventCount(db), 0);
  }
  // 18: a second close delivery after the abandon: the state did not change
  {
    const { db, DB } = await fresh();
    seedRow(db, P, 'BH-18');
    const a = await putPr(DB, 8622, { head_ref: 'ticket/bh-18', state: 'closed' }, { at: '2026-11-02T11:00:00Z' });
    assert.equal(a.body.lifecycle.action, 'abandoned');
    const b = await putPr(DB, 8622, { state: 'closed' }, { at: '2026-11-02T11:30:00Z' });
    assert.deepEqual(b.body.applied, ['state']);
    assert.equal(b.body.lifecycle.why, 'unchanged');
    assert.equal(eventsOf(db, P, 'BH-18').length, 1);
  }
});

test('H2 pure helpers: the key grammar and the train line', () => {
  assert.equal(ticketKeyOf('ticket/bh-8533-r2'), 'BH-8533');
  assert.equal(ticketKeyOf('ticket/bh-8250.2'), 'BH-8250.2');
  assert.equal(ticketKeyOf('ticket/TK-12-r10'), 'TK-12');
  for (const h of ['batch/x', 'hotfix/x', 'ticket/bh-1510-local', null, '', 'ticket/bh-1-r', 'xticket/bh-1']) assert.equal(ticketKeyOf(h), null, String(h));
  assert.equal(trainNames('Harness-Train: batch/x #890 #893\r\n', 893), true);
  assert.equal(trainNames('Harness-Train: batch/x #8930', 893), false);
  assert.equal(trainNames('Harness-Train: none', 893), false);
  assert.equal(trainNames('see #893', 893), false);
});

test('K2 pure helper: mergedHeadNames uses the conductor key grammar', () => {
  for (const h of ['ticket/bh-1', 'ticket/bh-1-r3', 'ticket/bh-1-mac', 'fix/bh-1-gh-identity', 'hotfix/bh-1', 'batch/2026-11-02-a',
    'ticket/bh-10\nfix/bh-1-x']) assert.equal(mergedHeadNames(h, 'BH-1'), true, h);
  for (const h of ['ticket/bh-10', 'ticket/bh-1.2', 'fix/xbh-1', 'design/foo', '', null, undefined]) assert.equal(mergedHeadNames(h, 'BH-1'), false, String(h));
  assert.equal(mergedHeadNames('ticket/bh-8250.2-r3', 'BH-8250.2'), true);
});

test('H3 the reopen undo: ours -> pr_open; not_ours writes nothing', { skip: SKIP }, async (tt) => {
  pin(tt);
  // ours
  {
    const { db, DB } = await fresh();
    seedRow(db, P, 'BH-31', 'pr_open');
    await putPr(DB, 8631, { head_ref: 'ticket/bh-31', state: 'closed' }, { at: '2026-11-02T11:00:00Z' });
    assert.equal(rowOf(db, P, 'BH-31').phase, 'abandoned');
    const r = await putPr(DB, 8631, { state: 'open' }, { at: '2026-11-02T11:00:05Z' });
    assert.equal(r.body.lifecycle.action, 'reopened', JSON.stringify(r.body.lifecycle));
    assert.deepEqual({ ...rowOf(db, P, 'BH-31') }, { phase: 'pr_open', phase_actor: 'pr-records' });
    const ev = eventsOf(db, P, 'BH-31');
    assert.equal(ev.length, 2);
    assert.deepEqual([ev[1].from_phase, ev[1].to_phase, ev[1].actor, ev[1].pr], ['abandoned', 'pr_open', 'pr-records', 8631]);
    assert.equal(ev[1].reason, 'PR #8631 reopened');
    // a second open write: the state did not change, so nothing
    const again = await putPr(DB, 8631, { state: 'open' }, { at: '2026-11-02T11:00:09Z' });
    assert.equal(again.body.lifecycle.why, 'unchanged');
    assert.equal(eventsOf(db, P, 'BH-31').length, 2);
  }
  // not ours: the newest event is the resolver's
  {
    const { db, DB } = await fresh();
    seedRow(db, P, 'BH-32', 'pr_open');
    seedPr(db, 8632, 'ticket/bh-32', 'closed');
    assert.equal((await move(DB, { project: P, ticket_key: 'BH-32', to_phase: 'abandoned', actor: 'resolver', reason: 'ladder', pr: 8632 })).status, 200);
    const r = await putPr(DB, 8632, { state: 'open' });
    assert.equal(r.body.lifecycle.why, 'not_ours');
    assert.equal(rowOf(db, P, 'BH-32').phase, 'abandoned');
    assert.equal(eventsOf(db, P, 'BH-32').length, 1);
  }
  // not ours: our abandon was for another PR of the ticket
  {
    const { db, DB } = await fresh();
    seedRow(db, P, 'BH-33', 'pr_open');
    await putPr(DB, 8633, { head_ref: 'ticket/bh-33', state: 'closed' }, { at: '2026-11-02T11:00:00Z' });
    const r = await putPr(DB, 8634, { head_ref: 'ticket/bh-33-r2', state: 'open' }, { at: '2026-11-02T11:00:05Z' });
    assert.equal(r.body.lifecycle.why, 'not_ours');
    assert.equal(rowOf(db, P, 'BH-33').phase, 'abandoned');
    assert.equal(eventsOf(db, P, 'BH-33').length, 1);
  }
  // not ours: the phase moved on to planned
  {
    const { db, DB } = await fresh();
    seedRow(db, P, 'BH-34', 'pr_open');
    await putPr(DB, 8635, { head_ref: 'ticket/bh-34', state: 'closed' }, { at: '2026-11-02T11:00:00Z' });
    assert.equal((await move(DB, { project: P, ticket_key: 'BH-34', to_phase: 'planned', actor: 'lifecycle', reason: 'tackler' })).status, 200);
    const r = await putPr(DB, 8635, { state: 'open' }, { at: '2026-11-02T11:00:05Z' });
    assert.equal(r.body.lifecycle.why, 'not_ours');
    assert.equal(rowOf(db, P, 'BH-34').phase, 'planned');
    assert.equal(eventsOf(db, P, 'BH-34').length, 2);
  }
});

// The resolver's rebuild-fresh (br_phase_rebuilding, then br_close_pr) from
// pr_open and from ejected: the move to building lands first, so the close
// that follows skips with phase_building and the ticket is not abandoned.
test('H5 rebuild-fresh: building before the close keeps the ticket out of abandoned', { skip: SKIP }, async (tt) => {
  pin(tt);
  for (const [key, from, n] of [['BH-51', 'pr_open', 8651], ['BH-52', 'ejected', 8652]]) {
    const { db, DB } = await fresh();
    seedRow(db, P, key, from);
    const m = await move(DB, { project: P, ticket_key: key, to_phase: 'building', actor: 'resolver', reason: 'rebuild-fresh: closing the PR for a fresh build', pr: n });
    assert.equal(m.status, 200, `${from}: ${JSON.stringify(m.body)}`);
    const r = await putPr(DB, n, { head_ref: `ticket/${key.toLowerCase()}`, state: 'closed' });
    assert.equal(r.status, 200);
    assert.equal(r.body.lifecycle.action, 'skipped', `${from}: ${JSON.stringify(r.body.lifecycle)}`);
    assert.equal(r.body.lifecycle.why, 'phase_building', from);
    assert.deepEqual({ ...rowOf(db, P, key) }, { phase: 'building', phase_actor: 'resolver' });
    assert.equal(eventsOf(db, P, key).length, 1, `${from}: only the resolver's event`);
  }
});

test('H4 the hook never throws: a failing lifecycle read leaves the PUT 200', { skip: SKIP }, async (tt) => {
  pin(tt);
  const { db, DB: inner } = await fresh();
  seedRow(db, P, 'BH-41', 'pr_open');
  // Only the hook's read batch fails: since BH-9657 ensureTable also batches
  // its CREATE statements, and that batch must still reach the database.
  let pending = [];
  const DB = {
    prepare: (sql) => { pending.push(sql); return inner.prepare(sql); },
    batch: async (stmts) => {
      const sqls = pending; pending = [];
      if (sqls.includes(ROWS_SQL)) throw new Error('D1_ERROR: overloaded (fixture)');
      return inner.batch(stmts);
    },
  };
  const warn = tt.mock.method(console, 'warn', () => {});
  const r = await putPr(DB, 8641, { head_ref: 'ticket/bh-41', state: 'closed' });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.row.state, 'closed');
  assert.deepEqual(r.body.lifecycle, { action: 'skipped', why: 'error' });
  assert.equal(warn.mock.callCount(), 1);
  assert.equal(db.prepare('SELECT state FROM pr_records WHERE number = 8641').get().state, 'closed');
  assert.equal(rowOf(db, P, 'BH-41').phase, 'pr_open');
  assert.equal(eventCount(db), 0);
});

const ghPr = (n, o = {}) => ({
  action: 'closed', number: n, repository: { full_name: 'example-org/cromford', default_branch: 'main' },
  pull_request: {
    number: n, state: 'closed', merged: false, merged_at: null, draft: false, updated_at: '2026-11-02T11:58:00Z',
    head: { ref: 'ticket/bh-7941', sha: 'a'.repeat(40) }, base: { ref: 'main', sha: 'b'.repeat(40) },
    labels: [{ name: 'ai-build' }], ...o,
  },
});

test('W1 the webhook writer abandons on a closed unmerged PR', { skip: SKIP }, async (tt) => {
  pin(tt);
  const { db, DB } = await fresh();
  seedRow(db, P, 'BH-7941');
  const r = await recordPrRecord({ DB }, NOW, 'pull_request', ghPr(8651));
  assert.equal(r.written, 1);
  assert.equal(r.lifecycle.length, 1);
  assert.equal(r.lifecycle[0].action, 'abandoned', JSON.stringify(r.lifecycle));
  const [ev] = eventsOf(db, P, 'BH-7941');
  assert.deepEqual([ev.actor, ev.pr, ev.reason], ['pr-records', 8651, 'PR #8651 closed unmerged (webhook)']);
  assert.equal(rowOf(db, P, 'BH-7941').phase, 'abandoned');
});

test('W2 a merged delivery writes merged and abandons nothing', { skip: SKIP }, async (tt) => {
  pin(tt);
  const { db, DB } = await fresh();
  seedRow(db, P, 'BH-7941', 'pr_open');
  const r = await recordPrRecord({ DB }, NOW, 'pull_request', ghPr(8652, { merged: true, merged_at: '2026-11-02T11:58:00Z' }));
  assert.equal(r.written, 1);
  assert.equal(db.prepare('SELECT state FROM pr_records WHERE number = 8652').get().state, 'merged');
  assert.equal(r.lifecycle[0].action, 'skipped');
  assert.equal(rowOf(db, P, 'BH-7941').phase, 'pr_open');
  assert.equal(eventCount(db), 0);
  // a delivery that writes no state carries no lifecycle key
  const c = await recordPrRecord({ DB }, NOW, 'check_run', {
    action: 'completed', repository: { full_name: 'example-org/cromford' },
    check_run: { name: 'ci', status: 'completed', conclusion: 'success', head_sha: 'a'.repeat(40), completed_at: NOW, pull_requests: [{ number: 8652 }] },
  });
  assert.equal(Object.hasOwn(c, 'lifecycle'), false);
});

test('W3 a newer write of an unchanged closed state abandons nothing', { skip: SKIP }, async (tt) => {
  pin(tt);
  const { db, DB } = await fresh();
  // BH-666 landed in train #900 days ago (outside train_window_min); member
  // #893 is closed unmerged. The ticket predates the lifecycle: phase NULL.
  seedRow(db, P, 'BH-666');
  seedPr(db, 900, 'batch/2026-10-28-x', 'merged', { merged_at: '2026-10-28T10:00:00Z', body: 'Harness-Train: main #893 #894' });
  // The close itself was written when the train had just merged (a train
  // member then); the record is what that write left.
  seedPr(db, 893, 'ticket/bh-666', 'closed');
  // an issue_comment on the closed PR re-applies `closed` with a newer at
  const w = await recordPrRecord({ DB }, NOW, 'issue_comment', {
    action: 'created', repository: { full_name: 'example-org/cromford' },
    issue: { number: 893, state: 'closed', updated_at: '2026-11-02T11:00:00Z', labels: [], pull_request: { merged_at: null } },
  });
  assert.equal(w.written, 1, JSON.stringify(w));
  assert.deepEqual(w.lifecycle, [{ action: 'skipped', why: 'unchanged' }]);
  // a read-through refresh PUTs the same state with a fresh at
  const r = await putPr(DB, 893, { state: 'closed' }, { at: '2026-11-02T11:30:00Z' });
  assert.deepEqual(r.body.applied, ['state']);
  assert.deepEqual(r.body.lifecycle, { action: 'skipped', why: 'unchanged' });
  assert.equal(rowOf(db, P, 'BH-666').phase, null);
  assert.equal(eventCount(db), 0);
});

test('X1 EXPLAIN QUERY PLAN at 10 000 build_queue / 20 000 pr_records rows', { skip: SKIP }, async () => {
  const { db } = await fresh();
  db.exec(`WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 10000)
    INSERT INTO build_queue (project, ticket_key, status, enqueued_at, updated_at, phase, phase_at)
    SELECT 'p' || (i % 7), 'BH-' || i, 'done', '2026-10-01T00:00:00Z', '2026-10-01T00:00:00Z',
           CASE i % 3 WHEN 0 THEN 'pr_open' WHEN 1 THEN 'abandoned' ELSE NULL END, '2026-10-01T00:00:00Z' FROM n`);
  db.exec(`WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 20000)
    INSERT INTO pr_records (repo, number, head_ref, state, merged_at, fields_at, last_source, created_at, refreshed_at)
    SELECT 'example-org/r' || (i % 5), i, CASE WHEN i % 50 = 0 THEN 'batch/t' || i ELSE 'ticket/bh-' || (i % 10000) || '-r' || (i % 4) END,
           CASE i % 3 WHEN 0 THEN 'merged' WHEN 1 THEN 'closed' ELSE 'open' END, '2026-10-01T00:00:00Z',
           '{}', 'fleet', '2026-10-01T00:00:00Z', '2026-10-01T00:00:00Z' FROM n`);
  const plan = (sql, ...b) => db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all(...b).map((r) => r.detail).join(' | ');
  const kl = 'ticket/bh-77';
  // The merged check reads the PRs with one number: a seek on the number
  // index (or, with statistics, a skip-scan of the (repo, number) unique
  // index). A table scan is not.
  const MERGED_IDX = /idx_pr_records_number|ux_pr_records_repo_number/;
  const run = (when) => {
    const checks = [
      ['rows by key', plan(ROWS_SQL, 'BH-77'), /idx_build_queue_ticket_key/],
      // the existing (repo, head_ref) index (core.d/bh-8973), no index of this ticket's own
      ['siblings', plan(SIBLING_SQL, REPO, kl, `${kl}-r`, `${kl}-s`, 1), /idx_pr_records_repo_head\b/],
      ['trains', plan(TRAIN_SQL, REPO, '2026-10-01T00:00:00Z', 50), /idx_pr_records_repo_head\b/],
      ['merged check', plan(READ_MERGED_SQL, 'p1', 'BH-77', 77), MERGED_IDX],
    ];
    for (const [name, p, idx] of checks) {
      assert.match(p, idx, `${when} ${name} uses ${idx}: ${p}`);
      assert.doesNotMatch(p, /SCAN (build_queue|pr_records)\b/, `${when} ${name}: no table scan: ${p}`);
    }
    assert.match(checks[3][1], /SEARCH build_queue USING INDEX/, `${when} merged check reads the row by its key: ${checks[3][1]}`);
  };
  assert.equal(db.prepare("SELECT count(*) AS n FROM sqlite_master WHERE name = 'idx_pr_records_head_ref_repo'").get().n, 0,
    'no new (head_ref, repo) index: idx_pr_records_repo_head serves the sibling and train reads');
  run('before ANALYZE');
  db.exec('ANALYZE');
  run('after ANALYZE');
});

test('T1 wrong tenant: a close for a key with no row writes 0 rows anywhere', { skip: SKIP }, async (tt) => {
  pin(tt);
  const { db, DB } = await fresh();
  seedRow(db, 'other-proj', 'BH-2', 'pr_open');
  const r = await putPr(DB, 8661, { head_ref: 'ticket/bh-1', state: 'closed' });
  assert.equal(r.body.lifecycle.why, 'no_row');
  assert.equal(eventCount(db), 0);
  assert.equal(rowOf(db, 'other-proj', 'BH-2').phase, 'pr_open');
  assert.equal(db.prepare("SELECT count(*) AS n FROM build_queue WHERE ticket_key = 'BH-1'").get().n, 0);
});
