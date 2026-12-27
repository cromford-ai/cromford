// BH-8923 (BH-7913.6) T5: the inbound PR link of the hosted board.
// prLinksOf is pure. recordHostedBoardPrLinks runs on node:sqlite with the
// composed jobs schema through the transactional D1 shim (d1-tx.bh-8918.js),
// and P5 drives the production entry point, the signed POST /webhooks/github,
// through the REAL worker.fetch. Each case opens its own DB and seeds its own
// projects, repo and ids.
//
//   P1 prLinksOf over the 16 shapes of the plan's Failure modes (+ dedupe, cap)
//   P2 a key of another hosted project, a key with no ticket and a mirrored
//      ticket (source not 'hosted', plan A12): 0 comments, 0 events, 0 wakes; a repo with no hosted project: no write at all; a
//      delivery with no key: 0 statements
//   P3 opened + `Fixes A-1`: 1 `PR: <url>` comment by the system actor,
//      comment_count +1, 1 pr_linked event, 1 hosted-board-pr wake, status
//      unchanged; `Refs A-2`: comment + event, 0 wakes
//   P4 closed + merged: 1 event, 1 merged wake, 0 comments; closed unmerged:
//      nothing
//   P5 through POST /webhooks/github: the same delivery twice -> 1 wake; a new
//      delivery id, same PR and action -> still 1 wake, 1 event; edited after
//      opened -> no new row
import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash, createHmac } from 'node:crypto';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { d1tx } from './lib/d1-tx.bh-8918.js';
import { prLinksOf, recordHostedBoardPrLinks } from '../src/lib/hosted-board-pr-link.js';

const SECRET = 'fixture-harness-secret-8923pr';
const GH = 'gh-fixture-secret-8923pr';
const T0 = '2026-12-15T05:00:00Z';
const sha = (s) => createHash('sha256').update(s).digest('hex');

async function fresh(t, hooks) {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  return { db: o.db, env: { DB: d1tx(o.db, hooks), HARNESS_SECRET: SECRET, GITHUB_WEBHOOK_SECRET: GH } };
}

async function call(E, method, path, { token, body } = {}) {
  const h = {};
  if (token !== undefined) h.authorization = `Bearer ${token}`;
  if (body !== undefined) h['content-type'] = 'application/json';
  const res = await worker.fetch(new Request(`https://jobs.test${path}`, {
    method, headers: h, body: body !== undefined ? JSON.stringify(body) : undefined,
  }), E.env);
  return { status: res.status, body: await res.json().catch(() => null) };
}

// A hosted project with `n` tickets (keys <prefix>-1..n) through the real
// routes, and its registry row (repo -> project, the hosted prefix).
async function hosted(E, project, prefix, repo, n = 1) {
  const token = `tok-fixture-system-${project}`;
  const r = await call(E, 'POST', '/api/hosted-board-admin/setup', {
    token: SECRET, body: { project, keyPrefix: prefix, tokenHash: sha(token), role: 'system' },
  });
  assert.equal(r.status, 200, JSON.stringify(r.body));
  const tickets = [];
  for (let i = 0; i < n; i++) {
    const c = await call(E, 'POST', `/api/hosted-board/${project}/boards/product-board/tickets`, { token, body: { title: `t${i}` } });
    assert.equal(c.status, 201, JSON.stringify(c.body));
    tickets.push(c.body);
  }
  if (repo) registry(E, project, repo, `/api/hosted-board/${project}`);
  return { token, tickets };
}

function registry(E, project, repo, prefix) {
  E.db.prepare(`INSERT INTO projects (project, repo, board_api_prefix, cron_offset, created_at, updated_at)
    VALUES (?,?,?,0,?,?)`).run(project, repo, prefix, T0, T0);
}

const pr = (repo, action, num, { title = 'a change', body = '', merged = false, state } = {}) => ({
  action, number: num, repository: { full_name: repo, default_branch: 'main' },
  pull_request: {
    number: num, title, body, html_url: `https://github.com/${repo}/pull/${num}`,
    state: state || (action === 'closed' ? 'closed' : 'open'), merged, draft: false,
    head: { ref: 'ticket/x', sha: 'a'.repeat(40) }, base: { ref: 'main', sha: 'b'.repeat(40) }, labels: [],
  },
});

