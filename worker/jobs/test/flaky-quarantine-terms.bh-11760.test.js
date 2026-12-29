// BH-11760 (BH-11757.1): the terms of a quarantine — owner and deadline on
// flaky_quarantine, the index idx_flaky_quarantine_deadline and the knobs
// ci.quarantine.max_days / ci.quarantine.expired_limit.
// Runs over node:sqlite (test/lib/d1-sqlite.bh-1030.js) with the composed
// schema.d, and the columns come through the real ensureColumns (core.d/).
// Each case opens its own database: no shared data, no order dependence.
import test from 'node:test';
import assert from 'node:assert/strict';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { ensureColumns, ADDED_COLUMNS, ADDED_INDEXES } from '../src/lib/core.js';

// A fixed clock: every fixture is an offset from T0, never from the wall clock.
const T0 = Date.parse('2026-12-14T12:00:00Z');
const DAY = 86400e3;
const iso = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, 'Z');

// The two reads of GET /api/metrics/flakes/quarantine/expired (plan T5), as
// fixed SQL text. ?1 = now (or now - max_days for legacy), ?2 = limit + 1,
// ?3 = repo or NULL.
export const EXPIRED_SQL =
  'SELECT repo, test, active, actor, reason, updated_at, owner, deadline FROM flaky_quarantine ' +
  'WHERE active=1 AND deadline IS NOT NULL AND deadline < ?1 AND (?3 IS NULL OR repo=?3) ' +
  'ORDER BY deadline, repo, test LIMIT ?2';
export const LEGACY_SQL =
  'SELECT repo, test, active, actor, reason, updated_at, owner, deadline FROM flaky_quarantine ' +
  'WHERE active=1 AND deadline IS NULL AND updated_at < ?1 AND (?3 IS NULL OR repo=?3) ' +
  'ORDER BY updated_at, repo, test LIMIT ?2';

