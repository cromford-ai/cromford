// BH-11901: a hosted-board member (the `hbm` cookie: owner, member or viewer)
// must not write or read an internal comment, and must not carry a display name
// that the gates read as the harness. The lane token and the operator token keep
// their behaviour. Every call goes through the REAL worker.fetch on node:sqlite
// with the composed jobs schema (d1-tx.bh-8918.js: batch() is one transaction).
// Each test seeds its own project id. Mail is the fake of the mail seam.
//
//   A1 an owner and a member post isInternal:true: 400, no row in any table
//   A2 a member posts isInternal false, or none: 201, stored 0
//   A3 owner, member and viewer read a ticket by id and key: public comments only
//   A4 commentCount agrees in the ticket and list answers, also through a cursor
//   A5 the move, assign and turn answers carry the same count
//   A6 the lane and operator tokens still write, read and count internal comments
//   A7 reserved display names: 400 and no row, no mail; near misses: 201
//   A8 HIDDEN_COUNT_SQL uses its index at volume; one statement per list page
import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import worker from '../src/index.js';
import * as HB from '../src/lib/hosted-board.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { d1tx } from './lib/d1-tx.bh-8918.js';
import { plan, fullScans } from './lib/d1-volume.bh-6727.js';

const SECRET = 'fixture-harness-secret-internal';
const NOW = Date.now();  // determinism: ok the single anchor; every seeded time is an offset from it
const at = (days) => new Date(NOW + days * 86400e3).toISOString().replace(/\.\d{3}Z$/, 'Z');
const sha = (s) => createHash('sha256').update(s).digest('hex');
const HIDDEN_TEXT = 'fixture-internal-note';

async function fresh(t) {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  const DB = d1tx(o.db);
  const E = { db: o.db, prepared: 0 };
  const prepare = DB.prepare.bind(DB);
  DB.prepare = (sql) => { E.prepared += 1; return prepare(sql); };
  E.env = { DB, HARNESS_SECRET: SECRET, MAIL_SEAM_MODE: 'fake', MAIL_SEAM_OUTBOX: [] };
  return E;
}

async function call(E, method, path, { token, cookie, body, headers = {} } = {}) {
  const h = { ...headers };
  if (token !== undefined) h.authorization = `Bearer ${token}`;
  if (cookie !== undefined) h.cookie = cookie;
  if (body !== undefined) h['content-type'] = 'application/json';
  const res = await worker.fetch(new Request(`https://jobs.test${path}`, {
    method, headers: h, body: body !== undefined ? JSON.stringify(body) : undefined,
  }), E.env);
  const text = await res.text();
  let json = null;
  try { json = JSON.parse(text); } catch { /* not json */ }
  return { status: res.status, body: json, text };
}

async function issue(E, project, role = 'system') {
  const token = `tok-fixture-${role}-${project}`;
  const body = role === 'operator'
    ? { project: '*', tokenHash: sha(token), role }
    : { project, keyPrefix: 'IC', tokenHash: sha(token), role };
  const r = await call(E, 'POST', '/api/hosted-board-admin/setup', { token: SECRET, body });
  assert.equal(r.status, 200, r.text);
  return { token };
}

// A joined member with a live session. -> the credential for call().
function seat(E, project, role) {
  const memberId = `m-${project}-${role}`;
  const value = sha(`fixture-cookie-${memberId}`);
  E.db.prepare(`INSERT INTO hosted_board_members (id, project, kind, email, display_name, role, invited_by, invited_at,
    accepted_at, updated_at) VALUES (?,?,'person',?,?,?,'owner',?,?,?)`)
    .run(memberId, project, `${memberId}@example.test`, `Pat ${role}`, role, at(-2), at(-1), at(-1));
  E.db.prepare(`INSERT INTO hosted_board_sessions (token_hash, id, project, member_id, created_at, expires_at)
    VALUES (?,?,?,?,?,?)`).run(sha(value), `s-${memberId}`, project, memberId, at(-1), at(30));
  return { cookie: `hbm=${value}` };
}

const P = (p) => `/api/hosted-board/${p}`;
const LIST = (p) => `${P(p)}/boards/product-board/tickets`;
const TABLES = ['hosted_board_tickets', 'hosted_board_comments', 'hosted_board_events', 'hosted_board_idem',
  'hosted_board_members', 'hosted_board_invites', 'hosted_board_sessions', 'hosted_board_boards', 'hosted_board_tokens'];
