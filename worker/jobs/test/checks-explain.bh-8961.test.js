// BH-8961: each hot query of src/routes/checks.js and the checks retention
// rule uses an index at 50,000 checks rows over 13 projects, 5% of them
// queued (the iron law on indexes, BH-6730). The statements are the ones the
// route exports, with the binds the route sends.
//   X1 the dedup read and the upsert use ux_checks_key
//   X2 the claim uses ix_checks_claim, no temp b-tree
//   X3 the lost-run sweep uses ix_checks_lease
//   X4 GET, heartbeat, requeue and result read the primary key
//   X5 the retention ids read uses ix_checks_created
import test from 'node:test';
import assert from 'node:assert/strict';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { plan, fullScans } from './lib/d1-volume.bh-6727.js';

const SQL = await import('../src/routes/checks.js').catch(() => ({}));
const ROWS = 50000;
const T = '2026-10-17T10:00:00Z';

async function seeded(t) {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  const { db } = o;
  db.exec('BEGIN');
  const ins = db.prepare(`INSERT INTO checks (project, ref, cmd_sha, command, cpus, timeout_s, status, attempts, created_at,
                            started_at, finished_at, lease_until, box, claimed_by)
                          VALUES (?,?,?,?,4,1500,?,0,?,?,?,?,?,?)`);
  for (let i = 0; i < ROWS; i++) {
    // 5% queued, 1% running, the rest finished.
    const st = i % 20 === 0 ? 'queued' : i % 100 === 1 ? 'running' : ['ok', 'failed', 'timeout'][i % 3];
    const at = `2026-10-${String(1 + (i % 28)).padStart(2, '0')}T00:00:00Z`;
    const box = st === 'queued' ? null : `box-${i % 20}`;
    ins.run(`p${i % 13}`, `r${i}`, `sha${i}`, `cmd ${i}`, st, at, st === 'queued' ? null : at,
      ['ok', 'failed', 'timeout'].includes(st) ? at : null, st === 'running' ? at : null, box, box && `${box}.1`);
  }
  db.exec('COMMIT');
  db.exec('ANALYZE');
  return o;
}
const noScan = (name, lines) => assert.deepEqual(fullScans(lines, ['checks']), [], `${name}: ${lines.join(' | ')}`);

test('X1-X5 at 50,000 checks rows every hot statement uses its index, no SCAN of checks', async (t) => {
  const o = await seeded(t); if (!o) return;
  const { db } = o;
  for (const k of ['UPSERT_SQL', 'KEY_READ_SQL', 'CLAIM_SQL', 'SWEEP_REQUEUE_SQL', 'SWEEP_FAIL_SQL', 'GET_SQL',
    'HEARTBEAT_SQL', 'REQUEUE_SQL', 'RESULT_SQL']) {
    assert.equal(typeof SQL[k], 'string', `the route exports ${k}`);
  }
  // X1
  const readKey = plan(db, SQL.KEY_READ_SQL, 'p1', 'main', 'abc');
  noScan('read_key', readKey);
  assert.ok(readKey.some((x) => /ux_checks_key/.test(x)), readKey.join(' | '));
  noScan('upsert', plan(db, SQL.UPSERT_SQL, 'p1', 'main', 'abc', 'true', 4, 1500, 'a', T));
  // X2
  const claim = plan(db, SQL.CLAIM_SQL, 'box-1.1', 'box-1', T, 300, JSON.stringify(['p1', 'p2']));
  noScan('claim', claim);
  assert.ok(claim.some((x) => /ix_checks_claim/.test(x)), claim.join(' | '));
  assert.ok(!claim.some((x) => /TEMP B-TREE/.test(x)), claim.join(' | '));
  // X3
  for (const [name, sql] of [['sweep_requeue', SQL.SWEEP_REQUEUE_SQL], ['sweep_fail', SQL.SWEEP_FAIL_SQL]]) {
    const lines = plan(db, sql, T, 2);
    noScan(name, lines);
    assert.ok(lines.some((x) => /ix_checks_lease/.test(x)), `${name}: ${lines.join(' | ')}`);
  }
  // X4
  for (const [name, lines] of [
    ['get', plan(db, SQL.GET_SQL, 5)],
    ['heartbeat', plan(db, SQL.HEARTBEAT_SQL, T, 300, 5, 'box-1.1')],
    ['requeue', plan(db, SQL.REQUEUE_SQL, 'refused', 5, 'box-1.1')],
    ['result', plan(db, SQL.RESULT_SQL, 'ok', 0, 'abc', 'tail', 'check_log', '', T, 5, 'box-1.1')],
  ]) {
    noScan(name, lines);
    assert.ok(lines.some((x) => /INTEGER PRIMARY KEY|USING (INTEGER )?PRIMARY KEY/.test(x)), `${name}: ${lines.join(' | ')}`);
  }
  // X5
  const { RULES } = await import('../src/lib/retention-rules.node.js');
  const rule = RULES.find((r) => r.rule === 'checks.age');
  assert.ok(rule, 'retention rule checks.age exists');
  assert.equal(rule.table, 'checks'); assert.equal(rule.key, 'retention.checks.days');
  const ids = plan(db, rule.ids, T, 500);
  noScan('retention_ids', ids);
  assert.ok(ids.some((x) => /ix_checks_created/.test(x)), ids.join(' | '));
  noScan('retention_del', plan(db, rule.del, JSON.stringify([1, 2, 3])));
  // The rule deletes only finished rows past the window.
  const old = db.prepare("SELECT COUNT(*) AS n FROM checks WHERE status IN ('ok','failed','timeout') AND created_at < ?").get(T).n;
  const live = db.prepare("SELECT COUNT(*) AS n FROM checks WHERE status IN ('queued','running')").get().n;
  const got = db.prepare(rule.ids).all(T, ROWS).map((r) => r.id);
  assert.equal(got.length, old);
  db.prepare(rule.del).run(JSON.stringify(got));
  assert.equal(db.prepare("SELECT COUNT(*) AS n FROM checks WHERE status IN ('queued','running')").get().n, live);
});
