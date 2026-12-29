// BH-11340 (the DORA part of #9306): GET /api/metrics/dora takes a period.
//   ?from=&to=       a range, capped by mc.period.max_range_days; `to` is exclusive
//   ?series=hour|day|week   the four DORA metrics per bucket (null = no sample)
//   ?format=csv      one row per merged PR, capped by mc.period.csv_row_cap
// Every range read is bounded by mc.period.csv_row_cap (+1 look-ahead row); a
// read over the cap names itself in `gaps` as "<read> — PARTIAL".
// No from and no to: the 7 statements and the payload of today, byte for byte.
//
// Driven through the REAL router (worker.fetch) over the node:sqlite D1 of
// lib/d1-sqlite.bh-1030.js, so the real SQL runs. Each test opens its own D1
// and seeds its own ids. The range path reads no clock: every range below
// names both ends, so the fixtures are absolute dates.
import test from 'node:test';
import assert from 'node:assert/strict';
import worker, { computeDora } from '../src/index.js';
import { seriesParam } from '../src/lib/log-query.js';
import { doraSeries, DORA_CSV_COLUMNS } from '../src/lib/dora-period.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { openVolumeDb, capturingD1, plan, fullScans, isoAgo } from './lib/d1-volume.bh-6727.js';
import { previousPeriod } from '../../../console-ui/src/lib/period.js';
import * as consoleDora from '../../../console-ui/src/lib/dora.js';
const doraDelta = (a, b) => consoleDora.doraDelta(a, b);

const SECRET = 'fixture-harness-secret';
const PR = (repo, n) => `https://github.com/${repo}/pull/${n}`;
const OCT = 'from=2026-10-01T00:00:00Z&to=2026-11-01T00:00:00Z';
const WEEK = 'from=2026-10-01T00:00:00Z&to=2026-10-08T00:00:00Z';

async function get(DB, path) {
  const res = await worker.fetch(new Request(`https://jobs.test${path}`, {
    headers: { authorization: `Bearer ${SECRET}` },
  }), { DB, HARNESS_SECRET: SECRET });
  const text = await res.text();
  let body = null;
  try { body = JSON.parse(text); } catch { body = null; }
  return { status: res.status, body, text, headers: res.headers };
}

// ── seeds ─────────────────────────────────────────────────────────────────
// merge(db, {repo, n, at, project, jobAt, ticket}): a merged ledger row plus the
// build job and pr_url artifact that attribute it to `project`.
function merge(db, r) {
  const url = PR(r.repo || 'o/r1', r.n);
  db.prepare('INSERT INTO ledgers (kind, key, status, created_at, updated_at) VALUES (?,?,?,?,?)')
    .run('merge', url, 'merged', r.at, r.at);
  if (r.project !== null) {
    const id = `job-${r.repo || 'o/r1'}-${r.n}`;
    const jobAt = r.jobAt || new Date(Date.parse(r.at) - 3600e3).toISOString().replace(/\.\d{3}Z$/, 'Z');
    db.prepare(`INSERT INTO jobs (id, project, ticket_id, kind, box, stage, status, created_at, updated_at)
                VALUES (?,?,?,?,?,?,?,?,?)`).run(id, r.project || 'p1', r.ticket || `T-${r.n}`, 'build', 'b1', 'done', 'done', jobAt, jobAt);
    db.prepare('INSERT INTO job_artifacts (job_id, artifact_kind, artifact_ref, created_at, updated_at) VALUES (?,?,?,?,?)')
      .run(id, 'pr_url', url, jobAt, jobAt);
  }
  return url;
}
const outcome = (db, url, kind, at, repo = 'o/r1') => db.prepare(
  'INSERT INTO outcome_metrics (repo, pr, outcome, day, created_at) VALUES (?,?,?,?,?)'
).run(repo, url, kind, at.slice(0, 10), at);
const deploy = (db, sha, at, detail) => db.prepare(
  'INSERT INTO ledgers (kind, key, status, detail, created_at, updated_at) VALUES (?,?,?,?,?,?)'
).run('deploy', `o/r1@${sha}`, 'verified', JSON.stringify(detail), at, at);
const launch = (db, id, issued, spawned, project = 'p1') => db.prepare(
  `INSERT INTO jobs (id, project, ticket_id, kind, box, stage, status, created_at, updated_at, issue_created_at, first_spawn_at)
   VALUES (?,?,?,?,?,?,?,?,?,?,?)`
).run(id, project, `L-${id}`, 'build', 'b1', 'done', 'done', spawned, spawned, issued, spawned);
const setting = (db, k, v) => db.prepare(
  "INSERT INTO settings (key,value,note,actor,updated_at) VALUES (?,?,'fixture','fixture','2026-11-26T00:00:00Z') ON CONFLICT(key) DO UPDATE SET value=excluded.value"
).run(k, v);
const prsOf = (body) => body.projects.flatMap((p) => p.slowest.map((s) => s.pr)).sort();

