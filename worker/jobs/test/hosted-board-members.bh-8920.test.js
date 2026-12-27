// BH-8920 (BH-7913.3): members and roles for the hosted product board.
// node:test. The mail seam is src/lib/mail-seam.js; the retention rules are
// src/routes/retention.d/bh-8920-hosted-board-members.js, driven through the
// REAL worker.fetch (POST /api/retention/run) on node:sqlite with the composed
// jobs schema. Every test seeds its own project id. globalThis.fetch is a
// counter that throws, unless a test installs a vendor stub for itself.
//   M1 the fake records {to, subject, text} in fakeOutbox(env) and answers sent
//   M2 real mode with no key (or no from): not-configured, 0 fetch
//   M3 real mode with a stub vendor: 200 + id sent; 200 no id failed; 401 auth;
//      422 rejected; 429 rate-limited; 500 vendor; 302 vendor; a throw network;
//      a hang past timeoutMs timeout; the key is never in a result
//   M5 a vendor that stalls after its headers: failed timeout
//   M4 the fake throws on an unimplemented method (sendBulk)
//   Z1 retention deletes a session whose expires_at is past the window, keeps a newer one
//   Z2 the same for invites by created_at
//   Z3 retention.dry_run=1 deletes nothing
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { mailSeam, fakeOutbox, RESEND_URL } from '../src/lib/mail-seam.js';

const SECRET = 'bh8920-fixture-secret';
const KEY = 're_fixture_key_bh8920_never_in_a_result';
const NOW = Date.now();  // determinism: ok the single anchor; every seeded time is an offset from it
const ago = (days) => new Date(NOW - days * 86400e3).toISOString().replace(/\.\d{3}Z$/, 'Z');

// The default fetch: every call is counted and refused.
const fetchCalls = [];
const REAL_FETCH = globalThis.fetch;
function refuseFetch(url) {
  fetchCalls.push(String(url));
  throw new Error(`network call in a PR test: ${url}`);
}
globalThis.fetch = refuseFetch;
test.after(() => { globalThis.fetch = REAL_FETCH; });

// withStub(t, handler) — globalThis.fetch is `handler` for this test only.
function withStub(t, handler) {
  const seen = [];
  globalThis.fetch = async (url, init) => { seen.push({ url: String(url), init }); return handler(url, init); };
  t.after(() => { globalThis.fetch = refuseFetch; });
  return seen;
}
const vendor = (status, body) => new Response(body === undefined ? '' : JSON.stringify(body),
  { status, headers: { 'content-type': 'application/json' } });
const MAIL = { to: 'pat@example.test', subject: 'Join the board', text: 'Open the link.', from: 'board@example.test', idempotencyKey: 'hosted-board-invite-inv1' };

test('M1 the fake records the mail in fakeOutbox(env) and answers sent, 0 network', async () => {
  const before = fetchCalls.length;
  const env = { MAIL_SEAM_MODE: 'fake' };
  const other = { MAIL_SEAM_MODE: 'fake' };
  const seam = mailSeam(env);
  const r1 = await seam.send(MAIL);
  const r2 = await mailSeam(env).send({ ...MAIL, to: 'sam@example.test' });
  assert.deepEqual([r1.status, r1.id], ['sent', 'fake-mail-1']);
  assert.deepEqual([r2.status, r2.id], ['sent', 'fake-mail-2']);
  const box = fakeOutbox(env);
  assert.equal(box.length, 2);
  assert.deepEqual({ to: box[0].to, subject: box[0].subject, text: box[0].text }, { to: MAIL.to, subject: MAIL.subject, text: MAIL.text });
  assert.equal(box[1].to, 'sam@example.test');
  assert.deepEqual(fakeOutbox(other), [], 'another env shares no outbox');
  box.push('x');
  assert.equal(fakeOutbox(env).length, 2, 'fakeOutbox answers a copy');
  assert.equal(fetchCalls.length, before);
});

test('M2 real mode with no key or no sender: not-configured, 0 fetch', async () => {
  const before = fetchCalls.length;
  assert.deepEqual(await mailSeam({}).send(MAIL), { status: 'not-configured' });
  assert.deepEqual(await mailSeam({ RESEND_API_KEY: '' }).send(MAIL), { status: 'not-configured' });
  assert.deepEqual(await mailSeam({ RESEND_API_KEY: KEY }).send({ ...MAIL, from: '' }), { status: 'not-configured' });
  assert.deepEqual(await mailSeam({ RESEND_API_KEY: KEY }).send({ ...MAIL, from: '  ' }), { status: 'not-configured' });
  assert.equal(fetchCalls.length, before);
});

test('M3 real mode maps each vendor answer to a fixed result; the key never leaks', async (t) => {
  const env = { RESEND_API_KEY: KEY };
  const cases = [
    [() => vendor(200, { id: 'msg_123' }), { status: 'sent', id: 'msg_123' }],
    [() => vendor(200, {}), { status: 'failed', reason: 'vendor' }],
    [() => vendor(200, { id: `${KEY} bad id` }), { status: 'failed', reason: 'vendor' }],
    [() => vendor(401, { message: `bad key ${KEY}` }), { status: 'failed', reason: 'auth' }],
    [() => vendor(403, { message: 'domain' }), { status: 'failed', reason: 'auth' }],
    [() => vendor(422, { message: 'bad to' }), { status: 'failed', reason: 'rejected' }],
    [() => vendor(429, { message: 'slow down' }), { status: 'failed', reason: 'rate-limited' }],
    [() => vendor(500, { message: 'oops' }), { status: 'failed', reason: 'vendor' }],
    [() => new Response('', { status: 302, headers: { location: 'https://elsewhere.test/' } }), { status: 'failed', reason: 'vendor' }],
    [() => { throw new TypeError(`fetch failed ${KEY}`); }, { status: 'failed', reason: 'network' }],
  ];
  for (const [handler, want] of cases) {
    await t.test(`${want.status} ${want.reason || want.id}`, async (st) => {
      const seen = withStub(st, handler);
      const got = await mailSeam(env).send(MAIL);
      assert.deepEqual(got, want);
      assert.ok(!JSON.stringify(got).includes(KEY), 'the key is not in the result');
      assert.equal(seen.length, 1, 'one vendor call');
      assert.equal(seen[0].url, RESEND_URL);
      assert.equal(seen[0].init.method, 'POST');
      assert.equal(seen[0].init.redirect, 'manual');
      assert.equal(seen[0].init.headers.authorization, `Bearer ${KEY}`);
      assert.equal(seen[0].init.headers['idempotency-key'], 'hosted-board-invite-inv1');
      const posted = JSON.parse(seen[0].init.body);
      assert.deepEqual([posted.from, posted.to, posted.subject, posted.text], [MAIL.from, [MAIL.to], MAIL.subject, MAIL.text]);
    });
  }
  await t.test('failed timeout: a vendor that hangs past timeoutMs', async (st) => {
    withStub(st, (url, init) => new Promise((_, reject) => {
      init.signal.addEventListener('abort', () => reject(Object.assign(new Error('aborted'), { name: 'AbortError' })));
    }));
    assert.deepEqual(await mailSeam(env).send({ ...MAIL, timeoutMs: 20 }), { status: 'failed', reason: 'timeout' });
  });
});

