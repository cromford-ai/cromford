// BH-11153: D1 refuses a LIKE or GLOB pattern over 50 bytes. The minute test
// of the change-marks check was a 68-byte GLOB, so on the hub every check for
// a PR with a wake row answered 503 "LIKE or GLOB pattern too complex", and the
// log search could bind a pattern of any length. node:sqlite has no setLimit,
// so these tests pin the SQL text and the equal results instead.
//
//   C1  the check route through the REAL worker.fetch: a pr wake with a minute
//       bucket and an issue wake 'nudge:untriaged-9000' -> 200, due, mark = the
//       max id, settled 1; after the commit -> quiet
//   C2  the shipped minute CASE (cut from PR_MARKS_SQL) and the old 68-byte
//       GLOB agree on every minute value the writers make, and the near misses;
//       no GLOB/LIKE literal in PR_MARKS_SQL or ISSUE_MARKS_SQL is over 50 bytes
//   C3  both statements test length(minute) = 20
//   S1  searchParam: the bound pattern %<escaped q>% is at most 50 UTF-8 bytes,
//       else {err}; GET /api/jobs and GET /api/lane-runs answer 400 that names q
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { PR_MARKS_SQL, ISSUE_MARKS_SQL } from '../src/routes/unblock-change-marks.js';
import { searchParam, D1_LIKE_PATTERN_MAX_BYTES } from '../src/lib/log-query.js';

const SECRET = 'test-secret-fixture-11153';
const NOW = Date.now();  // determinism: ok the single anchor; every seeded time is an offset from it
const isoAgo = (s) => new Date(NOW - s * 1000).toISOString().replace(/\.\d{3}Z$/, 'Z');
const minuteAgo = (s) => isoAgo(s).slice(0, 16) + ':00Z';
const REPO = 'example-org/cromford';
const H1 = 'a'.repeat(40);
const bytes = (s) => new TextEncoder().encode(s).length;

// The pre-BH-11153 test, verbatim: the reference for "the same rows".
const OLD_CASE = "CASE WHEN minute GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:00Z' THEN minute END";
// The shipped test, cut from the statement itself (not a copy).
const shippedCase = (sql) => {
  const m = sql.match(/MAX\((CASE WHEN .*? END)\) AS minute/s);
  assert.ok(m, 'PR_MARKS_SQL has a MAX(CASE ... END) AS minute');
  return m[1];
};

async function fresh(t) {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  return o;
}
function post(DB, path, body) {
  return worker.fetch(new Request(`https://jobs.test${path}`, {
    method: 'POST',
    headers: { authorization: `Bearer ${SECRET}`, 'content-type': 'application/json' },
    body: JSON.stringify(body),
  }), { DB, HARNESS_SECRET: SECRET }).then(async (res) => ({ status: res.status, body: await res.json().catch(() => null) }));
}
function get(DB, path) {
  return worker.fetch(new Request(`https://jobs.test${path}`, {
    headers: { authorization: `Bearer ${SECRET}` },
  }), { DB, HARNESS_SECRET: SECRET }).then(async (res) => ({ status: res.status, body: await res.json().catch(() => null) }));
}
function wake(db, { kind, key, minute, ago }) {
  return Number(db.prepare('INSERT INTO wakes (repo, kind, key, event, minute, at) VALUES (?,?,?,?,?,?)')
    .run(REPO, kind, String(key), 'x', minute, isoAgo(ago)).lastInsertRowid);
}

test('C1 a minute-bucket wake and a nudge wake: 200, due, max id, settled; then quiet', async (t) => {
  const o = await fresh(t); if (!o) return;
  const prId = wake(o.db, { kind: 'pr', key: 41, minute: minuteAgo(120), ago: 120 });
  const nudgeId = wake(o.db, { kind: 'issue', key: 9000, minute: 'nudge:untriaged-9000', ago: 60 });
  assert.ok(nudgeId > prId);
  const items = [{ pr: 41, head: H1, issue: 9000 }];
  const r = await post(o.DB, '/api/unblock/change-marks/check', { repo: REPO, site: 'review', backstop_s: 3600, items });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  const it = r.body.items[0];
  assert.deepEqual([it.pr, it.due, it.mark, it.settled], [41, true, nudgeId, 1]);
  const c = await post(o.DB, '/api/unblock/change-marks/commit',
    { repo: REPO, site: 'review', items: [{ pr: 41, head: H1, mark: it.mark, settled: it.settled, fields: {} }] });
  assert.equal(c.status, 200);
  assert.equal(c.body.stored, 1);
  const r2 = await post(o.DB, '/api/unblock/change-marks/check', { repo: REPO, site: 'review', backstop_s: 3600, items });
  assert.equal(r2.status, 200);
  assert.deepEqual([r2.body.items[0].due, r2.body.items[0].reason], [false, 'quiet']);
});

