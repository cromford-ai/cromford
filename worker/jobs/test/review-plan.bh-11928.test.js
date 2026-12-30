// BH-11928: review_plan and /api/review-plan*. Driven through the REAL
// worker.fetch over the REAL composed schema (the node:sqlite D1 shim).
//
//   W1  a post creates one row per lens plus the router row, with reason and rule
//   W2  a repeat creates none and keeps a done and a running row; a later high
//       tier still raises vendor_required on them
//   W3  two claims, one wins; an old running row is claimable; transient gives
//       the attempt back; a result with an old runs value is refused
//   W4  the same diff_fp carries; an empty fp does not; a new head supersedes
//       the open rows of older heads, and never those of a newer head
//   W5  every readiness case
//   W6  the seeds equal the TSV and the fallbacks; review-access has a rung of
//       another vendor; an operator's removed route is not put back
//   W7  EXPLAIN QUERY PLAN at 20 000 rows: each query uses its named index
//   W8  retention deletes a row past the window and keeps a newer one
//   W9  verdicts.block_class round-trips and is refused on MERGE or a bad word
//   W10 every route without the bearer is 401
//   W11 context answers mode, rules, tier and author
//   W12 owed lists what a tick may retry, and what is exhausted
//   W13 bad inputs are 400 by field name and write nothing
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { jobsSchemaSql } from './lib/jobs-schema.js';
import { RULES } from '../src/routes/retention.js';

const SECRET = 'test-secret-fixture';
const LEAD = 'lead-token-fixture';
const REPO = 'a/b';
const M = () => import('../src/routes/review-plan.js');
const TSV = new URL('../../../catalog/review-specialists.tsv', import.meta.url);

const sha = (n) => n.toString(16).padStart(40, '0');
const H1 = sha(0xa1);
const H2 = sha(0xa2);
const FP = 'f'.repeat(64);
const iso = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, 'Z');

const call = (DB, path, { method = 'GET', body, auth = true } = {}) => {
  const headers = { 'content-type': 'application/json', 'x-lead-verdict-token': LEAD };
  if (auth) headers.authorization = `Bearer ${SECRET}`;
  const req = new Request(`https://jobs.test${path}`, { method, headers, body: body === undefined ? undefined : JSON.stringify(body) });
  return worker.fetch(req, { DB, HARNESS_SECRET: SECRET, LEAD_VERDICT_TOKEN: LEAD })
    .then(async (res) => ({ status: res.status, body: await res.json().catch(() => null) }));
};
const post = (DB, path, body) => call(DB, path, { method: 'POST', body });
const setting = (db, key, value) => db.prepare(
  "INSERT INTO settings (key,value,note,actor,updated_at) VALUES (?,?,'t','test','2026-12-28T00:00:00Z') ON CONFLICT(key) DO UPDATE SET value=excluded.value",
).run(key, String(value));

const ACCESS = { lens: 'access', trigger_rule: 'perm-path', reason: 'a permission file changed: src/x.ts' };
const planBody = (over = {}) => ({
  repo: REPO, pr: 7, head_sha: H1, project: 'p1', mode: 'enforce', diff_fp: FP,
  author_vendor: 'anthropic', vendor_required: 0,
  router: { status: 'done', reason: '1 lens planned' }, lenses: [ACCESS], ...over,
});
const plan = async (DB, over) => {
  const r = await post(DB, '/api/review-plan', planBody(over));
  assert.equal(r.status, 200, JSON.stringify(r.body));
  return r.body.rows;
};
const key = (over = {}) => ({ repo: REPO, pr: 7, head_sha: H1, lens: 'access', ...over });
const claim = (DB, over) => post(DB, '/api/review-plan/claim', key(over));
const result = (DB, over) => post(DB, '/api/review-plan/result', { ...key(), ...over });
const finish = async (DB, over = {}, k = {}) => {
  const c = await claim(DB, k);
  assert.equal(c.status, 200, JSON.stringify(c.body));
  const r = await result(DB, { ...k, runs: c.body.row.runs, outcome: 'done', verdict: 'MERGE', reviewer_vendor: 'anthropic', ...over });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  return r.body.row;
};
const rowOf = (db, lens = 'access', head = H1) =>
  db.prepare('SELECT * FROM review_plan WHERE repo=? AND head_sha=? AND lens=?').get(REPO, head, lens);
const count = (db) => Number(db.prepare('SELECT COUNT(*) n FROM review_plan').get().n);
const ready = async (DB, q = `repo=${REPO}&head=${H1}&project=p1`) => {
  const r = await call(DB, `/api/review-plan/ready?${q}`);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  return r.body;
};

const SKIP = (await openDb()) === null && 'node:sqlite unavailable in this runtime';