const NODE_OK = (await openDb()) !== null;
const skip = !NODE_OK && 'node:sqlite is absent';

// ── R* the route ──────────────────────────────────────────────────────────

test('R1 a range keeps only merges in [from, to): the one at `to` is out; range is echoed', { skip }, async () => {
  const { db, DB } = await openDb();
  merge(db, { n: 1, at: '2026-09-30T12:00:00Z' });
  const a = merge(db, { n: 2, at: '2026-10-05T12:00:00Z' });
  const b = merge(db, { n: 3, at: '2026-10-20T12:00:00Z' });
  merge(db, { n: 4, at: '2026-11-01T00:00:00Z' });
  const r = await get(DB, `/api/metrics/dora?${OCT}`);
  assert.equal(r.status, 200, r.text);
  assert.equal(r.body.totals.merged, 2);
  assert.deepEqual(prsOf(r.body), [a, b].sort());
  assert.deepEqual(r.body.range, { from: '2026-10-01T00:00:00Z', to: '2026-11-01T00:00:00Z' });
  assert.equal(r.body.window.days, 31);
  assert.equal(r.body.detail, undefined, 'the detail arrays are not sent');
  // A merge one second before `to` is in, one second before `from` is out.
  merge(db, { n: 5, at: '2026-10-31T23:59:59Z' });
  merge(db, { n: 6, at: '2026-09-30T23:59:59Z' });
  const r2 = await get(DB, `/api/metrics/dora?${OCT}`);
  assert.equal(r2.body.totals.merged, 3);
});

// The 7 no-range statements as they were before BH-11340 (copied as literals):
// the shell callers, dora.test.js and d1-read-indexes I7 depend on them.
const LEGACY_SQL = [
  "SELECT key, status, job_id, created_at, updated_at FROM ledgers\n            WHERE kind='merge' AND status='merged' AND created_at>=?1\n            ORDER BY created_at DESC LIMIT 3000",
  "SELECT a.artifact_kind AS artifact_kind, a.artifact_ref AS artifact_ref,\n                  a.job_id AS job_id, a.created_at AS created_at, a.updated_at AS updated_at,\n                  j.project AS project, j.ticket_id AS ticket_id, j.created_at AS job_created_at,\n                  j.kind AS job_kind\n             FROM job_artifacts a JOIN jobs j ON j.id=a.job_id\n            WHERE a.artifact_kind IN ('pr_url','verdict') AND a.updated_at>=?1\n            ORDER BY a.updated_at DESC LIMIT 6000",
  "SELECT repo, pr, outcome, day, created_at FROM outcome_metrics\n            WHERE created_at>=?1 ORDER BY created_at DESC LIMIT 2000",
  "SELECT key, status, created_at, updated_at FROM ledgers\n            WHERE kind='pr_state' ORDER BY updated_at DESC LIMIT 2000",
  "SELECT DISTINCT project, repo FROM merge_queue WHERE repo IS NOT NULL LIMIT 500",
  "SELECT key, status, detail, created_at, updated_at FROM ledgers\n            WHERE kind='deploy' AND created_at>=?1\n            ORDER BY created_at DESC LIMIT 2000",
  "SELECT project, ticket_id, MIN(issue_created_at) AS issue_created_at,\n                      MIN(first_spawn_at) AS first_spawn_at\n                 FROM jobs\n                WHERE kind='build' AND issue_created_at IS NOT NULL\n                  AND first_spawn_at IS NOT NULL AND first_spawn_at>=?1\n                GROUP BY project, ticket_id LIMIT 3000",
];

test('R2 an old caller (?days=14, no params) gets the same 7 statements and the same payload keys', { skip }, async () => {  // determinism: ok asserts the SQL text and payload keys of the no-range path, not rows in the window
  const { db } = await openDb();
  for (const qs of ['?days=14', '', '?days=30&project=p1', '?compare=1']) {  // determinism: ok asserts the SQL text and payload keys of the no-range path, not rows in the window
    const log = [];
    const r = await get(capturingD1(db, log), `/api/metrics/dora${qs}`);
    assert.equal(r.status, 200, `${qs}: ${r.text}`);
    assert.deepEqual(log.map((s) => s.sql).filter((s) => !/^PRAGMA/.test(s)), LEGACY_SQL, qs);
    assert.deepEqual(Object.keys(r.body).sort(), ['as_of', 'gaps', 'projects', 'totals', 'window'], qs);
    for (const k of ['range', 'series', 'oldest', 'detail']) assert.equal(k in r.body, false, `${qs}: ${k}`);
  }
});

