// BH-10421: POST /api/lane-starts and GET /api/lane-starts/report, driven
// through the REAL worker.fetch on the composed jobs schema in node:sqlite.
//
//   L1  the exact body ls_record posts round-trips: 200 {ok:true}, one row
//       stamped with the worker clock, and the report reads it back
//   L2  a bad field is 400 {error:<field>} and writes nothing
//   L3  an event start stores missed NULL or 0, never 1
//   L4  the report math: starts, event, timer, event_share, missed counts only
//       timer rows with missed=1, a lane with no known missed reads null,
//       totals; a row of another day or another project is not counted
//   L5  the fleet report (no project) covers every project
//   L6  truncation at the settings row lane_starts.report_rows_max
//   L7  a bad day or project query is 400; no day is today on the worker clock
//   L8  the seeded settings rows exist with their values
//   L9  EXPLAIN QUERY PLAN on 20,000 rows: the project report, the fleet
//       report and the retention ids read use their covering index, no SCAN
//   L10 the retention rule lane_starts.age deletes rows older than the window
//       and keeps newer ones (the rule SQL, and POST /api/retention/run)
//   L11 a missing table is 503 schema not applied
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { RULES } from '#retention-rules';
import { PROJECT_REPORT_SQL, FLEET_REPORT_SQL } from '../src/routes/lane-starts.js';

const SECRET = 'test-secret-fixture';
// The exact body bin/lib/lane-starts.sh ls_record builds (tests/lane-starts.bh-10421-test.sh).
const LS_RECORD_BODY = '{"lane":"run-triage","project":"project-3","source":"timer","box":"orgo-box-fixture","missed":1}';
const DAY = '2026-11-20';
const at = (hh, mm = 0) => `${DAY}T${String(hh).padStart(2, '0')}:${String(mm).padStart(2, '0')}:00Z`;

async function fresh(t) {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  return o;
}
function req(DB, method, path, body) {
  const init = { method, headers: { authorization: `Bearer ${SECRET}`, 'content-type': 'application/json' } };
  if (body !== undefined) init.body = typeof body === 'string' ? body : JSON.stringify(body);
  return worker.fetch(new Request(`https://jobs.test${path}`, init), { DB, HARNESS_SECRET: SECRET })
    .then(async (res) => ({ status: res.status, body: await res.json().catch(() => null) }));
}
const post = (DB, body) => req(DB, 'POST', '/api/lane-starts', body);
const report = (DB, q) => req(DB, 'GET', `/api/lane-starts/report${q}`);
const count = (db) => db.prepare('SELECT COUNT(*) AS n FROM lane_starts').get().n;
function seed(db, { project = 'project-3', lane = 'run-triage', source = 'timer', missed = null, startedAt = at(10) }) {
  db.prepare('INSERT INTO lane_starts (project, lane, source, box, missed, started_at) VALUES (?,?,?,?,?,?)')
    .run(project, lane, source, 'box-fixture', missed, startedAt);
}
const laneOf = (body, project, lane) => body.lanes.find((l) => l.project === project && l.lane === lane);

test('L1 the ls_record body round-trips: one row, then the report reads it back', async (t) => {
  const o = await fresh(t); if (!o) return;
  const r = await post(o.DB, LS_RECORD_BODY);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.ok, true);
  const rows = o.db.prepare('SELECT project, lane, source, box, missed, started_at FROM lane_starts').all();
  assert.equal(rows.length, 1);
  const row = rows[0];
  assert.deepEqual([row.project, row.lane, row.source, row.box, row.missed], ['project-3', 'run-triage', 'timer', 'orgo-box-fixture', 1]);
  assert.match(row.started_at, /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/);
  const g = await report(o.DB, `?day=${row.started_at.slice(0, 10)}&project=project-3`);
  assert.equal(g.status, 200, JSON.stringify(g.body));
  const l = laneOf(g.body, 'project-3', 'run-triage');
  assert.ok(l, JSON.stringify(g.body));
  assert.deepEqual([l.starts, l.event, l.timer, l.event_share, l.missed], [1, 0, 1, 0, 1]);
  // missed absent and null both store NULL
  assert.equal((await post(o.DB, { lane: 'fly-dispatch', project: '-', source: 'timer' })).status, 200);
  assert.equal((await post(o.DB, { lane: 'fly-dispatch', project: '-', source: 'timer', missed: null })).status, 200);
  assert.equal(o.db.prepare("SELECT COUNT(*) AS n FROM lane_starts WHERE lane = 'fly-dispatch' AND missed IS NULL").get().n, 2);
});

