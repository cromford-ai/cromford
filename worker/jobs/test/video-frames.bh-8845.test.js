// BH-8845: the video_frames table behind GET/PUT /api/video-frames — the fleet
// store of a video's kept stills, so a box that replays a paid video has its
// images with no download. Driven through the REAL worker.fetch on node:sqlite
// with the composed jobs schema (worker/jobs/schema.d/).
//   N1 PUT then GET returns the same bytes; the list has at_ms and chars, in
//      time order, and no bytes; a second PUT of one (key, at_ms) keeps 1 row;
//      the list is bounded by video.frame_list_max
//   N2 a bad key, a bad at_ms, a body that is no JPEG: 400 and no row. Over
//      video.frame_store_max_chars: 413 and no row. No bearer: 401
//   N3 EXPLAIN on 10,000 rows: every statement uses its index, no bare SCAN
//   N4 the retention rule removes a 181-day-old row, keeps a 1-day-old row,
//      and each code fallback equals its seed
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { RULES } from '#retention-rules';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { plan, fullScans } from './lib/d1-volume.bh-6727.js';

const SECRET = 'tok-fixture-bh8845';
const KEY = 'loom:bh8845fixturevideo1';
// The first bytes of a JFIF file, then a marker word: base64 starts with /9j/.
const jpeg = (s) => Buffer.concat([Buffer.from([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10]), Buffer.from(s)]).toString('base64');

async function fresh(t) {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  return o;
}
function call(DB, path, { method = 'GET', body, bearer = true } = {}) {
  return worker.fetch(new Request(`https://jobs.test${path}`, {
    method,
    headers: { ...(bearer ? { authorization: `Bearer ${SECRET}` } : {}), 'content-type': 'application/json' },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  }), { DB, HARNESS_SECRET: SECRET }).then(async (res) => ({ status: res.status, body: await res.json().catch(() => null) }));
}
const list = (DB, key) => call(DB, `/api/video-frames?key=${encodeURIComponent(key)}`);
const one = (DB, key, at) => call(DB, `/api/video-frames?key=${encodeURIComponent(key)}&at_ms=${at}`);
const body = (at_ms, jpeg_b64, key = KEY) => ({ key, at_ms, jpeg_b64, project: 'cromford', ticket: 'BH-8845' });
const put = (DB, b, o = {}) => call(DB, '/api/video-frames', { method: 'PUT', body: b, ...o });
const count = (db) => db.prepare('SELECT COUNT(*) AS n FROM video_frames').get().n;
const setRow = (db, k, v) => db.prepare(
  "INSERT INTO settings (key,value,note,actor,updated_at) VALUES (?,?,'t','t','2026-12-24T00:00:00Z') ON CONFLICT(key) DO UPDATE SET value = excluded.value",
).run(k, String(v));
const seedOf = (db, k) => db.prepare('SELECT value FROM settings WHERE key = ?').get(k)?.value;

test('N1 PUT then GET: the same bytes, a list with no bytes, one row per time', async (t) => {
  const o = await fresh(t); if (!o) return;
  let r = await list(o.DB, KEY);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.deepEqual(r.body.frames, []);
  assert.equal((await put(o.DB, body(30000, jpeg('late')))).status, 200);
  assert.equal((await put(o.DB, body(0, jpeg('first')))).status, 200);
  r = await one(o.DB, KEY, 30000);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.jpeg_b64, jpeg('late'));
  assert.equal(r.body.at_ms, 30000);
  r = await list(o.DB, KEY);
  assert.deepEqual(r.body.frames, [{ at_ms: 0, chars: jpeg('first').length }, { at_ms: 30000, chars: jpeg('late').length }]);
  assert.equal((await put(o.DB, body(0, jpeg('second')))).status, 200);
  assert.equal(count(o.db), 2);
  assert.equal((await one(o.DB, KEY, 0)).body.jpeg_b64, jpeg('second'));
  const row = o.db.prepare('SELECT project, ticket FROM video_frames WHERE at_ms = 0').get();
  assert.equal(`${row.project} ${row.ticket}`, 'cromford BH-8845');
  assert.equal((await one(o.DB, KEY, 5)).status, 404);
  assert.deepEqual((await list(o.DB, 'loom:other1')).body.frames, [], 'another key sees none of it');
  setRow(o.db, 'video.frame_list_max', 1);
  assert.equal((await list(o.DB, KEY)).body.frames.length, 1);
});

