// BH-9958 (BH-9924.10): the two reads behind the console FLOW panel, through
// the REAL worker.fetch over the composed jobs schema (the node:sqlite D1 shim).
//
//   P1   250 waiting rows for `a`, 3 for `b`: ?project=a answers 200 rows in
//        `since` order, truncated:true; b answers 3; c answers 0 (wrong project)
//   P2   400 on a bad project or ticket; 401 without the bearer; a D1 failure
//        is 503 naming the table
//   P3   actions: newest first, at most flow_agent.actions_limit, that ticket only
//   P4   EXPLAIN QUERY PLAN at 50,000 flow_actions and 5,000 flow_waiting rows:
//        the panel uses idx_flow_waiting_project_since and SEARCH
//        idx_flow_actions_ticket_created; the actions read uses
//        idx_flow_actions_ticket_created; no SCAN flow_actions
//   P5   saved_min_est: done + flow_agent.saved_min.pr_conflict 30 -> 30; done
//        with no code row -> saved_min_default 60; would -> null
//   RT1  claim + record through the contract routes, PUT the waiting set, then
//        the panel row shows the last action and outcome and actions lists it
//   SEED every seed row of the bh-9958 fragment reads back with actor seed;
//        both model route rows copy stage.execute rung 0; no settings key holds
//        flow_diagnose or flow-diagnose
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import worker from '../src/index.js';
import { openDb } from './lib/d1-sqlite.bh-1030.js';

const SECRET = 'test-secret-fixture';
const FRAGMENT = new URL('../schema.d/202611281530-bh-9958-flow-agent-seeds.sql', import.meta.url);
const req = (env, method, path, body, { bearer = true } = {}) => worker.fetch(new Request(`https://jobs.test${path}`, {
  method,
  headers: { ...(bearer ? { authorization: `Bearer ${SECRET}` } : {}), 'content-type': 'application/json' },
  ...(body === undefined ? {} : { body: JSON.stringify(body) }),
}), { ...env, HARNESS_SECRET: SECRET }).then(async (res) => ({ status: res.status, text: await res.text() }))
  .then((r) => ({ ...r, body: (() => { try { return JSON.parse(r.text); } catch { return null; } })() }));
const iso = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, 'Z');
const BASE = Date.UTC(2026, 10, 20);
let seq = 0;
const addWaiting = (db, project, ticket, sinceMs, code = 'unknown', evidence = null) => db.prepare(
  'INSERT INTO flow_waiting (project, ticket_key, cause_code, since, episode, evidence, seen_at) VALUES (?,?,?,?,?,?,?)',
).run(project, ticket, code, iso(sinceMs), iso(sinceMs), evidence, iso(BASE + 86400e3));
const addAction = (db, project, ticket, code, outcome, atMs, detail = null) => db.prepare(
  `INSERT INTO flow_actions (decision_key, project, ticket_key, code, action, episode, outcome, detail, created_at, updated_at)
   VALUES (?,?,?,?,?,?,?,?,?,?)`,
).run((++seq).toString(16).padStart(64, '0'), project, ticket, code, code, 'ep', outcome, detail, iso(atMs), iso(atMs));
const setting = (db, key, value) => db.prepare(
  "INSERT INTO settings (key,value,note,actor,updated_at) VALUES (?,?,'t','test','2026-11-28T00:00:00Z') ON CONFLICT(key) DO UPDATE SET value=excluded.value",
).run(key, String(value));