test('C2 the shipped minute test and the old GLOB agree; no literal over 50 bytes', async (t) => {
  const o = await fresh(t); if (!o) return;
  const NEW_CASE = shippedCase(PR_MARKS_SQL);
  assert.equal(shippedCase(ISSUE_MARKS_SQL), NEW_CASE);
  const cases = [
    // writers: webhooks.js / board-webhooks.js minute buckets
    ['2026-11-30T21:15:00Z', true], ['1999-01-01T00:00:00Z', true], [minuteAgo(0), true],
    // nudge writer (wakes.js): 'nudge:'||dedupe, also at 20 bytes
    ['nudge:untriaged-9000', false], ['nudge:x', false], ['nudge:untriage-x:00Z', false],
    // near misses
    ['lane:lead-review', false], ['2026-11-30T21:15:30Z', false], ['2026-11-30T21:15:00Z ', false],
    ['2026-11-30T21:15:00:00Z', false], ['20261-11-30T21:15:00Z', false], ['2026-11-30T21:1:00Z', false],
    ['', false], [null, false],
  ];
  const stmt = o.db.prepare(`SELECT ${OLD_CASE.replaceAll('minute', '?1')} AS a, ${NEW_CASE.replaceAll('minute', '?1')} AS b`);
  for (const [minute, want] of cases) {
    const row = stmt.get(minute);
    assert.equal(row.a, row.b, `old and new disagree on ${JSON.stringify(minute)}`);
    assert.equal(row.b !== null, want, `minute ${JSON.stringify(minute)}`);
  }
  for (const sql of [PR_MARKS_SQL, ISSUE_MARKS_SQL]) {
    const lits = [...sql.matchAll(/\b(?:LIKE|GLOB)\s+'((?:[^']|'')*)'/gi)].map((m) => m[1]);
    assert.ok(lits.length >= 1, 'the statement keeps a GLOB');
    for (const l of lits) assert.ok(bytes(l) <= D1_LIKE_PATTERN_MAX_BYTES, `${bytes(l)}-byte pattern: ${l}`);
  }
});

test('C3 both marks statements test length(minute) = 20', () => {
  for (const sql of [PR_MARKS_SQL, ISSUE_MARKS_SQL]) assert.match(sql, /length\(minute\) = 20 AND minute GLOB/);
});

const sp = (q) => new URLSearchParams({ q });
test('S1 searchParam bounds the bound pattern at 50 UTF-8 bytes', () => {
  assert.deepEqual(searchParam(sp('a'.repeat(48))), { v: `%${'a'.repeat(48)}%` });
  assert.match(searchParam(sp('a'.repeat(49))).err, /^q is too long: at most 48 bytes/);
  // the escape doubles % _ and \ (17 % = 34 escaped + 2 = 36)
  assert.ok(searchParam(sp('%'.repeat(17))).v);
  assert.ok(searchParam(sp('%'.repeat(24))).v, '24 % = 48 escaped + 2 = 50 bytes');
  assert.ok(searchParam(sp('%'.repeat(25))).err, '25 % = 52 bytes');
  assert.ok(searchParam(sp('_'.repeat(25))).err);
  // multibyte: 16 three-byte chars = 48 + 2
  assert.ok(searchParam(sp('€'.repeat(16))).v);
  assert.ok(searchParam(sp('€'.repeat(17))).err);
  // trim first: white space around a 48-byte q is not counted
  assert.ok(searchParam(sp(`  ${'a'.repeat(48)}  `)).v);
  assert.deepEqual(searchParam(sp('')), { v: null });
});

test('S1 GET /api/jobs and /api/lane-runs: a q over 48 bytes is a 400 naming q; 48 is a 200', async (t) => {
  const o = await fresh(t); if (!o) return;
  const WEEK = 'from=2026-10-01T00:00:00Z&to=2026-10-08T00:00:00Z';
  for (const route of ['/api/jobs', '/api/lane-runs']) {
    const r = await get(o.DB, `${route}?${WEEK}&q=${encodeURIComponent('a'.repeat(49))}`);
    assert.equal(r.status, 400, `${route}: ${JSON.stringify(r.body)}`);
    assert.match(r.body.error, /^q is too long/);
    const r2 = await get(o.DB, `${route}?${WEEK}&q=${encodeURIComponent('a'.repeat(48))}`);
    assert.equal(r2.status, 200, `${route}: ${JSON.stringify(r2.body)}`);
  }
});
