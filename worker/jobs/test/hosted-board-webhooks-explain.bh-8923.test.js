// BH-8923: every hot read of the hosted-board outgoing webhooks uses its
// named index at volume (the iron law on indexes, BH-6730). Seeded: 120,000
// deliveries over 50 projects (10% pending) and 1,000 subscriptions (20 per
// project). The SQL is the exported constants of
// src/lib/hosted-board-webhooks.js and the retention fragment, the same
// strings the worker runs.
//   E1 the due scan uses idx_hosted_board_deliveries_due (partial, pending
//      only), no SCAN hosted_board_deliveries, no temp b-tree for ORDER BY
//   E2 the delivery list and revoke's cancel use
//      idx_hosted_board_deliveries_webhook; the two subscription lists, the live
//      count and the fan-out join use idx_hosted_board_webhooks_project
//   E3 the retention ids read uses idx_hosted_board_deliveries_created
//   E4 the dead list uses idx_hosted_board_deliveries_dead, no sort; its confirm
//      goes by the PK
//   R1 the retention rule (POST /api/retention/run, the real worker) deletes a
//      31-day-old delivery and keeps a 29-day-old one
// Each EXPLAIN case asserts no `SCAN hosted_board_…` line.
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { plan, fullScans } from './lib/d1-volume.bh-6727.js';
import * as WH from '../src/lib/hosted-board-webhooks.js';
import RETENTION from '../src/routes/retention.d/bh-8923-hosted-board-deliveries.js';

const TABLES = ['hosted_board_deliveries', 'hosted_board_webhooks', 'hosted_board_events', 'hosted_board_tickets'];
const N = 120000;
const PROJECTS = 50;
const HOOKS = 1000;
const AT = (i) => new Date(Date.UTC(2026, 10, 1) + i * 20e3).toISOString().replace(/\.\d{3}Z$/, 'Z');

let seededDb = null;
async function seeded(t) {
  if (seededDb) return seededDb;
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  const { db } = o;
  db.exec('BEGIN');
  const hook = db.prepare(`INSERT INTO hosted_board_webhooks (id, project, url, events, secret, created_by, created_at, revoked_at)
    VALUES (?,?,?,?,?,?,?,?)`);
  for (let i = 0; i < HOOKS; i++) {
    hook.run(`w${i}`, `p${i % PROJECTS}`, `https://r${i}.example/hook`, i % 3 ? '["*"]' : '["moved"]', `s${i}`, 'op',
      AT(i), i % 10 === 9 ? AT(i + 5) : null);
  }
  const ev = db.prepare("INSERT INTO hosted_board_events (project, ticket_id, kind, actor, at) VALUES (?,?,'moved','system',?)");
  for (let i = 0; i < 2000; i++) ev.run(`p${i % PROJECTS}`, `t${i}`, AT(i));
  const dl = db.prepare(`INSERT INTO hosted_board_deliveries (id, project, webhook_id, event_id, kind, payload, status, attempts,
    next_at, created_at, updated_at, done_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)`);
  const DONE = ['delivered', 'delivered', 'delivered', 'dead', 'cancelled', 'failed', 'delivered', 'delivered', 'delivered'];
  for (let i = 0; i < N; i++) {
    const w = i % HOOKS;
    const pending = i % 10 === 0;
    dl.run(`w${w}:${i}`, `p${w % PROJECTS}`, `w${w}`, i, 'moved', '{}', pending ? 'pending' : DONE[i % 9],
      pending ? 0 : 1, AT(i + 60), AT(i), AT(i), pending ? null : AT(i + 1));
  }
  db.exec('COMMIT');
  db.exec('ANALYZE');
  seededDb = o;
  return o;
}

const uses = (lines, idx) => lines.some((l) => l.includes(idx));

test('E1 the due scan uses idx_hosted_board_deliveries_due, no SCAN, no sort', async (t) => {
  const o = await seeded(t); if (!o) return;
  assert.equal(o.db.prepare('SELECT COUNT(*) n FROM hosted_board_deliveries').get().n, N);
  assert.equal(o.db.prepare("SELECT COUNT(*) n FROM hosted_board_deliveries WHERE status = 'pending'").get().n, N / 10);
  const lines = plan(o.db, WH.DUE_SQL, AT(N / 2), 50);
  assert.ok(uses(lines, 'idx_hosted_board_deliveries_due'), lines.join(' | '));
  assert.ok(!lines.some((l) => /TEMP B-TREE/.test(l)), `the due scan must not sort the queue: ${lines.join(' | ')}`);
  assert.deepEqual(fullScans(lines, TABLES), []);
  // The read answers what it says: pending, due, oldest first, bounded.
  const rows = o.db.prepare(WH.DUE_SQL).all(AT(N / 2), 50);
  assert.equal(rows.length, 50);
  assert.ok(rows.every((r, i) => i === 0 || rows[i - 1].next_at <= r.next_at));
  assert.ok(rows.every((r) => r.url && r.secret), 'each due row carries its live subscription');
});

