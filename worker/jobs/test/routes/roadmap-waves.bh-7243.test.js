import test from 'node:test';
import assert from 'node:assert/strict';
import worker, { ROUTES } from '../../src/index.js';
import { openDb } from '../lib/d1-sqlite.bh-1030.js';
import { matchRoute } from '../../src/lib/router.js';

// BH-7266 (BH-7243.3): flesh out a roadmap wave. Every route case drives the
// REAL worker.fetch and the fragment-ordered route table (D2) over the
// composed jobs schema in node:sqlite. Deleting
// test/route-table.d/bh-7243-roadmap-waves.txt turns every route case here into
// the router's 404. The clock is pinned (D60). Each test opens its own
// in-memory database and seeds its own rows.
//
// R0  the module exports the six routes and the SQL texts the EXPLAIN case reads
// R1  the same 2 ideas twice -> 201 reused:false, then 200 reused:true, one row;
//     R1b the ids in another order -> the same row
// R2  one idea's version bumped -> 201, a new id, 2 rows
// R3  an idea of project B in a POST for project A -> 400, 0 rows
// R4  9 ideas -> 400 with max_ideas 8; R5 a discarded idea -> 400;
//     R5b [] and a duplicate id -> 400
// R6  two claims on one requested wave -> one wins; the winner has the ideas,
//     the decisions and the repo
// R7  release by the claiming box -> requested; another box -> 409
// R8  result draft -> 200; a second result -> 409, the draft unchanged; a
//     result from another box -> 409
// R9  result empty -> empty, not claimable, a second result -> 409
// R10 result draft (3 slices) -> GET /:id deep-equals the slices, lists the
//     ideas and the poll; GET ?input_fp=X:S finds it; approve -> 200 with
//     slice_count 3. A blocked_by at the slice's own position -> 400
// R10b a rejected row at X:S, a new X row shaped with S -> stored X:S:<id>;
//     GET ?input_fp=X:S returns both
// R11 every settings row moves its cap; out of range falls back; the stale
//     window is at least 30 minutes
// R12 EXPLAIN QUERY PLAN over 2,000 waves and 500 ideas: no SCAN roadmap_waves
// R13 GET /:id with another project -> 404 (the wrong tenant reads 0 rows)
// R14 the composed ROUTES: /waves/issues and the wave-file POSTs stay with the
//     wave-file family; /waves/w-1 reaches this family
// R15 the reuse and claim decision table (plan "Failure modes" 1 and 2)

const SECRET = 'test-secret-fixture';
const NOW_MS = Date.parse('2026-10-20T12:00:00Z');
const NOW = '2026-10-20T12:00:00Z';
const iso = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, 'Z');
const ago = (min) => iso(NOW_MS - min * 60e3);
const REPO = 'example-org/cromford';
const HEX = (c) => c.repeat(64);

const R = await import('../../src/routes/roadmap-waves.js').catch(() => null);
const WF = await import('../../src/routes/roadmap-wave-file.js').catch(() => null);

const slice = (n, blocked = []) => ({
  title: `Slice ${n}`, body: `Body ${n}`, acceptance_tests: [`t${n}a`, `t${n}b`], spec_refs: [`docs/PRD.md#${n}`],
  files: [`src/f${n}.js`], seam_files: [`src/seam${n}.js`], blocked_by: blocked,
});
const DRAFT3 = { slices: [slice(1), slice(2, [1]), slice(3, [1, 2])], notes: 'three slices' };

async function open(t) {
  t.mock.timers.enable({ apis: ['Date'], now: NOW_MS });
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable on this runtime'); return null; }
  const p = o.db.prepare(`INSERT INTO projects (project, repo, board_api_prefix, cron_offset, created_at, updated_at) VALUES (?, ?, ?, 0, ?, ?)`);
  p.run('rw-a', REPO, null, NOW, NOW);
  p.run('rw-b', 'o/rw-b', null, NOW, NOW);
  return o;
}

async function call(DB, method, path, body) {
  const init = { method, headers: { authorization: `Bearer ${SECRET}` } };
  if (body !== undefined) {
    init.body = JSON.stringify(body);
    init.headers['content-type'] = 'application/json';
  }
  const res = await worker.fetch(new Request(`https://jobs.test${path}`, init), { DB, HARNESS_SECRET: SECRET });
  return { status: res.status, body: await res.json().catch(() => null) };
}
const start = (DB, project, idea_ids, extra = {}) => call(DB, 'POST', '/api/roadmap/waves', { project, idea_ids, actor: 'operator@example.com', ...extra });
const claim = (DB, box = 'hub-1') => call(DB, 'POST', '/api/roadmap/waves/claim', { box });
const result = (DB, b) => call(DB, 'POST', '/api/roadmap/waves/result', b);

