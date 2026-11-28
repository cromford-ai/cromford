// BH-9543 (BH-9532.4, C5 of #9532): the judge's worker side. The charges and
// table routes (src/routes/mr-red-charges.js), the retention rule
// (src/routes/retention.d/bh-9532-mr-red.js) and the knob and index fragment
// (schema.d/202611111411-bh-9532-4-mr-red-judge.sql), driven through the REAL
// worker.fetch against the composed jobs schema (the node:sqlite D1 shim).
//
//   seeds         each judge settings row and its value
//   route-table   the fragment lists GET /api/mr-red/charges and /table
//   charges       charges on 3 days and one uncharged row: 3 day rows, the
//                 sums; days=0 and days=91 are 400
//   table-sort    time, repo, lever, state, charge in both directions: page 1
//                 order; sort=red is 400
//   table-cursor  10,000 rows, every sort and dir at limit 100: each id once
//   table-400     a bad cursor; a cursor whose value type is not the sort's
//   explain       every /table shape, /charges, the judge's state= and lever=
//                 reads on 10,000 rows use an index; dropping the lever index
//                 makes the lever case fail
//   payload       25 rows of 16 KB evidence: one page is under 300 KB
//   retention-dry      retention.dry_run=1: the old terminal rows counted, 0 removed
//   retention-live     retention.dry_run=0: old done/observed gone; old
//                      started/dispatched and recent done kept
//   retention-explain  the rule's ids read is an index range; del by key
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { listQuery } from '../src/routes/mr-red.js';

// planProblems(db, r): the shape of retention-rules-explain.bh-9076.test.js,
// copied (importing that file would run its tests here too).
function planProblems(db, r) {
  const probs = [];
  const plan = (sql, ...b) => db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all(...b).map((x) => x.detail);
  const scanOf = new RegExp(`^SCAN ${r.table}\\b(?!.*USING (COVERING )?INDEX)`);
  for (const d of plan(r.ids, '2026-01-01T00:00:00Z', 500)) {
    if (scanOf.test(d)) probs.push(`${r.rule} ids: ${d}`);
    if (/TEMP B-TREE/.test(d)) probs.push(`${r.rule} ids sorts: ${d}`);
  }
  for (const d of plan(r.del, '[1,2]')) if (new RegExp(`^SCAN ${r.table}\\b`).test(d)) probs.push(`${r.rule} del: ${d}`);
  return probs;
}

const SECRET = 'test-secret-fixture-9543';
const REPO = 'example-org/cromford';
const NOW = Date.now(); // determinism: ok the single anchor; every seeded time is an offset from it
const iso = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, 'Z');
const ago = (days) => iso(NOW - days * 86400e3);
const call = (DB, path, { method = 'GET', body } = {}) => worker.fetch(new Request(`https://jobs.test${path}`, {
  method,
  headers: { authorization: `Bearer ${SECRET}`, 'content-type': 'application/json' },
  body: body === undefined ? undefined : JSON.stringify(body),
}), { DB, HARNESS_SECRET: SECRET }).then(async (res) => {
  const text = await res.text();
  let parsed = null; try { parsed = JSON.parse(text); } catch { /* not JSON */ }
  return { status: res.status, body: parsed, bytes: Buffer.byteLength(text) };
});
let seq = 0;
const COLS = ['action_key', 'fingerprint', 'repo', 'target', 'lever', 'state', 'charged_minutes', 'evidence_json',
  'created_at', 'updated_at', 'returned_at', 'red_check'];
