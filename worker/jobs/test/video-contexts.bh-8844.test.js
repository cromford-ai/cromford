// BH-8844 T5: the video_contexts table behind GET/PUT /api/video-contexts —
// the fleet store of a paid video transcript, so any box replays it with no
// download and no Deepgram call. Driven through the REAL worker.fetch on
// node:sqlite with the composed jobs schema (worker/jobs/schema.d/).
//   W1 GET an unknown key -> 404; a bad key -> 400; no bearer -> 401
//   W2 PUT a partial then GET -> the same context, complete 0; PUT complete ->
//      complete 1; PUT partial again -> stored false and the complete record stays
//   W3 PUT over video.context_max_chars (a row of 100) -> 413 and no row
//   W4 PUT a context that is not an object -> 400
//   W5 EXPLAIN QUERY PLAN of the GET and of the upsert on 10,000 seeded rows
//      uses sqlite_autoindex_video_contexts_1, no SCAN video_contexts
//   W6 the route table holds both routes
//   W7 no settings row -> the 1,500,000 bound
//   W8 the body shape the shell writer vl_store_put sends: exactly
//      {key, complete, context, project, ticket}
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import worker, { ROUTES } from '../src/index.js';
import { matcherSignature } from '../src/lib/router.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { plan, fullScans } from './lib/d1-volume.bh-6727.js';

const SECRET = 'tok-fixture-bh8844';
const KEY_MAX = 'video.context_max_chars';

async function fresh(t) {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  return o;
}
function call(DB, path, { method = 'GET', body, bearer = true } = {}) {
  return worker.fetch(new Request(`https://jobs.test${path}`, {
    method,
    headers: { ...(bearer ? { authorization: `Bearer ${SECRET}` } : {}), 'content-type': 'application/json' },
    ...(body === undefined ? {} : { body: typeof body === 'string' ? body : JSON.stringify(body) }),
  }), { DB, HARNESS_SECRET: SECRET }).then(async (res) => ({ status: res.status, body: await res.json().catch(() => null) }));
}
const get = (DB, key) => call(DB, `/api/video-contexts?key=${encodeURIComponent(key)}`);
// W8: the one body shape, the same 5 keys the shell writer sends.
const body = (key, complete, context) => ({ key, complete, context, project: 'cromford', ticket: 'BH-8844' });
const put = (DB, b) => call(DB, '/api/video-contexts', { method: 'PUT', body: b });
const rowOf = (db, key) => db.prepare('SELECT * FROM video_contexts WHERE media_key = ?').get(key);
const setMax = (db, v) => db.prepare(
  "INSERT INTO settings (key,value,note,actor,updated_at) VALUES (?,?,'t','t','2026-12-15T00:00:00Z') ON CONFLICT(key) DO UPDATE SET value = excluded.value",
).run(KEY_MAX, String(v));

const PARTIAL = { lines: [{ t: 0, text: 'S0: hello' }], title: 'Form bug', durationSec: 75, transcribedSec: 75, capped: false, transcriber: 'deepgram' };
const COMPLETE = { ...PARTIAL, points: [{ t: 3, text: 'the form drops the email' }], frames: [3] };

test('W1 unknown key 404, bad key 400, no bearer 401', async (t) => {
  const o = await fresh(t); if (!o) return;
  const r = await get(o.DB, 'loom:bh8844fixturevideo00000000000001');
  assert.equal(r.status, 404, JSON.stringify(r.body));
  assert.equal(r.body.error, 'not_found');
  for (const k of ['', 'loom:', 'wistia:123', 'loom:abc?x=1', 'https://loom.com/share/abc', `loom:${'a'.repeat(129)}`]) {
    const b = await get(o.DB, k);
    assert.equal(b.status, 400, `key ${JSON.stringify(k)}: ${JSON.stringify(b.body)}`);
  }
  const n = await call(o.DB, '/api/video-contexts?key=loom:abc', { bearer: false });
  assert.equal(n.status, 401);
  const np = await call(o.DB, '/api/video-contexts', { method: 'PUT', body: body('loom:abc', 1, COMPLETE), bearer: false });
  assert.equal(np.status, 401);
  assert.equal(rowOf(o.db, 'loom:abc'), undefined, 'no bearer writes no row');
});