test('M5 a vendor that sends headers and then stalls: failed timeout', async (t) => {
  withStub(t, (url, init) => new Response(new ReadableStream({
    start(c) { init.signal.addEventListener('abort', () => c.error(Object.assign(new Error('aborted'), { name: 'AbortError' }))); },
  }), { status: 200, headers: { 'content-type': 'application/json' } }));
  const got = await mailSeam({ RESEND_API_KEY: KEY }).send({ ...MAIL, timeoutMs: 20 });
  assert.deepEqual([got.status, got.reason], ['failed', 'timeout']);
});

test('M4 the fake throws on an unimplemented method', () => {
  const fake = mailSeam({ MAIL_SEAM_MODE: 'fake' });
  assert.throws(() => fake.sendBulk([MAIL]), /mail-seam fake: sendBulk is not implemented/);
  assert.throws(() => fake.verifyDomain, /mail-seam fake: verifyDomain is not implemented/);
  assert.equal(typeof fake.send, 'function');
});

// ── retention (T1) ──────────────────────────────────────────────────────────
async function retentionRun(DB) {
  const res = await worker.fetch(new Request('https://jobs.test/api/retention/run', {
    method: 'POST', headers: { authorization: `Bearer ${SECRET}`, 'content-type': 'application/json' }, body: '{}',
  }), { DB, HARNESS_SECRET: SECRET });
  assert.equal(res.status, 200);
  return res.json();
}
const live = (db) => db.prepare("UPDATE settings SET value='0' WHERE key='retention.dry_run'").run();
function seedSession(db, project, hash, expiresDaysAgo) {
  db.prepare(`INSERT INTO hosted_board_sessions (token_hash, id, project, member_id, created_at, expires_at)
    VALUES (?,?,?,?,?,?)`).run(hash, `s-${hash}`, project, 'm1', ago(expiresDaysAgo + 30), ago(expiresDaysAgo));
}
function seedInvite(db, project, id, createdDaysAgo) {
  db.prepare(`INSERT INTO hosted_board_invites (id, project, member_id, role, created_at, expires_at)
    VALUES (?,?,?,?,?,?)`).run(id, project, 'm1', 'viewer', ago(createdDaysAgo), ago(createdDaysAgo - 7));
}
const ids = (db, sql, project) => db.prepare(sql).all(project).map((r) => r.k);

test('Z1 retention deletes a session expired past the window and keeps a newer one', async (t) => {
  const o = await openDb(); if (!o) { t.skip('node:sqlite unavailable'); return; }
  const { DB, db } = o;
  const p = 'z1-hbm';
  seedSession(db, p, 'old', 31);
  seedSession(db, p, 'new', 29);
  seedSession(db, p, 'live', -10);
  live(db);
  const out = await retentionRun(DB);
  const rule = out.rules.find((r) => r.rule === 'hosted_board_sessions.age');
  assert.equal(rule.error, null);
  assert.equal(rule.removed, 1);
  assert.deepEqual(ids(db, 'SELECT token_hash k FROM hosted_board_sessions WHERE project=? ORDER BY k', p), ['live', 'new']);
});

test('Z2 retention deletes an invite created past the window and keeps a newer one', async (t) => {
  const o = await openDb(); if (!o) { t.skip('node:sqlite unavailable'); return; }
  const { DB, db } = o;
  const p = 'z2-hbm';
  seedInvite(db, p, 'inv-old', 31);
  seedInvite(db, p, 'inv-new', 29);
  live(db);
  const out = await retentionRun(DB);
  const rule = out.rules.find((r) => r.rule === 'hosted_board_invites.age');
  assert.equal(rule.error, null);
  assert.equal(rule.removed, 1);
  assert.deepEqual(ids(db, 'SELECT id k FROM hosted_board_invites WHERE project=? ORDER BY k', p), ['inv-new']);
});

test('Z3 retention.dry_run=1 counts and deletes nothing', async (t) => {
  const o = await openDb(); if (!o) { t.skip('node:sqlite unavailable'); return; }
  const { DB, db } = o;
  const p = 'z3-hbm';
  seedSession(db, p, 'old', 40);
  seedInvite(db, p, 'inv-old', 40);
  db.prepare("UPDATE settings SET value='1' WHERE key='retention.dry_run'").run();
  const out = await retentionRun(DB);
  assert.equal(out.dry_run, true);
  assert.equal(out.rules.find((r) => r.rule === 'hosted_board_sessions.age').counted, 1);
  assert.equal(out.rules.find((r) => r.rule === 'hosted_board_invites.age').counted, 1);
  assert.equal(db.prepare('SELECT COUNT(*) n FROM hosted_board_sessions WHERE project=?').get(p).n, 1);
  assert.equal(db.prepare('SELECT COUNT(*) n FROM hosted_board_invites WHERE project=?').get(p).n, 1);
});

