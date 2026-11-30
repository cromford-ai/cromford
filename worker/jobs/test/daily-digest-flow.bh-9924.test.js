// BH-9958 (BH-9924.11): the daily digest's flow line, through the REAL
// worker.fetch over the composed jobs schema (the node:sqlite D1 shim).
//
//   G1  2 done ready_not_queued + 1 done pr_conflict + 1 would for project-3 ->
//       `flow: project-3 unblocked 3 (ready_not_queued 2, pr_conflict 1)`
//   G2  failed, escalated, refused, claimed and would rows are not counted; a
//       done row outside the day is not counted; two projects give two lines
//   G3  0 rows -> `flow: no tickets unblocked`
//   G6  a done row whose detail starts `marker-found` (another round or an
//       older flow-agent comment existed) is not counted; other done details are
//   G4  flow_actions dropped: flow.ok false; the other sections stay ok; empty
//       is computed as before (from SECTION_KEYS only)
//   G5  dd_render on the G1 answer prints the G1 line; ok:false prints
//       `Flow agent: unreadable (<error>)`; a body with no flow key prints none
//   GX  FLOW_SQL uses idx_flow_actions_created at 50,000 rows
import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { mkdtempSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { isEmptyDigest, SECTION_KEYS } from '../src/lib/daily-digest/shape.js';

const SECRET = 'test-secret';
const ANCHOR = Date.now();  // determinism: ok the single anchor; the route's own clock is compared against it
const YESTERDAY = new Date(ANCHOR - 86400e3).toISOString().slice(0, 10);
const DAY0 = Date.parse(`${YESTERDAY}T00:00:00Z`);
const RENDER = fileURLToPath(new URL('../../../bin/lib/daily-digest-render.sh', import.meta.url));
const iso = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, 'Z');
const digest = (DB) => worker.fetch(
  new Request(`https://jobs.test/api/metrics/daily-digest?day=${YESTERDAY}`, { headers: { authorization: `Bearer ${SECRET}` } }),
  { DB, HARNESS_SECRET: SECRET },
).then(async (res) => ({ status: res.status, body: await res.json().catch(() => null) }));
let seq = 0;
const addAction = (db, project, code, outcome, at) => db.prepare(
  `INSERT INTO flow_actions (decision_key, project, ticket_key, code, action, episode, outcome, created_at, updated_at)
   VALUES (?,?,?,?,?,?,?,?,?)`,
).run((++seq).toString(16).padStart(64, '0'), project, `T-${seq}`, code, code, 'ep', outcome, at, at);
const inDay = (h) => iso(DAY0 + h * 3600e3);

