// BH-8923 (BH-7913.6): outgoing webhooks of the hosted board. The writes go
// through the REAL worker.fetch (src/routes/hosted-board.js) on node:sqlite
// with the composed jobs schema; the D1 shim is d1-tx.bh-8918.js, whose
// batch() is one transaction, as D1's is. The drain is drainDue of
// src/lib/hosted-board-webhooks.js with a fake receiver as `fetchImpl` (the one
// seam of the outbound call). globalThis.fetch throws for the whole file, so
// the suite makes 0 network calls. Every test seeds its own project id.
//
//   W1 a move with one ["moved"] subscription -> one delivery; the drain sends
//      it; HMAC-SHA256(secret, "<ts>.<id>.<raw body>") per the documented
//      recipe equals the signature header; a wrong secret does not
//   W2 a receiver that answers 500: attempts 1, next_at = t + 60 s; then
//      + 240, + 960, + 3840, + 15360; changed knob rows change the schedule
//   W3 6 failures -> dead after the 6th; each drain lists the id until the
//      lane confirms its alert, then no drain does; a 7th drain sends nothing
//   W10 sends go in waves of webhook_send_parallel: a slow receiver does not use
//      up a later send's timeout, and an earlier wave's result is stored first;
//      no wave starts that cannot end inside the lease
//   W4 event filter: ["commented"] gets no delivery for a move; ["*"] gets
//      every event; a revoked subscription gets none and its pending row is
//      not sent
//   W6 the same event fanned out twice -> one row; a POST replayed with its
//      Idempotency-Key -> one delivery
//   W7 two concurrent drains over the same due row -> one send (claim compare)
//   W9 the knob reader: one settings read, a bad value is the fallback;
//      backoffS; a 3xx, a network error and a timeout are failures
//   W5 the gated routes: add (the secret once), list (no secret), the 400s,
//      404 without a board, 409 at the cap, revoke cancels pending rows,
//      another project's id is 404, no bearer is 401; the drain route
//   W11 the list shows every live hook, however many revoked rows are kept
//   W8 test-send: delivered on 200, failed on 500, never retried, never dead
// W1's check of the docs/HOSTED-BOARD-WEBHOOKS.md example comes with the doc
// (plan T7).
import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash, createHmac, timingSafeEqual } from 'node:crypto';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { d1tx } from './lib/d1-tx.bh-8918.js';
import { drainDue, fanOutStmt, signDelivery, backoffS, webhookKnobs, sendOne } from '../src/lib/hosted-board-webhooks.js';

const SECRET = 'fixture-harness-secret';
const sha = (s) => createHash('sha256').update(s).digest('hex');
const T0 = '2026-12-15T04:00:00Z';
const plus = (t, s) => new Date(Date.parse(t) + s * 1000).toISOString().replace(/\.\d{3}Z$/, 'Z');

// 0 network: any real fetch in this file is a failure of the seam.
const realFetch = globalThis.fetch;
test.before(() => { globalThis.fetch = () => { throw new Error('real fetch called in a PR-path test'); }; });
test.after(() => { globalThis.fetch = realFetch; });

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

// A project with a token and one ticket, through the real routes.
async function board(E, project, prefix) {
  const token = `tok-fixture-system-${project}`;
  const r = await call(E, 'POST', '/api/hosted-board-admin/setup', {
    token: SECRET, body: { project, keyPrefix: prefix, tokenHash: sha(token), role: 'system' },
  });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  const c = await call(E, 'POST', `/api/hosted-board/${project}/boards/product-board/tickets`, { token, body: { title: 'one' } });
  assert.equal(c.status, 201, JSON.stringify(c.body));
  return { token, ticket: c.body };
}

// A subscription row (the add route is T3's; the row shape is the schema's).
function hook(E, id, project, events = '["*"]', secret = `sec-fixture-${id}`, revokedAt = null) {
  E.db.prepare(`INSERT INTO hosted_board_webhooks (id, project, url, events, secret, created_by, created_at, revoked_at)
    VALUES (?,?,?,?,?,'test',?,?)`).run(id, project, `https://recv-${id}.example/hook`, events, secret, T0, revokedAt);
  return secret;
}

const move = (E, p, token, id, toStatus, headers) =>
  call(E, 'POST', `/api/hosted-board/${p}/tickets/${id}/move`, { token, body: { toStatus }, headers });

const rows = (E, sql, ...b) => E.db.prepare(sql).all(...b);
const one = (E, id) => E.db.prepare('SELECT * FROM hosted_board_deliveries WHERE id = ?').get(id);
function setting(E, key, value) {
  E.db.prepare(`INSERT INTO settings (key,value,note,actor,updated_at) VALUES (?,?,'',?,?)
                ON CONFLICT(key) DO UPDATE SET value=excluded.value`).run(key, String(value), 'test', T0);
}