test('R3 bad input answers 400 and reads no table after the knob read', { skip }, async () => {
  const { db } = await openDb();
  setting(db, 'mc.period.max_range_days', '30');
  const cases = [
    ['from=2026-02-30', /from is not an ISO date/],
    ['from=2026-10-08T00:00:00Z&to=2026-10-01T00:00:00Z', /from must be before to/],
    ['from=2026-09-01T00:00:00Z&to=2026-10-02T00:00:00Z', /mc\.period\.max_range_days/],
    [`${WEEK}&series=minute`, /series must be/],
    [`${WEEK}&series=Day`, /series must be/],
    [`${WEEK}&format=xml`, /format must be csv/],
    [`${WEEK}&format=json`, /format must be csv/],
    ['to=2026-10-08T00:00:00Z', /from is required/],
    ['from=', /from is not an ISO date/],
    ['from=2026-10-01T25:00:00Z', /from is not an ISO date/],
  ];
  for (const [qs, re] of cases) {
    const log = [];
    const r = await get(capturingD1(db, log), `/api/metrics/dora?${qs}`);
    assert.equal(r.status, 400, `${qs}: ${r.text}`);
    assert.match(r.body.error, re, qs);
    const k = log.findIndex((s) => /mc\.period\./.test(s.sql));
    assert.ok(k >= 0, `${qs}: one knob read`);
    assert.deepEqual(log.slice(k + 1).map((s) => s.sql), [], `${qs}: a table read after the knob read`);
  }
  // The range-only params need a range; refused before any table read.
  for (const qs of ['series=day', 'format=csv', 'days=7&series=week']) {
    const log = [];
    const r = await get(capturingD1(db, log), `/api/metrics/dora?${qs}`);
    assert.equal(r.status, 400, qs);
    assert.match(r.body.error, /needs a from\/to range/, qs);
    assert.deepEqual(log.map((s) => s.sql).filter((s) => !/^PRAGMA/.test(s)), [], qs);
  }
  // `format=csv ` with a trailing space is trimmed and accepted.
  const ok = await get(capturingD1(db, []), `/api/metrics/dora?${WEEK}&format=csv%20`);
  assert.equal(ok.status, 200);
});

test('R4 outcomes, deploys and launches outside the range do not reach the numbers', { skip }, async () => {
  const { db, DB } = await openDb();
  const a = merge(db, { n: 10, at: '2026-10-05T00:00:00Z' });
  const b = merge(db, { n: 11, at: '2026-10-08T00:00:00Z' });
  outcome(db, a, 'reverted', '2026-10-10T00:00:00Z');
  outcome(db, b, 'reverted', '2026-11-05T00:00:00Z');
  deploy(db, 'abcdef1', '2026-10-07T00:00:00Z', { project: 'p1', verified_at: '2026-10-07T00:00:00Z', prs: [a] });
  deploy(db, 'abcdef2', '2026-11-03T00:00:00Z', { project: 'p1', verified_at: '2026-11-03T00:00:00Z', prs: [b] });
  launch(db, 'l-in', '2026-10-01T00:00:00Z', '2026-10-02T00:00:00Z');
  launch(db, 'l-before', '2026-09-01T00:00:00Z', '2026-09-20T00:00:00Z');
  launch(db, 'l-after', '2026-10-20T00:00:00Z', '2026-11-02T00:00:00Z');
  // A row at exactly `to` is out (exclusive upper bound) on each of these reads.
  const c = merge(db, { n: 12, at: '2026-10-09T00:00:00Z' });
  outcome(db, c, 'reverted', '2026-11-01T00:00:00Z');
  deploy(db, 'abcdef3', '2026-11-01T00:00:00Z', { project: 'p1', verified_at: '2026-11-01T00:00:00Z', prs: [b] });
  launch(db, 'l-at-to', '2026-10-25T00:00:00Z', '2026-11-01T00:00:00Z');
  const r = await get(DB, `/api/metrics/dora?${OCT}`);
  assert.equal(r.status, 200, r.text);
  assert.equal(r.body.totals.merged, 3);
  assert.equal(r.body.totals.bad, 1);
  assert.equal(r.body.totals.change_failure_rate, 0.3333);
  assert.equal(r.body.totals.departures, 1);
  assert.equal(r.body.totals.launch_lead_time.n, 1);
  assert.equal(r.body.totals.launch_lead_time.p50_s, 86400);
  // b merged inside the range and its departure came after `to`: the look-ahead
  // finds it, so b's clock stops at the deploy, and it is still no departure of
  // this range (the count above is 1).
  const rowB = r.body.projects[0].slowest.find((s) => s.pr === b);
  assert.equal(rowB.lead_end, 'deploy_verified');
  assert.equal(rowB.deployed_at, '2026-11-01T00:00:00Z', 'the earliest departure that carried it');
});

