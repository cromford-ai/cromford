// BH-8920: every hot read of the hosted board's members, sessions and invites
// uses its named index at volume (the iron law on indexes, BH-6730). Seeded:
// 5,000 members over 50 projects, 20,000 sessions, 10,000 invites. The SQL is
// the exported constants of src/lib/hosted-board.js (the strings the member
// routes run) and the retention rules of
// src/routes/retention.d/bh-8920-hosted-board-members.js.
//   X1 PRAGMA table_info lists every ticket column of hosted_board_members
//   X2 MEMBER_SESSION_SQL: SEARCH on both primary keys, no SCAN
//   X3 the members list uses idx_hosted_board_members_list and needs no sort
//   X4 the invite dedup uses ux_hosted_board_members_email; member by id the PK
//   X5 the pending invites of a page use idx_hosted_board_invites_member; so do
//      supersede and revoke; the session revoke uses idx_hosted_board_sessions_member
//   X6 both retention id reads use their index
// Each asserts no SCAN of a member table (aliases included).
import test from 'node:test';
import assert from 'node:assert/strict';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { plan } from './lib/d1-volume.bh-6727.js';
import * as HB from '../src/lib/hosted-board.js';
import RETENTION from '../src/routes/retention.d/bh-8920-hosted-board-members.js';

const MEMBERS = 5000;
const SESSIONS = 20000;
const INVITES = 10000;
const PROJECTS = 50;
const AT = (i) => new Date(Date.UTC(2026, 10, 1) + i * 60e3).toISOString().replace(/\.\d{3}Z$/, 'Z');

let seededDb = null;
async function seeded(t) {
  if (seededDb) return seededDb;
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  const { db } = o;
  db.exec('BEGIN');
  const m = db.prepare(`INSERT INTO hosted_board_members (id, project, kind, email, display_name, role, invited_by,
    invited_at, accepted_at, revoked_at, updated_at) VALUES (?,?,?,?,?,?,?,?,?,?,?)`);
  const ROLES = ['owner', 'member', 'viewer', 'member', 'viewer'];
  for (let i = 0; i < MEMBERS; i++) {
    const agent = i % 25 === 0;
    m.run(`m${i}`, `p${i % PROJECTS}`, agent ? 'agent' : 'person', agent ? null : `u${i}@example.test`, `User ${i}`,
      ROLES[i % 5], 'operator', AT(i), i % 3 ? AT(i + 1) : null, i % 17 === 0 ? AT(i + 2) : null, AT(i));
  }
  const s = db.prepare(`INSERT INTO hosted_board_sessions (token_hash, id, project, member_id, created_at, expires_at, revoked_at)
    VALUES (?,?,?,?,?,?,?)`);
  for (let i = 0; i < SESSIONS; i++) {
    const mi = i % MEMBERS;
    s.run(`h${i}`, `s${i}`, `p${mi % PROJECTS}`, `m${mi}`, AT(i), AT(i + 43200), i % 11 === 0 ? AT(i + 5) : null);
  }
  const inv = db.prepare(`INSERT INTO hosted_board_invites (id, project, member_id, role, invited_by, created_at, expires_at,
    accepted_at, session_id, revoked_at, mail_status) VALUES (?,?,?,?,?,?,?,?,?,?,?)`);
  for (let i = 0; i < INVITES; i++) {
    const mi = i % MEMBERS;
    const accepted = i % 2 === 0;
    inv.run(`i${i}`, `p${mi % PROJECTS}`, `m${mi}`, ROLES[i % 5], 'operator', AT(i), AT(i + 10080),
      accepted ? AT(i + 60) : null, accepted ? `s${i}` : null, i % 13 === 0 ? AT(i + 1) : null, 'sent');
  }
  db.exec('COMMIT');
  db.exec('ANALYZE');
  seededDb = o;
  return o;
}

const uses = (lines, idx) => lines.some((l) => l.includes(idx));
// A SCAN of anything but the json_each table function is a full scan here.
const scans = (lines) => lines.filter((l) => /^SCAN /.test(l) && !/^SCAN json_each\b/.test(l));
const pk = (table) => new RegExp(`sqlite_autoindex_${table}_1|USING PRIMARY KEY`);

test('X1 hosted_board_members has every column the ticket names', async (t) => {
  const o = await seeded(t); if (!o) return;
  const cols = o.db.prepare('PRAGMA table_info(hosted_board_members)').all().map((r) => r.name);
  for (const c of ['project', 'id', 'kind', 'email', 'display_name', 'role', 'invited_at', 'accepted_at', 'revoked_at']) {
    assert.ok(cols.includes(c), `missing column ${c}: ${cols.join(',')}`);
  }
  const counts = ['hosted_board_members', 'hosted_board_sessions', 'hosted_board_invites']
    .map((tb) => o.db.prepare(`SELECT COUNT(*) n FROM ${tb}`).get().n);
  assert.deepEqual(counts, [MEMBERS, SESSIONS, INVITES]);
});

test('X2 MEMBER_SESSION_SQL searches both primary keys, no SCAN', async (t) => {
  const o = await seeded(t); if (!o) return;
  const lines = plan(o.db, HB.MEMBER_SESSION_SQL, 'h42', 'p42', AT(100));
  assert.ok(lines.some((l) => /^SEARCH s\b/.test(l) && pk('hosted_board_sessions').test(l)), lines.join(' | '));
  assert.ok(lines.some((l) => /^SEARCH m\b/.test(l) && pk('hosted_board_members').test(l)), lines.join(' | '));
  assert.deepEqual(scans(lines), []);
  // The live row answers; the wrong project (tenant) answers 0 rows.
  const row = o.db.prepare(HB.MEMBER_SESSION_SQL).get('h42', 'p42', AT(100));
  assert.equal(row && row.member_id, 'm42');
  assert.equal(o.db.prepare(HB.MEMBER_SESSION_SQL).all('h42', 'p43', AT(100)).length, 0);
});