test('L2 a bad field is 400 naming the field, and writes nothing', async (t) => {
  const o = await fresh(t); if (!o) return;
  const ok = { lane: 'run-triage', project: 'project-3', source: 'timer', box: 'box-1', missed: 0 };
  const cases = [
    [{ ...ok, lane: undefined }, 'lane'], [{ ...ok, lane: 'Run Triage' }, 'lane'], [{ ...ok, lane: 'x'.repeat(65) }, 'lane'],
    [{ ...ok, lane: '' }, 'lane'], [{ ...ok, lane: 7 }, 'lane'],
    [{ ...ok, project: undefined }, 'project'], [{ ...ok, project: 'project-3 os' }, 'project'], [{ ...ok, project: 'PROJECT-3' }, 'project'], [{ ...ok, project: '' }, 'project'],
    [{ ...ok, source: 'cron' }, 'source'], [{ ...ok, source: undefined }, 'source'], [{ ...ok, source: 'Timer' }, 'source'],
    [{ ...ok, box: 'a b' }, 'box'], [{ ...ok, box: 5 }, 'box'],
    [{ ...ok, missed: 2 }, 'missed'], [{ ...ok, missed: '1' }, 'missed'], [{ ...ok, missed: true }, 'missed'], [{ ...ok, missed: -1 }, 'missed'],
  ];
  for (const [body, field] of cases) {
    const r = await post(o.DB, body);
    assert.deepEqual([r.status, r.body && r.body.error], [400, field], JSON.stringify(body));
  }
  const nb = await post(o.DB, 'not json');
  assert.equal(nb.status, 400);
  assert.equal(count(o.db), 0, 'a refused body must write nothing');
  // the near misses that pass
  for (const body of [{ ...ok, project: '-' }, { ...ok, box: undefined }, { ...ok, box: null }, { ...ok, lane: 'a.b_c-9' }, { ...ok, missed: 1 }]) {
    assert.equal((await post(o.DB, body)).status, 200, JSON.stringify(body));
  }
  assert.equal(count(o.db), 5);
});

test('L3 an event start stores missed NULL or 0, never 1', async (t) => {
  const o = await fresh(t); if (!o) return;
  for (const missed of [1, 0, null, undefined]) {
    assert.equal((await post(o.DB, { lane: 'run-triage', project: 'project-3', source: 'event', missed })).status, 200);
  }
  const got = o.db.prepare("SELECT missed FROM lane_starts WHERE source = 'event' ORDER BY id").all().map((r) => r.missed);
  assert.deepEqual(got, [0, 0, null, null]);
});

test('L4 the report math: shares, missed sum, null missed, totals, day and project bounds', async (t) => {
  const o = await fresh(t); if (!o) return;
  // lane A: 3 event, 1 timer with missed 1 -> share 0.75, missed 1
  for (let i = 0; i < 3; i++) seed(o.db, { lane: 'lane-a', source: 'event', missed: 0, startedAt: at(1 + i) });
  seed(o.db, { lane: 'lane-a', source: 'timer', missed: 1, startedAt: at(5) });
  // lane B: 2 timer, missed unknown -> share 0, missed null
  seed(o.db, { lane: 'lane-b', source: 'timer', missed: null, startedAt: at(6) });
  seed(o.db, { lane: 'lane-b', source: 'timer', missed: null, startedAt: at(23, 59) });
  // lane C: 1 timer missed 0, 1 timer missed 1, 1 event (missed 0) -> missed 1
  seed(o.db, { lane: 'lane-c', source: 'timer', missed: 0, startedAt: at(7) });
  seed(o.db, { lane: 'lane-c', source: 'timer', missed: 1, startedAt: at(8) });
  seed(o.db, { lane: 'lane-c', source: 'event', missed: 0, startedAt: at(9) });
  // not counted: the day before, the next day, another project
  seed(o.db, { lane: 'lane-a', source: 'timer', missed: 1, startedAt: '2026-11-19T23:59:59Z' });
  seed(o.db, { lane: 'lane-a', source: 'timer', missed: 1, startedAt: '2026-11-21T00:00:00Z' });
  seed(o.db, { project: 'other', lane: 'lane-a', source: 'timer', missed: 1, startedAt: at(10) });
  const g = await report(o.DB, `?day=${DAY}&project=project-3`);
  assert.equal(g.status, 200, JSON.stringify(g.body));
  assert.equal(g.body.day, DAY);
  assert.equal(g.body.project, 'project-3');
  assert.equal(g.body.truncated, false);
  assert.match(g.body.as_of, /^\d{4}-\d{2}-\d{2}T/);
  assert.equal(g.body.lanes.length, 3);
  const a = laneOf(g.body, 'project-3', 'lane-a');
  assert.deepEqual([a.starts, a.event, a.timer, a.event_share, a.missed], [4, 3, 1, 0.75, 1]);
  const b = laneOf(g.body, 'project-3', 'lane-b');
  assert.deepEqual([b.starts, b.event, b.timer, b.event_share, b.missed], [2, 0, 2, 0, null]);
  const c = laneOf(g.body, 'project-3', 'lane-c');
  assert.deepEqual([c.starts, c.event, c.timer, c.missed], [3, 1, 2, 1]);
  assert.ok(Math.abs(c.event_share - 1 / 3) < 0.001, String(c.event_share));
  const tot = g.body.totals;
  assert.deepEqual([tot.starts, tot.event, tot.timer, tot.missed], [9, 4, 5, 2]);
  assert.ok(Math.abs(tot.event_share - 4 / 9) < 0.001, String(tot.event_share));
});

