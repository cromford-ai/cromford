// BH-11921: GET /api/metrics/dora?ticket_to_merge=1 answers ticket created to
// merge (p50, p90, n) per project, from jobs.issue_created_at to the merge row
// of the ledger. Without the parameter the route runs the same 7 reads and
// answers the same body.
//
//   T2  exact p50, p90 and n per project; no merge gives null, null, 0
//   W1  each merge that cannot be measured lands in unmeasured_n
//   W2  7 reads without the parameter, 8 with it
//   W3  a failed read leaves the key out and names itself in `gaps`
//   W4  EXPLAIN QUERY PLAN at the live row counts: every table by its index
// The period path (?from=&to=, lib/dora-period.js) answers the same parameter:
//   W5  only merges in [from, to) are samples; ?project= narrows them
//   W6  no parameter or format=csv: no extra read and the same answer
//   W7  a failed read and a read over mc.period.csv_row_cap name themselves
//   W8  EXPLAIN QUERY PLAN of the range form at the live row counts
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { openVolumeDb, capturingD1, plan, fullScans, isoAgo } from './lib/d1-volume.bh-6727.js';

const SECRET = 'fixture-secret';
const HOUR = 3600e3;
const NOW = Math.floor(Date.now() / HOUR) * HOUR; // determinism: ok the route reads the real clock; every fixture is an offset from this anchor
const ago = (h) => new Date(NOW - h * HOUR).toISOString().replace(/\.\d{3}Z$/, 'Z');
const PR = (repo, n) => `https://github.com/o/${repo}/pull/${n}`;

const probe = await openDb();
const skip = !probe;

function seeder(db) {
  const job = db.prepare(`INSERT INTO jobs (id, project, ticket_id, kind, box, stage, status, created_at, updated_at, issue_created_at)
                          VALUES (?, ?, ?, ?, 'b', 'done', 'done', ?, ?, ?)`);
  const art = db.prepare(`INSERT INTO job_artifacts (job_id, artifact_kind, artifact_ref, created_at, updated_at) VALUES (?, 'pr_url', ?, ?, ?)`);
  const merge = db.prepare(`INSERT INTO ledgers (kind, key, status, created_at, updated_at) VALUES ('merge', ?, 'merged', ?, ?)`);
  return {
    // one job: kind, the hour it was registered, the hour the ticket was filed
    job: (id, project, ticket, { kind = 'build', at = 5, issued = null, pr = null } = {}) => {
      job.run(id, project, ticket, kind, ago(at), ago(at), typeof issued === 'number' ? ago(issued) : issued);
      if (pr) art.run(id, pr, ago(at), ago(at));
    },
    merge: (pr, h) => merge.run(pr, ago(h), ago(h)),
  };
}

async function get(db, path, wrap = (x) => x) {
  const log = [];
  const DB = wrap(capturingD1(db, log));
  const res = await worker.fetch(new Request(`https://jobs.test${path}`, {
    headers: { authorization: `Bearer ${SECRET}` },
  }), { DB, HARNESS_SECRET: SECRET });
  assert.equal(res.status, 200, `${path} answered ${res.status}`);
  const text = await res.text();
  const csv = /[?&]format=csv/.test(path);
  return { text, body: csv ? null : JSON.parse(text), reads: log.filter((r) => /^\s*(SELECT|WITH)\b/i.test(r.sql)) };
}
// D1 with one read that throws: the ticket-to-merge one.
const failing = (DB) => ({
  ...DB,
  prepare(sql) {
    const st = DB.prepare(sql);
    if (!/first_job_at/.test(sql)) return st;
    return { bind() { return this; }, async all() { throw new Error('D1_ERROR: fixture overload'); } };
  },
});
const of = (body, p) => body.projects.find((x) => x.project === p);
const nums = (m) => m && { p50_s: m.p50_s, p90_s: m.p90_s, n: m.n, unmeasured_n: m.unmeasured_n };

