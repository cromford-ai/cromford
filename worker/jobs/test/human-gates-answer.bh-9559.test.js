// BH-9581 (BH-9559 slice 2) section 3: the digest read and the answer path,
// driven through the REAL worker.fetch against the composed jobs schema (the
// node:sqlite D1 shim). Every case opens its own db and uses its own keys.
//
//   A1  /open: irreversible first, then oldest created_at first; limit, more
//   A2  answer by id -> answered, row returned
//   A3  a second answer -> 200 changed 0
//   A4  answer by repo+key answers the ONE open answerable row of that key;
//       two open answerable rows -> changed 0, ambiguous 2, both stay open
//       (BH-9581 review: one ANSWER never answers every gate of a ticket)
//   A5  400 on by=default, a blank answer, neither id nor repo+key
//   A6  EXPLAIN at 5,000 rows: /open uses idx_human_gates_open_created with
//       no temp b-tree; answer by key uses idx_human_gates_key
//   A7  recommended:true stores the row's own recommended text
//   A8  a hold/parked row stays open after an answer: answer stored,
//       review_at moves one hold_review_days window; by key it is not a target
//   A9  POST /close closes the open rows of (repo, key, lane) except
//       keep_reason, answered_by NULL; a re-ask of the same question after
//       the close is a new open row; 400 on a bad body
//   A10 a conductor row stays open after an answer (BH-9581 review: no answer
//       lifts a conductor park): answer, answered_by and asked_again_at are
//       stored, status stays open, resolved_at stays NULL, review_at is not
//       moved; a second answer replaces the note
//   A11 an answered gate's question_fp gets ':closed:<id>': the same question
//       asked again is a new open row (BH-9581 review)
//   A12 /close also closes a DEFAULTED row whose comment is not posted
//       (nobody told, nothing released), never a posted one (BH-9581 review)
//   A13 a needs-human row stays open after an answer (BH-9581 review: the
//       pause lifts only on a person's HUMAN-STEP-DONE comment): the answer
//       is a note, status open, resolved_at NULL; the sweep never defaults
//       it; /close (lane needs-human) then closes it
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';

const SECRET = 'test-secret-fixture';
const isoSec = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, 'Z');
const req = (DB, method, path, body) => worker.fetch(new Request(`https://jobs.test${path}`, {
  method,
  headers: { authorization: `Bearer ${SECRET}`, 'content-type': 'application/json' },
  ...(body === undefined ? {} : { body: JSON.stringify(body) }),
}), { DB, HARNESS_SECRET: SECRET }).then(async (res) => ({ status: res.status, body: await res.json().catch(() => null) }));
const answer = (DB, body) => req(DB, 'POST', '/api/human-gates/answer', body);
let seq = 0;
const seed = (db, key, o = {}) => {
  const r = { repo: 'cromford', lane: 'plan', gate_class: 'defaultable', status: 'open', created_at: '2026-11-01T00:00:00Z', ...o };
  seq += 1;
  return Number(db.prepare(`INSERT INTO human_gates (repo, key, lane, reason, gate_class, question, question_fp, recommended,
      reasons_json, default_answer, deadline_at, status, created_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)`)
    .run(r.repo, key, r.lane, 'plan_blocked', r.gate_class, `q ${key} ${seq}`, `fp${String(seq).padStart(14, '0')}`,
      `recommended for ${key}`, '["r"]', 'keep', '2026-12-01T00:00:00Z', r.status, r.created_at).lastInsertRowid);
};
const row = (db, id) => db.prepare('SELECT * FROM human_gates WHERE id=?').get(id);

