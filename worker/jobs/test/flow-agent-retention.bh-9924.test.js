// BH-9958 (BH-9924.12): the flow agent's retention rules, through the REAL
// worker.fetch over the composed jobs schema (the node:sqlite D1 shim).
//
//   Z0  the two rules and the ARCHIVE_TABLES row; the pending no-retention
//       fragment is gone
//   Z1  a dry run (the seed) counts 1 flow_actions + 1 flow_waiting row and
//       changes nothing; one retention_runs row per rule
//   Z2  archive bound, dry run off: the 200-day flow_actions row is in the
//       archive and gone from hot; the 8-day flow_waiting row is gone; the
//       1-day row of each stays; a 200-day `claimed` row stays; one
//       retention_runs row per rule
//   Z3  EXPLAIN of each ids query at 50,000 / 5,000 rows: idx_flow_actions_created
//       and idx_flow_waiting_seen, no SCAN of a flow_ table
//   Z4  archive unbound: flow_actions moves nothing; flow_waiting still deletes
import test from 'node:test';
import assert from 'node:assert/strict';
import { readdirSync } from 'node:fs';
import worker from '../src/index.js';
import { openDb, d1 } from './lib/d1-sqlite.bh-1030.js';
import { RULES } from '#retention-rules';
import { ARCHIVE_TABLES } from '../src/lib/archive.js';

const SECRET = 'test-secret-fixture';
const SCHEMA_D = new URL('../schema.d/', import.meta.url);
const call = (env, path, body) => worker.fetch(new Request(`https://jobs.test${path}`, {
  method: 'POST',
  headers: { authorization: `Bearer ${SECRET}`, 'content-type': 'application/json' },
  body: JSON.stringify(body || {}),
}), { ...env, HARNESS_SECRET: SECRET }).then(async (res) => ({ status: res.status, body: await res.json().catch(() => null) }));
const setting = (db, key, value) => db.prepare(
  "INSERT INTO settings (key,value,note,actor,updated_at) VALUES (?,?,'t','test','2026-11-28T00:00:00Z') ON CONFLICT(key) DO UPDATE SET value=excluded.value",
).run(key, String(value));
const ruleOf = (b, name) => (b.rules || []).find((x) => x.rule === name);
const iso = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, 'Z');

