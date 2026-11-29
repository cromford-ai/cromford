// BH-9395: staff agents, one row per finding. The state rows of a finding
// (staff_finding_states), driven through the REAL worker.fetch against the
// composed jobs schema (the node:sqlite D1 shim).
//
//   S1  the same security item claimed 3 times: 1 finding, seen_count 3,
//       last_checked_at = the 3rd claim, exactly 1 state row (on, new, open)
//   S2  a finding with no state row (pre-BH-9395), claimed again: 1 state row,
//       reason new, opened_at = the finding's claimed_at
//   S3  the sweep clears it: 2 state rows, the first closed by the tick_key,
//       the second off/cleared and open; a replay clears 0; a kept fp clears 0
//   S4  the cleared item comes back: off closed, on/reopened open, seen reset
//   S5  severity high, high, low: 2 state rows; 'High' is 400 with no write
//   S6  another agent claims with another severity: no row, last_checked moves
//   S7  a second open row is refused by the unique-while-open index; a state
//       write that throws answers the claim plus state "unrecorded"
//   S8  sweep validation, the keep_max row and its fallback, agent scope
//   S9  EXPLAIN QUERY PLAN at seeded volume: every new read names its index
//   S10 retention: dry run deletes 0; live deletes old closed and orphan rows
//   S11 the timeline: empty ticks are not events, last_tick still is; a
//       cleared state is one finding.state event with the finding id and title
//   S12 round trip: /api/staff/findings and /api/staff/finding carry the state
//
// MUTATIONS (D1), each tried once by hand: always insert on a repeat -> S1
// red; ignore keep in the sweep -> S3 red; drop the work predicate -> S11 red;
// drop the reopen branch -> S4 red.
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { fingerprint } from '../../../agent-core/src/index.js';

const SECRET = 'secret-fixture';
const ANCHOR = Date.now();  // determinism: ok the single anchor; every seeded time is an offset before it, and the route's clock only moves forward from it
const isoAgo = (s) => new Date(ANCHOR - s * 1000).toISOString().replace(/\.\d{3}Z$/, 'Z');
const DAY = 86400;
const call = (DB, path, { method = 'POST', body } = {}) => worker.fetch(new Request(`https://jobs.test${path}`, {
  method,
  headers: { authorization: `Bearer ${SECRET}`, 'content-type': 'application/json' },
  body: body === undefined ? undefined : JSON.stringify(body),
}), { DB, HARNESS_SECRET: SECRET }).then(async (res) => ({ status: res.status, body: await res.json().catch(() => null) }));

const claim = (DB, item, { agent = 'watchman', severity, cls = 'leak' } = {}) => call(DB, '/api/staff/findings/claim', {
  body: {
    agent, item, title: 'Fixture security finding', class: cls,
    source: { kind: 'alert', url: 'https://example.com/alerts/fixture-9395', labels: ['ops'] },
    observedAt: '2026-11-10T00:00:00Z',
    ...(severity === undefined ? {} : { severity }),
  },
});
const sweep = (DB, body) => call(DB, '/api/staff/findings/sweep', { body });
const states = (db, fp) => db.prepare('SELECT * FROM staff_finding_states WHERE fingerprint=? ORDER BY id').all(fp);
const seen = (db, fp) => db.prepare('SELECT * FROM staff_finding_seen WHERE fingerprint=?').get(fp);
// Move every time a test owns back by s seconds, so the next write is later.
const backdate = (db, fp, s) => {
  db.prepare('UPDATE staff_finding_states SET last_checked_at=?, opened_at=? WHERE fingerprint=? AND closed_at IS NULL').run(isoAgo(s), isoAgo(s), fp);
  db.prepare('UPDATE staff_finding_seen SET last_checked_at=? WHERE fingerprint=?').run(isoAgo(s), fp);
};
const setSetting = (db, key, value) => db.prepare(
  "INSERT INTO settings (key,value,note,actor,updated_at) VALUES (?,?,'fixture','test','2026-11-10T00:00:00Z') ON CONFLICT(key) DO UPDATE SET value=excluded.value"
).run(key, value);