test('R4c a failure before `to` restored after it is restored, and the later rows reach no other figure', { skip }, async () => {
  const { db, DB } = await openDb();
  const a = merge(db, { n: 13, at: '2026-10-30T00:00:00Z' });
  outcome(db, a, 'reverted', '2026-10-31T12:00:00Z');
  // The restore is AT `to`; a later merge and a failed departure follow.
  merge(db, { n: 14, at: '2026-11-01T00:00:00Z' });
  merge(db, { n: 15, at: '2026-11-04T00:00:00Z' });
  deploy(db, 'abcdef4', '2026-11-01T06:00:00Z', { project: 'p1', verified_at: '2026-11-01T06:00:00Z', prs: [a] });
  db.prepare('INSERT INTO ledgers (kind, key, status, detail, created_at, updated_at) VALUES (?,?,?,?,?,?)')
    .run('deploy', 'o/r1@abcdef5', 'failed', JSON.stringify({ project: 'p1' }), '2026-11-02T00:00:00Z', '2026-11-02T00:00:00Z');
  // A repo with a failure and no later merge at all is still open.
  const x = merge(db, { repo: 'o/r9', n: 1, at: '2026-10-30T00:00:00Z', project: 'p9' });
  outcome(db, x, 'reverted', '2026-10-31T12:00:00Z', 'o/r9');
  for (const qs of ['', '&project=p1']) {
    const r = await get(DB, `/api/metrics/dora?${OCT}&series=day${qs}`);
    assert.equal(r.status, 200, r.text);
    const p1 = r.body.projects.find((p) => p.project === 'p1');
    assert.equal(p1.time_to_restore.unrestored, 0, qs);
    assert.equal(p1.time_to_restore.p50_s, 12 * 3600, qs);
    assert.equal(p1.merged, 1, 'the merges after `to` are not counted');
    assert.equal(p1.change_failure.rate, 1);
    assert.equal(p1.deployment_frequency.failed_departures, 0);
    assert.equal(r.body.totals.departures, 0);
    assert.equal(r.body.totals.failed_departures, 0);
    assert.equal(r.body.totals.merged, qs ? 1 : 2);
    assert.equal(r.body.series.merges.reduce((s, b) => s + (b.value || 0), 0), qs ? 1 : 2);
    assert.equal(r.body.series.time_to_restore_p50_s.find((b) => b.bucket === '2026-10-31').value, 12 * 3600);
    if (!qs) assert.equal(r.body.projects.find((p) => p.project === 'p9').time_to_restore.unrestored, 1);
  }
  const csv = await get(DB, `/api/metrics/dora?${OCT}&format=csv&project=p1`);
  const lines = csv.text.split('\r\n').filter((l) => l !== '');
  assert.equal(lines.length, 2, 'one merged PR, none of the later ones');
  assert.equal(lines[1].split(',')[DORA_CSV_COLUMNS.indexOf('deployed_at')], '2026-11-01T06:00:00Z');
});

test('R4d an artifact row last written after `to` still attributes its merge', { skip }, async () => {
  const { db, DB } = await openDb();
  const a = merge(db, { n: 16, at: '2026-10-30T00:00:00Z' });
  db.prepare("UPDATE job_artifacts SET updated_at='2026-11-20T00:00:00Z' WHERE artifact_ref=?").run(a);
  const r = await get(DB, `/api/metrics/dora?${OCT}`);
  assert.deepEqual(r.body.projects.map((p) => p.project), ['p1']);
  assert.equal(r.body.projects[0].slowest[0].lead_s, 3600);
  assert.equal(r.body.projects[0].slowest[0].lead_basis, 'job_created');
});

test('R4b an artifact 59 days before `from` still attributes; 61 days before does not', { skip }, async () => {
  const { db, DB } = await openDb();
  // Two repos, so the near one's repo -> project map cannot name the far one.
  merge(db, { repo: 'o/r3', n: 20, at: '2026-10-05T00:00:00Z', project: 'p-near', jobAt: '2026-08-03T00:00:00Z' });
  merge(db, { repo: 'o/r4', n: 21, at: '2026-10-05T00:00:00Z', project: 'p-far', jobAt: '2026-08-01T00:00:00Z' });
  const r = await get(DB, `/api/metrics/dora?${OCT}`);
  const names = r.body.projects.map((p) => p.project).sort((x, y) => String(x).localeCompare(String(y)));
  assert.deepEqual(names, [null, 'p-near']);
});