const count = (E, sql, ...b) => E.db.prepare(sql).get(...b).n;
const comments = (E, project) => E.db.prepare('SELECT * FROM hosted_board_comments WHERE project = ? ORDER BY created_at').all(project);
const events = (E, project, kind = 'pr_linked') => E.db.prepare('SELECT * FROM hosted_board_events WHERE project = ? AND kind = ? ORDER BY id').all(project, kind);
const wakes = (E, repo) => E.db.prepare("SELECT * FROM wakes WHERE repo = ? AND kind = 'hosted-board-pr' ORDER BY id").all(repo);
const ticket = (E, project, key) => E.db.prepare('SELECT * FROM hosted_board_tickets WHERE project = ? AND key = ?').get(project, key);

// ── P1 ──────────────────────────────────────────────────────────────────────
test('P1 prLinksOf: the 16 shapes of the plan, dedupe and the cap', () => {
  const L = (key, keyword, moves) => ({ key, keyword, moves });
  const cases = [
    // links
    ['', 'Fixes ACME-12', [L('ACME-12', 'fixes', true)]],
    ['', 'closes: ACME-12', [L('ACME-12', 'closes', true)]],
    ['', 'Refs ACME-12, ACME-13', [L('ACME-12', 'refs', false), L('ACME-13', 'refs', false)]],
    ['', '- [x] Fixes ACME-12', [L('ACME-12', 'fixes', true)]],
    ['Speed up list (Fixes ACME-7)', '', [L('ACME-7', 'fixes', true)]],
    ['', 'Fixes acme-12', [L('ACME-12', 'fixes', true)]],
    ['', 'Fixes ACME-12.', [L('ACME-12', 'fixes', true)]],
    // not links
    ['', 'Closes #12', []],
    ['', 'Fixes https://github.com/x/y/issues/1', []],
    ['', 'Prefixes ACME-12', []],
    ['', 'Fixes ACME-12x', []],
    ['', 'Fixes ACME-0', []],
    ['', 'text\n```\nFixes ACME-12\n```\nmore', []],
    ['', 'text <!-- Fixes ACME-12 --> more', []],
    ['', null, []],
    ['', 'Fixed nothing, see ACME-12', []],
  ];
  assert.equal(cases.length, 16);
  for (const [title, body, want] of cases) {
    assert.deepEqual(prLinksOf(title, body), want, `title=${JSON.stringify(title)} body=${JSON.stringify(body)}`);
  }
  // A Fixes beats a Refs for the same key, in either order; one row per key.
  assert.deepEqual(prLinksOf('Refs ACME-3', 'Fixes ACME-3'), [L('ACME-3', 'fixes', true)]);
  assert.deepEqual(prLinksOf('Fixes ACME-3', 'refs acme-3\nCloses ACME-3'), [L('ACME-3', 'fixes', true)]);
  // Fixed / Closed move too; an unclosed fence hides the rest of the body.
  assert.deepEqual(prLinksOf('', 'Closed ACME-4\n```\nFixes ACME-5'), [L('ACME-4', 'closed', true)]);
  // At most `max` keys.
  assert.deepEqual(prLinksOf('', 'Refs A-1, A-2, A-3', 2).map((x) => x.key), ['A-1', 'A-2']);
  assert.deepEqual(prLinksOf(undefined, undefined), []);
});