// A fake receiver: records each call, answers `status` (a number, or a
// function of the call index), or throws `throwWith`.
function receiver(status = 200, throwWith = null) {
  const calls = [];
  const fetchImpl = async (url, init) => {
    calls.push({ url, init, headers: new Headers(init.headers), body: init.body });
    if (throwWith) throw throwWith;
    const s = typeof status === 'function' ? status(calls.length) : status;
    return new Response('ok', { status: s });
  };
  return { calls, fetchImpl };
}

// The receiver's verify recipe (docs/HOSTED-BOARD-WEBHOOKS.md): HMAC-SHA256
// with the secret over "<timestamp>.<delivery id>.<raw body>", hex, compared
// in constant time with the hex after "sha256=".
function verifies(secret, headers, raw) {
  const ts = headers.get('x-hosted-board-timestamp');
  const id = headers.get('x-hosted-board-delivery');
  const sig = String(headers.get('x-hosted-board-signature') || '');
  if (!sig.startsWith('sha256=')) return false;
  const want = createHmac('sha256', secret).update(`${ts}.${id}.${raw}`).digest('hex');
  const got = sig.slice('sha256='.length);
  return got.length === want.length && timingSafeEqual(Buffer.from(got), Buffer.from(want));
}

test('W1 a move fans out one delivery; the drain sends it signed; the receiver recipe verifies it', async (t) => {
  const E = await fresh(t); if (!E) return;
  const { token, ticket } = await board(E, 'pw1', 'WA');
  const secret = hook(E, 'hw1', 'pw1', '["moved"]');
  assert.equal(rows(E, "SELECT id FROM hosted_board_deliveries WHERE project='pw1'").length, 0, 'a create does not match ["moved"]');
  const m = await move(E, 'pw1', token, ticket.id, 'in_progress');
  assert.equal(m.status, 200, JSON.stringify(m.body));
  const ev = E.db.prepare("SELECT id FROM hosted_board_events WHERE project='pw1' AND kind='moved'").get();
  const d = rows(E, "SELECT * FROM hosted_board_deliveries WHERE project='pw1'");
  assert.equal(d.length, 1);
  assert.equal(d[0].id, `hw1:${ev.id}`);
  assert.equal(d[0].status, 'pending');
  assert.equal(d[0].attempts, 0);
  const payload = JSON.parse(d[0].payload);
  assert.deepEqual({ ...payload, at: null }, {
    id: `hw1:${ev.id}`, event: 'moved', project: 'pw1', ticketId: ticket.id, ticketKey: ticket.key, at: null,
    data: { from: 'todo', to: 'in_progress' },
  });

  const r = receiver(200);
  const tDrain = plus(d[0].next_at, 1);
  const out = await drainDue(E.env, tDrain, { fetchImpl: r.fetchImpl });
  assert.equal(r.calls.length, 1);
  assert.deepEqual({ due: out.due, claimed: out.claimed, delivered: out.delivered, retried: out.retried, dead: out.dead },
    { due: 1, claimed: 1, delivered: 1, retried: 0, dead: [] });
  const c = r.calls[0];
  assert.equal(c.url, 'https://recv-hw1.example/hook');
  assert.equal(c.init.method, 'POST');
  assert.equal(c.init.redirect, 'manual');
  assert.equal(c.headers.get('x-hosted-board-delivery'), `hw1:${ev.id}`);
  assert.equal(c.headers.get('x-hosted-board-event'), 'moved');
  assert.equal(c.headers.get('x-hosted-board-timestamp'), String(Math.floor(Date.parse(tDrain) / 1000)));
  assert.equal(c.headers.get('content-type'), 'application/json');
  assert.equal(c.body, d[0].payload, 'the body is the stored payload, byte for byte');
  assert.ok(verifies(secret, c.headers, c.body), 'the documented recipe verifies the signature');
  assert.ok(!verifies('wrong-fixture-secret', c.headers, c.body), 'a wrong secret does not verify');
  assert.ok(!verifies(secret, c.headers, c.body + ' '), 'a changed body does not verify');
  assert.equal(c.headers.get('x-hosted-board-signature'),
    await signDelivery(secret, c.headers.get('x-hosted-board-timestamp'), `hw1:${ev.id}`, c.body));
  const after = one(E, `hw1:${ev.id}`);
  assert.equal(after.status, 'delivered');
  assert.equal(after.attempts, 1);
  assert.equal(after.last_status, 200);
  assert.equal(after.done_at, tDrain);
  // A delivered row is never sent again.
  const again = await drainDue(E.env, plus(tDrain, 3600), { fetchImpl: r.fetchImpl });
  assert.equal(r.calls.length, 1);
  assert.equal(again.due, 0);
});