function insert(db, over = {}) {
  seq += 1;
  const k = `${process.pid}-${seq}`;
  const row = {
    action_key: `k-${k}`, fingerprint: `fp-${k}`, repo: REPO, target: `#${seq}`, lever: 'observe', state: 'observed',
    charged_minutes: 0, evidence_json: '{}', created_at: ago(1), updated_at: ago(1), returned_at: null, red_check: null,
    ...over,
  };
  db.prepare(`INSERT INTO mr_red_actions (${COLS.join(',')}) VALUES (${COLS.map(() => '?').join(',')})`)
    .run(...COLS.map((c) => row[c]));
  return db.prepare('SELECT id FROM mr_red_actions WHERE action_key = ?').get(row.action_key).id;
}
async function fx(t) {
  const o = await openDb();
  if (o === null) { t.skip('node:sqlite unavailable in this runtime'); return null; }
  return o;
}
const REPOS = ['example-org/a-repo', 'example-org/b-repo', 'example-org/c-repo', 'example-org/d-repo'];
const LEVERS = ['codefix', 'culprit', 'freeze', 'observe', 'unstick'];
const STATES = ['observed', 'done', 'failed', 'cleared', 'returned', 'started'];
function seedMany(db, n) {
  const ins = db.prepare(`INSERT INTO mr_red_actions (action_key, fingerprint, repo, target, lever, state, charged_minutes,
    evidence_json, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, '{}', ?, ?)`);
  db.exec('BEGIN');
  const base = NOW - 300 * 86400e3;
  for (let i = 0; i < n; i++) {
    // Every 7th pair shares one created_at, so the id tie-break is exercised.
    const ts = iso(base + Math.floor(i / 2) * 1800e3);
    ins.run(`many-${i}`, `fpm-${i}`, REPOS[i % 4], `#${i}`, LEVERS[i % 5], STATES[i % 6], i % 3 === 0 ? (i % 11) * 5 : 0, ts, ts);
  }
  db.exec('COMMIT');
  db.exec('ANALYZE');
}
const SORT_COL = { time: null, repo: 'repo', lever: 'lever', state: 'state', charge: 'charged_minutes' };
function expected(rows, sort, dir) {
  const col = SORT_COL[sort];
  const s = dir === 'asc' ? 1 : -1;
  const cmp = (a, b) => (a < b ? -1 : a > b ? 1 : 0);
  return [...rows].sort((a, b) => s * ((col ? cmp(a[col], b[col]) : 0) || cmp(a.created_at, b.created_at) || cmp(a.id, b.id)))
    .map((r) => r.id);
}

