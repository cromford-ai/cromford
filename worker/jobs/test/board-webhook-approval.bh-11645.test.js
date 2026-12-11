// BH-11645: POST /webhooks/board accepts change "approval.decided" (BH-9887
// scope 3, the board's notify call). That change writes a wake row of kind
// `client-approval` (key = ticket_key, event board.approval.decided), which
// the hub's wake loop hands to bin/client-approval-notify.sh. Every other
// check of the receiver stays (BH-10421). The node:sqlite D1 shim and the
// signing helper are the shape of board-webhook.bh-10421.test.js, copied.
//
//   A1  approval.decided, human, good signature, route row -> 200, ONE wakes
//       row [repo, client-approval, TK-77, board.approval.decided, minute];
//       response wake.kind client-approval
//   A2  the same delivery id again -> 200 duplicate:true, still 1 row
//   A3  change comment on the same ticket in the same minute -> a second row
//       of kind issue (the kinds do not collide on idx_wakes_dedupe)
//   A4  approval.Decided, approval, approval.requested, "approval.decided "
//       -> 202 ignored, 0 rows
//   A5  actor_kind agent with approval.decided -> 202 own output, 0 rows
//   A6  bad signature -> 401, 0 rows
//   A7  no route row -> 202 unrouted, 0 rows
// No test here makes a network call.
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { hmacSha256Hex } from '../src/lib/core.js';
import { routes } from '../src/routes/board-webhooks.js';

const SECRET = 'board-webhook-secret-fixture-11645';
const T0 = '2026-12-10T12:00:10Z';
const T0b = '2026-12-10T12:00:40Z';          // the same minute
const REPO = 'example-org/project-3';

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
const payload = (over = {}) => ({ board: 'project-3', ticket_key: 'TK-77', change: 'approval.decided', sent_at: T0, actor_kind: 'human', ...over });
async function signedReq(body, { sig, delivery = 'dlv-approval-1', secret = SECRET } = {}) {
  const raw = typeof body === 'string' ? body : JSON.stringify(body);
  const headers = { 'content-type': 'application/json', 'x-board-delivery': delivery };
  headers['x-board-signature'] = sig === undefined ? `sha256=${await hmacSha256Hex(secret, `${delivery}.${raw}`)}` : sig;
  return new Request('https://jobs.test/webhooks/board', { method: 'POST', headers, body: raw });
}
async function send(o, body, opts = {}, t = T0) {
  const req = await signedReq(body, opts);
  const res = await handler({ req, env: { DB: o.DB, BOARD_WEBHOOK_SECRET: SECRET }, url: new URL(req.url), path: '/webhooks/board', t });
  return { status: res.status, body: await res.json().catch(() => null) };
}
const wakeRows = (o) => o.db.prepare('SELECT repo, kind, key, event, minute FROM wakes ORDER BY id').all()
  .map((w) => [w.repo, w.kind, w.key, w.event, w.minute]);

test('A1 approval.decided writes ONE client-approval wake row', async (t) => {
  const o = await fresh(t); if (!o) return;
  const r = await send(o, payload());
  assert.equal(r.status, 200, JSON.stringify(r.body));
  assert.equal(r.body.duplicate, false);
  assert.equal(r.body.wake.kind, 'client-approval');
  assert.equal(r.body.wake.event, 'board.approval.decided');
  assert.deepEqual(wakeRows(o), [[REPO, 'client-approval', 'TK-77', 'board.approval.decided', '2026-12-10T12:00:00Z']]);
});

test('A2 the same delivery id again is a duplicate and writes no second row', async (t) => {
  const o = await fresh(t); if (!o) return;
  assert.equal((await send(o, payload())).status, 200);
  const again = await send(o, payload({ sent_at: T0b }), {}, T0b);
  assert.equal(again.status, 200);
  assert.equal(again.body.duplicate, true);
  assert.equal(wakeRows(o).length, 1);
});

test('A3 a comment on the same ticket in the same minute is a second row of kind issue', async (t) => {
  const o = await fresh(t); if (!o) return;
  assert.equal((await send(o, payload())).status, 200);
  const c = await send(o, payload({ change: 'comment', sent_at: T0b }), { delivery: 'dlv-comment-1' }, T0b);
  assert.equal(c.status, 200, JSON.stringify(c.body));
  assert.equal(c.body.duplicate, false);
  assert.equal(c.body.wake.kind, 'issue');
  assert.deepEqual(wakeRows(o), [
    [REPO, 'client-approval', 'TK-77', 'board.approval.decided', '2026-12-10T12:00:00Z'],
    [REPO, 'issue', 'TK-77', 'board.comment', '2026-12-10T12:00:00Z'],
  ]);
});

test('A4 near-miss change words are ignored and write nothing', async (t) => {
  const o = await fresh(t); if (!o) return;
  for (const [i, change] of ['approval.Decided', 'approval', 'approval.requested', 'approval.decided ', 'decided'].entries()) {
    const r = await send(o, payload({ change }), { delivery: `dlv-near-${i}` });
    assert.equal(r.status, 202, JSON.stringify(change));
    assert.equal(r.body.ignored, 'change', JSON.stringify(change));
  }
  assert.equal(wakeRows(o).length, 0);
});

test('A5 an agent actor is own output, 0 rows', async (t) => {
  const o = await fresh(t); if (!o) return;
  const r = await send(o, payload({ actor_kind: 'agent' }));
  assert.equal(r.status, 202);
  assert.equal(r.body.ignored, 'own output');
  assert.equal(wakeRows(o).length, 0);
});

test('A6 a bad signature is 401, 0 rows (also through worker.fetch)', async (t) => {
  const o = await fresh(t); if (!o) return;
  assert.equal((await send(o, payload(), { sig: 'sha256=deadbeef' })).status, 401);
  assert.equal((await send(o, payload(), { secret: 'other-secret' })).status, 401);
  const viaFetch = await worker.fetch(await signedReq(payload(), { sig: 'sha256=00' }), { DB: o.DB, BOARD_WEBHOOK_SECRET: SECRET, HARNESS_SECRET: 'h-fixture' });
  assert.equal(viaFetch.status, 401);
  assert.equal(wakeRows(o).length, 0);
});

test('A7 no route row is 202 unrouted, 0 rows', async (t) => {
  const o = await fresh(t, { route: false }); if (!o) return;
  const r = await send(o, payload());
  assert.equal(r.status, 202);
  assert.equal(r.body.ignored, 'unrouted');
  assert.equal(wakeRows(o).length, 0);
});