test('W1 a post creates the router row and one row per lens, with reason and rule', { skip: SKIP }, async () => {
  const { db, DB } = await openDb();
  const rows = await plan(DB);
  assert.deepEqual(rows.map((r) => r.lens).sort(), ['access', 'router']);
  const a = rowOf(db);
  assert.equal(a.status, 'planned');
  assert.equal(a.reason, ACCESS.reason);
  assert.equal(a.trigger_rule, 'perm-path');
  assert.equal(a.pr, 7);
  assert.equal(a.project, 'p1');
  assert.equal(a.mode, 'enforce');
  assert.equal(a.author_vendor, 'anthropic');
  assert.equal(a.cost_usd, null, 'unknown cost is null');
  assert.ok(a.requested_at);
  const rt = rowOf(db, 'router');
  assert.equal(rt.status, 'done');
  assert.equal(rt.reason, '1 lens planned');
  const g = await call(DB, `/api/review-plan?repo=${REPO}&pr=7`);
  assert.deepEqual(g.body.rows.map((r) => r.id), [...g.body.rows.map((r) => r.id)].sort((x, y) => y - x), 'newest first');
  assert.equal(g.body.rows.length, 2);
  assert.equal((await call(DB, `/api/review-plan?repo=${REPO}&pr=7&head=${H2}`)).body.rows.length, 0);
  assert.equal((await call(DB, `/api/review-plan?repo=${REPO}&pr=8`)).body.rows.length, 0);
});

test('W2 a repeat creates no row and keeps a running and a done row; vendor_required is still raised', { skip: SKIP }, async () => {
  const { db, DB } = await openDb();
  await plan(DB);
  const c = await claim(DB);
  await plan(DB, { lenses: [{ ...ACCESS, reason: 'other' }] });
  assert.equal(count(db), 2);
  assert.equal(rowOf(db).status, 'running', 'a running row is kept');
  assert.equal(rowOf(db).reason, ACCESS.reason);
  assert.equal((await result(DB, { runs: c.body.row.runs, outcome: 'done', verdict: 'MERGE', reviewer_vendor: 'anthropic', cost_usd: 1.5 })).status, 200);
  await plan(DB, { vendor_required: 1, router: { status: 'failed', reason: 'compare unreadable' } });
  assert.equal(count(db), 2);
  const a = rowOf(db);
  assert.equal(a.status, 'done');
  assert.equal(a.verdict, 'MERGE');
  assert.equal(a.cost_usd, 1.5);
  assert.equal(a.vendor_required, 1, 'a tier stored after the first plan still binds the head');
  assert.equal(rowOf(db, 'router').status, 'done', 'a done router row is kept');
  // a planned row takes the newer reason; a failed router row becomes done
  await plan(DB, { head_sha: H2, diff_fp: '', router: { status: 'failed', reason: 'compare unreadable' } });
  assert.equal(rowOf(db, 'router', H2).status, 'failed');
  await plan(DB, { head_sha: H2, diff_fp: '', lenses: [{ ...ACCESS, trigger_rule: 'tier-high', reason: 'risk tier high' }] });
  assert.equal(rowOf(db, 'router', H2).status, 'done');
  assert.equal(rowOf(db, 'access', H2).trigger_rule, 'tier-high');
});

test('W3 claims, stale claims, transient and old results', { skip: SKIP }, async (tt) => {
  const NOW = Date.parse('2026-12-28T12:00:00Z');
  tt.mock.timers.enable({ apis: ['Date'], now: NOW });
  const { db, DB } = await openDb();
  await plan(DB);
  const [x, y] = await Promise.all([claim(DB), claim(DB)]);
  assert.deepEqual([x.status, y.status].sort(), [200, 409], 'one caller wins');
  const won = x.status === 200 ? x : y;
  assert.equal(won.body.claimed, true);
  assert.equal(won.body.row.runs, 1);
  assert.equal(won.body.row.attempts, 1);
  // transient: back to planned, the attempt is given back, runs is not
  let r = await result(DB, { runs: 1, outcome: 'transient', detail: 'rc 75' });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.deepEqual([rowOf(db).status, rowOf(db).attempts, rowOf(db).runs], ['planned', 0, 1]);
  assert.equal((await claim(DB)).body.row.runs, 2);
  // a result of run 1 may not end run 2
  r = await result(DB, { runs: 1, outcome: 'done', verdict: 'MERGE' });
  assert.equal(r.status, 409, JSON.stringify(r.body));
  assert.equal(rowOf(db).status, 'running');
  // the claim holds inside the window and opens after it
  tt.mock.timers.setTime(NOW + 1799e3);
  assert.equal((await claim(DB)).status, 409);
  tt.mock.timers.setTime(NOW + 1801e3);
  const again = await claim(DB);
  assert.equal(again.status, 200, 'a running row older than retry_after_s is claimable');
  assert.deepEqual([again.body.row.runs, again.body.row.attempts], [3, 2]);
  // failed uses the attempt; a repeated result post is a no-op
  r = await result(DB, { runs: 3, outcome: 'failed', detail: 'empty answer', cost_usd: null });
  assert.equal(r.body.row.status, 'failed');
  assert.equal(r.body.row.cost_usd, null);
  assert.equal(r.body.row.verdict, null);
  r = await result(DB, { runs: 3, outcome: 'failed', detail: 'empty answer' });
  assert.deepEqual([r.status, r.body.existing], [200, true]);
  assert.equal((await claim(DB)).body.row.attempts, 3);
  await result(DB, { runs: 4, outcome: 'failed', cost_usd: 0.5 });
  const spent = await claim(DB);
  assert.equal(spent.status, 409, 'attempts_max is the bound');
  assert.match(spent.body.why, /attempts/);
  setting(db, 'review.specialists.attempts_max', '4');
  assert.equal((await claim(DB)).status, 200, 'the bound is a settings row');
  // a done result, replayed with another verdict, is a conflict
  r = await result(DB, { runs: 5, outcome: 'done', verdict: 'BLOCK', block_class: 'tenant-leak', cost_usd: 0.25 });
  assert.deepEqual([r.body.row.status, r.body.row.block_class, r.body.row.cost_usd], ['done', 'tenant-leak', 0.75]);
  r = await result(DB, { runs: 5, outcome: 'done', verdict: 'BLOCK', cost_usd: 0.25 });
  assert.deepEqual([r.status, r.body.existing, r.body.row.cost_usd], [200, true, 0.75], 'a retried post adds no cost');
  assert.equal((await result(DB, { runs: 5, outcome: 'done', verdict: 'MERGE' })).status, 409);
  assert.equal((await claim(DB)).status, 409, 'a done row is not claimed');
  assert.equal((await claim(DB, { pr: 99 })).status, 404);
});