test('BH-9543 Mr Red judge: worker side', async (t) => {
  const probe = await openDb();
  if (probe === null) { t.skip('node:sqlite unavailable in this runtime'); return; }

  await t.test('seeds: every judge settings row and its value', async (tt) => {
    const o = await fx(tt); if (!o) return;
    const want = {
      'staff.mr-red.green_hours': '24', 'staff.mr-red.return_charge_factor': '2',
      'staff.mr-red.spend_tripwire_usd_day': '50', 'retention.mr_red_actions.days': '365',
      'staff.mr-red.red_sample_min': '5', 'staff.mr-red.red_classes': 'pr-red,parked,dequeued',
      'staff.mr-red.test_edit_levers': 'codefix', 'staff.mr-red.loosened_window_days': '30',
      'staff.mr-red.judge_every_min': '60', 'staff.mr-red.judge_page_max': '10',
    };
    for (const [k, v] of Object.entries(want)) {
      const row = o.db.prepare('SELECT value, note FROM settings WHERE key=?').get(k);
      assert.ok(row, `${k} not seeded`);
      assert.equal(row.value, v, k);
      assert.ok(row.note && /fallback/.test(row.note), `${k}: the note names no fallback`);
    }
  });

  await t.test('route-table: the fragment lists both routes', () => {
    const txt = readFileSync(new URL('./route-table.d/bh-9532-4-mr-red-charges.txt', import.meta.url), 'utf8');
    const lines = txt.split('\n').filter((l) => l && !l.startsWith('#'));
    assert.deepEqual(lines, ['GET /api/mr-red/charges', 'GET /api/mr-red/table']);
  });

  await t.test('charges: per UTC day, only charged rows; days bounds', async (tt) => {
    const o = await fx(tt); if (!o) return;
    const d = (n) => ago(n).slice(0, 10);
    insert(o.db, { created_at: `${d(1)}T01:00:00Z`, charged_minutes: 30 });
    insert(o.db, { created_at: `${d(1)}T05:00:00Z`, charged_minutes: 60, returned_at: ago(0),
      evidence_json: JSON.stringify({ returned: { minutes: 30 } }) });
    insert(o.db, { created_at: `${d(2)}T05:00:00Z`, charged_minutes: 5,
      evidence_json: JSON.stringify({ lesson: { test: 'tests/x.sh', state: 'launched' } }) });
    insert(o.db, { created_at: `${d(3)}T05:00:00Z`, charged_minutes: 15 });
    insert(o.db, { created_at: `${d(3)}T06:00:00Z`, charged_minutes: 0 });
    insert(o.db, { created_at: `${d(40)}T06:00:00Z`, charged_minutes: 99 });
    const r = await call(o.DB, '/api/mr-red/charges?days=30');
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.deepEqual(r.body.days, [
      { day: d(1), minutes: 90, rows: 2, returned: 1, lessons: 0 },
      { day: d(2), minutes: 5, rows: 1, returned: 0, lessons: 1 },
      { day: d(3), minutes: 15, rows: 1, returned: 0, lessons: 0 },
    ]);
    const all = await call(o.DB, '/api/mr-red/charges');
    assert.equal(all.status, 200);
    assert.equal(all.body.days.length, 3, 'the default is 30 days');
    for (const q of ['0', '91', 'x', '-1']) {
      assert.equal((await call(o.DB, `/api/mr-red/charges?days=${q}`)).status, 400, `days=${q}`);
    }
  });

  await t.test('table-sort: page 1 order for each sort and dir; an unknown sort is 400', async (tt) => {
    const o = await fx(tt); if (!o) return;
    const specs = [
      ['example-org/b-repo', 'freeze', 'done', 10, ago(5)], ['example-org/a-repo', 'codefix', 'cleared', 0, ago(4)],
      ['example-org/c-repo', 'culprit', 'returned', 60, ago(3)], ['example-org/a-repo', 'observe', 'observed', 0, ago(2)],
      ['example-org/b-repo', 'codefix', 'failed', 5, ago(2)],
    ];
    for (const [repo, lever, state, charged_minutes, created_at] of specs) {
      insert(o.db, { repo, lever, state, charged_minutes, created_at,
        evidence_json: JSON.stringify({ statements: ['UPDATE x'], verification_query: 'SELECT 1', junk: 'not shown' }) });
    }
    const rows = o.db.prepare('SELECT id, repo, lever, state, charged_minutes, created_at FROM mr_red_actions').all();
    for (const sort of Object.keys(SORT_COL)) {
      for (const dir of ['asc', 'desc']) {
        const r = await call(o.DB, `/api/mr-red/table?sort=${sort}&dir=${dir}`);
        assert.equal(r.status, 200, JSON.stringify(r.body));
        assert.equal(r.body.sort, sort); assert.equal(r.body.dir, dir);
        assert.deepEqual(r.body.actions.map((a) => a.id), expected(rows, sort, dir), `${sort} ${dir}`);
      }
    }
    const one = (await call(o.DB, '/api/mr-red/table')).body;
    assert.equal(one.sort, 'time'); assert.equal(one.dir, 'desc');
    assert.equal(one.actions[0].evidence_json, undefined, 'no raw evidence_json');
    assert.deepEqual(one.actions[0].evidence, { statements: ['UPDATE x'], verification_query: 'SELECT 1' });
    for (const q of ['sort=red', 'sort=approach', 'dir=up', 'limit=0', 'limit=101', 'limit=x']) {
      assert.equal((await call(o.DB, `/api/mr-red/table?${q}`)).status, 400, q);
    }
  });

  await t.test('table-cursor: 10,000 rows, every sort and dir, no duplicate, no gap', async (tt) => {
    const o = await fx(tt); if (!o) return;
    seedMany(o.db, 10000);
    const all = o.db.prepare('SELECT id, repo, lever, state, charged_minutes, created_at FROM mr_red_actions').all();
    for (const sort of Object.keys(SORT_COL)) {
      for (const dir of ['asc', 'desc']) {
        const seen = [];
        let cursor = null;
        for (let page = 0; page < 200; page++) {
          const r = await call(o.DB, `/api/mr-red/table?sort=${sort}&dir=${dir}&limit=100${cursor ? `&cursor=${cursor}` : ''}`);
          assert.equal(r.status, 200, JSON.stringify(r.body));
          seen.push(...r.body.actions.map((a) => a.id));
          cursor = r.body.next_cursor;
          if (!cursor) break;
        }
        assert.equal(seen.length, 10000, `${sort} ${dir}: ${seen.length} rows`);
        assert.equal(new Set(seen).size, 10000, `${sort} ${dir}: a duplicate`);
        assert.deepEqual(seen, expected(all, sort, dir), `${sort} ${dir}: order`);
      }
    }
  });

  await t.test('table-400: a bad cursor; a cursor of another sort type', async (tt) => {
    const o = await fx(tt); if (!o) return;
    for (let i = 0; i < 3; i++) insert(o.db, { charged_minutes: i, created_at: ago(3 - i) });
    const p1 = await call(o.DB, '/api/mr-red/table?sort=repo&limit=1');
    assert.ok(p1.body.next_cursor, 'page 1 has a cursor');
    assert.equal((await call(o.DB, `/api/mr-red/table?sort=repo&limit=1&cursor=${p1.body.next_cursor}`)).status, 200);
    assert.equal((await call(o.DB, `/api/mr-red/table?sort=charge&limit=1&cursor=${p1.body.next_cursor}`)).status, 400,
      'a repo (string) cursor on sort=charge');
    const p2 = await call(o.DB, '/api/mr-red/table?sort=charge&limit=1');
    assert.equal((await call(o.DB, `/api/mr-red/table?sort=lever&limit=1&cursor=${p2.body.next_cursor}`)).status, 400,
      'a charge (integer) cursor on sort=lever');
    const b64 = (v) => Buffer.from(JSON.stringify(v)).toString('base64url');
    for (const c of ['zzz', b64({ a: 1 }), b64(['x', 'not-a-time', 1]), b64(['x', ago(1), 'id']), b64(['x', ago(1)]), '%00']) {
      const r = await call(o.DB, `/api/mr-red/table?sort=repo&cursor=${c}`);
      assert.equal(r.status, 400, `cursor ${c}`);
      assert.equal(r.body.error, 'cursor');
    }
    assert.equal((await call(o.DB, `/api/mr-red/table?sort=time&cursor=${b64(['nope', ago(1), 3])}`)).status, 400,
      'sort=time wants a time value');
  });

  await t.test('explain: every /table shape, /charges, the judge reads use an index (10,000 rows)', async (tt) => {
    const o = await fx(tt); if (!o) return;
    seedMany(o.db, 10000);
    const { tableQuery, SQL } = await import('../src/routes/mr-red-charges.js');
    const cur = { time: ago(100), repo: 'example-org/b-repo', lever: 'freeze', state: 'done', charge: 10 };
    const cases = [];
    for (const sort of Object.keys(SORT_COL)) {
      for (const dir of ['asc', 'desc']) {
        for (const withCursor of [false, true]) {
          const q = tableQuery(sort, dir, withCursor ? [cur[sort], ago(100), 5000] : null, 26);
          cases.push([`table ${sort} ${dir}${withCursor ? ' cursor' : ''}`, q.sql, q.binds, false]);
        }
      }
    }
    cases.push(['charges', SQL.charges, [ago(30)], true]);
    const st = listQuery({ state: 'cleared' }, null, 101);
    cases.push(['judge state=cleared', st.sql, st.binds, false]);
    const st2 = listQuery({ state: 'cleared' }, [ago(100), 5000], 101);
    cases.push(['judge state=cleared cursor', st2.sql, st2.binds, false]);
    const lv = listQuery({ lever: 'codefix' }, null, 101);
    cases.push(['judge lever=', lv.sql, lv.binds, false]);
    const problems = (db, sql, binds, tempOk, search = false) => {
      const p = db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all(...binds).map((x) => x.detail);
      const out = [];
      for (const d of p) {
        if (/^SCAN mr_red_actions\b(?!.*USING (COVERING )?INDEX)/.test(d)) out.push(d);
        // A filtered read (the judge's state= and lever=) must SEARCH its
        // index; a SCAN of another index with a filter reads every row.
        if (search && /^SCAN mr_red_actions\b/.test(d)) out.push(`not a SEARCH: ${d}`);
        if (!tempOk && /TEMP B-TREE/.test(d)) out.push(d);
      }
      return { plan: p.join(' | '), out };
    };
    for (const [name, sql, binds, tempOk] of cases) {
      const { plan, out } = problems(o.db, sql, binds, tempOk, /^(judge|charges)/.test(name));
      assert.deepEqual(out, [], `${name}: ${plan}`);
      console.log(`# EXPLAIN ${name}: ${plan}`);
    }
    o.db.exec('DROP INDEX ix_mr_red_actions_lever_ca');
    const { out } = problems(o.db, lv.sql, lv.binds, false, true);
    assert.notDeepEqual(out, [], 'the lever read still passes with ix_mr_red_actions_lever_ca dropped');
  });

  await t.test('payload: 25 rows of 16 KB evidence stay under 300 KB', async (tt) => {
    const o = await fx(tt); if (!o) return;
    // Quotes and backslashes double when serialized: the worst case per char.
    const big = 'q"\\'.repeat(600);
    const ev = { statements: [big, big], verification_query: big,
      test_changes: [{ file: 'tests/x.sh', before: big, after: big, loosened: true }], why: 'w' };
    const evText = JSON.stringify(ev);
    assert.ok(evText.length > 14000 && evText.length <= 16384, `evidence is ${evText.length} chars`);
    for (let i = 0; i < 25; i++) insert(o.db, { evidence_json: evText });
    const r = await call(o.DB, '/api/mr-red/table?limit=25');
    assert.equal(r.status, 200);
    assert.equal(r.body.actions.length, 25);
    assert.ok(r.bytes < 300 * 1024, `one page is ${r.bytes} bytes`);
    const e0 = r.body.actions[0].evidence;
    assert.equal(e0.clipped, true, 'a cut row says so');
    assert.ok(e0.statements[0].startsWith('q"\\'), 'the drawer still gets the start of each statement');
    console.log(`# payload: 25 rows of max evidence = ${r.bytes} bytes`);
  });

  const RULE = async () => (await import('../src/routes/retention.d/bh-9532-mr-red.js')).default
    .find((x) => x.rule === 'mr_red_actions.age');
  const seedRetention = (db) => {
    const ids = {};
    for (const [name, state, created_at] of [['oldDone', 'done', ago(400)], ['oldObserved', 'observed', ago(400)],
      ['oldReturned', 'returned', ago(400)], ['oldStarted', 'started', ago(400)],
      ['oldDispatched', 'dispatched', ago(400)], ['newDone', 'done', ago(10)]]) {
      ids[name] = insert(db, { state, created_at });
    }
    return ids;
  };

  await t.test('retention-dry: the seeded dry run counts and removes nothing', async (tt) => {
    const o = await fx(tt); if (!o) return;
    assert.ok(await RULE(), 'no mr_red_actions.age rule');
    seedRetention(o.db);
    const r = await call(o.DB, '/api/retention/run', { method: 'POST', body: {} });
    assert.equal(r.status, 200, JSON.stringify(r.body));
    const rule = r.body.rules.find((x) => x.rule === 'mr_red_actions.age');
    assert.ok(rule, JSON.stringify(r.body.rules.map((x) => x.rule)));
    assert.equal(rule.error, null);
    assert.equal(rule.counted, 3);
    assert.equal(rule.removed, 0);
    assert.equal(o.db.prepare('SELECT count(*) AS n FROM mr_red_actions').get().n, 6);
    const runs = o.db.prepare("SELECT dry_run, counted FROM retention_runs WHERE rule='mr_red_actions.age'").all();
    assert.deepEqual(runs.map((x) => [x.dry_run, x.counted]), [[1, 3]]);
  });

  await t.test('retention-live: old terminal rows deleted; open and recent rows kept', async (tt) => {
    const o = await fx(tt); if (!o) return;
    const ids = seedRetention(o.db);
    o.db.prepare("UPDATE settings SET value='0' WHERE key='retention.dry_run'").run();
    const r = await call(o.DB, '/api/retention/run', { method: 'POST', body: {} });
    const rule = r.body.rules.find((x) => x.rule === 'mr_red_actions.age');
    assert.equal(rule.error, null);
    assert.equal(rule.removed, 3);
    const left = o.db.prepare('SELECT id FROM mr_red_actions ORDER BY id').all().map((x) => x.id);
    assert.deepEqual(left, [ids.oldStarted, ids.oldDispatched, ids.newDone]);
    assert.equal(o.db.prepare("SELECT count(*) AS n FROM retention_runs WHERE rule='mr_red_actions.age'").get().n, 1);
  });

  await t.test('retention-explain: the ids read is an index range in time order; del by key', async (tt) => {
    const o = await fx(tt); if (!o) return;
    seedMany(o.db, 10000);
    const r = await RULE();
    assert.deepEqual(planProblems(o.db, r), []);
    const p = o.db.prepare(`EXPLAIN QUERY PLAN ${r.ids}`).all('2026-01-01T00:00:00Z', 500).map((x) => x.detail).join(' | ');
    assert.match(p, /ix_mr_red_actions_created/);
    console.log(`# EXPLAIN retention ids: ${p}`);
  });
});