test('BH-11760 quarantine terms: columns, index, knobs', async (t) => {
  const probe = await openDb();
  if (probe === null) { t.skip('node:sqlite unavailable in this runtime'); return; }

  await t.test('T2: the core.d fragment registers owner, deadline and the deadline index', () => {
    const cols = (ADDED_COLUMNS.flaky_quarantine || []).map(([c, ty]) => `${c} ${ty}`);
    assert.ok(cols.includes('owner TEXT'), `owner: ${cols}`);
    assert.ok(cols.includes('deadline TEXT'), `deadline: ${cols}`);
    assert.ok((ADDED_INDEXES.flaky_quarantine || []).includes(
      'CREATE INDEX IF NOT EXISTS idx_flaky_quarantine_deadline ON flaky_quarantine(active, deadline)'));
  });

  await t.test('T2: ensureColumns adds the columns and the index to a legacy table', async () => {
    const { db, DB } = await openDb();
    db.prepare("INSERT INTO flaky_quarantine (repo, test, active, actor, reason, updated_at) VALUES ('o/legacy','t1',1,'operator','r',?)")
      .run(iso(T0));
    await ensureColumns({ DB }, 'flaky_quarantine');
    await ensureColumns({ DB }, 'flaky_quarantine');   // idempotent
    const names = db.prepare('PRAGMA table_info(flaky_quarantine)').all().map((r) => r.name);
    assert.ok(names.includes('owner') && names.includes('deadline'), names.join(','));
    const idx = db.prepare("SELECT sql FROM sqlite_master WHERE type='index' AND name='idx_flaky_quarantine_deadline'").get();
    assert.ok(idx, 'idx_flaky_quarantine_deadline exists');
    const row = db.prepare("SELECT owner, deadline FROM flaky_quarantine WHERE repo='o/legacy'").get();
    assert.equal(row.owner, null);
    assert.equal(row.deadline, null);
  });

  await t.test('T2: the schema.d seeds ci.quarantine.max_days=7 and ci.quarantine.expired_limit=200', async () => {
    const { db } = await openDb();
    const rows = Object.fromEntries(db.prepare(
      "SELECT key, value FROM settings WHERE key IN ('ci.quarantine.max_days','ci.quarantine.expired_limit')").all()
      .map((r) => [r.key, r.value]));
    assert.equal(rows['ci.quarantine.max_days'], '7');
    assert.equal(rows['ci.quarantine.expired_limit'], '200');
  });

  await t.test('E-EXPLAIN: both expired reads use idx_flaky_quarantine_deadline on 10,000 rows', async () => {
    const { db, DB } = await openDb();
    await ensureColumns({ DB }, 'flaky_quarantine');
    const ins = db.prepare(`INSERT INTO flaky_quarantine (repo, test, active, actor, reason, updated_at, owner, deadline)
                            VALUES (?,?,?,?,?,?,?,?)`);
    db.exec('BEGIN');
    for (let i = 0; i < 10000; i++) {
      const legacy = i % 10 === 0;
      ins.run(`o/r${i % 37}`, `t${i}`, i % 3 === 0 ? 0 : 1, 'seed', 'seeded',
        iso(T0 - (i % 30) * DAY), 'operator', legacy ? null : iso(T0 + ((i % 20) - 10) * DAY));
    }
    db.exec('COMMIT');
    db.exec('ANALYZE');
    const now = iso(T0);
    const cutoff = iso(T0 - 7 * DAY);
    for (const repo of [null, 'o/r7']) {
      for (const [name, sql, b] of [['expired', EXPIRED_SQL, [now, 201, repo]], ['legacy', LEGACY_SQL, [cutoff, 201, repo]]]) {
        const plan = db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all(...b).map((x) => x.detail).join(' | ');
        console.log(`E-EXPLAIN ${name} ${repo || '(all repos)'}: ${plan}`);
        // All repos (the sweep) must use the deadline index. With repo set,
        // SQLite may pick the (repo, test) primary-key index: a SEARCH bounded
        // by one repo's rows. Neither may SCAN the table.
        if (repo === null) assert.match(plan, /USING (COVERING )?INDEX idx_flaky_quarantine_deadline/, `${sql}\n${plan}`);
        else assert.match(plan, /SEARCH flaky_quarantine USING (COVERING )?INDEX (idx_flaky_quarantine_deadline|sqlite_autoindex_flaky_quarantine_1)/, `${sql}\n${plan}`);
        assert.doesNotMatch(plan, /SCAN flaky_quarantine/, `${sql}\n${plan}`);
        // The read answers what the plan says: active, in its window, in order.
        const rows = db.prepare(sql).all(...b);
        assert.ok(rows.length > 0 && rows.length <= 201, `${name} ${repo}: ${rows.length} rows`);
        for (const r of rows) {
          assert.equal(r.active, 1);
          if (repo) assert.equal(r.repo, repo);
          if (name === 'expired') assert.ok(r.deadline < now, r.deadline);
          else { assert.equal(r.deadline, null); assert.ok(r.updated_at < cutoff, r.updated_at); }
        }
      }
    }
  });
});

// ── T3: PUT /api/metrics/flakes/quarantine takes owner and deadline ─────────
// The cases call the route's own handler from the routes table with a fixed
// clock t (the router passes nowIso() as t), plus P2 and P3 once through the real
// router (worker.fetch) so the production entry point is driven too.
import worker from '../src/index.js';
import { routes as flakeRoutes } from '../src/routes/flakes.js';

const PUT_HANDLER = flakeRoutes.find(([m, p]) => m === 'PUT' && p === '/api/metrics/flakes/quarantine')[2];
let seq = 0;
const uniq = (tag) => `o/bh11760-${tag}-${process.pid}-${++seq}`;
const putAt = async (DB, body, tMs = T0) => {
  const res = await PUT_HANDLER({ env: { DB }, t: iso(tMs), body });
  return { status: res.status, body: await res.json() };
};
const base = (repo, extra = {}) => ({ repo, test: 't1', active: 1, reason: 'flaky on the runner', actor: 'operator', owner: 'operator', ...extra });
const noOwner = (b) => { const { owner: _o, ...rest } = b; return rest; };
const changesOf = (db, repo) => db.prepare('SELECT count(*) AS n FROM flaky_quarantine_changes WHERE repo=?').get(repo).n;
const rowOf = (db, repo) => db.prepare('SELECT * FROM flaky_quarantine WHERE repo=?').get(repo);