test('W4 carry by diff_fp and supersede by age', { skip: SKIP }, async () => {
  const { db, DB } = await openDb();
  await plan(DB);
  await finish(DB, { verdict: 'BLOCK', block_class: 'auth-bypass', cost_usd: 2, reviewer_model: 'm1', reviewer_runner: 'codex', reviewer_vendor: 'openai' });
  await plan(DB, { head_sha: H2 });
  const c = rowOf(db, 'access', H2);
  assert.deepEqual([c.status, c.verdict, c.block_class, c.cost_usd, c.reviewer_vendor, c.attempts],
    ['done', 'BLOCK', 'auth-bypass', 0, 'openai', 0]);
  assert.equal(c.verdict_ref, `carried:${H1.slice(0, 12)}`);
  // a second hop names the head that was reviewed
  const H3 = sha(0xa3);
  await plan(DB, { head_sha: H3 });
  assert.equal(rowOf(db, 'access', H3).verdict_ref, `carried:${H1.slice(0, 12)}`);
  // no carry: another diff, no fp, another PR, another repo
  for (const [n, over] of [[0xb1, { diff_fp: 'e'.repeat(64) }], [0xb2, { diff_fp: '' }], [0xb3, { pr: 8 }]]) {
    await plan(DB, { head_sha: sha(n), ...over });
    assert.equal(rowOf(db, 'access', sha(n)).status, 'planned', JSON.stringify(over));
  }
  await plan(DB, { head_sha: sha(0xb4), diff_fp: '' });
  assert.equal(rowOf(db, 'access', sha(0xb4)).status, 'planned', 'two empty fps are not the same diff');
  // B4 is newer than B1 and B2, so their open rows are superseded; done rows and PR 8 stay
  assert.equal(rowOf(db, 'access', sha(0xb1)).status, 'superseded');
  assert.equal(rowOf(db, 'access', sha(0xb2)).status, 'superseded');
  assert.equal(rowOf(db, 'access', sha(0xb3)).status, 'planned');
  assert.equal(rowOf(db, 'access', H1).status, 'done');
  assert.equal(rowOf(db, 'router', sha(0xb1)).status, 'done');
  // a late plan of the old head reopens its own rows and leaves the newer head alone
  await plan(DB, { head_sha: sha(0xb1), diff_fp: 'e'.repeat(64) });
  assert.equal(rowOf(db, 'access', sha(0xb1)).status, 'planned');
  assert.equal(rowOf(db, 'access', sha(0xb4)).status, 'planned', 'a newer head is never superseded by an older one');
});

test('W4b a same-vendor result is not carried to a head that needs another vendor', { skip: SKIP }, async () => {
  const { db, DB } = await openDb();
  await plan(DB);
  await finish(DB, { reviewer_vendor: 'anthropic' });
  await plan(DB, { head_sha: H2, vendor_required: 1 });
  assert.equal(rowOf(db, 'access', H2).status, 'planned');
});

test('W4c a result that lands after the head moved is stored on its own head', { skip: SKIP }, async () => {
  const { db, DB } = await openDb();
  await plan(DB);
  const c = await claim(DB);
  await plan(DB, { head_sha: H2, diff_fp: '' });
  assert.equal(rowOf(db).status, 'superseded');
  const r = await result(DB, { runs: c.body.row.runs, outcome: 'done', verdict: 'MERGE' });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.deepEqual([rowOf(db).status, rowOf(db).verdict], ['done', 'MERGE']);
  // a failed end keeps the old head superseded, and its retried post adds no cost
  const c2 = await claim(DB, { head_sha: H2 });
  await plan(DB, { head_sha: sha(0xa3), diff_fp: '' });
  const end = { head_sha: H2, runs: c2.body.row.runs, outcome: 'failed', cost_usd: 1 };
  assert.equal((await result(DB, end)).status, 200);
  assert.equal((await result(DB, end)).status, 409);
  assert.deepEqual([rowOf(db, 'access', H2).status, rowOf(db, 'access', H2).cost_usd], ['superseded', 1]);
});