// ── member routes and the session cookie (T4) ───────────────────────────────
// The REAL worker.fetch on node:sqlite with d1tx (a batch is one transaction,
// as D1's is). MAIL_SEAM_MODE=fake with MAIL_SEAM_OUTBOX, so the outbox
// survives the worker's per-request env copy. Every test seeds its own project.
//   I1 owner invite: 201, one member row, one invite row, one fake mail with the link
//   I2 mail not-configured (real mode, no key): 201 + inviteUrl; mail_status not-configured
//   I3 accept with the token from the fake mail: 200, the hbm cookie, one session, accepted_at
//   I5 a second accept: 410 used, no second session, no cookie
//   I6 an invite past its expiry by 1 s: 410 expired; 1 min before: 200
//   I7 a changed signature: 400. I8 a token of project A posted to B: 400
//   I9 a re-invite with another role supersedes: the old token answers 410 superseded
//   I10 two accepts in one race: one 200, one 410, one session row
//   I11 the same email in upper case with spaces while pending: 409 invite_pending, 0 new mail
//   I12 an active member: 409 already_member. I13 a revoked member: 201, the new role, revoked_at null
//   I14 role system: 400 role. I15 a bad email: 400 email
//   I16 the vendor fails: 201, mail failed, inviteUrl, rows kept
//   I17 one browser joins boards A and B: me answers 200 on both; sign-out of A keeps B
//   I18 two concurrent re-invites of one member: one 201, one 409, one new mail
//   I19 an accept between the re-invite's read and its write: 409 already_member, the member stays active
//   L1 GET /members lists rows with status. L2 over members_page_max: truncated
//   G1 change role: the member's next request sees the new role
//   V1 revoke: the member's session answers 401, its pending invite 410 on accept
//   S1 the accept cookie opens GET /me. S2 an expired session: 401. S3 sign-out:
//      Max-Age=0 and the session answers 401 after. S4 a session of A on B: 401.
//   S5 a dash cookie alone: 401
//   B1 the invite -> accept -> comment flow makes 0 fetch calls
import { createHash, randomBytes } from 'node:crypto';
import { d1tx } from './lib/d1-tx.bh-8918.js';
import { signInvite } from '../src/routes/hosted-board-members.js';

const sha = (s) => createHash('sha256').update(s).digest('hex');
const iso = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, 'Z');

async function freshBoard(t, project, extra = {}) {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  const env = { DB: d1tx(o.db), HARNESS_SECRET: SECRET, MAIL_SEAM_MODE: 'fake', MAIL_SEAM_OUTBOX: [], ...extra };
  const E = { db: o.db, env, project };
  const sys = `tok-members-${project}`;
  const r = await hb(E, 'POST', '/api/hosted-board-admin/setup', { token: SECRET, body: { project, keyPrefix: 'MB', tokenHash: sha(sys), role: 'system' } });
  assert.equal(r.status, 200, r.text);
  E.system = sys;
  E.owner = seatMember(E, project, 'owner');
  return E;
}

async function hb(E, method, path, { token, cookie, body, headers = {} } = {}) {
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
  return { status: res.status, body: json, text, setCookie: res.headers.get('set-cookie') };
}
const M = (E, tail) => `/api/hosted-board/${E.project}${tail}`;

// A member row and a live session row, seeded. -> { cookie, memberId }
function seatMember(E, project, role, { expiresMs = 30 * 86400e3 } = {}) {
  const memberId = `m-${randomBytes(6).toString('hex')}`;
  const value = randomBytes(32).toString('hex');
  E.db.prepare(`INSERT INTO hosted_board_members (id, project, kind, email, display_name, role, invited_by, invited_at,
    accepted_at, updated_at) VALUES (?,?,'person',?,?,?,'operator',?,?,?)`)
    .run(memberId, project, `${memberId}@example.test`, `Seat ${role}`, role, ago(3), ago(2), ago(2));
  E.db.prepare(`INSERT INTO hosted_board_sessions (token_hash, id, project, member_id, created_at, expires_at)
    VALUES (?,?,?,?,?,?)`).run(sha(value), `s-${memberId}`, project, memberId, ago(1), iso(NOW + expiresMs));
  return { cookie: `hbm=${value}`, memberId };
}

const invite = (E, body, cred) => hb(E, 'POST', M(E, '/members/invite'), { ...(cred || { cookie: E.owner.cookie }), body });
const tokenOf = (mail) => /#invite=([^\s]+)/.exec(mail.text)[1];
const accept = (E, token, project = E.project) => hb(E, 'POST', `/api/hosted-board/${project}/invites/accept`, { body: { token } });
const count = (E, table, where = '1=1', ...args) => E.db.prepare(`SELECT COUNT(*) AS n FROM ${table} WHERE project=? AND ${where}`).get(E.project, ...args).n;
const cookieOf = (r) => /^hbm=([0-9a-f]{64});/.exec(r.setCookie || '')?.[1];

test('I1 owner invite: 201, one member row, one invite row, one fake mail with the accept link', async (t) => {
  const E = await freshBoard(t, 'i1-hbm'); if (!E) return;
  const r = await invite(E, { email: 'pat@example.test', role: 'viewer', displayName: 'Pat' });
  assert.equal(r.status, 201, r.text);
  assert.equal(r.body.mail, 'sent');
  assert.equal(r.body.inviteUrl, undefined, 'a sent mail never answers the link');
  assert.ok(r.body.memberId && r.body.inviteId && r.body.expiresAt);
  assert.equal(count(E, 'hosted_board_members', 'email=?', 'pat@example.test'), 1);
  assert.equal(count(E, 'hosted_board_invites'), 1);
  const row = E.db.prepare('SELECT mail_status, mail_id, role FROM hosted_board_invites WHERE id=?').get(r.body.inviteId);
  assert.deepEqual({ ...row }, { mail_status: 'sent', mail_id: 'fake-mail-1', role: 'viewer' });
  const box = fakeOutbox(E.env);
  assert.equal(box.length, 1);
  assert.equal(box[0].to, 'pat@example.test');
  assert.equal(box[0].idempotencyKey, `hosted-board-invite-${r.body.inviteId}`);
  assert.match(box[0].text, new RegExp(`https://console\\.example\\.pages\\.dev/board/${E.project}/accept#invite=v1\\.`));
  assert.equal(count(E, 'hosted_board_events', "kind='member_invited'"), 1);
});

test('I2 mail not configured (real mode, no key): 201 with inviteUrl, mail_status not-configured', async (t) => {
  const E = await freshBoard(t, 'i2-hbm', { MAIL_SEAM_MODE: undefined }); if (!E) return;
  const before = fetchCalls.length;
  const r = await invite(E, { email: 'pat@example.test', role: 'member' });
  assert.equal(r.status, 201, r.text);
  assert.equal(r.body.mail, 'not-configured');
  assert.match(r.body.inviteUrl, new RegExp(`/board/${E.project}/accept#invite=v1\\.`));
  assert.equal(E.db.prepare('SELECT mail_status FROM hosted_board_invites WHERE id=?').get(r.body.inviteId).mail_status, 'not-configured');
  assert.equal(fetchCalls.length, before, '0 network calls');
});