test('W2 a 500 schedules retries at 60, 240, 960, 3840, 15360 s; knob rows change the schedule', async (t) => {
  const E = await fresh(t); if (!E) return;
  const { token, ticket } = await board(E, 'pw2', 'WB');
  hook(E, 'hw2', 'pw2', '["moved"]');
  await move(E, 'pw2', token, ticket.id, 'review');
  const [{ id }] = rows(E, "SELECT id FROM hosted_board_deliveries WHERE project='pw2'");
  const r = receiver(500);
  const waits = [];
  for (let n = 1; n <= 5; n++) {
    const tDrain = plus(one(E, id).next_at, 7);
    const out = await drainDue(E.env, tDrain, { fetchImpl: r.fetchImpl });
    assert.equal(out.retried, 1, `drain ${n}`);
    const row = one(E, id);
    assert.equal(row.status, 'pending');
    assert.equal(row.attempts, n);
    assert.equal(row.last_status, 500);
    waits.push((Date.parse(row.next_at) - Date.parse(tDrain)) / 1000);
  }
  assert.deepEqual(waits, [60, 240, 960, 3840, 15360]);
  // Not due before next_at: a drain one second early sends nothing.
  const early = await drainDue(E.env, plus(one(E, id).next_at, -1), { fetchImpl: r.fetchImpl });
  assert.equal(early.due, 0);
  assert.equal(r.calls.length, 5);

  // The rows set the schedule.
  setting(E, 'hosted_board.webhook_backoff_base_s', 10);
  setting(E, 'hosted_board.webhook_backoff_factor', 2);
  hook(E, 'hw2b', 'pw2', '["turned"]');
  await call(E, 'POST', `/api/hosted-board/pw2/tickets/${ticket.id}/turn`, { token, body: { to: 'client' } });
  const [{ id: id2 }] = rows(E, "SELECT id FROM hosted_board_deliveries WHERE webhook_id='hw2b'");
  const waits2 = [];
  for (let n = 1; n <= 3; n++) {
    const tDrain = plus(one(E, id2).next_at, 0);
    await drainDue(E.env, tDrain, { fetchImpl: receiver(503).fetchImpl });
    waits2.push((Date.parse(one(E, id2).next_at) - Date.parse(tDrain)) / 1000);
  }
  assert.deepEqual(waits2, [10, 20, 40]);
});

test('W3 the 6th failed attempt marks the delivery dead; it is listed until its alert is confirmed', async (t) => {
  const E = await fresh(t); if (!E) return;
  const { token, ticket } = await board(E, 'pw3', 'WC');
  hook(E, 'hw3', 'pw3', '["moved"]');
  await move(E, 'pw3', token, ticket.id, 'done');
  const [{ id }] = rows(E, "SELECT id FROM hosted_board_deliveries WHERE project='pw3'");
  const r = receiver(500);
  const deads = [];
  for (let n = 1; n <= 6; n++) {
    const out = await drainDue(E.env, plus(one(E, id).next_at, 1), { fetchImpl: r.fetchImpl });
    deads.push(...out.dead);
    if (n < 6) assert.equal(one(E, id).status, 'pending', `after attempt ${n}`);
  }
  assert.equal(r.calls.length, 6, '1 first send + 5 retries');
  const row = one(E, id);
  assert.equal(row.status, 'dead');
  assert.equal(row.attempts, 6);
  assert.ok(row.done_at);
  assert.deepEqual(deads, [{ id, project: 'pw3', webhookId: 'hw3', host: 'recv-hw3.example', attempts: 6 }]);
  const seventh = await drainDue(E.env, plus(row.next_at, 86400 * 30), { fetchImpl: r.fetchImpl });
  assert.equal(r.calls.length, 6);
  assert.equal(seventh.due, 0);
  // TEST-CHANGE (BH-8923 lead review): the answer that named the dead row can
  // be lost, so the row is listed until the lane confirms the alert.
  assert.deepEqual(seventh.dead, deads);
  const confirm = (body) => call(E, 'POST', '/api/hosted-board-webhooks/dead-alerted', { token: SECRET, body });
  for (const ids of [undefined, [], 'x', [1], Array(51).fill('x')]) assert.equal((await confirm({ ids })).status, 400);
  assert.equal((await call(E, 'POST', '/api/hosted-board-webhooks/dead-alerted', { body: { ids: [id] } })).status, 401);
  assert.deepEqual((await confirm({ ids: [id, 'nope'] })).body, { confirmed: 1 });
  assert.deepEqual((await confirm({ ids: [id] })).body, { confirmed: 0 });
  assert.deepEqual((await drainDue(E.env, plus(row.next_at, 86400 * 30), { fetchImpl: r.fetchImpl })).dead, []);
  assert.equal(r.calls.length, 6);
});