test('W2 a partial never replaces a complete record', async (t) => {
  const o = await fresh(t); if (!o) return;
  const key = 'loom:bh8844fixturevideo00000000000001';
  let r = await put(o.DB, body(key, 0, PARTIAL));
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.deepEqual(r.body, { key, complete: 0, stored: true });
  r = await get(o.DB, key);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.key, key);
  assert.equal(r.body.complete, 0);
  assert.deepEqual(r.body.context, PARTIAL);
  assert.match(r.body.updated_at, /^\d{4}-\d\d-\d\dT/);
  const row = rowOf(o.db, key);
  assert.equal(row.project, 'cromford');
  assert.equal(row.ticket, 'BH-8844');
  assert.equal(row.chars, JSON.stringify(PARTIAL).length);

  r = await put(o.DB, body(key, 1, COMPLETE));
  assert.deepEqual(r.body, { key, complete: 1, stored: true });
  r = await get(o.DB, key);
  assert.equal(r.body.complete, 1);
  assert.deepEqual(r.body.context, COMPLETE);

  r = await put(o.DB, body(key, 0, { ...PARTIAL, title: 'late partial' }));
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.deepEqual(r.body, { key, complete: 1, stored: false });
  r = await get(o.DB, key);
  assert.equal(r.body.complete, 1, 'the complete record stays');
  assert.deepEqual(r.body.context, COMPLETE);

  // A complete PUT does replace a complete record (a re-run with new points).
  const NEWER = { ...COMPLETE, points: [] };
  r = await put(o.DB, body(key, 1, NEWER));
  assert.deepEqual(r.body, { key, complete: 1, stored: true });
  assert.deepEqual((await get(o.DB, key)).body.context, NEWER);
  // complete as a boolean is accepted too.
  r = await put(o.DB, body('youtube:dQw4w9WgXcQ', true, PARTIAL));
  assert.deepEqual(r.body, { key: 'youtube:dQw4w9WgXcQ', complete: 1, stored: true });
});

test('W3 a context over video.context_max_chars is 413 and writes no row', async (t) => {
  const o = await fresh(t); if (!o) return;
  setMax(o.db, 100);
  const big = { ...PARTIAL, lines: Array.from({ length: 20 }, (_, i) => ({ t: i, text: `line ${i}` })) };
  assert.ok(JSON.stringify(big).length > 100);
  const r = await put(o.DB, body('loom:big1', 1, big));
  assert.equal(r.status, 413, JSON.stringify(r.body));
  assert.equal(rowOf(o.db, 'loom:big1'), undefined);
  // Under the bound it is stored.
  const small = { lines: [] };
  assert.equal((await put(o.DB, body('loom:small1', 1, small))).status, 200);
});

test('W4 bad PUT bodies are 400 and write no row', async (t) => {
  const o = await fresh(t); if (!o) return;
  for (const ctx of ['text', [1, 2], null, 5]) {
    const r = await put(o.DB, body('loom:w4', 1, ctx));
    assert.equal(r.status, 400, `context ${JSON.stringify(ctx)}: ${JSON.stringify(r.body)}`);
  }
  assert.equal((await put(o.DB, body('wistia:1', 1, PARTIAL))).status, 400);
  assert.equal((await put(o.DB, { complete: 1, context: PARTIAL })).status, 400);
  assert.equal((await put(o.DB, body('loom:w4', 'yes', PARTIAL))).status, 400);
  assert.equal(o.db.prepare('SELECT COUNT(*) AS n FROM video_contexts').get().n, 0);
});