test('I3 accept with the mailed token: 200, the hbm cookie, one session, accepted_at set; S1 the cookie opens GET /me', async (t) => {
  const E = await freshBoard(t, 'i3-hbm'); if (!E) return;
  const inv = await invite(E, { email: 'pat@example.test', role: 'viewer', displayName: 'Pat' });
  const r = await accept(E, tokenOf(fakeOutbox(E.env)[0]));
  assert.equal(r.status, 200, r.text);
  assert.deepEqual(r.body, { project: E.project, role: 'viewer', memberId: inv.body.memberId });
  assert.match(r.setCookie, /^hbm=[0-9a-f]{64}; /);
  for (const attr of [`Path=/api/hosted-board/${E.project}`, 'HttpOnly', 'Secure', 'SameSite=Lax', `Max-Age=${30 * 86400}`]) {
    assert.ok(r.setCookie.split('; ').includes(attr), `${attr} in ${r.setCookie}`);
  }
  assert.equal(count(E, 'hosted_board_sessions', 'member_id=?', inv.body.memberId), 1);
  const s = E.db.prepare('SELECT token_hash FROM hosted_board_sessions WHERE member_id=?').get(inv.body.memberId);
  assert.equal(s.token_hash, sha(cookieOf(r)), 'only the sha256 of the cookie is stored');
  assert.ok(E.db.prepare('SELECT accepted_at FROM hosted_board_members WHERE id=?').get(inv.body.memberId).accepted_at);
  assert.equal(count(E, 'hosted_board_events', "kind='member_joined'"), 1);
  const me = await hb(E, 'GET', M(E, '/me'), { cookie: `hbm=${cookieOf(r)}` });
  assert.equal(me.status, 200, me.text);
  assert.deepEqual(me.body, { role: 'viewer', member: { id: inv.body.memberId, kind: 'person', displayName: 'Pat', email: 'pat@example.test' } });
  const sys = await hb(E, 'GET', M(E, '/me'), { token: E.system });
  assert.deepEqual(sys.body, { role: 'system', member: null });
});

test('I5 a second accept with the same token: 410 used, no second session, no cookie', async (t) => {
  const E = await freshBoard(t, 'i5-hbm'); if (!E) return;
  await invite(E, { email: 'pat@example.test', role: 'viewer' });
  const token = tokenOf(fakeOutbox(E.env)[0]);
  assert.equal((await accept(E, token)).status, 200);
  const r = await accept(E, token);
  assert.equal(r.status, 410, r.text);
  assert.deepEqual(r.body, { error: 'used' });
  assert.equal(r.setCookie, null);
  assert.equal(count(E, 'hosted_board_sessions'), 2, 'the owner seat and one accept');
});

// A pending invite row whose expiry is `expiresMs` from now; -> its token.
async function seededInvite(E, expiresMs, role = 'viewer') {
  const memberId = `m-${randomBytes(6).toString('hex')}`;
  const inviteId = `inv-${randomBytes(6).toString('hex')}`;
  const exp = Math.floor((NOW + expiresMs) / 1000);
  E.db.prepare(`INSERT INTO hosted_board_members (id, project, kind, email, display_name, role, invited_by, invited_at, updated_at)
    VALUES (?,?,'person',?,?,?,'owner',?,?)`).run(memberId, E.project, `${memberId}@example.test`, 'Late', role, ago(7), ago(7));
  E.db.prepare(`INSERT INTO hosted_board_invites (id, project, member_id, role, invited_by, created_at, expires_at, mail_status)
    VALUES (?,?,?,?,'owner',?,?,'sent')`).run(inviteId, E.project, memberId, role, ago(7), iso(exp * 1000));
  return { token: await signInvite(E.env, E.project, inviteId, exp), memberId, inviteId };
}

test('I6 an invite 1 s past its 7-day expiry: 410 expired; one with 1 min left: 200', async (t) => {
  const E = await freshBoard(t, 'i6-hbm'); if (!E) return;
  const old = await seededInvite(E, -1000);
  const r = await accept(E, old.token);
  assert.equal(r.status, 410, r.text);
  assert.deepEqual(r.body, { error: 'expired' });
  assert.equal(r.setCookie, null);
  const fresh = await seededInvite(E, 60e3);
  const ok = await accept(E, fresh.token);
  assert.equal(ok.status, 200, ok.text);
});

test('I7 a changed signature: 400; I8 a token of project A posted to B: 400', async (t) => {
  const E = await freshBoard(t, 'i7-hbm'); if (!E) return;
  await invite(E, { email: 'pat@example.test', role: 'viewer' });
  const token = tokenOf(fakeOutbox(E.env)[0]);
  const parts = token.split('.');
  const flipped = parts[3][0] === 'A' ? 'B' : 'A';
  for (const bad of [[...parts.slice(0, 3), flipped + parts[3].slice(1)].join('.'), 'v1.x', '', 'v2' + token.slice(2),
    [parts[0], parts[1], String(Number(parts[2]) + 86400), parts[3]].join('.')]) {
    const r = await accept(E, bad);
    assert.equal(r.status, 400, `${bad}: ${r.text}`);
    assert.deepEqual(r.body, { error: 'invite' });
  }
  assert.equal((await hb(E, 'POST', M(E, '/invites/accept'), { body: {} })).status, 400);
  const B = await freshBoard(t, 'i8-hbm');
  B.env = E.env; B.db = E.db;
  const r = await accept(E, token, 'i8-hbm');
  assert.equal(r.status, 400, r.text);
  assert.equal(count(E, 'hosted_board_sessions'), 1, 'only the owner seat');
  // A HARNESS_SECRET rotation voids a pending invite.
  const rotated = { ...E, env: { ...E.env, HARNESS_SECRET: 'rotated-secret' } };
  assert.equal((await accept(rotated, token)).status, 400);
});

