// BH-8846: GET /api/metrics/video-dedup, and the media keys of the new video
// sources through both store routes. Driven through the REAL worker.fetch on
// node:sqlite with the composed jobs schema. Each test opens its own database.
//   D1 the ratio is requests / distinct (media key, step); the notes are made
//      by the real writer, vl_cost_row in bin/lib/video-ledger.sh
//   D1p the read uses idx_cost_rows_stage_ts at the BH-6727 volume
//   K1 one key per new prefix is stored and read back; bad keys are 400
import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { openVolumeDb, capturingD1, plan, fullScans } from './lib/d1-volume.bh-6727.js';

const SECRET = 'tok-fixture-bh8846';
const REPO = fileURLToPath(new URL('../../../', import.meta.url));
const DAY = '2099-03-10';
const A = 'loom:bh8846a', B = 'att:' + 'b'.repeat(64);

function call(DB, path, { method = 'GET', body, bearer = true } = {}) {
  return worker.fetch(new Request(`https://jobs.test${path}`, {
    method,
    headers: { ...(bearer ? { authorization: `Bearer ${SECRET}` } : {}), 'content-type': 'application/json' },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  }), { DB, HARNESS_SECRET: SECRET }).then(async (res) => ({ status: res.status, body: await res.json().catch(() => null) }));
}
const audit = async (DB, day = DAY) => {
  const r = await call(DB, `/api/metrics/video-dedup?day=${day}`);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  return r.body;
};

// realRows([[key, step, rc], ...]) — {note, source, stage} of the CSV rows that
// vl_cost_row writes for these calls (COST_ROW_HDR columns 24, 18 and 4).
function realRows(calls) {
  const dir = mkdtempSync(join(tmpdir(), 'bh8846-'));
  try {
    mkdirSync(join(dir, 'logs'));
    execFileSync('bash', ['-c', `. "$REPO/bin/lib/video-context.sh" || exit 1
      while [ $# -gt 0 ]; do vl_cost_row proj TK-1 "$1" "$2" 30 "$3"; shift 3; done`, '_', ...calls.flat().map(String)],
    { env: { PATH: process.env.PATH, HARNESS: dir, REPO }, stdio: ['ignore', 'ignore', 'inherit'] });
    const [head, ...rows] = readFileSync(join(dir, 'logs', 'cost.csv'), 'utf8').trim().split('\n').map((l) => l.split(','));
    assert.equal(rows.length, calls.length);
    assert.equal(rows[0].length, head.length);
    return rows.map((r) => ({ stage: r[3], source: r[17], note: r[23] }));
  } finally { rmSync(dir, { recursive: true, force: true }); }
}
let seq = 0;
function insert(db, rows, ts = `${DAY}T12:00:00Z`) {
  const ins = db.prepare(`INSERT INTO cost_rows (box, row_hash, line_no, ts, project, stage, row_source, note, inserted_at)
                          VALUES ('bh8846-box', ?, ?, ?, 'proj', ?, ?, ?, ?)`);
  for (const r of rows) { seq += 1; ins.run(`bh8846-${seq}`, seq, ts, r.stage, r.source, r.note, ts); }
}

test('D1 the ratio counts billed requests per (media key, step)', async (t) => {
  const o = await openDb(); if (!o) { t.skip('node:sqlite unavailable'); return; }
  const { db, DB } = o;
  let b = await audit(DB);
  assert.equal(b.ratio, null, 'a day with no request has no ratio');
  assert.deepEqual([b.requests, b.distinct, b.repeated, b.worst], [0, 0, 0, null]);

  const [a0, b0, failed] = realRows([[A, 0, 0], [B, 0, 0], [A, 0, 1]]);
  assert.equal(a0.note, `media=${A} step=0 billed_s=30`);
  insert(db, [a0, a0, { ...a0, note: a0.note.replace('billed_s=30', 'billed_s=29.5') }, b0]);
  // Not counted: a failed call, another stage, the day before and the day after.
  assert.equal(failed.source, 'unbilled');
  insert(db, [failed, failed, { ...a0, stage: 'video-points' }]);
  insert(db, [b0, b0], '2099-03-09T23:59:59Z');
  insert(db, [b0, b0, b0], '2099-03-11T00:00:00Z');
  b = await audit(DB);
  assert.equal(b.day, DAY);
  assert.deepEqual([b.requests, b.distinct, b.ratio, b.repeated], [4, 2, 2, 1]);
  assert.equal(b.worst.unit, `media=${A} step=0`);
  assert.equal(b.worst.requests, 3);

  // The synthetic 3x duplicate of the ticket.
  assert.equal((await audit(DB, '2099-03-11')).ratio, 3);
  // A long video is one request per step: no repeat.
  insert(db, realRows([[A, 0, 0], [A, 1, 0], [A, 2, 0]]), '2099-03-12T01:00:00Z');
  b = await audit(DB, '2099-03-12');
  assert.deepEqual([b.requests, b.distinct, b.ratio, b.repeated], [3, 3, 1, 0]);
});