test('W5 every readiness case', { skip: SKIP }, async (tt) => {
  const HIGH = { vendor_required: 1 };
  const done = (over) => (DB) => finish(DB, over);
  const cases = [
    // name, plan overrides (null = no plan), after, ready, why
    ['router done, no lens', { lenses: [] }, null, true, null],
    ['access done MERGE-WITH-NOTES', {}, done({ verdict: 'MERGE-WITH-NOTES' }), true, null],
    ['high, another vendor, MERGE', HIGH, done({ reviewer_vendor: 'openai' }), true, null],
    ['no router row', null, null, false, /plan missing/],
    ['router failed', { router: { status: 'failed', reason: 'compare unreadable' }, lenses: [] }, null, false, /plan failed/],
    ['access planned', {}, null, false, /access planned/],
    ['access running', {}, (DB) => claim(DB), false, /access running/],
    ['access failed', {}, async (DB) => { await claim(DB); await result(DB, { runs: 1, outcome: 'failed' }); }, false, /access failed/],
    ['access BLOCK', {}, done({ verdict: 'BLOCK' }), false, /access BLOCK/],
    ['high, same vendor', HIGH, done({ reviewer_vendor: 'anthropic' }), false, /same-vendor/],
    ['high, reviewer vendor unknown', HIGH, done({ reviewer_vendor: null }), false, /same-vendor/],
    ['access superseded', {}, (DB) => plan(DB, { head_sha: H2, diff_fp: '' }), false, /access superseded/],
  ];
  for (const mode of ['enforce', 'shadow', 'off']) {
    for (const [name, over, after, want, why] of cases) {
      await tt.test(`${mode}: ${name}`, async () => {
        const { db, DB } = await openDb();
        setting(db, 'review.specialists_mode', mode);
        if (over) await plan(DB, over);
        if (after) await after(DB);
        const r = await ready(DB);
        assert.equal(r.mode, mode);
        assert.equal(r.ready, mode === 'enforce' ? want : true, JSON.stringify(r));
        if (why) { assert.match(r.why, why); assert.ok(r.owed.length > 0); } else { assert.equal(r.why, ''); assert.deepEqual(r.owed, []); }
      });
    }
  }
  await tt.test('enforce: a carried MERGE is ready; a MERGE on another head is not', async () => {
    const { db, DB } = await openDb();
    setting(db, 'review.specialists_mode', 'enforce');
    await plan(DB);
    await finish(DB);
    await plan(DB, { head_sha: H2 });
    assert.equal((await ready(DB, `repo=${REPO}&head=${H2}`)).ready, true);
    const H3 = sha(0xa3);
    await plan(DB, { head_sha: H3, diff_fp: 'e'.repeat(64) });
    assert.equal((await ready(DB, `repo=${REPO}&head=${H3}`)).ready, false);
  });
  await tt.test('the project row wins; an unknown word falls through; no row is shadow', async () => {
    const { db, DB } = await openDb();
    assert.equal((await ready(DB)).mode, 'shadow', 'the seed is shadow');
    setting(db, 'review.specialists_mode.p1', 'enforce');
    assert.equal((await ready(DB)).mode, 'enforce');
    assert.equal((await ready(DB, `repo=${REPO}&head=${H1}&project=p2`)).mode, 'shadow');
    await plan(DB);
    assert.equal((await ready(DB, `repo=${REPO}&head=${H1}`)).mode, 'enforce', 'with no project the plan row names it');
    setting(db, 'review.specialists_mode.p1', 'loud');
    assert.equal((await ready(DB)).mode, 'shadow');
    db.prepare("DELETE FROM settings WHERE key LIKE 'review.specialists_mode%'").run();
    assert.equal((await ready(DB)).mode, 'shadow', 'the code fallback is shadow');
  });
});

const tsvRows = () => readFileSync(TSV, 'utf8').split('\n').filter((l) => l && !l.startsWith('#')).map((l) => l.split('\t'));

