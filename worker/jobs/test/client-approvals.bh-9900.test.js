import test from 'node:test';
import assert from 'node:assert/strict';
import { DatabaseSync } from 'node:sqlite';
import { readFileSync } from 'node:fs';
import worker from '../src/index.js';
import { jobsSchemaSql } from './lib/jobs-schema.js';

// BH-9900: POST /api/client-approvals. The WORKER asks the product board for
// the client's approval of one PR head (GET {base}/approvals?prNumber=&headSha=)
// and writes a source=client-approval MERGE row only when the board's answer
// names the same PR, head and project. A box asserts nothing: every body field
// but repo, pr and head_sha is ignored, and POST /api/verdicts refuses the
// source. client-approval is not a standing source (V1-V3).
//
// The board is a fetch stub (globalThis.fetch is replaced per case, every call
// is recorded, and a call the case did not expect throws). No network.

const SECRET = 'test-secret';
const LEAD = 'lead-test-token';
const HUMAN = 'human-test-token';
const BOARD_TOKEN = 'board-test-token-9900';
const BASE = 'https://board.example/api/feature-board';
const SCHEMA = jobsSchemaSql();
const FX = JSON.parse(readFileSync(new URL('../../../tests/fixtures/client-approval/approval-answers.bh-9900.json', import.meta.url), 'utf8'));
const REPO = FX.repo;
const PR = FX.pr;
const HEAD = FX.head;
const HEAD2 = '0123456789abcdef0123456789abcdef01234567';
const BOARDS = JSON.stringify({ 'example-org/project-3': { base: BASE, token: BOARD_TOKEN } });
const ENV = { HARNESS_SECRET: SECRET, LEAD_VERDICT_TOKEN: LEAD, HUMAN_VERDICT_TOKEN: HUMAN, CLIENT_APPROVAL_BOARDS: BOARDS };

function sqliteDB(db) {
  const bindAndRun = (sql, binds) => ({
    first: async (col) => {
      const row = db.prepare(sql).get(...binds) ?? null;
      return col ? (row ? row[col] : null) : row;
    },
    all: async () => ({ results: db.prepare(sql).all(...binds) }),
    run: async () => {
      const r = db.prepare(sql).run(...binds);
      return { meta: { changes: Number(r.changes) || 0, last_row_id: Number(r.lastInsertRowid) || 0 } };
    },
  });
  return {
    prepare: (sql) => ({ ...bindAndRun(sql, []), bind: (...b) => bindAndRun(sql, b.map((v) => (v === undefined ? null : v))) }),
    batch: async (stmts) => { const out = []; for (const s of stmts) out.push(await s.run()); return out; },
  };
}

const openDb = () => { const db = new DatabaseSync(':memory:'); db.exec(SCHEMA); return db; };
const setSetting = (db, key, value) => db.prepare(
  "INSERT INTO settings (key, value, updated_at) VALUES (?, ?, '2026-11-28T00:00:00Z') ON CONFLICT(key) DO UPDATE SET value=excluded.value",
).run(key, value);
// The repo in client mode, with the BH-9887 switch row on (the seed sets it on for project-3; set again so the case does not lean on the seed).
const clientDb = () => {
  const db = openDb();
  setSetting(db, 'lead_authority_mode.example-org.project-3', 'client');
  setSetting(db, 'client_approval_board.example-org.project-3', 'on');
  return db;
};
const caRows = (db) => db.prepare("SELECT * FROM verdicts WHERE source='client-approval' ORDER BY id").all();
const count = (db) => db.prepare('SELECT COUNT(*) AS n FROM verdicts').get().n;
let created = 0;
const insertRow = (db, { verdict, source, auth = 'lead-token', head = HEAD }) => Number(db.prepare(
  `INSERT INTO verdicts (repo, pr, head_sha, verdict, source, created_at, auth) VALUES (?, ?, ?, ?, ?, ?, ?)`,
).run(REPO, PR, head, verdict, source, `2026-11-28T00:00:${String(created++ % 60).padStart(2, '0')}Z`, auth).lastInsertRowid);

