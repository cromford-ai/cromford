// BH-9581 (BH-9559 slice 2) section 2: the default-at-deadline sweep, driven
// through the REAL worker.fetch against the composed jobs schema (the
// node:sqlite D1 shim). Every case opens its own db and uses its own keys.
//
//   S1  a defaultable gate 1 s past its deadline is defaulted
//   S2  1 s before its deadline it stays open
//   S3  an answered gate is untouched
//   S4  irreversible gates past the deadline stay open (4 seeded reasons and
//       an unknown one)
//   S5  a gate with no deadline gets now + deadline_hours, not a default
//   S6  flag human_gate.default.enabled=0: nothing changes, off:true
//   S7  the retry list holds a defaulted row until /comment-posted
//   S8  a gate of a lane not in human_gate.sweep_lanes stays open
//   S9  EXPLAIN QUERY PLAN at 5,000 rows: the default subquery and the retry
//       read (and the epoch grace UPDATE) use idx_human_gates_open_deadline
//   S10 /comment-posted refuses posted=3 and a bad id
//   S12 a gate created before human_gate.sweep_epoch (the contract era) past
//       its deadline gets epoch + deadline_hours and is not defaulted on the
//       first tick; a gate created after the epoch is defaulted (BH-9581 review)
//   S13 a defaulted gate's question_fp gets ':closed:<id>': the same question
//       asked again is a new open row with a future deadline, listed by /open
//       (BH-9581 review)
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';

const SECRET = 'test-secret-fixture';
const isoSec = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, 'Z');
// determinism: ok the route stamps its own clock; a past deadline is the
// whole second before this one, a future one at least 1 s after it.
const past = () => isoSec(Math.floor(Date.now() / 1000) * 1000 - 1000); // determinism: ok one second before the route's own clock
const ahead = () => isoSec(Math.ceil(Date.now() / 1000) * 1000 + 1000); // determinism: ok same anchor as above
const post = (DB, path, body) => worker.fetch(new Request(`https://jobs.test${path}`, {
  method: 'POST',
  headers: { authorization: `Bearer ${SECRET}`, 'content-type': 'application/json' },
  body: JSON.stringify(body),
}), { DB, HARNESS_SECRET: SECRET }).then(async (res) => ({ status: res.status, body: await res.json().catch(() => null) }));
const sweep = (DB, body = {}) => post(DB, '/api/human-gates/sweep', body);
const req = (DB, method, path) => worker.fetch(new Request(`https://jobs.test${path}`, {
  method, headers: { authorization: `Bearer ${SECRET}` },
}), { DB, HARNESS_SECRET: SECRET }).then(async (res) => ({ status: res.status, body: await res.json().catch(() => null) }));
let seq = 0;
// created_at defaults to the current second: never before the
// human_gate.sweep_epoch seed openDb() stamped, so only S12 sees the grace.
const nowSec = () => isoSec(Math.floor(Date.now() / 1000) * 1000); // determinism: ok at or after the epoch openDb seeded
const seed = (db, key, o = {}) => {
  const r = {
    repo: 'cromford', lane: 'plan', reason: 'plan_blocked', gate_class: 'defaultable', status: 'open',
    deadline_at: past(), answer: null, answered_by: null, comment_posted: 0, created_at: nowSec(), ...o,
  };
  seq += 1;
  return Number(db.prepare(`INSERT INTO human_gates (repo, key, lane, reason, gate_class, question, question_fp, recommended,
      reasons_json, default_answer, deadline_at, status, answer, answered_by, comment_posted, created_at)
      VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)`).run(r.repo, key, r.lane, r.reason, r.gate_class, `q ${key} ${seq}`,
    `fp${String(seq).padStart(14, '0')}`, 'rec', '["r"]', `default for ${key}`, r.deadline_at, r.status, r.answer,
    r.answered_by, r.comment_posted, r.created_at).lastInsertRowid);
};
const row = (db, id) => db.prepare('SELECT * FROM human_gates WHERE id=?').get(id);

