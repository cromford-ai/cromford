// BH-9541 (BH-9532.2): the loop check of bin/lib/mr-red-loop.sh reads
// GET /api/mr-red/actions?repo=&target=&lever=&limit=100. At 50,000 seeded
// rows over 20 repos and 2,000 targets, that one statement (listQuery, the
// SQL the route sends) must use ix_mr_red_actions_target
// (schema.d/202612282341-bh-9541-mr-red-fix-route.sql) and never a bare
// SCAN of mr_red_actions. The repo-only read keeps ix_mr_red_actions_repo, and
// the other reads of the fix levers (drain, re-offer, the history of one item,
// dispatched rows for the stale rule, codefix rows of every repo for the ticket
// lookup) each use the index named here.
import test from 'node:test';
import assert from 'node:assert/strict';
import { openDb } from './lib/d1-sqlite.bh-1030.js';

test('mr-red loop read: indexed at 50k rows', async () => {
  const { db } = await openDb();
  db.exec('BEGIN');
  const ins = db.prepare(`INSERT INTO mr_red_actions (action_key, fingerprint, repo, target, lever, approach, red_check,
      state, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`);
  const levers = ['observe', 'mechanical', 'codefix', 'culprit'];
  const states = ['observed', 'started', 'done', 'failed', 'dispatched'];
  for (let i = 0; i < 50000; i++) {
    const ts = new Date(Date.UTC(2026, 9, 1) + i * 60e3).toISOString().replace(/\.\d{3}Z$/, 'Z');
    ins.run(String(i).padStart(64, '0'), String(i % 9000).padStart(64, 'f'), `o/r${i % 20}`, `#${i % 2000}`,
      levers[Math.floor(i / 2000) % 4], 'mech:plan-bind', `check-${i % 7}`, states[i % 5], ts, ts);
  }
  db.exec('COMMIT');
  db.exec('ANALYZE');
  const { listQuery } = await import('../src/routes/mr-red.js');
  const plan = (q) => db.prepare(`EXPLAIN QUERY PLAN ${q.sql}`).all(...q.binds).map((x) => x.detail);
  const noScan = (lines) => lines.filter((l) => /^SCAN mr_red_actions\b/.test(l) && !/USING/.test(l));

  const loop = plan(listQuery({ repo: 'o/r7', target: '#7', lever: 'mechanical' }, null, 101));
  assert.ok(loop.some((l) => l.includes('ix_mr_red_actions_target')), `loop read: ${loop.join(' | ')}`);
  assert.deepEqual(noScan(loop), [], `loop read: ${loop.join(' | ')}`);
  assert.ok(!loop.some((l) => /TEMP B-TREE/.test(l)), `loop read sorts in memory: ${loop.join(' | ')}`);

  const repoOnly = plan(listQuery({ repo: 'o/r7' }, null, 51));
  assert.ok(repoOnly.some((l) => l.includes('ix_mr_red_actions_repo')), `repo read: ${repoOnly.join(' | ')}`);

  const fp = '7'.padStart(64, 'f');
  for (const [name, f, ix] of [
    ['drain', { repo: 'o/r7', state: 'dispatched' }, /ix_mr_red_actions_/],
    ['reoffer', { fingerprint: fp, target: '#7', state: 'dispatched' }, /ix_mr_red_actions_/],
    ['history', { fingerprint: fp, target: '#7' }, /ix_mr_red_actions_fp\b/],
    ['stale', { state: 'dispatched' }, /ix_mr_red_actions_state_ca\b/],
    ['ticket', { lever: 'codefix', state: 'done' }, /ix_mr_red_actions_(lever|state)_ca\b/]]) {
    const lines = plan(listQuery(f, null, 101));
    assert.ok(lines.some((l) => /^SEARCH .*USING (COVERING )?INDEX/.test(l) && ix.test(l)), `${name}: ${lines.join(' | ')}`);
    assert.deepEqual(noScan(lines), [], `${name}: ${lines.join(' | ')}`);
  }

  // The answer is bounded and right: 100 rows at most, all of the one target.
  const q = listQuery({ repo: 'o/r7', target: '#7', lever: 'mechanical' }, null, 101);
  const rows = db.prepare(q.sql).all(...q.binds);
  assert.ok(rows.length > 0 && rows.length <= 101);
  assert.ok(rows.every((r) => r.repo === 'o/r7' && r.target === '#7' && r.lever === 'mechanical'));
});