// Every hosted-board table of the schema, so a new one is covered too.
function rowCounts(db) {
  const names = db.prepare("SELECT name FROM sqlite_master WHERE type='table' AND name LIKE 'hosted_board%' ORDER BY name").all().map((r) => r.name);
  for (const t of TABLES) assert.ok(names.includes(t), `the schema has ${t}`);
  return Object.fromEntries(names.map((n) => [n, db.prepare(`SELECT COUNT(*) AS n FROM ${n}`).get().n]));
}

async function ticket(E, p, cred, title) {
  const r = await call(E, 'POST', LIST(p), { ...cred, body: { title } });
  assert.equal(r.status, 201, r.text);
  return r.body;
}

async function comment(E, p, cred, id, body, isInternal) {
  const r = await call(E, 'POST', `${P(p)}/tickets/${id}/comments`, { ...cred, body: { body, isInternal } });
  assert.equal(r.status, 201, r.text);
  return r.body.id;
}

// A board with one mixed ticket (1 internal, 1 public comment) and one ticket
// whose only comments are internal, all written by the lane token.
async function board(E, p) {
  const system = await issue(E, p);
  const mixed = await ticket(E, p, system, 'Mixed');
  const hidden = await ticket(E, p, system, 'Hidden');
  const internalId = await comment(E, p, system, mixed.id, HIDDEN_TEXT, true);
  const publicId = await comment(E, p, system, mixed.id, 'for the client', false);
  await comment(E, p, system, hidden.id, HIDDEN_TEXT, true);
  await comment(E, p, system, hidden.id, HIDDEN_TEXT, true);
  return { system, mixed, hidden, internalId, publicId };
}

const seats = (E, p) => ({ owner: seat(E, p, 'owner'), member: seat(E, p, 'member'), viewer: seat(E, p, 'viewer') });
const countsOf = (list) => Object.fromEntries(list.map((x) => [x.id, x.commentCount]));

test('A1 an owner and a member post isInternal true: 400 isInternal, and no row in any table', async (t) => {
  const E = await fresh(t); if (!E) return;
  const p = 'ic1';
  const b = await board(E, p);
  const s = seats(E, p);
  for (const role of ['owner', 'member']) {
    const before = rowCounts(E.db);
    const r = await call(E, 'POST', `${P(p)}/tickets/${b.mixed.id}/comments`, {
      ...s[role], headers: { 'idempotency-key': `k-${role}` }, body: { body: 'psst', isInternal: true },
    });
    assert.equal(r.status, 400, `${role}: ${r.text}`);
    assert.equal(r.body.error, 'isInternal', role);
    assert.deepEqual(rowCounts(E.db), before, `${role}: no row is written`);
    assert.equal(E.db.prepare('SELECT comment_count AS n FROM hosted_board_tickets WHERE id=?').get(b.mixed.id).n, 2, role);
  }
});

test('A2 a member posts isInternal false, or none: 201, and the stored value is 0', async (t) => {
  const E = await fresh(t); if (!E) return;
  const p = 'ic2';
  const system = await issue(E, p);
  const tk = await ticket(E, p, system, 'Open');
  const member = seat(E, p, 'member');
  for (const flag of [false, undefined]) {
    const id = await comment(E, p, member, tk.id, 'hello', flag);
    assert.equal(E.db.prepare('SELECT is_internal AS i FROM hosted_board_comments WHERE id=?').get(id).i, 0, String(flag));
  }
});

test('A3 owner, member and viewer read a ticket by id and by key: only the public comment', async (t) => {
  const E = await fresh(t); if (!E) return;
  const p = 'ic3';
  const b = await board(E, p);
  for (const [role, cred] of Object.entries(seats(E, p))) {
    for (const ref of [b.mixed.id, b.mixed.key]) {
      const r = await call(E, 'GET', `${P(p)}/tickets/${ref}`, cred);
      assert.equal(r.status, 200, r.text);
      assert.deepEqual(r.body.comments.map((c) => c.id), [b.publicId], `${role} ${ref}`);
      assert.ok(!r.text.includes(HIDDEN_TEXT), `${role} ${ref}: the internal text is not in the answer`);
      assert.ok(!r.text.includes(b.internalId), `${role} ${ref}: nor its id`);
    }
  }
});