test('BH-9581 human gate sweep', async (t) => {
  const probe = await openDb();
  if (probe === null) { t.skip('node:sqlite unavailable in this runtime'); return; }

  await t.test('S1 a defaultable gate past its deadline takes its default', async () => {
    const { DB, db } = await openDb();
    const id = seed(db, 'BH-9101');
    const r = await sweep(DB);
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.deepEqual(r.body.defaulted.map((g) => g.id), [id]);
    const g = r.body.defaulted[0];
    assert.deepEqual([g.status, g.answer, g.answered_by, g.comment_posted], ['defaulted', 'default for BH-9101', 'default', 0]);
    for (const f of ['id', 'repo', 'key', 'lane', 'reason', 'gate_class', 'status', 'question', 'recommended', 'default_answer',
      'answer', 'answered_by', 'deadline_at', 'review_at', 'created_at', 'resolved_at', 'asked_again_at', 'comment_posted']) {
      assert.ok(f in g, `row field ${f}`);
    }
    assert.ok(g.resolved_at);
    assert.equal(r.body.more, false);
    assert.equal(r.body.off, undefined);
    const s = row(db, id);
    assert.deepEqual([s.status, s.answer, s.answered_by, s.comment_posted], ['defaulted', 'default for BH-9101', 'default', 0]);
  });

  await t.test('S2 a gate before its deadline stays open', async () => {
    const { DB, db } = await openDb();
    const id = seed(db, 'BH-9102', { deadline_at: ahead() });
    const r = await sweep(DB);
    assert.equal(r.status, 200);
    assert.deepEqual(r.body.defaulted, []);
    assert.equal(row(db, id).status, 'open');
  });

  await t.test('S3 an answered gate is untouched', async () => {
    const { DB, db } = await openDb();
    const id = seed(db, 'BH-9103', { status: 'answered', answer: 'no', answered_by: 'reply' });
    const before = row(db, id);
    const r = await sweep(DB);
    assert.deepEqual(r.body.defaulted, []);
    assert.deepEqual(r.body.retry, []);
    assert.deepEqual(row(db, id), before);
  });

  await t.test('S4 an irreversible gate past its deadline stays open', async () => {
    const { DB, db } = await openDb();
    const ids = ['migration-gated', 'hotfix-migration-hold', 'provenance', 'security-allowlist', 'never-seeded']
      .map((reason, i) => seed(db, `BH-910${i + 4}`, { reason, gate_class: 'irreversible', lane: 'conductor' }));
    const r = await sweep(DB);
    assert.equal(r.status, 200);
    assert.deepEqual(r.body.defaulted, []);
    for (const id of ids) assert.deepEqual([row(db, id).status, row(db, id).answer], ['open', null]);
  });

  await t.test('S5 a gate with no deadline gets one and is not defaulted', async () => {
    const { DB, db } = await openDb();
    const id = seed(db, 'BH-9110', { deadline_at: null });
    const before = Date.now(); // determinism: ok bounds the route's own clock
    const r = await sweep(DB);
    assert.deepEqual(r.body.defaulted, []);
    const s = row(db, id);
    assert.equal(s.status, 'open');
    const h = (Date.parse(s.deadline_at) - before) / 3600e3;
    assert.ok(h > 23.99 && h <= 24.01, `deadline ${s.deadline_at} is ${h} h out`);
    // The next call does not default it either.
    assert.deepEqual((await sweep(DB)).body.defaulted, []);
  });

  await t.test('S6 the kill flag changes nothing', async () => {
    const { DB, db } = await openDb();
    db.prepare("UPDATE settings SET value='0' WHERE key='human_gate.default.enabled'").run();
    const id = seed(db, 'BH-9111');
    const nul = seed(db, 'BH-9112', { deadline_at: null });
    const r = await sweep(DB);
    assert.equal(r.status, 200);
    assert.deepEqual(r.body, { defaulted: [], retry: [], more: false, off: true });
    assert.equal(row(db, id).status, 'open');
    assert.equal(row(db, nul).deadline_at, null);
  });

  await t.test('S7 the retry list holds a defaulted row until its comment is posted', async () => {
    const { DB, db } = await openDb();
    const id = seed(db, 'BH-9113');
    const r1 = await sweep(DB);
    assert.deepEqual(r1.body.defaulted.map((g) => g.id), [id]);
    assert.deepEqual(r1.body.retry, []);
    const r2 = await sweep(DB);
    assert.deepEqual(r2.body.defaulted, []);
    assert.deepEqual(r2.body.retry.map((g) => g.id), [id]);
    assert.equal(r2.body.retry[0].answer, 'default for BH-9113');
    const p = await post(DB, '/api/human-gates/comment-posted', { id, posted: 1 });
    assert.deepEqual([p.status, p.body], [200, { changed: 1 }]);
    assert.deepEqual((await post(DB, '/api/human-gates/comment-posted', { id, posted: 2 })).body, { changed: 0 });
    assert.equal(row(db, id).comment_posted, 1);
    assert.deepEqual((await sweep(DB)).body.retry, []);
    // posted=2 (no comment channel) also ends the retry.
    const id2 = seed(db, 'BH-9114');
    await sweep(DB);
    assert.deepEqual((await post(DB, '/api/human-gates/comment-posted', { id: id2, posted: 2 })).body, { changed: 1 });
    assert.deepEqual((await sweep(DB)).body.retry, []);
    // An open row is never marked.
    const open = seed(db, 'BH-9115', { deadline_at: ahead() });
    assert.deepEqual((await post(DB, '/api/human-gates/comment-posted', { id: open, posted: 1 })).body, { changed: 0 });
  });

  await t.test('S8 a gate of a lane outside sweep_lanes stays open; limit and more', async () => {
    const { DB, db } = await openDb();
    const hold = seed(db, 'BH-9116', { lane: 'hold', reason: 'hold' });
    const r = await sweep(DB);
    assert.deepEqual(r.body.defaulted, []);
    assert.equal(row(db, hold).status, 'open');
    db.prepare("UPDATE settings SET value='plan,hold' WHERE key='human_gate.sweep_lanes'").run();
    const a = seed(db, 'BH-9117', { deadline_at: isoSec(Date.now() - 3 * 3600e3) }); // determinism: ok older than past()
    const r2 = await sweep(DB, { limit: 1 });
    assert.deepEqual(r2.body.defaulted.map((g) => g.id), [a], 'oldest deadline first');
    assert.equal(r2.body.more, true);
    const r3 = await sweep(DB, { limit: 5 });
    assert.deepEqual(r3.body.defaulted.map((g) => g.id), [hold]);
    assert.equal(r3.body.more, false);
  });

  await t.test('S9 the sweep reads use idx_human_gates_open_deadline on 5,000 rows', async () => {
    const { db } = await openDb();
    const now = Date.parse('2026-11-12T00:00:00Z');
    const st = ['open', 'answered', 'defaulted', 'expired-irreversible'];
    const ins = db.prepare(`INSERT INTO human_gates (repo, key, lane, reason, gate_class, question, question_fp, recommended,
      reasons_json, default_answer, deadline_at, status, comment_posted, created_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)`);
    db.exec('BEGIN');
    for (let i = 0; i < 5000; i++) {
      ins.run(`repo-${i % 7}`, `BH-${i}`, ['plan', 'conductor', 'hold'][i % 3], 'plan_blocked', i % 3 ? 'defaultable' : 'irreversible',
        `q${i}`, String(i).padStart(16, '0'), 'yes', '["r"]', 'yes', isoSec(now - i * 3600e3 + 86400e3), st[i % 4], i % 2,
        isoSec(now - i * 3600e3));
    }
    db.exec('COMMIT');
    db.exec('ANALYZE');
    const { SQL } = await import('../src/routes/human-gates-sweep.js');
    const plan = (sql, ...b) => db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all(...b).map((x) => x.detail);
    const lanes = JSON.stringify(['plan', 'conductor', 'tackler', 'needs-human']);
    const b = plan(SQL.defaultDue, isoSec(now), lanes, 50);
    assert.ok(b.some((l) => /^SEARCH human_gates USING (COVERING )?INDEX idx_human_gates_open_deadline/.test(l)), b.join(' | '));
    const c = plan(SQL.retry, 50);
    assert.ok(c.some((l) => /^SEARCH human_gates USING (COVERING )?INDEX idx_human_gates_open_deadline/.test(l)), c.join(' | '));
    const e = plan(SQL.epochGrace, isoSec(now), isoSec(now + 86400e3));
    assert.ok(e.some((l) => /^SEARCH human_gates USING (COVERING )?INDEX idx_human_gates_open_deadline/.test(l)), e.join(' | '));
    for (const l of [...b, ...c, ...e, ...plan(SQL.setDeadline, isoSec(now))]) {
      assert.ok(!/^SCAN human_gates\b/.test(l) || /USING/.test(l), `full scan: ${l}`);
    }
  });

  await t.test('S11 an open gate a person already answered (a conductor note) is never defaulted', async () => {
    const { DB, db } = await openDb();
    const id = seed(db, 'PR-9111', { repo: 'o/r', lane: 'conductor', reason: 'tightened', answer: 'no, not yet', answered_by: 'console' });
    const plain = seed(db, 'PR-9112', { repo: 'o/r', lane: 'conductor', reason: 'tightened' });
    const r = await sweep(DB);
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.deepEqual(r.body.defaulted.map((g) => g.id), [plain]);
    assert.deepEqual([row(db, id).status, row(db, id).answer, row(db, id).answered_by], ['open', 'no, not yet', 'console']);
  });

  await t.test('S10 /comment-posted refuses a bad posted or id', async () => {
    const { DB, db } = await openDb();
    const id = seed(db, 'BH-9118');
    await sweep(DB);
    for (const body of [{ id, posted: 3 }, { id, posted: 0 }, { id, posted: '1' }, { id, posted: 1.5 }, { id }, { id: 0, posted: 1 }, { id: '1', posted: 1 }, { posted: 1 }]) {
      const r = await post(DB, '/api/human-gates/comment-posted', body);
      assert.equal(r.status, 400, JSON.stringify(body));
    }
    assert.equal(row(db, id).comment_posted, 0);
  });

  await t.test('S12 a contract-era gate is not defaulted on the first tick', async () => {
    const { DB, db } = await openDb();
    const epoch = db.prepare("SELECT value FROM settings WHERE key='human_gate.sweep_epoch'").get();
    assert.ok(epoch && /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$/.test(epoch.value), `seeded epoch ${JSON.stringify(epoch)}`);
    const old = seed(db, 'BH-9120', { created_at: '2026-11-12T08:00:00Z', deadline_at: '2026-11-13T08:00:00Z' });
    const fresh = seed(db, 'BH-9121');
    const r = await sweep(DB);
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.deepEqual(r.body.defaulted.map((g) => g.id), [fresh]);
    const s = row(db, old);
    assert.equal(s.status, 'open');
    assert.equal(s.deadline_at, isoSec(Date.parse(epoch.value) + 24 * 3600e3));
    assert.deepEqual((await sweep(DB)).body.defaulted, [], 'the next tick does not default it either');
    // No epoch row (or a bad value): no grace, the old gate defaults.
    db.prepare("UPDATE settings SET value='not a time' WHERE key='human_gate.sweep_epoch'").run();
    db.prepare('UPDATE human_gates SET deadline_at=? WHERE id=?').run(past(), old);
    assert.deepEqual((await sweep(DB)).body.defaulted.map((g) => g.id), [old]);
  });

  await t.test('S13 a defaulted gate asked again is a new open row', async () => {
    const { DB, db } = await openDb();
    const put = (q) => post(DB, '/api/human-gates', { repo: 'o/r', key: 'PR-9122', lane: 'conductor', reason: 'nhv',
      question: q, recommended: 'approve', reasons: ['r'], default_answer: 'keep it parked', deadline_at: past() });
    const a = await put('PR #9122 needs a human verdict. Do you approve its head?');
    assert.equal(a.status, 200, JSON.stringify(a.body));
    db.prepare("UPDATE human_gates SET gate_class='defaultable' WHERE id=?").run(a.body.gate.id);
    assert.deepEqual((await sweep(DB)).body.defaulted.map((g) => g.id), [a.body.gate.id]);
    const d = row(db, a.body.gate.id);
    assert.equal(d.question_fp.endsWith(`:closed:${d.id}`), true, d.question_fp);
    const b = await post(DB, '/api/human-gates', { repo: 'o/r', key: 'PR-9122', lane: 'conductor', reason: 'nhv',
      question: 'PR #9122 needs a human verdict. Do you approve its head?', recommended: 'approve', reasons: ['r'],
      default_answer: 'keep it parked' });
    assert.equal(b.status, 200, JSON.stringify(b.body));
    assert.notEqual(b.body.gate.id, d.id);
    const n = row(db, b.body.gate.id);
    assert.equal(n.status, 'open');
    assert.ok(n.deadline_at > nowSec(), `new deadline ${n.deadline_at}`);
    assert.equal(row(db, d.id).status, 'defaulted');
    const open = await req(DB, 'GET', '/api/human-gates/open');
    assert.deepEqual(open.body.gates.map((g) => g.id), [n.id]);
  });
});