test('T2: exact p50, p90 and n per project, and null for a project with no merge', { skip }, async () => {
  const { db } = await openDb();
  const s = seeder(db);
  // alpha: 10 tickets, each merged 2 h ago, filed 1..10 hours before the merge.
  for (let i = 1; i <= 10; i += 1) {
    s.job(`a${i}`, 'alpha', `A-${i}`, { at: 2.5, issued: 2 + i, pr: PR('alpha', i) });
    s.merge(PR('alpha', i), 2);
  }
  // bravo: one ticket, 48 h. A merge from before the window is not a sample.
  s.job('b1', 'bravo', 'B-1', { issued: 51, pr: PR('bravo', 1) });
  s.merge(PR('bravo', 1), 3);
  s.job('b2', 'bravo', 'B-2', { at: 90, issued: 500, pr: PR('bravo', 2) });
  s.merge(PR('bravo', 2), 80);
  // charlie: a launched build and no merge.
  db.prepare(`INSERT INTO jobs (id, project, ticket_id, kind, box, stage, status, created_at, updated_at, issue_created_at, first_spawn_at)
              VALUES ('c1', 'charlie', 'C-1', 'build', 'b', 'build', 'running', ?, ?, ?, ?)`).run(ago(3), ago(3), ago(6), ago(3));

  const { body } = await get(db, '/api/metrics/dora?days=1&ticket_to_merge=1');
  assert.deepEqual(nums(of(body, 'alpha').ticket_to_merge), { p50_s: 5 * 3600, p90_s: 9 * 3600, n: 10, unmeasured_n: 0 });
  assert.deepEqual(nums(of(body, 'bravo').ticket_to_merge), { p50_s: 48 * 3600, p90_s: 48 * 3600, n: 1, unmeasured_n: 0 });
  assert.deepEqual(nums(of(body, 'charlie').ticket_to_merge), { p50_s: null, p90_s: null, n: 0, unmeasured_n: 0 });
  assert.deepEqual(nums(body.totals.ticket_to_merge), { p50_s: 6 * 3600, p90_s: 10 * 3600, n: 11, unmeasured_n: 0 });
  assert.match(of(body, 'alpha').ticket_to_merge.basis, /issue created/);
  assert.match(of(body, 'alpha').ticket_to_merge.evidence, /jobs\.issue_created_at/);
});

test('W1: what cannot be measured is counted in unmeasured_n, never in the median', { skip }, async () => {
  const { db } = await openDb();
  const s = seeder(db);
  // 1: a review job on the PR is older and names another ticket: it is skipped.
  s.job('w-rev', 'alpha', 'A-99', { kind: 'review', at: 30, issued: 400, pr: PR('alpha', 1) });
  s.job('w-revv', 'alpha', 'A-98', { kind: 'review-verdict', at: 31, issued: 400, pr: PR('alpha', 1) });
  s.job('w1', 'alpha', 'A-1', { at: 5, issued: 12, pr: PR('alpha', 1) });
  s.merge(PR('alpha', 1), 2);
  // 2: a rebuild opened a second job on the PR. The first job's ticket decides,
  // and the stamp is the earliest one of the ticket, on any of its jobs.
  s.job('w2a', 'alpha', 'A-2', { at: 9, issued: null, pr: PR('alpha', 2) });
  s.job('w2b', 'alpha', 'A-77', { at: 4, issued: 300, pr: PR('alpha', 2) });
  s.job('w2c', 'alpha', 'A-2', { at: 20, issued: 22 });
  s.merge(PR('alpha', 2), 2);
  // 3: no stamp on any job of the ticket. 4: filed after the merge. 5: not a time.
  s.job('w3', 'alpha', 'A-3', { pr: PR('alpha', 3) }); s.merge(PR('alpha', 3), 2);
  s.job('w4', 'alpha', 'A-4', { issued: 1, pr: PR('alpha', 4) }); s.merge(PR('alpha', 4), 2);
  s.job('w5', 'alpha', 'A-5', { issued: 'not-a-time', pr: PR('alpha', 5) }); s.merge(PR('alpha', 5), 2);
  // 6: a merge no job carries belongs to no project: the total counts it.
  s.merge(PR('alpha', 6), 2);

  const { body } = await get(db, '/api/metrics/dora?days=1&ticket_to_merge=1');
  assert.deepEqual(nums(of(body, 'alpha').ticket_to_merge), { p50_s: 10 * 3600, p90_s: 20 * 3600, n: 2, unmeasured_n: 3 });
  assert.deepEqual(nums(body.totals.ticket_to_merge), { p50_s: 10 * 3600, p90_s: 20 * 3600, n: 2, unmeasured_n: 4 });
});