test('W6 the seeds equal the TSV and the fallbacks', { skip: SKIP }, async () => {
  const { db } = await openDb();
  const m = await M();
  const want = tsvRows().map(([lens, rule, match, reason]) => [`review.specialist.${lens}.${rule}`, match, reason]).sort();
  assert.ok(want.length >= 5);
  const got = db.prepare("SELECT key, value, note FROM settings WHERE key >= 'review.specialist.' AND key < 'review.specialist/' ORDER BY key")
    .all().map((r) => [r.key, r.value, r.note]);
  assert.deepEqual(got, want);
  for (const [k, v] of want) {
    assert.match(k, /^[a-z0-9_.-]{1,64}$/, 'the CONFIG screen can write this key');
    assert.ok(v.length <= 256, `${k}: the CONFIG screen takes 256 chars, got ${v.length}`);
    assert.match(v, /^(path:.|diff:.|ticket:.|tier:(low|medium|high)$|off$)/);
  }
  const val = (k) => db.prepare('SELECT value FROM settings WHERE key=?').get(k)?.value;
  // the knobs the worker reads: the seed is the exported fallback
  for (const [k, def] of Object.entries(m.KNOB_DEFAULTS)) assert.equal(val(k), String(def), k);
  assert.equal(val('retention.review_plan.days'), String(RULES.find((r) => r.rule === 'review_plan.age').def));
  // the knobs bin/lib/review-specialists.sh reads
  for (const [k, def] of Object.entries({
    usd_cap_day: '20', call_budget_usd: '3', timeout_s: '1200', min_left_s: '300', max_diff_bytes: '200000',
    pack_bytes: '40000', owed_per_tick: '3', author_vendor_default: 'anthropic', no_tools_probe_s: '30',
  })) assert.equal(val(`review.specialists.${k}`), def, k);
});

test('W6b review-access copies lead.review and has a rung of another vendor', { skip: SKIP }, async () => {
  const { db } = await openDb();
  const SQL = jobsSchemaSql();
  const lad = (role) => db.prepare('SELECT position, model, runner FROM model_routes WHERE project IS NULL AND role=? ORDER BY position').all(role).map((r) => ({ ...r }));
  const wipe = () => {
    db.exec("DELETE FROM model_routes WHERE role IN ('review-access','stage.review-access')");
    db.exec("DELETE FROM model_route_changes WHERE role IN ('review-access','stage.review-access')");
  };
  const lead = lad('lead.review');
  const other = lad('stage.execute').find((r) => r.runner === 'codex');
  assert.ok(other, 'the seed has a codex stage.execute rung, the runner that agent-call can limit');
  assert.deepEqual(lad('review-access'), [...lead, { ...other, position: lead.length }]);
  assert.deepEqual(lad('stage.review-access'), [lad('stage.execute')[0]]);
  const add = (role, position, model, runner) => db.prepare(
    "INSERT INTO model_routes (scope, project, role, position, model, runner, updated_by, updated_at) VALUES ('hub', NULL, ?, ?, ?, ?, 'op', 't')",
  ).run(role, position, model, runner);
  // every lead.review rung is copied, and a ladder that has another vendor gets no extra rung
  wipe();
  add('lead.review', 1, 'fixture-model', 'codex');
  db.exec(SQL);
  assert.deepEqual(lad('review-access'), lad('lead.review'));
  // the same model family on another runner is not another vendor
  wipe();
  db.exec("UPDATE model_routes SET model='anthropic/claude-fixture', runner='openrouter' WHERE role='lead.review' AND position=1");
  db.exec(SQL);
  assert.equal(lad('review-access').length, 3);
  assert.deepEqual(lad('review-access')[2], { ...other, position: 2 });
  db.exec(SQL);
  assert.equal(lad('review-access').length, 3, 'a re-apply adds nothing');
  // another vendor on a runner with no tool limit is not one: the codex rung is still added
  wipe();
  db.exec("UPDATE model_routes SET model='grok-fixture', runner='grok' WHERE role='lead.review' AND position=1");
  db.exec("INSERT INTO model_routes (scope, project, role, position, model, runner, updated_by, updated_at) VALUES ('hub', NULL, 'stage.execute', -1, 'fixture-model', 'openrouter', 'op', 't')");
  db.exec(SQL);
  assert.deepEqual(lad('review-access')[2], { ...other, position: 2 });
  // an operator who removed the role, or cut it to one rung, is not overruled
  const audit = () => db.prepare("INSERT INTO model_route_changes (scope, project, role, position, actor, at) VALUES ('hub', NULL, 'review-access', 0, 'op', 't')").run();
  wipe();
  audit();
  db.exec(SQL);
  assert.deepEqual(lad('review-access'), []);
  add('review-access', 0, lead[0].model, lead[0].runner);
  db.exec(SQL);
  assert.equal(lad('review-access').length, 1);
});