test('BH-9395 staff finding states', async (t) => {
  const probe = await openDb();
  if (probe === null) { t.skip('node:sqlite unavailable in this runtime'); return; }

  await t.test('S1 three claims of one security finding: 1 row, seen_count 3, 1 state row', async () => {
    const { DB, db } = await openDb();
    const item = { repo: 'a/b', check: 'secret-scan', file: 'src/x.js', rule: 's1-fixture' };
    const fp = fingerprint(item);
    const r1 = await claim(DB, item);
    assert.equal(r1.status, 200, JSON.stringify(r1.body));
    assert.equal(r1.body.state.state, 'on');
    backdate(db, fp, 1200);
    const r2 = await claim(DB, item);
    backdate(db, fp, 600);
    const r3 = await claim(DB, item);
    assert.deepEqual([r2.status, r3.status], [409, 409]);
    assert.equal(r1.body.fingerprint, fp);
    assert.equal(r3.body.fingerprint, fp);
    assert.equal(db.prepare('SELECT count(*) AS n FROM staff_findings').get().n, 1);
    assert.equal(seen(db, fp).seen_count, 3);
    const rows = states(db, fp);
    assert.equal(rows.length, 1, JSON.stringify(rows));
    assert.deepEqual([rows[0].state, rows[0].reason, rows[0].closed_at, rows[0].agent], ['on', 'new', null, 'watchman']);
    assert.ok(rows[0].last_checked_at > isoAgo(600), `last_checked_at did not move: ${rows[0].last_checked_at}`);
    assert.equal(rows[0].last_checked_at, r3.body.last_checked_at);
    assert.equal(r3.body.state.last_checked_at, rows[0].last_checked_at);
    assert.equal(r3.body.state.state, 'on');
  });

  await t.test('S2 a legacy finding (no state row): the repeat writes on/new from claimed_at', async () => {
    const { DB, db } = await openDb();
    const item = { repo: 'a/b', rule: 's2-legacy' };
    const fp = fingerprint(item);
    assert.equal((await claim(DB, item)).status, 200);
    const legacy = isoAgo(20 * DAY);
    db.exec('DELETE FROM staff_finding_states');
    db.prepare('UPDATE staff_findings SET claimed_at=? WHERE fingerprint=?').run(legacy, fp);
    const r = await claim(DB, item);
    assert.equal(r.status, 409);
    const rows = states(db, fp);
    assert.equal(rows.length, 1);
    assert.deepEqual([rows[0].state, rows[0].reason, rows[0].opened_at], ['on', 'new', legacy]);
    assert.equal((await claim(DB, item)).status, 409);
    assert.equal(states(db, fp).length, 1, 'the next repeat is a touch');
  });

  await t.test('S3 the sweep clears it: a second row "cleared", the first row closed', async () => {
    const { DB, db } = await openDb();
    const item = { repo: 'a/b', rule: 's3-clear' };
    const fp = fingerprint(item);
    for (let i = 0; i < 3; i++) await claim(DB, item, { severity: 'high' });
    const tick = 'watchman-20261110t120000z-1';
    const s = await sweep(DB, { agent: 'watchman', tick_key: tick, keep: [] });
    assert.equal(s.status, 200, JSON.stringify(s.body));
    assert.equal(s.body.cleared, 1);
    assert.deepEqual(s.body.fingerprints, [fp]);
    const rows = states(db, fp);
    assert.equal(rows.length, 2, JSON.stringify(rows));
    assert.ok(rows[0].closed_at, 'the first row is closed');
    assert.equal(rows[0].closed_by, tick);
    assert.deepEqual([rows[1].state, rows[1].reason, rows[1].closed_at, rows[1].severity, rows[1].tick_key],
      ['off', 'cleared', null, 'high', tick]);
    assert.equal(rows[1].opened_at, rows[0].closed_at);
    const replay = await sweep(DB, { agent: 'watchman', tick_key: tick, keep: [] });
    assert.equal(replay.status, 200);
    assert.equal(replay.body.cleared, 0);
    assert.equal(states(db, fp).length, 2, 'a replay writes no row');
    // A kept fingerprint never clears.
    const item2 = { repo: 'a/b', rule: 's3-kept' };
    const fp2 = fingerprint(item2);
    await claim(DB, item2);
    const k = await sweep(DB, { agent: 'watchman', tick_key: 'watchman-20261110t120500z-2', keep: [fp2] });
    assert.equal(k.body.cleared, 0);
    assert.equal(states(db, fp2).length, 1);
  });

  await t.test('S4 a cleared finding comes back: on again, the seen count restarts', async () => {
    const { DB, db } = await openDb();
    const item = { repo: 'a/b', rule: 's4-reopen' };
    const fp = fingerprint(item);
    await claim(DB, item); await claim(DB, item);
    assert.equal(seen(db, fp).seen_count, 2);
    await sweep(DB, { agent: 'watchman', tick_key: 'watchman-20261110t130000z-1', keep: [] });
    const r = await claim(DB, item);
    assert.equal(r.status, 409);
    const rows = states(db, fp);
    assert.equal(rows.length, 3, JSON.stringify(rows));
    assert.ok(rows[1].closed_at, 'the off row is closed');
    assert.equal(rows[1].closed_by, 'claim');
    assert.deepEqual([rows[2].state, rows[2].reason, rows[2].closed_at], ['on', 'reopened', null]);
    const sr = seen(db, fp);
    assert.equal(sr.seen_count, 1);
    assert.equal(sr.first_seen_at, rows[2].opened_at);
    assert.equal(r.body.seen_count, 1);
  });

  await t.test('S5 severity: high, high, low gives 2 rows; High is 400 with no write', async () => {
    const { DB, db } = await openDb();
    const item = { repo: 'a/b', rule: 's5-severity' };
    const fp = fingerprint(item);
    assert.equal((await claim(DB, item, { severity: 'high' })).status, 200);
    assert.equal((await claim(DB, item, { severity: 'high' })).status, 409);
    assert.equal(states(db, fp).length, 1, 'same severity is a touch');
    const r = await claim(DB, item, { severity: 'low' });
    assert.equal(r.status, 409);
    const rows = states(db, fp);
    assert.equal(rows.length, 2);
    assert.deepEqual([rows[0].severity, rows[0].reason, !!rows[0].closed_at], ['high', 'new', true]);
    assert.deepEqual([rows[1].severity, rows[1].reason, rows[1].state, rows[1].closed_at], ['low', 'severity', 'on', null]);
    assert.equal(r.body.state.severity, 'low');
    // null -> a value is a change too; null -> null is not.
    const item2 = { repo: 'a/b', rule: 's5-null' };
    await claim(DB, item2); await claim(DB, item2);
    assert.equal(states(db, fingerprint(item2)).length, 1);
    await claim(DB, item2, { severity: 'high' });
    assert.equal(states(db, fingerprint(item2)).length, 2);
    for (const bad of ['High', '', 'a'.repeat(21), 3]) {
      const before = db.prepare('SELECT count(*) AS n FROM staff_finding_states').get().n;
      const b = await claim(DB, { repo: 'a/b', rule: `s5-bad-${String(bad).length}` }, { severity: bad });
      assert.equal(b.status, 400, `severity ${JSON.stringify(bad)}`);
      assert.equal(b.body.error, 'severity');
      assert.equal(db.prepare('SELECT count(*) AS n FROM staff_finding_states').get().n, before);
    }
    assert.equal((await claim(DB, { repo: 'a/b', rule: 's5-null-ok' }, { severity: null })).status, 200);
  });

  await t.test('S6 another agent repeats with another severity: a touch only', async () => {
    const { DB, db } = await openDb();
    const item = { repo: 'a/b', rule: 's6-other' };
    const fp = fingerprint(item);
    await claim(DB, item, { severity: 'high' });
    backdate(db, fp, 900);
    const r = await claim(DB, item, { agent: 'inspector', severity: 'low' });
    assert.equal(r.status, 409);
    const rows = states(db, fp);
    assert.equal(rows.length, 1);
    assert.deepEqual([rows[0].severity, rows[0].agent], ['high', 'watchman']);
    assert.ok(rows[0].last_checked_at > isoAgo(900), 'last_checked_at moved');
    // And another agent never reopens a cleared finding.
    await sweep(DB, { agent: 'watchman', tick_key: 'watchman-20261110t140000z-1', keep: [] });
    await claim(DB, item, { agent: 'inspector' });
    assert.equal(states(db, fp).length, 2);
    assert.equal(states(db, fp)[1].state, 'off');
  });

  await t.test('S7 unique while open; a failed state write says state "unrecorded"', async () => {
    const { DB, db } = await openDb();
    const item = { repo: 'a/b', rule: 's7-unique' };
    const fp = fingerprint(item);
    await claim(DB, item);
    assert.throws(() => db.prepare(
      "INSERT INTO staff_finding_states (fingerprint, agent, state, reason, opened_at, last_checked_at) VALUES (?, 'watchman', 'on', 'new', ?, ?)"
    ).run(fp, isoAgo(1), isoAgo(1)), /UNIQUE/);
    db.exec('DROP TABLE staff_finding_states');
    const r = await claim(DB, { repo: 'a/b', rule: 's7-unrecorded' });
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.equal(r.body.claimed, true);
    assert.equal(r.body.state, 'unrecorded');
    assert.equal(r.body.seen_count, 1);
    const r2 = await claim(DB, item);
    assert.equal(r2.status, 409);
    assert.equal(r2.body.error, 'already_claimed');
    assert.equal(r2.body.state, 'unrecorded');
  });

  await t.test('S8 sweep validation, keep_max, and agent scope', async () => {
    const { DB, db } = await openDb();
    const tk = 'watchman-20261110t150000z-1';
    const FPX = (i) => i.toString(16).padStart(64, '0');
    const cases = [
      [{ agent: 'Bad Agent', tick_key: tk, keep: [] }, 400, 'agent'],
      [{ agent: 'watchman', tick_key: 'BAD KEY', keep: [] }, 400, 'tick_key'],
      [{ agent: 'watchman', tick_key: tk, keep: 'x' }, 400, 'keep'],
      [{ agent: 'watchman', tick_key: tk }, 400, 'keep'],
      [{ agent: 'watchman', tick_key: tk, keep: ['xyz'] }, 400, 'keep'],
      [{ agent: 'watchman', tick_key: tk, keep: ['A'.repeat(64)] }, 400, 'keep'],
      [{ agent: 'nobody-here', tick_key: tk, keep: [] }, 404, null],
    ];
    for (const [body, status, err] of cases) {
      const r = await sweep(DB, body);
      assert.equal(r.status, status, JSON.stringify(body));
      if (err) assert.equal(r.body.error, err);
    }
    db.prepare("UPDATE staff_agents SET status='paused' WHERE name='inspector'").run();
    const p = await sweep(DB, { agent: 'inspector', tick_key: tk, keep: [] });
    assert.equal(p.status, 409);
    assert.equal(p.body.error, 'agent_not_active');
    setSetting(db, 'staff.sweep.keep_max', '2');
    assert.equal((await sweep(DB, { agent: 'watchman', tick_key: tk, keep: [FPX(1), FPX(2)] })).status, 200);
    const over = await sweep(DB, { agent: 'watchman', tick_key: tk, keep: [FPX(1), FPX(2), FPX(3)] });
    assert.equal(over.status, 400);
    assert.equal(over.body.error, 'keep');
    db.prepare("DELETE FROM settings WHERE key='staff.sweep.keep_max'").run();
    const k200 = Array.from({ length: 200 }, (_, i) => FPX(i + 1));
    assert.equal((await sweep(DB, { agent: 'watchman', tick_key: tk, keep: k200 })).status, 200);
    assert.equal((await sweep(DB, { agent: 'watchman', tick_key: tk, keep: [...k200, FPX(999)] })).status, 400);
    // Agent scope: watchman's sweep never clears dispatcher's open rows.
    const di = { repo: 'a/b', rule: 's8-dispatcher' };
    await claim(DB, di, { agent: 'dispatcher' });
    const w = await sweep(DB, { agent: 'watchman', tick_key: 'watchman-20261110t150500z-2', keep: [] });
    assert.equal(w.body.cleared, 0);
    assert.equal(states(db, fingerprint(di)).length, 1);
    assert.equal(states(db, fingerprint(di))[0].state, 'on');
  });

  await t.test('S9 the hot reads use their indexes at seeded volume', async () => {
    const { db } = await openDb();
    db.exec('BEGIN');
    const agents = ['watchman', 'clerk', 'inspector', 'dispatcher'];
    const fpOf = (i) => String(i).padStart(64, 'a');
    const fd = db.prepare(`INSERT INTO staff_findings (fingerprint, agent, title, source_kind, source_url, source_labels, observed_at, status, claimed_at, updated_at)
                           VALUES (?, ?, 't', 'alert', 'https://example.com/x', '[]', ?, 'filed', ?, ?)`);
    for (let i = 0; i < 5000; i++) fd.run(fpOf(i), agents[i % 4], isoAgo(i * 60), isoAgo(i * 60), isoAgo(i * 60));
    const st = db.prepare(`INSERT INTO staff_finding_states (fingerprint, agent, state, severity, reason, opened_at, last_checked_at, closed_at, closed_by)
                           VALUES (?, ?, ?, NULL, ?, ?, ?, ?, ?)`);
    for (let i = 0; i < 20000; i++) {
      const open = i < 5000;
      st.run(fpOf(open ? i : i % 7000), agents[i % 4], i % 3 ? 'on' : 'off', i % 5 ? 'new' : 'cleared',
        isoAgo(i * 60), isoAgo(i * 30), open ? null : isoAgo(i * 20), open ? null : 'claim');
    }
    const sn = db.prepare('INSERT INTO staff_finding_seen (fingerprint, agent, seen_count, first_seen_at, last_checked_at) VALUES (?,?,1,?,?)');
    for (let i = 0; i < 5000; i++) sn.run(fpOf(i), agents[i % 4], isoAgo(i * 60), isoAgo(i * 60));
    const tk = db.prepare(`INSERT INTO staff_ticks (tick_key, agent, started_at, ended_at, duration_s, phase, new_items, created_at)
                           VALUES (?, ?, ?, ?, 1, 'done', ?, ?)`);
    for (let i = 0; i < 20000; i++) tk.run(`v-${i}`, agents[i % 4], isoAgo(i * 60), isoAgo(i * 60), i % 10 ? 0 : 1, isoAgo(i * 60));
    db.exec('COMMIT');
    db.exec('ANALYZE');
    const plan = (sql, ...b) => db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all(...b).map((x) => x.detail);
    const uses = (lines, idx) => assert.ok(lines.some((l) => l.includes(idx)), `${idx} not used: ${lines.join(' | ')}`);
    const noScan = (lines) => assert.deepEqual(lines.filter((l) => /^SCAN (staff_\w+|s|st|f)\b/.test(l) && !/USING/.test(l)), [], lines.join(' | '));
    const { SQL } = await import('../src/routes/staff-finding-states.js');
    const { default: RULES } = await import('../src/routes/retention.d/bh-9395-staff-finding-states.js');
    const { SCREEN_SQL } = await import('../src/routes/staff-screen.js');
    const { ACTIVITY_SQL } = await import('../src/routes/staff-activity.js');
    const t0 = isoAgo(0);
    for (const [q, idx, b] of [
      [SQL.touchSame, 'ux_staff_finding_states_open', [fpOf(1), t0, null]],
      [SQL.touchAny, 'ux_staff_finding_states_open', [fpOf(1), t0]],
      [SQL.open, 'ux_staff_finding_states_open', [fpOf(1)]],
      [SQL.close, 'ux_staff_finding_states_open', [fpOf(1), t0, 'claim']],
      [SQL.sweepClose, 'idx_staff_finding_states_agent_on', ['watchman', t0, 'tk', '[]']],
      [SQL.sweepInsert, 'idx_staff_finding_states_closed', ['watchman', t0, 'tk']],
      [SQL.sweepRead, 'idx_staff_finding_states_agent_change', ['watchman', t0, 'tk']],
      [ACTIVITY_SQL.state(''), 'idx_staff_finding_states_agent_change', ['watchman', 51]],
      [ACTIVITY_SQL.tick(''), 'idx_staff_ticks_agent_work', ['watchman', 51]],
      [SCREEN_SQL.states, 'idx_staff_finding_states_fp', [fpOf(1), 51]],
      [SCREEN_SQL.findings, 'ux_staff_finding_states_open', ['watchman']],
    ]) { const l = plan(q, ...b); uses(l, idx); noScan(l); }
    uses(plan(RULES.find((r) => r.rule === 'staff_finding_states.closed').ids, isoAgo(365 * DAY), 500), 'idx_staff_finding_states_closed');
    uses(plan(RULES.find((r) => r.rule === 'staff_finding_states.orphan').ids, isoAgo(DAY), 500), 'idx_staff_finding_states_open_checked');
    for (const r of RULES) { noScan(plan(r.ids, isoAgo(DAY), 500)); noScan(plan(r.del, '[1]')); }
  });

  await t.test('S10 retention: dry run deletes 0; live deletes old closed and orphan open rows', async () => {
    const { DB, db } = await openDb();
    const live = { repo: 'a/b', rule: 's10-live' };
    await claim(DB, live);                                                     // open row with a finding: stays
    db.prepare('UPDATE staff_finding_states SET last_checked_at=?').run(isoAgo(30 * DAY));
    const ins = db.prepare(`INSERT INTO staff_finding_states (fingerprint, agent, state, reason, opened_at, last_checked_at, closed_at, closed_by)
                            VALUES (?, 'watchman', 'on', 'new', ?, ?, ?, 'claim')`);
    ins.run('1'.repeat(64), isoAgo(400 * DAY), isoAgo(400 * DAY), isoAgo(366 * DAY));   // closed 366 d: goes
    ins.run('2'.repeat(64), isoAgo(400 * DAY), isoAgo(400 * DAY), isoAgo(364 * DAY));   // closed 364 d: stays
    ins.run('3'.repeat(64), isoAgo(2 * DAY), isoAgo(2 * DAY), null);                     // orphan open 2 d: goes
    ins.run('4'.repeat(64), isoAgo(60), isoAgo(60), null);                               // orphan open, fresh: stays
    const count = () => db.prepare('SELECT count(*) AS n FROM staff_finding_states').get().n;
    const get = (k) => db.prepare('SELECT value FROM settings WHERE key=?').get(k)?.value;
    assert.equal(get('retention.staff_finding_states.closed_days'), '365');
    assert.equal(get('retention.staff_finding_states.orphan_days'), '1');
    const dry = await call(DB, '/api/retention/run', { body: {} });
    assert.equal(dry.status, 200, JSON.stringify(dry.body));
    assert.equal(count(), 5);
    db.prepare("UPDATE settings SET value='0' WHERE key='retention.dry_run'").run();
    const liveRun = await call(DB, '/api/retention/run', { body: {} });
    assert.equal(liveRun.status, 200, JSON.stringify(liveRun.body));
    assert.deepEqual(db.prepare('SELECT fingerprint FROM staff_finding_states ORDER BY fingerprint').all().map((x) => x.fingerprint[0]).sort(),
      ['2', '4', fingerprint(live)[0]].sort());
  });

  await t.test('S11 the timeline: empty ticks hidden, last_tick unfiltered, a cleared state is an event', async () => {
    const { DB, db } = await openDb();
    const Z = { collected: 0, new_items: 0, deferred: 0, model_calls: 0, digested: 0, filed: 0, refused: 0, unsupported: 0, failed: 0, held: 0 };
    const tickAt = (key, start, over) => call(DB, '/api/staff/ticks', {
      body: { tick_key: key, agent: 'watchman', started_at: start, ended_at: start, phase: 'done', collector_rc: 0, collector_s: 1, model_rc: null, ...Z, cost_run_id: null, ...over },
    });
    assert.equal((await tickAt('w-rc3', isoAgo(4000), { phase: 'collect', collector_rc: 3 })).status, 201);
    assert.equal((await tickAt('w-new1', isoAgo(3000), { new_items: 1, collected: 1 })).status, 201);
    assert.equal((await tickAt('w-norc', isoAgo(2000), { phase: 'collect', collector_rc: null })).status, 201);
    assert.equal((await tickAt('w-zero', isoAgo(1000), { collected: 3 })).status, 201);
    assert.equal((await tickAt('w-collect0', isoAgo(900), { phase: 'collect' })).status, 201);
    const a = await call(DB, '/api/staff/agent/watchman/activity', { method: 'GET' });
    assert.equal(a.status, 200, JSON.stringify(a.body));
    const tickIds = a.body.events.filter((e) => e.kind === 'tick').map((e) => e.id);
    const idOf = (k) => db.prepare('SELECT id FROM staff_ticks WHERE tick_key=?').get(k).id;
    assert.deepEqual(tickIds.sort(), [idOf('w-rc3'), idOf('w-new1')].sort());
    assert.equal(a.body.last_tick.id, idOf('w-collect0'));
    // Three claims are one finding.claimed event and no finding.state event.
    const item = { repo: 'a/b', rule: 's11-timeline' };
    for (let i = 0; i < 3; i++) await claim(DB, item);
    const b = await call(DB, '/api/staff/agent/watchman/activity', { method: 'GET' });
    assert.equal(b.body.events.filter((e) => e.kind === 'finding.claimed').length, 1);
    assert.equal(b.body.events.filter((e) => e.kind === 'finding.state').length, 0);
    await sweep(DB, { agent: 'watchman', tick_key: 'watchman-20261110t160000z-1', keep: [] });
    const c = await call(DB, '/api/staff/agent/watchman/activity', { method: 'GET' });
    const ev = c.body.events.filter((e) => e.kind === 'finding.state');
    assert.equal(ev.length, 1, JSON.stringify(c.body.events));
    const fid = db.prepare('SELECT id FROM staff_findings WHERE fingerprint=?').get(fingerprint(item)).id;
    assert.deepEqual([ev[0].state, ev[0].reason, ev[0].finding_id, ev[0].title], ['off', 'cleared', fid, 'Fixture security finding']);
    assert.equal(ev[0].fingerprint, undefined);
    assert.match(ev[0].cursor, /~finding\.state~\d+$/);
    // The cursor of a finding.state event pages.
    const p = await call(DB, `/api/staff/agent/watchman/activity?limit=1&before=${encodeURIComponent(c.body.events[0].cursor)}`, { method: 'GET' });
    assert.equal(p.status, 200, JSON.stringify(p.body));
  });

  await t.test('S11b archie: an idle sweep tick is hidden, a turn tick shows, last_tick unfiltered', async () => {
    // Main's BH-9127 puts Archie's ticks on its timeline; the work filter
    // (item 5) applies to them too: a sweep that checked and called nothing
    // is not a timeline row.
    const { DB, db } = await openDb();
    const Z = { collected: 0, new_items: 0, deferred: 0, model_calls: 0, digested: 0, filed: 0, refused: 0, unsupported: 0, failed: 0, held: 0 };
    const tickAt = (key, start, over) => call(DB, '/api/staff/ticks', {
      body: { tick_key: key, agent: 'archie', started_at: start, ended_at: start, phase: 'done', collector_rc: null, collector_s: null, model_rc: null, ...Z, cost_run_id: null, ...over },
    });
    assert.equal((await tickAt('archie-turn-1-1', isoAgo(2000), { model_calls: 1 })).status, 201);
    assert.equal((await tickAt('archie-sweep-2-1', isoAgo(1000), { collected: 4 })).status, 201);
    const a = await call(DB, '/api/staff/agent/archie/activity', { method: 'GET' });
    assert.equal(a.status, 200, JSON.stringify(a.body));
    const idOf = (k) => db.prepare('SELECT id FROM staff_ticks WHERE tick_key=?').get(k).id;
    assert.deepEqual(a.body.events.filter((e) => e.kind === 'tick').map((e) => e.id), [idOf('archie-turn-1-1')]);
    assert.equal(a.body.last_tick.id, idOf('archie-sweep-2-1'));
  });

  await t.test('S12 round trip: findings list and finding detail carry the state', async () => {
    const { DB, db } = await openDb();
    const item = { repo: 'a/b', rule: 's12-roundtrip' };
    const fp = fingerprint(item);
    for (let i = 0; i < 3; i++) await claim(DB, item);
    const l1 = await call(DB, '/api/staff/findings?agent=watchman', { method: 'GET' });
    assert.equal(l1.status, 200, JSON.stringify(l1.body));
    const f1 = l1.body.findings.find((f) => f.fingerprint === fp);
    assert.deepEqual([f1.seen_count, f1.state], [3, 'on']);
    assert.equal(f1.last_checked_at, seen(db, fp).last_checked_at);
    assert.equal(f1.first_seen_at, seen(db, fp).first_seen_at);
    await sweep(DB, { agent: 'watchman', tick_key: 'watchman-20261110t170000z-1', keep: [] });
    const l2 = await call(DB, '/api/staff/findings?agent=watchman', { method: 'GET' });
    const f2 = l2.body.findings.find((f) => f.fingerprint === fp);
    assert.equal(f2.state, 'off');
    assert.equal(f2.state_at, states(db, fp)[1].opened_at);
    const d = await call(DB, `/api/staff/finding?id=${f2.id}`, { method: 'GET' });
    assert.equal(d.status, 200);
    assert.deepEqual(d.body.states.map((s) => s.state), ['off', 'on']);
    assert.equal(d.body.states_truncated, false);
    setSetting(db, 'staff.finding_states_max', '1');
    const d1 = await call(DB, `/api/staff/finding?id=${f2.id}`, { method: 'GET' });
    assert.deepEqual([d1.body.states.length, d1.body.states_truncated, d1.body.states[0].state], [1, true, 'off']);
    db.prepare("DELETE FROM settings WHERE key='staff.finding_states_max'").run();
    const ins = db.prepare(`INSERT INTO staff_finding_states (fingerprint, agent, state, reason, opened_at, last_checked_at, closed_at, closed_by)
                            VALUES (?, 'watchman', 'on', 'severity', ?, ?, ?, 'claim')`);
    for (let i = 0; i < 60; i++) ins.run(fp, isoAgo(DAY + i), isoAgo(DAY + i), isoAgo(DAY + i));
    const d2 = await call(DB, `/api/staff/finding?id=${f2.id}`, { method: 'GET' });
    assert.deepEqual([d2.body.states.length, d2.body.states_truncated], [50, true]);
  });
});
