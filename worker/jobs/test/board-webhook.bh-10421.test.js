// BH-10421: POST /webhooks/board, the in-app board receiver (open family
// board-webhooks). Driven on the composed jobs schema in node:sqlite. The
// handler is called with an injected worker clock `t` where the minute or the
// age matters; the mount (GET 405, bad signature 401) goes through the REAL
// worker.fetch.
//
//   B1  a bad or missing signature is 401 with 0 rows in wakes and webhook_deliveries
//   B2  a valid delivery is 200 with exactly 1 wake row (repo from the route
//       row, kind issue, key = ticket_key, event board.<change>); the key is
//       one wake-loop key_add accepts
//   B3  the same X-Board-Delivery again, in the next minute, is 200
//       duplicate:true and still 1 wake row
//   B4  an unset BOARD_WEBHOOK_SECRET is 503
//   B5  a stale or unparseable sent_at is 401, 0 rows; the window is the row
//       webhook.board.max_age_s
//   B6  actor_kind "agent" is 202 own output, 0 rows; no route row is 202
//       unrouted, 0 rows
//   B7  an oversize body is 413
//   B8  a GET is 405 (through worker.fetch)
//   B9  a change not listed, a non-object body: 202 ignored, 0 rows; a bad
//       board or ticket_key (with # or a space): 400, 0 rows; a missing or
//       malformed X-Board-Delivery: 400, 0 rows
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { hmacSha256Hex } from '../src/lib/core.js';
import { routes } from '../src/routes/board-webhooks.js';

const SECRET = 'board-webhook-secret-fixture';
const T0 = '2026-11-27T12:00:10Z';           // the injected worker clock
const T1 = '2026-11-27T12:01:20Z';           // the next minute
const REPO = 'example-org/project-3';
const KEY_ADD_RE = /^[A-Za-z0-9._-]{1,48}$/; // bin/wake-loop.sh key_add keeps only this

const handler = routes.find(([m, p]) => m === '*' && p === '/webhooks/board')[2];

async function fresh(t, { route = true } = {}) {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  if (route) {
    o.db.prepare("INSERT INTO settings (key, value, note, actor, updated_at) VALUES ('webhook_route.board.project-3', ?, 'fixture', 'test', ?)")
      .run(REPO, T0);
  }
  return o;
}
const payload = (over = {}) => ({ board: 'project-3', ticket_key: 'TK-77', change: 'status', sent_at: T0, actor_kind: 'human', ...over });
async function signedReq(body, { sig, delivery = 'dlv-fixture-1', method = 'POST', secret = SECRET } = {}) {
  const raw = typeof body === 'string' ? body : JSON.stringify(body);
  const headers = { 'content-type': 'application/json' };
  headers['x-board-signature'] = sig === undefined ? `sha256=${await hmacSha256Hex(secret, `${delivery === null ? '' : delivery}.${raw}`)}` : sig;
  if (delivery !== null) headers['x-board-delivery'] = delivery;
  return new Request('https://jobs.test/webhooks/board', { method, headers, body: method === 'GET' ? undefined : raw });
}
async function send(o, body, opts = {}, t = T0, env = {}) {
  const req = await signedReq(body, opts);
  const res = await handler({ req, env: { DB: o.DB, BOARD_WEBHOOK_SECRET: SECRET, ...env }, url: new URL(req.url), path: '/webhooks/board', t });
  return { status: res.status, body: await res.json().catch(() => null) };
}
const rows = (o) => ({
  wakes: o.db.prepare('SELECT COUNT(*) AS n FROM wakes').get().n,
  deliveries: o.db.prepare("SELECT COUNT(*) AS n FROM webhook_deliveries WHERE vendor LIKE 'board%'").get().n,
});

test('B1 a bad or missing signature is 401 and writes nothing', async (t) => {
  const o = await fresh(t); if (!o) return;
  for (const sig of ['', 'sha256=deadbeef', `sha256=${'0'.repeat(64)}`, `sha1=${'0'.repeat(40)}`]) {
    const r = await send(o, payload(), { sig });
    assert.equal(r.status, 401, sig);
  }
  const wrongKey = await send(o, payload(), { secret: 'other-secret-fixture' });
  assert.equal(wrongKey.status, 401);
  // a signature over a different body
  const req = await signedReq(payload());
  const tampered = new Request(req.url, { method: 'POST', headers: req.headers, body: JSON.stringify(payload({ ticket_key: 'TK-78' })) });
  const r2 = await handler({ req: tampered, env: { DB: o.DB, BOARD_WEBHOOK_SECRET: SECRET }, t: T0 });
  assert.equal(r2.status, 401);
  // a signed body replayed under a new delivery id (the id is signed too)
  const signed = await signedReq(payload());
  const rh = new Headers(signed.headers); rh.set('x-board-delivery', 'dlv-replay-2');
  const r3 = await handler({ req: new Request(signed.url, { method: 'POST', headers: rh, body: JSON.stringify(payload()) }), env: { DB: o.DB, BOARD_WEBHOOK_SECRET: SECRET }, t: T0 });
  assert.equal(r3.status, 401);
  // a signature over the raw body alone (the old contract) does not pass
  const bodyOnly = await send(o, payload(), { sig: `sha256=${await hmacSha256Hex(SECRET, JSON.stringify(payload()))}` });
  assert.equal(bodyOnly.status, 401);
  // through the mounted route too
  const viaFetch = await worker.fetch(await signedReq(payload(), { sig: 'sha256=00' }), { DB: o.DB, BOARD_WEBHOOK_SECRET: SECRET, HARNESS_SECRET: 'h-fixture' });
  assert.equal(viaFetch.status, 401);
  assert.deepEqual(rows(o), { wakes: 0, deliveries: 0 });
});