test('E2 the delivery list and the cancel use idx_hosted_board_deliveries_webhook; the hook reads use idx_hosted_board_webhooks_project', async (t) => {
  const o = await seeded(t); if (!o) return;
  const list = plan(o.db, WH.DELIVERIES_LIST_SQL, 'w7', 100);
  assert.ok(uses(list, 'idx_hosted_board_deliveries_webhook'), list.join(' | '));
  assert.ok(!list.some((l) => /TEMP B-TREE/.test(l)), list.join(' | '));
  assert.deepEqual(fullScans(list, TABLES), []);
  const cancel = plan(o.db, WH.CANCEL_PENDING_SQL, 'w7', AT(0));
  assert.ok(uses(cancel, 'idx_hosted_board_deliveries_webhook'), cancel.join(' | '));
  assert.deepEqual(fullScans(cancel, TABLES), []);
  for (const hooks of [plan(o.db, WH.WEBHOOKS_LIVE_LIST_SQL, 'p7'), plan(o.db, WH.WEBHOOKS_REVOKED_LIST_SQL, 'p7', 20)]) {
    assert.ok(uses(hooks, 'idx_hosted_board_webhooks_project'), hooks.join(' | '));
    assert.ok(!hooks.some((l) => /TEMP B-TREE/.test(l)), hooks.join(' | '));
    assert.deepEqual(fullScans(hooks, TABLES), []);
  }
  const live = plan(o.db, WH.WEBHOOKS_LIVE_COUNT_SQL, 'p7');
  assert.ok(uses(live, 'idx_hosted_board_webhooks_project'), live.join(' | '));
  assert.deepEqual(fullScans(live, TABLES), []);
  const fan = plan(o.db, WH.FANOUT_SQL, 'p7', AT(0));
  assert.ok(uses(fan, 'idx_hosted_board_webhooks_project'), fan.join(' | '));
  assert.deepEqual(fullScans(fan, TABLES), []);
});

test('E3 the retention ids read uses idx_hosted_board_deliveries_created', async (t) => {
  const o = await seeded(t); if (!o) return;
  const rule = RETENTION.find((r) => r.table === 'hosted_board_deliveries');
  assert.ok(rule, 'a retention rule names hosted_board_deliveries');
  assert.equal(rule.key, 'retention.hosted_board_deliveries.days');
  assert.equal(rule.def, 30);
  const lines = plan(o.db, rule.ids, AT(100), 500);
  assert.ok(uses(lines, 'idx_hosted_board_deliveries_created'), lines.join(' | '));
  assert.deepEqual(fullScans(lines, TABLES), []);
});

test('E4 the dead list uses idx_hosted_board_deliveries_dead; the confirm uses the PK', async (t) => {
  const o = await seeded(t); if (!o) return;
  const dead = plan(o.db, WH.DEAD_SQL, 50);
  assert.ok(uses(dead, 'idx_hosted_board_deliveries_dead'), dead.join(' | '));
  assert.ok(!dead.some((l) => /TEMP B-TREE/.test(l)), dead.join(' | '));
  assert.deepEqual(fullScans(dead.filter((l) => !l.includes('idx_hosted_board_deliveries_dead')), TABLES), []);
  const confirm = plan(o.db, WH.DEAD_ALERTED_SQL, AT(0), '["w3:3"]');
  assert.ok(uses(confirm, 'sqlite_autoindex_hosted_board_deliveries_1'), confirm.join(' | '));
  assert.deepEqual(fullScans(confirm, TABLES), []);
});

test('R1 the retention lane deletes a 31-day-old delivery and keeps a 29-day-old one', async (t) => {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return; }
  const { db, DB } = o;
  const NOW = Date.now();  // determinism: ok the single anchor; every seeded time is an offset from it
  const ago = (days) => new Date(NOW - days * 86400e3).toISOString().replace(/\.\d{3}Z$/, 'Z');
  // The seeded window is 30 days (the composed schema's settings row).
  assert.equal(db.prepare("SELECT value FROM settings WHERE key = 'retention.hosted_board_deliveries.days'").get()?.value, '30');
  db.prepare("INSERT INTO settings (key,value,note,actor,updated_at) VALUES ('retention.dry_run','0','','test',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value")
    .run(ago(0));
  const dl = db.prepare(`INSERT INTO hosted_board_deliveries (id, project, webhook_id, event_id, kind, payload, status, attempts,
    next_at, created_at, updated_at) VALUES (?, 'r1p', 'r1w', NULL, 'moved', '{}', 'delivered', 1, ?, ?, ?)`);
  dl.run('r1w:old', ago(31), ago(31), ago(31));
  dl.run('r1w:new', ago(29), ago(29), ago(29));
  const res = await worker.fetch(new Request('https://jobs.test/api/retention/run', {
    method: 'POST',
    headers: { authorization: 'Bearer test-secret', 'content-type': 'application/json' },
    body: '{}',
  }), { DB, HARNESS_SECRET: 'test-secret' });
  assert.equal(res.status, 200, await res.clone().text());
  const ids = db.prepare('SELECT id FROM hosted_board_deliveries ORDER BY id').all().map((r) => r.id);
  assert.deepEqual(ids, ['r1w:new']);
});