test('BH-11760 T3: PUT quarantine owner and deadline', async (t) => {
  const probe = await openDb();
  if (probe === null) { t.skip('node:sqlite unavailable in this runtime'); return; }

  await t.test('P1: an explicit blank owner on active=1 is a 400 and writes nothing', async () => {
    const { db, DB } = await openDb();
    for (const owner of ['', '   ', 'x'.repeat(129), 5]) {
      const repo = uniq('p1');
      const r = await putAt(DB, base(repo, { owner }));
      assert.equal(r.status, 400, JSON.stringify(owner));
      assert.equal(r.body.error, 'owner must be 1-128 chars');
      assert.equal(db.prepare('SELECT count(*) AS n FROM flaky_quarantine_changes WHERE repo=?').get(repo).n, 0);
    }
  });

  await t.test('P2: active=1 with no owner is a 400 and writes no row (handler and real router)', async () => {
    const { db, DB } = await openDb();
    for (const body of [noOwner(base(uniq('p2'))), base(uniq('p2n'), { owner: null }), noOwner(base(uniq('p2t'), { active: true }))]) {
      const r = await putAt(DB, body);
      assert.equal(r.status, 400, JSON.stringify(r.body));
      assert.equal(r.body.error, 'owner required on active=1: the person who answers for this quarantine');
      assert.equal(rowOf(db, body.repo), undefined, 'no quarantine row');
      assert.equal(changesOf(db, body.repo), 0, 'no audit row');
    }

    const repo2 = uniq('p2r');
    const req = new Request('https://jobs.test/api/metrics/flakes/quarantine', {
      method: 'PUT',
      headers: { authorization: 'Bearer s', 'content-type': 'application/json' },
      body: JSON.stringify(noOwner(base(repo2, { actor: 'console' }))),
    });
    const res = await worker.fetch(req, { DB, HARNESS_SECRET: 's' });
    assert.equal(res.status, 400, 'the actor is never the owner');
    assert.equal(rowOf(db, repo2), undefined);
    assert.equal(changesOf(db, repo2), 0);
  });

  await t.test('P2b: a renewal of an owned active row with no owner is a 400 and keeps the row', async () => {
    const { db, DB } = await openDb();
    const repo = uniq('p2b');
    assert.equal((await putAt(DB, base(repo, { owner: 'amy' }))).status, 200);
    const r = await putAt(DB, noOwner(base(repo, { actor: 'lane' })), T0 + DAY);
    assert.equal(r.status, 400);
    assert.equal(rowOf(db, repo).owner, 'amy');
    assert.equal(rowOf(db, repo).actor, 'operator');
    assert.equal(changesOf(db, repo), 1, 'only the first write is audited');
  });

  await t.test('P2c: active=0 with no owner still works and stores no owner', async () => {
    const { db, DB } = await openDb();
    const repo = uniq('p2c');
    const r = await putAt(DB, noOwner(base(repo, { active: 0 })));
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.equal(r.body.row.active, 0);
    assert.equal(r.body.row.owner, null);
    assert.equal(rowOf(db, repo).owner, null);
  });

  await t.test('P3: an owner sent is stored; deadline defaults to t + 7d', async () => {
    const { db, DB } = await openDb();
    const repo = uniq('p3');
    const r = await putAt(DB, base(repo, { owner: '  amy ' }));
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.equal(r.body.row.owner, 'amy');
    assert.equal(r.body.row.deadline, iso(T0 + 7 * DAY));
    assert.equal(r.body.deadline_capped, undefined);
    assert.equal(rowOf(db, repo).deadline, iso(T0 + 7 * DAY));

    const repo2 = uniq('p3r');
    const req = new Request('https://jobs.test/api/metrics/flakes/quarantine', {
      method: 'PUT',
      headers: { authorization: 'Bearer s', 'content-type': 'application/json' },
      body: JSON.stringify(base(repo2, { actor: 'ops-lane', owner: 'bea' })),
    });
    const before = Date.now();  // determinism: ok brackets the route's own clock read; the assert is a window [before, after], not an instant
    const res = await worker.fetch(req, { DB, HARNESS_SECRET: 's' });
    const body = await res.json();
    assert.equal(res.status, 200, JSON.stringify(body));
    assert.equal(body.row.owner, 'bea');
    assert.equal(body.row.actor, 'ops-lane');
    const dl = Date.parse(body.row.deadline);
    assert.ok(dl >= before - 2000 + 7 * DAY && dl <= Date.now() + 7 * DAY, body.row.deadline);  // determinism: ok the upper bound of the same window as the line above
  });

  await t.test('P4: a deadline past the cap is capped to t + 7d with deadline_capped:true', async () => {
    const { DB } = await openDb();
    const r = await putAt(DB, base(uniq('p4'), { deadline: iso(T0 + 30 * DAY) }));
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.equal(r.body.row.deadline, iso(T0 + 7 * DAY));
    assert.equal(r.body.deadline_capped, true);
    const ok = await putAt(DB, base(uniq('p4b'), { deadline: iso(T0 + 2 * DAY) }));
    assert.equal(ok.body.row.deadline, iso(T0 + 2 * DAY));
    assert.equal(ok.body.deadline_capped, undefined);
  });

  await t.test('P5: a past, present or badly formed deadline is a 400', async () => {
    const { db, DB } = await openDb();
    for (const deadline of [iso(T0 - DAY), iso(T0), '2026-12-15', '2026-12-15T12:00:00.000Z',
      '2026-02-30T00:00:00Z', 'tomorrow', 12345]) {
      const repo = uniq('p5');
      const r = await putAt(DB, base(repo, { deadline }));
      assert.equal(r.status, 400, JSON.stringify(deadline));
      assert.match(r.body.error, /^deadline must be/);
      assert.equal(rowOf(db, repo), undefined);
    }
  });

  await t.test('P6: a re-PUT of active=1 keeps the first deadline; active=0 keeps owner and deadline', async () => {
    const { db, DB } = await openDb();
    const repo = uniq('p6');
    await putAt(DB, base(repo, { owner: 'amy' }));
    const again = await putAt(DB, base(repo, { actor: 'lane', owner: 'lane-owner' }), T0 + 3 * DAY);
    assert.equal(again.status, 200);
    assert.equal(again.body.row.deadline, iso(T0 + 7 * DAY), 'deadline not pushed out');
    assert.equal(again.body.row.owner, 'lane-owner', 'a renewal with an owner sets that owner');
    const sent = await putAt(DB, base(repo, { actor: 'lane', owner: 'lane-owner', deadline: iso(T0 + 5 * DAY) }), T0 + 3 * DAY);
    assert.equal(sent.body.row.deadline, iso(T0 + 5 * DAY), 'a sent deadline is taken');
    const off = await putAt(DB, noOwner(base(repo, { active: 0, actor: 'bob' })), T0 + 4 * DAY);
    assert.equal(off.status, 200);
    assert.equal(off.body.row.active, 0);
    assert.equal(rowOf(db, repo).owner, 'lane-owner', 'a release with no owner keeps the owner');
    assert.equal(rowOf(db, repo).deadline, iso(T0 + 5 * DAY));
    const on = await putAt(DB, base(repo), T0 + 10 * DAY);
    assert.equal(on.body.row.deadline, iso(T0 + 17 * DAY), 'a new quarantine gets a new deadline');
  });

  await t.test('P7: settings row ci.quarantine.max_days sets the window; a bad value falls back to 7', async () => {
    const { db, DB } = await openDb();
    db.prepare("UPDATE settings SET value='3' WHERE key='ci.quarantine.max_days'").run();
    const three = await putAt(DB, base(uniq('p7a')));
    assert.equal(three.body.row.deadline, iso(T0 + 3 * DAY));
    const capped = await putAt(DB, base(uniq('p7b'), { deadline: iso(T0 + 5 * DAY) }));
    assert.equal(capped.body.row.deadline, iso(T0 + 3 * DAY));
    assert.equal(capped.body.deadline_capped, true);
    for (const v of ['abc', '0', '366', '2.5']) {
      db.prepare('UPDATE settings SET value=? WHERE key=?').run(v, 'ci.quarantine.max_days');
      const r = await putAt(DB, base(uniq('p7c')));
      assert.equal(r.body.row.deadline, iso(T0 + 7 * DAY), `value ${v}`);
    }
    db.prepare("DELETE FROM settings WHERE key='ci.quarantine.max_days'").run();
    const gone = await putAt(DB, base(uniq('p7d')));
    assert.equal(gone.body.row.deadline, iso(T0 + 7 * DAY), 'missing row');
  });
});