test('R5 series=day over 7 days: 7 buckets per metric, a day with no merge is null in all four', { skip }, async () => {
  const { db, DB } = await openDb();
  const a = merge(db, { n: 30, at: '2026-10-01T10:00:00Z' });
  merge(db, { n: 31, at: '2026-10-01T12:00:00Z' });
  merge(db, { n: 32, at: '2026-10-03T12:00:00Z' });
  outcome(db, a, 'reverted', '2026-10-02T00:00:00Z');
  const r = await get(DB, `/api/metrics/dora?${WEEK}&series=day`);
  assert.equal(r.status, 200, r.text);
  const s = r.body.series;
  assert.deepEqual(Object.keys(s).sort(), ['change_failure_rate', 'lead_time_p50_s', 'merges', 'time_to_restore_p50_s']);
  const days = ['2026-10-01', '2026-10-02', '2026-10-03', '2026-10-04', '2026-10-05', '2026-10-06', '2026-10-07'];
  for (const k of Object.keys(s)) assert.deepEqual(s[k].map((x) => x.bucket), days, k);
  assert.deepEqual(s.merges.map((x) => x.value), [2, null, 1, null, null, null, null]);
  assert.deepEqual(s.lead_time_p50_s.map((x) => x.value), [3600, null, 3600, null, null, null, null]);
  // CFR is failures recorded in the bucket / merges in the bucket: 10-02 has
  // a failure and no merge, so it is null, not Infinity and not 0.
  assert.deepEqual(s.change_failure_rate.map((x) => x.value), [0, null, 0, null, null, null, null]);
  // The failure at 10-02T00 is restored by the next merge into o/r1 (10-03T12).
  assert.deepEqual(s.time_to_restore_p50_s.map((x) => x.value), [null, 36 * 3600, null, null, null, null, null]);
});

test('R6 compare: the previous period read gives the previous totals, and doraDelta is their difference', { skip }, async () => {
  const { db, DB } = await openDb();
  for (const [n, at] of [[40, '2026-09-24T12:00:00Z'], [41, '2026-09-26T12:00:00Z'], [42, '2026-09-30T12:00:00Z'],
    [43, '2026-10-02T12:00:00Z'], [44, '2026-10-04T12:00:00Z']]) merge(db, { n, at });
  const cur = { from: '2026-10-01T00:00:00Z', to: '2026-10-08T00:00:00Z' };
  const prev = previousPeriod(cur);
  assert.deepEqual([prev.from, prev.to], ['2026-09-24T00:00:00Z', '2026-10-01T00:00:00Z']);
  const rc = await get(DB, `/api/metrics/dora?from=${cur.from}&to=${cur.to}`);
  const rp = await get(DB, `/api/metrics/dora?from=${prev.from}&to=${prev.to}`);
  assert.equal(rc.body.totals.merged, 2);
  assert.equal(rp.body.totals.merged, 3);
  assert.equal(doraDelta(rc.body.totals.merged, rp.body.totals.merged), -1);
  assert.equal(doraDelta(rc.body.totals.change_failure_rate, null), null);
});

test('R7 format=csv: the header, one row per in-range merge newest first, capped by mc.period.csv_row_cap', { skip }, async () => {
  const { db, DB } = await openDb();
  merge(db, { n: 50, at: '2026-09-30T12:00:00Z' });
  const a = merge(db, { n: 51, at: '2026-10-02T12:00:00Z' });
  const b = merge(db, { n: 52, at: '2026-10-03T12:00:00Z' });
  const c = merge(db, { n: 53, at: '2026-10-04T12:00:00Z' });
  const r = await get(DB, `/api/metrics/dora?${WEEK}&format=csv`);
  assert.equal(r.status, 200);
  assert.match(r.headers.get('content-type'), /^text\/csv/);
  assert.match(r.headers.get('content-disposition'), /dora-2026-10-01T00_00_00Z\.csv/);
  const lines = r.text.split('\r\n').filter((l) => l !== '');
  assert.equal(lines[0], DORA_CSV_COLUMNS.join(','));
  assert.deepEqual(DORA_CSV_COLUMNS, ['pr', 'repo', 'number', 'project', 'merged_at', 'deployed_at', 'lead_s',
    'lead_basis', 'lead_end', 'approval_to_merge_s', 'job_id', 'ticket_id']);
  assert.deepEqual(lines.slice(1).map((l) => l.split(',')[0]), [c, b, a]);
  const row = lines[1].split(',');
  assert.equal(row[DORA_CSV_COLUMNS.indexOf('lead_s')], '3600', 'raw seconds, not "1h"');
  assert.equal(row[DORA_CSV_COLUMNS.indexOf('project')], 'p1');
  setting(db, 'mc.period.csv_row_cap', '2');
  const capped = await get(DB, `/api/metrics/dora?${WEEK}&format=csv`);
  const cl = capped.text.split('\r\n').filter((l) => l !== '');
  assert.equal(cl.length, 4);
  assert.equal(cl[3], '# truncated at 2');
  // A project filter that leaves fewer rows than the cap still says the read
  // was cut: the merges read came back over the cap before the filter.
  const few = await get(DB, `/api/metrics/dora?${WEEK}&format=csv&project=p-none`);
  const fl = few.text.split('\r\n').filter((l) => l !== '');
  assert.deepEqual(fl, [DORA_CSV_COLUMNS.join(','), '# truncated at 2']);
});