test('W4 event filter: ["commented"] gets no move, ["*"] gets every event, a revoked hook gets none', async (t) => {
  const E = await fresh(t); if (!E) return;
  const { token, ticket } = await board(E, 'pw4', 'WD');
  hook(E, 'hw4c', 'pw4', '["commented"]');
  hook(E, 'hw4s', 'pw4', '["*"]');
  hook(E, 'hw4m', 'pw4', '["moved","assigned"]');
  hook(E, 'hw4r', 'pw4', '["*"]', 'sec-fixture-r', T0);
  // Another project's hook never gets this project's events.
  await board(E, 'pw4x', 'WX');
  hook(E, 'hw4x', 'pw4x', '["*"]');
  await move(E, 'pw4', token, ticket.id, 'in_progress');
  await call(E, 'POST', `/api/hosted-board/pw4/tickets/${ticket.id}/comments`, { token, body: { body: 'hi' } });
  await call(E, 'POST', `/api/hosted-board/pw4/tickets/${ticket.id}/assign`, { token, body: { kind: 'agent', id: 'a1' } });
  const by = (w) => rows(E, 'SELECT kind FROM hosted_board_deliveries WHERE webhook_id = ? ORDER BY event_id', w).map((x) => x.kind);
  assert.deepEqual(by('hw4c'), ['commented']);
  assert.deepEqual(by('hw4s'), ['moved', 'commented', 'assigned']);
  assert.deepEqual(by('hw4m'), ['moved', 'assigned']);
  assert.deepEqual(by('hw4r'), []);
  assert.deepEqual(by('hw4x'), []);

  // A hook revoked after the fan-out: its pending row is not sent.
  E.db.prepare("UPDATE hosted_board_webhooks SET revoked_at = ? WHERE id = 'hw4m'").run(T0);
  const r = receiver(200);
  const out = await drainDue(E.env, plus(T0, 86400 * 365), { fetchImpl: r.fetchImpl });
  assert.ok(!r.calls.some((c) => c.url.includes('hw4m')), 'a revoked hook is never called');
  assert.equal(out.delivered, 4, 'hw4c 1 + hw4s 3');
  assert.deepEqual(rows(E, "SELECT status FROM hosted_board_deliveries WHERE webhook_id='hw4m'").map((x) => x.status),
    ['pending', 'pending']);
});

test('W6 replay-safe: the same event fanned out twice is one row; an Idempotency-Key replay is one delivery', async (t) => {
  const E = await fresh(t); if (!E) return;
  const { token, ticket } = await board(E, 'pw6', 'WE');
  hook(E, 'hw6', 'pw6', '["*"]');
  const h = { 'idempotency-key': 'idem-w6-1' };
  const a = await move(E, 'pw6', token, ticket.id, 'review', h);
  const b = await move(E, 'pw6', token, ticket.id, 'review', h);
  assert.equal(a.status, 200);
  assert.equal(b.status, 200);
  assert.equal(rows(E, "SELECT id FROM hosted_board_deliveries WHERE project='pw6' AND kind='moved'").length, 1);
  // A replayed fan-out of the same event (REPLACE sets last_insert_rowid to the
  // same event id) is IGNOREd on the delivery id.
  const ev = E.db.prepare("SELECT id FROM hosted_board_events WHERE project='pw6' AND kind='moved'").get();
  await E.env.DB.batch([
    E.env.DB.prepare("INSERT OR REPLACE INTO hosted_board_events (id, project, ticket_id, kind, actor, payload, at) VALUES (?1,'pw6',?2,'moved','x','{}',?3)")
      .bind(ev.id, ticket.id, T0),
    fanOutStmt(E.env, 'pw6', T0),
  ]);
  assert.equal(rows(E, "SELECT id FROM hosted_board_deliveries WHERE project='pw6' AND kind='moved'").length, 1);
});

test('W7 two concurrent drains over one due row send it once', async (t) => {
  const E = await fresh(t); if (!E) return;
  const { token, ticket } = await board(E, 'pw7', 'WF');
  hook(E, 'hw7', 'pw7', '["moved"]');
  await move(E, 'pw7', token, ticket.id, 'review');
  const r = receiver(200);
  const tDrain = plus(T0, 86400 * 365);
  const [a, b] = await Promise.all([
    drainDue(E.env, tDrain, { fetchImpl: r.fetchImpl }),
    drainDue(E.env, tDrain, { fetchImpl: r.fetchImpl }),
  ]);
  assert.equal(r.calls.length, 1, 'one send');
  assert.equal(a.claimed + b.claimed, 1);
  assert.equal(a.delivered + b.delivered, 1);
  // A claimed row whose send never came back is due again after the lease.
  const { id } = rows(E, "SELECT id FROM hosted_board_deliveries WHERE project='pw7' AND kind='moved'")[0];
  E.db.prepare("UPDATE hosted_board_deliveries SET status='pending', next_at=? WHERE id=?").run(plus(tDrain, 120), id);
  assert.equal((await drainDue(E.env, plus(tDrain, 119), { fetchImpl: r.fetchImpl })).due, 0, 'held by the lease');
  assert.equal((await drainDue(E.env, plus(tDrain, 120), { fetchImpl: r.fetchImpl })).delivered, 1, 'sent again after it');
});