test('BH-9581 human gate digest read and answer', async (t) => {
  const probe = await openDb();
  if (probe === null) { t.skip('node:sqlite unavailable in this runtime'); return; }

  await t.test('A1 /open lists irreversible first, then oldest first, with more', async () => {
    const { DB, db } = await openDb();
    const d1 = seed(db, 'BH-9201', { created_at: '2026-11-03T00:00:00Z' });
    const i1 = seed(db, 'BH-9202', { gate_class: 'irreversible', created_at: '2026-11-05T00:00:00Z' });
    const d0 = seed(db, 'BH-9203', { created_at: '2026-11-02T00:00:00Z' });
    const i0 = seed(db, 'BH-9204', { gate_class: 'irreversible', created_at: '2026-11-04T00:00:00Z' });
    seed(db, 'BH-9205', { status: 'answered' });
    const all = await req(DB, 'GET', '/api/human-gates/open?order=digest');
    assert.equal(all.status, 200, JSON.stringify(all.body));
    assert.deepEqual(all.body.gates.map((g) => g.id), [i0, i1, d0, d1]);
    assert.equal(all.body.more, false);
    assert.equal(all.body.gates[0].recommended, 'recommended for BH-9204');
    assert.deepEqual((await req(DB, 'GET', '/api/human-gates/open')).body.gates.map((g) => g.id), [i0, i1, d0, d1]);
    const three = await req(DB, 'GET', '/api/human-gates/open?order=digest&limit=3');
    assert.deepEqual([three.body.gates.map((g) => g.id), three.body.more], [[i0, i1, d0], true]);
    const one = await req(DB, 'GET', '/api/human-gates/open?limit=1');
    assert.deepEqual([one.body.gates.map((g) => g.id), one.body.more], [[i0], true]);
    const four = await req(DB, 'GET', '/api/human-gates/open?limit=4');
    assert.deepEqual([four.body.gates.length, four.body.more], [4, false]);
    db.prepare("UPDATE settings SET value='2' WHERE key='human_gate.open_max_rows'").run();
    const knob = await req(DB, 'GET', '/api/human-gates/open');
    assert.deepEqual([knob.body.gates.map((g) => g.id), knob.body.more], [[i0, i1], true]);
    for (const q of ['order=age', 'limit=0', 'limit=501', 'limit=abc', 'limit=-1', 'limit=1.5']) {
      assert.equal((await req(DB, 'GET', `/api/human-gates/open?${q}`)).status, 400, q);
    }
  });

  await t.test('A2 an answer by id answers the gate and returns it', async () => {
    const { DB, db } = await openDb();
    const id = seed(db, 'BH-9210');
    const r = await answer(DB, { id, answer: 'option B', by: 'console' });
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.equal(r.body.changed, 1);
    assert.deepEqual(r.body.gates.map((g) => [g.id, g.status, g.answer, g.answered_by]), [[id, 'answered', 'option B', 'console']]);
    assert.ok(r.body.gates[0].resolved_at);
    const s = row(db, id);
    assert.deepEqual([s.status, s.answer, s.answered_by], ['answered', 'option B', 'console']);
  });

  await t.test('A3 a second answer changes nothing', async () => {
    const { DB, db } = await openDb();
    const id = seed(db, 'BH-9211');
    assert.equal((await answer(DB, { id, answer: 'first', by: 'reply' })).body.changed, 1);
    const r = await answer(DB, { id, answer: 'second', by: 'console' });
    assert.deepEqual([r.status, r.body], [200, { changed: 0, gates: [] }]);
    assert.deepEqual([row(db, id).answer, row(db, id).answered_by], ['first', 'reply']);
    // A defaulted gate is not open either.
    const dflt = seed(db, 'BH-9212', { status: 'defaulted' });
    assert.deepEqual((await answer(DB, { id: dflt, answer: 'x', by: 'reply' })).body, { changed: 0, gates: [] });
  });

  await t.test('A4 an answer by repo+key answers only the one open answerable row', async () => {
    const { DB, db } = await openDb();
    const a = seed(db, 'BH-9220', { lane: 'plan' });
    const hold = seed(db, 'BH-9220', { lane: 'hold', created_at: '2026-10-01T00:00:00Z' });
    const done = seed(db, 'BH-9220', { lane: 'tackler', status: 'answered' });
    const other = seed(db, 'BH-9221');
    const otherRepo = seed(db, 'BH-9220', { repo: 'project-3' });
    const r = await answer(DB, { repo: 'cromford', key: 'BH-9220', answer: 'go', by: 'reply' });
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.equal(r.body.changed, 1);
    assert.deepEqual(r.body.gates.map((g) => g.id), [a]);
    assert.deepEqual([row(db, a).status, row(db, a).answered_by], ['answered', 'reply']);
    for (const id of [other, otherRepo, hold]) assert.equal(row(db, id).status, 'open');
    assert.equal(row(db, hold).answer, null);
    assert.equal(row(db, done).answer, null);
    // Two open answerable rows of one ticket: nothing is answered.
    const p = seed(db, 'BH-9222', { lane: 'plan' });
    const c = seed(db, 'BH-9222', { lane: 'needs-human' });
    const amb = await answer(DB, { repo: 'cromford', key: 'BH-9222', answer: 'go', by: 'reply' });
    assert.deepEqual([amb.status, amb.body], [200, { changed: 0, gates: [], ambiguous: 2 }]);
    for (const id of [p, c]) assert.deepEqual([row(db, id).status, row(db, id).answer], ['open', null]);
    // Only a hold row: no target.
    const h2 = seed(db, 'BH-9223', { lane: 'hold' });
    assert.deepEqual((await answer(DB, { repo: 'cromford', key: 'BH-9223', answer: 'go', by: 'reply' })).body, { changed: 0, gates: [] });
    assert.equal(row(db, h2).status, 'open');
  });

  await t.test('A5 a bad by, a blank answer or no target is 400 and writes nothing', async () => {
    const { DB, db } = await openDb();
    const id = seed(db, 'BH-9230');
    for (const body of [
      { id, answer: 'x', by: 'default' }, { id, answer: 'x', by: 'bot' }, { id, answer: 'x' },
      { id, answer: '   ', by: 'reply' }, { id, answer: '', by: 'reply' }, { id, by: 'reply' }, { id, answer: 7, by: 'reply' },
      { id, answer: 'x'.repeat(1001), by: 'reply' },
      { answer: 'x', by: 'reply' }, { repo: 'cromford', answer: 'x', by: 'reply' }, { key: 'BH-9230', answer: 'x', by: 'reply' },
      { id: 0, answer: 'x', by: 'reply' }, { id: String(id), answer: 'x', by: 'reply' },
      { repo: 'a b', key: 'BH-9230', answer: 'x', by: 'reply' },
      { id, answer: 'x', recommended: true, by: 'reply' }, { id, recommended: 'yes', by: 'reply' },
    ]) {
      const r = await answer(DB, body);
      assert.equal(r.status, 400, JSON.stringify(body));
    }
    assert.equal(row(db, id).status, 'open');
  });

  await t.test('A6 the reads use their indexes on 5,000 rows', async () => {
    const { db } = await openDb();
    const now = Date.parse('2026-11-12T00:00:00Z');
    const st = ['open', 'answered', 'defaulted', 'expired-irreversible'];
    const ins = db.prepare(`INSERT INTO human_gates (repo, key, lane, reason, gate_class, question, question_fp, recommended,
      reasons_json, default_answer, deadline_at, status, created_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)`);
    db.exec('BEGIN');
    for (let i = 0; i < 5000; i++) {
      ins.run(`repo-${i % 7}`, `BH-${i % 1200}`, ['plan', 'conductor', 'hold'][i % 3], 'plan_blocked', i % 3 ? 'defaultable' : 'irreversible',
        `q${i}`, String(i).padStart(16, '0'), 'yes', '["r"]', 'yes', isoSec(now + 86400e3), st[i % 4], isoSec(now - i * 3600e3));
    }
    db.exec('COMMIT');
    db.exec('ANALYZE');
    const { SQL } = await import('../src/routes/human-gates-answer.js');
    const plan = (sql, ...b) => db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all(...b).map((x) => x.detail);
    const open = plan(SQL.open, 'defaultable', 51);
    assert.ok(open.some((l) => /^SEARCH human_gates USING (COVERING )?INDEX idx_human_gates_open_created/.test(l)), open.join(' | '));
    assert.ok(!open.some((l) => /USE TEMP B-TREE/.test(l)), open.join(' | '));
    const byKey = plan(SQL.keyOpen, 'repo-1', 'BH-8');
    assert.ok(byKey.some((l) => /^SEARCH human_gates USING (COVERING )?INDEX idx_human_gates_key/.test(l)), byKey.join(' | '));
    const close = plan(SQL.close, isoSec(now), 'closed: x', 'repo-1', 'BH-8', 'hold', '');
    assert.ok(close.some((l) => /^SEARCH human_gates USING (COVERING )?INDEX idx_human_gates_key/.test(l)), close.join(' | '));
    const holdId = plan(SQL.answerHoldId, 'x', 'reply', isoSec(now), 8, isoSec(now));
    assert.ok(holdId.some((l) => /^SEARCH human_gates USING INTEGER PRIMARY KEY/.test(l)), holdId.join(' | '));
    const noteId = plan(SQL.answerNoteId, 'x', 'reply', isoSec(now), 8);
    assert.ok(noteId.some((l) => /^SEARCH human_gates USING INTEGER PRIMARY KEY/.test(l)), noteId.join(' | '));
    const byId = plan(SQL.answerId, 'x', 'reply', isoSec(now), 8);
    assert.ok(byId.some((l) => /^SEARCH human_gates USING INTEGER PRIMARY KEY/.test(l)), byId.join(' | '));
  });

  await t.test('A7 recommended:true stores the row\'s own recommended text', async () => {
    const { DB, db } = await openDb();
    const id = seed(db, 'BH-9240');
    const r = await answer(DB, { id, recommended: true, by: 'console' });
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.deepEqual([r.body.changed, r.body.gates[0].answer], [1, 'recommended for BH-9240']);
    assert.equal(row(db, id).answer, 'recommended for BH-9240');
    const a = seed(db, 'BH-9241', { lane: 'plan' });
    db.prepare("UPDATE human_gates SET recommended='other text' WHERE id=?").run(a);
    const k = await answer(DB, { repo: 'cromford', key: 'BH-9241', recommended: true, by: 'reply' });
    assert.equal(k.body.changed, 1);
    assert.equal(row(db, a).answer, 'other text');
  });

  await t.test('A8 a hold or parked row stays open after an answer and moves one review window', async () => {
    const { DB, db } = await openDb();
    for (const lane of ['hold', 'parked']) {
      const id = seed(db, `BH-925${lane.length}`, { lane });
      db.prepare("UPDATE human_gates SET review_at='2026-11-01T00:00:00Z' WHERE id=?").run(id);
      const r = await answer(DB, { id, recommended: true, by: 'console' });
      assert.equal(r.status, 200, JSON.stringify(r.body));
      assert.equal(r.body.changed, 1);
      const s = row(db, id);
      assert.deepEqual([s.status, s.answer, s.answered_by, s.resolved_at], ['open', `recommended for BH-925${lane.length}`, 'console', null]);
      // The anchor is the route's own clock read: asked_again_at is the same `now`
      // the route used for review_at, so the test reads no clock of its own.
      assert.ok(s.asked_again_at);
      const days = (Date.parse(s.review_at) - Date.parse(s.asked_again_at)) / 86400e3;
      assert.ok(days > 6.99 && days < 7.01, `${s.asked_again_at} -> ${s.review_at}`);
    }
  });

  await t.test('A10 a conductor row stays open after an answer; the answer is a note', async () => {
    const { DB, db } = await openDb();
    const id = seed(db, 'PR-9261', { repo: 'o/r', lane: 'conductor', gate_class: 'irreversible' });
    const r = await answer(DB, { id, recommended: true, by: 'console' });
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.equal(r.body.changed, 1);
    let s = row(db, id);
    assert.deepEqual([s.status, s.answer, s.answered_by, s.resolved_at, s.review_at], ['open', 'recommended for PR-9261', 'console', null, null]);
    assert.ok(s.asked_again_at);
    const r2 = await answer(DB, { id, answer: 'no, not applied', by: 'console' });
    assert.equal(r2.body.changed, 1);
    s = row(db, id);
    assert.deepEqual([s.status, s.answer], ['open', 'no, not applied']);
  });

  await t.test('A13 a needs-human row stays open after an answer; the answer is a note', async () => {
    const { DB, db } = await openDb();
    const id = seed(db, 'BH-9261', { lane: 'needs-human' });
    const r = await answer(DB, { id, answer: 'done: applied migration 0020', by: 'console' });
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.equal(r.body.changed, 1);
    const s = row(db, id);
    assert.deepEqual([s.status, s.answer, s.answered_by, s.resolved_at], ['open', 'done: applied migration 0020', 'console', null]);
    assert.ok(s.asked_again_at);
    db.prepare("UPDATE human_gates SET gate_class='defaultable', deadline_at='2026-01-01T00:00:00Z' WHERE id=?").run(id);
    const sw = await req(DB, 'POST', '/api/human-gates/sweep', {});
    assert.equal(sw.status, 200, JSON.stringify(sw.body));
    assert.deepEqual(sw.body.defaulted.map((g) => g.id).filter((g) => g === id), []);
    assert.equal(row(db, id).status, 'open');
    const c = await req(DB, 'POST', '/api/human-gates/close', { repo: row(db, id).repo, key: 'BH-9261', lane: 'needs-human', why: 'a person posted HUMAN-STEP-DONE or RESUME on the thread' });
    assert.equal(c.body.changed, 1);
    assert.deepEqual([row(db, id).status, row(db, id).answered_by], ['answered', null]);
  });

  await t.test('A9 /close closes the open rows of one lane except keep_reason', async () => {
    const { DB, db } = await openDb();
    const migr = seed(db, 'PR-77', { lane: 'conductor', repo: 'o/r' });
    db.prepare("UPDATE human_gates SET reason='migration-gated' WHERE id=?").run(migr);
    const nhv = seed(db, 'PR-77', { lane: 'conductor', repo: 'o/r' });
    db.prepare("UPDATE human_gates SET reason='nhv' WHERE id=?").run(nhv);
    const plan = seed(db, 'PR-77', { lane: 'plan', repo: 'o/r' });
    const close = (b) => req(DB, 'POST', '/api/human-gates/close', b);
    const r = await close({ repo: 'o/r', key: 'PR-77', lane: 'conductor', why: 'the PR left BLOCKED_HUMAN', keep_reason: 'nhv' });
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.deepEqual(r.body.gates.map((g) => g.id), [migr]);
    const m = row(db, migr);
    assert.deepEqual([m.status, m.answered_by, m.answer], ['answered', null, 'closed: the PR left BLOCKED_HUMAN']);
    assert.ok(m.resolved_at);
    for (const id of [nhv, plan]) assert.equal(row(db, id).status, 'open');
    assert.equal((await close({ repo: 'o/r', key: 'PR-77', lane: 'conductor', why: 'merged' })).body.changed, 1);
    assert.equal(row(db, nhv).status, 'answered');
    assert.equal(row(db, plan).status, 'open');
    assert.equal((await close({ repo: 'o/r', key: 'PR-77', lane: 'conductor', why: 'again' })).body.changed, 0);
    // The same question asked again after the close is a new open row.
    const q = row(db, migr);
    assert.equal(q.question_fp.endsWith(`:closed:${migr}`), true, q.question_fp);
    const re = await req(DB, 'POST', '/api/human-gates', { repo: 'o/r', key: 'PR-77', lane: 'conductor', reason: 'migration-gated',
      question: q.question, recommended: 'apply it', reasons: ['r'], default_answer: 'keep the PR parked' });
    assert.equal(re.status, 200, JSON.stringify(re.body));
    assert.notEqual(re.body.gate.id, migr);
    assert.equal(row(db, re.body.gate.id).status, 'open');
    assert.equal(row(db, migr).status, 'answered');
    for (const b of [{ repo: 'o/r', key: 'PR-77', lane: 'conductor' }, { repo: 'o/r', key: 'PR-77', why: 'x' },
      { repo: 'o/r', key: 'pr-77', lane: 'conductor', why: 'x' }, { repo: 'o/r', key: 'PR-77', lane: 'conductor', why: '  ' },
      { repo: 'o/r', key: 'PR-77', lane: 'conductor', why: 'x', keep_reason: 'A B' }]) {
      assert.equal((await close(b)).status, 400, JSON.stringify(b));
    }
    assert.equal(row(db, plan).status, 'open');
  });

  await t.test('A11 an answered gate asked again is a new open row', async () => {
    const { DB, db } = await openDb();
    const id = seed(db, 'BH-9271');
    assert.equal((await answer(DB, { id, answer: 'yes', by: 'reply' })).body.changed, 1);
    const a = row(db, id);
    assert.equal(a.question_fp.endsWith(`:closed:${id}`), true, a.question_fp);
    const re = await req(DB, 'POST', '/api/human-gates', { repo: 'cromford', key: 'BH-9271', lane: 'plan', reason: 'plan_blocked',
      question: a.question, recommended: 'rec', reasons: ['r'], default_answer: 'keep' });
    assert.equal(re.status, 200, JSON.stringify(re.body));
    assert.notEqual(re.body.gate.id, id);
    assert.equal(row(db, re.body.gate.id).status, 'open');
    assert.deepEqual([row(db, id).status, row(db, id).answer], ['answered', 'yes']);
  });

  await t.test('A12 /close closes a defaulted row whose comment is not posted, never a posted one', async () => {
    const { DB, db } = await openDb();
    const unposted = seed(db, 'BH-9272');
    const posted = seed(db, 'BH-9272');
    const other = seed(db, 'BH-9273');
    db.prepare("UPDATE human_gates SET status='defaulted', answer='keep', answered_by='default', comment_posted=0 WHERE id IN (?, ?)").run(unposted, other);
    db.prepare("UPDATE human_gates SET status='defaulted', answer='keep', answered_by='default', comment_posted=1 WHERE id=?").run(posted);
    const r = await req(DB, 'POST', '/api/human-gates/close', { repo: 'cromford', key: 'BH-9272', lane: 'plan', why: 'the client replied on the thread' });
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.deepEqual(r.body.gates.map((g) => g.id), [unposted]);
    const u = row(db, unposted);
    assert.deepEqual([u.status, u.answered_by, u.answer], ['answered', null, 'closed: the client replied on the thread']);
    assert.deepEqual([row(db, posted).status, row(db, posted).answer], ['defaulted', 'keep']);
    assert.equal(row(db, other).status, 'defaulted');
  });
});
