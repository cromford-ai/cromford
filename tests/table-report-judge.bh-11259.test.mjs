// BH-11259 (BH-9925 slice C2): the pure decision rules and the read-only read
// of bin/lib/table-report.mjs. Run by tests/table-report.bh-11259-test.sh and
// on its own: node --test tests/table-report-judge.bh-11259.test.mjs
//   J1 empty-table   J2 wide-table   J3 idle-cron   J4 dry-run-retention
//   J-RO  readReport sends BEGIN READ ONLY first, SET LOCAL statement_timeout,
//         only SELECTs, ROLLBACK last; a throw on query 2 still rolls back and
//         every section after it is `error`, never `ok`
//   J-CAT the catalog read leaves out views, partition children, dropped
//         columns and schemas not on the list (the SQL carries each filter)
//   J-AGE tableAges: earliest add date wins; quoted, qualified and lower-case
//         CREATE TABLE forms all parse
//   J-SCRUB a DSN in an error message comes out as <dsn>
//   J-SQL  a registry SQL must be one SELECT or WITH statement
import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import {
  judgeEmpty, judgeWide, judgeIdle, judgeDryRun, tableAges, gitAges, readReport, scrub, singleSelect, buildReport,
} from '../bin/lib/table-report.mjs';

const DAY = 86400000;
const NOW = Date.parse('2026-12-01T04:41:00Z');
const ago = (d) => new Date(NOW - d * DAY).toISOString();
const names = (r) => r.rows.map((x) => x.name);

test('J1 empty-table: EXISTS false and older than 30 days is listed; the edge, a row, an unknown age are not', () => {
  const tables = [
    { schema: 'public', name: 'a_31', columns: 3, empty: true },
    { schema: 'public', name: 'b_400', columns: 3, empty: true },
    { schema: 'public', name: 'c_30', columns: 3, empty: true },
    { schema: 'public', name: 'd_full', columns: 3, empty: false },
    { schema: 'public', name: 'e_unknown', columns: 3, empty: true },
    { schema: 'public', name: 'f_new', columns: 3, empty: true },
  ];
  const ages = new Map([['a_31', ago(31)], ['b_400', ago(400)], ['c_30', ago(30)], ['d_full', ago(400)], ['f_new', ago(2)]]);
  const r = judgeEmpty(tables, ages, { emptyAgeDays: 30, now: NOW });
  assert.deepEqual(names(r), ['a_31', 'b_400']);
  assert.deepEqual(r.rows.map((x) => x.age_days), [31, 400]);
  assert.equal(r.found, 2);
  assert.equal(r.detail, '1 empty table of unknown age');
  assert.equal(judgeEmpty(tables, new Map(), { emptyAgeDays: 30, now: NOW }).detail, '5 empty tables of unknown age');
  // The age lookup is by table name, case-insensitive; another schema is named schema.table.
  const q = judgeEmpty([{ schema: 'audit', name: 'Member', columns: 2, empty: true }], new Map([['member', ago(90)]]),
    { emptyAgeDays: 30, now: NOW });
  assert.deepEqual(names(q), ['audit.Member']);
  // a knob of 1 day lists the 2-day-old table too
  assert.ok(names(judgeEmpty(tables, ages, { emptyAgeDays: 1, now: NOW })).includes('f_new'));
});

test('J2 wide-table: more than 40 columns; 40 is not listed', () => {
  const r = judgeWide([
    { schema: 'public', name: 'w41', columns: 41, empty: false },
    { schema: 'public', name: 'w172', columns: 172, empty: true },
    { schema: 'public', name: 'w40', columns: 40, empty: false },
    { schema: 'public', name: 'w39', columns: 39, empty: false },
  ], { wideColumns: 40 });
  assert.deepEqual(r.rows.map((x) => [x.name, x.value]), [['w172', 172], ['w41', 41]]);
  assert.equal(r.found, 2);
  assert.equal(r.detail, null);
});