test('W10 sends go in waves; a slow receiver costs no later send its timeout', async (t) => {
  const E = await fresh(t); if (!E) return;
  const seed = (id) => E.db.prepare(`INSERT INTO hosted_board_deliveries (id, project, webhook_id, kind, payload, status, attempts,
    next_at, created_at, updated_at) VALUES (?, 'pw10', 'hw10', 'moved', '{}', 'pending', 0, ?, ?, ?)`).run(id, plus(T0, Number(id.slice(5))), T0, T0);
  hook(E, 'hw10', 'pw10');
  setting(E, 'hosted_board.webhook_send_parallel', 2);
  setting(E, 'hosted_board.webhook_timeout_ms', 1500);  // wide: a loaded runner must not time out the sends that answer
  for (let i = 0; i < 5; i++) seed(`hw10:${i}`);
  let open = 0; let maxOpen = 0; const before = [];
  // The first two sends hang until their timeout; the rest answer 200.
  const fetchImpl = async (url, init) => {
    const n = before.push(rows(E, "SELECT id FROM hosted_board_deliveries WHERE attempts > 0").length);
    maxOpen = Math.max(maxOpen, ++open);
    try {
      if (n <= 2) {
        await new Promise((_, rej) => {
          const hold = setTimeout(() => rej(new Error('the timeout never fired')), 5000);
          init.signal.addEventListener('abort', () => { clearTimeout(hold); rej(init.signal.reason); });
        });
      }
      assert.equal(init.signal.aborted, false, 'a later send starts with its whole timeout');
      return new Response('ok', { status: 200 });
    } finally { open--; }
  };
  const out = await drainDue(E.env, plus(T0, 100), { fetchImpl });
  assert.deepEqual([out.claimed, out.delivered, out.retried], [5, 3, 2]);
  assert.equal(maxOpen, 2);
  assert.deepEqual(before, [0, 0, 2, 2, 4], 'each wave is stored before the next one starts');

  // A wave that cannot end inside the lease does not start; its rows stay
  // pending and are due when the lease ends.
  setting(E, 'hosted_board.webhook_claim_s', 1);
  setting(E, 'hosted_board.webhook_timeout_ms', 1001);
  for (let i = 5; i < 8; i++) seed(`hw10:${i}`);
  const r = receiver(200);
  E.db.prepare("DELETE FROM hosted_board_deliveries WHERE attempts > 0").run();
  const cut = await drainDue(E.env, plus(T0, 100), { fetchImpl: r.fetchImpl });
  assert.deepEqual([cut.claimed, cut.delivered, r.calls.length], [3, 2, 2]);
  assert.equal((await drainDue(E.env, plus(T0, 101), { fetchImpl: r.fetchImpl })).delivered, 1);
});

test('W9 knobs, backoff and what counts as a failure', async (t) => {
  const E = await fresh(t); if (!E) return;
  let reads = 0;
  const env = { DB: { prepare: (sql) => { reads++; return E.env.DB.prepare(sql); } } };
  const k = await webhookKnobs(env);
  assert.equal(reads, 1, 'one settings read');
  assert.deepEqual(
    [k.maxRetries, k.backoffBaseS, k.backoffFactor, k.timeoutMs, k.errorMaxChars, k.drainMax, k.claimS, k.sendParallel, k.hooksPerProjectMax, k.urlMaxChars, k.deliveriesListMax, k.prLinkKeysMax],
    [5, 60, 4, 10000, 200, 50, 120, 6, 20, 2000, 100, 10]);
  setting(E, 'hosted_board.webhook_drain_max', 'abc');
  setting(E, 'hosted_board.webhook_max_retries', '0');
  const k2 = await webhookKnobs(E.env);
  assert.equal(k2.drainMax, 50, 'a non-integer is the fallback');
  assert.equal(k2.maxRetries, 5, '0 is the fallback');
  assert.deepEqual([1, 2, 3, 4, 5].map((n) => backoffS(n, k)), [60, 240, 960, 3840, 15360]);

  const row = { id: 'x:1', kind: 'moved', payload: '{}', url: 'https://r.example/h', secret: 'sec-fixture-w9' };
  const so = { timeoutMs: 1000, errorMaxChars: 200 };
  const ok299 = await sendOne(row, T0, { ...so, fetchImpl: receiver(299).fetchImpl });
  assert.deepEqual([ok299.ok, ok299.status], [true, 299]);
  const r300 = await sendOne(row, T0, { ...so, fetchImpl: receiver(300).fetchImpl });
  assert.deepEqual([r300.ok, r300.status], [false, 300]);
  const r404 = await sendOne(row, T0, { ...so, fetchImpl: receiver(404).fetchImpl });
  assert.equal(r404.ok, false);
  const net = await sendOne(row, T0, { ...so, fetchImpl: receiver(200, new TypeError('x'.repeat(500))).fetchImpl });
  assert.equal(net.ok, false);
  assert.equal(net.status, null);
  assert.equal(net.error.length, 200, 'the error text is cut to hosted_board.webhook_error_max_chars');
  const net2 = await sendOne(row, T0, { ...so, errorMaxChars: 30, fetchImpl: receiver(200, new TypeError('x'.repeat(500))).fetchImpl });
  assert.equal(net2.error.length, 30);
  // A timeout: the receiver waits on the abort signal.
  // Node's AbortSignal.timeout timer is unref'd, so a held timer keeps the loop alive until the abort.
  const slow = async (url, init) => new Promise((_, rej) => {
    const hold = setTimeout(() => rej(new Error('the timeout never fired')), 5000);
    init.signal.addEventListener('abort', () => { clearTimeout(hold); rej(init.signal.reason); });
  });
  const to = await sendOne(row, T0, { ...so, fetchImpl: slow, timeoutMs: 20 });
  assert.equal(to.ok, false);
  assert.match(to.error, /timeout|abort/i);
});