// ── T4: GET /api/metrics/flakes/quarantine returns owner and deadline ───────
const GET_HANDLER = flakeRoutes.find(([m, p]) => m === 'GET' && p === '/api/metrics/flakes/quarantine')[2];
const getAt = async (DB, qs) => {
  const res = await GET_HANDLER({ env: { DB }, t: iso(T0), url: new URL(`https://jobs.test/api/metrics/flakes/quarantine?${qs}`) });
  return { status: res.status, body: await res.json() };
};

test('BH-11760 T4: GET quarantine returns owner and deadline', async (t) => {
  const probe = await openDb();
  if (probe === null) { t.skip('node:sqlite unavailable in this runtime'); return; }

  await t.test('G1: a legacy row read first carries owner and deadline as null', async () => {
    // A fresh database where no PUT has run ensureColumns yet: the GET must
    // add the columns itself, so every row has both keys.
    const { db, DB } = await openDb();
    const repo = uniq('g1l');
    db.prepare("INSERT INTO flaky_quarantine (repo, test, active, actor, reason, updated_at) VALUES (?,'t1',1,'operator','r',?)")
      .run(repo, iso(T0 - DAY));
    const r = await getAt(DB, `repo=${encodeURIComponent(repo)}`);
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.equal(r.body.rows.length, 1);
    assert.ok('owner' in r.body.rows[0] && 'deadline' in r.body.rows[0], JSON.stringify(r.body.rows[0]));
    assert.equal(r.body.rows[0].owner, null);
    assert.equal(r.body.rows[0].deadline, null);
  });

  await t.test('G1: GET after a PUT returns both fields (handler and real router)', async () => {
    const { DB } = await openDb();
    const repo = uniq('g1');
    const put = await putAt(DB, base(repo, { owner: 'amy', deadline: iso(T0 + 2 * DAY) }));
    assert.equal(put.status, 200, JSON.stringify(put.body));
    const r = await getAt(DB, `repo=${encodeURIComponent(repo)}&active=1`);
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.equal(r.body.rows.length, 1);
    assert.equal(r.body.rows[0].owner, 'amy');
    assert.equal(r.body.rows[0].deadline, iso(T0 + 2 * DAY));

    // Legacy table through the real router: the GET is the first call.
    const fresh = await openDb();
    const repo2 = uniq('g1r');
    fresh.db.prepare("INSERT INTO flaky_quarantine (repo, test, active, actor, reason, updated_at) VALUES (?,'t1',1,'operator','r',?)")
      .run(repo2, iso(T0));
    const res = await worker.fetch(new Request(`https://jobs.test/api/metrics/flakes/quarantine?repo=${encodeURIComponent(repo2)}`, {
      headers: { authorization: 'Bearer s' },
    }), { DB: fresh.DB, HARNESS_SECRET: 's' });
    const body = await res.json();
    assert.equal(res.status, 200, JSON.stringify(body));
    assert.deepEqual([body.rows[0].owner, body.rows[0].deadline], [null, null], JSON.stringify(body.rows[0]));
  });
});

