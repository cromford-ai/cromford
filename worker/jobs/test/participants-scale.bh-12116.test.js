// BH-12116: each review on a pool machine leaves its own `machine:<hex>` holder
// in lead_review_requests.participant. GET /api/participants must not read them.
//   S1 the answer is the same with 20,000 machine rows as with none
//   S2 EXPLAIN: a SEARCH by participant, a SEARCH by status, never a SCAN of the table
import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { CLAIM_COUNTS_SQL, LAST_RESULT_SQL } from '../src/routes/participants.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';

const SECRET = 'tok-fixture-bh12116-scale';
const ROWS = 20000;

async function world(t) {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  const list = async () => {
    const res = await worker.fetch(new Request('https://jobs.test/api/participants', { headers: { authorization: `Bearer ${SECRET}` } }), { DB: o.DB, HARNESS_SECRET: SECRET });
    const body = await res.json();
    assert.equal(res.status, 200, JSON.stringify(body));
    return body;
  };
  await list(); // adds the columns and the index, as the deployed worker does
  const run = (sql, ...b) => o.db.prepare(sql).run(...b);
  for (const name of ['mac-a', 'mac-b']) {
    run(`INSERT INTO participant_machines (id, name, requested_roles, token_sha256, status, requested_at)
         VALUES (?, ?, '["lead-review"]', ?, 'approved', '2026-12-31T00:00:00Z')`, `id-${name}`, name, `sha-${name}`);
  }
  const review = (id, status, verdict, at) => run(
    `INSERT INTO lead_review_requests (id, repo, pr, head_sha, status, verdict, participant, created_at, updated_at)
     VALUES (?, 'Acme/alpha-app', 7, ?, ?, ?, 'mac-a', ?, ?)`, id, id, status, verdict, at, at);
  review('old', 'done', 'BLOCK', '2026-12-30T00:00:00Z');
  review('tie-a', 'done', 'BLOCK', '2026-12-31T00:00:00Z');
  review('tie-b', 'done', 'MERGE', '2026-12-31T00:00:00Z');
  review('live', 'running', null, '2026-12-31T01:00:00Z');
  const machines = () => {
    run(`INSERT INTO lead_review_requests (id, repo, pr, head_sha, status, verdict, participant, created_at, updated_at)
         WITH RECURSIVE s(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM s WHERE n<${ROWS})
         SELECT 'm-'||n, 'Acme/alpha-app', n, 'h-'||n, CASE WHEN n<=20 THEN 'running' ELSE 'done' END,
                CASE WHEN n<=20 THEN NULL ELSE 'MERGE' END, 'machine:'||printf('%024x', n), 't', 't' FROM s`);
    run('ANALYZE');
  };
  return { db: o.db, list, machines };
}

test('S1 the machine rows change nothing in the list', async (t) => {
  const w = await world(t); if (!w) return;
  const before = await w.list();
  const by = Object.fromEntries(before.participants.map((p) => [p.name, p]));
  assert.equal(by['mac-a'].claims, 1);
  assert.deepEqual(by['mac-a'].last_result, { verdict: 'MERGE', repo: 'Acme/alpha-app', pr: 7, project: null, at: '2026-12-31T00:00:00Z' });
  assert.deepEqual([by['mac-b'].claims, by['mac-b'].last_result], [0, null]);
  w.machines();
  assert.deepEqual(await w.list(), before);
  // The two reads return rows of the listed names only.
  const names = JSON.stringify(['mac-a', 'mac-b']);
  for (const sql of [CLAIM_COUNTS_SQL, LAST_RESULT_SQL]) {
    assert.deepEqual(w.db.prepare(sql).all(names).map((r) => r.participant), ['mac-a']);
  }
});

test('S2 both reads use an index at 20,000 machine rows', async (t) => {
  const w = await world(t); if (!w) return;
  const plan = (sql) => w.db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all('["mac-a"]').map((r) => r.detail);
  for (const when of ['no statistics', 'after ANALYZE']) {
    if (when === 'after ANALYZE') w.machines();
    const last = plan(LAST_RESULT_SQL);
    const said = `${when}: ${last.join(' | ')}`;
    assert.ok(last.some((d) => /^SEARCH x USING INDEX idx_lead_review_requests_participant \(participant=\?\)/.test(d)), said);
    assert.ok(last.some((d) => /^SEARCH l USING INDEX sqlite_autoindex_lead_review_requests_1 \(id=\?\)/.test(d)), said);
    assert.ok(!last.some((d) => /^SCAN (l|x)\b/.test(d)), said);
    const counts = plan(CLAIM_COUNTS_SQL);
    assert.ok(counts.some((d) => /^SEARCH lead_review_requests USING INDEX idx_lead_review_requests_status \(status=\?\)/.test(d)), `${when}: ${counts.join(' | ')}`);
  }
});