test('I9 a re-invite with another role supersedes: the old token answers 410 superseded', async (t) => {
  const E = await freshBoard(t, 'i9-hbm'); if (!E) return;
  await invite(E, { email: 'pat@example.test', role: 'viewer' });
  const r2 = await invite(E, { email: 'pat@example.test', role: 'member' });
  assert.equal(r2.status, 201, r2.text);
  const [first, second] = fakeOutbox(E.env);
  const old = await accept(E, tokenOf(first));
  assert.equal(old.status, 410, old.text);
  assert.deepEqual(old.body, { error: 'superseded' });
  const now = await accept(E, tokenOf(second));
  assert.equal(now.status, 200, now.text);
  assert.equal(now.body.role, 'member');
});

test('I10 two accepts in one race: one 200, one 410, one session row', async (t) => {
  const E = await freshBoard(t, 'i10-hbm'); if (!E) return;
  const inv = await invite(E, { email: 'pat@example.test', role: 'viewer' });
  const token = tokenOf(fakeOutbox(E.env)[0]);
  const [a, b] = await Promise.all([accept(E, token), accept(E, token)]);
  assert.deepEqual([a.status, b.status].sort(), [200, 410], `${a.text} ${b.text}`);
  assert.equal(count(E, 'hosted_board_sessions', 'member_id=?', inv.body.memberId), 1);
  assert.equal([a, b].filter((r) => r.setCookie).length, 1, 'one cookie');
  assert.equal(count(E, 'hosted_board_events', "kind='member_joined'"), 1, 'one join event');
});

test('I11 the same email in upper case with spaces while pending: 409 invite_pending, 0 new mail', async (t) => {
  const E = await freshBoard(t, 'i11-hbm'); if (!E) return;
  const first = await invite(E, { email: 'pat@example.test', role: 'viewer' });
  const r = await invite(E, { email: '  PAT@Example.TEST ', role: 'viewer' });
  assert.equal(r.status, 409, r.text);
  assert.deepEqual(r.body, { error: 'invite_pending', expiresAt: first.body.expiresAt });
  assert.equal(fakeOutbox(E.env).length, 1);
  assert.equal(count(E, 'hosted_board_invites'), 1);
});

test('I12 an active member: 409 already_member; I13 a revoked member: 201 with the new role', async (t) => {
  const E = await freshBoard(t, 'i12-hbm'); if (!E) return;
  await invite(E, { email: 'pat@example.test', role: 'viewer' });
  const ok = await accept(E, tokenOf(fakeOutbox(E.env)[0]));
  assert.equal(ok.status, 200);
  const again = await invite(E, { email: 'pat@example.test', role: 'member' });
  assert.equal(again.status, 409, again.text);
  assert.deepEqual(again.body, { error: 'already_member' });
  assert.equal((await hb(E, 'POST', M(E, `/members/${ok.body.memberId}/revoke`), { cookie: E.owner.cookie, body: {} })).status, 200);
  const back = await invite(E, { email: 'pat@example.test', role: 'member' });
  assert.equal(back.status, 201, back.text);
  assert.equal(back.body.memberId, ok.body.memberId, 'the same member row');
  const row = E.db.prepare('SELECT role, revoked_at, accepted_at FROM hosted_board_members WHERE id=?').get(ok.body.memberId);
  assert.deepEqual({ ...row }, { role: 'member', revoked_at: null, accepted_at: null });
  const rejoin = await accept(E, tokenOf(fakeOutbox(E.env)[1]));
  assert.equal(rejoin.status, 200, rejoin.text);
  assert.equal(rejoin.body.role, 'member');
});

test('I14 role system: 400 role; I15 a bad email: 400 email; a long display name: 400', async (t) => {
  const E = await freshBoard(t, 'i14-hbm'); if (!E) return;
  for (const role of ['system', 'Owner', 'operator', '', undefined]) {
    const r = await invite(E, { email: 'pat@example.test', role });
    assert.equal(r.status, 400, `${role}: ${r.text}`);
    assert.deepEqual(r.body, { error: 'role' });
  }
  for (const email of ['pat', 'pat@', '@example.test', 'pat @example.test', '', 42, undefined]) {
    const r = await invite(E, { email, role: 'viewer' });
    assert.equal(r.status, 400, `${email}: ${r.text}`);
    assert.deepEqual(r.body, { error: 'email' });
  }
  assert.deepEqual((await invite(E, { email: 'pat@example.test', role: 'viewer', displayName: 'x'.repeat(121) })).body, { error: 'displayName' });
  assert.equal((await hb(E, 'POST', M(E, '/members/invite'), { cookie: E.owner.cookie, headers: { 'content-type': 'application/json' }, body: undefined })).status, 400);
  assert.equal(count(E, 'hosted_board_invites'), 0);
  assert.equal(fakeOutbox(E.env).length, 0);
});