test('BH-9958 flow-agent panel routes', async (t) => {
  const probe = await openDb();
  if (probe === null) { t.skip('node:sqlite unavailable in this runtime'); return; }

  await t.test('P1 the panel is bounded, ordered by since, and scoped to the project', async () => {
    const { DB, db } = await openDb();
    // inserted newest first, so the answer order comes from ORDER BY since
    for (let i = 249; i >= 0; i--) addWaiting(db, 'a', `A-${i}`, BASE + i * 60e3);
    for (let i = 0; i < 3; i++) addWaiting(db, 'b', `B-${i}`, BASE + i * 60e3, 'pr_conflict', 'state:x,unread:a+b');
    const a = await req({ DB }, 'GET', '/api/flow-agent/panel?project=a');
    assert.equal(a.status, 200, a.text);
    assert.equal(a.body.project, 'a');
    assert.equal(a.body.rows.length, 200);
    assert.equal(a.body.limit, 200);
    assert.equal(a.body.truncated, true);
    assert.equal(typeof a.body.as_of, 'string');
    assert.deepEqual(a.body.rows.slice(0, 3).map((r) => r.ticket_key), ['A-0', 'A-1', 'A-2']);
    const since = a.body.rows.map((r) => r.since);
    assert.deepEqual([...since].sort(), since);
    assert.ok(a.body.rows.every((r) => r.project === 'a'));
    const b = await req({ DB }, 'GET', '/api/flow-agent/panel?project=b');
    assert.equal(b.status, 200, b.text);
    assert.equal(b.body.rows.length, 3);
    assert.equal(b.body.truncated, false);
    const r0 = b.body.rows[0];
    assert.deepEqual(Object.keys(r0).sort(), ['cause_code', 'episode', 'evidence', 'last_action', 'last_at', 'last_code',
      'last_outcome', 'project', 'saved_min_est', 'seen_at', 'since', 'ticket_key'].sort());
    assert.equal(r0.evidence, 'state:x,unread:a+b');
    assert.equal(r0.cause_code, 'pr_conflict');
    assert.equal(r0.last_outcome, null);
    assert.equal(r0.saved_min_est, null);
    const c = await req({ DB }, 'GET', '/api/flow-agent/panel?project=c');
    assert.equal(c.status, 200, c.text);
    assert.deepEqual(c.body.rows, []);
    // the limit is the settings row flow_agent.panel_limit
    const fresh = await openDb();
    for (let i = 0; i < 5; i++) addWaiting(fresh.db, 'a', `A-${i}`, BASE + i * 60e3);
    setting(fresh.db, 'flow_agent.panel_limit', 2);
    const lim = await req({ DB: fresh.DB }, 'GET', '/api/flow-agent/panel?project=a');
    assert.equal(lim.body.rows.length, 2);
    assert.equal(lim.body.limit, 2);
    assert.equal(lim.body.truncated, true);
  });

  await t.test('P2 bad input is 400, no bearer is 401, a D1 failure is 503', async () => {
    const { DB, db } = await openDb();
    for (const p of ['/api/flow-agent/panel', '/api/flow-agent/panel?project=Bad%20Name', '/api/flow-agent/panel?project=-x',
      '/api/flow-agent/actions?ticket=K-1', '/api/flow-agent/actions?project=a', '/api/flow-agent/actions?project=a&ticket=K%201']) {
      const r = await req({ DB }, 'GET', p);
      assert.equal(r.status, 400, `${p} -> ${r.status} ${r.text}`);
      assert.ok(r.body.field === 'project' || r.body.field === 'ticket', r.text);
    }
    for (const p of ['/api/flow-agent/panel?project=a', '/api/flow-agent/actions?project=a&ticket=K-1']) {
      const r = await req({ DB }, 'GET', p, undefined, { bearer: false });
      assert.equal(r.status, 401, `${p} without the bearer -> ${r.status}`);
    }
    db.exec('DROP TABLE flow_actions');
    for (const p of ['/api/flow-agent/panel?project=a', '/api/flow-agent/actions?project=a&ticket=K-1']) {
      const r = await req({ DB }, 'GET', p);
      assert.equal(r.status, 503, `${p} -> ${r.status} ${r.text}`);
    }
  });

  await t.test('P3 actions: newest first, bounded, that ticket only', async () => {
    const { DB, db } = await openDb();
    for (let i = 0; i < 60; i++) addAction(db, 'a', 'K-1', 'pr_conflict', i % 2 ? 'done' : 'would', BASE + i * 60e3, `d${i}`);
    addAction(db, 'a', 'K-2', 'pr_conflict', 'done', BASE + 999 * 60e3);
    addAction(db, 'b', 'K-1', 'pr_conflict', 'done', BASE + 999 * 60e3);
    const r = await req({ DB }, 'GET', '/api/flow-agent/actions?project=a&ticket=K-1');
    assert.equal(r.status, 200, r.text);
    assert.equal(r.body.project, 'a');
    assert.equal(r.body.ticket, 'K-1');
    assert.equal(r.body.limit, 50);
    assert.equal(r.body.rows.length, 50);
    assert.equal(r.body.rows[0].detail, 'd59');
    const at = r.body.rows.map((x) => x.created_at);
    assert.deepEqual([...at].sort().reverse(), at);
    assert.deepEqual(Object.keys(r.body.rows[0]).sort(), ['action', 'after_state', 'before_state', 'code', 'created_at',
      'detail', 'id', 'outcome', 'updated_at'].sort());
    const fresh = await openDb();
    addAction(fresh.db, 'a', 'K-1', 'pr_conflict', 'done', BASE);
    addAction(fresh.db, 'a', 'K-1', 'pr_conflict', 'done', BASE + 60e3);
    setting(fresh.db, 'flow_agent.actions_limit', 1);
    const lim = await req({ DB: fresh.DB }, 'GET', '/api/flow-agent/actions?project=a&ticket=K-1');
    assert.equal(lim.body.rows.length, 1);
    assert.equal(lim.body.limit, 1);
  });

  await t.test('P4 EXPLAIN at 50,000 flow_actions and 5,000 flow_waiting rows uses the named indexes', async () => {
    const { db } = await openDb();
    db.exec('BEGIN');
    const outcomes = ['done', 'failed', 'would', 'refused', 'claimed', 'escalated'];
    const ins = db.prepare(`INSERT INTO flow_actions (decision_key, project, ticket_key, code, action, episode, outcome, created_at, updated_at)
      VALUES (?,?,?,?,?,?,?,?,?)`);
    for (let i = 0; i < 50000; i++) {
      const at = iso(Date.UTC(2026, 10, 24) - (50000 - i) * 600e3);
      ins.run(i.toString(16).padStart(64, '0'), `proj-${i % 10}`, `BH-${Math.floor(i / 10) % 2000}`, 'ready_not_queued', 'ready_not_queued', 'ep', outcomes[i % 6], at, at);
    }
    const w = db.prepare('INSERT INTO flow_waiting (project, ticket_key, cause_code, since, episode, evidence, seen_at) VALUES (?,?,?,?,?,?,?)');
    for (let i = 0; i < 5000; i++) w.run(`proj-${i % 10}`, `BH-${i}`, 'unknown', iso(BASE + i * 60e3), 'ep', null, '2026-11-24T00:00:00Z');
    db.exec('COMMIT');
    db.exec('ANALYZE');
    const P = await import('../src/routes/flow-agent-panel.js');
    const plan = (sql, ...b) => db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all(...b).map((x) => x.detail);
    let l = plan(P.PANEL_SQL, 'proj-1', 201);
    console.log(`EXPLAIN PANEL_SQL: ${l.join(' | ')}`);
    assert.deepEqual(l.filter((x) => /^SCAN flow_actions/.test(x)), [], l.join(' | '));
    assert.ok(l.some((x) => /flow_waiting USING (COVERING )?INDEX idx_flow_waiting_project_since \(project=\?\)/.test(x)), l.join(' | '));
    assert.ok(l.some((x) => /SEARCH x USING (COVERING )?INDEX idx_flow_actions_ticket_created \(project=\? AND ticket_key=\?\)/.test(x)), l.join(' | '));
    l = plan(P.ACTIONS_SQL, 'proj-1', 'BH-1', 50);
    console.log(`EXPLAIN ACTIONS_SQL: ${l.join(' | ')}`);
    assert.deepEqual(l.filter((x) => /^SCAN flow_/.test(x)), [], l.join(' | '));
    assert.ok(l.some((x) => /SEARCH flow_actions USING INDEX idx_flow_actions_ticket_created \(project=\? AND ticket_key=\?\)/.test(x)), l.join(' | '));
  });

  await t.test('P5 saved_min_est comes from the settings rows, only for done', async () => {
    const { DB, db } = await openDb();
    setting(db, 'flow_agent.saved_min.pr_conflict', 30);
    addWaiting(db, 'a', 'K-1', BASE); addAction(db, 'a', 'K-1', 'pr_conflict', 'done', BASE + 60e3);
    addWaiting(db, 'a', 'K-2', BASE + 60e3); addAction(db, 'a', 'K-2', 'ready_not_queued', 'done', BASE + 60e3);
    addWaiting(db, 'a', 'K-3', BASE + 120e3); addAction(db, 'a', 'K-3', 'pr_conflict', 'would', BASE + 60e3);
    // K-4: an older done, then a newer failed: the last action is failed, no saved minutes
    addWaiting(db, 'a', 'K-4', BASE + 180e3);
    addAction(db, 'a', 'K-4', 'pr_conflict', 'done', BASE); addAction(db, 'a', 'K-4', 'pr_conflict', 'failed', BASE + 60e3);
    const r = await req({ DB }, 'GET', '/api/flow-agent/panel?project=a');
    assert.equal(r.status, 200, r.text);
    const by = Object.fromEntries(r.body.rows.map((x) => [x.ticket_key, x]));
    assert.equal(by['K-1'].saved_min_est, 30);
    assert.equal(by['K-2'].saved_min_est, 60);
    assert.equal(by['K-3'].saved_min_est, null);
    assert.equal(by['K-3'].last_outcome, 'would');
    assert.equal(by['K-4'].last_outcome, 'failed');
    assert.equal(by['K-4'].saved_min_est, null);
  });

  await t.test('RT1 written through the contract routes, read back through both GETs', async () => {
    const { DB } = await openDb();
    const dk = 'e'.repeat(64);
    let r = await req({ DB }, 'POST', '/api/flow-agent/claim', {
      decision_key: dk, project: 'project-3', ticket_key: 'TK-7', code: 'pr_conflict', action: 'pr_conflict',
      episode: '2026-11-28T00:00:00Z', before: 'pr:dirty',
    });
    assert.equal(r.status, 200, r.text);
    r = await req({ DB }, 'POST', '/api/flow-agent/record', { decision_key: dk, outcome: 'done', after: 'round:12', detail: 'queued 12' });
    assert.equal(r.status, 200, r.text);
    r = await req({ DB }, 'PUT', '/api/flow-agent/waiting', {
      project: 'project-3',
      rows: [{ key: 'TK-7', code: 'pr_conflict', since: '2026-11-28T00:00:00Z', episode: '2026-11-28T00:00:00Z', evidence: 'pr:#5 dirty,files:a.sh' }],
    });
    assert.equal(r.status, 200, r.text);
    const p = await req({ DB }, 'GET', '/api/flow-agent/panel?project=project-3');
    assert.equal(p.status, 200, p.text);
    assert.equal(p.body.rows.length, 1);
    const row = p.body.rows[0];
    assert.equal(row.ticket_key, 'TK-7');
    assert.equal(row.cause_code, 'pr_conflict');
    assert.equal(row.evidence, 'pr:#5 dirty,files:a.sh');
    assert.equal(row.last_action, 'pr_conflict');
    assert.equal(row.last_code, 'pr_conflict');
    assert.equal(row.last_outcome, 'done');
    assert.equal(row.saved_min_est, 60);
    const a = await req({ DB }, 'GET', '/api/flow-agent/actions?project=project-3&ticket=TK-7');
    assert.equal(a.status, 200, a.text);
    assert.equal(a.body.rows.length, 1);
    assert.equal(a.body.rows[0].outcome, 'done');
    assert.equal(a.body.rows[0].detail, 'queued 12');
    assert.equal(a.body.rows[0].before_state, 'pr:dirty');
    assert.equal(a.body.rows[0].after_state, 'round:12');
  });

  await t.test('SEED every seed row reads back; both model routes copy stage.execute rung 0', async () => {
    const { db } = await openDb();
    const want = {
      'flow_agent.diagnose_timeout_s': '120', 'flow_agent.pr_comment_max': '500',
      'flow_agent.panel_limit': '200', 'flow_agent.actions_limit': '50',
      'retention.flow_actions.days': '180', 'retention.flow_waiting.days': '7',
    };
    for (const [k, v] of Object.entries(want)) {
      const row = db.prepare('SELECT value, actor, note FROM settings WHERE key=?').get(k);
      assert.ok(row, `no seed row ${k}`);
      assert.equal(row.value, v, k);
      assert.equal(row.actor, 'seed', k);
      assert.match(row.note, /reader .*fallback/i, k);
    }
    const exec0 = db.prepare("SELECT model, runner FROM model_routes WHERE project IS NULL AND role='stage.execute' AND position=0").get();
    assert.ok(exec0, 'stage.execute rung 0 is seeded');
    for (const role of ['flow.diagnose', 'stage.flow-diagnose']) {
      const rows = db.prepare('SELECT position, model, runner, updated_by FROM model_routes WHERE project IS NULL AND role=?').all(role);
      assert.equal(rows.length, 1, role);
      assert.deepEqual({ ...rows[0] }, { position: 0, model: exec0.model, runner: exec0.runner, updated_by: 'seed' }, role);
    }
    assert.equal(db.prepare("SELECT COUNT(*) AS n FROM settings WHERE instr(key, 'flow_diagnose') > 0 OR instr(key, 'flow-diagnose') > 0").get().n, 0);
    const frag = readFileSync(FRAGMENT, 'utf8');
    assert.doesNotMatch(frag, /claude-|CREATE TABLE/i);
    // a re-apply changes nothing
    const count = () => db.prepare('SELECT (SELECT COUNT(*) FROM settings) + (SELECT COUNT(*) FROM model_routes) AS n').get().n;
    const before = count();
    db.exec(frag);
    assert.equal(count(), before);
  });
});
