// BH-10694: the per=run_id read of GET /api/metrics/cost-breakdown at volume.
// 200,000 cost_rows over 30 days (prepared insert in one transaction, the
// d1-volume.bh-6727.js pattern), on the composed schema plus the indexes
// ensureColumns adds. The SQL under test is the SQL the REAL route sends: the
// test drives worker.fetch through a capturing D1 and EXPLAINs each statement
// with its own binds. Unfiltered, project= and stage= must each SEARCH an
// index, never SCAN cost_rows, and never run a correlated subquery.
// It also pins that the new idx_cost_rows_ts_run does not take the cost-hourly
// R and E reads off idx_cost_rows_ts (d1-read-shapes.bh-7164 pins the same).
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { ensureColumns } from '../src/lib/core.js';
import { costReads } from '../src/lib/cost-hourly.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { plan, fullScans, capturingD1 } from './lib/d1-volume.bh-6727.js';

const SECRET = 'test-secret-fixture-bh-10694-explain';
const ROWS = 200000;
const NOW_MS = Date.parse('2099-07-01T00:00:00Z');
const DAY = 86400e3;
const iso = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, 'Z');
const PROJECTS = ['alpha', 'bravo', 'charlie', 'delta', 'echo', 'foxtrot', 'golf', 'hotel', 'india', 'juliet', 'kilo', 'lima', 'mike'];
const STAGES = ['plan', 'execute', 'review', 'triage', 'fix'];

async function volumeDb() {
  const o = await openDb();
  assert.ok(o, 'node:sqlite is required');
  await ensureColumns({ DB: o.DB }, 'cost_rows');
  const ins = o.db.prepare(`INSERT INTO cost_rows (box, row_hash, line_no, ts, project, stage, runner, run_id,
    cost_usd, input_toks, output_toks, inserted_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)`);
  o.db.exec('BEGIN');
  for (let i = 0; i < ROWS; i++) {
    const ts = iso(NOW_MS - Math.floor(((ROWS - 1 - i) / ROWS) * 30 * DAY));
    const run = Math.floor(i / 20);
    ins.run(`box-${i % 9}`, `h${i}`, i, ts, PROJECTS[run % PROJECTS.length], STAGES[i % STAGES.length],
      'claude', i % 50 === 0 ? null : `run-${run}`, 0.01, 1000 + (i % 977), 50, ts);
  }
  o.db.exec('COMMIT');
  return o;
}

const vol = await volumeDb();

async function perRunSql(t, qs) {
  const log = [];
  t.mock.timers.enable({ apis: ['Date'], now: NOW_MS });
  try {
    const res = await worker.fetch(new Request(`https://jobs.test/api/metrics/cost-breakdown?per=run_id${qs}`, {
      headers: { authorization: `Bearer ${SECRET}` },
    }), { HARNESS_SECRET: SECRET, DB: capturingD1(vol.db, log) });
    const body = await res.json();
    assert.equal(res.status, 200, JSON.stringify(body));
    assert.equal(body.per, 'run_id');
  } finally {
    t.mock.timers.reset();
  }
  const reads = log.filter((r) => /FROM cost_rows\b/.test(r.sql) && /run_id/.test(r.sql));
  assert.equal(reads.length, 1, `one per-run read: ${log.map((r) => r.sql.slice(0, 50)).join(' || ')}`);
  return reads[0];
}

test('the fixture is at volume', () => {
  assert.equal(Number(vol.db.prepare('SELECT COUNT(*) AS n FROM cost_rows').get().n), ROWS);
});

for (const [name, qs] of [
  ['unfiltered 7 days', `&since=${iso(NOW_MS - 7 * DAY)}&until=${iso(NOW_MS)}`],
  ['project=', `&since=${iso(NOW_MS - 7 * DAY)}&until=${iso(NOW_MS)}&project=alpha`],
  ['stage=', `&since=${iso(NOW_MS - 7 * DAY)}&until=${iso(NOW_MS)}&stage=execute`],
]) {
  test(`per=run_id ${name}: SEARCH an index, no full scan of cost_rows, no correlated subquery`, async (t) => {
    const q = await perRunSql(t, qs);
    assert.match(q.sql, /GROUP BY 1, 2, 3 LIMIT \?$/);
    const lines = plan(vol.db, q.sql, ...q.binds);
    t.diagnostic(`${name}: ${lines.join(' | ')}`);
    assert.ok(lines.some((l) => /^SEARCH cost_rows USING (COVERING )?INDEX /.test(l)), lines.join(' | '));
    assert.deepEqual(fullScans(lines, ['cost_rows']), [], lines.join(' | '));
    assert.ok(!lines.some((l) => /CORRELATED/.test(l)), lines.join(' | '));
  });
}

test('the unfiltered per-run read is served by the covering idx_cost_rows_ts_run', async (t) => {
  const q = await perRunSql(t, `&since=${iso(NOW_MS - 7 * DAY)}&until=${iso(NOW_MS)}`);
  const lines = plan(vol.db, q.sql, ...q.binds);
  assert.ok(lines.some((l) => /SEARCH cost_rows USING COVERING INDEX idx_cost_rows_ts_run \(ts>\? AND ts<\?\)/.test(l)), lines.join(' | '));
});

test('cost-hourly R and E still use idx_cost_rows_ts with the new index present', () => {
  const nowMs = NOW_MS - 1800e3;
  const { R, E } = costReads({
    shortCut: iso(nowMs - 3600e3), lookback: iso(nowMs - 7 * DAY),
    longCuts: [iso(nowMs - 1 * DAY - 1800e3), iso(nowMs - 7 * DAY - 1800e3)], nowMs,
  });
  assert.ok(R && E, 'R and E both exist for these cuts');
  for (const q of [R, E]) {
    const lines = plan(vol.db, q.sql, ...q.binds);
    assert.ok(lines.some((l) => /SEARCH cost_rows USING INDEX idx_cost_rows_ts \(ts>\?/.test(l)), lines.join(' | '));
    assert.ok(!lines.some((l) => /idx_cost_rows_ts_run/.test(l)), lines.join(' | '));
  }
});