function idea(db, id, { project = 'rw-a', version = 1, lane = 'ideas', title = `Idea ${id}` } = {}) {
  db.prepare(`INSERT INTO roadmap_ideas (id, project, title, note, source, lane, version, created_by, created_at, updated_at)
              VALUES (?,?,?,?,?,?,?,?,?,?)`).run(id, project, title, `note of ${id}`, 'operator', lane, version, 'test', NOW, NOW);
}
function decision(db, id, { project = 'rw-a', kind = 'log', updated_at = NOW } = {}) {
  db.prepare(`INSERT INTO roadmap_decisions (id, project, kind, title, body, status, created_at, updated_at)
              VALUES (?,?,?,?,?,?,?,?)`).run(id, project, kind, `Decision ${id}`, `body ${id}`, 'decided', updated_at, updated_at);
}
function wave(db, id, { project = 'rw-a', status = 'requested', input_fp = `fp-${id}`, ideas = ['i1'], draft = null,
  updated_at = NOW, claimed_by = null, model = null } = {}) {
  db.prepare(`INSERT INTO roadmap_waves (id, project, status, input_fp, idea_ids, draft, model, claimed_by, created_at, updated_at)
              VALUES (?,?,?,?,?,?,?,?,?,?)`).run(id, project, status, input_fp, JSON.stringify(ideas),
    draft === null ? null : JSON.stringify(draft), model, claimed_by, updated_at, updated_at);
}
const row = (db, id) => db.prepare('SELECT * FROM roadmap_waves WHERE id = ?').get(id);
const count = (db, project) => db.prepare('SELECT COUNT(*) AS n FROM roadmap_waves WHERE project = ?').get(project).n;
function setting(db, key, value) {
  db.prepare(`INSERT INTO settings (key,value,note,actor,updated_at) VALUES (?,?,'',?,?)
              ON CONFLICT(key) DO UPDATE SET value=excluded.value`).run(key, String(value), 'test', NOW);
}
// The settings cache is per request in the worker; a new value needs no wait.
const fpOf = async (pairs) => {
  const text = [...pairs].sort((a, b) => (a[0] < b[0] ? -1 : 1)).map(([id, v]) => `${id}:${v}\n`).join('');
  const d = new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text)));
  return [...d].map((b) => b.toString(16).padStart(2, '0')).join('');
};
// A wave through the real routes: start, claim (by box), result.
async function shaped(o, ids, spec, res, box = 'hub-1') {
  const s = await start(o.DB, 'rw-a', ids);
  const c = await claim(o.DB, box);
  assert.equal(c.body.wave && c.body.wave.id, s.body.wave.id, JSON.stringify(c.body));
  const r = await result(o.DB, { id: s.body.wave.id, box, spec_fp: spec, model: 'stub-model', cost_usd: 0.25, ...res });
  return { id: s.body.wave.id, s, r };
}

test('R0 the module exports the six routes and the SQL texts the EXPLAIN case reads', () => {
  assert.ok(R, 'src/routes/roadmap-waves.js loads');
  assert.equal(R.routes.length, 6);
  for (const k of ['IDEAS_FOR_WAVE_SQL', 'REUSE_SQL', 'CLAIM_SQL', 'DECISIONS_SQL', 'LIST_SQL', 'FP_SQL']) assert.equal(typeof R[k], 'string', k);
  assert.equal(typeof R.validateDraft, 'function');
});

test('R1 the same 2 ideas twice: 201 then 200 reused, one row; R1b another order is the same row', async (t) => {
  const o = await open(t); if (!o) return;
  idea(o.db, 'i1'); idea(o.db, 'i2');
  const a = await start(o.DB, 'rw-a', ['i1', 'i2']);
  assert.equal(a.status, 201, JSON.stringify(a.body));
  assert.equal(a.body.reused, false);
  assert.match(a.body.wave.id, /^w-[0-9a-f-]{36}$/);
  assert.equal(a.body.wave.status, 'requested');
  assert.equal(a.body.wave.input_fp, await fpOf([['i1', 1], ['i2', 1]]));
  assert.deepEqual(a.body.wave.idea_ids, ['i1', 'i2']);
  const w = row(o.db, a.body.wave.id);
  assert.equal(w.requested_by, 'operator@example.com');
  assert.equal(w.created_at, NOW);
  const b = await start(o.DB, 'rw-a', ['i1', 'i2']);
  assert.equal(b.status, 200);
  assert.equal(b.body.reused, true);
  assert.equal(b.body.wave.id, a.body.wave.id);
  const c = await start(o.DB, 'rw-a', ['i2', 'i1']);
  assert.equal(c.status, 200, 'R1b');
  assert.equal(c.body.reused, true, 'R1b');
  assert.equal(c.body.wave.id, a.body.wave.id, 'R1b');
  assert.equal(count(o.db, 'rw-a'), 1);
  // A blank actor is the console fallback.
  idea(o.db, 'i3');
  const d = await start(o.DB, 'rw-a', ['i3'], { actor: '  ' });
  assert.equal(d.status, 201);
  assert.equal(row(o.db, d.body.wave.id).requested_by, 'console');
});

test('R2 one idea version bumped: a new row', async (t) => {
  const o = await open(t); if (!o) return;
  idea(o.db, 'i1'); idea(o.db, 'i2');
  const a = await start(o.DB, 'rw-a', ['i1', 'i2']);
  o.db.prepare('UPDATE roadmap_ideas SET version = 2 WHERE id = ?').run('i2');
  const b = await start(o.DB, 'rw-a', ['i1', 'i2']);
  assert.equal(b.status, 201, JSON.stringify(b.body));
  assert.equal(b.body.reused, false);
  assert.notEqual(b.body.wave.id, a.body.wave.id);
  assert.equal(b.body.wave.input_fp, await fpOf([['i1', 1], ['i2', 2]]));
  assert.equal(count(o.db, 'rw-a'), 2);
});