test('W1: a project whose job the older reads no longer attribute still appears', { skip }, async () => {
  const { db } = await openDb();
  const s = seeder(db);
  // The attribution read looks 60 days back; this job is 100 days old.
  s.job('d1', 'delta', 'D-1', { at: 2400, issued: 2402, pr: PR('delta', 1) });
  s.merge(PR('delta', 1), 2);
  const { body } = await get(db, '/api/metrics/dora?days=1&ticket_to_merge=1');
  assert.deepEqual(nums(of(body, 'delta').ticket_to_merge), { p50_s: 2400 * 3600, p90_s: 2400 * 3600, n: 1, unmeasured_n: 0 });
});

test('W1: ?project= narrows the total too', { skip }, async () => {
  const { db } = await openDb();
  const s = seeder(db);
  for (const [p, h] of [['alpha', 3], ['bravo', 10]]) {
    s.job(`${p}1`, p, 'X-1', { issued: 2 + h, pr: PR(p, 1) });
    s.merge(PR(p, 1), 2);
  }
  const { body } = await get(db, '/api/metrics/dora?days=1&ticket_to_merge=1&project=bravo');
  assert.deepEqual(body.projects.map((p) => p.project), ['bravo']);
  assert.deepEqual(nums(body.totals.ticket_to_merge), { p50_s: 36000, p90_s: 36000, n: 1, unmeasured_n: 0 });
});

test('W2: 7 reads and the same body without the parameter, 8 reads with it', { skip }, async () => {
  const { db } = await openDb();
  const s = seeder(db);
  s.job('p1', 'alpha', 'A-1', { issued: 8, pr: PR('alpha', 1) });
  s.merge(PR('alpha', 1), 2);
  const off = await get(db, '/api/metrics/dora?days=1');
  const zero = await get(db, '/api/metrics/dora?days=1&ticket_to_merge=0');
  const on = await get(db, '/api/metrics/dora?days=1&ticket_to_merge=1');
  assert.equal(off.reads.length, 7);
  assert.equal(zero.reads.length, 7);
  assert.equal(on.reads.length, 8);
  assert.equal(JSON.stringify(off.body).includes('ticket_to_merge'), false);
  // With the new key taken out, the two answers are the same document.
  const strip = JSON.parse(JSON.stringify(on.body));
  for (const p of strip.projects) delete p.ticket_to_merge;
  delete strip.totals.ticket_to_merge;
  for (const b of [strip, off.body]) { delete b.as_of; delete b.window.since; }
  assert.deepEqual(strip, off.body);
});

test('W3: a read that fails leaves the key out and adds one gap', { skip }, async () => {
  const { db } = await openDb();
  const s = seeder(db);
  s.job('p1', 'alpha', 'A-1', { issued: 8, pr: PR('alpha', 1) });
  s.merge(PR('alpha', 1), 2);
  const { body } = await get(db, '/api/metrics/dora?days=1&ticket_to_merge=1', failing);
  assert.equal('ticket_to_merge' in of(body, 'alpha'), false);
  assert.equal('ticket_to_merge' in body.totals, false);
  assert.equal(of(body, 'alpha').merged, 1, 'the other reads still answer');
  const gaps = body.gaps.filter((g) => /^ticket to merge/.test(g.metric));
  assert.equal(gaps.length, 1);
  assert.match(gaps[0].why, /fixture overload/);
  assert.match(body.gaps[0].metric, /^lead time/, 'the console reads gaps[0] as the deploy gap');
});

