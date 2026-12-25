// BH-10224 (BH-10210.5): the review-bench gate on PUT /api/model-routes.
// Driven through the REAL worker.fetch on node:sqlite with the composed jobs
// schema, so the settings rows the gate reads are the ones the fragment seeds.
//
//   G1 hub PUT review.trivial onto a priced model with no bench row -> 422 with
//      the command to run; model_routes and model_route_changes unchanged
//   G2 a complete=1 row 1 day old -> 200
//   G3 build.execute, stage.review, triage -> 200 with no row (not gated)
//   G4 bench_override_reason "owner ok" -> 200; every new audit row's reason
//      starts with "bench-override: owner ok" (and keeps the body reason)
//   G5 a whitespace-only override -> 422
//   G6 a complete=0 row only -> 422; a complete=1 row 31 days old -> 422;
//      a complete=1 row 29 days old -> 200
//   G7 a row for a prefix-similar model id -> 422
//   G8 confirm:true on an unchanged ladder -> 200; a project override equal to
//      the hub ladder -> 200; a fallback promoted to rung 0 -> 422;
//      review-intent and lead.review and build.review.x are gated
//   G9 review_bench.gate.enabled=0 -> 200; the fragment's settings rows exist
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { DatabaseSync } from 'node:sqlite';
import { jobsSchemaSql } from './lib/jobs-schema.js';

const SECRET = 'test-secret';
const NOW = Date.now();  // determinism: ok the single anchor; every seeded time is an offset from it
const ago = (days) => new Date(NOW - days * 86400e3).toISOString().replace(/\.\d{3}Z$/, 'Z');
const NEW = 'bench-new-model-5';
const OTHER = 'bench-other-model-5';

async function put(DB, body) {
  const res = await worker.fetch(new Request('https://jobs.test/api/model-routes', {
    method: 'PUT',
    headers: { 'content-type': 'application/json', authorization: `Bearer ${SECRET}` },
    body: JSON.stringify(body),
  }), { DB, HARNESS_SECRET: SECRET });
  return { status: res.status, body: await res.json().catch(() => null) };
}

const SCHEMA = jobsSchemaSql();

// The per-file D1 shim of the model-routes suites (bind returns a NEW
// statement, as D1's does: the PUT re-binds one prepared INSERT per rung),
// with batch() as one transaction, as D1's is.
function sqliteDB(db) {
  const prepare = (sql) => {
    const bound = (binds) => ({
      _sql: sql, _binds: binds,
      first: async () => db.prepare(sql).get(...binds) ?? null,
      all: async () => ({ results: db.prepare(sql).all(...binds) }),
      run: async () => {
        const r = db.prepare(sql).run(...binds);
        return { meta: { changes: Number(r.changes) || 0, last_row_id: Number(r.lastInsertRowid) || 0 } };
      },
    });
    return { ...bound([]), bind: (...binds) => bound(binds.map((v) => (v === undefined ? null : v))) };
  };
  return {
    prepare,
    batch: async (xs) => {
      db.exec('BEGIN');
      try {
        const out = xs.map((x) => {
          const r = db.prepare(x._sql).run(...x._binds);
          return { meta: { changes: Number(r.changes) || 0, last_row_id: Number(r.lastInsertRowid) || 0 } };
        });
        db.exec('COMMIT');
        return out;
      } catch (e) { db.exec('ROLLBACK'); throw e; }
    },
  };
}

async function setup() {
  const db = new DatabaseSync(':memory:');
  db.exec(SCHEMA);
  const h = { db, DB: sqliteDB(db) };
  const price = db.prepare(`INSERT OR IGNORE INTO model_prices (model, slug, prompt, completion, source, updated_at)
    VALUES (?, ?, 0.000001, 0.000002, 'test', '2026-12-01T00:00:00Z')`);
  for (const m of [NEW, OTHER, `${NEW}-1`]) price.run(m, m);
  return h;
}

function hubLadder(db, role, rungs) {
  db.prepare("DELETE FROM model_routes WHERE role=? AND project IS NULL").run(role);
  const ins = db.prepare(`INSERT INTO model_routes (scope, project, role, position, model, runner, updated_by, updated_at)
    VALUES ('hub', NULL, ?, ?, ?, 'claude', 'seed', '2026-12-01T00:00:00Z')`);
  rungs.forEach((m, i) => ins.run(role, i, m));
}

function benchRow(db, model, { complete = 1, days = 1, lane = 'review.trivial', run = 'rb-1' } = {}) {
  db.prepare(`INSERT INTO review_bench_results
    (run_id, model, runner, lane, complete, cases, defect_cases, clean_cases, null_cells, run_at, inserted_at)
    VALUES (?, ?, 'claude', ?, ?, 40, 30, 10, 0, ?, ?)`).run(run, model, lane, complete, ago(days), ago(days));
}