// ── T5: GET /api/metrics/flakes/quarantine/expired ──────────────────────────
// The route lives in its own family, src/routes/flakes-expired.js (fragment
// test/route-table.d/bh-11760-flakes-expired.txt). Imported dynamically, so a
// missing module fails these cases and not the whole file.
const expiredMod = () => import('../src/routes/flakes-expired.js');
const expiredAt = async (DB, qs = '', tMs = T0) => {
  const { routes } = await expiredMod();
  const h = routes.find(([m, p]) => m === 'GET' && p === '/api/metrics/flakes/quarantine/expired')[2];
  const res = await h({ env: { DB }, t: iso(tMs), url: new URL(`https://jobs.test/api/metrics/flakes/quarantine/expired?${qs}`) });
  return { status: res.status, body: await res.json() };
};
// One row, written straight to the table (the PUT caps deadlines into the
// future, so a past deadline can only be seeded).
const seedQ = (db, repo, test, { active = 1, updated = T0 - DAY, owner = 'amy', deadline = null } = {}) =>
  db.prepare(`INSERT INTO flaky_quarantine (repo, test, active, actor, reason, updated_at, owner, deadline)
              VALUES (?,?,?,?,?,?,?,?)`).run(repo, test, active, 'operator', 'flaky', iso(updated), owner,
    deadline === null ? null : iso(deadline));