test('J3 idle-cron: runs >= 1, 0 rows written, first run before the window', () => {
  const runs = [
    { job: 'listed-7', runs: 7, rows_written: 0, first_run_at: ago(30) },
    { job: 'listed-1', runs: 1, rows_written: 0, first_run_at: ago(8) },
    { job: 'string-zero', runs: '3', rows_written: '0', first_run_at: ago(10) },
    { job: 'one-write', runs: 7, rows_written: 1, first_run_at: ago(30) },
    { job: 'new-job', runs: 3, rows_written: 0, first_run_at: ago(3) },
    { job: 'never-ran', runs: 0, rows_written: 0, first_run_at: ago(30) },
    { job: 'null-rows', runs: 7, rows_written: null, first_run_at: ago(30) },
    { job: 'abc-rows', runs: 7, rows_written: 'abc', first_run_at: ago(30) },
  ];
  const r = judgeIdle(runs, { idleDays: 7, now: NOW });
  assert.deepEqual(r.rows.map((x) => [x.name, x.value]), [['listed-1', 1], ['listed-7', 7], ['string-zero', 3]]);
  assert.equal(r.found, 3);
  assert.equal(r.detail, '2 crons unreported');
  const missing = judgeIdle([{ job: 'x', runs: 1, first_run_at: ago(9) }], { idleDays: 7, now: NOW });
  assert.equal(missing.error, 'cron_runs_sql returned no column rows_written');
});

test('J4 dry-run-retention: dry run more than 7 days after release', () => {
  const jobs = [
    { job: 'true-8', dry_run: true, released_at: ago(8) },
    { job: 't-60', dry_run: 't', released_at: ago(60) },
    { job: 'edge-7', dry_run: true, released_at: ago(7) },
    { job: 'off-60', dry_run: false, released_at: ago(60) },
    { job: 'string-false', dry_run: 'false', released_at: ago(60) },
    { job: 'no-release', dry_run: true, released_at: null },
    { job: 'one', dry_run: 1, released_at: ago(20) },
  ];
  const r = judgeDryRun(jobs, { dryRunDays: 7, now: NOW });
  assert.deepEqual(r.rows.map((x) => [x.name, x.value]), [['one', 20], ['t-60', 60], ['true-8', 8]]);
  assert.equal(r.detail, '1 release unknown');
  assert.equal(judgeDryRun([{ job: 'x', released_at: ago(9) }], { dryRunDays: 7, now: NOW }).error,
    'retention_sql returned no column dry_run');
});