const snap = (db) => ({
  routes: db.prepare('SELECT scope, project, role, position, model, runner, updated_by, updated_at FROM model_routes ORDER BY role, coalesce(project,\'\'), position').all(),
  changes: db.prepare('SELECT COUNT(*) n FROM model_route_changes').get().n,
});

const one = (m) => [{ model: m, runner: 'claude' }];

test('G1: a review role PUT onto a model with no bench row is refused 422 and writes nothing', async (t) => {
  const h = await setup(); if (!h) return t.skip('node:sqlite unavailable');
  const { db, DB } = h;
  hubLadder(db, 'review.trivial', [OTHER]);
  const before = snap(db);
  const r = await put(DB, { role: 'review.trivial', ladder: one(NEW), reason: 'try' });
  assert.equal(r.status, 422, JSON.stringify(r.body));
  assert.equal(r.body.command, `bin/review-bench.sh --model ${NEW}@claude --lane review.trivial`);
  assert.deepEqual(r.body.models, [NEW]);
  assert.match(r.body.error, new RegExp(`no review-bench result in the last 30 days for ${NEW}`));
  assert.deepEqual(snap(db), before, 'a 422 leaves model_routes and model_route_changes unchanged');
  db.close();
});

test('G2: a complete=1 row 1 day old lets the same write pass', async (t) => {
  const h = await setup(); if (!h) return t.skip('node:sqlite unavailable');
  const { db, DB } = h;
  hubLadder(db, 'review.trivial', [OTHER]);
  benchRow(db, NEW, { days: 1 });
  const r = await put(DB, { role: 'review.trivial', ladder: one(NEW) });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.route.ladder[0].model, NEW);
  const ch = db.prepare("SELECT reason FROM model_route_changes WHERE role='review.trivial' AND after_model=?").all(NEW);
  assert.equal(ch.length, 1);
  assert.equal(ch[0].reason, null, 'a fresh-bench pass records no override reason');
  db.close();
});

test('G3: a non-review role is not gated', async (t) => {
  const h = await setup(); if (!h) return t.skip('node:sqlite unavailable');
  const { db, DB } = h;
  for (const role of ['build.execute', 'stage.review', 'triage']) {
    const r = await put(DB, { role, ladder: one(NEW) });
    assert.equal(r.status, 200, `${role}: ${JSON.stringify(r.body)}`);
  }
  db.close();
});

test('G4: an override reason lets the write pass and is recorded on every audit row', async (t) => {
  const h = await setup(); if (!h) return t.skip('node:sqlite unavailable');
  const { db, DB } = h;
  hubLadder(db, 'review.trivial', [OTHER]);
  const r = await put(DB, {
    role: 'review.trivial', ladder: [{ model: NEW, runner: 'claude' }, { model: `${NEW}-1`, runner: 'claude' }],
    bench_override_reason: '  owner ok  ', reason: 'swap',
  });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  const ch = db.prepare("SELECT reason FROM model_route_changes WHERE role='review.trivial'").all();
  assert.equal(ch.length, 2);
  for (const c of ch) {
    assert.ok(c.reason.startsWith('bench-override: owner ok'), c.reason);
    assert.equal(c.reason, 'bench-override: owner ok; swap');
  }
  db.close();
});

test('G5: a whitespace-only override does not pass', async (t) => {
  const h = await setup(); if (!h) return t.skip('node:sqlite unavailable');
  const { db, DB } = h;
  hubLadder(db, 'review.trivial', [OTHER]);
  const r = await put(DB, { role: 'review.trivial', ladder: one(NEW), bench_override_reason: '   ' });
  assert.equal(r.status, 422, JSON.stringify(r.body));
  db.close();
});

test('G6: a complete=0 row or a 31-day row is not fresh; a 29-day complete row is', async (t) => {
  const h = await setup(); if (!h) return t.skip('node:sqlite unavailable');
  const { db, DB } = h;
  hubLadder(db, 'review.trivial', [OTHER]);
  benchRow(db, NEW, { complete: 0, days: 1, run: 'rb-partial' });
  let r = await put(DB, { role: 'review.trivial', ladder: one(NEW) });
  assert.equal(r.status, 422, `complete=0 only: ${JSON.stringify(r.body)}`);
  benchRow(db, NEW, { complete: 1, days: 31, run: 'rb-old' });
  r = await put(DB, { role: 'review.trivial', ladder: one(NEW) });
  assert.equal(r.status, 422, `31 days: ${JSON.stringify(r.body)}`);
  benchRow(db, NEW, { complete: 1, days: 29, run: 'rb-29' });
  r = await put(DB, { role: 'review.trivial', ladder: one(NEW) });
  assert.equal(r.status, 200, `29 days: ${JSON.stringify(r.body)}`);
  db.close();
});