test('R3 an idea of another project -> 400 unknown idea, 0 rows', async (t) => {
  const o = await open(t); if (!o) return;
  idea(o.db, 'i1'); idea(o.db, 'b1', { project: 'rw-b' });
  const r = await start(o.DB, 'rw-a', ['i1', 'b1']);
  assert.equal(r.status, 400);
  assert.match(r.body.error, /unknown idea/);
  assert.deepEqual(r.body.ids, ['b1']);
  assert.equal(count(o.db, 'rw-a'), 0);
  assert.equal(count(o.db, 'rw-b'), 0);
  const bad = await start(o.DB, 'not a project!', ['i1']);
  assert.equal(bad.status, 400);
  assert.equal(bad.body.field, 'project');
});

test('R4 9 ideas -> 400 with max_ideas 8; R5 a discarded idea -> 400; R5b [] and a duplicate -> 400', async (t) => {
  const o = await open(t); if (!o) return;
  const ids = Array.from({ length: 9 }, (_, i) => `n${i}`);
  for (const id of ids) idea(o.db, id);
  const nine = await start(o.DB, 'rw-a', ids);
  assert.equal(nine.status, 400);
  assert.equal(nine.body.max_ideas, 8);
  const eight = await start(o.DB, 'rw-a', ids.slice(0, 8));
  assert.equal(eight.status, 201, 'eight is in the cap');
  idea(o.db, 'gone', { lane: 'discarded' });
  const disc = await start(o.DB, 'rw-a', ['n0', 'gone']);
  assert.equal(disc.status, 400, 'R5');
  assert.match(disc.body.error, /discarded idea/);
  assert.deepEqual(disc.body.ids, ['gone']);
  const none = await start(o.DB, 'rw-a', []);
  assert.equal(none.status, 400, 'R5b empty');
  assert.equal(none.body.max_ideas, 8);
  const dup = await start(o.DB, 'rw-a', ['n0', 'n0']);
  assert.equal(dup.status, 400, 'R5b duplicate');
  assert.match(dup.body.error, /duplicate/);
  const shape = await start(o.DB, 'rw-a', ['bad id with spaces']);
  assert.equal(shape.status, 400, 'an id outside the id pattern');
  assert.equal(count(o.db, 'rw-a'), 1, 'only the eight-idea wave');
});

test('R6 two claims on one requested wave: one wins with ideas, decisions and repo', async (t) => {
  const o = await open(t); if (!o) return;
  idea(o.db, 'i1', { title: 'First idea' }); idea(o.db, 'i2', { title: 'Second idea' });
  decision(o.db, 'd1', { updated_at: ago(10) }); decision(o.db, 'd2', { kind: 'open', updated_at: ago(5) });
  decision(o.db, 'dx', { project: 'rw-b' });
  const s = await start(o.DB, 'rw-a', ['i1', 'i2']);
  const [a, b] = await Promise.all([claim(o.DB, 'hub-1'), claim(o.DB, 'hub-2')]);
  const wins = [a, b].filter((r) => r.body.wave);
  assert.equal(a.status, 200); assert.equal(b.status, 200);
  assert.equal(wins.length, 1, JSON.stringify([a.body, b.body]));
  const win = wins[0].body;
  assert.equal(win.wave.id, s.body.wave.id);
  assert.equal(win.wave.project, 'rw-a');
  assert.equal(win.wave.input_fp, s.body.wave.input_fp);
  assert.deepEqual(win.wave.idea_ids, ['i1', 'i2']);
  assert.equal(win.wave.claimed_at, NOW);
  assert.deepEqual(win.ideas.map((i) => [i.id, i.title, i.version, i.lane]).sort(), [['i1', 'First idea', 1, 'ideas'], ['i2', 'Second idea', 1, 'ideas']]);
  assert.deepEqual(win.decisions.map((d) => d.title).sort(), ['Decision d1', 'Decision d2']);
  assert.equal(win.decisions_max_updated_at, ago(5));
  assert.equal(win.decisions_truncated, false);
  assert.equal(win.repo, REPO);
  const w = row(o.db, s.body.wave.id);
  assert.equal(w.status, 'shaping');
  assert.ok(['hub-1', 'hub-2'].includes(w.claimed_by));
  assert.equal((await claim(o.DB, 'hub-3')).body.wave, null, 'nothing else to claim');
  // A project with no projects row: repo null.
  o.db.prepare('DELETE FROM projects WHERE project = ?').run('rw-b');
  idea(o.db, 'b1', { project: 'rw-b' });
  await start(o.DB, 'rw-b', ['b1']);
  const nb = await claim(o.DB, 'hub-1');
  assert.equal(nb.body.wave.project, 'rw-b');
  assert.equal(nb.body.repo, null);
  assert.equal((await claim(o.DB, 'bad box!')).status, 400);
});