test('R8 project=p1 on the range path keeps only p1', { skip }, async () => {
  const { db, DB } = await openDb();
  const a = merge(db, { n: 60, at: '2026-10-02T12:00:00Z', project: 'p1' });
  merge(db, { repo: 'o/r2', n: 61, at: '2026-10-03T12:00:00Z', project: 'p2' });
  const r = await get(DB, `/api/metrics/dora?${WEEK}&project=p1`);
  assert.equal(r.body.totals.merged, 1);
  assert.deepEqual(r.body.projects.map((p) => p.project), ['p1']);
  assert.deepEqual(prsOf(r.body), [a]);
  // Every project of the range is still named, so the console keeps its chips.
  assert.deepEqual(r.body.project_names, ['p1', 'p2']);
  assert.deepEqual((await get(DB, `/api/metrics/dora?${WEEK}`)).body.project_names, ['p1', 'p2']);
  const csv = await get(DB, `/api/metrics/dora?${WEEK}&project=p1&format=csv`);
  assert.equal(csv.text.split('\r\n').filter((l) => l !== '').length, 2);
});

test('R9 oldest is the earliest merged ledger created_at, in range or not', { skip }, async () => {
  const { db, DB } = await openDb();
  merge(db, { n: 70, at: '2026-03-01T08:00:00Z' });
  merge(db, { n: 71, at: '2026-10-02T12:00:00Z' });
  db.prepare("INSERT INTO ledgers (kind, key, status, created_at, updated_at) VALUES ('merge','x','parked','2025-01-01T00:00:00Z','2025-01-01T00:00:00Z')").run();
  const r = await get(DB, `/api/metrics/dora?${WEEK}`);
  assert.equal(r.body.oldest, '2026-03-01T08:00:00Z');
});

test('R10 a range read over mc.period.csv_row_cap names itself in gaps as PARTIAL; at the cap it does not', { skip }, async () => {
  for (const [count, want] of [[6, true], [5, false]]) {
    const { db, DB } = await openDb();
    setting(db, 'mc.period.csv_row_cap', '5');
    for (let i = 0; i < count; i++) {
      const at = new Date(Date.parse('2026-10-01T00:00:00Z') + i * 3600e3).toISOString().replace(/\.\d{3}Z$/, 'Z');
      merge(db, { n: 1000 + i, at, project: null });
    }
    const r = await get(DB, `/api/metrics/dora?${WEEK}`);
    assert.equal(r.status, 200, r.text);
    const gap = r.body.gaps.find((g) => g.metric === 'merges — PARTIAL');
    assert.equal(Boolean(gap), want, `${count} merges`);
    if (gap) assert.match(gap.missing, /5-row cap/);
    assert.notEqual(r.body.gaps[0].metric, 'merges — PARTIAL', 'gaps[0] stays the deploy gap');
  }
  // The launch read names the knob's cap, not the legacy 3000.
  const { db, DB } = await openDb();
  setting(db, 'mc.period.csv_row_cap', '1');
  launch(db, 'l-1', '2026-10-01T00:00:00Z', '2026-10-02T00:00:00Z');
  launch(db, 'l-2', '2026-10-01T00:00:00Z', '2026-10-03T00:00:00Z');
  const r = await get(DB, `/api/metrics/dora?${WEEK}`);
  const lg = r.body.gaps.filter((g) => /^launch lead time — PARTIAL/.test(g.metric));
  assert.equal(lg.length, 1);
  assert.match(lg[0].missing, /1-row cap/);
  assert.doesNotMatch(lg[0].missing, /3000/);
});

test('R11 `slowest` is the top mc.period.report_top_rows over all projects, not over 10 per project', { skip }, async () => {
  const { db, DB } = await openDb();
  // p1 holds the 12 slowest changes; p2 holds 3 fast ones.
  for (let i = 0; i < 12; i++) merge(db, { n: 100 + i, at: '2026-10-05T00:00:00Z', jobAt: `2026-10-0${i < 6 ? 1 : 2}T0${i % 6}:00:00Z` });
  for (let i = 0; i < 3; i++) merge(db, { repo: 'o/r2', n: 200 + i, at: '2026-10-05T00:00:00Z', project: 'p2' });
  setting(db, 'mc.period.report_top_rows', '12');
  const r = await get(DB, `/api/metrics/dora?${WEEK}`);
  assert.equal(r.body.slowest.length, 12);
  assert.ok(r.body.slowest.every((s) => s.project === 'p1'), 'the 11th and 12th are p1 too');
  assert.deepEqual(r.body.slowest.map((s) => s.lead_s), r.body.slowest.map((s) => s.lead_s).sort((x, y) => y - x));
  assert.equal('merged_ms' in r.body.slowest[0], false);
});