test('G7: a row for a prefix-similar model id does not count', async (t) => {
  const h = await setup(); if (!h) return t.skip('node:sqlite unavailable');
  const { db, DB } = h;
  hubLadder(db, 'review.trivial', [OTHER]);
  benchRow(db, NEW, { days: 1 });
  const r = await put(DB, { role: 'review.trivial', ladder: one(`${NEW}-1`) });
  assert.equal(r.status, 422, JSON.stringify(r.body));
  assert.deepEqual(r.body.models, [`${NEW}-1`]);
  db.close();
});

test('G8: unchanged + confirm and a project override equal to the hub pass; a promoted fallback and the other prefixes are gated', async (t) => {
  const h = await setup(); if (!h) return t.skip('node:sqlite unavailable');
  const { db, DB } = h;
  hubLadder(db, 'review.trivial', [OTHER, NEW]);
  let r = await put(DB, { role: 'review.trivial', ladder: [{ model: OTHER, runner: 'claude' }, { model: NEW, runner: 'claude' }], confirm: true });
  assert.equal(r.status, 200, `confirm: ${JSON.stringify(r.body)}`);
  r = await put(DB, { role: 'review.trivial', project: 'proj-a', ladder: [{ model: OTHER, runner: 'claude' }, { model: NEW, runner: 'claude' }] });
  assert.equal(r.status, 200, `project = hub: ${JSON.stringify(r.body)}`);
  // A project override whose rung 0 differs from the hub rung 0 is gated.
  r = await put(DB, { role: 'review.trivial', project: 'proj-b', ladder: one(NEW) });
  assert.equal(r.status, 422, `project rung 0 differs: ${JSON.stringify(r.body)}`);
  // The fallback NEW promoted to rung 0 (hub): rung 0 now names another model.
  r = await put(DB, { role: 'review.trivial', ladder: one(NEW) });
  assert.equal(r.status, 422, `promoted fallback: ${JSON.stringify(r.body)}`);
  // The 422 command names a lane bin/review-bench.sh has a prompt for.
  const lanes = {
    'review-intent': 'review-intent', 'lead.review': 'review-intent', 'lead-review': 'review-intent',
    'review-autopilot': 'review-intent', 'build.review.x': 'review.trivial', 'review.other': 'review.trivial',
  };
  for (const [role, lane] of Object.entries(lanes)) {
    hubLadder(db, role, [OTHER]);
    r = await put(DB, { role, ladder: one(NEW) });
    assert.equal(r.status, 422, `${role}: ${JSON.stringify(r.body)}`);
    assert.equal(r.body.command, `bin/review-bench.sh --model ${NEW}@claude --lane ${lane}`);
  }
  db.close();
});

test('G9: the fragment seeds the gate rows, and review_bench.gate.enabled=0 turns the gate off', async (t) => {
  const h = await setup(); if (!h) return t.skip('node:sqlite unavailable');
  const { db, DB } = h;
  const v = (k) => (db.prepare('SELECT value FROM settings WHERE key=?').get(k) || {}).value;
  assert.equal(String(v('review_bench.gate.enabled')), '1');
  assert.equal(String(v('review_bench.gate.role_prefixes')), 'build.review review. review- lead');
  assert.equal(String(v('review_bench.gate.fresh_days')), '30');
  assert.equal(String(v('review_bench.gate.lane_map')), 'lead=review-intent review-=review-intent');
  // fresh_days is read from its row: 40 makes a 35-day row fresh.
  hubLadder(db, 'review.trivial', [OTHER]);
  benchRow(db, NEW, { days: 35 });
  db.prepare("UPDATE settings SET value='40' WHERE key='review_bench.gate.fresh_days'").run();
  let r = await put(DB, { role: 'review.trivial', ladder: one(NEW) });
  assert.equal(r.status, 200, `fresh_days 40: ${JSON.stringify(r.body)}`);
  db.close();

  const h2 = await setup();
  h2.db.prepare("UPDATE settings SET value='0' WHERE key='review_bench.gate.enabled'").run();
  hubLadder(h2.db, 'review.trivial', [OTHER]);
  r = await put(h2.DB, { role: 'review.trivial', ladder: one(NEW) });
  assert.equal(r.status, 200, `gate off: ${JSON.stringify(r.body)}`);
  h2.db.close();
});