const qsRepo = (repo) => `repo=${encodeURIComponent(repo)}`;
// A statement counter around the shim: one count per first/all/run, and one
// per statement inside a batch.
const counted = (DB, log) => {
  const wrapStmt = (s, sql) => {
    const w = {
      _raw: s,
      bind(...v) { s.bind(...v); return w; },
      async first(c) { log.push(sql); return s.first(c); },
      async all() { log.push(sql); return s.all(); },
      async run() { log.push(sql); return s.run(); },
    };
    return w;
  };
  return {
    prepare: (sql) => wrapStmt(DB.prepare(sql), sql),
    async batch(stmts) { for (const x of stmts) log.push(`batch: ${x._raw._sql}`); return DB.batch(stmts.map((x) => x._raw)); },
  };
};

test('BH-11760 T5: GET quarantine/expired', async (t) => {
  const probe = await openDb();
  if (probe === null) { t.skip('node:sqlite unavailable in this runtime'); return; }

  await t.test('X1: only active rows with deadline < now (strict) are expired', async () => {
    const { db, DB } = await openDb();
    await ensureColumns({ DB }, 'flaky_quarantine');
    const repo = uniq('x1');
    seedQ(db, repo, 'past2', { deadline: T0 - 2 * DAY });
    seedQ(db, repo, 'past1', { deadline: T0 - 1000 });
    seedQ(db, repo, 'off-past', { active: 0, deadline: T0 - 3 * DAY });
    seedQ(db, repo, 'now', { deadline: T0 });
    seedQ(db, repo, 'future', { deadline: T0 + DAY });
    const r = await expiredAt(DB, qsRepo(repo));
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.deepEqual(r.body.rows.map((x) => x.test), ['past2', 'past1'], 'oldest deadline first');
    assert.equal(r.body.rows[0].owner, 'amy');
    assert.equal(r.body.rows[0].deadline, iso(T0 - 2 * DAY));
    assert.deepEqual(Object.keys(r.body.rows[0]).sort(),
      ['active', 'actor', 'deadline', 'owner', 'reason', 'repo', 'test', 'updated_at']);
    assert.deepEqual(r.body.legacy, []);
    assert.equal(r.body.truncated, false);
    assert.equal(r.body.legacy_truncated, false);
    assert.equal(r.body.max_days, 7);
    assert.equal(r.body.as_of, iso(T0));
  });

  await t.test('X2: a legacy NULL-deadline row older than max_days is in legacy with deadline_effective', async () => {
    const { db, DB } = await openDb();
    // A legacy table: the rows predate the columns, and the route adds them.
    const repo = uniq('x2');
    for (const [test, ms] of [['old', T0 - 10 * DAY], ['older', T0 - 20 * DAY], ['young', T0 - 6 * DAY], ['edge', T0 - 7 * DAY]]) {
      db.prepare("INSERT INTO flaky_quarantine (repo, test, active, actor, reason, updated_at) VALUES (?,?,1,'operator','r',?)")
        .run(repo, test, iso(ms));
    }
    db.prepare("INSERT INTO flaky_quarantine (repo, test, active, actor, reason, updated_at) VALUES (?,'off',0,'operator','r',?)")
      .run(repo, iso(T0 - 30 * DAY));
    const r = await expiredAt(DB, qsRepo(repo));
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.deepEqual(r.body.rows, []);
    assert.deepEqual(r.body.legacy.map((x) => x.test), ['older', 'old'], 'young, the exact edge and active=0 are absent');
    assert.equal(r.body.legacy[0].deadline, null);
    assert.equal(r.body.legacy[0].deadline_effective, iso(T0 - 13 * DAY));
    assert.equal(r.body.legacy[1].deadline_effective, iso(T0 - 3 * DAY));
    // The knob moves the window and deadline_effective with it.
    db.prepare("UPDATE settings SET value='15' WHERE key='ci.quarantine.max_days'").run();
    const r15 = await expiredAt(DB, qsRepo(repo));
    assert.equal(r15.body.max_days, 15);
    assert.deepEqual(r15.body.legacy.map((x) => [x.test, x.deadline_effective]), [['older', iso(T0 - 5 * DAY)]]);
  });

  await t.test('X3: a wrong-repo query returns 0 rows; no repo returns every repo', async () => {
    const { db, DB } = await openDb();
    await ensureColumns({ DB }, 'flaky_quarantine');
    const a = uniq('x3a');
    const b = uniq('x3b');
    seedQ(db, a, 't1', { deadline: T0 - DAY });
    seedQ(db, b, 't1', { deadline: T0 - 2 * DAY });
    db.prepare("INSERT INTO flaky_quarantine (repo, test, active, actor, reason, updated_at) VALUES (?,'leg',1,'operator','r',?)")
      .run(a, iso(T0 - 30 * DAY));
    const wrong = await expiredAt(DB, qsRepo(uniq('x3-none')));
    assert.equal(wrong.status, 200);
    assert.deepEqual([wrong.body.rows.length, wrong.body.legacy.length], [0, 0]);
    const onlyA = await expiredAt(DB, qsRepo(a));
    assert.deepEqual(onlyA.body.rows.map((x) => x.repo), [a]);
    assert.deepEqual(onlyA.body.legacy.map((x) => x.repo), [a]);
    const onlyB = await expiredAt(DB, qsRepo(b));
    assert.deepEqual([onlyB.body.rows.map((x) => x.repo), onlyB.body.legacy], [[b], []]);
    const all = await expiredAt(DB, '');
    assert.deepEqual(all.body.rows.map((x) => x.repo), [b, a]);
    const long = await expiredAt(DB, `repo=${'x'.repeat(257)}`);
    assert.equal(long.status, 400);
  });

  await t.test('X4: limit 0, 201, x, -1 and 1.5 are a 400, never clamped; the knob moves the ceiling', async () => {
    const { db, DB } = await openDb();
    for (const lim of ['0', '201', 'x', '-1', '1.5', '']) {
      const r = await expiredAt(DB, `limit=${lim}`);
      assert.equal(r.status, 400, `limit=${lim}`);
      assert.equal(r.body.error, 'limit must be an integer 1-200');
    }
    assert.equal((await expiredAt(DB, 'limit=200')).status, 200);
    assert.equal((await expiredAt(DB, 'limit=1')).status, 200);
    db.prepare("UPDATE settings SET value='300' WHERE key='ci.quarantine.expired_limit'").run();
    assert.equal((await expiredAt(DB, 'limit=201')).status, 200, 'knob 300 takes 201');
    assert.equal((await expiredAt(DB, 'limit=301')).status, 400);
    for (const v of ['abc', '0', '2001']) {
      db.prepare('UPDATE settings SET value=? WHERE key=?').run(v, 'ci.quarantine.expired_limit');
      const r = await expiredAt(DB, 'limit=201');
      assert.equal(r.status, 400, `bad knob ${v} falls back to 200`);
      assert.equal(r.body.error, 'limit must be an integer 1-200');
    }
  });

  await t.test('X5: limit 1 over 2 rows answers 1 row and truncated:true', async () => {
    const { db, DB } = await openDb();
    await ensureColumns({ DB }, 'flaky_quarantine');
    const repo = uniq('x5');
    seedQ(db, repo, 'a', { deadline: T0 - 2 * DAY });
    seedQ(db, repo, 'b', { deadline: T0 - DAY });
    for (const test of ['l1', 'l2']) {
      db.prepare("INSERT INTO flaky_quarantine (repo, test, active, actor, reason, updated_at) VALUES (?,?,1,'operator','r',?)")
        .run(repo, test, iso(T0 - 30 * DAY));
    }
    const one = await expiredAt(DB, `${qsRepo(repo)}&limit=1`);
    assert.deepEqual([one.body.rows.map((x) => x.test), one.body.truncated], [['a'], true]);
    assert.deepEqual([one.body.legacy.length, one.body.legacy_truncated], [1, true]);
    const two = await expiredAt(DB, `${qsRepo(repo)}&limit=2`);
    assert.deepEqual([two.body.rows.length, two.body.truncated, two.body.legacy.length, two.body.legacy_truncated], [2, false, 2, false]);
  });

  await t.test('X6: one knobs read plus one batch of the two E-EXPLAIN statements; real router answers', async () => {
    const { db, DB } = await openDb();
    const log = [];
    const C = counted(DB, log);
    // Cold isolate: the first call runs ensureColumns too.
    const cold = await expiredAt(C, '');
    assert.equal(cold.status, 200, JSON.stringify(cold.body));
    log.length = 0;
    const warm = await expiredAt(C, 'repo=o%2Fr');
    assert.equal(warm.status, 200, JSON.stringify(warm.body));
    assert.equal(log.length, 3, log.join('\n'));
    assert.match(log[0], /^SELECT key, value FROM settings WHERE key IN \(/);
    const norm = (s) => s.replace(/\s+/g, ' ').trim();
    assert.equal(norm(log[1]), `batch: ${norm(EXPIRED_SQL)}`, 'the expired read is the statement E-EXPLAIN proves');
    assert.equal(norm(log[2]), `batch: ${norm(LEGACY_SQL)}`, 'the legacy read is the statement E-EXPLAIN proves');
    // A 400 runs at most the knobs read.
    log.length = 0;
    assert.equal((await expiredAt(C, 'limit=0')).status, 400);
    assert.ok(log.length <= 1, log.join('\n'));

    // The production entry point: worker.fetch reaches this route (first
    // match), and the bearer gates it.
    const repo = uniq('x6');
    await ensureColumns({ DB }, 'flaky_quarantine');
    seedQ(db, repo, 't1', { deadline: Date.now() - DAY });  // determinism: ok worker.fetch reads the real clock; a deadline 1 day back is past by a margin of 1 day
    const res = await worker.fetch(new Request(`https://jobs.test/api/metrics/flakes/quarantine/expired?${qsRepo(repo)}`, {
      headers: { authorization: 'Bearer s' },
    }), { DB, HARNESS_SECRET: 's' });
    const body = await res.json();
    assert.equal(res.status, 200, JSON.stringify(body));
    assert.deepEqual(body.rows.map((x) => x.test), ['t1']);
    const anon = await worker.fetch(new Request('https://jobs.test/api/metrics/flakes/quarantine/expired'), { DB, HARNESS_SECRET: 's' });
    assert.equal(anon.status, 401);
  });
});