// ---- the read, on a fake pg client ----
function fakeClient({ tables = [], full = new Set(), cron = [], retention = [], throwOn = 0 } = {}) {
  const sent = [];
  return {
    sent,
    async connect() {},
    async end() {},
    async query(sql, params) {
      sent.push(sql.trim());
      if (throwOn && sent.length === throwOn) throw new Error('connection to postgresql://u:secret@db.example/prod lost');
      if (/pg_class/.test(sql)) return { rows: tables.map((t) => ({ schema: t.schema, name: t.name, columns: t.columns })) };
      if (/EXISTS \(SELECT 1 FROM/.test(sql)) {
        const ids = [...sql.matchAll(/SELECT (\d+) AS i, EXISTS \(SELECT 1 FROM "((?:[^"]|"")+)"\."((?:[^"]|"")+)"/g)];
        return { rows: ids.map((m) => ({ i: Number(m[1]), has: full.has(m[3].replace(/""/g, '"')) })) };
      }
      if (/FROM cron_runs/.test(sql)) { assert.ok(params && params[0], 'cron sql gets $1 = window start'); return { rows: cron }; }
      if (/FROM retention_jobs/.test(sql)) return { rows: retention };
      return { rows: [] };
    },
  };
}
const CFG = {
  schemas: ['public'], cronSql: 'SELECT job, runs, rows_written, first_run_at FROM cron_runs WHERE started_at >= $1',
  retentionSql: 'SELECT job, dry_run, released_at FROM retention_jobs', statementTimeoutMs: 30000, batch: 2, now: NOW, idleDays: 7,
};

test('J-RO the read is one read-only transaction: BEGIN READ ONLY first, SET LOCAL, SELECTs only, ROLLBACK last', async () => {
  const c = fakeClient({ tables: [{ schema: 'public', name: 'a', columns: 2 }, { schema: 'public', name: 'we"ird name', columns: 3 },
    { schema: 'public', name: 'c', columns: 4 }], full: new Set(['a']) });
  const r = await readReport({ client: c, ...CFG });
  assert.equal(c.sent[0], 'BEGIN READ ONLY');
  assert.equal(c.sent[1], 'SET LOCAL statement_timeout = 30000');
  assert.equal(c.sent.at(-1), 'ROLLBACK');
  for (const s of c.sent.slice(2, -1)) assert.match(s, /^(SELECT|WITH)\b/i, `only SELECTs: ${s}`);
  assert.equal(c.sent.filter((s) => /EXISTS \(SELECT 1 FROM/.test(s)).length, 2, '3 tables in batches of 2');
  assert.ok(c.sent.some((s) => s.includes('"public"."we""ird name"')), 'an identifier is quoted with " doubled');
  assert.equal(r.catalog.error, undefined);
  assert.deepEqual(r.catalog.tables.map((t) => [t.name, t.empty]), [['a', false], ['we"ird name', true], ['c', true]]);
  assert.ok(Array.isArray(r.cron.rows) && Array.isArray(r.retention.rows));
  // no registry SQL: those reads are not sent at all
  const c2 = fakeClient();
  const r2 = await readReport({ client: c2, ...CFG, cronSql: null, retentionSql: null });
  assert.equal(r2.cron, null);
  assert.equal(r2.retention, null);
  assert.ok(!c2.sent.some((s) => /cron_runs|retention_jobs/.test(s)));
});

test('J-RO a throw on query 2 still rolls back; every section after it is error, never ok', async () => {
  const c = fakeClient({ throwOn: 2 });
  const r = await readReport({ client: c, ...CFG });
  assert.equal(c.sent.at(-1), 'ROLLBACK');
  for (const part of ['catalog', 'cron', 'retention']) {
    assert.ok(r[part].error, `${part} is error`);
    assert.doesNotMatch(r[part].error, /secret|postgresql:\/\//, 'scrubbed');
  }
  const rep = buildReport(r, { ages: new Map(), emptyAgeDays: 30, wideColumns: 40, idleDays: 7, dryRunDays: 7, now: NOW, rowsMax: 500 });
  assert.deepEqual(rep.sections.map((s) => s.state), ['error', 'error', 'error', 'error']);
  assert.ok(rep.sections.every((s) => !s.rows || s.rows.length === 0));
  // a throw on the cron read (query 4 here: BEGIN, SET, catalog, cron with 0 tables) keeps the catalog sections ok
  const c3 = fakeClient({ throwOn: 4 });
  const r3 = await readReport({ client: c3, ...CFG });
  const rep3 = buildReport(r3, { ages: new Map(), emptyAgeDays: 30, wideColumns: 40, idleDays: 7, dryRunDays: 7, now: NOW, rowsMax: 500 });
  assert.deepEqual(rep3.sections.map((s) => s.state), ['ok', 'ok', 'error', 'error']);
  assert.equal(c3.sent.at(-1), 'ROLLBACK');
});

test('J-CAT the catalog read filters views, partitions, dropped columns and unlisted schemas', async () => {
  const c = fakeClient();
  await readReport({ client: c, ...CFG, schemas: ['public', 'audit'] });
  const cat = c.sent.find((s) => /pg_class/.test(s));
  assert.match(cat, /relkind IN \('r', 'p'\)/, 'tables and partitioned parents only: no view (v), no matview (m)');
  assert.match(cat, /NOT c\.relispartition/, 'no partition child');
  assert.match(cat, /a\.attnum > 0 AND NOT a\.attisdropped/, 'dropped and system columns are not counted');
  assert.match(cat, /n\.nspname = ANY\(\$1::text\[\]\)/, 'only the listed schemas');
});

test('J-AGE tableAges: the earliest add date of a creating file; every CREATE TABLE form parses', () => {
  const grep = [
    'origin/main:prisma/migrations/2024_init/migration.sql:3:CREATE TABLE "public"."Member" (',
    'origin/main:prisma/migrations/2025_note/migration.sql:1:create table member_note (',
    'origin/main:prisma/migrations/2025_note/migration.sql:9:CREATE TABLE IF NOT EXISTS "Member" (',
    'origin/main:db/x.sql:2:  CREATE UNLOGGED TABLE IF NOT EXISTS audit.log_line(id int);',
  ].join('\n');
  const log = [
    '@2025-06-01T10:00:00+00:00', '', 'prisma/migrations/2025_note/migration.sql',
    '@2024-01-15T10:00:00+00:00', '', 'prisma/migrations/2024_init/migration.sql', 'db/x.sql',
  ].join('\n');
  const ages = tableAges(grep, log, 'origin/main');
  assert.equal(ages.get('member'), new Date('2024-01-15T10:00:00Z').toISOString(), 'earliest wins');
  assert.equal(ages.get('member_note'), new Date('2025-06-01T10:00:00Z').toISOString());
  assert.equal(ages.get('log_line'), new Date('2024-01-15T10:00:00Z').toISOString());
  assert.equal(ages.size, 3);
});

test('J-AGE gitAges on a real repo reads the add date of each migration file on the ref', () => {
  const dir = mkdtempSync(join(tmpdir(), 'tr-age-'));
  try {
    const g = (args, date) => execFileSync('git', ['-C', dir, '-c', 'user.name=f', '-c', 'user.email=f@example.invalid', '-c', 'commit.gpgsign=false', ...args],
      { env: { ...process.env, GIT_AUTHOR_DATE: date, GIT_COMMITTER_DATE: date }, stdio: 'pipe' });
    g(['init', '-q', '-b', 'main'], '');
    mkdirSync(join(dir, 'migrations/1'), { recursive: true });
    writeFileSync(join(dir, 'migrations/1/migration.sql'), 'CREATE TABLE old_one (id int);\n');
    g(['add', '-A'], ''); g(['commit', '-q', '-m', 'a'], '2025-01-01T00:00:00Z');
    mkdirSync(join(dir, 'migrations/2'), { recursive: true });
    writeFileSync(join(dir, 'migrations/2/migration.sql'), 'CREATE TABLE new_one (id int);\n');
    g(['add', '-A'], ''); g(['commit', '-q', '-m', 'b'], '2026-11-25T00:00:00Z');
    const ages = gitAges({ checkout: dir, ref: 'main', globs: ['migrations/*/migration.sql'] });
    assert.equal(ages.get('old_one'), '2025-01-01T00:00:00.000Z');
    assert.equal(ages.get('new_one'), '2026-11-25T00:00:00.000Z');
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('J-SCRUB a DSN in an error message is replaced; the text is cut to 200 characters', () => {
  assert.equal(scrub('could not connect to postgresql://u:p@h/db: refused'), 'could not connect to <dsn> refused');
  assert.equal(scrub('postgres://a:b@c:5432/d?sslmode=require x'), '<dsn> x');
  assert.equal(scrub('x'.repeat(300)).length, 200);
});

test('J-SQL a registry SQL is one SELECT or WITH statement', () => {
  assert.equal(singleSelect('SELECT 1'), true);
  assert.equal(singleSelect('  with a as (select 1) select * from a;  '), true);
  assert.equal(singleSelect('SELECT 1; DELETE FROM t'), false);
  assert.equal(singleSelect('DELETE FROM t'), false);
  assert.equal(singleSelect(''), false);
});

test('buildReport caps each section at rowsMax by name, and found keeps the true count', () => {
  const tables = Array.from({ length: 5 }, (_, i) => ({ schema: 'public', name: `w${i}`, columns: 50, empty: false }));
  const rep = buildReport({ catalog: { tables }, cron: null, retention: null },
    { ages: new Map(), emptyAgeDays: 30, wideColumns: 40, idleDays: 7, dryRunDays: 7, now: NOW, rowsMax: 2 });
  const wide = rep.sections.find((s) => s.section === 'wide-table');
  assert.deepEqual(wide.rows.map((x) => x.name), ['w0', 'w1']);
  assert.equal(wide.found, 5);
  assert.deepEqual(rep.sections.map((s) => [s.section, s.state]),
    [['empty-table', 'ok'], ['wide-table', 'ok'], ['idle-cron', 'not-configured'], ['dry-run-retention', 'not-configured']]);
});