test('L5 the fleet report covers every project; an empty day has null shares', async (t) => {
  const o = await fresh(t); if (!o) return;
  seed(o.db, { project: 'project-3', lane: 'run-triage', source: 'event', missed: 0 });
  seed(o.db, { project: '-', lane: 'fly-dispatch', source: 'timer', missed: null });
  const g = await report(o.DB, `?day=${DAY}`);
  assert.equal(g.status, 200);
  assert.equal(g.body.project, null);
  assert.deepEqual(g.body.lanes.map((l) => `${l.project}/${l.lane}`).sort(), ['-/fly-dispatch', 'project-3/run-triage']);
  assert.equal(g.body.totals.event_share, 0.5);
  assert.equal(g.body.totals.missed, 0);
  const e = await report(o.DB, '?day=2026-11-01');
  assert.deepEqual([e.status, e.body.lanes.length, e.body.totals.starts, e.body.totals.event_share, e.body.totals.missed], [200, 0, 0, null, null]);
});

test('L6 the report stops at lane_starts.report_rows_max (project, lane) rows and says truncated', async (t) => {
  const o = await fresh(t); if (!o) return;
  for (let i = 0; i < 5; i++) {
    seed(o.db, { lane: `lane-${i}`, source: 'event', missed: 0 });
    seed(o.db, { lane: `lane-${i}`, source: 'timer', missed: 0 });
  }
  o.db.prepare("UPDATE settings SET value = '3' WHERE key = 'lane_starts.report_rows_max'").run();
  const g = await report(o.DB, `?day=${DAY}&project=project-3`);
  assert.equal(g.status, 200);
  assert.equal(g.body.truncated, true);
  assert.equal(g.body.lanes.length, 3);
  for (const l of g.body.lanes) assert.deepEqual([l.event, l.timer], [1, 1], `a kept lane keeps both sources: ${l.lane}`);
  const o2 = await fresh(t);
  for (let i = 0; i < 5; i++) seed(o2.db, { lane: `lane-${i}`, source: 'timer' });
  o2.db.prepare("UPDATE settings SET value = '5' WHERE key = 'lane_starts.report_rows_max'").run();
  const g2 = await report(o2.DB, `?day=${DAY}`);
  assert.deepEqual([g2.body.truncated, g2.body.lanes.length], [false, 5], 'exactly the cap is not truncated');
});

test('L7 a bad day or project is 400; no day is the worker clock\'s UTC day', async (t) => {
  const o = await fresh(t); if (!o) return;
  for (const q of ['?day=2026-13-01', '?day=2026-02-30', '?day=20261120', '?day=2026-11-20T00:00:00Z', '?day=']) {
    const r = await report(o.DB, q);
    assert.deepEqual([r.status, r.body.error], [400, 'day'], q);
  }
  for (const q of [`?day=${DAY}&project=project-3%20OS`, `?day=${DAY}&project=`]) {
    const r = await report(o.DB, q);
    assert.deepEqual([r.status, r.body.error], [400, 'project'], q);
  }
  const d = await report(o.DB, '');
  assert.equal(d.status, 200);
  assert.equal(d.body.day, d.body.as_of.slice(0, 10));
});

test('L8 the schema fragment seeds the three settings rows', async (t) => {
  const o = await fresh(t); if (!o) return;
  const rows = Object.fromEntries(o.db.prepare(
    "SELECT key, value, actor FROM settings WHERE key IN ('retention.lane_starts.days','lane_starts.report_rows_max','webhook.board.max_age_s')",
  ).all().map((r) => [r.key, [r.value, r.actor]]));
  assert.deepEqual(rows['retention.lane_starts.days'], ['14', 'seed']);
  assert.deepEqual(rows['lane_starts.report_rows_max'], ['2000', 'seed']);
  assert.deepEqual(rows['webhook.board.max_age_s'], ['300', 'seed']);
});