test('A4 commentCount agrees in the ticket and list answers for members, also through a cursor', async (t) => {
  const E = await fresh(t); if (!E) return;
  const p = 'ic4';
  const b = await board(E, p);
  const s = seats(E, p);
  const want = { [b.mixed.id]: 1, [b.hidden.id]: 0 };
  for (const [role, cred] of Object.entries(s)) {
    for (const [id, n] of Object.entries(want)) {
      const r = await call(E, 'GET', `${P(p)}/tickets/${id}`, cred);
      assert.equal(r.body.commentCount, n, `${role} ticket`);
      assert.equal(r.body.comments.length, n, `${role} the thread and the count agree`);
    }
    const l = await call(E, 'GET', LIST(p), cred);
    assert.deepEqual(countsOf(l.body.tickets), want, `${role} list`);
  }
  // One ticket per page: the second page is read through the cursor.
  E.db.prepare("UPDATE settings SET value='1' WHERE key='hosted_board.list_page_max'").run();
  const one = await call(E, 'GET', LIST(p), s.viewer);
  assert.equal(one.body.tickets.length, 1);
  assert.ok(one.body.nextCursor, 'a second page waits');
  const two = await call(E, 'GET', `${LIST(p)}?cursor=${one.body.nextCursor}`, s.viewer);
  assert.deepEqual(countsOf([...one.body.tickets, ...two.body.tickets]), want, 'paged');
  // A comment that lands between the ticket read and the count read leaves the
  // counter behind the comments: the answer is 0, never negative.
  E.db.prepare('UPDATE hosted_board_tickets SET comment_count=1 WHERE id=?').run(b.hidden.id);
  E.db.prepare("UPDATE settings SET value='500' WHERE key='hosted_board.list_page_max'").run();
  assert.equal((await call(E, 'GET', `${P(p)}/tickets/${b.hidden.id}`, s.viewer)).body.commentCount, 0);
  assert.equal(countsOf((await call(E, 'GET', LIST(p), s.viewer)).body.tickets)[b.hidden.id], 0);
});

test('A5 the move, assign and turn answers of a member carry the same count', async (t) => {
  const E = await fresh(t); if (!E) return;
  const p = 'ic5';
  const b = await board(E, p);
  const s = seats(E, p);
  const steps = [
    ['owner', 'move', { toStatus: 'in_progress' }],
    ['owner', 'move', { toStatus: 'in_progress' }], // the same status: no write
    ['owner', 'assign', { kind: 'person', id: 'u-1' }],
    ['owner', 'turn', { to: 'client' }],
    ['member', 'turn', { to: 'team' }],
  ];
  for (const [role, verb, body] of steps) {
    const r = await call(E, 'POST', `${P(p)}/tickets/${b.mixed.id}/${verb}`, { ...s[role], body });
    assert.equal(r.status, 200, r.text);
    assert.equal(r.body.commentCount, 1, `${role} ${verb} ${JSON.stringify(body)}`);
  }
  assert.equal(E.db.prepare('SELECT comment_count AS n FROM hosted_board_tickets WHERE id=?').get(b.mixed.id).n, 2, 'the stored counter keeps every comment');
  const lane = await call(E, 'POST', `${P(p)}/tickets/${b.mixed.id}/turn`, { ...b.system, body: { to: 'client' } });
  assert.equal(lane.body.commentCount, 2, 'the lane token gets the full count');
});

test('A6 the lane and operator tokens still write, read and count internal comments', async (t) => {
  const E = await fresh(t); if (!E) return;
  const p = 'ic6';
  const system = await issue(E, p);
  const operator = await issue(E, p, 'operator');
  for (const [name, cred] of Object.entries({ system, operator })) {
    const tk = await ticket(E, p, system, `For ${name}`);
    const inId = await comment(E, p, cred, tk.id, HIDDEN_TEXT, true);
    const outId = await comment(E, p, cred, tk.id, 'public', false);
    assert.equal(E.db.prepare('SELECT is_internal AS i FROM hosted_board_comments WHERE id=?').get(inId).i, 1, name);
    const r = await call(E, 'GET', `${P(p)}/tickets/${tk.id}`, cred);
    const flags = Object.fromEntries(r.body.comments.map((c) => [c.id, c.isInternal]));
    assert.deepEqual([r.body.comments.length, flags[inId], flags[outId]], [2, true, false], name);
    assert.equal(r.body.commentCount, 2, name);
    const l = await call(E, 'GET', LIST(p), cred);
    assert.equal(countsOf(l.body.tickets)[tk.id], 2, `${name} list`);
  }
});

const RESERVED = ['System', 'Harness', 'sYsTeM', '  harness  ', 'System Harness', 'system   harness'];
const NEAR = ['Systems', 'Harness Smith', 'Pat System', 'Sys tem', undefined];