test('W7 EXPLAIN QUERY PLAN at 20 000 rows: each query uses its named index', { skip: SKIP }, async () => {
  const { db } = await openDb();
  const m = await M();
  const base = Date.parse('2026-08-01T00:00:00Z');
  const repos = ['o/r0', 'o/r1', 'o/r2', 'o/r3'];
  const st = ['done', 'done', 'done', 'planned', 'failed', 'superseded', 'done', 'running'];
  db.exec('BEGIN');
  const ins = db.prepare(`INSERT INTO review_plan (repo, pr, head_sha, lens, reason, requested_at, status, vendor_required, diff_fp, mode, runs, attempts, updated_at)
    VALUES (?, ?, ?, ?, 'r', ?, ?, 0, ?, 'shadow', 0, 0, ?)`);
  const cost = db.prepare("INSERT INTO cost_rows (box, row_hash, line_no, ts, project, stage, model, runner, ticket, inserted_at) VALUES ('b', ?, ?, ?, ?, ?, 'm', 'claude', ?, 't')");
  const tier = db.prepare("INSERT INTO risk_tiers (repo, pr, head_sha, tier, mode, created_at) VALUES (?, ?, ?, 'low', 'shadow', 't')");
  const reqs = db.prepare("INSERT INTO lead_review_requests (id, repo, pr, head_sha, status, created_at, updated_at) VALUES (?, ?, ?, ?, 'done', 't', 't')");
  for (let i = 0; i < 20000; i++) {
    const h = sha(i >> 1);
    const at = iso(base + i * 60000);
    const repo = repos[(i >> 1) % 4];
    const pr = 1 + ((i >> 1) % 2000);
    ins.run(repo, pr, h, i % 2 ? 'access' : 'router', at, i % 2 ? st[(i >> 1) % 8] : 'done', FP, at);
    cost.run(`h${i}`, i, at, `p${i % 4}`, i % 3 ? 'review' : 'execute', `BH-${i % 5000}`);
    if (i % 2) { tier.run(repo, pr, h); reqs.run(`q${i}`, repo, pr, h); }
  }
  db.exec('COMMIT');
  db.exec('ANALYZE');
  const at = '2026-08-10T00:00:00Z';
  const ret = RULES.find((r) => r.rule === 'review_plan.age');
  const k = [repos[1], 18, sha(17), 'access'];
  const cases = [
    ['settings', m.SETTINGS_SQL, [], 'settings', 'sqlite_autoindex_settings_1'],
    ['tier', m.TIER_SQL, [repos[1], 18, sha(17)], 'risk_tiers', 'risk_tiers'],
    ['author', m.AUTHOR_SQL, ['BH-9', 'p1'], 'cost_rows', 'idx_cost_rows_ticket'],
    ['ready', m.READY_SQL, [repos[1], sha(17), null], 'review_plan', 'idx_review_plan_key'],
    ['key', m.KEY_SQL, k, 'review_plan', 'idx_review_plan_key'],
    ['claim', m.CLAIM_SQL, [...k, at, 3, at], 'review_plan', 'idx_review_plan_key'],
    ['raise', m.RAISE_SQL, [repos[1], 18, sha(17), 'anthropic', '["access"]'], 'review_plan', 'idx_review_plan_key'],
    ['show', m.LIST_SQL, [repos[1], 18, null, 200], 'review_plan', 'idx_review_plan_pr'],
    ['carry', m.CARRY_SQL, [repos[1], 18, FP, sha(17), 200], 'review_plan', 'idx_review_plan_pr'],
    ['supersede', m.SUPERSEDE_SQL, [repos[1], 18, sha(17), at], 'review_plan', 'idx_review_plan_'],
    ['owed', m.OWED_SQL, [repos[1], at, at, 200], 'review_plan', 'idx_review_plan_status'],
    ['owed requests', m.REQUESTS_SQL, [repos[1], '[18]', JSON.stringify([sha(17)])], 'lead_review_requests', 'sqlite_autoindex_lead_review_requests_2'],
    ['retention ids', ret.ids, [at, 500], 'review_plan', 'idx_review_plan_requested'],
  ];
  for (const [name, sql, binds, table, idx] of cases) {
    const lines = db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all(...binds).map((r) => r.detail);
    assert.ok(lines.some((l) => l.includes(idx)), `${name}: ${idx} not used: ${lines.join(' | ')}`);
    assert.ok(!lines.some((l) => new RegExp(`^SCAN ${table}\\b`).test(l)), `${name}: a SCAN: ${lines.join(' | ')}`);
  }
});

test('W8 retention deletes a 401-day row and keeps a 399-day row', { skip: SKIP }, async (tt) => {
  const NOW = Date.parse('2026-12-28T12:00:00Z');
  tt.mock.timers.enable({ apis: ['Date'], now: NOW });
  const { db, DB } = await openDb();
  const ins = db.prepare("INSERT INTO review_plan (repo, pr, head_sha, lens, reason, requested_at, status, vendor_required, mode, runs, attempts, updated_at) VALUES (?, 1, ?, 'access', 'r', ?, 'done', 0, 'shadow', 1, 1, 't')");
  ins.run(REPO, H1, iso(NOW - 401 * 86400e3));
  ins.run(REPO, H2, iso(NOW - 399 * 86400e3));
  const run = () => post(DB, '/api/retention/run', {}).then((r) => r.body.rules.find((x) => x.rule === 'review_plan.age'));
  setting(db, 'retention.dry_run', '1');
  assert.equal((await run()).counted, 1);
  assert.equal(count(db), 2, 'a dry run removes nothing');
  setting(db, 'retention.dry_run', '0');
  const r = await run();
  assert.equal(r.error, null, JSON.stringify(r));
  assert.equal(r.removed, 1);
  assert.deepEqual(db.prepare('SELECT head_sha FROM review_plan').all().map((x) => x.head_sha), [H2]);
});