// ── P2 ──────────────────────────────────────────────────────────────────────
test('P2 a key of another project or with no ticket links nothing; no hosted project, no write', async (t) => {
  const counted = { reads: 0, writes: 0, sql: [] };
  const E = await fresh(t, { beforeRun: () => { counted.writes++; } });
  if (!E) return;
  const R = 'o/p2-repo';
  await hosted(E, 'p2-a', 'A', R, 9);
  await hosted(E, 'p2-b', 'B', 'o/p2-other');
  // A-9 is a mirrored ticket (plan A12): the hosted API refuses writes to it,
  // so the link must not write there either.
  E.db.prepare("UPDATE hosted_board_tickets SET source = 'github' WHERE project = 'p2-a' AND key = 'A-9'").run();
  await recordHostedBoardPrLinks(E.env, T0, 'pull_request', pr(R, 'opened', 5, { body: 'Fixes B-1\nCloses A-404\nFixes A-9' }));
  for (const p of ['p2-a', 'p2-b']) {
    assert.equal(comments(E, p).length, 0, p);
    assert.equal(events(E, p).length, 0, p);
  }
  assert.equal(wakes(E, R).length, 0);
  assert.equal(ticket(E, 'p2-b', 'B-1').comment_count, 0);
  assert.equal(ticket(E, 'p2-a', 'A-9').comment_count, 0, 'a mirrored ticket is not linked');
  // Control: the same delivery naming a hosted ticket of p2-a links it.
  await recordHostedBoardPrLinks(E.env, T0, 'pull_request', pr(R, 'opened', 5, { body: 'Fixes A-8' }));
  assert.equal(comments(E, 'p2-a').length, 1);
  assert.equal(wakes(E, R).length, 1);
  E.db.prepare("DELETE FROM wakes WHERE repo = ?").run(R);
  E.db.prepare("DELETE FROM hosted_board_comments WHERE project = 'p2-a'").run();

  // Statement counter on the lib's own env: no key -> no statement at all; a
  // repo with no hosted project -> reads only, no write.
  const spy = (env) => ({
    DB: {
      prepare(sql) { counted.sql.push(sql); return env.DB.prepare(sql); },
      batch(stmts) { counted.writes += stmts.length; return env.DB.batch(stmts); },
    },
  });
  counted.sql = []; counted.writes = 0;
  await recordHostedBoardPrLinks(spy(E.env), T0, 'pull_request', pr(R, 'opened', 6, { body: 'nothing here, see #4' }));
  assert.equal(counted.sql.length, 0, 'no key: 0 statements');
  await recordHostedBoardPrLinks(spy(E.env), T0, 'issues', pr(R, 'opened', 6, { body: 'Fixes A-1' }));
  assert.equal(counted.sql.length, 0, 'not a pull_request: 0 statements');
  await recordHostedBoardPrLinks(spy(E.env), T0, 'pull_request', pr('o/p2-nohost', 'opened', 6, { body: 'Fixes A-1' }));
  assert.ok(counted.sql.every((s) => /^\s*SELECT/i.test(s)), counted.sql.join('\n'));
  assert.equal(counted.writes, 0, 'no hosted project: 0 writes');
  assert.equal(comments(E, 'p2-a').length, 0);
  assert.equal(wakes(E, R).length, 0);

  // A project with hosted tickets whose registry row points at a product
  // board (not /api/hosted-board/<project>) is not hosted: its key links nothing.
  await hosted(E, 'p2-c', 'C', null);
  registry(E, 'p2-c', 'o/p2-product', 'https://product.example/api/board');
  await recordHostedBoardPrLinks(E.env, T0, 'pull_request', pr('o/p2-product', 'opened', 7, { body: 'Fixes C-1' }));
  assert.equal(comments(E, 'p2-c').length, 0);
  assert.equal(events(E, 'p2-c').length, 0);
  assert.equal(wakes(E, 'o/p2-product').length, 0);
  // Control: the same key once the row names the hosted prefix links.
  E.db.prepare("UPDATE projects SET board_api_prefix = '/api/hosted-board/p2-c' WHERE project = 'p2-c'").run();
  await recordHostedBoardPrLinks(E.env, T0, 'pull_request', pr('o/p2-product', 'opened', 7, { body: 'Fixes C-1' }));
  assert.equal(comments(E, 'p2-c').length, 1);
  // The repo match ignores case (GitHub's full_name casing may differ).
  await recordHostedBoardPrLinks(E.env, T0, 'pull_request', pr('O/P2-Product', 'opened', 8, { body: 'Fixes C-1' }));
  assert.equal(comments(E, 'p2-c').length, 2);
});

