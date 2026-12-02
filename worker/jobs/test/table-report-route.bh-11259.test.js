// BH-11259 (BH-9925 slice C2): each project's weekly table report, stored as
// rows in table_report_rows. Driven through the REAL router (worker.fetch)
// against the composed schema on the node:sqlite shim, the
// hot-files-route.bh-9925.test.js way. The shell side is
// tests/table-report.bh-11259-test.sh.
//   R0  the fragment creates the table, applies twice, and a fresh DB self-creates
//   R1  PUT validation: each bad body is 400 and writes nothing
//   R2  an ok PUT replaces only the ok sections; a non-ok section keeps its
//       rows and updates its status row; last_ok_at survives a failed run
//   R3  GET order (section, name), limit, total, truncated; an unknown project
//       is "never measured" (sections []), not 404
//   R4  the summary `since` filter
//   R5  EXPLAIN QUERY PLAN on 30,000 seeded rows: each read uses the PK or
//       idx_table_report_rows_recent; no SCAN of table_report_rows
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { CREATED_TABLES } from '../src/lib/core.js';
import { jobsSchemaSql } from './lib/jobs-schema.js';

const SECRET = 'test-secret';
const SCHEMA = jobsSchemaSql();
const T0 = Date.parse('2026-11-30T04:41:00Z');
const DAY_MS = 86400000;
let seq = 0;
const uniq = (p) => `${p}-${process.pid}-${++seq}`;