test('B2 a valid delivery writes exactly one wake row that wake-loop key_add accepts', async (t) => {
  const o = await fresh(t); if (!o) return;
  const r = await send(o, payload());
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.duplicate, false);
  const w = o.db.prepare('SELECT repo, kind, key, event, minute, at FROM wakes').all();
  assert.equal(w.length, 1);
  assert.deepEqual([w[0].repo, w[0].kind, w[0].key, w[0].event, w[0].minute, w[0].at], [REPO, 'issue', 'TK-77', 'board.status', '2026-11-27T12:00:00Z', T0]);
  assert.match(w[0].key, KEY_ADD_RE);
  const d = o.db.prepare('SELECT vendor, delivery_id FROM webhook_deliveries').all();
  assert.deepEqual(d.map((x) => [x.vendor, x.delivery_id]), [['board', 'dlv-fixture-1']]);
  // every listed change is a wake
  for (const [i, change] of ['created', 'comment', 'verdict', 'archive', 'deps'].entries()) {
    const ri = await send(o, payload({ change, ticket_key: `TK-${100 + i}` }), { delivery: `dlv-fixture-c${i}` });
    assert.equal(ri.status, 200, change);
  }
  assert.equal(rows(o).wakes, 6);
});

test('B3 a redelivery of the same X-Board-Delivery in the next minute writes no second wake', async (t) => {
  const o = await fresh(t); if (!o) return;
  assert.equal((await send(o, payload())).status, 200);
  const again = await send(o, payload({ sent_at: T1 }), {}, T1);
  assert.equal(again.status, 200);
  assert.equal(again.body.duplicate, true);
  assert.deepEqual(rows(o), { wakes: 1, deliveries: 1 });
  // a NEW delivery id in the next minute is a new wake
  const other = await send(o, payload({ sent_at: T1 }), { delivery: 'dlv-fixture-2' }, T1);
  assert.deepEqual([other.status, other.body.duplicate], [200, false]);
  assert.equal(rows(o).wakes, 2);
});

test('B4 an unset secret is 503', async (t) => {
  const o = await fresh(t); if (!o) return;
  const r = await send(o, payload(), {}, T0, { BOARD_WEBHOOK_SECRET: '' });
  assert.equal(r.status, 503);
  assert.deepEqual(rows(o), { wakes: 0, deliveries: 0 });
});

test('B5 a stale or unparseable sent_at is 401; the window is webhook.board.max_age_s', async (t) => {
  const o = await fresh(t); if (!o) return;
  for (const sent_at of ['2026-11-27T11:54:00Z', '2026-11-27T12:06:00Z', 'yesterday', '', undefined, 5]) {
    const r = await send(o, payload({ sent_at }));
    assert.equal(r.status, 401, String(sent_at));
  }
  assert.deepEqual(rows(o), { wakes: 0, deliveries: 0 });
  // 299 s old is inside the seeded 300 s window
  const inside = await send(o, payload({ sent_at: '2026-11-27T11:55:11Z' }));
  assert.equal(inside.status, 200);
  // the row narrows the window
  o.db.prepare("UPDATE settings SET value = '60' WHERE key = 'webhook.board.max_age_s'").run();
  const narrow = await send(o, payload({ sent_at: '2026-11-27T11:58:00Z' }), { delivery: 'dlv-fixture-n' });
  assert.equal(narrow.status, 401);
});

test('B6 actor_kind agent is 202 own output; no route row is 202 unrouted; both write nothing', async (t) => {
  const o = await fresh(t); if (!o) return;
  for (const actor_kind of ['agent', 'system', undefined, 'Human']) {
    const r = await send(o, payload({ actor_kind }));
    assert.deepEqual([r.status, r.body.ignored], [202, 'own output'], String(actor_kind));
  }
  const u = await send(o, payload({ board: 'nobody' }));
  assert.deepEqual([u.status, u.body.ignored], [202, 'unrouted']);
  assert.deepEqual(rows(o), { wakes: 0, deliveries: 0 });
});

test('B7 an oversize body is 413', async (t) => {
  const o = await fresh(t); if (!o) return;
  const big = JSON.stringify(payload({ pad: 'x'.repeat(5242880) }));
  const r = await send(o, big);
  assert.equal(r.status, 413);
  assert.deepEqual(rows(o), { wakes: 0, deliveries: 0 });
});

test('B8 a GET is 405 through the mounted route', async (t) => {
  const o = await fresh(t); if (!o) return;
  const res = await worker.fetch(new Request('https://jobs.test/webhooks/board'), { DB: o.DB, BOARD_WEBHOOK_SECRET: SECRET });
  assert.equal(res.status, 405);
});

test('B9 ignored changes, bad keys and a bad delivery header write nothing', async (t) => {
  const o = await fresh(t); if (!o) return;
  for (const change of ['deleted', 'Status', undefined, '']) {
    const r = await send(o, payload({ change }));
    assert.equal(r.status, 202, String(change));
  }
  for (const body of ['[1,2]', 'not json', 'null', '"x"']) assert.equal((await send(o, body)).status, 202, body);
  for (const over of [{ board: 'project-3 Board' }, { board: '' }, { ticket_key: 'FR#77' }, { ticket_key: 'FR 77' }, { ticket_key: 'x'.repeat(49) }, { ticket_key: 77 }]) {
    const r = await send(o, payload(over));
    assert.equal(r.status, 400, JSON.stringify(over));
  }
  for (const delivery of [null, '', 'has space', 'x'.repeat(129)]) {
    const r = await send(o, payload(), { delivery });
    assert.equal(r.status, 400, String(delivery));
  }
  assert.deepEqual(rows(o), { wakes: 0, deliveries: 0 });
});
