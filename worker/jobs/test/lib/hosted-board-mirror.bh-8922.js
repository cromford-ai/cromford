// The shared frame of the BH-8922 worker suites: the REAL worker.fetch on
// node:sqlite with the composed jobs schema (d1-tx.bh-8918.js: a batch is one
// transaction), and the intake steps as the box lane calls them. No network.
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import worker from '../../src/index.js';
import { openDb } from './d1-sqlite.bh-1030.js';
import { d1tx } from './d1-tx.bh-8918.js';

export const SECRET = 'fixture-harness-secret-mirror';
export const sha = (s) => createHash('sha256').update(s).digest('hex');
const NOW = Date.now();  // determinism: ok the single anchor; every seeded time is an offset from it
export const at = (seconds) => new Date(NOW + seconds * 1000).toISOString().replace(/\.\d{3}Z$/, 'Z');
export const P = (p) => `/api/hosted-board/${p}`;
export const BOARD = (p) => `${P(p)}/boards/product-board/tickets`;

export async function fresh(t, hooks = {}) {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  return { db: o.db, env: { DB: d1tx(o.db, hooks), HARNESS_SECRET: SECRET } };
}

export async function call(E, method, path, { token, cookie, body, headers = {} } = {}) {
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

export function setting(E, key, value) {
  E.db.prepare(`INSERT INTO settings (key,value,note,actor,updated_at) VALUES (?,?,'','test',?)
    ON CONFLICT(key) DO UPDATE SET value=excluded.value`).run(key, String(value), at(0));
}

export const rows = (E, sql, ...b) => E.db.prepare(sql).all(...b).map((r) => ({ ...r }));
export const count = (E, table, project) => E.db.prepare(`SELECT COUNT(*) n FROM ${table} WHERE project=?`).get(project).n;
export const ticketRow = (E, project, ext) => rows(E, 'SELECT * FROM hosted_board_tickets WHERE project=? AND external_id=?', project, ext)[0];

// Every hosted-board table, wakes and settings, as text: "nothing was written"
// is this string before and after.
export function dump(E) {
  const names = rows(E, "SELECT name FROM sqlite_master WHERE type='table' AND (name LIKE 'hosted_board%' OR name IN ('wakes','settings')) ORDER BY name");
  return JSON.stringify(names.map(({ name }) => [name, rows(E, `SELECT * FROM ${name} ORDER BY rowid`)]));
}

export async function issue(E, project, keyPrefix, role = 'system') {
  const token = `tok-fixture-${role}-${project}`;
  const r = await call(E, 'POST', '/api/hosted-board-admin/setup', {
    token: SECRET,
    body: role === 'operator' ? { project: '*', tokenHash: sha(token), role } : { project, keyPrefix, tokenHash: sha(token), role },
  });
  assert.equal(r.status, 200, r.text);
  return token;
}

// A joined member with a live session. -> the credential for call().
export function seat(E, project, role) {
  const id = `m-${project}-${role}`;
  const value = sha(`fixture-cookie-${id}`);
  E.db.prepare(`INSERT INTO hosted_board_members (id, project, kind, email, display_name, role, invited_by, invited_at,
    accepted_at, updated_at) VALUES (?,?,'person',?,?,?,'owner',?,?,?)`)
    .run(id, project, `${id}@example.test`, `Pat ${role}`, role, at(-200), at(-100), at(-100));
  E.db.prepare(`INSERT INTO hosted_board_sessions (token_hash, id, project, member_id, created_at, expires_at)
    VALUES (?,?,?,?,?,?)`).run(sha(value), `s-${id}`, project, id, at(-100), at(86400));
  return { cookie: `hbm=${value}` };
}

// ── the lane's steps ────────────────────────────────────────────────────────
export const step = (E, project, name, body, token = SECRET) =>
  call(E, 'POST', `/api/hosted-board-intake/${project}/${name}`, { token, body });

// One begin that must take the lease. -> the 200 body.
export async function begin(E, project, { source = 'jira', keyPrefix = 'CROM', box = 'box-a' } = {}) {
  const r = await step(E, project, 'begin', { source, keyPrefix, box });
  assert.equal(r.status, 200, r.text);
  return r.body;
}

// A ticket as bin/lib/tracker.sh's tracker_read and the lane's status map give it.
export const tk = (externalId, over = {}) => ({
  externalId, title: `Title ${externalId}`, body: 'text', status: 'todo', externalStatus: 'To Do', waitingOn: null,
  triageVerdict: null, labels: ['ai-build'], url: `https://tracker.example/${externalId}`, updatedAt: at(-3600), ...over,
});
export const cm = (id, over = {}) => ({ id, author: 'Pat', body: `comment ${id}`, createdAt: at(-7200), internal: false, ...over });

export async function apply(E, project, lease, ticket, comments = [], more) {
  const r = await step(E, project, 'apply', { lease, ticket, comments, more });
  assert.equal(r.status, 200, r.text);
  return r.body;
}

// The mirror on, one whole tick over `list` ([ticket, comments] pairs), lease
// freed. -> the begin body.
export async function tick(E, project, list, opts = {}) {
  setting(E, `tracker_mirror.${project}`, '1');
  const b = await begin(E, project, opts);
  for (const [ticket, comments] of list) await apply(E, project, b.lease, ticket, comments);
  const e = await step(E, project, 'end', { lease: b.lease, ok: true, watermark: at(-3660) });
  assert.equal(e.status, 200, e.text);
  return b;
}
