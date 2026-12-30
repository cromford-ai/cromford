// BH-8922 T8: GET /api/connections says whether a project is mirrored into the
// hosted board. The real worker.fetch over the real schema; no vendor call.
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../../src/index.js';
import { openDb } from '../lib/d1-sqlite.bh-1030.js';

const SECRET = 'fixture-secret';
const T0 = '2026-12-28T00:00:00Z';

test('each connection row has the mirror state of its own project, with no statement more', async (t) => {
  const opened = await openDb();
  if (!opened) { t.skip('node:sqlite unavailable on this runtime'); return; }
  const { db, DB } = opened;
  const cases = { m1: ['1', 'on'], m2: [' adopted ', 'adopted'], m3: ['0', 'off'], m4: ['yes', 'off'], m5: [null, 'off'] };
  for (const [project, [value]] of Object.entries(cases)) {
    db.prepare(`INSERT INTO projects (project, repo, board_api_prefix, cron_offset, created_at, updated_at)
      VALUES (?,?,NULL,0,?,?)`).run(project, `Acme/${project}`, T0, T0);
    if (value !== null) {
      db.prepare("INSERT INTO settings (key, value, actor, updated_at) VALUES (?,?,'seed-fixture',?)").run(`tracker_mirror.${project}`, value, T0);
    }
  }
  const batches = [];
  const raw = DB.batch.bind(DB);
  DB.batch = (stmts) => { batches.push(stmts.length); return raw(stmts); };
  const res = await worker.fetch(new Request('https://jobs.test/api/connections', { headers: { authorization: `Bearer ${SECRET}` } }),
    { DB, HARNESS_SECRET: SECRET });
  assert.equal(res.status, 200);
  const by = new Map((await res.json()).connections.map((c) => [c.project, c.mirror]));
  for (const [project, [, want]] of Object.entries(cases)) assert.equal(by.get(project), want, project);
  assert.deepEqual(batches, [2], 'one batch of two reads, as before');
});