// ── the board stub ─────────────────────────────────────────────────────────────
// answer(url, init) -> Response | Promise. calls records [url, init] of every call.
async function withBoard(answer, fn) {
  const calls = [];
  const real = globalThis.fetch;
  globalThis.fetch = async (url, init = {}) => {
    calls.push({ url: String(url), init });
    if (!answer) throw new Error(`unexpected network call: ${url}`);
    return answer(String(url), init);
  };
  try {
    return await fn(calls);
  } finally {
    globalThis.fetch = real;
  }
}
const jsonAnswer = (obj, status = 200) => () => new Response(JSON.stringify(obj), { status, headers: { 'content-type': 'application/json' } });
const statusAnswer = (status) => () => new Response(status === 302 ? null : 'x', { status, headers: status === 302 ? { location: 'https://evil.example/' } : {} });
const hangAnswer = () => (url, init) => new Promise((_, reject) => {
  init.signal.addEventListener('abort', () => reject(Object.assign(new Error('aborted'), { name: 'AbortError' })));
});

const send = (db, path, method, { body, lead = null, human = null, env = {} } = {}) => {
  const req = new Request(`https://jobs.test${path}`, {
    method,
    headers: {
      authorization: `Bearer ${SECRET}`,
      'content-type': 'application/json',
      ...(lead ? { 'x-lead-verdict-token': lead } : {}),
      ...(human ? { 'x-human-verdict-token': human } : {}),
    },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  return worker.fetch(req, { DB: sqliteDB(db), ...ENV, ...env })
    .then(async (res) => ({ status: res.status, body: await res.json().catch(() => null) }));
};
const take = (db, opts = {}) => send(db, '/api/client-approvals', 'POST', { body: { repo: REPO, pr: PR, head_sha: HEAD }, ...opts });
const getApproval = (db, head = HEAD) => send(db, `/api/client-approvals?repo=${REPO}&pr=${PR}&head=${head}`, 'GET');
const standing = (db, head = HEAD) => send(db, `/api/verdicts?repo=${REPO}&pr=${PR}&head=${head}&standing_only=1`, 'GET');
const boardUrl = `${BASE}/approvals?prNumber=${PR}&headSha=${HEAD}`;

// ── W: the take ────────────────────────────────────────────────────────────────

test('W1 approved, matching pr+head: 201, ONE client-approval MERGE row confirmed by the board; one GET with the bearer', async () => {
  const db = clientDb();
  await withBoard(jsonAnswer(FX.approved), async (calls) => {
    const r = await take(db);
    assert.equal(r.status, 201, JSON.stringify(r.body));
    assert.equal(r.body.result, 'approved');
    const rows = caRows(db);
    assert.equal(rows.length, 1);
    const row = rows[0];
    assert.equal(r.body.verdict.id, row.id);
    assert.equal(row.repo, REPO);
    assert.equal(row.pr, PR);
    assert.equal(row.head_sha, HEAD);
    assert.equal(row.verdict, 'MERGE');
    assert.equal(row.source, 'client-approval');
    assert.equal(row.auth, 'board-confirmed');
    assert.equal(row.reviewer, 'Dana');
    assert.equal(row.report_url, 'https://board.example/approvals/1');
    assert.equal(row.note, 'approved by Dana: https://board.example/approvals/1');
    assert.match(row.created_at, /^\d{4}-\d\d-\d\dT/);
    assert.equal(calls.length, 1);
    assert.equal(calls[0].url, boardUrl);
    assert.equal(new URL(calls[0].url).hostname, 'board.example');
    const h = new Headers(calls[0].init.headers);
    assert.equal(h.get('authorization'), `Bearer ${BOARD_TOKEN}`);
    assert.equal(calls[0].init.redirect, 'manual');
    assert.ok(calls[0].init.signal, 'the GET carries an abort signal (timeout)');
    assert.equal((calls[0].init.method || 'GET').toUpperCase(), 'GET');
  });
});

test('W1b approve side of the decision rule: upper-case headSha, prNumber "12", repo field in another case, trimmed name', async () => {
  const db = clientDb();
  await withBoard(jsonAnswer(FX.approved_loose), async (calls) => {
    const r = await take(db);
    assert.equal(r.status, 201, JSON.stringify(r.body));
    assert.equal(caRows(db)[0].reviewer, 'Dana');
    assert.equal(calls.length, 1);
  });
});

test('W1c an http approvalUrl is dropped (null) and the note names only the approver; a blank approverName is a board-error', async () => {
  let db = clientDb();
  await withBoard(jsonAnswer(FX.approved_http_url), async () => {
    const r = await take(db);
    assert.equal(r.status, 201, JSON.stringify(r.body));
    const row = caRows(db)[0];
    assert.equal(row.report_url, null);
    assert.equal(row.note, 'approved by Dana');
  });
  db = clientDb();
  await withBoard(jsonAnswer(FX.approved_no_name), async () => {
    const r = await take(db);
    assert.equal(r.status, 502, JSON.stringify(r.body));
    assert.equal(r.body.result, 'board-error');
    assert.equal(count(db), 0);
  });
});

test('W1d the approver name is cut to client_approval_board.approver_name_max', async () => {
  const db = clientDb();
  setSetting(db, 'client_approval_board.approver_name_max', '3');
  await withBoard(jsonAnswer({ ...FX.approved, approverName: 'Danielle' }), async () => {
    const r = await take(db);
    assert.equal(r.status, 201, JSON.stringify(r.body));
    assert.equal(caRows(db)[0].reviewer, 'Dan');
  });
});

for (const [name, fx, why] of [
  ['W2', 'mismatch_head', 'headSha of another head (same 12-char prefix)'],
  ['W3', 'mismatch_pr', 'prNumber 13'],
  ['W4', 'mismatch_project', 'project names another repo'],
  ['W5', 'mismatch_no_head', 'the answer omits headSha'],
]) {
  test(`${name} ${why} -> 409 mismatch, 0 rows`, async () => {
    const db = clientDb();
    await withBoard(jsonAnswer(FX[fx]), async (calls) => {
      const r = await take(db);
      assert.equal(r.status, 409, JSON.stringify(r.body));
      assert.equal(r.body.result, 'mismatch');
      assert.equal(count(db), 0);
      assert.equal(calls.length, 1);
    });
  });
}

test('W5b a hold for another head is a mismatch too (no hold comment for the wrong head)', async () => {
  const db = clientDb();
  await withBoard(jsonAnswer({ ...FX.hold, headSha: HEAD2 }), async () => {
    const r = await take(db);
    assert.equal(r.status, 409, JSON.stringify(r.body));
    assert.equal(r.body.result, 'mismatch');
  });
});

test('W6 board 404 -> 200 pending, 0 rows', async () => {
  const db = clientDb();
  await withBoard(statusAnswer(404), async (calls) => {
    const r = await take(db);
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.equal(r.body.result, 'pending');
    assert.equal(count(db), 0);
    assert.equal(calls.length, 1);
  });
});

test('W7 hold with a reason -> 200 hold, reason and approver returned, 0 rows; .note is the fallback reason', async () => {
  let db = clientDb();
  await withBoard(jsonAnswer(FX.hold), async () => {
    const r = await take(db);
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.equal(r.body.result, 'hold');
    assert.equal(r.body.approver, 'Dana');
    assert.equal(r.body.reason, 'Wait for the <b>board</b> meeting');
    assert.equal(count(db), 0);
  });
  db = clientDb();
  setSetting(db, 'client_approval_board.hold_reason_max_chars', '4');
  await withBoard(jsonAnswer(FX.hold_note), async () => {
    const r = await take(db);
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.equal(r.body.result, 'hold');
    assert.equal(r.body.reason, 'Copy', 'cut to client_approval_board.hold_reason_max_chars');
    assert.equal(count(db), 0);
  });
});

for (const [sub, answer, prep] of [
  ['500', statusAnswer(500)],
  ['401', statusAnswer(401)],
  ['403', statusAnswer(403)],
  ['302 (never followed)', statusAnswer(302)],
  ['timeout', hangAnswer(), (db) => setSetting(db, 'client_approval_board.confirm_timeout_ms', '30')],
  ['network', () => { throw new TypeError('fetch failed'); }],
  ['non-JSON 2xx', () => new Response('<html>ok</html>', { status: 200 })],
  ['JSON array 2xx', jsonAnswer(FX.error_array)],
  ['JSON {} 2xx', jsonAnswer(FX.error_empty)],
  ['decision "maybe"', jsonAnswer(FX.error_decision_maybe)],
  ['decision "Approved" (exact lowercase only)', jsonAnswer(FX.error_decision_case)],
  ['2xx body over 16 KB', () => new Response(JSON.stringify({ ...FX.approved, pad: 'x'.repeat(17000) }), { status: 200 })],
]) {
  test(`W8 board ${sub} -> 502 board-error, 0 rows`, async () => {
    const db = clientDb();
    if (prep) prep(db);
    await withBoard(answer, async (calls) => {
      const r = await take(db);
      assert.equal(r.status, 502, JSON.stringify(r.body));
      assert.equal(r.body.result, 'board-error');
      assert.ok('board_status' in r.body, 'board_status names what the board answered');
      assert.equal(count(db), 0);
      assert.equal(calls.length, 1, 'one GET, a redirect is never followed');
      assert.ok(!JSON.stringify(r.body).includes(BOARD_TOKEN), 'the token never comes back');
    });
  });
}

test('W9 repo not in client mode -> 409 not-client-mode, 0 fetches', async () => {
  const db = openDb();
  setSetting(db, 'client_approval_board.example-org.project-3', 'on');
  await withBoard(null, async (calls) => {
    const r = await take(db);
    assert.equal(r.status, 409, JSON.stringify(r.body));
    assert.equal(r.body.result, 'not-client-mode');
    assert.equal(calls.length, 0);
    assert.equal(count(db), 0);
  });
});

test('W10 switch row off, or no switch row -> 409 off, 0 fetches', async () => {
  for (const prep of [
    (db) => setSetting(db, 'client_approval_board.example-org.project-3', 'off'),
    (db) => db.prepare("DELETE FROM settings WHERE key='client_approval_board.example-org.project-3'").run(),
  ]) {
    const db = clientDb();
    prep(db);
    await withBoard(null, async (calls) => {
      const r = await take(db);
      assert.equal(r.status, 409, JSON.stringify(r.body));
      assert.equal(r.body.result, 'off');
      assert.equal(calls.length, 0);
      assert.equal(count(db), 0);
    });
  }
});

test('W11 no CLIENT_APPROVAL_BOARDS, bad JSON, no entry, or a non-https / port / userinfo / query base -> 503 not-configured, 0 fetches', async () => {
  for (const boards of [
    undefined,
    '{not json',
    JSON.stringify({ 'example-org/other-os': { base: BASE, token: BOARD_TOKEN } }),
    JSON.stringify({ 'example-org/project-3': { base: 'http://board.example/api/feature-board', token: BOARD_TOKEN } }),
    JSON.stringify({ 'example-org/project-3': { base: 'https://board.example:8443/api/feature-board', token: BOARD_TOKEN } }),
    JSON.stringify({ 'example-org/project-3': { base: 'https://u:p@board.example/api/feature-board', token: BOARD_TOKEN } }),
    JSON.stringify({ 'example-org/project-3': { base: 'https://board.example/api/feature-board?x=1', token: BOARD_TOKEN } }),
    JSON.stringify({ 'example-org/project-3': { base: BASE, token: '' } }),
  ]) {
    const db = clientDb();
    await withBoard(null, async (calls) => {
      const r = await take(db, { env: { CLIENT_APPROVAL_BOARDS: boards } });
      assert.equal(r.status, 503, `${boards}: ${JSON.stringify(r.body)}`);
      assert.equal(r.body.result, 'not-configured');
      assert.equal(calls.length, 0);
      assert.equal(count(db), 0);
    });
  }
});

test('W12 a second POST after W1 -> 200 approved already:true, 0 new fetches, still 1 row (dedup before the call)', async () => {
  const db = clientDb();
  await withBoard(jsonAnswer(FX.approved), async () => {
    assert.equal((await take(db)).status, 201);
  });
  await withBoard(null, async (calls) => {
    const r = await take(db);
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.equal(r.body.result, 'approved');
    assert.equal(r.body.already, true);
    assert.equal(r.body.verdict.source, 'client-approval');
    assert.equal(calls.length, 0);
    assert.equal(caRows(db).length, 1);
  });
});

test('W12b a retracted client-approval row does not dedup: the board is asked again', async () => {
  const db = clientDb();
  const id = insertRow(db, { verdict: 'MERGE', source: 'client-approval', auth: 'board-confirmed' });
  db.prepare("INSERT INTO verdict_retractions (verdict_id, reason, created_at) VALUES (?, 'test', '2026-11-28T00:00:00Z')").run(id);
  await withBoard(statusAnswer(404), async (calls) => {
    const r = await take(db);
    assert.equal(r.body.result, 'pending', JSON.stringify(r.body));
    assert.equal(calls.length, 1);
  });
});

test('W13 the box sends decision:approved and approverName, the board answers 404 -> 200 pending, 0 rows (the box asserts nothing)', async () => {
  const db = clientDb();
  await withBoard(statusAnswer(404), async (calls) => {
    const r = await take(db, { body: { repo: REPO, pr: PR, head_sha: HEAD, decision: 'approved', approverName: 'X', approvalUrl: 'https://x.example/' } });
    assert.equal(r.status, 200, JSON.stringify(r.body));
    assert.equal(r.body.result, 'pending');
    assert.equal(count(db), 0);
    assert.equal(calls.length, 1);
  });
});

test('W13b bad repo / pr / head_sha -> 400, 0 fetches', async () => {
  for (const body of [
    { repo: 'project-3', pr: PR, head_sha: HEAD },
    { repo: REPO, pr: 0, head_sha: HEAD },
    { repo: REPO, pr: PR, head_sha: HEAD.slice(0, 12) },
    null,
  ]) {
    const db = clientDb();
    await withBoard(null, async (calls) => {
      const r = await take(db, { body });
      assert.equal(r.status, 400, `${JSON.stringify(body)}: ${JSON.stringify(r.body)}`);
      assert.equal(calls.length, 0);
    });
  }
});

test('W14 POST /api/verdicts with source client-approval (lead token present) -> 400, 0 rows', async () => {
  const db = clientDb();
  await withBoard(null, async (calls) => {
    const r = await send(db, '/api/verdicts', 'POST', {
      lead: LEAD, human: HUMAN,
      body: { repo: REPO, pr: PR, head_sha: HEAD, verdict: 'MERGE', source: 'client-approval', note: 'approved by Dana: https://board.example/approvals/1' },
    });
    assert.equal(r.status, 400, JSON.stringify(r.body));
    assert.equal(count(db), 0);
    assert.equal(calls.length, 0);
  });
});

// ── V: the row never stands; GET /api/client-approvals ─────────────────────────

test('V1 a lead MERGE then a client-approval MERGE: standing is the lead row', async () => {
  const db = clientDb();
  insertRow(db, { verdict: 'MERGE', source: 'lead' });
  await withBoard(jsonAnswer(FX.approved), async () => { assert.equal((await take(db)).status, 201); });
  const g = await standing(db);
  assert.equal(g.status, 200, JSON.stringify(g.body));
  assert.equal(g.body.standing?.source, 'lead');
  assert.equal(g.body.standing?.verdict, 'MERGE');
});

test('V1b only a client-approval MERGE on the head: nothing stands', async () => {
  const db = clientDb();
  await withBoard(jsonAnswer(FX.approved), async () => { assert.equal((await take(db)).status, 201); });
  const g = await standing(db);
  assert.equal(g.status, 200, JSON.stringify(g.body));
  assert.equal(g.body.standing, null);
});

test('V2 a human BLOCK after the client approval: standing is the human BLOCK', async () => {
  const db = clientDb();
  insertRow(db, { verdict: 'MERGE', source: 'lead' });
  await withBoard(jsonAnswer(FX.approved), async () => { assert.equal((await take(db)).status, 201); });
  insertRow(db, { verdict: 'BLOCK', source: 'human', auth: 'human-token' });
  const g = await standing(db);
  assert.equal(g.status, 200, JSON.stringify(g.body));
  assert.equal(g.body.standing?.source, 'human');
  assert.equal(g.body.standing?.verdict, 'BLOCK');
});

test('V3 a lead BLOCK newer than the lead MERGE and the client approval: standing BLOCK', async () => {
  const db = clientDb();
  insertRow(db, { verdict: 'MERGE', source: 'lead' });
  await withBoard(jsonAnswer(FX.approved), async () => { assert.equal((await take(db)).status, 201); });
  insertRow(db, { verdict: 'BLOCK', source: 'lead' });
  const g = await standing(db);
  assert.equal(g.status, 200, JSON.stringify(g.body));
  assert.equal(g.body.standing?.source, 'lead');
  assert.equal(g.body.standing?.verdict, 'BLOCK');
});

test('V4 GET /api/client-approvals: another head -> null; the head -> the row; a retracted row -> null', async () => {
  const db = clientDb();
  await withBoard(jsonAnswer(FX.approved), async () => { assert.equal((await take(db)).status, 201); });
  await withBoard(null, async (calls) => {
    let g = await getApproval(db, HEAD2);
    assert.equal(g.status, 200, JSON.stringify(g.body));
    assert.equal(g.body.approval, null);
    g = await getApproval(db);
    assert.equal(g.status, 200, JSON.stringify(g.body));
    assert.equal(g.body.approval?.source, 'client-approval');
    assert.equal(g.body.approval?.verdict, 'MERGE');
    assert.equal(g.body.approval?.head_sha, HEAD);
    assert.equal(g.body.approval?.reviewer, 'Dana');
    db.prepare("INSERT INTO verdict_retractions (verdict_id, reason, created_at) VALUES (?, 'test', '2026-11-28T00:00:00Z')").run(g.body.approval.id);
    g = await getApproval(db);
    assert.equal(g.status, 200, JSON.stringify(g.body));
    assert.equal(g.body.approval, null);
    const bad = await send(db, `/api/client-approvals?repo=${REPO}&pr=${PR}&head=nope`, 'GET');
    assert.equal(bad.status, 400);
    assert.equal(calls.length, 0, 'the GET never calls the board');
  });
});

// ── E: the reads stay on idx_verdicts_pr_head at volume ────────────────────────

test('E1 EXPLAIN QUERY PLAN of the dedup/GET and insert SQL on 20,000 verdicts rows: idx_verdicts_pr_head, no SCAN verdicts', async () => {
  const { SQL } = await import('../src/routes/client-approvals.js');
  const db = openDb();
  const ins = db.prepare(`INSERT INTO verdicts (repo, pr, head_sha, verdict, source, created_at, auth) VALUES (?, ?, ?, ?, ?, '2026-11-28T00:00:00Z', 'lead-token')`);
  db.exec('BEGIN');
  for (let i = 0; i < 20000; i++) {
    const head = (i.toString(16).padStart(8, '0')).repeat(5);
    ins.run(`example-org/repo-${i % 20}`, 1 + (i % 500), head, i % 3 ? 'MERGE' : 'BLOCK', ['lead', 'human', 'box', 'client-approval'][i % 4]);
  }
  db.exec('COMMIT');
  db.exec('ANALYZE');
  assert.equal(db.prepare('SELECT COUNT(*) AS n FROM verdicts').get().n, 20000);
  const sqls = Object.entries(SQL).filter(([, s]) => /\bverdicts\b/.test(s));
  assert.ok(sqls.length >= 2, 'the dedup/GET and the insert SQL are exported');
  for (const [name, sql] of sqls) {
    const nParams = Math.max(0, ...[...sql.matchAll(/\?(\d+)/g)].map((m) => Number(m[1])));
    const binds = [REPO, PR, HEAD, 'Dana', 'https://board.example/approvals/1', 'approved by Dana', '2026-11-28T00:00:00Z'].slice(0, nParams);
    const plan = db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all(...binds).map((r) => r.detail);
    const text = plan.join('\n');
    assert.match(text, /SEARCH verdicts USING (COVERING )?INDEX idx_verdicts_pr_head/, `${name}:\n${text}`);
    assert.doesNotMatch(text, /SCAN verdicts\b/, `${name}:\n${text}`);
  }
});