test('BH-9958 daily digest flow line', async (t) => {
  const probe = await openDb();
  if (probe === null) { t.skip('node:sqlite unavailable in this runtime'); return; }

  await t.test('G1 done rows by project and code, through the route', async () => {
    const { DB, db } = await openDb();
    addAction(db, 'project-3', 'ready_not_queued', 'done', inDay(1));
    addAction(db, 'project-3', 'pr_conflict', 'done', inDay(2));
    addAction(db, 'project-3', 'ready_not_queued', 'done', inDay(3));
    addAction(db, 'project-3', 'pr_conflict', 'would', inDay(4));
    const r = await digest(DB);
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.equal(r.body.flow.ok, true, JSON.stringify(r.body.flow));
    assert.deepEqual(r.body.flow.lines, ['flow: project-3 unblocked 3 (ready_not_queued 2, pr_conflict 1)']);
    assert.deepEqual(r.body.flow.rows, [
      { project: 'project-3', cause_code: 'ready_not_queued', n: 2 }, { project: 'project-3', cause_code: 'pr_conflict', n: 1 },
    ]);
    assert.ok(![...SECTION_KEYS.core, ...SECTION_KEYS.state].includes('flow'), 'SECTION_KEYS is not changed');
  });

  await t.test('G2 only done rows inside the day count', async () => {
    const { DB, db } = await openDb();
    for (const o of ['would', 'failed', 'escalated', 'refused', 'claimed']) addAction(db, 'project-3', 'pr_conflict', o, inDay(5));
    addAction(db, 'project-3', 'pr_conflict', 'done', iso(DAY0));              // the day's first second: in
    addAction(db, 'project-3', 'pr_conflict', 'done', iso(DAY0 - 1000));       // the day before: out
    addAction(db, 'project-3', 'pr_conflict', 'done', iso(DAY0 + 86400e3));    // the next day: out
    addAction(db, 'cromford', 'unknown', 'done', inDay(6));
    addAction(db, 'cromford', 'held', 'done', inDay(7));
    const r = await digest(DB);
    assert.equal(r.status, 200);
    assert.deepEqual(r.body.flow.lines, [
      'flow: cromford unblocked 2 (held 1, unknown 1)',
      'flow: project-3 unblocked 1 (pr_conflict 1)',
    ]);
  });

  await t.test('G6 a done marker-found row is not an unblock', async () => {
    const { DB, db } = await openDb();
    const withDetail = (code, detail, at) => db.prepare(
      `INSERT INTO flow_actions (decision_key, project, ticket_key, code, action, episode, outcome, detail, created_at, updated_at)
       VALUES (?,?,?,?,?,?,?,?,?,?)`,
    ).run((++seq).toString(16).padStart(64, '0'), 'project-3', `T-${seq}`, code, code, 'ep', 'done', detail, at, at);
    withDetail('pr_conflict', 'marker-found abc123', inDay(1));
    withDetail('pr_conflict', 'marker-found duplicate', inDay(2));
    withDetail('pr_red_same_test_as_main', 'marker-found', inDay(3));
    withDetail('pr_conflict', 'queued 42', inDay(4));
    withDetail('pr_red_same_test_as_main', 'commented', inDay(5));
    const r = await digest(DB);
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.deepEqual(r.body.flow.lines, ['flow: project-3 unblocked 2 (pr_conflict 1, pr_red_same_test_as_main 1)']);
  });

  await t.test('G3 no done row: `flow: no tickets unblocked`', async () => {
    const { DB, db } = await openDb();
    addAction(db, 'project-3', 'pr_conflict', 'would', inDay(5));
    const r = await digest(DB);
    assert.equal(r.status, 200);
    assert.deepEqual(r.body.flow, { ok: true, rows: [], lines: ['flow: no tickets unblocked'] });
  });

  await t.test('G4 a failed flow read is ok:false for flow only; empty is as before', async () => {
    const { DB, db } = await openDb();
    db.exec('DROP TABLE flow_actions');
    const r = await digest(DB);
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.equal(r.body.flow.ok, false);
    assert.match(r.body.flow.error, /flow_actions/);
    assert.equal(r.body.throughput.ok, true);
    for (const k of SECTION_KEYS.core) assert.equal(r.body[k].ok, true, k);
    const { flow, ...rest } = r.body;
    assert.ok(flow);
    assert.equal(r.body.empty, isEmptyDigest(rest));
  });

  await t.test('G5 dd_render prints the flow line', async (tt) => {
    const has = (c) => spawnSync('bash', ['-c', `command -v ${c}`]).status === 0;
    if (!has('jq')) { tt.skip('jq missing: dd_render cannot run here'); return; }
    const { DB, db } = await openDb();
    addAction(db, 'project-3', 'ready_not_queued', 'done', inDay(1));
    addAction(db, 'project-3', 'pr_conflict', 'done', inDay(2));
    addAction(db, 'project-3', 'ready_not_queued', 'done', inDay(3));
    addAction(db, 'project-3', 'pr_conflict', 'would', inDay(4));
    const r = await digest(DB);
    const dir = mkdtempSync(join(tmpdir(), 'dd-flow-'));
    try {
      const render = (body) => {
        const f = join(dir, 'd.json');
        writeFileSync(f, JSON.stringify(body));
        return execFileSync('bash', ['-c', '. "$1" || exit 9; shift; dd_render "$@"', '_', RENDER, f, 'https://console.test/', '-', '0', '5', '-'], { encoding: 'utf8' });
      };
      const out = render(r.body);
      assert.match(out, /^flow: project-3 unblocked 3 \(ready_not_queued 2, pr_conflict 1\)$/m, out);
      const failed = render({ ...r.body, flow: { ok: false, error: 'flow_actions unavailable' } });
      assert.match(failed, /^Flow agent: unreadable \(flow_actions unavailable\)$/m, failed);
      const { flow, ...noFlow } = r.body;
      assert.ok(flow);
      const none = render(noFlow);
      assert.doesNotMatch(none, /^flow:|^Flow agent:/m, none);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  await t.test('GX FLOW_SQL uses idx_flow_actions_created at 50,000 rows', async () => {
    const { db } = await openDb();
    db.exec('BEGIN');
    const ins = db.prepare(`INSERT INTO flow_actions (decision_key, project, ticket_key, code, action, episode, outcome, created_at, updated_at)
      VALUES (?,?,?,?,?,?,?,?,?)`);
    const outcomes = ['done', 'failed', 'would', 'refused', 'claimed', 'escalated'];
    for (let i = 0; i < 50000; i++) {
      const at = iso(Date.UTC(2026, 10, 24) - (50000 - i) * 600e3);
      ins.run(i.toString(16).padStart(64, '0'), `proj-${i % 10}`, `BH-${i % 2000}`, 'ready_not_queued', 'ready_not_queued', 'ep', outcomes[i % 6], at, at);
    }
    db.exec('COMMIT');
    db.exec('ANALYZE');
    const { FLOW_SQL } = await import('../src/lib/daily-digest/flow-section.js');
    const lines = db.prepare(`EXPLAIN QUERY PLAN ${FLOW_SQL}`).all('2026-11-23T00:00:00Z', '2026-11-24T00:00:00Z').map((x) => x.detail);
    console.log(`EXPLAIN FLOW_SQL: ${lines.join(' | ')}`);
    assert.deepEqual(lines.filter((l) => /^SCAN flow_/.test(l)), [], lines.join(' | '));
    assert.ok(lines.some((l) => /SEARCH flow_actions USING INDEX idx_flow_actions_created \(created_at>\? AND created_at<\?\)/.test(l)), lines.join(' | '));
  });
});