test('R12 a look-ahead over mc.period.csv_row_cap names itself in gaps, and the nearest rows are the ones kept', { skip }, async () => {
  const { db, DB } = await openDb();
  setting(db, 'mc.period.csv_row_cap', '2');
  const a = merge(db, { n: 300, at: '2026-10-02T00:00:00Z', project: null });
  outcome(db, a, 'reverted', '2026-10-07T00:00:00Z');
  for (let i = 0; i < 4; i++) merge(db, { n: 301 + i, at: `2026-10-${10 + i}T00:00:00Z`, project: null });
  const r = await get(DB, `/api/metrics/dora?${WEEK}`);
  assert.equal(r.body.projects[0].time_to_restore.p50_s, 3 * 86400, 'the first merge after `to`');
  const gap = r.body.gaps.find((g) => g.metric === 'time to restore after the period — PARTIAL');
  assert.ok(gap, 'the cut look-ahead is named');
  assert.match(gap.missing, /2-row cap/);
});

// ── S* / D1 the pure halves ───────────────────────────────────────────────

test('S1 doraSeries files each merge under the seriesParam label of its hour, day or Monday week', () => {
  const range = { from: '2026-10-01T05:00:00Z', to: '2026-10-20T00:00:00Z' };
  for (const series of ['hour', 'day', 'week']) {
    const { v } = seriesParam(new URLSearchParams(`series=${series}`), range, 2000);
    const changes = [];
    for (let ms = Date.parse(range.from); ms < Date.parse(range.to); ms += 1800e3) changes.push({ merged_ms: ms, lead_s: 1 });
    const s = doraSeries({ changes, failures: [], restores: [] }, v);
    assert.deepEqual(s.merges.map((x) => x.bucket), v.buckets, series);
    assert.equal(s.merges.reduce((n, x) => n + x.value, 0), changes.length, `${series}: every merge lands in a bucket`);
    assert.ok(s.merges.every((x) => x.value > 0), `${series}: no bucket is empty`);
  }
  const one = (series, iso, from, to) => {
    const { v } = seriesParam(new URLSearchParams(`series=${series}`), { from, to }, 2000);
    const s = doraSeries({ changes: [{ merged_ms: Date.parse(iso), lead_s: 1 }], failures: [], restores: [] }, v);
    return s.merges.filter((x) => x.value === 1).map((x) => x.bucket);
  };
  assert.deepEqual(one('week', '2026-10-04T23:00:00Z', '2026-09-28T00:00:00Z', '2026-10-12T00:00:00Z'), ['2026-09-28'], 'a Sunday is in the week of the Monday before');
  assert.deepEqual(one('week', '2026-10-05T00:00:00Z', '2026-09-28T00:00:00Z', '2026-10-12T00:00:00Z'), ['2026-10-05']);
  assert.deepEqual(one('day', '2026-10-05T23:59:59Z', '2026-10-04T00:00:00Z', '2026-10-07T00:00:00Z'), ['2026-10-05'], '23:59:59Z stays in its own day');
  assert.deepEqual(one('hour', '2026-10-05T13:59:59Z', '2026-10-05T12:00:00Z', '2026-10-05T15:00:00Z'), ['2026-10-05T13:00:00Z']);
  assert.deepEqual(one('day', '2026-10-03T12:00:00Z', '2026-10-04T00:00:00Z', '2026-10-07T00:00:00Z'), [], 'a row before the first bucket is in none');
});

const V = { series: 'day', buckets: ['2026-10-01', '2026-10-02', '2026-10-03'] };
const ch = (day, lead) => ({ merged_ms: Date.parse(`2026-10-${day}T12:00:00Z`), lead_s: lead });

test('S2 an empty bucket is null in every metric, never 0', () => {
  const s = doraSeries({ changes: [], failures: [], restores: [] }, V);
  for (const k of ['merges', 'lead_time_p50_s', 'change_failure_rate', 'time_to_restore_p50_s']) {
    assert.deepEqual(s[k], V.buckets.map((b) => ({ bucket: b, value: null })), k);
  }
});