// ── T3: the gated routes ────────────────────────────────────────────────────
// W5 and W8 call the REAL worker.fetch with the HARNESS_SECRET bearer. The
// test-send and the drain route use the default seam (the global fetch), so
// these tests put a fake receiver in globalThis.fetch for their own span and
// put the thrower back after: still 0 network calls.
const WH = (p, rest = '') => `/api/hosted-board-webhooks/p/${p}${rest}`;
async function withReceiver(r, fn) {
  const thrower = globalThis.fetch;
  globalThis.fetch = r.fetchImpl;
  try { return await fn(); } finally { globalThis.fetch = thrower; }
}

test('W5 routes: add (secret once), list (no secret), 400s, 404, 409 at the cap, revoke cancels, other project 404, 401', async (t) => {
  const E = await fresh(t); if (!E) return;
  const { token, ticket } = await board(E, 'pw5', 'WG');
  await board(E, 'pw5x', 'WY');

  // No bearer, and a hosted-board token: 401 (the family is gated).
  assert.equal((await call(E, 'POST', WH('pw5'), { body: { url: 'https://r5.example/h' } })).status, 401);
  assert.equal((await call(E, 'POST', WH('pw5'), { token, body: { url: 'https://r5.example/h' } })).status, 401);
  assert.equal((await call(E, 'GET', WH('pw5'), { token })).status, 401);
  assert.equal((await call(E, 'POST', '/api/hosted-board-webhooks/drain', {})).status, 401);

  const add = await call(E, 'POST', WH('pw5'), { token: SECRET, body: { url: 'https://r5.example/h', events: ['moved', 'commented'] } });
  assert.equal(add.status, 201, add.text);
  assert.match(add.body.secret, /^[0-9a-f]{64}$/);
  assert.match(add.body.id, /^wh_[0-9a-f]{24}$/);
  const row = E.db.prepare('SELECT * FROM hosted_board_webhooks WHERE id = ?').get(add.body.id);
  assert.deepEqual([row.project, row.url, row.events, row.secret, row.revoked_at], ['pw5', 'https://r5.example/h', '["moved","commented"]', add.body.secret, null]);
  const star = await call(E, 'POST', WH('pw5'), { token: SECRET, body: { url: 'https://r5b.example/h' } });
  assert.equal(star.status, 201);
  assert.equal(E.db.prepare('SELECT events FROM hosted_board_webhooks WHERE id = ?').get(star.body.id).events, '["*"]');

  const list = await call(E, 'GET', WH('pw5'), { token: SECRET });
  assert.equal(list.status, 200);
  assert.ok(!list.text.includes(add.body.secret) && !list.text.includes('secret'), 'the list holds no secret');
  assert.deepEqual(list.body.webhooks.map((w) => [w.id, w.url, w.events, w.revokedAt]), [
    [add.body.id, 'https://r5.example/h', ['moved', 'commented'], null],
    [star.body.id, 'https://r5b.example/h', ['*'], null],
  ]);
  assert.deepEqual((await call(E, 'GET', WH('pw5x'), { token: SECRET })).body.webhooks, [], 'another project lists none');

  // 400s.
  const bad = async (body, error) => {
    const r = await call(E, 'POST', WH('pw5'), { token: SECRET, body });
    assert.equal(r.status, 400, JSON.stringify(body));
    assert.equal(r.body.error, error, JSON.stringify(body));
  };
  await bad({ url: 'http://r5.example/h' }, 'url');
  await bad({ url: 'https://127.0.0.1/h' }, 'url');
  await bad({ url: 'https://10.0.0.8:8443/h' }, 'url');
  await bad({ url: 'https://[::1]/h' }, 'url');
  await bad({ url: 'https://localhost/h' }, 'url');
  await bad({ url: 'https://api.localhost/h' }, 'url');
  await bad({ url: 'https://user:pw@r5.example/h' }, 'url');
  await bad({ url: 'not a url' }, 'url');
  await bad({}, 'url');
  await bad({ url: 'https://r5.example/h', events: ['nope'] }, 'events');
  await bad({ url: 'https://r5.example/h', events: ['*', 'moved'] }, 'events');
  await bad({ url: 'https://r5.example/h', events: [] }, 'events');
  await bad({ url: 'https://r5.example/h', events: 'moved' }, 'events');
  setting(E, 'hosted_board.webhook_url_max_chars', 30);
  await bad({ url: 'https://r5.example/' + 'x'.repeat(20) }, 'url');
  assert.equal((await call(E, 'POST', WH('pw5'), { token: SECRET, body: { url: 'https://r5c.example/h' } })).status, 201, 'a url under the row');

  // 404: a project with no board.
  const nob = await call(E, 'POST', WH('pw5none'), { token: SECRET, body: { url: 'https://r5.example/h' } });
  assert.equal(nob.status, 404);

  // 409 at the cap (3 live now); a revoke frees a place.
  setting(E, 'hosted_board.webhooks_per_project_max', 3);
  const over = await call(E, 'POST', WH('pw5'), { token: SECRET, body: { url: 'https://r5d.example/h' } });
  assert.equal(over.status, 409, over.text);
  assert.equal(E.db.prepare("SELECT COUNT(*) AS n FROM hosted_board_webhooks WHERE project='pw5'").get().n, 3);
  assert.equal((await call(E, 'POST', WH('pw5x'), { token: SECRET, body: { url: 'https://r5x.example/h' } })).status, 201,
    'the cap is per project');

  // Revoke: a pending delivery of the hook is cancelled; the other hook's is not.
  await move(E, 'pw5', token, ticket.id, 'in_progress');
  const pend = (w) => rows(E, 'SELECT status FROM hosted_board_deliveries WHERE webhook_id = ?', w).map((x) => x.status);
  assert.deepEqual(pend(add.body.id), ['pending']);
  assert.deepEqual(pend(star.body.id), ['pending']);
  // Another project's id: 404 on every per-hook route, nothing changes.
  const xid = E.db.prepare("SELECT id FROM hosted_board_webhooks WHERE project='pw5x'").get().id;
  assert.equal((await call(E, 'POST', WH('pw5', `/${xid}/revoke`), { token: SECRET })).status, 404);
  assert.equal((await call(E, 'POST', WH('pw5', `/${xid}/test`), { token: SECRET })).status, 404);
  assert.equal((await call(E, 'GET', WH('pw5', `/${xid}/deliveries`), { token: SECRET })).status, 404);
  assert.equal((await call(E, 'POST', WH('pw5x', `/${add.body.id}/revoke`), { token: SECRET })).status, 404);
  assert.equal(E.db.prepare('SELECT revoked_at FROM hosted_board_webhooks WHERE id = ?').get(xid).revoked_at, null);
  assert.equal(E.db.prepare('SELECT revoked_at FROM hosted_board_webhooks WHERE id = ?').get(add.body.id).revoked_at, null);

  const rv = await call(E, 'POST', WH('pw5', `/${add.body.id}/revoke`), { token: SECRET });
  assert.equal(rv.status, 200, rv.text);
  assert.equal(rv.body.cancelled, 1);
  assert.ok(rv.body.revokedAt);
  assert.deepEqual(pend(add.body.id), ['cancelled']);
  assert.deepEqual(pend(star.body.id), ['pending']);
  const rv2 = await call(E, 'POST', WH('pw5', `/${add.body.id}/revoke`), { token: SECRET });
  assert.deepEqual([rv2.status, rv2.body.revokedAt, rv2.body.cancelled], [200, rv.body.revokedAt, 0], 'a second revoke changes nothing');
  assert.equal((await call(E, 'POST', WH('pw5'), { token: SECRET, body: { url: 'https://r5d.example/h' } })).status, 201,
    'a revoke frees a place under the cap');

  // The drain route sends the live hooks' rows (r5b and r5c are ["*"]) and
  // never the cancelled one.
  const r = receiver(200);
  const dr = await withReceiver(r, () => call(E, 'POST', '/api/hosted-board-webhooks/drain', { token: SECRET }));
  assert.equal(dr.status, 200, dr.text);
  assert.deepEqual([dr.body.delivered, dr.body.dead], [2, []]);
  assert.deepEqual(r.calls.map((c) => c.url).sort(), ['https://r5b.example/h', 'https://r5c.example/h']);
  assert.deepEqual(pend(add.body.id), ['cancelled']);

  // Delivery list: newest first, capped by the row, no payload.
  for (const s of ['review', 'done', 'in_progress']) await move(E, 'pw5', token, ticket.id, s);
  const dl = await call(E, 'GET', WH('pw5', `/${star.body.id}/deliveries?limit=2`), { token: SECRET });
  assert.equal(dl.status, 200, dl.text);
  assert.equal(dl.body.deliveries.length, 2);
  assert.ok(!dl.text.includes('payload') && !dl.text.includes('"data"'), 'no payload body');
  assert.deepEqual(Object.keys(dl.body.deliveries[0]).sort(), ['attempts', 'createdAt', 'id', 'kind', 'lastStatus', 'nextAt', 'status']);
  const all = await call(E, 'GET', WH('pw5', `/${star.body.id}/deliveries`), { token: SECRET });
  assert.equal(all.body.deliveries.length, 4);
  assert.deepEqual(all.body.deliveries.map((d) => d.createdAt), [...all.body.deliveries.map((d) => d.createdAt)].sort().reverse());
  setting(E, 'hosted_board.deliveries_list_max', 3);
  assert.equal((await call(E, 'GET', WH('pw5', `/${star.body.id}/deliveries?limit=500`), { token: SECRET })).body.deliveries.length, 3,
    'limit is capped at hosted_board.deliveries_list_max');
});