test('W9 verdicts.block_class round-trips; it is refused on MERGE and on a bad word', { skip: SKIP }, async () => {
  const { db, DB } = await openDb();
  const v = (over) => post(DB, '/api/verdicts', { repo: REPO, pr: 7, head_sha: H1, verdict: 'BLOCK', source: 'lead', ...over });
  let r = await v({ block_class: 'tenant-leak,auth-bypass' });
  assert.equal(r.status, 201, JSON.stringify(r.body));
  assert.equal(r.body.verdict.block_class, 'tenant-leak,auth-bypass');
  const g = await call(DB, `/api/verdicts?repo=${REPO}&pr=7&head=${H1}`);
  assert.equal(g.body.rows[0].block_class, 'tenant-leak,auth-bypass');
  r = await v({});
  assert.equal(r.status, 201);
  assert.equal(r.body.verdict.block_class, null, 'absent stores NULL');
  const n = () => Number(db.prepare('SELECT COUNT(*) n FROM verdicts').get().n);
  const before = n();
  for (const over of [
    { verdict: 'MERGE', block_class: 'tenant-leak' }, { verdict: 'MERGE-WITH-NOTES', block_class: 'tenant-leak' },
    { block_class: 'Tenant' }, { block_class: 'a b' }, { block_class: 'a,,b' }, { block_class: ',a' }, { block_class: '' },
    { block_class: 7 }, { block_class: ['a'] }, { block_class: 'a'.repeat(201) },
  ]) {
    r = await v(over);
    assert.equal(r.status, 400, `${JSON.stringify(over)} -> ${JSON.stringify(r.body)}`);
    assert.match(r.body.error, /block_class/);
  }
  assert.equal(n(), before);
});

test('W10 every route without the bearer is 401', { skip: SKIP }, async () => {
  const { db, DB } = await openDb();
  const q = `repo=${REPO}&pr=7&head=${H1}`;
  for (const [method, path] of [
    ['GET', `/api/review-plan?${q}`], ['GET', `/api/review-plan/context?${q}`], ['GET', `/api/review-plan/ready?${q}`],
    ['GET', `/api/review-plan/owed?${q}`], ['POST', '/api/review-plan'], ['POST', '/api/review-plan/claim'], ['POST', '/api/review-plan/result'],
  ]) {
    const r = await call(DB, path, { method, auth: false, body: method === 'POST' ? planBody() : undefined });
    assert.equal(r.status, 401, `${method} ${path}`);
  }
  assert.equal(count(db), 0);
});

test('W11 context answers mode, rules, tier and author', { skip: SKIP }, async () => {
  const { db, DB } = await openDb();
  const ctx = async (q = '') => {
    const r = await call(DB, `/api/review-plan/context?repo=${REPO}&pr=7&head=${H1}&project=p1${q}`);
    assert.equal(r.status, 200, JSON.stringify(r.body));
    return r.body;
  };
  let c = await ctx('&ticket=BH-1');
  assert.deepEqual([c.mode, c.tier, c.author], ['shadow', null, null]);
  assert.deepEqual(c.rules.map((r) => `${r.lens}.${r.rule}`), tsvRows().map(([l, r]) => `${l}.${r}`).sort(), 'the rules in key order');
  assert.ok(c.rules.every((r) => r.value && r.note));
  setting(db, 'review.specialist.access.perm-path', 'off');
  setting(db, 'review.specialists_mode.p1', 'enforce');
  db.prepare("INSERT INTO risk_tiers (repo, pr, head_sha, tier, mode, created_at) VALUES (?, 7, ?, 'low', 'shadow', 't'), (?, 7, ?, 'high', 'shadow', 't')").run(REPO, H2, REPO, H1);
  const cost = db.prepare("INSERT INTO cost_rows (box, row_hash, line_no, ts, project, stage, model, runner, ticket, inserted_at) VALUES ('b', ?, 1, ?, ?, ?, ?, ?, ?, 't')");
  cost.run('1', '2026-12-01T00:00:00Z', 'p1', 'execute', 'old', 'claude', 'BH-1');
  cost.run('2', '2026-12-02T00:00:00Z', 'p1', 'execute', 'new', 'codex', 'BH-1');
  cost.run('3', '2026-12-03T00:00:00Z', 'p1', 'review', 'reviewer', 'claude', 'BH-1');
  cost.run('4', '2026-12-04T00:00:00Z', 'p2', 'execute', 'other-project', 'claude', 'BH-1');
  cost.run('5', '2026-12-05T00:00:00Z', 'p1', 'execute', 'other-ticket', 'claude', 'BH-2');
  c = await ctx('&ticket=BH-1');
  assert.equal(c.mode, 'enforce');
  assert.equal(c.tier, 'high', 'the tier of this head');
  assert.deepEqual(c.author, { model: 'new', runner: 'codex' });
  assert.equal(c.rules.find((r) => r.rule === 'perm-path').value, 'off', 'an edited row is read at once');
  assert.equal((await ctx()).author, null, 'no ticket, no author');
});