test('I16 the vendor fails: 201, mail failed, inviteUrl present, rows kept', async (t) => {
  const E = await freshBoard(t, 'i16-hbm', { MAIL_SEAM_MODE: undefined, RESEND_API_KEY: KEY }); if (!E) return;
  E.db.prepare("UPDATE settings SET value='board@example.test' WHERE key='hosted_board.mail_from'").run();
  const seen = withStub(t, () => vendor(500, { message: 'down' }));
  const r = await invite(E, { email: 'pat@example.test', role: 'viewer' });
  assert.equal(r.status, 201, r.text);
  assert.equal(r.body.mail, 'failed');
  assert.match(r.body.inviteUrl, /#invite=v1\./);
  assert.equal(seen.length, 1);
  assert.equal(seen[0].init.headers['idempotency-key'], `hosted-board-invite-${r.body.inviteId}`);
  const row = E.db.prepare('SELECT mail_status, mail_id FROM hosted_board_invites WHERE id=?').get(r.body.inviteId);
  assert.deepEqual({ ...row }, { mail_status: 'failed', mail_id: null });
  assert.equal(count(E, 'hosted_board_members', 'email=?', 'pat@example.test'), 1);
});

// A browser's cookie jar for one origin: a cookie is keyed by name and path,
// and goes only to its path and the paths under it (RFC 6265).
function browser() {
  const jar = new Map();
  return {
    take(setCookie) {
      const [pair, ...attrs] = setCookie.split('; ');
      const path = attrs.find((a) => a.startsWith('Path=')).slice(5);
      const key = `${pair.split('=')[0]} ${path}`;
      if (attrs.includes('Max-Age=0')) jar.delete(key); else jar.set(key, { pair, path });
    },
    cookieFor(url) {
      const hit = [...jar.values()].filter((c) => url === c.path || url.startsWith(c.path.endsWith('/') ? c.path : `${c.path}/`));
      return hit.length ? hit.map((c) => c.pair).join('; ') : undefined;
    },
  };
}

test('I17 one browser joins boards A and B: me answers 200 on both, and a sign-out of A keeps B', async (t) => {
  const A = await freshBoard(t, 'i17-hbm'); if (!A) return;
  // B's id starts with A's, so a prefix match without the slash would leak A's cookie to B.
  const B = { ...A, project: 'i17-hbm-b' };
  const made = await hb(B, 'POST', '/api/hosted-board-admin/setup', { token: SECRET, body: { project: B.project, keyPrefix: 'SB', tokenHash: sha('tok-i17-b'), role: 'system' } });
  assert.equal(made.status, 200, made.text);
  B.owner = seatMember(B, B.project, 'owner');
  const pat = browser();
  const me = (E) => hb(E, 'GET', M(E, '/me'), { cookie: pat.cookieFor(M(E, '/me')) });
  for (const [E, role] of [[A, 'viewer'], [B, 'member']]) {
    assert.equal((await invite(E, { email: 'pat@example.test', role })).status, 201);
    const r = await accept(E, tokenOf(fakeOutbox(E.env).at(-1)));
    assert.equal(r.status, 200, r.text);
    pat.take(r.setCookie);
  }
  const [a, b] = [await me(A), await me(B)];
  assert.deepEqual([a.status, a.body.role], [200, 'viewer'], a.text);
  assert.deepEqual([b.status, b.body.role], [200, 'member'], b.text);
  const out = await hb(A, 'POST', M(A, '/session/sign-out'), { cookie: pat.cookieFor(M(A, '/session/sign-out')), body: {} });
  assert.equal(out.status, 200, out.text);
  pat.take(out.setCookie);
  assert.equal(pat.cookieFor(M(A, '/me')), undefined, 'the browser dropped the cookie of A');
  assert.equal((await me(A)).status, 401);
  assert.equal((await me(B)).status, 200, 'B stays signed in');
});

test('I18 two concurrent re-invites of one member: one 201, one 409 invite_pending, one new mail', async (t) => {
  const E = await freshBoard(t, 'i18-hbm'); if (!E) return;
  await invite(E, { email: 'pat@example.test', role: 'viewer' });
  // The second re-invite runs whole between the first one's read and its write.
  const inner = E.env.DB;
  let second = null;
  const racing = { ...E, env: { ...E.env, DB: { ...inner, async batch(stmts) {
    if (second === null) second = await invite(E, { email: 'pat@example.test', role: 'member' });
    return inner.batch(stmts);
  } } } };
  const both = [await invite(racing, { email: 'pat@example.test', role: 'member' }), second];
  assert.deepEqual(both.map((r) => r.status).sort(), [201, 409], both.map((r) => r.text).join(' '));
  assert.equal(both.find((r) => r.status === 409).body.error, 'invite_pending');
  const box = fakeOutbox(E.env);
  assert.equal(box.length, 2, 'the first invite and one re-invite');
  assert.equal(count(E, 'hosted_board_events', "kind='member_invited'"), 2);
  assert.equal((await accept(E, tokenOf(box[1]))).status, 200, 'the mailed link works');
});

test('I19 an accept between the re-invite read and write: 409 already_member, no mail, the member stays active', async (t) => {
  const E = await freshBoard(t, 'i19-hbm'); if (!E) return;
  const first = await invite(E, { email: 'pat@example.test', role: 'viewer' });
  const token = tokenOf(fakeOutbox(E.env)[0]);
  const inner = E.env.DB;
  let joined = null;
  const racing = { ...E, env: { ...E.env, DB: { ...inner, async batch(stmts) {
    if (joined === null) joined = await accept(E, token);
    return inner.batch(stmts);
  } } } };
  const r = await invite(racing, { email: 'pat@example.test', role: 'member' });
  assert.equal(joined.status, 200, joined.text);
  assert.equal(r.status, 409, r.text);
  assert.deepEqual(r.body, { error: 'already_member' });
  assert.equal(fakeOutbox(E.env).length, 1, 'no second mail');
  const row = E.db.prepare('SELECT role, accepted_at FROM hosted_board_members WHERE id=?').get(first.body.memberId);
  assert.equal(row.role, 'viewer');
  assert.ok(row.accepted_at, 'still joined');
  assert.equal((await hb(E, 'GET', M(E, '/me'), { cookie: `hbm=${cookieOf(joined)}` })).status, 200);
});

test('L1 GET /members lists every row with its status; L2 over members_page_max: truncated', async (t) => {
  const E = await freshBoard(t, 'l1-hbm'); if (!E) return;
  await invite(E, { email: 'joined@example.test', role: 'member' });
  const joined = await accept(E, tokenOf(fakeOutbox(E.env)[0]));
  await invite(E, { email: 'pending@example.test', role: 'viewer' });
  const late = await seededInvite(E, -1000);
  await invite(E, { email: 'gone@example.test', role: 'viewer' });
  const gone = E.db.prepare("SELECT id FROM hosted_board_members WHERE email='gone@example.test'").get().id;
  await hb(E, 'POST', M(E, `/members/${gone}/revoke`), { cookie: E.owner.cookie, body: {} });
  const r = await hb(E, 'GET', M(E, '/members'), { cookie: E.owner.cookie });
  assert.equal(r.status, 200, r.text);
  assert.equal(r.body.truncated, false);
  const by = Object.fromEntries(r.body.members.map((m) => [m.email || m.id, m]));
  assert.equal(by['joined@example.test'].status, 'active');
  assert.equal(by['joined@example.test'].id, joined.body.memberId);
  assert.equal(by['pending@example.test'].status, 'invited');
  assert.ok(by['pending@example.test'].invite.expiresAt);
  assert.equal(by[`${late.memberId}@example.test`].status, 'invite_expired');
  assert.equal(by['gone@example.test'].status, 'revoked');
  assert.equal(r.body.members.length, 5, 'the owner seat and four invitees');
  for (const m of r.body.members) {
    for (const f of ['id', 'kind', 'email', 'displayName', 'role', 'status', 'invitedAt', 'acceptedAt', 'revokedAt']) assert.ok(f in m, `${f} in a member row`);
  }
  // L2
  E.db.prepare("UPDATE settings SET value='2' WHERE key='hosted_board.members_page_max'").run();
  const cut = await hb(E, 'GET', M(E, '/members'), { cookie: E.owner.cookie });
  assert.equal(cut.body.members.length, 2);
  assert.equal(cut.body.truncated, true);
  // A member and a viewer read it; the lane token does not.
  assert.equal((await hb(E, 'GET', M(E, '/members'), { cookie: seatMember(E, E.project, 'viewer').cookie })).status, 200);
  assert.equal((await hb(E, 'GET', M(E, '/members'), { token: E.system })).status, 403);
});

test('G1 change role: 200, and the member\'s next request sees the new role', async (t) => {
  const E = await freshBoard(t, 'g1-hbm'); if (!E) return;
  const pat = seatMember(E, E.project, 'member');
  const made = await hb(E, 'POST', M(E, '/boards/product-board/tickets'), { token: E.system, body: { title: 'Seed' } });
  const comment = () => hb(E, 'POST', M(E, `/tickets/${made.body.id}/comments`), { cookie: pat.cookie, body: { body: 'hi' } });
  assert.equal((await comment()).status, 201);
  const r = await hb(E, 'POST', M(E, `/members/${pat.memberId}/role`), { cookie: E.owner.cookie, body: { role: 'viewer' } });
  assert.equal(r.status, 200, r.text);
  assert.equal(r.body.role, 'viewer');
  assert.equal(r.body.id, pat.memberId);
  const after = await comment();
  assert.equal(after.status, 403);
  assert.deepEqual(after.body, { error: 'forbidden', role: 'viewer', need: 'comment' });
  assert.equal((await hb(E, 'POST', M(E, `/members/${pat.memberId}/role`), { cookie: E.owner.cookie, body: { role: 'system' } })).status, 400);
  assert.equal((await hb(E, 'POST', M(E, '/members/no-such/role'), { cookie: E.owner.cookie, body: { role: 'viewer' } })).status, 404);
  assert.equal((await hb(E, 'POST', M(E, `/members/${pat.memberId}/role`), { cookie: pat.cookie, body: { role: 'owner' } })).status, 403, 'a viewer cannot promote itself');
  assert.equal(count(E, 'hosted_board_events', "kind='member_role'"), 1);
});

test('V1 revoke: 200, the session answers 401, the pending invite answers 410 on accept', async (t) => {
  const E = await freshBoard(t, 'v1-hbm'); if (!E) return;
  const pat = seatMember(E, E.project, 'member');
  const inv = await invite(E, { email: 'sam@example.test', role: 'viewer' });
  assert.equal((await hb(E, 'GET', M(E, '/me'), { cookie: pat.cookie })).status, 200);
  const r = await hb(E, 'POST', M(E, `/members/${pat.memberId}/revoke`), { cookie: E.owner.cookie, body: {} });
  assert.equal(r.status, 200, r.text);
  assert.equal(r.body.status, 'revoked');
  assert.equal((await hb(E, 'GET', M(E, '/me'), { cookie: pat.cookie })).status, 401);
  const r2 = await hb(E, 'POST', M(E, `/members/${inv.body.memberId}/revoke`), { cookie: E.owner.cookie, body: {} });
  assert.equal(r2.status, 200);
  const late = await accept(E, tokenOf(fakeOutbox(E.env)[0]));
  assert.equal(late.status, 410, late.text);
  assert.deepEqual(late.body, { error: 'revoked' });
  assert.equal(count(E, 'hosted_board_sessions', 'member_id=? AND revoked_at IS NULL', pat.memberId), 0);
  assert.equal(count(E, 'hosted_board_members', 'revoked_at IS NOT NULL'), 2, 'revoked, never deleted');
});

test('S2 an expired session: 401; S4 a session of A on B: 401; S5 a dash cookie alone: 401', async (t) => {
  const E = await freshBoard(t, 's2-hbm'); if (!E) return;
  const old = seatMember(E, E.project, 'owner', { expiresMs: -1000 });
  assert.equal((await hb(E, 'GET', M(E, '/me'), { cookie: old.cookie })).status, 401);
  const B = { ...E, project: 's4-hbm' };
  await hb(E, 'POST', '/api/hosted-board-admin/setup', { token: SECRET, body: { project: 's4-hbm', keyPrefix: 'SB', tokenHash: sha('tok-s4'), role: 'system' } });
  const cross = await hb(B, 'GET', M(B, '/members'), { cookie: E.owner.cookie });
  assert.equal(cross.status, 401);
  assert.equal(cross.body.members, undefined, '0 rows of B');
  assert.equal((await hb(E, 'GET', M(E, '/me'), { cookie: `dash=${randomBytes(32).toString('hex')}` })).status, 401);
});

test('S3 sign-out: 200, Max-Age=0, and the session answers 401 after', async (t) => {
  const E = await freshBoard(t, 's3-hbm'); if (!E) return;
  const pat = seatMember(E, E.project, 'viewer');
  const r = await hb(E, 'POST', M(E, '/session/sign-out'), { cookie: pat.cookie, body: {} });
  assert.equal(r.status, 200, r.text);
  assert.match(r.setCookie, /^hbm=; /);
  assert.ok(r.setCookie.split('; ').includes('Max-Age=0'));
  assert.ok(r.setCookie.split('; ').includes(`Path=/api/hosted-board/${E.project}`), 'the clear uses the path the cookie was set on');
  assert.equal((await hb(E, 'GET', M(E, '/me'), { cookie: pat.cookie })).status, 401);
  assert.equal((await hb(E, 'POST', M(E, '/session/sign-out'), { cookie: pat.cookie, body: {} })).status, 401);
  assert.equal((await hb(E, 'GET', M(E, '/me'), { cookie: E.owner.cookie })).status, 200, 'another session stays live');
  assert.equal((await hb(E, 'POST', M(E, '/session/sign-out'), { token: E.system, body: {} })).status, 400, 'a bearer has no session');
});

test('B1 budget: invite -> accept -> comment makes 0 fetch calls', async (t) => {
  const E = await freshBoard(t, 'b1-hbm'); if (!E) return;
  const before = fetchCalls.length;
  await invite(E, { email: 'pat@example.test', role: 'member' });
  const a = await accept(E, tokenOf(fakeOutbox(E.env)[0]));
  const made = await hb(E, 'POST', M(E, '/boards/product-board/tickets'), { cookie: `hbm=${cookieOf(a)}`, body: { title: 'From Pat' } });
  assert.equal(made.status, 201, made.text);
  const c = await hb(E, 'POST', M(E, `/tickets/${made.body.id}/comments`), { cookie: `hbm=${cookieOf(a)}`, body: { body: 'hi' } });
  assert.equal(c.status, 201);
  assert.equal(fetchCalls.length, before, '0 vendor calls');
});

// ── the test-only session route (T5) ────────────────────────────────────────
// POST /api/hosted-board/<p>/test-session {memberId} opens only when ALL three
// hold: env.HOSTED_BOARD_TEST_SESSION === "1"; env.HARNESS_ENV set and not
// "production" (unset = production, fail closed); header
// x-hosted-board-test-secret equals a non-empty env.HOSTED_BOARD_TEST_SECRET.
// Every refusal is the catch-all 404 body, byte for byte, and writes no row.
//   T1 flag + secret + HARNESS_ENV=production: 404 (the production-404 proof)
//   T2 flag + secret + HARNESS_ENV unset: 404
//   T3 flag off: 404. T4 wrong secret: 404. T5 empty HOSTED_BOARD_TEST_SECRET: 404
//   T6 all three: 200, the hbm cookie opens GET /me with the member's role
const TS_SECRET = 'bh8920-fixture-test-session-secret';
const TS_OPEN = { HOSTED_BOARD_TEST_SESSION: '1', HARNESS_ENV: 'test', HOSTED_BOARD_TEST_SECRET: TS_SECRET };
const CATCH_ALL = JSON.stringify({ error: 'unknown endpoint', worker: 'harness-jobs' });

async function testSessionRefused(t, project, envExtra, secretHeader = TS_SECRET) {
  const E = await freshBoard(t, project, envExtra);
  if (!E) return;
  const viewer = seatMember(E, project, 'viewer');
  const before = count(E, 'hosted_board_sessions');
  const headers = secretHeader === null ? {} : { 'x-hosted-board-test-secret': secretHeader };
  const r = await hb(E, 'POST', M(E, '/test-session'), { body: { memberId: viewer.memberId }, headers });
  assert.equal(r.status, 404, r.text);
  assert.equal(r.text, CATCH_ALL);
  assert.equal(r.setCookie, null);
  assert.equal(count(E, 'hosted_board_sessions'), before);
}

test('T1 flag + secret + HARNESS_ENV=production: the catch-all 404, no cookie, no row', (t) =>
  testSessionRefused(t, 'bh8920-ts1', { ...TS_OPEN, HARNESS_ENV: 'production' }));

test('T2 flag + secret + HARNESS_ENV unset: 404 (unset counts as production)', (t) => {
  const { HARNESS_ENV, ...noEnv } = TS_OPEN;
  return testSessionRefused(t, 'bh8920-ts2', noEnv);
});

test('T3 test flag off (unset or not "1"): 404', async (t) => {
  const { HOSTED_BOARD_TEST_SESSION, ...noFlag } = TS_OPEN;
  await testSessionRefused(t, 'bh8920-ts3a', noFlag);
  await testSessionRefused(t, 'bh8920-ts3b', { ...TS_OPEN, HOSTED_BOARD_TEST_SESSION: 'true' });
});

test('T4 a wrong or missing secret header: 404', async (t) => {
  await testSessionRefused(t, 'bh8920-ts4a', TS_OPEN, `${TS_SECRET}x`);
  await testSessionRefused(t, 'bh8920-ts4b', TS_OPEN, null);
});

test('T5 an empty HOSTED_BOARD_TEST_SECRET opens nothing, even with an empty header: 404', async (t) => {
  await testSessionRefused(t, 'bh8920-ts5a', { ...TS_OPEN, HOSTED_BOARD_TEST_SECRET: '' }, '');
  await testSessionRefused(t, 'bh8920-ts5b', { ...TS_OPEN, HOSTED_BOARD_TEST_SECRET: '' }, TS_SECRET);
});

test('T6 all three: 200 and an hbm cookie that opens GET /me as that member; other-project or revoked member: 404', async (t) => {
  const project = 'bh8920-ts6';
  const E = await freshBoard(t, project, TS_OPEN);
  if (!E) return;
  const viewer = seatMember(E, project, 'viewer');
  const headers = { 'x-hosted-board-test-secret': TS_SECRET };
  const r = await hb(E, 'POST', M(E, '/test-session'), { body: { memberId: viewer.memberId }, headers });
  assert.equal(r.status, 200, r.text);
  assert.equal(r.body.role, 'viewer');
  assert.equal(r.body.memberId, viewer.memberId);
  const value = cookieOf(r);
  assert.ok(value, `hbm cookie: ${r.setCookie}`);
  assert.match(r.setCookie, /HttpOnly; Secure; SameSite=Lax; Max-Age=\d+/);
  const meR = await hb(E, 'GET', M(E, '/me'), { cookie: `hbm=${value}` });
  assert.equal(meR.status, 200, meR.text);
  assert.equal(meR.body.role, 'viewer');
  // The session is bound to this project: the same cookie on another project is 401.
  const other = await freshBoard(t, 'bh8920-ts6b', TS_OPEN);
  const wrong = await hb(E, 'GET', '/api/hosted-board/bh8920-ts6b/me', { cookie: `hbm=${value}` });
  assert.equal(wrong.status, 401, wrong.text);
  // A member id of another project, an unknown id or a revoked member: 404 no such member.
  const foreign = seatMember(other, 'bh8920-ts6b', 'owner');
  for (const memberId of [foreign.memberId, 'm-nobody']) {
    const n = await hb(E, 'POST', M(E, '/test-session'), { body: { memberId }, headers });
    assert.equal(n.status, 404, n.text);
    assert.equal(n.body.error, 'no such member');
  }
  E.db.prepare('UPDATE hosted_board_members SET revoked_at=? WHERE id=?').run(ago(0), viewer.memberId);
  const rv = await hb(E, 'POST', M(E, '/test-session'), { body: { memberId: viewer.memberId }, headers });
  assert.equal(rv.status, 404, rv.text);
});