test('A7 an invite refuses a reserved display name with no row and no mail; near misses pass', async (t) => {
  const E = await fresh(t); if (!E) return;
  const p = 'ic7';
  await issue(E, p);
  const creds = { owner: seat(E, p, 'owner'), operator: await issue(E, p, 'operator') };
  E.db.prepare("UPDATE settings SET value='board@example.test' WHERE key='hosted_board.mail_from'").run();
  const invite = (cred, email, displayName) => call(E, 'POST', `${P(p)}/members/invite`, { ...cred, body: { email, displayName, role: 'member' } });
  for (const [who, cred] of Object.entries(creds)) {
    for (const [i, name] of RESERVED.entries()) {
      const before = rowCounts(E.db);
      const r = await invite(cred, `r${i}-${who}@example.test`, name);
      assert.equal(r.status, 400, `${who} ${JSON.stringify(name)}: ${r.text}`);
      assert.equal(r.body.error, 'displayName');
      assert.deepEqual(rowCounts(E.db), before, `${who} ${JSON.stringify(name)}: no row is written`);
      assert.equal(E.env.MAIL_SEAM_OUTBOX.length, 0, 'no mail is sent');
    }
  }
  // A re-invite of a revoked member is the same door.
  const gone = seat(E, p, 'viewer');
  assert.ok(gone);
  E.db.prepare('UPDATE hosted_board_members SET revoked_at=? WHERE id=?').run(at(0), `m-${p}-viewer`);
  const rowOf = () => ({ ...E.db.prepare('SELECT * FROM hosted_board_members WHERE id=?').get(`m-${p}-viewer`) });
  const was = rowOf();
  const again = await invite(creds.owner, `m-${p}-viewer@example.test`, 'System');
  assert.equal(again.status, 400, again.text);
  assert.deepEqual(rowOf(), was, 'the revoked row is as it was');
  assert.equal(E.env.MAIL_SEAM_OUTBOX.length, 0);
  for (const [who, cred] of Object.entries(creds)) {
    for (const [i, name] of NEAR.entries()) {
      const email = `n${i}-${who}@example.test`;
      const r = await invite(cred, email, name);
      assert.equal(r.status, 201, `${who} ${JSON.stringify(name)}: ${r.text}`);
      assert.equal(E.db.prepare('SELECT display_name AS d FROM hosted_board_members WHERE project=? AND email=?').get(p, email).d, name ?? email);
    }
  }
  assert.equal(E.env.MAIL_SEAM_OUTBOX.length, NEAR.length * 2, 'the outbox is live: each accepted invite sends one mail');
});

test('A8 the hidden count uses its index at volume, and a list page costs one statement more, not one per ticket', async (t) => {
  assert.equal(typeof HB.HIDDEN_COUNT_SQL, 'string', 'HIDDEN_COUNT_SQL is exported');
  const E = await fresh(t); if (!E) return;
  E.db.exec('BEGIN');
  const cm = E.db.prepare(`INSERT INTO hosted_board_comments (id, project, ticket_id, author_kind, author_id, author_name, body, is_internal, created_at)
    VALUES (?,?,?,'system','system','System Harness','b',?,?)`);
  for (let i = 0; i < 20000; i++) cm.run(`v${i}`, `v${i % 50}`, `vt${i % 5000}`, i % 3 === 0 ? 1 : 0, at(-i / 1000));
  E.db.exec('COMMIT');
  E.db.exec('ANALYZE');
  const lines = plan(E.db, HB.HIDDEN_COUNT_SQL, 'v7', JSON.stringify(['vt7', 'vt57']));
  assert.ok(lines.some((l) => l.includes('idx_hosted_board_comments_ticket')), lines.join(' | '));
  assert.deepEqual(fullScans(lines, TABLES), []);

  const p = 'ic8';
  const system = await issue(E, p);
  const viewer = seat(E, p, 'viewer');
  const cost = async (cred, n) => {
    E.prepared = 0;
    const r = await call(E, 'GET', LIST(p), cred);
    assert.equal(r.body.tickets.length, n, r.text);
    return E.prepared;
  };
  await ticket(E, p, system, 'T0');
  const [memberOne, laneOne] = [await cost(viewer, 1), await cost(system, 1)];
  for (let i = 1; i < 50; i++) await ticket(E, p, system, `T${i}`);
  assert.equal(await cost(viewer, 50), memberOne, 'the same statements for 1 ticket and for 50');
  assert.equal(await cost(system, 50), laneOne);
  assert.equal(memberOne, laneOne + 1, 'a member pays one statement; a token pays none');
});