test('W12 owed lists what a tick may retry, and what is exhausted', { skip: SKIP }, async (tt) => {
  const NOW = Date.parse('2026-12-28T12:00:00Z');
  tt.mock.timers.enable({ apis: ['Date'], now: NOW });
  const { db, DB } = await openDb();
  const ins = db.prepare(`INSERT INTO review_plan (repo, pr, head_sha, lens, reason, requested_at, status, vendor_required, mode, runs, attempts, project, updated_at)
    VALUES (?, ?, ?, ?, 'r', ?, ?, 0, 'enforce', 1, ?, 'p1', ?)`);
  const ago = (s) => iso(NOW - s * 1000);
  const add = (pr, status, { lens = 'access', req = 60, upd = 60, attempts = 0, repo = REPO } = {}) => ins.run(repo, pr, sha(pr), lens, ago(req), status, attempts, ago(upd));
  add(1, 'planned', { req: 300 });
  add(2, 'failed', { attempts: 1 });
  add(3, 'running', { upd: 1801 });
  add(4, 'running', { upd: 1700 });
  add(5, 'done');
  add(6, 'superseded');
  add(7, 'planned', { req: 73 * 3600 });
  add(8, 'failed', { attempts: 3 });
  add(9, 'planned');
  add(10, 'failed', { lens: 'router' });
  add(11, 'planned', { repo: 'other/x' });
  const rq = db.prepare("INSERT INTO lead_review_requests (id, repo, pr, head_sha, status, created_at, updated_at) VALUES (?, ?, ?, ?, ?, 't', ?)");
  rq.run('q2', REPO, 2, sha(2), 'done', ago(1801));
  rq.run('q9', REPO, 9, sha(9), 'running', ago(1801));
  // its request moved inside retry_after_s: not owed yet, so it takes no place in the tick
  add(12, 'planned');
  rq.run('q12', REPO, 12, sha(12), 'superseded', ago(1700));
  rq.run('q8', REPO, 8, sha(8), 'done', ago(60));
  const r = await call(DB, `/api/review-plan/owed?repo=${REPO}&project=p1`);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.deepEqual(r.body.owed.map((x) => x.pr), [1, 2, 3], 'oldest first; a head under review now is not owed');
  assert.deepEqual(r.body.owed.map((x) => x.request && [x.request.id, x.request.status]), [null, ['q2', 'done'], null]);
  assert.deepEqual(r.body.exhausted.map((x) => x.pr), [8], 'the alert does not wait for the window');
  assert.equal(r.body.mode, 'shadow');
  setting(db, 'review.specialists.owed_window_h', '100');
  setting(db, 'review.specialists.list_max', '1');
  assert.deepEqual((await call(DB, `/api/review-plan/owed?repo=${REPO}`)).body.owed.map((x) => x.pr), [7], 'the window and the bound are settings rows');
});

test('W13 bad inputs are 400 by field name and write nothing', { skip: SKIP }, async () => {
  const { db, DB } = await openDb();
  for (const [field, over] of [
    ['repo', { repo: 'nope' }], ['pr', { pr: 0 }], ['head_sha', { head_sha: H1.slice(0, 12) }], ['project', { project: 'a b' }],
    ['mode', { mode: 'loud' }], ['diff_fp', { diff_fp: 'xyz' }], ['author_vendor', { author_vendor: 'A B' }],
    ['vendor_required', { vendor_required: 'yes' }], ['router', { router: undefined }], ['router', { router: { status: 'planned', reason: 'r' } }],
    ['router', { router: { status: 'done' } }], ['lenses', { lenses: 'access' }], ['lenses', { lenses: [{ ...ACCESS, lens: 'router' }] }],
    ['lenses', { lenses: [{ ...ACCESS, reason: '' }] }], ['lenses', { lenses: [ACCESS, ACCESS] }],
  ]) {
    const r = await post(DB, '/api/review-plan', planBody(over));
    assert.equal(r.status, 400, `${field}: ${JSON.stringify(r.body)}`);
    assert.equal(r.body.field, field);
  }
  assert.equal(count(db), 0);
  await plan(DB);
  await claim(DB);
  for (const [field, over] of [
    ['runs', { runs: '1x' }], ['outcome', { outcome: 'ok' }], ['verdict', { outcome: 'done' }], ['verdict', { outcome: 'failed', verdict: 'MERGE' }],
    ['block_class', { outcome: 'done', verdict: 'MERGE', block_class: 'x' }], ['cost_usd', { outcome: 'done', verdict: 'MERGE', cost_usd: -1 }],
    ['reviewer_vendor', { outcome: 'done', verdict: 'MERGE', reviewer_vendor: 'A B' }],
  ]) {
    const r = await result(DB, { runs: 1, ...over });
    assert.equal(r.status, 400, `${field}: ${JSON.stringify(r.body)}`);
    assert.equal(r.body.field, field);
  }
  assert.equal(rowOf(db).status, 'running');
  for (const p of ['?repo=a/b', '?pr=7', `/ready?repo=${REPO}`, '/owed', `/context?repo=${REPO}&pr=7`, `?repo=${REPO}&pr=7&limit=0`, `?repo=${REPO}&pr=7&limit=201`]) {
    assert.equal((await call(DB, `/api/review-plan${p}`)).status, 400, p);
  }
});