test('W11 the list shows every live hook first; revoked rows are bounded and never hide one', async (t) => {
  const E = await fresh(t); if (!E) return;
  await board(E, 'pw11', 'WL');
  const add = async (n) => {
    const r = await call(E, 'POST', WH('pw11'), { token: SECRET, body: { url: `https://r11-${n}.example/h` } });
    assert.equal(r.status, 201, r.text);
    return r.body.id;
  };
  for (let i = 0; i < 21; i++) {
    const id = await add(i);
    assert.equal((await call(E, 'POST', WH('pw11', `/${id}/revoke`), { token: SECRET })).status, 200);
    E.db.prepare('UPDATE hosted_board_webhooks SET created_at = ?, revoked_at = ? WHERE id = ?').run(plus(T0, i), plus(T0, i), id);
  }
  const live = [await add('a'), await add('b')];
  const list = async () => (await call(E, 'GET', WH('pw11'), { token: SECRET })).body.webhooks;
  const got = await list();
  assert.deepEqual(got.slice(0, 2).map((w) => w.id).sort(), [...live].sort());
  assert.deepEqual(got.map((w) => w.revokedAt), [null, null, ...Array.from({ length: 20 }, (_, i) => plus(T0, 20 - i))],
    'the live rows, then the newest 20 of the 21 revoked rows');
  // A cap lowered under the live count hides no live hook.
  setting(E, 'hosted_board.webhooks_per_project_max', 1);
  assert.deepEqual((await list()).map((w) => w.revokedAt), [null, null, plus(T0, 20)]);
});

