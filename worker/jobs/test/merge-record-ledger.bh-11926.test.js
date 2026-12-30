// BH-11926: the ledger reads of the merge record use an index at volume, and
// the two new kinds may move to the archive.
//   L1 the pending list read (kind + status, newest first) and its next page
//   L2 the key read
//   L3 the report list (kind, newest first) uses kind + updated_at
//   L4 merge_record and merge_gate are movable kinds
//   L5 the settings fragment seeds shadow for this repo and no other mode row
import test from 'node:test';
import assert from 'node:assert/strict';
import { openDb, d1 } from './lib/d1-sqlite.bh-1030.js';
import { plan, fullScans, capturingD1 } from './lib/d1-volume.bh-6727.js';
import { ledgerKindClass, ledgerKindMovable } from '../src/lib/ledger-kind-class.js';
import { routes } from '../src/routes/ledger.js';

const ROWS = 20000;
const HEAD = 'c'.repeat(40);
const get = routes.find((r) => r[0] === 'GET' && r[1] === '/api/ledger')[2];

async function seeded(t) {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  const { db } = o;
  db.exec('BEGIN');
  const ins = db.prepare('INSERT INTO ledgers (kind,key,status,detail,created_at,updated_at) VALUES (?,?,?,?,?,?)');
  for (let i = 0; i < ROWS; i++) {
    const kind = ['merge_record', 'merge_gate', 'pr_state', 'merge'][i % 4];
    const at = new Date(Date.UTC(2026, 0, 1) + i * 60000).toISOString().replace('.000Z', 'Z');
    ins.run(kind, `example-org/cromford#${i}@${HEAD}`, i % 100 === 0 ? 'pending' : 'agree-merge', '{}', at, at);
  }
  db.exec('COMMIT');
  db.exec('ANALYZE');
  return o;
}

// The statements and binds the real route sends for one URL.
async function sent(db, query) {
  const log = [];
  const env = { DB: capturingD1(db, log) };
  const res = await get({ env, t: '2026-12-28T00:00:00Z', url: new URL(`https://x.test/api/ledger?${query}`), req: new Request('https://x.test/') });
  assert.equal(res.status, 200, query);
  const hit = log.find((l) => /FROM ledgers/.test(l.sql));
  assert.ok(hit, `no ledgers read for ${query}`);
  return { ...hit, body: await res.json() };
}

test('L1-L3 every read of the merge record uses an index on 20,000 rows', async (t) => {
  const o = await seeded(t); if (!o) return;
  const { db } = o;
  const cases = [
    ['kind=merge_record&status=pending&limit=200', /idx_ledgers_kind_status_updated/],
    [`kind=merge_record&status=pending&limit=200&before=2026-01-10T00:00:00Z&before_key=${encodeURIComponent(`a@${HEAD}`)}`, /idx_ledgers_kind_status_updated/],
    [`kind=merge_record&key=${encodeURIComponent(`example-org/cromford#0@${HEAD}`)}`, /sqlite_autoindex_ledgers_1|PRIMARY KEY/],
    ['kind=merge_record&limit=1000', /idx_ledgers_kind_updated/],
  ];
  for (const [q, index] of cases) {
    const s = await sent(db, q);
    const lines = plan(db, s.sql, ...s.binds);
    assert.deepEqual(fullScans(lines, ['ledgers']), [], `${q}: ${lines.join(' | ')}`);
    assert.ok(lines.some((l) => index.test(l)), `${q}: ${lines.join(' | ')}`);
    assert.ok((s.body.ledgers || [s.body.ledger]).length > 0, `${q} read no row`);
  }
});

test('L4 both kinds are audited and movable', () => {
  assert.equal(ledgerKindClass('merge_gate'), 'key');
  assert.equal(ledgerKindClass('merge_record'), 'list-only');
  assert.ok(ledgerKindMovable('merge_gate') && ledgerKindMovable('merge_record'));
});

test('L5 the seed is shadow, for one repo', async (t) => {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return; }
  const rows = o.db.prepare("SELECT key, value FROM settings WHERE key LIKE 'merge\\_record.mode%' ESCAPE '\\'").all().map((r) => `${r.key}=${r.value}`);
  assert.deepEqual(rows, ['merge_record.mode.example-org.cromford=shadow']);
});
