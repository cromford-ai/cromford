// BH-8922 T2: the schema of the tracker intake (schema.d/*-bh-8922-hosted-board-intake.sql
// and src/lib/core.d/bh-8922-hosted-board-intake.js).
//   E1 the schema of main applies, then the new one on top of it, twice, and a
//      hosted ticket written in between stays
//   E2 a database without the added columns gets them, and both added indexes,
//      from ensureColumns; the unique indexes refuse a second copy of one
//      external id and leave hosted rows and other projects alone
//   E3 each read of the plan's Performance table uses its named index at 20,000
//      tickets, 80,000 comments and 20,000 writes, with no full scan
//   E4 the retention lane deletes an old done or failed write and keeps an old
//      open one
//   E5 one open move and one open turn per ticket; comments have no such limit
// The SQL is the exported constants of src/lib/hosted-board-intake.js.
import test from 'node:test';
import assert from 'node:assert/strict';
import { cpSync, mkdtempSync, readdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import worker from '../src/index.js';
import { openDb, d1 } from './lib/d1-sqlite.bh-1030.js';
import { composeSchema, jobsSchemaSql } from './lib/jobs-schema.js';
import { plan, fullScans } from './lib/d1-volume.bh-6727.js';
import { ensureColumns } from '../src/lib/core.js';
import { MAX_NUMBER_SQL } from '../src/lib/hosted-board.js';
import * as IN from '../src/lib/hosted-board-intake.js';
import RETENTION from '../src/routes/retention.d/bh-8922-hosted-board-tracker-writes.js';

const TABLES = ['hosted_board_tickets', 'hosted_board_comments', 'hosted_board_boards', 'hosted_board_tracker_writes', 'hosted_board_tokens'];
const TICKETS = 20000;
const PROJECTS = 5;
const AT = (i) => new Date(Date.UTC(2026, 0, 1) + i * 60e3).toISOString().replace(/\.\d{3}Z$/, 'Z');
const uses = (lines, idx) => lines.some((l) => new RegExp(`\\b${idx}\\b`).test(l));
const columns = (db, t) => db.prepare(`PRAGMA table_info(${t})`).all().map((r) => r.name);
const indexes = (db, t) => db.prepare(`PRAGMA index_list(${t})`).all().map((r) => r.name);
async function widen(DB) {
  for (const t of ['hosted_board_boards', 'hosted_board_tickets', 'hosted_board_comments']) await ensureColumns({ DB }, t);
}

const TICKET_SQL = `INSERT INTO hosted_board_tickets (id, project, board_id, number, key, title, status, source, external_id,
  last_activity_at, created_at, updated_at) VALUES (?,?,'product-board',?,?,'t',?,?,?,?,?,?)`;
function ticket(db, { id, project = 'p1', number, source = 'jira', ext = null, status = 'todo', at = AT(0) }) {
  db.prepare(TICKET_SQL).run(id, project, number, `K-${project}-${number}`, status, source, ext, at, at, at);
}
const COMMENT_SQL = `INSERT INTO hosted_board_comments (id, project, ticket_id, author_kind, author_id, body, created_at, source, external_id)
  VALUES (?,?,?,'person','a','b',?,?,?)`;
const WRITE_SQL = `INSERT INTO hosted_board_tracker_writes (id, project, ticket_id, source, external_id, verb, payload, actor_id,
  actor_name, status, created_at) VALUES (?,?,?,'jira','X-1',?,'{}','op','Op',?,?)`;

let seededDb = null;
async function seeded(t) {
  if (seededDb) return seededDb;
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  const { db, DB } = o;
  await widen(DB);
  db.exec('BEGIN');
  const tk = db.prepare(TICKET_SQL);
  const cm = db.prepare(COMMENT_SQL);
  const wr = db.prepare(WRITE_SQL);
  for (let i = 0; i < PROJECTS; i++) {
    db.prepare("INSERT INTO hosted_board_boards (project, id, name, key_prefix, created_at) VALUES (?, 'product-board', 'B', 'K', ?)").run(`p${i}`, AT(0));
    db.prepare(`INSERT INTO hosted_board_tokens (token_hash, token_id, project, role, actor_name, created_at)
      VALUES (?,?,?,'system','Lane',?)`).run(`h${i}`, `h${i}`, `p${i}`, AT(0));
  }
  for (let i = 0; i < TICKETS; i++) {
    const p = `p${i % PROJECTS}`;
    // 19 of 20 tickets are finished, as on a tracker a year old.
    tk.run(`t${i}`, p, i, `K-${i}`, i % 20 === 0 ? 'todo' : 'done', 'jira', `X-${i}`, AT(i), AT(i), AT(i));
    for (let c = 0; c < 4; c++) cm.run(`c${i}-${c}`, p, `t${i}`, AT(i + c), 'jira', `${i}-${c}`);
    wr.run(`w${i}`, p, `t${i}`, 'comment', i % 100 === 0 ? 'pending' : 'done', AT(i));
  }
  db.prepare('UPDATE hosted_board_tickets SET external_read_at = updated_at').run();
  db.exec('COMMIT');
  db.exec('ANALYZE');
  seededDb = o;
  return o;
}

test('E1 the new schema applies on top of the schema of main, twice, and keeps a hosted ticket', async (t) => {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return; }
  const { DatabaseSync } = await import('node:sqlite');
  const src = fileURLToPath(new URL('../schema.d/', import.meta.url));
  const dir = mkdtempSync(join(tmpdir(), 'bh8922-schema-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const mine = readdirSync(src).filter((n) => /-bh-8922-/.test(n));
  assert.equal(mine.length, 1, `one new fragment: ${mine}`);
  for (const n of readdirSync(src)) if (!mine.includes(n)) cpSync(join(src, n), join(dir, n));
  const db = new DatabaseSync(':memory:');
  db.exec(composeSchema(dir));
  assert.ok(!indexes(db, 'hosted_board_tickets').includes('ux_hosted_board_tickets_external'), 'the base has no new index');
  ticket(db, { id: 'h1', number: 1, source: 'hosted' });
  ticket(db, { id: 'h2', number: 2, source: 'hosted' });
  db.exec(jobsSchemaSql());
  db.exec(jobsSchemaSql());
  await widen(d1(db));
  assert.ok(indexes(db, 'hosted_board_tickets').includes('ux_hosted_board_tickets_external'));
  assert.equal(db.prepare('SELECT COUNT(*) n FROM hosted_board_tickets').get().n, 2);
  assert.equal(db.prepare('SELECT COUNT(*) n FROM hosted_board_tracker_writes').get().n, 0);
});

test('E2 ensureColumns adds the columns and indexes; one external id has one row per project and source', async (t) => {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return; }
  const { db, DB } = o;
  assert.ok(!columns(db, 'hosted_board_comments').includes('external_id'), 'the composed schema has no added column');
  db.prepare("INSERT INTO hosted_board_boards (project, id, name, key_prefix, created_at) VALUES ('p1','product-board','B','K',?)").run(AT(0));
  await widen(DB);
  for (const [table, want] of [
    ['hosted_board_comments', ['source', 'external_id']],
    ['hosted_board_tickets', ['external_status', 'external_read_at']],
    ['hosted_board_boards', ['mirror_source', 'mirror_lease_id', 'mirror_lease_until', 'mirror_watermark', 'mirror_ok_at', 'mirror_error', 'mirror_fail_count']],
  ]) {
    const have = columns(db, table);
    for (const c of want) assert.ok(have.includes(c), `${table}.${c}`);
  }
  assert.equal(db.prepare('SELECT mirror_fail_count n FROM hosted_board_boards').get().n, 0, 'an old board row counts 0 failures');
  assert.ok(indexes(db, 'hosted_board_comments').includes('ux_hosted_board_comments_external'));
  assert.ok(indexes(db, 'hosted_board_tickets').includes('idx_hosted_board_tickets_external_read'));

  ticket(db, { id: 'a', number: 1, ext: 'X-1' });
  assert.throws(() => ticket(db, { id: 'b', number: 2, ext: 'X-1' }), /UNIQUE/);
  ticket(db, { id: 'c', number: 3, ext: 'X-1', source: 'linear' });
  ticket(db, { id: 'd', project: 'p2', number: 1, ext: 'X-1' });
  const c = db.prepare(COMMENT_SQL);
  c.run('c1', 'p1', 'a', AT(0), 'jira', '900');
  assert.throws(() => c.run('c2', 'p1', 'a', AT(0), 'jira', '900'), /UNIQUE/);
  c.run('c3', 'p2', 'd', AT(0), 'jira', '900');
  c.run('c4', 'p1', 'a', AT(0), null, null);
  c.run('c5', 'p1', 'a', AT(0), null, null);
});

test('E3 each read uses its named index at 20,000 tickets, with no full scan', async (t) => {
  const o = await seeded(t); if (!o) return;
  const { db } = o;
  const cases = [
    ['tickets by external id', 'ux_hosted_board_tickets_external', IN.TICKETS_BY_EXTERNAL_SQL, ['p1', 'jira', '["X-1","X-6"]']],
    ['stale open tickets', 'idx_hosted_board_tickets_external_read', IN.STALE_TICKETS_SQL, ['p0', 'jira', AT(9000), 10]],
    ['the oldest read', 'idx_hosted_board_tickets_external_read', IN.OLDEST_READ_SQL, ['p0', 'jira']],
    ['comments by external id', 'ux_hosted_board_comments_external', IN.COMMENTS_BY_EXTERNAL_SQL, ['p1', 'jira', '["1-0","1-1"]']],
    ['comment count of one ticket', 'idx_hosted_board_comments_ticket', IN.COMMENT_COUNT_SQL, ['p1', 't1']],
    ['open writes of a project', 'idx_hosted_board_tracker_writes_open', IN.OPEN_WRITES_SQL, ['p0']],
    ['writes of one ticket', 'idx_hosted_board_tracker_writes_ticket', IN.TICKET_WRITES_SQL, ['p1', 't1', 10]],
    ['open writes, counted', 'idx_hosted_board_tracker_writes_open', IN.OPEN_WRITES_COUNT_SQL, ['p0']],
    ['lowest number', 'ux_hosted_board_tickets_number', IN.MIN_NUMBER_SQL, ['p1', 'product-board']],
    ['live lane token', 'ux_hosted_board_tokens_id', IN.LANE_TOKEN_SQL, ['p1']],
    ['adopted before', 'ux_hosted_board_tickets_external', IN.ADOPTED_SQL, ['p1']],
    ['highest number', 'ux_hosted_board_tickets_number', MAX_NUMBER_SQL, ['p1', 'product-board']],
  ];
  for (const [name, idx, sql, binds] of cases) {
    const lines = plan(db, sql, ...binds);
    t.diagnostic(`${name}: ${lines.join(' | ')}`);
    assert.ok(uses(lines, idx), `${name}: ${lines.join(' | ')}`);
    assert.ok(!lines.some((l) => /TEMP B-TREE/.test(l)), `${name} sorts: ${lines.join(' | ')}`);
    assert.deepEqual(fullScans(lines, [...TABLES, 'a']), [], name);
    assert.ok(db.prepare(sql).all(...binds).length > 0, `${name} answers rows on the seed`);
  }
  // The writes of one tick: each finds its rows by index, for one ticket. An
  // adopt reads the tickets of one project.
  const adopt = ['p1', 'product-board', 'jira', AT(0)];
  const tick = ['p1', 'product-board', 'lease', AT(0)];
  const page = '[{"n":"n1","x":"1-0","a":"a","b":"b","i":0,"c":"2026-01-01T00:00:00Z"}]';
  const fields = ['t', null, 'todo', null, 'team', null, '[]', null, null];
  const writes = [
    ['take the lease', ['ux_hosted_board_boards_key', 'hosted_board_tickets', 'ux_hosted_board_tickets_external'], IN.LEASE_CLAIM_SQL, ['p1', 'product-board', 'jira', 'l', AT(1), AT(0)]],
    ['insert a ticket', ['ux_hosted_board_tickets_number'], IN.TICKET_INSERT_SQL, [...tick, 'jira', 'X-1', 'id', 'X-1', null, ...fields, AT(0)]],
    ['update a ticket', ['ux_hosted_board_tickets_external'], IN.TICKET_UPDATE_SQL, [...tick, 'jira', 'X-1', ...fields]],
    ['insert comments', ['ux_hosted_board_tickets_external'], IN.COMMENTS_INSERT_SQL, [...tick, 'jira', 'X-1', page]],
    ['update comments', ['ux_hosted_board_comments_external'], IN.COMMENTS_UPDATE_SQL, [...tick, 'jira', page]],
    ['count and read time', ['ux_hosted_board_tickets_external', 'idx_hosted_board_comments_ticket'], IN.TICKET_READ_SQL, [...tick, 'jira', 'X-1', 0]],
    ['adopt: the board', ['ux_hosted_board_boards_key', 'idx_hosted_board_tracker_writes_open'], IN.ADOPT_CLAIM_SQL, adopt],
    ['adopt: the tickets', ['ux_hosted_board_tickets_external', 'idx_hosted_board_tracker_writes_open'], IN.ADOPT_TICKETS_SQL, adopt],
    ['adopt: the event', ['ux_hosted_board_boards_key', 'idx_hosted_board_tracker_writes_open'], IN.ADOPT_EVENT_SQL, [...adopt, 'operator']],
    ['adopt: the switch', ['ux_hosted_board_boards_key', 'idx_hosted_board_tracker_writes_open'], IN.ADOPT_SWITCH_SQL, [...adopt, 'operator']],
    ['step a write', ['sqlite_autoindex_hosted_board_tracker_writes_1'], IN.WRITE_STEP_SQL, [...tick, 'w1', 'sending', null, '["pending"]']],
  ];
  for (const [name, idx, sql, binds] of writes) {
    const lines = plan(db, sql, ...binds);
    t.diagnostic(`${name}: ${lines.join(' | ')}`);
    for (const i of idx) assert.ok(uses(lines, i) || lines.some((l) => l.includes(`SEARCH k USING`) && i === 'hosted_board_tickets'), `${name} ${i}: ${lines.join(' | ')}`);
    assert.deepEqual(fullScans(lines, [...TABLES, 'a', 'k', 'b', 'c', 'w']), [], name);
  }
  const stale = db.prepare(IN.STALE_TICKETS_SQL).all('p0', 'jira', AT(9000), 10).map((r) => r.external_id);
  assert.deepEqual(stale, ['X-0', 'X-20', 'X-40', 'X-60', 'X-80', 'X-100', 'X-120', 'X-140', 'X-160', 'X-180'], 'open, oldest read first, bounded');
  const open = db.prepare(IN.OPEN_WRITES_SQL).all('p0');
  assert.equal(open.length, TICKETS / 100);
  assert.deepEqual(open.slice(0, 2).map((r) => r.id), ['w0', 'w100'], 'oldest first');
  const rule = RETENTION.find((r) => r.table === 'hosted_board_tracker_writes');
  const lines = plan(db, rule.ids, AT(100), 500);
  t.diagnostic(`retention ids: ${lines.join(' | ')}`);
  assert.ok(uses(lines, 'idx_hosted_board_tracker_writes_created'), lines.join(' | '));
  assert.deepEqual(fullScans(lines, TABLES), []);
});

test('E4 the retention lane deletes an old finished write and keeps an old open one', async (t) => {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return; }
  const { db, DB } = o;
  const NOW = Date.now();  // determinism: ok the single anchor; every seeded time is an offset from it
  const ago = (days) => new Date(NOW - days * 86400e3).toISOString().replace(/\.\d{3}Z$/, 'Z');
  const [rule] = RETENTION;
  assert.equal(rule.key, 'retention.hosted_board_tracker_writes.days');
  assert.equal(rule.def, 90);
  assert.equal(db.prepare('SELECT value FROM settings WHERE key = ?').get(rule.key)?.value, '90');
  db.prepare("INSERT INTO settings (key,value,note,actor,updated_at) VALUES ('retention.dry_run','0','','test',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value")
    .run(ago(0));
  const w = db.prepare(WRITE_SQL);
  for (const s of ['done', 'failed', 'pending', 'sending', 'sent']) w.run(`old-${s}`, 'p1', `t-${s}`, 'comment', s, ago(91));
  w.run('new-done', 'p1', 't-new', 'comment', 'done', ago(89));
  const res = await worker.fetch(new Request('https://jobs.test/api/retention/run', {
    method: 'POST',
    headers: { authorization: 'Bearer test-secret', 'content-type': 'application/json' },
    body: '{}',
  }), { DB, HARNESS_SECRET: 'test-secret' });
  assert.equal(res.status, 200, await res.clone().text());
  const ids = db.prepare('SELECT id FROM hosted_board_tracker_writes ORDER BY id').all().map((r) => r.id);
  assert.deepEqual(ids, ['new-done', 'old-pending', 'old-sending', 'old-sent']);
});

test('E5 a ticket has one open move and one open turn; comments have no limit', async (t) => {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return; }
  const w = o.db.prepare(WRITE_SQL);
  w.run('m1', 'p1', 't1', 'move', 'pending', AT(0));
  assert.throws(() => w.run('m2', 'p1', 't1', 'move', 'sending', AT(1)), /UNIQUE/);
  w.run('u1', 'p1', 't1', 'turn', 'sent', AT(1));
  w.run('c1', 'p1', 't1', 'comment', 'pending', AT(1));
  w.run('c2', 'p1', 't1', 'comment', 'pending', AT(1));
  w.run('m3', 'p1', 't2', 'move', 'pending', AT(1));
  o.db.prepare("UPDATE hosted_board_tracker_writes SET status='done' WHERE id='m1'").run();
  w.run('m4', 'p1', 't1', 'move', 'pending', AT(2));
});