test('R7 release by the claiming box -> requested; another box -> 409; unknown -> 404', async (t) => {
  const o = await open(t); if (!o) return;
  idea(o.db, 'i1');
  const s = await start(o.DB, 'rw-a', ['i1']);
  await claim(o.DB, 'hub-1');
  const other = await call(o.DB, 'POST', '/api/roadmap/waves/release', { id: s.body.wave.id, box: 'hub-2' });
  assert.equal(other.status, 409);
  assert.equal(row(o.db, s.body.wave.id).status, 'shaping');
  const r = await call(o.DB, 'POST', '/api/roadmap/waves/release', { id: s.body.wave.id, box: 'hub-1' });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.released, 1);
  const w = row(o.db, s.body.wave.id);
  assert.equal(w.status, 'requested');
  assert.equal(w.claimed_by, null);
  assert.equal(w.claimed_at, null);
  const again = await call(o.DB, 'POST', '/api/roadmap/waves/release', { id: s.body.wave.id, box: 'hub-1' });
  assert.equal(again.status, 409, 'not shaping any more');
  assert.equal(again.body.wave.status, 'requested');
  const none = await call(o.DB, 'POST', '/api/roadmap/waves/release', { id: 'w-none', box: 'hub-1' });
  assert.equal(none.status, 404);
});

test('R8 result draft -> 200; a second result -> 409 unchanged; another box -> 409', async (t) => {
  const o = await open(t); if (!o) return;
  idea(o.db, 'i1'); idea(o.db, 'i2');
  const s = await start(o.DB, 'rw-a', ['i1', 'i2']);
  await claim(o.DB, 'hub-1');
  const foreign = await result(o.DB, { id: s.body.wave.id, box: 'hub-2', status: 'draft', draft: DRAFT3, model: 'stub-model', cost_usd: 0.1, spec_fp: HEX('a') });
  assert.equal(foreign.status, 409, 'a box that does not hold the claim');
  assert.equal(row(o.db, s.body.wave.id).status, 'shaping');
  const r = await result(o.DB, { id: s.body.wave.id, box: 'hub-1', status: 'draft', draft: DRAFT3, model: 'stub-model', cost_usd: 0.42, spec_fp: HEX('a') });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.wave.status, 'draft');
  const w = row(o.db, s.body.wave.id);
  assert.equal(w.status, 'draft');
  assert.equal(w.model, 'stub-model');
  assert.equal(w.cost_usd, 0.42);
  assert.equal(w.spec_fp, HEX('a'));
  assert.equal(w.input_fp, `${s.body.wave.input_fp}:${HEX('a')}`);
  assert.deepEqual(JSON.parse(w.draft), DRAFT3);
  const second = await result(o.DB, { id: s.body.wave.id, box: 'hub-1', status: 'failed', error: 'late', spec_fp: HEX('b') });
  assert.equal(second.status, 409);
  assert.equal(second.body.wave.status, 'draft');
  assert.deepEqual(JSON.parse(row(o.db, s.body.wave.id).draft), DRAFT3, 'nothing overwritten');
  assert.equal(row(o.db, s.body.wave.id).spec_fp, HEX('a'));
  // Absent cost is stored NULL, never 0 (D11); a negative cost is refused.
  idea(o.db, 'i3');
  const s2 = await start(o.DB, 'rw-a', ['i3']);
  await claim(o.DB, 'hub-1');
  const neg = await result(o.DB, { id: s2.body.wave.id, box: 'hub-1', status: 'failed', error: 'x', cost_usd: -1, spec_fp: HEX('c') });
  assert.equal(neg.status, 400);
  assert.equal(neg.body.field, 'cost_usd');
  const f = await result(o.DB, { id: s2.body.wave.id, box: 'hub-1', status: 'failed', error: 'model call exited rc 1', spec_fp: HEX('c') });
  assert.equal(f.status, 200, JSON.stringify(f.body));
  assert.equal(row(o.db, s2.body.wave.id).cost_usd, null);
  assert.equal(row(o.db, s2.body.wave.id).error, 'model call exited rc 1');
});

test('R8b result input checks: status, spec_fp, model, a failed result with no error', async (t) => {
  const o = await open(t); if (!o) return;
  idea(o.db, 'i1');
  const s = await start(o.DB, 'rw-a', ['i1']);
  await claim(o.DB, 'hub-1');
  const base = { id: s.body.wave.id, box: 'hub-1', model: 'stub-model', spec_fp: HEX('a') };
  assert.equal((await result(o.DB, { ...base, status: 'approved' })).body.field, 'status');
  assert.equal((await result(o.DB, { ...base, status: 'empty', spec_fp: 'abc' })).body.field, 'spec_fp');
  assert.equal((await result(o.DB, { ...base, status: 'empty', model: '' })).body.field, 'model');
  assert.equal((await result(o.DB, { ...base, status: 'failed' })).body.field, 'error');
  assert.equal((await result(o.DB, { ...base, status: 'draft', draft: { slices: [] } })).status, 400, 'a draft needs a slice');
  assert.equal(row(o.db, s.body.wave.id).status, 'shaping', 'no refused result moved the wave');
});

