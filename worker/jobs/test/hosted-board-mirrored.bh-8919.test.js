// BH-8919 (BH-7913 wave 2): a write to a MIRRORED ticket (source is not
// 'hosted') answers 409 {error:"mirrored", reason} until wave 5 fills in the
// mirrored write path. Driven through the REAL worker.fetch on node:sqlite with
// the composed jobs schema (d1-tx.bh-8918.js). Every test seeds its own project.
//
//   M1-M4  comments, move, turn, assign on a mirrored row: 409 with a reason
//          that names the key and the source; 0 new comment, event and idem
//          rows; the ticket row does not change
//   M5     the same writes on a hosted row still answer 201 / 200
//   M6     the system token and the operator token both get the 409
//   M7     decision table: github, linear, foo, 'Hosted' refused; 'hosted' allowed
import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { d1tx } from './lib/d1-tx.bh-8918.js';

const SECRET = 'fixture-harness-secret';
const sha = (s) => createHash('sha256').update(s).digest('hex');

async function fresh(t) {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  return { db: o.db, env: { DB: d1tx(o.db), HARNESS_SECRET: SECRET } };
}

async function call(E, method, path, { token, body, headers = {} } = {}) {
  const h = { ...headers };
  if (token !== undefined) h.authorization = `Bearer ${token}`;
  if (body !== undefined) h['content-type'] = 'application/json';
  const res = await worker.fetch(new Request(`https://jobs.test${path}`, {
    method, headers: h, body: body !== undefined ? JSON.stringify(body) : undefined,
  }), E.env);
  const text = await res.text();
  let json = null;
  try { json = JSON.parse(text); } catch { /* not json */ }
  return { status: res.status, body: json, text };
}

async function issue(E, project, keyPrefix, role = 'system') {
  const token = `tok-fixture-${role}-${project}`;
  const body = role === 'operator'
    ? { project: '*', tokenHash: sha(token), role }
    : { project, keyPrefix, tokenHash: sha(token), role };
  const r = await call(E, 'POST', '/api/hosted-board-admin/setup', { token: SECRET, body });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  return token;
}

const P = (p) => `/api/hosted-board/${p}`;
const count = (db, sql, ...b) => db.prepare(sql).get(...b).n;

// A project with one hosted ticket and one ticket turned mirrored (source set
// by a direct write, the way wave 5's intake will store it).
async function seed(E, project, prefix, source = 'jira') {
  const token = await issue(E, project, prefix);
  const mk = async (title) => {
    const r = await call(E, 'POST', `${P(project)}/boards/product-board/tickets`, { token, body: { title } });
    assert.equal(r.status, 201, JSON.stringify(r.body));
    return r.body;
  };
  const hosted = await mk('hosted one');
  const mirrored = await mk('mirrored one');
  E.db.prepare(`UPDATE hosted_board_tickets SET source=?, external_id='EXT-9', external_url='https://tracker.example/EXT-9'
                WHERE id=? AND project=?`).run(source, mirrored.id, project);
  return { token, hosted, mirrored };
}

const WRITES = [
  ['comments', { body: 'a note' }],
  ['move', { toStatus: 'review' }],
  ['turn', { to: 'client' }],
  ['assign', { kind: 'agent', id: 'builder' }],
];

const snapshot = (E, project, id) => ({
  row: JSON.stringify(E.db.prepare('SELECT * FROM hosted_board_tickets WHERE id=? AND project=?').get(id, project)),
  comments: count(E.db, 'SELECT COUNT(*) n FROM hosted_board_comments WHERE project=?', project),
  events: count(E.db, 'SELECT COUNT(*) n FROM hosted_board_events WHERE project=?', project),
  idem: count(E.db, 'SELECT COUNT(*) n FROM hosted_board_idem WHERE project=?', project),
});

WRITES.forEach(([verb, body], i) => {
  test(`M${i + 1} ${verb} on a mirrored ticket -> 409 mirrored with a reason; nothing written`, async (t) => {
    const E = await fresh(t); if (!E) return;
    const project = `pm${i + 1}`;
    const { token, mirrored } = await seed(E, project, 'PM');
    const before = snapshot(E, project, mirrored.id);
    for (const ref of [mirrored.id, mirrored.key]) {
      const r = await call(E, 'POST', `${P(project)}/tickets/${ref}/${verb}`, {
        token, body, headers: { 'idempotency-key': `idem-${verb}-${ref}` },
      });
      assert.equal(r.status, 409, r.text);
      assert.equal(r.body.error, 'mirrored');
      assert.match(r.body.reason, new RegExp(mirrored.key));
      assert.match(r.body.reason, /jira/);
    }
    assert.deepEqual(snapshot(E, project, mirrored.id), before, 'a mirrored write leaves no comment, event, idem or ticket change');
  });
});

test('M5 the same writes on a hosted ticket still succeed', async (t) => {
  const E = await fresh(t); if (!E) return;
  const { token, hosted } = await seed(E, 'pm5', 'PM');
  for (const [verb, body] of WRITES) {
    const r = await call(E, 'POST', `${P('pm5')}/tickets/${hosted.id}/${verb}`, { token, body });
    assert.equal(r.status, verb === 'comments' ? 201 : 200, `${verb}: ${r.text}`);
  }
  const row = E.db.prepare('SELECT status, waiting_on, assignee_id, comment_count FROM hosted_board_tickets WHERE id=?').get(hosted.id);
  assert.deepEqual({ ...row }, { status: 'review', waiting_on: 'client', assignee_id: 'builder', comment_count: 1 });
});

test('M6 the operator token also gets the 409', async (t) => {
  const E = await fresh(t); if (!E) return;
  const { mirrored } = await seed(E, 'pm6', 'PM');
  const op = await issue(E, 'pm6', null, 'operator');
  const before = snapshot(E, 'pm6', mirrored.id);
  for (const [verb, body] of WRITES) {
    const r = await call(E, 'POST', `${P('pm6')}/tickets/${mirrored.key}/${verb}`, { token: op, body });
    assert.equal(r.status, 409, `${verb}: ${r.text}`);
    assert.equal(r.body.error, 'mirrored');
  }
  assert.deepEqual(snapshot(E, 'pm6', mirrored.id), before);
  // A read of a mirrored ticket is not refused.
  assert.equal((await call(E, 'GET', `${P('pm6')}/tickets/${mirrored.key}`, { token: op })).status, 200);
});

test('M7 decision table: only the exact source "hosted" is writable', async (t) => {
  const cases = [['github', 409], ['linear', 409], ['foo', 409], ['Hosted', 409], ['hosted', 200]];
  for (const [n, [source, want]] of cases.entries()) {
    const E = await fresh(t); if (!E) return;
    const project = `pm7-${n}`;
    const { token, mirrored } = await seed(E, project, 'PM', source);
    const r = await call(E, 'POST', `${P(project)}/tickets/${mirrored.id}/move`, { token, body: { toStatus: 'done' } });
    assert.equal(r.status, want, `source ${source}: ${r.text}`);
    if (want === 409) assert.match(r.body.reason, new RegExp(`from ${source}\\.`));
  }
});