test('S3 p50, rate and restore per bucket on hand-built detail', () => {
  const at = (d, h) => Date.parse(`2026-10-${d}T${h}:00:00Z`);
  const s = doraSeries({
    changes: [ch('01', 100), ch('01', 300), ch('01', 200), ch('01', null), ch('03', null)],
    failures: [{ key: 'x', at: at('01', '05') }, { key: 'x', at: at('01', '06') }, { key: 'y', at: at('01', '07') },
      { key: 'z', at: at('02', '01') }],
    restores: [{ key: 'x', at: at('01', '05'), ttr_s: 50 }, { key: 'y', at: at('01', '07'), ttr_s: 10 },
      { key: 'z', at: at('02', '01'), ttr_s: null }],
  }, V);
  assert.deepEqual(s.merges.map((x) => x.value), [4, null, 1]);
  assert.deepEqual(s.lead_time_p50_s.map((x) => x.value), [200, null, null], 'all-null lead is null; merges still count');
  assert.deepEqual(s.change_failure_rate.map((x) => x.value), [0.5, null, 0], 'distinct keys x,y over 4 merges');
  assert.deepEqual(s.time_to_restore_p50_s.map((x) => x.value), [10, null, null], 'an unrestored failure has no sample');
});

test('D1 computeDora carries detail only when asked', () => {
  const now = Date.parse('2026-10-10T00:00:00Z');
  const base = {
    days: 14, since: '2026-09-26T00:00:00Z', now,
    merges: [{ key: PR('o/r1', 1), status: 'merged', created_at: '2026-10-01T00:00:00Z' },
      { key: PR('o/r1', 2), status: 'merged', created_at: '2026-10-02T00:00:00Z' }],
    outcomes: [{ repo: 'o/r1', pr: PR('o/r1', 1), outcome: 'reverted', created_at: '2026-10-01T12:00:00Z' }],
  };
  const plain = computeDora(base);
  assert.equal('detail' in plain, false);
  const d = computeDora({ ...base, detail: true });
  assert.equal(d.detail.changes.length, d.totals.merged);
  assert.deepEqual(d.detail.failures, [{ key: PR('o/r1', 1), at: Date.parse('2026-10-01T12:00:00Z') }]);
  assert.deepEqual(d.detail.restores, [{ key: PR('o/r1', 1), at: Date.parse('2026-10-01T12:00:00Z'), ttr_s: 12 * 3600 }]);
  const { detail, ...rest } = d;
  assert.deepEqual(rest, plain, 'the rest of the payload is unchanged');
});

// ── X1 EXPLAIN at volume ──────────────────────────────────────────────────

test('X1 a 30-day range at live volume: every ranged read uses an index, no full SCAN, no CORRELATED', { skip }, async () => {
  const vol = await openVolumeDb();
  // A closed range with 10 days of rows after `to`, so the look-ahead reads rows.
  const range = `from=${encodeURIComponent(isoAgo(40 * 24))}&to=${encodeURIComponent(isoAgo(10 * 24))}`;
  const log = [];
  const r = await get(capturingD1(vol.db, log), `/api/metrics/dora?${range}&series=day`);
  assert.equal(r.status, 200, r.text.slice(0, 300));
  const want = [
    [/kind='merge' AND status='merged' AND created_at>=\?1 AND created_at<\?2/, /idx_ledgers_kind_status_created/],
    [/FROM job_artifacts a JOIN jobs j/, /idx_artifacts_kind_updated/],
    [/FROM outcome_metrics/, /idx_outcome_created/],
    [/kind='merge' AND status='merged' AND created_at>=\?1\s+ORDER BY created_at LIMIT \?2/, /idx_ledgers_kind_status_created \(kind=\? AND status=\? AND created_at>\?\)/],
    [/kind='deploy' AND status='verified' AND created_at>=\?1\s+ORDER BY created_at LIMIT \?2/, /idx_ledgers_kind_status_created \(kind=\? AND status=\? AND created_at>\?\)/],
    [/kind='deploy' AND created_at>=\?1 AND created_at<\?2/, /idx_ledgers_kind/],
    [/MIN\(first_spawn_at\)[\s\S]*first_spawn_at<\?2/, /idx_jobs_kind_spawn/],
    [/MIN\(created_at\) AS oldest/, /idx_ledgers_kind_status_created/],
  ];
  for (const [sqlRe, idxRe] of want) {
    const hit = log.find((s) => sqlRe.test(s.sql));
    assert.ok(hit, `no statement matched ${sqlRe}`);
    const lines = plan(vol.db, hit.sql, ...hit.binds);
    assert.deepEqual(fullScans(lines, ['ledgers', 'job_artifacts', 'jobs', 'outcome_metrics', 'a', 'j']), [], lines.join(' | '));
    assert.ok(!lines.some((l) => /CORRELATED/.test(l)), lines.join(' | '));
    assert.ok(lines.some((l) => idxRe.test(l)), `${idxRe}: ${lines.join(' | ')}`);
    if (/LIMIT \?2/.test(hit.sql) && /FROM ledgers/.test(hit.sql)) {
      assert.ok(!lines.some((l) => /TEMP B-TREE/.test(l)), `the look-ahead stops at its LIMIT, no sort: ${lines.join(' | ')}`);
    }
  }
});