test('BH-9958 flow-agent retention', async (t) => {
  const probe = await openDb();
  if (probe === null) { t.skip('node:sqlite unavailable in this runtime'); return; }

  await t.test('Z0 the rules, the archive spec, the pending fragment is gone', () => {
    const a = RULES.find((r) => r.rule === 'flow_actions.age');
    const w = RULES.find((r) => r.rule === 'flow_waiting.age');
    assert.ok(a && w, 'both rules are in the composed rule list');
    assert.equal(a.table, 'flow_actions');
    assert.equal(a.key, 'retention.flow_actions.days');
    assert.equal(a.def, 180);
    assert.equal(a.archive, 'flow_actions');
    assert.equal(w.table, 'flow_waiting');
    assert.equal(w.key, 'retention.flow_waiting.days');
    assert.equal(w.def, 7);
    assert.equal(w.archive, undefined, 'a snapshot is not archived');
    assert.deepEqual(ARCHIVE_TABLES.flow_actions, { key: ['id'], time: 'created_at' });
    assert.equal(readdirSync(SCHEMA_D).some((n) => /bh-9956-flow-retention-pending/.test(n)), false);
  });

  await t.test('Z1 Z2 Z4 dry run, archive bound, archive unbound', async (tt) => {
    const NOW = Date.parse('2026-11-28T12:00:00Z');
    tt.mock.timers.enable({ apis: ['Date'], now: NOW });
    const ago = (d) => iso(NOW - d * 86400e3);
    const { DatabaseSync } = await import('node:sqlite');
    const seed = (db) => {
      const a = db.prepare(`INSERT INTO flow_actions (decision_key, project, ticket_key, code, action, episode, outcome, created_at, updated_at)
        VALUES (?, 'project-3', ?, 'pr_conflict', 'pr_conflict', 'ep', ?, ?, ?)`);
      a.run('a'.repeat(64), 'OLD-1', 'done', ago(200), ago(200));
      a.run('b'.repeat(64), 'NEW-1', 'done', ago(1), ago(1));
      a.run('c'.repeat(64), 'OLD-CLAIMED', 'claimed', ago(200), ago(200));
      const w = db.prepare(`INSERT INTO flow_waiting (project, ticket_key, cause_code, since, episode, evidence, seen_at)
        VALUES ('project-3', ?, 'unknown', ?, 'ep', NULL, ?)`);
      w.run('W-OLD', ago(9), ago(8));
      w.run('W-NEW', ago(9), ago(1));
    };
    const actions = (db) => db.prepare('SELECT ticket_key FROM flow_actions ORDER BY ticket_key').all().map((r) => r.ticket_key);
    const waiting = (db) => db.prepare('SELECT ticket_key FROM flow_waiting ORDER BY ticket_key').all().map((r) => r.ticket_key);
    const runsOf = (db, rule) => db.prepare('SELECT dry_run, counted, removed FROM retention_runs WHERE rule=?').all(rule).map((r) => ({ ...r }));

    // Z1 the dry run (the seed): counts 1 + 1, changes nothing
    {
      const { db, DB } = await openDb();
      seed(db);
      const r = await call({ DB, ARCHIVE: d1(new DatabaseSync(':memory:')) }, '/api/retention/run');
      assert.equal(r.status, 200, JSON.stringify(r.body));
      const ra = ruleOf(r.body, 'flow_actions.age'), rw = ruleOf(r.body, 'flow_waiting.age');
      assert.ok(ra && rw, JSON.stringify(r.body.rules?.map((x) => x.rule)));
      assert.equal(ra.counted, 1, JSON.stringify(ra));
      assert.equal(rw.counted, 1, JSON.stringify(rw));
      assert.equal(ra.removed, 0);
      assert.equal(rw.removed, 0);
      assert.deepEqual(actions(db), ['NEW-1', 'OLD-1', 'OLD-CLAIMED']);
      assert.deepEqual(waiting(db), ['W-NEW', 'W-OLD']);
      assert.deepEqual(runsOf(db, 'flow_actions.age'), [{ dry_run: 1, counted: 1, removed: 0 }]);
      assert.equal(runsOf(db, 'flow_waiting.age').length, 1);
    }
    // Z2 archive bound: the old done row is copied, then deleted; claimed stays
    {
      const { db, DB } = await openDb();
      seed(db);
      setting(db, 'retention.dry_run', '0');
      const adb = new DatabaseSync(':memory:');
      const r = await call({ DB, ARCHIVE: d1(adb) }, '/api/retention/run');
      assert.equal(r.status, 200, JSON.stringify(r.body));
      const ra = ruleOf(r.body, 'flow_actions.age'), rw = ruleOf(r.body, 'flow_waiting.age');
      assert.equal(ra.error, null, JSON.stringify(ra));
      assert.equal(ra.removed, 1, JSON.stringify(ra));
      assert.equal(rw.removed, 1, JSON.stringify(rw));
      assert.deepEqual(actions(db), ['NEW-1', 'OLD-CLAIMED']);
      assert.deepEqual(adb.prepare('SELECT ticket_key, outcome FROM flow_actions').all().map((x) => ({ ...x })), [{ ticket_key: 'OLD-1', outcome: 'done' }]);
      assert.deepEqual(waiting(db), ['W-NEW']);
      assert.deepEqual(runsOf(db, 'flow_actions.age'), [{ dry_run: 0, counted: 1, removed: 1 }]);
      assert.equal(runsOf(db, 'flow_waiting.age').length, 1);
    }
    // Z4 archive unbound: flow_actions unchanged; the snapshot rule still deletes
    {
      const { db, DB } = await openDb();
      seed(db);
      setting(db, 'retention.dry_run', '0');
      const r = await call({ DB }, '/api/retention/run');
      assert.equal(r.status, 200, JSON.stringify(r.body));
      assert.equal(ruleOf(r.body, 'flow_actions.age').removed, 0);
      assert.deepEqual(actions(db), ['NEW-1', 'OLD-1', 'OLD-CLAIMED'], 'an unbound archive moves and deletes nothing');
      assert.deepEqual(waiting(db), ['W-NEW']);
    }
    // the windows are the settings rows
    {
      const { db, DB } = await openDb();
      seed(db);
      setting(db, 'retention.flow_actions.days', '300');
      const r = await call({ DB, ARCHIVE: d1(new DatabaseSync(':memory:')) }, '/api/retention/run');
      assert.equal(ruleOf(r.body, 'flow_actions.age').counted, 0, JSON.stringify(ruleOf(r.body, 'flow_actions.age')));
    }
  });

  await t.test('Z3 both id reads use their index at 50,000 / 5,000 rows', async () => {
    const { db } = await openDb();
    db.exec('BEGIN');
    const outcomes = ['done', 'failed', 'would', 'refused', 'claimed', 'escalated'];
    const ins = db.prepare(`INSERT INTO flow_actions (decision_key, project, ticket_key, code, action, episode, outcome, created_at, updated_at)
      VALUES (?,?,?,?,?,?,?,?,?)`);
    for (let i = 0; i < 50000; i++) {
      const at = iso(Date.UTC(2026, 10, 24) - (50000 - i) * 600e3);
      ins.run(i.toString(16).padStart(64, '0'), `proj-${i % 10}`, `BH-${i % 2000}`, 'ready_not_queued', 'ready_not_queued', 'ep', outcomes[i % 6], at, at);
    }
    const w = db.prepare('INSERT INTO flow_waiting (project, ticket_key, cause_code, since, episode, evidence, seen_at) VALUES (?,?,?,?,?,?,?)');
    for (let i = 0; i < 5000; i++) {
      const at = iso(Date.UTC(2026, 10, 24) - i * 60e3);
      w.run(`proj-${i % 10}`, `BH-${i}`, 'unknown', at, 'ep', null, at);
    }
    db.exec('COMMIT');
    db.exec('ANALYZE');
    const plan = (sql, ...b) => db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all(...b).map((x) => x.detail);
    const a = RULES.find((r) => r.rule === 'flow_actions.age');
    const ww = RULES.find((r) => r.rule === 'flow_waiting.age');
    let l = plan(a.ids, '2026-06-01T00:00:00Z', 500);
    console.log(`EXPLAIN flow_actions.age ids: ${l.join(' | ')}`);
    assert.deepEqual(l.filter((x) => /^SCAN flow_/.test(x)), [], l.join(' | '));
    assert.ok(l.some((x) => /SEARCH flow_actions USING (COVERING )?INDEX idx_flow_actions_created \(created_at<\?\)/.test(x)), l.join(' | '));
    l = plan(ww.ids, '2026-11-20T00:00:00Z', 500);
    console.log(`EXPLAIN flow_waiting.age ids: ${l.join(' | ')}`);
    assert.deepEqual(l.filter((x) => /^SCAN flow_/.test(x)), [], l.join(' | '));
    assert.ok(l.some((x) => /SEARCH flow_waiting USING (COVERING )?INDEX idx_flow_waiting_seen \(seen_at<\?\)/.test(x)), l.join(' | '));
    for (const sql of [a.del, a.sel, ww.del]) {
      l = plan(sql, '[1,2]');
      assert.ok(!l.some((x) => /^SCAN flow_(actions|waiting)$/.test(x)), l.join(' | '));
    }
  });
});