test('R9 result empty -> empty, terminal: no claim, a second result -> 409', async (t) => {
  const o = await open(t); if (!o) return;
  idea(o.db, 'i1');
  const s = await start(o.DB, 'rw-a', ['i1']);
  await claim(o.DB, 'hub-1');
  const r = await result(o.DB, { id: s.body.wave.id, box: 'hub-1', status: 'empty', draft: { slices: [], notes: 'nothing new' }, model: 'stub-model', cost_usd: 0.05, spec_fp: HEX('d') });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  const w = row(o.db, s.body.wave.id);
  assert.equal(w.status, 'empty');
  assert.equal(w.cost_usd, 0.05);
  // TEST-CHANGE (BH-11684): owned-field asserts in place of a whole-object deep-equal (payload-pin lint).
  const d = JSON.parse(w.draft);
  assert.deepEqual(d.slices, [], 'an empty result stores no slice');
  assert.equal(d.notes, 'nothing new');
  assert.equal((await claim(o.DB, 'hub-1')).body.wave, null, 'empty is not claimable');
  const again = await result(o.DB, { id: s.body.wave.id, box: 'hub-1', status: 'draft', draft: DRAFT3, model: 'm', spec_fp: HEX('d') });
  assert.equal(again.status, 409);
  assert.equal(again.body.wave.status, 'empty');
  // The same ideas again reuse the empty row (terminal, no new spend).
  const re = await start(o.DB, 'rw-a', ['i1']);
  assert.equal(re.body.reused, true);
  assert.equal(re.body.wave.id, s.body.wave.id);
});

test('R10 draft round trip: GET /:id, GET ?input_fp=, approve; blocked_by at itself -> 400', async (t) => {
  const o = await open(t); if (!o) return;
  idea(o.db, 'i1', { title: 'One' }); idea(o.db, 'i2', { title: 'Two' });
  const { id, s, r } = await shaped(o, ['i1', 'i2'], HEX('e'), { status: 'draft', draft: DRAFT3 });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  const g = await call(o.DB, 'GET', `/api/roadmap/waves/${id}?project=rw-a`);
  assert.equal(g.status, 200, JSON.stringify(g.body));
  assert.deepEqual(g.body.wave.draft, DRAFT3);
  assert.equal(g.body.wave.status, 'draft');
  assert.equal(g.body.wave.model, 'stub-model');
  assert.equal(g.body.wave.cost_usd, 0.25);
  assert.equal(g.body.wave.requested_by, 'operator@example.com');
  assert.deepEqual(g.body.wave.idea_ids, ['i1', 'i2']);
  assert.deepEqual(g.body.ideas.map((i) => [i.id, i.title, i.lane]).sort(), [['i1', 'One', 'ideas'], ['i2', 'Two', 'ideas']]);
  assert.deepEqual(g.body.poll, { ms: 10000, max: 120 });
  const fp = await call(o.DB, 'GET', `/api/roadmap/waves?project=rw-a&input_fp=${s.body.wave.input_fp}:${HEX('e')}`);
  assert.equal(fp.status, 200, JSON.stringify(fp.body));
  assert.deepEqual(fp.body.waves.map((w) => w.id), [id]);
  assert.deepEqual(fp.body.waves[0].draft, DRAFT3, 'the lookup carries the draft');
  const ap = await call(o.DB, 'POST', '/api/roadmap/waves/approve', { id, project: 'rw-a', expected_status: 'draft', actor: 'operator@example.com' });
  assert.equal(ap.status, 200, JSON.stringify(ap.body));
  assert.equal(ap.body.wave.slice_count, 3);
  // A slice blocked by itself is refused; the row stays shaping.
  idea(o.db, 'i9');
  const s9 = await start(o.DB, 'rw-a', ['i9']);
  await claim(o.DB, 'hub-1');
  const self = { slices: [slice(1), slice(2, [2])], notes: '' };
  const bad = await result(o.DB, { id: s9.body.wave.id, box: 'hub-1', status: 'draft', draft: self, model: 'm', spec_fp: HEX('e') });
  assert.equal(bad.status, 400);
  assert.match(bad.body.field, /blocked_by/);
  assert.equal(row(o.db, s9.body.wave.id).status, 'shaping');
  // Extra keys are dropped: the stored JSON is the contract format exactly.
  const extra = { slices: [{ ...slice(1), priority: 'high' }], notes: 'n', other: 1 };
  const ok = await result(o.DB, { id: s9.body.wave.id, box: 'hub-1', status: 'draft', draft: extra, model: 'm', spec_fp: HEX('e') });
  assert.equal(ok.status, 200, JSON.stringify(ok.body));
  assert.deepEqual(JSON.parse(row(o.db, s9.body.wave.id).draft), { slices: [slice(1)], notes: 'n' });
});