test('N2 bad input is 400, too large is 413, no bearer is 401; none writes a row', async (t) => {
  const o = await fresh(t); if (!o) return;
  const good = jpeg('x');
  for (const k of ['', 'wistia:1', 'loom:a?b=1', 'https://loom.com/share/a']) {
    assert.equal((await put(o.DB, body(0, good, k))).status, 400, `PUT key ${k}`);
    assert.equal((await list(o.DB, k)).status, 400, `GET key ${k}`);
  }
  for (const at of [-1, 1.5, '3', null, undefined, 1e12]) assert.equal((await put(o.DB, body(at, good))).status, 400, `at_ms ${at}`);
  for (const at of ['-1', 'x', '1.5', '']) assert.equal((await one(o.DB, KEY, at)).status, 400, `GET at_ms ${at}`);
  const html = Buffer.from('<html>no</html>').toString('base64');
  for (const b of [html, '', null, 5, '/9j/ not base64!', `${good}\n`, '/9j/A']) {
    assert.equal((await put(o.DB, body(0, b))).status, 400, `jpeg_b64 ${JSON.stringify(b)}`);
  }
  assert.equal((await put(o.DB, body(0, good), { bearer: false })).status, 401);
  assert.equal((await call(o.DB, `/api/video-frames?key=${KEY}`, { bearer: false })).status, 401);
  setRow(o.db, 'video.frame_store_max_chars', good.length - 1);
  const r = await put(o.DB, body(0, good));
  assert.equal(r.status, 413, JSON.stringify(r.body));
  assert.equal(count(o.db), 0);
  setRow(o.db, 'video.frame_store_max_chars', good.length);
  assert.equal((await put(o.DB, body(0, good))).status, 200, 'exactly the bound is stored');
});

test('N3 every statement uses its index on 10,000 rows', async (t) => {
  const o = await fresh(t); if (!o) return;
  const { db } = o;
  const ins = db.prepare('INSERT INTO video_frames (media_key, at_ms, chars, project, ticket, created_at, jpeg_b64) VALUES (?,?,?,?,?,?,?)');
  db.exec('BEGIN');
  for (let i = 0; i < 10000; i++) {
    ins.run(`loom:k${Math.floor(i / 12)}`, (i % 12) * 30000, 8, 'p', `T-${i}`, new Date(Date.UTC(2026, 0, 1) + i * 60000).toISOString(), '/9j/AAAA');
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
  assert.equal((await list(D, 'loom:k77')).body.frames.length, 12);
  assert.equal((await one(D, 'loom:k77', 30000)).status, 200);
  assert.equal((await put(D, body(30000, jpeg('n'), 'loom:k77'))).status, 200);
  const stmts = log.filter((r) => /\bvideo_frames\b/.test(r.sql));
  assert.equal(stmts.length, 3, stmts.map((r) => r.sql).join(' | '));
  for (const r of stmts) {
    const lines = plan(db, r.sql, ...r.binds);
    assert.deepEqual(fullScans(lines, ['video_frames']), [], lines.join(' | '));
    if (/^\s*SELECT/i.test(r.sql)) assert.ok(lines.some((l) => /USING INDEX idx_video_frames_key_at/.test(l)), lines.join(' | '));
    assert.ok(!lines.some((l) => /TEMP B-TREE/.test(l)), lines.join(' | '));
  }
  // The upsert replaced the row in place: its conflict target is the unique index.
  assert.equal(count(db), 10000);
  const uniq = db.prepare("SELECT \"unique\" AS u FROM pragma_index_list('video_frames') WHERE name = 'idx_video_frames_key_at'").get();
  assert.equal(uniq?.u, 1);
  const rule = RULES.find((r) => r.rule === 'video_frames.age');
  assert.ok(rule, 'the retention rule exists');
  const rl = plan(db, rule.ids, '2026-01-02T00:00:00Z', 500);
  assert.ok(rl.some((l) => /idx_video_frames_created/.test(l)), rl.join(' | '));
  assert.deepEqual(fullScans(rl, ['video_frames']), []);
});

test('N4 retention removes the old frame, keeps the new one; fallbacks equal seeds', async (t) => {
  const o = await fresh(t); if (!o) return;
  const ago = (d) => new Date(Date.now() - d * 86400e3).toISOString().replace(/\.\d{3}Z$/, 'Z');  // determinism: ok offsets from one now, 1 and 181 days against a 180-day window
  const ins = o.db.prepare("INSERT INTO video_frames (media_key, at_ms, chars, created_at, jpeg_b64) VALUES (?, 0, 8, ?, '/9j/AAAA')");
  ins.run('loom:old1', ago(181)); ins.run('loom:new1', ago(1));
  setRow(o.db, 'retention.dry_run', 0);
  const r = await call(o.DB, '/api/retention/run', { method: 'POST', body: {} });
  assert.equal(r.status, 200, JSON.stringify(r.body).slice(0, 400));
  assert.deepEqual(o.db.prepare('SELECT media_key FROM video_frames').all().map((x) => x.media_key), ['loom:new1']);
  const rule = RULES.find((x) => x.rule === 'video_frames.age');
  assert.equal(String(rule.def), seedOf(o.db, rule.key));
  const { DEFAULTS } = await import('../src/routes/video-frames.js');
  for (const [k, v] of Object.entries(DEFAULTS)) assert.equal(seedOf(o.db, k), String(v), k);
  assert.deepEqual(Object.keys(DEFAULTS).sort(), ['video.frame_list_max', 'video.frame_store_max_chars']);
});
