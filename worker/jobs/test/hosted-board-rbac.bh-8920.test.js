// BH-8920 (BH-7913.3): the role check on every hosted-board route, driven
// through the REAL worker.fetch on node:sqlite with the composed jobs schema
// (d1-tx.bh-8918.js: batch() is one transaction, as D1's is). Every test seeds
// its own project id.
//
// Member sessions are seeded as rows here (hosted_board_members +
// hosted_board_sessions, the cookie value's sha256 as token_hash). The HTTP
// rows of R1 are the 8 contract routes of hosted-board.js and the 5 member
// routes of hosted-board-members.js (me, members, invite, role, revoke; plan
// step T4). roleAllows() is checked against every action of ROLE_RULES.
//
//   R1 one table: route x {owner, member, viewer, system, operator}, the
//      expected class 2xx or 403; a 403 names role and need and writes nothing
//   R2 a revoked member with a live cookie: 401
//   R3 an expired session: 401; a revoked session: 401
//   R4 a bearer that fails plus a valid cookie: 401 (no fallback)
//   R5 a DB role "Owner" (case differs): refused on every action
//   R6 HARNESS_SECRET as the bearer plus a valid cookie: 401
//   R7 the cookie value as a bearer: 401; a dash cookie alone: 401
//   R8 a session of project A on project B: 401 (0 rows of B)
//   R9 a member comment stores author_kind 'person' and the member id
import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash, randomBytes } from 'node:crypto';
import worker from '../src/index.js';
import { ROLE_RULES, roleAllows } from '../src/lib/hosted-board.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { d1tx } from './lib/d1-tx.bh-8918.js';

const SECRET = 'fixture-harness-secret-rbac';
const NOW = Date.now();  // determinism: ok the single anchor; every seeded time is an offset from it
const at = (days) => new Date(NOW + days * 86400e3).toISOString().replace(/\.\d{3}Z$/, 'Z');
const sha = (s) => createHash('sha256').update(s).digest('hex');