test('R10b a rejected row holds X:S: a new X row shaped with S is stored X:S:<id>; the lookup returns both', async (t) => {
  const o = await open(t); if (!o) return;
  idea(o.db, 'i1');
  const first = await shaped(o, ['i1'], HEX('f'), { status: 'draft', draft: DRAFT3 });
  const rj = await call(o.DB, 'POST', '/api/roadmap/waves/reject', { id: first.id, project: 'rw-a', actor: 'operator@example.com' });
  assert.equal(rj.status, 200, JSON.stringify(rj.body));
  const second = await shaped(o, ['i1'], HEX('f'), { status: 'draft', draft: DRAFT3 });
  assert.notEqual(second.id, first.id, 'a rejected row is not reused');
  assert.equal(second.r.status, 200, JSON.stringify(second.r.body));
  const X = second.s.body.wave.input_fp;
  assert.equal(row(o.db, first.id).input_fp, `${X}:${HEX('f')}`);
  assert.equal(row(o.db, second.id).input_fp, `${X}:${HEX('f')}:${second.id}`);
  const fp = await call(o.DB, 'GET', `/api/roadmap/waves?project=rw-a&input_fp=${X}:${HEX('f')}`);
  assert.deepEqual(fp.body.waves.map((w) => w.id).sort(), [first.id, second.id].sort());
  // The suffixed row is still reused by the same ideas.
  const again = await start(o.DB, 'rw-a', ['i1']);
  assert.equal(again.body.reused, true);
  assert.equal(again.body.wave.id, second.id);
});

test('R11 settings: each row moves its cap; out of range falls back; the stale window is at least 30', async (t) => {
  const o = await open(t); if (!o) return;
  const v = (k) => (o.db.prepare('SELECT value FROM settings WHERE key = ?').get(k) || {}).value;
  assert.equal(v('roadmap.wave_max_ideas'), '8');
  assert.equal(v('roadmap.wave_shape_stale_min'), '60');
  assert.equal(v('roadmap.wave_decisions_max'), '100');
  assert.equal(v('roadmap.wave_list_limit'), '20');
  assert.equal(v('roadmap.wave_fp_limit'), '5');
  assert.equal(v('roadmap.wave_view_poll_s'), '10');
  assert.equal(v('roadmap.wave_view_poll_max'), '120');
  // The stale window: 59 minutes is not claimable, 61 is.
  wave(o.db, 'w59', { status: 'shaping', updated_at: ago(59), claimed_by: 'dead' });
  assert.equal((await claim(o.DB)).body.wave, null, '59 minutes is fresh');
  wave(o.db, 'w61', { status: 'shaping', updated_at: ago(61), claimed_by: 'dead' });
  assert.equal((await claim(o.DB)).body.wave.id, 'w61', '61 minutes is stale');
  // The row moves the window: at 45 minutes the 59 minute row is stale.
  setting(o.db, 'roadmap.wave_shape_stale_min', 45);
  assert.equal((await claim(o.DB)).body.wave.id, 'w59', 'a 45 minute window');
  // Out of range (above 1440) falls back to 60.
  wave(o.db, 'w50', { status: 'shaping', updated_at: ago(50), claimed_by: 'dead' });
  setting(o.db, 'roadmap.wave_shape_stale_min', 5000);
  assert.equal((await claim(o.DB)).body.wave, null, '5000 falls back to 60: 50 minutes is fresh');
});

test('R11b settings: max ideas, decisions, list, fp limit and poll', async (t) => {
  const o = await open(t); if (!o) return;
  for (const id of ['a1', 'a2', 'a3']) idea(o.db, id);
  setting(o.db, 'roadmap.wave_max_ideas', 2);
  const three = await start(o.DB, 'rw-a', ['a1', 'a2', 'a3']);
  assert.equal(three.status, 400);
  assert.equal(three.body.max_ideas, 2);
  setting(o.db, 'roadmap.wave_max_ideas', 999);
  const fall = await call(o.DB, 'GET', '/api/roadmap/waves?project=rw-a&limit=0');
  assert.equal(fall.body.max_ideas, 8, 'out of range falls back to 8');
  setting(o.db, 'roadmap.wave_max_ideas', 3);
  assert.equal((await start(o.DB, 'rw-a', ['a1', 'a2', 'a3'])).status, 201);
  // decisions
  for (let i = 0; i < 4; i++) decision(o.db, `d${i}`, { updated_at: ago(i) });
  setting(o.db, 'roadmap.wave_decisions_max', 2);
  const c = await claim(o.DB);
  assert.equal(c.body.decisions.length, 2);
  assert.equal(c.body.decisions_truncated, true);
  assert.equal(c.body.decisions_max_updated_at, NOW);
  // list
  for (let i = 0; i < 4; i++) wave(o.db, `l${i}`, { updated_at: ago(100 + i), draft: DRAFT3, status: 'draft' });
  setting(o.db, 'roadmap.wave_list_limit', 2);
  const l = await call(o.DB, 'GET', '/api/roadmap/waves?project=rw-a');
  assert.equal(l.status, 200);
  assert.equal(l.body.waves.length, 2);
  assert.equal(l.body.waves[0].draft, undefined, 'the list omits the draft');
  const withSlices = (await call(o.DB, 'GET', '/api/roadmap/waves?project=rw-a&limit=50')).body.waves.find((w) => w.id === 'l0');
  assert.equal(withSlices.slice_count, 3);
  setting(o.db, 'roadmap.wave_list_limit', 0);
  assert.equal((await call(o.DB, 'GET', '/api/roadmap/waves?project=rw-a')).body.waves.length, 5, 'out of range falls back to 20');
  assert.equal((await call(o.DB, 'GET', '/api/roadmap/waves?project=rw-a&limit=51')).status, 400);
  // fp limit
  const X = HEX('1');
  for (let i = 0; i < 4; i++) wave(o.db, `f${i}`, { input_fp: `${X}:${HEX('2')}${i ? `:f${i}` : ''}`, updated_at: ago(200 + i), status: 'draft', draft: DRAFT3 });
  setting(o.db, 'roadmap.wave_fp_limit', 3);
  assert.equal((await call(o.DB, 'GET', `/api/roadmap/waves?project=rw-a&input_fp=${X}:${HEX('2')}`)).body.waves.length, 3);
  setting(o.db, 'roadmap.wave_fp_limit', 2);
  assert.equal((await call(o.DB, 'GET', `/api/roadmap/waves?project=rw-a&input_fp=${X}:${HEX('2')}`)).body.waves.length, 2);
  assert.equal((await call(o.DB, 'GET', '/api/roadmap/waves?project=rw-a&input_fp=zz')).status, 400);
  // poll
  setting(o.db, 'roadmap.wave_view_poll_s', 30);
  setting(o.db, 'roadmap.wave_view_poll_max', 7);
  assert.deepEqual((await call(o.DB, 'GET', '/api/roadmap/waves/l0?project=rw-a')).body.poll, { ms: 30000, max: 7 });
  setting(o.db, 'roadmap.wave_view_poll_s', 1);
  assert.deepEqual((await call(o.DB, 'GET', '/api/roadmap/waves/l0?project=rw-a')).body.poll, { ms: 10000, max: 7 }, 'out of range falls back');
});