// ── P3 ──────────────────────────────────────────────────────────────────────
test('P3 opened + Fixes: the PR comment, the event and one wake, no status change; Refs links only', async (t) => {
  const E = await fresh(t);
  if (!E) return;
  const R = 'o/p3-repo';
  const { tickets } = await hosted(E, 'p3', 'A', R, 2);
  const before = ticket(E, 'p3', 'A-1');
  await recordHostedBoardPrLinks(E.env, T0, 'pull_request', pr(R, 'opened', 41, { body: 'Some text\nFixes A-1\n' }));
  const c = comments(E, 'p3');
  assert.equal(c.length, 1);
  assert.equal(c[0].body, `PR: https://github.com/${R}/pull/41`);
  assert.equal(c[0].ticket_id, tickets[0].id);
  assert.equal(c[0].author_kind, 'system');
  assert.equal(c[0].author_id, 'system');
  const after = ticket(E, 'p3', 'A-1');
  assert.equal(after.comment_count, before.comment_count + 1);
  assert.equal(after.last_activity_at, T0);
  assert.equal(after.status, before.status, 'the worker never moves a ticket');
  const ev = events(E, 'p3');
  assert.equal(ev.length, 1);
  assert.equal(ev[0].ticket_id, tickets[0].id);
  assert.equal(ev[0].actor, 'system');
  const payload = JSON.parse(ev[0].payload);
  assert.deepEqual([payload.pr, payload.number, payload.action, payload.keyword], [`https://github.com/${R}/pull/41`, 41, 'opened', 'fixes']);
  const w = wakes(E, R);
  assert.equal(w.length, 1);
  assert.equal(w[0].key, 'A-1.pr41');
  assert.equal(w[0].event, 'hosted-board.pr.opened');
  assert.equal(w[0].minute, 'pr-link:opened');
  // The once-ledger row.
  assert.equal(count(E, "SELECT COUNT(*) AS n FROM hosted_board_idem WHERE project = 'p3' AND idem_key = ?", `pr-link:${R}#41:opened:A-1`), 1);

  // Refs links, never moves: comment + event, no wake.
  await recordHostedBoardPrLinks(E.env, T0, 'pull_request', pr(R, 'opened', 42, { title: 'Refs A-2' }));
  assert.equal(comments(E, 'p3').filter((x) => x.ticket_id === tickets[1].id).length, 1);
  // The Refs comment holds no PR url: bin/merged-ticket-advance.sh moves a
  // ticket on the newest comment that names a PR by url.
  assert.equal(comments(E, 'p3').find((x) => x.ticket_id === tickets[1].id).body, `Refs PR ${R}#42`);
  assert.equal(events(E, 'p3').filter((x) => x.ticket_id === tickets[1].id).length, 1);
  assert.equal(wakes(E, R).length, 1, 'Refs adds no wake');
  assert.equal(ticket(E, 'p3', 'A-2').status, before.status);

  // An edit from Refs to Fixes is not a duplicate: the move wake goes out, once.
  for (const body of ['Fixes A-2', 'Fixes A-2 again']) {
    await recordHostedBoardPrLinks(E.env, T0, 'pull_request', pr(R, 'edited', 42, { body }));
  }
  assert.deepEqual(wakes(E, R).map((x) => x.key), ['A-1.pr41', 'A-2.pr42']);
  assert.deepEqual(comments(E, 'p3').filter((x) => x.ticket_id === tickets[1].id).map((x) => x.body).sort(),
    [`PR: https://github.com/${R}/pull/42`, `Refs PR ${R}#42`]);
});

// ── P4 ──────────────────────────────────────────────────────────────────────
test('P4 merged: one event and one merged wake, no comment; closed unmerged: nothing', async (t) => {
  const E = await fresh(t);
  if (!E) return;
  const R = 'o/p4-repo';
  await hosted(E, 'p4', 'A', R, 2);
  await recordHostedBoardPrLinks(E.env, T0, 'pull_request', pr(R, 'closed', 9, { body: 'Closes A-1', merged: true }));
  assert.equal(comments(E, 'p4').length, 0);
  const ev = events(E, 'p4');
  assert.equal(ev.length, 1);
  assert.equal(JSON.parse(ev[0].payload).action, 'merged');
  const w = wakes(E, R);
  assert.equal(w.length, 1);
  assert.equal(w[0].key, 'A-1.pr9');
  assert.equal(w[0].event, 'hosted-board.pr.merged');

  await recordHostedBoardPrLinks(E.env, T0, 'pull_request', pr(R, 'closed', 10, { body: 'Closes A-2', merged: false }));
  assert.equal(events(E, 'p4').length, 1);
  assert.equal(wakes(E, R).length, 1);
  assert.equal(comments(E, 'p4').length, 0);
  // Other actions link nothing (labeled, synchronize).
  await recordHostedBoardPrLinks(E.env, T0, 'pull_request', pr(R, 'labeled', 11, { body: 'Fixes A-2' }));
  await recordHostedBoardPrLinks(E.env, T0, 'pull_request', pr(R, 'synchronize', 11, { body: 'Fixes A-2' }));
  assert.equal(events(E, 'p4').length, 1);
});