test('W4: the read uses an index on every table at the live row counts', { skip }, async (t) => {
  const vol = await openVolumeDb();
  const { reads, body } = await get(vol.db, '/api/metrics/dora?days=1&ticket_to_merge=1');
  const hit = reads.filter((r) => /first_job_at/.test(r.sql));
  assert.equal(hit.length, 1);
  const lines = plan(vol.db, hit[0].sql, ...hit[0].binds);
  t.diagnostic(`EXPLAIN QUERY PLAN:\n${lines.join('\n')}`);
  const text = lines.join(' | ');
  assert.deepEqual(lines.filter((l) => /\bSCAN (ledgers|job_artifacts|jobs|l|a|j|j2)\b/.test(l)), [], text);
  assert.ok(lines.some((l) => /idx_ledgers_kind_status_created/.test(l)), text);
  assert.ok(lines.some((l) => /idx_artifacts_ref/.test(l)), text);
  assert.ok(lines.some((l) => /idx_jobs_project_ticket/.test(l)), text);
  assert.ok(lines.some((l) => /sqlite_autoindex_jobs_1/.test(l)), text);
  assert.ok(body.totals.ticket_to_merge.n > 0, 'the volume fixture has measured merges');
});

// ── the period path ───────────────────────────────────────────────────────

const RANGE = `from=${ago(48)}&to=${ago(24)}`;
const ttmReads = (reads) => reads.filter((r) => /first_job_at/.test(r.sql));

// alpha merges at `from` (2 h), inside (4 h) and at `to` (100 h); bravo merges
// inside (30 h, filed before `from`), one hour before `from` and after `to`.
function seedRange(db) {
  const s = seeder(db);
  const one = (id, project, n, mergedAt, span) => {
    s.job(id, project, `T-${id}`, { at: mergedAt + 1, issued: mergedAt + span, pr: PR(project, n) });
    s.merge(PR(project, n), mergedAt);
  };
  one('r1', 'alpha', 1, 48, 2);
  one('r2', 'alpha', 2, 36, 4);
  one('r3', 'alpha', 3, 24, 100);
  one('r4', 'bravo', 1, 30, 30);
  one('r5', 'bravo', 2, 49, 200);
  one('r6', 'bravo', 3, 5, 300);
}

test('W5: a range counts a merge at `from`, not one at `to` or after it', { skip }, async () => {
  const { db } = await openDb();
  seedRange(db);
  const { body } = await get(db, `/api/metrics/dora?${RANGE}&ticket_to_merge=1`);
  assert.deepEqual(nums(of(body, 'alpha').ticket_to_merge), { p50_s: 2 * 3600, p90_s: 4 * 3600, n: 2, unmeasured_n: 0 });
  assert.deepEqual(nums(of(body, 'bravo').ticket_to_merge), { p50_s: 30 * 3600, p90_s: 30 * 3600, n: 1, unmeasured_n: 0 });
  assert.deepEqual(nums(body.totals.ticket_to_merge), { p50_s: 4 * 3600, p90_s: 30 * 3600, n: 3, unmeasured_n: 0 });

  const one = await get(db, `/api/metrics/dora?${RANGE}&ticket_to_merge=1&project=bravo`);
  assert.deepEqual(one.body.projects.map((p) => p.project), ['bravo']);
  assert.deepEqual(nums(one.body.totals.ticket_to_merge), { p50_s: 30 * 3600, p90_s: 30 * 3600, n: 1, unmeasured_n: 0 });
  assert.deepEqual(one.body.project_names, ['alpha', 'bravo'], 'the project chips still name every project');
});