const call = (DB, path, { method = 'GET', body } = {}) => {
  const req = new Request(`https://jobs.test${path}`, {
    method,
    headers: { 'content-type': 'application/json', authorization: `Bearer ${SECRET}` },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  return worker.fetch(req, { DB, HARNESS_SECRET: SECRET }).then(async (res) => ({
    status: res.status, body: await res.json().catch(() => null),
  }));
};
const put = (DB, b) => call(DB, '/api/table-report', { method: 'PUT', body: b });
const get = (DB, qs) => call(DB, `/api/table-report?${qs}`);
const summary = (DB, since) => call(DB, `/api/table-report/summary?since=${encodeURIComponent(since)}`);
const cols = (db) => db.prepare('PRAGMA table_info(table_report_rows)').all().map((c) => [c.name, c.type, c.notnull, c.pk]);
const hits = (db, project) => db.prepare(
  "SELECT section, name, value, age_days FROM table_report_rows WHERE project = ? AND section <> 'status' ORDER BY section, name",
).all(project).map((r) => ({ ...r }));
const status = (db, project) => Object.fromEntries(db.prepare(
  "SELECT name, state, value, last_ok_at, run_at FROM table_report_rows WHERE project = ? AND section = 'status'",
).all(project).map((r) => [r.name, { ...r }]));

const ok = (section, rows, found = rows.length, detail = null) => ({ section, state: 'ok', found, detail, rows });
const st = (section, state, detail = null) => ({ section, state, detail });
const E = (name, age) => ({ name, value: null, age_days: age });
const W = (name, n) => ({ name, value: n, age_days: null });
const fullBody = (project, o = {}) => ({
  project, box: 'project-3',
  sections: [
    ok('empty-table', [E('member_note', 400), E('old_audit', 31)], 2, '1 empty table of unknown age'),
    ok('wide-table', [W('Member', 41)]),
    ok('idle-cron', [W('sync-stripe', 7), W('sync-xero', 1), W('sync-zoom', 4)]),
    ok('dry-run-retention', [W('purge-sessions', 8)]),
  ],
  ...o,
});
const at = (t, ms) => t.mock.timers.setTime(ms);
// The worker stamps times with nowIso(): seconds, no milliseconds.
const isoS = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, 'Z');

test('BH-11259 table-report route', async (t) => {
  const probe = await openDb();
  if (probe === null) { t.skip('node:sqlite unavailable in this runtime'); return; }

  await t.test('R0 schema creates the table; a second apply works; a fresh DB self-creates', async () => {
    assert.match(SCHEMA, /CREATE TABLE IF NOT EXISTS table_report_rows \(/);
    assert.match(SCHEMA, /CREATE INDEX IF NOT EXISTS idx_table_report_rows_recent ON table_report_rows\(section, run_at\)/);
    assert.ok(cols(probe.db).length === 10, 'ten columns');
    assert.ok(Array.isArray(CREATED_TABLES.table_report_rows) && CREATED_TABLES.table_report_rows.length >= 2, 'CREATED_TABLES.table_report_rows (table + index)');
    probe.db.exec(SCHEMA);
    const fresh = await openDb();
    fresh.db.exec('DROP TABLE IF EXISTS table_report_rows');
    const p = uniq('fresh');
    assert.equal((await get(fresh.DB, `project=${p}`)).status, 200);
    const w = await put(fresh.DB, fullBody(p));
    assert.equal(w.status, 200, JSON.stringify(w.body));
    assert.deepEqual(cols(fresh.db), cols(probe.db));
  });

  await t.test('R1 every bad body is 400 and writes nothing', async () => {
    const { DB, db } = await openDb();
    const p = uniq('alpha');
    const many = Array.from({ length: 501 }, (_, i) => E(`t${i}`, 40));
    const bads = [
      ['bad project', fullBody('a b')],
      ['no sections', fullBody(p, { sections: [] })],
      ['unknown section', fullBody(p, { sections: [ok('fat-table', [])] })],
      ['section twice', fullBody(p, { sections: [ok('wide-table', []), ok('wide-table', [])] })],
      ['unknown state', fullBody(p, { sections: [st('wide-table', 'fine')] })],
      ['rows on a non-ok section', fullBody(p, { sections: [{ ...st('wide-table', 'timeout'), rows: [W('A', 41)] }] })],
      ['too many rows', fullBody(p, { sections: [ok('empty-table', many)] })],
      ['duplicate name', fullBody(p, { sections: [ok('wide-table', [W('A', 41), W('A', 42)], 2)] })],
      ['found below the rows', fullBody(p, { sections: [ok('wide-table', [W('A', 41), W('B', 42)], 1)] })],
      ['found missing', fullBody(p, { sections: [{ section: 'wide-table', state: 'ok', rows: [] }] })],
      ['negative value', fullBody(p, { sections: [ok('wide-table', [W('A', -1)])] })],
      ['a row named status', fullBody(p, { sections: [ok('wide-table', [W('status', 41)])] })],
      ['bad box', fullBody(p, { box: 'a box' })],
    ];
    // A good section next to a bad one: still nothing written.
    bads.push(['good then bad', fullBody(p, { sections: [ok('wide-table', [W('A', 41)]), st('idle-cron', 'nope')] })]);
    for (const [why, b] of bads) {
      const r = await put(DB, b);
      assert.equal(r.status, 400, `${why}: ${JSON.stringify(r.body)}`);
    }
    assert.equal(db.prepare('SELECT COUNT(*) n FROM table_report_rows').get().n, 0);
  });

  await t.test('R2 ok sections replace their rows; a failed section keeps its rows and last_ok_at', async (tt) => {
    tt.mock.timers.enable({ apis: ['Date'], now: T0 });
    const { DB, db } = await openDb();
    const p = uniq('project-3');
    const other = uniq('beta');
    at(tt, T0);
    const w = await put(DB, fullBody(p));
    assert.equal(w.status, 200, JSON.stringify(w.body));
    assert.equal(w.body.stored, 7);
    assert.equal(w.body.project, p);
    assert.deepEqual(w.body.sections.map((s) => [s.section, s.state, s.found]),
      [['empty-table', 'ok', 2], ['wide-table', 'ok', 1], ['idle-cron', 'ok', 3], ['dry-run-retention', 'ok', 1]]);
    assert.equal((await put(DB, fullBody(other))).status, 200);
    const first = status(db, p);
    assert.equal(first['idle-cron'].last_ok_at, isoS(T0));

    // Next week: idle-cron times out, wide-table reads ok with a new list,
    // empty-table is not-configured, dry-run-retention reads ok and empty.
    at(tt, T0 + 7 * DAY_MS);
    const w2 = await put(DB, fullBody(p, { sections: [
      st('empty-table', 'not-configured'),
      ok('wide-table', [W('Invoice', 55), W('Member', 42)]),
      st('idle-cron', 'timeout', 'the read ran past 600s'),
      ok('dry-run-retention', []),
    ] }));
    assert.equal(w2.status, 200, JSON.stringify(w2.body));
    assert.equal(w2.body.stored, 2);
    assert.deepEqual(hits(db, p), [
      { section: 'empty-table', name: 'member_note', value: null, age_days: 400 },
      { section: 'empty-table', name: 'old_audit', value: null, age_days: 31 },
      { section: 'idle-cron', name: 'sync-stripe', value: 7, age_days: null },
      { section: 'idle-cron', name: 'sync-xero', value: 1, age_days: null },
      { section: 'idle-cron', name: 'sync-zoom', value: 4, age_days: null },
      { section: 'wide-table', name: 'Invoice', value: 55, age_days: null },
      { section: 'wide-table', name: 'Member', value: 42, age_days: null },
    ], 'non-ok sections keep their rows; ok sections are replaced (dry-run-retention emptied)');
    const s2 = status(db, p);
    assert.equal(s2['idle-cron'].state, 'timeout');
    assert.equal(s2['idle-cron'].value, null, 'a failed read is never a count');
    assert.equal(s2['idle-cron'].last_ok_at, isoS(T0), 'last_ok_at kept across the failed run');
    assert.equal(s2['idle-cron'].run_at, isoS(T0 + 7 * DAY_MS));
    assert.equal(s2['wide-table'].last_ok_at, isoS(T0 + 7 * DAY_MS));
    assert.equal(s2['dry-run-retention'].value, 0);
    assert.equal(s2['empty-table'].state, 'not-configured');
    assert.equal(hits(db, other).length, 7, 'the other project is untouched');
    // A rerun the same day is idempotent.
    const before = hits(db, p);
    await put(DB, fullBody(p, { sections: [ok('wide-table', [W('Invoice', 55), W('Member', 42)])] }));
    assert.deepEqual(hits(db, p), before);
    // A never-ok section's status row has no last_ok_at.
    const q = uniq('gamma');
    await put(DB, fullBody(q, { sections: [st('idle-cron', 'no-dsn', 'TABLE_REPORT_DATABASE_URL is not set')] }));
    assert.equal(status(db, q)['idle-cron'].last_ok_at, null);
  });

  await t.test('R3 GET: section/name order, limit, total, truncated; unknown project is never measured', async () => {
    const { DB } = await openDb();
    const p = uniq('project-3');
    await put(DB, fullBody(p));
    const g = await get(DB, `project=${p}`);
    assert.equal(g.status, 200);
    assert.deepEqual(g.body.rows.map((r) => `${r.section}:${r.name}`), [
      'dry-run-retention:purge-sessions', 'empty-table:member_note', 'empty-table:old_audit',
      'idle-cron:sync-stripe', 'idle-cron:sync-xero', 'idle-cron:sync-zoom', 'wide-table:Member']);
    assert.equal(g.body.total, 7);
    assert.equal(g.body.truncated, false);
    assert.equal(g.body.limit, 500);
    assert.deepEqual(g.body.sections.map((s) => s.section), ['empty-table', 'wide-table', 'idle-cron', 'dry-run-retention']);
    assert.equal(g.body.sections[0].detail, '1 empty table of unknown age');
    const l = await get(DB, `project=${p}&limit=2`);
    assert.equal(l.body.rows.length, 2);
    assert.equal(l.body.total, 7);
    assert.equal(l.body.truncated, true);
    const u = await get(DB, `project=${uniq('nobody')}`);
    assert.equal(u.status, 200);
    assert.deepEqual(u.body.sections, []);
    assert.deepEqual(u.body.rows, []);
    assert.equal((await get(DB, 'project=a%20b')).status, 400);
  });

  await t.test('R4 summary lists the projects whose status rows are in the window', async (tt) => {
    tt.mock.timers.enable({ apis: ['Date'], now: T0 });
    const { DB } = await openDb();
    const a = uniq('alpha');
    const b = uniq('beta');
    at(tt, T0 - 8 * DAY_MS);
    await put(DB, fullBody(b));
    at(tt, T0);
    await put(DB, fullBody(a, { sections: SECTIONS_NC() }));
    const s = await summary(DB, new Date(T0 - DAY_MS).toISOString());
    assert.equal(s.status, 200, JSON.stringify(s.body));
    assert.deepEqual(s.body.projects.map((x) => x.project), [a], 'beta ran 8 days ago: outside the window');
    assert.deepEqual(Object.values(s.body.projects[0].sections).map((x) => x.state), Array(4).fill('not-configured'));
    const s2 = await summary(DB, new Date(T0 - 9 * DAY_MS).toISOString());
    assert.deepEqual(s2.body.projects.map((x) => x.project).sort(), [a, b].sort());
    const bb = s2.body.projects.find((x) => x.project === b);
    assert.deepEqual(bb.sections['idle-cron'], { state: 'ok', found: 3, detail: null });
    assert.equal((await call(DB, '/api/table-report/summary')).status, 400);
    assert.equal((await summary(DB, 'yesterday')).status, 400);
  });

  await t.test('R5 EXPLAIN QUERY PLAN on 30,000 seeded rows: every read uses the PK or the index', async () => {
    const { db } = await openDb();
    const ins = db.prepare('INSERT INTO table_report_rows (project, section, name, value, run_at) VALUES (?, ?, ?, ?, ?)');
    db.exec('BEGIN');
    for (let p = 0; p < 15; p++) {
      for (const s of ['empty-table', 'wide-table', 'idle-cron', 'dry-run-retention']) {
        for (let i = 0; i < 500; i++) ins.run(`p${p}`, s, `t${i}`, i, new Date(T0 - p * DAY_MS).toISOString());
      }
    }
    db.exec('COMMIT');
    assert.equal(db.prepare('SELECT COUNT(*) n FROM table_report_rows').get().n, 30000);
    db.exec('ANALYZE');
    const plan = (sql, ...args) => db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all(...args).map((r) => r.detail).join(' | ');
    const reads = {
      'GET status': ["SELECT name, state FROM table_report_rows WHERE project = ?1 AND section = 'status' ORDER BY name", 'p1'],
      'GET page': ["SELECT section, name FROM table_report_rows WHERE project = ?1 AND section <> 'status' ORDER BY section, name LIMIT ?2", 'p1', 500],
      'GET count': ["SELECT COUNT(*) AS n FROM table_report_rows WHERE project = ?1 AND section <> 'status'", 'p1'],
      summary: ["SELECT project, name FROM table_report_rows WHERE section = 'status' AND run_at >= ?1 ORDER BY run_at LIMIT ?2", '2026-11-01', 2000],
      'PUT replace': ['DELETE FROM table_report_rows WHERE project = ?1 AND section = ?2', 'p1', 'idle-cron'],
    };
    for (const [name, [sql, ...args]] of Object.entries(reads)) {
      const p = plan(sql, ...args);
      assert.doesNotMatch(p, /SCAN table_report_rows(?! USING)/, `${name}: ${p}`);
      assert.match(p, /USING (COVERING )?INDEX (sqlite_autoindex_table_report_rows_1|idx_table_report_rows_recent)|USING PRIMARY KEY/, `${name}: ${p}`);
      if (name === 'summary') assert.match(p, /idx_table_report_rows_recent/, p);
      if (name === 'GET page') assert.doesNotMatch(p, /TEMP B-TREE/, `the page needs no sort: ${p}`);
    }
  });
});

function SECTIONS_NC() {
  return ['empty-table', 'wide-table', 'idle-cron', 'dry-run-retention'].map((s) => st(s, 'not-configured'));
}