// ── P5 ──────────────────────────────────────────────────────────────────────
const sign = (body) => 'sha256=' + createHmac('sha256', GH).update(body).digest('hex');
async function deliver(E, event, payload, delivery) {
  const body = JSON.stringify(payload);
  const res = await worker.fetch(new Request('https://jobs.test/webhooks/github', {
    method: 'POST', body,
    headers: { 'content-type': 'application/json', 'x-github-event': event, 'x-hub-signature-256': sign(body), 'x-github-delivery': delivery },
  }), E.env);
  return res.status;
}

test('P5 POST /webhooks/github: a re-delivery, a new delivery id and an edit link once', async (t) => {
  const E = await fresh(t);
  if (!E) return;
  const R = 'o/p5-repo';
  await hosted(E, 'p5', 'ACME', R);
  const opened = pr(R, 'opened', 77, { body: 'Fixes ACME-1' });
  assert.ok([200, 202].includes(await deliver(E, 'pull_request', opened, 'dlv-p5-1')));
  assert.equal(wakes(E, R).length, 1);
  assert.equal(events(E, 'p5').length, 1);
  assert.equal(comments(E, 'p5').length, 1);
  // The same delivery again.
  assert.ok([200, 202].includes(await deliver(E, 'pull_request', opened, 'dlv-p5-1')));
  // A new delivery id, same PR and action.
  assert.ok([200, 202].includes(await deliver(E, 'pull_request', opened, 'dlv-p5-2')));
  // An edit of the open PR (another body, the same key).
  assert.ok([200, 202].includes(await deliver(E, 'pull_request', pr(R, 'edited', 77, { body: 'Fixes ACME-1 and more' }), 'dlv-p5-3')));
  assert.equal(wakes(E, R).length, 1, 'one wake');
  assert.equal(events(E, 'p5').length, 1, 'one event');
  assert.equal(comments(E, 'p5').length, 1, 'one comment');
  // The merge is its own action, in the SAME minute as the open: one more
  // event and wake (the wake bucket is the action, not the minute), then once.
  const merged = pr(R, 'closed', 77, { body: 'Fixes ACME-1', merged: true });
  assert.ok([200, 202].includes(await deliver(E, 'pull_request', merged, 'dlv-p5-4')));
  assert.ok([200, 202].includes(await deliver(E, 'pull_request', merged, 'dlv-p5-5')));
  assert.deepEqual(wakes(E, R).map((w) => w.event), ['hosted-board.pr.opened', 'hosted-board.pr.merged']);
  assert.equal(events(E, 'p5').length, 2);
  assert.equal(ticket(E, 'p5', 'ACME-1').status, 'todo', 'the worker never moves a ticket');
});

test('P6 a failed link batch is one warn and never changes the receiver answer', async (t) => {
  const E = await fresh(t, { beforeRun: (sql) => { if (/INSERT INTO hosted_board_comments/.test(sql)) throw new Error('boom'); } });
  if (!E) return;
  const R = 'o/p6-repo';
  await hosted(E, 'p6', 'A', R);
  const warn = t.mock.method(console, 'warn', () => {});
  const out = await recordHostedBoardPrLinks(E.env, T0, 'pull_request', pr(R, 'opened', 3, { body: 'Fixes A-1' }));
  assert.equal(out.failed, 1);
  assert.equal(warn.mock.callCount(), 1);
  assert.equal(events(E, 'p6').length, 0, 'the batch rolled back');
  assert.equal(wakes(E, R).length, 0);
  assert.equal(count(E, "SELECT COUNT(*) AS n FROM hosted_board_idem WHERE project = 'p6'"), 0, 'no ledger row: a re-delivery may retry');
});

test('P7 a link batch that fails once is written by the second try, once', async (t) => {
  let boom = true;
  const E = await fresh(t, { beforeRun: (sql) => {
    if (boom && /INSERT INTO hosted_board_comments/.test(sql)) { boom = false; throw new Error('D1_ERROR: network'); }
  } });
  if (!E) return;
  const R = 'o/p7-repo';
  await hosted(E, 'p7', 'A', R);
  const warn = t.mock.method(console, 'warn', () => {});
  const out = await recordHostedBoardPrLinks(E.env, T0, 'pull_request', pr(R, 'opened', 3, { body: 'Fixes A-1' }));
  assert.equal(boom, false, 'the first try failed');
  assert.deepEqual([out.linked, out.duplicate, out.failed], [1, 0, 0]);
  assert.equal(warn.mock.callCount(), 0);
  assert.equal(events(E, 'p7').length, 1);
  assert.equal(wakes(E, R).length, 1);
});