test('L9 EXPLAIN on 20,000 rows: both reports and the retention read use a covering index, no SCAN', async (t) => {
  const o = await fresh(t); if (!o) return;
  const db = o.db;
  db.exec('BEGIN');
  const ins = db.prepare('INSERT INTO lane_starts (project, lane, source, box, missed, started_at) VALUES (?,?,?,?,?,?)');
  for (let i = 0; i < 20000; i++) {
    const m = new Date(Date.parse('2026-11-01T00:00:00Z') + i * 60000).toISOString().replace(/\.\d{3}Z$/, 'Z');
    ins.run(`proj-${i % 11}`, `lane-${i % 36}`, i % 3 ? 'timer' : 'event', `box-${i % 11}`, i % 3 ? i % 2 : 0, m);
  }
  db.exec('COMMIT');
  const rule = RULES.find((r) => r.rule === 'lane_starts.age');
  assert.ok(rule, 'no lane_starts.age rule in #retention-rules');
  const plan = (sql, ...b) => db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all(...b).map((x) => x.detail);
  const run = () => [
    ['project report', plan(PROJECT_REPORT_SQL, 'proj-1', '2026-11-05T00:00:00Z', '2026-11-06T00:00:00Z', 4001), /USING COVERING INDEX idx_lane_starts_proj_at\b/],
    ['fleet report', plan(FLEET_REPORT_SQL, '2026-11-05T00:00:00Z', '2026-11-06T00:00:00Z', 4001), /USING COVERING INDEX idx_lane_starts_at\b/],
    ['retention ids', plan(rule.ids, '2026-11-10T00:00:00Z', 500), /USING COVERING INDEX idx_lane_starts_at\b/],
  ];
  for (const stats of ['no ANALYZE', 'ANALYZE']) {
    if (stats === 'ANALYZE') db.exec('ANALYZE');
    for (const [name, details, want] of run()) {
      for (const d of details) assert.doesNotMatch(d, /^SCAN lane_starts\b/, `${stats} ${name}: ${d}`);
      assert.ok(details.some((d) => want.test(d)), `${stats} ${name} does not use ${want}: ${details.join(' | ')}`);
    }
  }
  for (const d of plan(rule.del, '[1,2]')) assert.doesNotMatch(d, /^SCAN lane_starts\b/, `retention del: ${d}`);
});

test('L10 the retention rule deletes rows past retention.lane_starts.days and keeps newer ones', async (t) => {
  const o = await fresh(t); if (!o) return;
  const rule = RULES.find((r) => r.rule === 'lane_starts.age');
  assert.ok(rule);
  assert.deepEqual([rule.table, rule.key, rule.def], ['lane_starts', 'retention.lane_starts.days', 14]);
  // The rule SQL on fixed dates: cutoff = 2026-11-27 minus 14 days.
  seed(o.db, { lane: 'old', startedAt: '2026-11-12T23:59:59Z' });
  seed(o.db, { lane: 'edge', startedAt: '2026-11-13T00:00:00Z' });
  seed(o.db, { lane: 'new', startedAt: '2026-11-26T00:00:00Z' });
  const cutoff = '2026-11-13T00:00:00Z';
  const ids = o.db.prepare(rule.ids).all(cutoff, 100).map((r) => r.id);
  o.db.prepare(rule.del).run(JSON.stringify(ids));
  assert.deepEqual(o.db.prepare('SELECT lane FROM lane_starts ORDER BY id').all().map((r) => r.lane), ['edge', 'new']);

  // Through the real run, on the worker clock (offsets from one anchor).
  const NOW = Date.now(); // determinism: ok the single anchor; every seeded time is an offset from it
  const ago = (d) => new Date(NOW - d * 86400e3).toISOString().replace(/\.\d{3}Z$/, 'Z');
  const o2 = await fresh(t);
  seed(o2.db, { lane: 'd15', startedAt: ago(15) });
  seed(o2.db, { lane: 'd13', startedAt: ago(13) });
  o2.db.prepare("UPDATE settings SET value = '0' WHERE key = 'retention.dry_run'").run();
  const r = await req(o2.DB, 'POST', '/api/retention/run', {});
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.deepEqual(o2.db.prepare('SELECT lane FROM lane_starts ORDER BY id').all().map((x) => x.lane), ['d13']);
});

test('L11 a missing table is 503 schema not applied', async (t) => {
  const o = await fresh(t); if (!o) return;
  o.db.exec('DROP TABLE lane_starts');
  const p = await post(o.DB, LS_RECORD_BODY);
  assert.equal(p.status, 503);
  assert.match(p.body.error, /lane_starts schema not applied/);
  const g = await report(o.DB, `?day=${DAY}`);
  assert.equal(g.status, 503);
  assert.match(g.body.error, /lane_starts schema not applied/);
});