test('R11c a stale window of 5 is clamped to 30 minutes', async (t) => {
  const o = await open(t); if (!o) return;
  setting(o.db, 'roadmap.wave_shape_stale_min', 5);
  wave(o.db, 'w29', { status: 'shaping', updated_at: ago(29), claimed_by: 'dead' });
  assert.equal((await claim(o.DB)).body.wave, null, '29 minutes is inside the 30 minute floor');
  wave(o.db, 'w31', { status: 'shaping', updated_at: ago(31), claimed_by: 'dead' });
  assert.equal((await claim(o.DB)).body.wave.id, 'w31', '31 minutes is past the 30 minute floor');
});

test('R12 EXPLAIN QUERY PLAN over 2,000 waves and 500 ideas: every read uses its index', async (t) => {
  if (!R) { assert.fail('src/routes/roadmap-waves.js does not load'); return; }
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable on this runtime'); return; }
  const { db } = o;
  const STATUSES = ['requested', 'shaping', 'draft', 'empty', 'failed', 'rejected', 'approved', 'filing', 'filed'];
  db.exec('BEGIN');
  const wv = db.prepare(`INSERT INTO roadmap_waves (id, project, status, input_fp, idea_ids, created_at, updated_at) VALUES (?,?,?,?,?,?,?)`);
  for (let i = 0; i < 2000; i++) wv.run(`w-${i}`, `proj-${i % 20}`, STATUSES[i % STATUSES.length], `${String(i).padStart(64, '0')}`, '["i-1"]', ago(i), ago(i));
  const iv = db.prepare(`INSERT INTO roadmap_ideas (id, project, title, source, lane, version, created_by, created_at, updated_at) VALUES (?,?,?,?,?,?,?,?,?)`);
  for (let i = 0; i < 500; i++) iv.run(`i-${i}`, `proj-${i % 20}`, `t${i}`, 's', 'ideas', 1, 'x', NOW, NOW);
  const dv = db.prepare(`INSERT INTO roadmap_decisions (id, project, kind, title, status, created_at, updated_at) VALUES (?,?,?,?,?,?,?)`);
  for (let i = 0; i < 500; i++) dv.run(`d-${i}`, `proj-${i % 20}`, i % 2 ? 'log' : 'open', `t${i}`, 'open', NOW, ago(i));
  db.exec('COMMIT');
  db.exec('ANALYZE');
  const plan = (sql, binds) => db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all(...binds).map((r) => r.detail);
  const fp = HEX('0');
  const cases = [
    ['claim read', R.CLAIM_SQL, [ago(60)], 'idx_roadmap_waves_status'],
    ['list read', R.LIST_SQL, ['proj-1', 20], 'idx_roadmap_waves_project'],
    ['reuse read', R.REUSE_SQL, ['proj-1', fp], 'ux_roadmap_waves_fp'],
    ['input_fp lookup', R.FP_SQL, ['proj-1', `${fp}:${HEX('1')}`, 5], 'ux_roadmap_waves_fp'],
    ['decisions read', R.DECISIONS_SQL, ['proj-1', 100], 'idx_roadmap_decisions_project'],
    ['start ideas read', R.IDEAS_FOR_WAVE_SQL, ['proj-1', 'i-1'], 'sqlite_autoindex_roadmap_ideas_1'],
  ];
  for (const [name, sql, binds, idx] of cases) {
    const p = plan(sql, binds);
    assert.ok(p.some((d) => d.includes(idx)), `${name} uses ${idx}: ${p.join(' | ')}`);
    assert.ok(!p.some((d) => /^SCAN roadmap_(waves|ideas|decisions)\b(?!.*USING)/.test(d)), `${name} scans no roadmap table: ${p.join(' | ')}`);
  }
});

