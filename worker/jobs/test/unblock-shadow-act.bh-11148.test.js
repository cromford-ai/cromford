// BH-11148: an act claim takes a key whose row is a shadow `would`, one time.
// Driven through the REAL worker.fetch over the REAL composed schema (the
// node:sqlite D1 shim), the same way as test/unblock-decisions.bh-7722.test.js.
//
//   S0  the table has no shadow column before; one claim adds both (ensureColumns)
//   S1  shadow claim, record would, act claim -> 200 from_shadow with the same
//       id and shadow_would_at = the would's acted_at; a second act claim 409
//   S2  two concurrent act claims on a shadow would -> exactly one 200
//   S3  every other old row holds the key: the 8 outcomes in shadow mode,
//       done/failed in act mode, and an act-mode would -> 409, row unchanged
//   S4  a shadow claim on a shadow would -> 409, row unchanged
//   S5  after the act claim and its record, GET /api/unblock/decisions still
//       shows the shadow would and its time (shadow_would_at, shadow_prior)
//   S6  metrics: the key counts once, under its act outcome; would 0
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';

const SECRET = 'test-secret-bh-11148';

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
let seq = 0;
const uniq = (p) => `${p}-${process.pid}-${++seq}`;
const claimBody = (over = {}) => ({
  decision_key: 'k', project: 'project-6-os', repo: 'example-org/project-6', subject_kind: 'pr',
  subject: 'example-org/project-6#1', head: 'a'.repeat(40), stall_class: 'behind', rule_id: 'U15-BEHIND',
  rule_cites: ['G1'], evidence: { pr: 1, stall_at: '2026-11-30T09:00:00Z' }, decision: 'act',
  action: 'update_branch', action_args: { pr: 1 }, mode: 'shadow', ...over,
});
const claim = (DB, over) => call(DB, '/api/unblock/decisions/claim', { method: 'POST', body: claimBody(over) });
const record = (DB, body) => call(DB, '/api/unblock/decisions/record', { method: 'POST', body });
const rowOf = (db, key) => db.prepare('SELECT * FROM unblock_decisions WHERE decision_key = ?').get(key);
const cols = (db) => db.prepare('PRAGMA table_info(unblock_decisions)').all().map((r) => r.name);

// A seeded row in any (mode, outcome), written straight to the table.
const seedRow = (db, key, mode, outcome, over = {}) => {
  db.prepare(`INSERT INTO unblock_decisions (decision_key, agent, project, repo, subject_kind, subject, head, stall_class,
     rule_id, rule_cites, evidence, decision, action, mode, outcome, outcome_detail, created_at, acted_at)
     VALUES (?, 'tackler', 'project-6-os', 'example-org/project-6', 'pr', ?, NULL, 'behind', 'U15-BEHIND', 'G1',
     '{"pr":1}', 'act', 'update_branch', ?, ?, ?, '2026-11-26T10:00:00Z', ?)`).run(
    key, over.subject ?? `example-org/project-6#${key}`, mode, outcome, over.detail ?? 'seeded', over.acted_at ?? '2026-11-26T10:05:00Z');
  return rowOf(db, key);
};