test('W6: a range without the parameter, and a CSV with it, run no extra read', { skip }, async () => {
  const { db } = await openDb();
  seedRange(db);
  const url = `/api/metrics/dora?${RANGE}`;
  const off = await get(db, url);
  const zero = await get(db, `${url}&ticket_to_merge=0`);
  const on = await get(db, `${url}&ticket_to_merge=1`);
  assert.equal(ttmReads(off.reads).length, 0);
  assert.equal(ttmReads(zero.reads).length, 0);
  assert.equal(off.text.includes('ticket_to_merge'), false);
  assert.equal(ttmReads(on.reads).length, 1);
  assert.equal(on.reads.length, off.reads.length + 1);
  const strip = JSON.parse(on.text);
  for (const p of strip.projects) delete p.ticket_to_merge;
  delete strip.totals.ticket_to_merge;
  for (const b of [strip, off.body]) delete b.as_of;
  assert.deepEqual(strip, off.body);

  const csvOff = await get(db, `${url}&format=csv`);
  const csvOn = await get(db, `${url}&format=csv&ticket_to_merge=1`);
  assert.equal(ttmReads(csvOn.reads).length, 0);
  assert.equal(csvOn.reads.length, csvOff.reads.length);
  assert.equal(csvOn.text, csvOff.text);
  assert.match(csvOn.text, /^pr,repo,number,/);
});

test('W7: on a range a failed read and a capped read each add one gap', { skip }, async () => {
  const { db } = await openDb();
  seedRange(db);
  const url = `/api/metrics/dora?${RANGE}&ticket_to_merge=1`;
  const gapsOf = (body) => body.gaps.filter((g) => /^ticket to merge/.test(g.metric));

  const { body: bad } = await get(db, url, failing);
  assert.equal('ticket_to_merge' in of(bad, 'alpha'), false);
  assert.equal('ticket_to_merge' in bad.totals, false);
  assert.equal(of(bad, 'alpha').merged, 2, 'the other reads still answer');
  assert.equal(gapsOf(bad).length, 1);
  assert.match(gapsOf(bad)[0].why, /fixture overload/);
  assert.match(bad.gaps[0].metric, /^lead time/, 'the console reads gaps[0] as the deploy gap');

  // 3 merges in the range. A cap of 3 is not over; a cap of 1 reads the 2
  // newest (36 h and 30 h ago) and drops the one at `from`.
  const cap = (v) => db.prepare(`INSERT INTO settings (key, value, note, actor, updated_at) VALUES ('mc.period.csv_row_cap', ?, 'fixture', 'fixture', ?)
                                 ON CONFLICT(key) DO UPDATE SET value=excluded.value`).run(v, ago(1));
  cap('3');
  assert.deepEqual(gapsOf((await get(db, url)).body), []);
  cap('1');
  const { body: cut } = await get(db, url);
  assert.equal(gapsOf(cut).length, 1);
  assert.match(gapsOf(cut)[0].metric, /PARTIAL/);
  assert.match(gapsOf(cut)[0].missing, /1-row cap/);
  assert.deepEqual(nums(cut.totals.ticket_to_merge), { p50_s: 4 * 3600, p90_s: 30 * 3600, n: 2, unmeasured_n: 0 });
  assert.match(cut.gaps[0].metric, /^lead time/);
});

test('W8: the range form uses the same indexes at the live row counts', { skip }, async (t) => {
  const vol = await openVolumeDb();
  const { reads, body } = await get(vol.db, `/api/metrics/dora?from=${isoAgo(48)}&to=${isoAgo(24)}&ticket_to_merge=1`);
  const hit = ttmReads(reads);
  assert.equal(hit.length, 1);
  const lines = plan(vol.db, hit[0].sql, ...hit[0].binds);
  t.diagnostic(`EXPLAIN QUERY PLAN:\n${lines.join('\n')}`);
  const text = lines.join(' | ');
  // `SCAN l` is the capped subquery itself, so only the inner tables count.
  assert.deepEqual(fullScans(lines, ['ledgers', 'job_artifacts', 'jobs', 'a', 'j', 't']), [], text);
  assert.doesNotMatch(text, /CORRELATED/);
  assert.match(text, /SEARCH ledgers USING (COVERING )?INDEX idx_ledgers_kind_status_created \(kind=\? AND status=\? AND created_at>\? AND created_at<\?\)/);
  for (const ix of [/idx_artifacts_ref/, /idx_jobs_project_ticket/, /sqlite_autoindex_jobs_1/]) assert.match(text, ix);
  assert.ok(body.totals.ticket_to_merge.n > 0, 'the volume fixture has measured merges in the range');
});