test('D1 the default day is yesterday; a bad day is 400, no bearer is 401', async (t) => {
  const o = await openDb(); if (!o) { t.skip('node:sqlite unavailable'); return; }
  t.mock.timers.enable({ apis: ['Date'], now: Date.parse('2099-03-01T04:50:00Z') });
  const r = await call(o.DB, '/api/metrics/video-dedup');
  assert.equal(r.body.day, '2099-02-28', JSON.stringify(r.body));
  for (const d of ['', 'yesterday', '2099-3-1', '2099-02-30', '2099-13-01', "2099-01-01' OR 1"]) {
    assert.equal((await call(o.DB, `/api/metrics/video-dedup?day=${encodeURIComponent(d)}`)).status, 400, d);
  }
  assert.equal((await call(o.DB, '/api/metrics/video-dedup', { bearer: false })).status, 401);
});

test('D1p the read uses the (stage, ts) index at the seeded volume', async (t) => {
  const o = await openVolumeDb(); if (!o) { t.skip('node:sqlite unavailable'); return; }
  const [a0] = realRows([[A, 0, 0]]);
  insert(o.db, [a0, a0]);
  const log = [];
  assert.equal((await audit(capturingD1(o.db, log))).requests, 2);
  const reads = log.filter((r) => /FROM cost_rows/.test(r.sql));
  assert.equal(reads.length, 1, 'one statement');
  const lines = plan(o.db, reads[0].sql, ...reads[0].binds);
  assert.ok(lines.some((l) => /SEARCH cost_rows USING INDEX idx_cost_rows_stage_ts \(stage=\? AND ts>\? AND ts<\?\)/.test(l)), lines.join(' | '));
  assert.deepEqual(fullScans(lines, ['cost_rows']), [], lines.join(' | '));
});

test('K1 a key of each new source is stored and read back by both routes', async (t) => {
  const o = await openDb(); if (!o) { t.skip('node:sqlite unavailable'); return; }
  const jpeg = Buffer.concat([Buffer.from([0xff, 0xd8, 0xff]), Buffer.from('fixture')]);
  const b64 = Buffer.concat([jpeg, Buffer.alloc((3 - (jpeg.length % 3)) % 3)]).toString('base64');
  const both = (key) => [
    ['/api/video-contexts', { key, complete: 1, context: { lines: [], url: key }, project: 'p', ticket: 't' }],
    ['/api/video-frames', { key, at_ms: 0, jpeg_b64: b64, project: 'p', ticket: 't' }],
  ];
  for (const key of [`gdrive:${'d'.repeat(33)}`, `zoom:${'0'.repeat(64)}`, 'fathom:Ab_c-9', 'vimeo:739142608', B]) {
    for (const [path, body] of both(key)) {
      const p = await call(o.DB, path, { method: 'PUT', body });
      assert.equal(p.status, 200, `${path} PUT ${key}: ${JSON.stringify(p.body)}`);
      const g = await call(o.DB, `${path}?key=${encodeURIComponent(key)}`);
      assert.equal(g.status, 200, `${path} GET ${key}`);
      assert.equal(g.body.key, key);
      if (g.body.context) assert.equal(g.body.context.url, key);
      else assert.equal(g.body.frames.length, 1);
    }
  }
  for (const key of ['wistia:1', 'gdrive-folder:x', 'zoom:abc.def', `vimeo:1?h=x`]) {
    for (const [path, body] of both(key)) {
      assert.equal((await call(o.DB, path, { method: 'PUT', body })).status, 400, `${path} PUT ${key}`);
      assert.equal((await call(o.DB, `${path}?key=${encodeURIComponent(key)}`)).status, 400, `${path} GET ${key}`);
    }
  }
});