test('W8 test-send: delivered on 200, failed on 500, signed, never retried, never dead', async (t) => {
  const E = await fresh(t); if (!E) return;
  await board(E, 'pw8', 'WH');
  const add = await call(E, 'POST', WH('pw8'), { token: SECRET, body: { url: 'https://r8.example/h', events: ['moved'] } });
  assert.equal(add.status, 201, add.text);
  const id = add.body.id;

  const ok = receiver(200);
  const a = await withReceiver(ok, () => call(E, 'POST', WH('pw8', `/${id}/test`), { token: SECRET }));
  assert.equal(a.status, 200, a.text);
  assert.equal(a.body.status, 'delivered');
  assert.equal(a.body.httpStatus, 200);
  assert.match(a.body.deliveryId, new RegExp(`^${id}:ping:[0-9a-f-]{36}$`));
  assert.equal(ok.calls.length, 1);
  const c = ok.calls[0];
  assert.equal(c.url, 'https://r8.example/h');
  assert.equal(c.headers.get('x-hosted-board-event'), 'ping');
  assert.equal(c.headers.get('x-hosted-board-delivery'), a.body.deliveryId);
  assert.ok(verifies(add.body.secret, c.headers, c.body), 'the ping verifies with the secret the add returned');
  assert.equal(JSON.parse(c.body).event, 'ping');

  const fail = receiver(500);
  const b = await withReceiver(fail, () => call(E, 'POST', WH('pw8', `/${id}/test`), { token: SECRET }));
  assert.deepEqual([b.status, b.body.status, b.body.httpStatus], [200, 'failed', 500]);
  const pings = rows(E, "SELECT id, kind, status, attempts, event_id, last_status FROM hosted_board_deliveries WHERE webhook_id = ? ORDER BY status", id);
  assert.deepEqual(pings.map((p) => [p.kind, p.status, p.attempts, p.event_id, p.last_status]),
    [['ping', 'delivered', 1, null, 200], ['ping', 'failed', 1, null, 500]]);

  // A drain long after: the pings are final, nothing is sent, nothing is dead.
  const later = receiver(200);
  const dr = await withReceiver(later, () => call(E, 'POST', '/api/hosted-board-webhooks/drain', { token: SECRET }));
  assert.equal(dr.status, 200);
  assert.deepEqual([dr.body.due, dr.body.dead], [0, []]);
  const far = await drainDue(E.env, plus(T0, 86400 * 365), { fetchImpl: later.fetchImpl });
  assert.deepEqual([far.due, far.dead, later.calls.length], [0, [], 0]);
  assert.equal(rows(E, "SELECT id FROM hosted_board_deliveries WHERE webhook_id = ? AND status = 'failed'", id).length, 1);

  // The list shows both; a revoked hook cannot be pinged.
  const dl = await call(E, 'GET', WH('pw8', `/${id}/deliveries`), { token: SECRET });
  assert.deepEqual(dl.body.deliveries.map((d) => d.kind), ['ping', 'ping']);
  await call(E, 'POST', WH('pw8', `/${id}/revoke`), { token: SECRET });
  const gone = receiver(200);
  const z = await withReceiver(gone, () => call(E, 'POST', WH('pw8', `/${id}/test`), { token: SECRET }));
  assert.equal(z.status, 409);
  assert.equal(gone.calls.length, 0);
});