test('R13 GET /:id with another project -> 404; a bad id or project -> 400', async (t) => {
  const o = await open(t); if (!o) return;
  idea(o.db, 'i1');
  const s = await start(o.DB, 'rw-a', ['i1']);
  const g = await call(o.DB, 'GET', `/api/roadmap/waves/${s.body.wave.id}?project=rw-b`);
  assert.equal(g.status, 404);
  assert.equal(g.body.wave, undefined, 'the wrong tenant reads no wave');
  const own = await call(o.DB, 'GET', `/api/roadmap/waves/${s.body.wave.id}?project=rw-a`);
  assert.equal(own.status, 200);
  assert.equal(own.body.wave.status, 'requested');
  assert.equal(own.body.wave.draft, null);
  assert.equal((await call(o.DB, 'GET', `/api/roadmap/waves/${s.body.wave.id}`)).status, 400);
  assert.equal((await call(o.DB, 'GET', '/api/roadmap/waves/bad%20id?project=rw-a')).status, 400);
  // The list of another project holds 0 rows of this one.
  assert.deepEqual((await call(o.DB, 'GET', '/api/roadmap/waves?project=rw-b')).body.waves, []);
});

test('R14 route order: wave-file paths stay with their family; /waves/w-1 reaches this family', () => {
  assert.ok(R && WF, 'both route modules load');
  const issues = matchRoute(ROUTES, 'GET', '/api/roadmap/waves/issues');
  assert.ok(issues && WF.routes.includes(issues.entry), 'GET /waves/issues is the wave-file route');
  for (const verb of ['approve', 'reject', 'file-claim', 'filed', 'file-done']) {
    const hit = matchRoute(ROUTES, 'POST', `/api/roadmap/waves/${verb}`);
    assert.ok(hit && WF.routes.includes(hit.entry), `POST ${verb} is the wave-file route`);
  }
  for (const verb of ['claim', 'release', 'result']) {
    const hit = matchRoute(ROUTES, 'POST', `/api/roadmap/waves/${verb}`);
    assert.ok(hit && R.routes.includes(hit.entry), `POST ${verb} is this family`);
  }
  const one = matchRoute(ROUTES, 'GET', '/api/roadmap/waves/w-1');
  assert.ok(one && R.routes.includes(one.entry), 'GET /waves/w-1 is this family');
  const list = matchRoute(ROUTES, 'GET', '/api/roadmap/waves');
  assert.ok(list && R.routes.includes(list.entry));
  const make = matchRoute(ROUTES, 'POST', '/api/roadmap/waves');
  assert.ok(make && R.routes.includes(make.entry));
});

test('R15 the reuse and claim decision table', async (t) => {
  const o = await open(t); if (!o) return;
  idea(o.db, 'i1'); idea(o.db, 'i2');
  const X = await fpOf([['i1', 1], ['i2', 1]]);
  const S = HEX('9');
  // No reuse: rejected or failed at X:S, a near miss X0, another project.
  wave(o.db, 'rej', { status: 'rejected', input_fp: `${X}:${S}`, ideas: ['i1', 'i2'] });
  wave(o.db, 'fail', { status: 'failed', input_fp: `${X}:${HEX('8')}`, ideas: ['i1', 'i2'] });
  wave(o.db, 'near', { status: 'draft', input_fp: `${X}0`, ideas: ['i1', 'i2'] });
  wave(o.db, 'far', { status: 'draft', input_fp: X, project: 'rw-b', ideas: ['i1', 'i2'] });
  const r1 = await start(o.DB, 'rw-a', ['i1', 'i2']);
  assert.equal(r1.status, 201, `no reuse of rejected, failed, near miss or another project: ${JSON.stringify(r1.body)}`);
  // Reuse: requested, shaping, draft at X:S, empty, a collision suffix.
  for (const [st, fp] of [['shaping', X], ['draft', `${X}:${HEX('6')}`], ['empty', `${X}:${HEX('7')}`], ['approved', `${X}:${S}:x`]]) {
    o.db.prepare('DELETE FROM roadmap_waves WHERE id = ?').run(r1.body.wave.id);
    o.db.prepare('DELETE FROM roadmap_waves WHERE id = ?').run('keep');
    wave(o.db, 'keep', { status: st, input_fp: fp, ideas: ['i1', 'i2'] });
    const r = await start(o.DB, 'rw-a', ['i1', 'i2']);
    assert.equal(r.body.reused, true, `${st} at ${fp.slice(64) || 'X'} is reused`);
    assert.equal(r.body.wave.id, 'keep');
  }
  // Claim: not claimable for any status past shaping, nor a shaping row at the edge.
  const o2 = await openDb();
  for (const st of ['draft', 'empty', 'failed', 'rejected', 'approved', 'filing', 'filed']) wave(o2.db, `s-${st}`, { status: st, updated_at: ago(600) });
  wave(o2.db, 'edge', { status: 'shaping', updated_at: ago(60), claimed_by: 'dead' });
  wave(o2.db, 'fresh', { status: 'shaping', updated_at: ago(1), claimed_by: 'dead' });
  assert.equal((await claim(o2.DB)).body.wave, null, 'the edge is strict, and no other status is claimable');
  wave(o2.db, 'old-req', { status: 'requested', updated_at: ago(9000) });
  assert.equal((await claim(o2.DB)).body.wave.id, 'old-req', 'a requested row of any age');
});