test('X3 the members list uses idx_hosted_board_members_list and needs no sort', async (t) => {
  const o = await seeded(t); if (!o) return;
  const lines = plan(o.db, HB.MEMBERS_LIST_SQL, 'p7', 501);
  assert.ok(uses(lines, 'idx_hosted_board_members_list'), lines.join(' | '));
  assert.ok(!lines.some((l) => /TEMP B-TREE/.test(l)), `the list must not sort: ${lines.join(' | ')}`);
  assert.deepEqual(scans(lines), []);
});

test('X4 the invite dedup uses ux_hosted_board_members_email; member by id uses the primary key', async (t) => {
  const o = await seeded(t); if (!o) return;
  const dedup = plan(o.db, HB.MEMBER_BY_EMAIL_SQL, 'p7', 'u7@example.test');
  assert.ok(uses(dedup, 'ux_hosted_board_members_email'), dedup.join(' | '));
  assert.deepEqual(scans(dedup), []);
  const byId = plan(o.db, HB.MEMBER_BY_ID_SQL, 'm7', 'p7');
  assert.ok(byId.some((l) => pk('hosted_board_members').test(l)), byId.join(' | '));
  assert.deepEqual(scans(byId), []);
});

test('X5 pending invites, supersede and both revokes use their member index', async (t) => {
  const o = await seeded(t); if (!o) return;
  const page = plan(o.db, HB.PENDING_INVITES_SQL, 'p7', JSON.stringify(['m7', 'm57', 'm107']));
  assert.ok(uses(page, 'idx_hosted_board_invites_member'), page.join(' | '));
  assert.deepEqual(scans(page), []);
  const sup = plan(o.db, HB.INVITES_REVOKE_SQL, 'p7', 'm7', AT(1));
  assert.ok(uses(sup, 'idx_hosted_board_invites_member'), sup.join(' | '));
  assert.deepEqual(scans(sup), []);
  for (const [sql, binds] of [
    [HB.REINVITE_SQL, ['i-new', 'p7', 'm7', 'viewer', 'operator', AT(1), AT(2), null, null, 'i7']],
    [HB.SUPERSEDE_SQL, ['p7', 'm7', AT(1), 'i-new']],
  ]) {
    const lines = plan(o.db, sql, ...binds);
    assert.ok(uses(lines, 'idx_hosted_board_invites_member'), lines.join(' | '));
    assert.deepEqual(scans(lines), []);
  }
  const ses = plan(o.db, HB.SESSIONS_REVOKE_SQL, 'p7', 'm7', AT(1));
  assert.ok(uses(ses, 'idx_hosted_board_sessions_member'), ses.join(' | '));
  assert.deepEqual(scans(ses), []);
  const inv = plan(o.db, HB.INVITE_BY_ID_SQL, 'i7', 'p7');
  assert.ok(inv.some((l) => pk('hosted_board_invites').test(l)), inv.join(' | '));
  assert.deepEqual(scans(inv), []);
});

test('X6 both retention id reads use their index', async (t) => {
  const o = await seeded(t); if (!o) return;
  const ses = RETENTION.find((r) => r.table === 'hosted_board_sessions');
  const inv = RETENTION.find((r) => r.table === 'hosted_board_invites');
  assert.ok(ses && inv, 'both rules exist');
  const a = plan(o.db, ses.ids, AT(50000), 500);
  assert.ok(uses(a, 'idx_hosted_board_sessions_expires'), a.join(' | '));
  assert.deepEqual(scans(a), []);
  const b = plan(o.db, inv.ids, AT(5000), 500);
  assert.ok(uses(b, 'idx_hosted_board_invites_created'), b.join(' | '));
  assert.deepEqual(scans(b), []);
});

// X7 (T4): the accept batch, the sign-out and the members list's second read
// are primary-key work; none scans a member table.
test('X7 the accept batch and the sign-out use the primary keys, no SCAN', async (t) => {
  const o = await seeded(t); if (!o) return;
  const cases = [
    [HB.ACCEPT_CLAIM_SQL, ['i7', 'p7', AT(1), 's-new'], 'hosted_board_invites'],
    [HB.ACCEPT_SESSION_SQL, ['h-new', 's-new', AT(1), AT(2), 'i7', 'p7'], 'hosted_board_invites'],
    [HB.ACCEPT_MEMBER_SQL, ['m7', 'p7', AT(1), 'h-new'], 'hosted_board_members'],
    [HB.ACCEPT_EVENT_SQL, ['p7', 'm7', '{}', AT(1), 'h-new'], 'hosted_board_sessions'],
    [HB.REINVITE_MEMBER_SQL, ['m7', 'p7', 'viewer', 'U', 'operator', AT(1), 'i-new'], 'hosted_board_members'],
    [HB.REINVITE_EVENT_SQL, ['p7', 'operator', '{}', AT(1), 'i-new'], 'hosted_board_invites'],
    [HB.SESSION_SIGN_OUT_SQL, ['h7', 'p7', AT(1)], 'hosted_board_sessions'],
  ];
  for (const [sql, binds, table] of cases) {
    const lines = plan(o.db, sql, ...binds);
    assert.ok(lines.some((l) => pk(table).test(l)), `${sql.slice(0, 40)}: ${lines.join(' | ')}`);
    assert.deepEqual(scans(lines), [], sql.slice(0, 40));
  }
});