async function fresh(t) {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  return { db: o.db, env: { DB: d1tx(o.db), HARNESS_SECRET: SECRET, MAIL_SEAM_MODE: 'fake', MAIL_SEAM_OUTBOX: [] } };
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

async function issue(E, project, keyPrefix, role = 'system') {
  const token = `tok-rbac-${role}-${project}`;
  const body = role === 'operator'
    ? { project: '*', tokenHash: sha(token), role }
    : { project, keyPrefix, tokenHash: sha(token), role };
  const r = await call(E, 'POST', '/api/hosted-board-admin/setup', { token: SECRET, body });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  return token;
}

// A member row and a live session row. -> the `hbm` cookie header value.
function seat(E, project, role, { memberRevoked = false, expiresDays = 30, sessionRevoked = false, sessionProject } = {}) {
  const memberId = `m-${randomBytes(6).toString('hex')}`;
  const value = randomBytes(32).toString('hex');
  E.db.prepare(`INSERT INTO hosted_board_members (id, project, kind, email, display_name, role, invited_by, invited_at,
    accepted_at, revoked_at, updated_at) VALUES (?,?,'person',?,?,?,'owner',?,?,?,?)`)
    .run(memberId, project, `${memberId}@example.test`, `Pat ${role}`, role, at(-2), at(-1), memberRevoked ? at(0) : null, at(-1));
  E.db.prepare(`INSERT INTO hosted_board_sessions (token_hash, id, project, member_id, created_at, expires_at, revoked_at)
    VALUES (?,?,?,?,?,?,?)`)
    .run(sha(value), `s-${memberId}`, sessionProject || project, memberId, at(-1), at(expiresDays), sessionRevoked ? at(0) : null);
  return { cookie: `hbm=${value}`, value, memberId };
}

const P = (p) => `/api/hosted-board/${p}`;
const WRITES = ['hosted_board_tickets', 'hosted_board_comments', 'hosted_board_events', 'hosted_board_idem',
  'hosted_board_members', 'hosted_board_invites', 'hosted_board_sessions'];
const rowCounts = (db) => WRITES.map((tb) => db.prepare(`SELECT COUNT(*) AS n FROM ${tb}`).get().n);

// The routes of the contract, each with a body an allowed caller succeeds with.
// `body` may be a function of the cell (role) so each allowed invite is new.
const ROUTES = (ticket, target) => [
  { name: 'GET boards', action: 'read', method: 'GET', path: '/boards' },
  { name: 'GET tickets list', action: 'read', method: 'GET', path: '/boards/product-board/tickets' },
  { name: 'POST create', action: 'create', method: 'POST', path: '/boards/product-board/tickets', body: { title: 'From RBAC' } },
  { name: 'GET ticket', action: 'read', method: 'GET', path: `/tickets/${ticket}` },
  { name: 'POST comment', action: 'comment', method: 'POST', path: `/tickets/${ticket}/comments`, body: { body: 'hello' } },
  { name: 'POST move', action: 'move', method: 'POST', path: `/tickets/${ticket}/move`, body: { toStatus: 'in_progress' } },
  { name: 'POST turn', action: 'turn', method: 'POST', path: `/tickets/${ticket}/turn`, body: { to: 'client' } },
  { name: 'POST assign', action: 'assign', method: 'POST', path: `/tickets/${ticket}/assign`, body: { kind: 'person', id: 'u-1' } },
  { name: 'GET me', action: 'read', method: 'GET', path: '/me' },
  { name: 'GET members', action: 'members.read', method: 'GET', path: '/members' },
  { name: 'POST invite', action: 'members.manage', method: 'POST', path: '/members/invite', body: (role) => ({ email: `inv-${role}@example.test`, role: 'viewer' }) },
  { name: 'POST role', action: 'members.manage', method: 'POST', path: `/members/${target}/role`, body: { role: 'viewer' } },
  { name: 'POST revoke', action: 'members.manage', method: 'POST', path: `/members/${target}/revoke`, body: {} },
];

// The ticket's role table (plan "The role check"). 1 = allowed, 0 = 403.
//                    owner member viewer system operator
const MATRIX = {
  'GET boards':       [1, 1, 1, 1, 1],
  'GET tickets list': [1, 1, 1, 1, 1],
  'POST create':      [1, 1, 0, 1, 1],
  'GET ticket':       [1, 1, 1, 1, 1],
  'POST comment':     [1, 1, 0, 1, 1],
  'POST move':        [1, 0, 0, 1, 1],
  'POST turn':        [1, 1, 0, 1, 1],
  'POST assign':      [1, 0, 0, 1, 1],
  'GET me':           [1, 1, 1, 1, 1],
  'GET members':      [1, 1, 1, 0, 1],
  'POST invite':      [1, 0, 0, 0, 1],
  'POST role':        [1, 0, 0, 0, 1],
  'POST revoke':      [1, 0, 0, 0, 1],
};
const COLS = ['owner', 'member', 'viewer', 'system', 'operator'];

test('R1 every route x every role: 2xx or 403 as the role table says; a 403 names role and need and writes nothing', async (t) => {
  const E = await fresh(t); if (!E) return;
  const p = 'rb1';
  const system = await issue(E, p, 'RB');
  const operator = await issue(E, p, 'RB', 'operator');
  const made = await call(E, 'POST', `${P(p)}/boards/product-board/tickets`, { token: system, body: { title: 'Seed' } });
  assert.equal(made.status, 201);
  const ticket = made.body.id;
  const creds = {
    owner: { cookie: seat(E, p, 'owner').cookie },
    member: { cookie: seat(E, p, 'member').cookie },
    viewer: { cookie: seat(E, p, 'viewer').cookie },
    system: { token: system },
    operator: { token: operator },
  };
  // The member the role and revoke rows act on (revoke is the last row).
  const target = seat(E, p, 'member').memberId;
  const routes = ROUTES(ticket, target);
  assert.equal(routes.length, 13, 'every contract route but health, and every member route but accept and sign-out, is a row');
  for (const r of routes) {
    for (let i = 0; i < COLS.length; i++) {
      const role = COLS[i];
      const allowed = MATRIX[r.name][i] === 1;
      const before = rowCounts(E.db);
      const body = typeof r.body === 'function' ? r.body(role) : r.body;
      const res = await call(E, r.method, `${P(p)}${r.path}`, { ...creds[role], body });
      const cell = `${r.name} as ${role}`;
      if (allowed) {
        assert.ok(res.status >= 200 && res.status < 300, `${cell}: expected 2xx, got ${res.status} ${res.text}`);
      } else {
        assert.equal(res.status, 403, `${cell}: expected 403, got ${res.status} ${res.text}`);
        assert.deepEqual(res.body, { error: 'forbidden', role, need: r.action }, cell);
        assert.deepEqual(rowCounts(E.db), before, `${cell}: a 403 writes nothing`);
      }
    }
  }
  // roleAllows() agrees with the table on every action. The operator acts as owner.
  for (const r of routes) {
    for (let i = 0; i < COLS.length; i++) assert.equal(roleAllows({ role: COLS[i] }, r.action), MATRIX[r.name][i] === 1, `${r.name} as ${COLS[i]}`);
  }
  // The member actions, again from the plan's role table (also rows of R1 above).
  const MEMBER_ACTIONS = { 'members.read': [1, 1, 1, 0, 1], 'members.manage': [1, 0, 0, 0, 1] };
  for (const [action, row] of Object.entries(MEMBER_ACTIONS)) {
    for (let i = 0; i < COLS.length; i++) assert.equal(roleAllows({ role: COLS[i] }, action), row[i] === 1, `${action} as ${COLS[i]}`);
  }
  // Every action of ROLE_RULES is a row of the table above.
  assert.deepEqual(Object.keys(ROLE_RULES).sort(),
    ['assign', 'comment', 'create', 'members.manage', 'members.read', 'move', 'read', 'turn']);
});

test('R2 a revoked member with a live cookie: 401', async (t) => {
  const E = await fresh(t); if (!E) return;
  await issue(E, 'rb2', 'RB');
  const s = seat(E, 'rb2', 'owner', { memberRevoked: true });
  const r = await call(E, 'GET', `${P('rb2')}/boards`, { cookie: s.cookie });
  assert.equal(r.status, 401);
  assert.deepEqual(r.body, { error: 'unauthorized' });
});

test('R3 an expired session and a revoked session: 401', async (t) => {
  const E = await fresh(t); if (!E) return;
  await issue(E, 'rb3', 'RB');
  const expired = seat(E, 'rb3', 'owner', { expiresDays: -0.0001 });
  assert.equal((await call(E, 'GET', `${P('rb3')}/boards`, { cookie: expired.cookie })).status, 401);
  const revoked = seat(E, 'rb3', 'owner', { sessionRevoked: true });
  assert.equal((await call(E, 'GET', `${P('rb3')}/boards`, { cookie: revoked.cookie })).status, 401);
  const live = seat(E, 'rb3', 'owner');
  assert.equal((await call(E, 'GET', `${P('rb3')}/boards`, { cookie: live.cookie })).status, 200, 'the control session opens');
});

test('R4 a bearer that fails plus a valid cookie: 401, no fallback to the cookie', async (t) => {
  const E = await fresh(t); if (!E) return;
  await issue(E, 'rb4', 'RB');
  const s = seat(E, 'rb4', 'owner');
  const r = await call(E, 'GET', `${P('rb4')}/boards`, { token: 'not-a-token', cookie: s.cookie });
  assert.equal(r.status, 401);
});

test('R5 a DB role "Owner" (case differs) is refused on every action', async (t) => {
  const E = await fresh(t); if (!E) return;
  const system = await issue(E, 'rb5', 'RB');
  const made = await call(E, 'POST', `${P('rb5')}/boards/product-board/tickets`, { token: system, body: { title: 'Seed' } });
  const s = seat(E, 'rb5', 'Owner');
  for (const r of ROUTES(made.body.id, seat(E, 'rb5', 'member').memberId)) {
    const before = rowCounts(E.db);
    const res = await call(E, r.method, `${P('rb5')}${r.path}`, { cookie: s.cookie, body: typeof r.body === 'function' ? r.body('Owner') : r.body });
    assert.equal(res.status, 403, `${r.name}: ${res.text}`);
    assert.deepEqual(rowCounts(E.db), before);
  }
  for (const action of Object.keys(ROLE_RULES)) assert.equal(roleAllows({ role: 'Owner' }, action), false, action);
  assert.equal(roleAllows({ role: 'owner' }, 'no-such-action'), false, 'an unknown action is refused');
  assert.equal(roleAllows(null, 'read'), false);
});

test('R6 HARNESS_SECRET as the bearer plus a valid cookie: 401', async (t) => {
  const E = await fresh(t); if (!E) return;
  await issue(E, 'rb6', 'RB');
  const s = seat(E, 'rb6', 'owner');
  const r = await call(E, 'GET', `${P('rb6')}/boards`, { token: SECRET, cookie: s.cookie });
  assert.equal(r.status, 401);
});

test('R7 the cookie value as a bearer: 401; a dash cookie alone: 401', async (t) => {
  const E = await fresh(t); if (!E) return;
  await issue(E, 'rb7', 'RB');
  const s = seat(E, 'rb7', 'owner');
  assert.equal((await call(E, 'GET', `${P('rb7')}/boards`, { token: s.value })).status, 401);
  assert.equal((await call(E, 'GET', `${P('rb7')}/boards`, { cookie: `dash=${s.value}` })).status, 401);
  assert.equal((await call(E, 'GET', `${P('rb7')}/boards`, { cookie: `xhbm=${s.value}` })).status, 401);
  assert.equal((await call(E, 'GET', `${P('rb7')}/boards`, { cookie: `other=1; ${s.cookie}` })).status, 200, 'hbm among other cookies opens');
});

test('R8 a session of project A on project B: 401 (wrong tenant, 0 rows of B)', async (t) => {
  const E = await fresh(t); if (!E) return;
  await issue(E, 'rb8a', 'RA');
  await issue(E, 'rb8b', 'RB');
  const a = seat(E, 'rb8a', 'owner');
  assert.equal((await call(E, 'GET', `${P('rb8a')}/boards`, { cookie: a.cookie })).status, 200);
  const r = await call(E, 'GET', `${P('rb8b')}/boards`, { cookie: a.cookie });
  assert.equal(r.status, 401);
  assert.equal(r.body.boards, undefined, 'no rows of B in the answer');
  // A session row that names B but whose member is of A: 401 too.
  const cross = seat(E, 'rb8a', 'owner', { sessionProject: 'rb8b' });
  assert.equal((await call(E, 'GET', `${P('rb8b')}/boards`, { cookie: cross.cookie })).status, 401);
});

test('R9 a member comment stores author_kind person and the member id', async (t) => {
  const E = await fresh(t); if (!E) return;
  const system = await issue(E, 'rb9', 'RB');
  const made = await call(E, 'POST', `${P('rb9')}/boards/product-board/tickets`, { token: system, body: { title: 'Seed' } });
  const s = seat(E, 'rb9', 'member');
  const r = await call(E, 'POST', `${P('rb9')}/tickets/${made.body.id}/comments`, { cookie: s.cookie, body: { body: 'from a member' } });
  assert.equal(r.status, 201, r.text);
  const row = E.db.prepare('SELECT author_kind, author_id, author_name FROM hosted_board_comments WHERE id=?').get(r.body.id);
  assert.deepEqual({ ...row }, { author_kind: 'person', author_id: s.memberId, author_name: 'Pat member' });
  const sys = await call(E, 'POST', `${P('rb9')}/tickets/${made.body.id}/comments`, { token: system, body: { body: 'from the lane' } });
  const sysRow = E.db.prepare('SELECT author_kind FROM hosted_board_comments WHERE id=?').get(sys.body.id);
  assert.equal(sysRow.author_kind, 'system', 'the token path stores the role as before');
});