test('W5 the GET and the upsert use the primary key on 10,000 rows, no SCAN', async (t) => {
  const o = await fresh(t); if (!o) return;
  const { db } = o;
  db.exec('BEGIN');
  const ins = db.prepare(`INSERT INTO video_contexts (media_key, context, complete, chars, project, ticket, box, created_at, updated_at)
                          VALUES (?,?,?,?,?,?,?,?,?)`);
  for (let i = 0; i < 10000; i++) {
    const ctx = JSON.stringify({ lines: [{ t: i, text: `row ${i}` }] });
    ins.run(`loom:k${i}`, ctx, i % 2, ctx.length, `proj-${i % 9}`, `T-${i}`, null, '2026-12-01T00:00:00Z', '2026-12-01T00:00:00Z');
  }
  db.exec('COMMIT');
  db.exec('ANALYZE');
  const log = [];
  const D = {
    prepare(sql) {
      const s = o.DB.prepare(sql);
      let binds = [];
      const api = {
        bind(...v) { binds = v; s.bind(...v); return api; },
        first: (c) => { log.push({ sql, binds }); return s.first(c); },
        all: () => { log.push({ sql, binds }); return s.all(); },
        run: () => { log.push({ sql, binds }); return s.run(); },
      };
      return api;
    },
    batch: (x) => o.DB.batch(x),
  };
  assert.equal((await put(D, body('loom:k777', 1, COMPLETE))).status, 200);
  assert.equal((await get(D, 'loom:k777')).status, 200);
  const stmts = log.filter((r) => /video_contexts/.test(r.sql) && !/^\s*CREATE/i.test(r.sql));
  assert.equal(stmts.length, 2, stmts.map((r) => r.sql).join(' | '));
  for (const r of stmts) {
    const lines = plan(db, r.sql, ...r.binds);
    assert.deepEqual(fullScans(lines, ['video_contexts']), [], `${r.sql.slice(0, 80)}: ${lines.join(' | ')}`);
    if (/^\s*SELECT/i.test(r.sql)) {
      assert.ok(lines.some((l) => /USING INDEX sqlite_autoindex_video_contexts_1/.test(l)), lines.join(' | '));
    }
  }
  // The upsert's conflict target: the same unique index serves the lookup.
  const lines = plan(db, 'SELECT complete FROM video_contexts WHERE media_key = ?', 'loom:k777');
  assert.ok(lines.some((l) => /USING INDEX sqlite_autoindex_video_contexts_1/.test(l)), lines.join(' | '));
  // The settings read is by primary key too.
  const sset = log.filter((r) => /FROM settings/.test(r.sql));
  for (const r of sset) {
    const sl = plan(db, r.sql, ...r.binds);
    assert.deepEqual(fullScans(sl, ['settings']), [], sl.join(' | '));
  }
});

test('W6 the route table holds both routes', () => {
  const sigs = ROUTES.map(([m, x]) => `${m} ${matcherSignature(x)}`);
  assert.ok(sigs.includes('GET /api/video-contexts'), 'GET missing');
  assert.ok(sigs.includes('PUT /api/video-contexts'), 'PUT missing');
  const frag = readFileSync(new URL('./route-table.d/bh-8844-video-contexts.txt', import.meta.url), 'utf8')
    .split('\n').filter((l) => l.trim() && !l.startsWith('#'));
  assert.deepEqual(frag, ['GET /api/video-contexts', 'PUT /api/video-contexts']);
});

test('W7 no settings row -> the 1,500,000 bound', async (t) => {
  const o = await fresh(t); if (!o) return;
  o.db.prepare('DELETE FROM settings WHERE key = ?').run(KEY_MAX);
  const pad = 'x'.repeat(200000);
  assert.equal((await put(o.DB, body('loom:w7a', 1, { lines: [], pad }))).status, 200, 'a 200 KB context is under the fallback');
  const huge = 'x'.repeat(1500001);
  const r = await put(o.DB, body('loom:w7b', 1, { lines: [], huge }));
  assert.equal(r.status, 413, JSON.stringify(r.body));
  assert.equal(rowOf(o.db, 'loom:w7b'), undefined);
  // The seed row equals the code fallback.
  const seed = readFileSync(new URL('../schema.d/', import.meta.url).pathname + seedFile(), 'utf8');
  assert.match(seed, /\('video\.context_max_chars', '1500000'/);
});

test('W8 the PUT body is exactly the 5 keys of vl_store_put', () => {
  assert.deepEqual(Object.keys(body('loom:a', 1, {})).sort(), ['complete', 'context', 'key', 'project', 'ticket']);
  const sh = readFileSync(new URL('../../../bin/lib/video-ledger.sh', import.meta.url), 'utf8');
  assert.match(sh, /\{key: \$k, complete: \$cp, context: \., project: \$p, ticket: \$t\}/);
});

function seedFile() {
  const dir = new URL('../schema.d/', import.meta.url);
  const { readdirSync } = process.getBuiltinModule('node:fs');
  const f = readdirSync(dir).filter((x) => /-bh-8844-video-contexts\.sql$/.test(x));
  assert.equal(f.length, 1, `one bh-8844 fragment, got ${f.join(',')}`);
  return f[0];
}