test('BH-11148 shadow would -> act claim', async (t) => {
  const probe = await openDb();
  if (probe === null) { t.skip('node:sqlite unavailable in this runtime'); return; }

  await t.test('S0 one claim adds shadow_would_at and shadow_prior to a table made without them', async () => {
    const { db, DB } = await openDb();
    assert.ok(!cols(db).includes('shadow_would_at'), 'the composed table starts without the column');
    const r = await claim(DB, { decision_key: uniq('s0') });
    assert.equal(r.status, 200, JSON.stringify(r.body));
    const c = cols(db);
    assert.ok(c.includes('shadow_would_at'), c.join(' '));
    assert.ok(c.includes('shadow_prior'), c.join(' '));
  });

  await t.test('S1 shadow would, then act claim: 200 from_shadow once, then 409', async () => {
    const { db, DB } = await openDb();
    const key = uniq('s1');
    const c1 = await claim(DB, { decision_key: key, mode: 'shadow' });
    assert.equal(c1.status, 200, JSON.stringify(c1.body));
    assert.equal(c1.body.claimed, true);
    assert.equal(c1.body.from_shadow, undefined, 'a plain insert has no from_shadow');
    const rw = await record(DB, { decision_key: key, outcome: 'would', outcome_detail: 'WOULD_UPDATE_BRANCH' });
    assert.equal(rw.status, 200, JSON.stringify(rw.body));
    const shadow = rowOf(db, key);
    assert.equal(shadow.outcome, 'would');
    assert.ok(shadow.acted_at, 'the would has acted_at');
    const c2 = await claim(DB, { decision_key: key, mode: 'act', evidence: { pr: 1, fresh: true } });
    assert.equal(c2.status, 200, JSON.stringify(c2.body));
    assert.equal(c2.body.claimed, true);
    assert.equal(c2.body.id, c1.body.id);
    assert.equal(c2.body.from_shadow, true);
    assert.equal(c2.body.shadow_would_at, shadow.acted_at);
    const row = rowOf(db, key);
    assert.equal(row.id, c1.body.id, 'the id does not change');
    assert.equal(row.mode, 'act');
    assert.equal(row.outcome, 'claimed');
    assert.equal(row.outcome_detail, null);
    assert.equal(row.acted_at, null);
    assert.equal(row.resolved_at, null);
    // TEST-CHANGE (BH-11341): field asserts in place of a whole-object deep-equal (payload-pin lint).
    const ev = JSON.parse(row.evidence);
    assert.equal(ev.pr, 1, 'the act claim carries its own evidence: pr');
    assert.equal(ev.fresh, true, 'the act claim carries its own evidence: fresh');
    assert.equal(row.shadow_would_at, shadow.acted_at);
    const prior = JSON.parse(row.shadow_prior);
    assert.equal(prior.mode, 'shadow');
    assert.equal(prior.outcome, 'would');
    assert.equal(prior.created_at, shadow.created_at);
    assert.equal(prior.acted_at, shadow.acted_at);
    assert.equal(prior.outcome_detail, 'WOULD_UPDATE_BRANCH');
    assert.deepEqual(prior.evidence, JSON.parse(shadow.evidence), 'the shadow evidence is kept');
    const c3 = await claim(DB, { decision_key: key, mode: 'act' });
    assert.equal(c3.status, 409, JSON.stringify(c3.body));
    assert.equal(c3.body.outcome, 'claimed');
    assert.equal(c3.body.id, c1.body.id);
  });

  await t.test('S2 two concurrent act claims on a shadow would: exactly one 200', async () => {
    const { db, DB } = await openDb();
    await claim(DB, { decision_key: uniq('s2-warm') }); // ensureColumns ran
    const key = uniq('s2');
    seedRow(db, key, 'shadow', 'would');
    const rs = await Promise.all([claim(DB, { decision_key: key, mode: 'act' }), claim(DB, { decision_key: key, mode: 'act' })]);
    const st = rs.map((r) => r.status).sort();
    assert.deepEqual(st, [200, 409], JSON.stringify(rs.map((r) => r.body)));
    assert.equal(rs.find((r) => r.status === 200).body.from_shadow, true);
    assert.equal(rs.find((r) => r.status === 409).body.outcome, 'claimed');
  });

  await t.test('S3 every other outcome, and an act-mode would, holds the key', async () => {
    const { db, DB } = await openDb();
    await claim(DB, { decision_key: uniq('s3-warm') });
    const cases = [
      ...['done', 'failed', 'refused', 'no-route', 'escalated', 'answered', 'expired', 'claimed'].map((o) => ['shadow', o]),
      ['act', 'done'], ['act', 'failed'], ['act', 'would'],
    ];
    for (const [mode, outcome] of cases) {
      const key = uniq(`s3-${mode}-${outcome}`);
      const before = seedRow(db, key, mode, outcome);
      const r = await claim(DB, { decision_key: key, mode: 'act' });
      assert.equal(r.status, 409, `${mode}/${outcome}: ${JSON.stringify(r.body)}`);
      assert.equal(r.body.outcome, outcome, `${mode}/${outcome}`);
      assert.deepEqual(rowOf(db, key), before, `${mode}/${outcome}: the row is unchanged`);
    }
  });

  await t.test('S4 a shadow claim on a shadow would stays a 409', async () => {
    const { db, DB } = await openDb();
    await claim(DB, { decision_key: uniq('s4-warm') });
    const key = uniq('s4');
    const before = seedRow(db, key, 'shadow', 'would');
    const r = await claim(DB, { decision_key: key, mode: 'shadow' });
    assert.equal(r.status, 409, JSON.stringify(r.body));
    assert.equal(r.body.outcome, 'would');
    assert.deepEqual(rowOf(db, key), before);
  });

  await t.test('S5 after the act record, GET /api/unblock/decisions shows the shadow would and its time', async () => {
    const { db, DB } = await openDb();
    const key = uniq('s5');
    const subject = `example-org/project-6#${key}`;
    await claim(DB, { decision_key: key, subject, mode: 'shadow' });
    await record(DB, { decision_key: key, outcome: 'would' });
    const shadow = rowOf(db, key);
    const c = await claim(DB, { decision_key: key, subject, mode: 'act' });
    assert.equal(c.status, 200, JSON.stringify(c.body));
    const rd = await record(DB, { decision_key: key, outcome: 'done', outcome_detail: 'updated' });
    assert.equal(rd.status, 200, JSON.stringify(rd.body));
    const g = await call(DB, `/api/unblock/decisions?subject=${encodeURIComponent(subject)}`);
    assert.equal(g.status, 200, JSON.stringify(g.body));
    assert.equal(g.body.decisions.length, 1);
    const d = g.body.decisions[0];
    assert.equal(d.outcome, 'done');
    assert.equal(d.mode, 'act');
    assert.equal(d.shadow_would_at, shadow.acted_at);
    assert.equal(d.shadow_prior.mode, 'shadow');
    assert.equal(d.shadow_prior.outcome, 'would');
    assert.equal(d.shadow_prior.created_at, shadow.created_at);
    // A row no act claim took has the columns, NULL.
    const plain = uniq('s5-plain');
    await claim(DB, { decision_key: plain, subject: `example-org/project-6#${plain}` });
    const g2 = await call(DB, `/api/unblock/decisions?subject=${encodeURIComponent(`example-org/project-6#${plain}`)}`);
    assert.equal(g2.body.decisions[0].shadow_would_at, null);
    assert.equal(g2.body.decisions[0].shadow_prior, null);
  });

  await t.test('S6 metrics count the key once, under its act outcome', async (tt) => {
    // The clock is pinned (D60): the claim and record routes stamp with it.
    // Shadow records its would on 2026-11-29, the act claim comes on 11-30.
    tt.mock.timers.enable({ apis: ['Date'], now: Date.parse('2026-11-29T10:00:00Z') });
    const project = 'p-bh11148-metrics';
    const total = (m, k) => m.daily.reduce((n, x) => n + x[k], 0);
    const day = (m, d) => m.daily.find((x) => x.day === d);
    const metrics = async (DB) => {
      const m = await call(DB, `/api/unblock/metrics?project=${project}&days=7&to=2026-12-01`);
      assert.equal(m.status, 200, JSON.stringify(m.body));
      return m.body;
    };
    const run = async (actOutcome) => {
      const { DB } = await openDb();
      const key = uniq(`s6-${actOutcome}`);
      // The shadow claim and its would differ in time: shadow_would_at is the
      // would (acted_at), not the claim (created_at).
      tt.mock.timers.setTime(Date.parse('2026-11-29T09:00:00Z'));
      await claim(DB, { decision_key: key, project, mode: 'shadow' });
      tt.mock.timers.setTime(Date.parse('2026-11-29T10:00:00Z'));
      await record(DB, { decision_key: key, outcome: 'would' });
      const m0 = await metrics(DB);
      assert.equal(total(m0, 'would'), 1, 'before the act claim: one would');
      assert.equal(day(m0, '2026-11-29').would, 1);
      tt.mock.timers.setTime(Date.parse('2026-11-30T10:00:00Z'));
      const c = await claim(DB, { decision_key: key, project, mode: 'act' });
      assert.equal(c.status, 200, JSON.stringify(c.body));
      assert.equal(c.body.shadow_would_at, '2026-11-29T10:00:00Z');
      await record(DB, { decision_key: key, outcome: actOutcome });
      return metrics(DB);
    };
    const m = await run('done');
    assert.equal(total(m, 'decisions'), 1, 'one decision, under done');
    assert.equal(day(m, '2026-11-30').decisions, 1, 'dated by the act claim');
    assert.equal(total(m, 'would'), 0, 'no more a would');
    const f = await run('failed');
    assert.equal(total(f, 'would'), 0);
    assert.equal(total(f, 'decisions'), 0, 'a failed act is not a decision');
    assert.equal(total(f, 'escalations'), 0);
  });
});
