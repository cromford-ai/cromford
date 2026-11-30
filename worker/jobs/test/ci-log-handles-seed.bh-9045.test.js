import test from 'node:test';
import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { DatabaseSync } from 'node:sqlite';
import { jobsSchemaSql } from './lib/jobs-schema.js';

// BH-9045 (C0) — the CI log handle knobs and the ci.log-reader route. The
// suite runs against THE SQL THAT SHIPS (the composed schema.d/). It reads only
// worker/jobs/ files (tests/cross-tree-rows.bh-8573-test.sh); the shell suite
// tests/br-ci-log-handle.bh-9045-test.sh (L1) checks the resolver fragment.
const SCHEMA = jobsSchemaSql();
const SCHEMA_D = fileURLToPath(new URL('../schema.d/', import.meta.url));
const FRAGMENT = readdirSync(SCHEMA_D).find((n) => /-bh-9045-ci-log-handles\.sql$/.test(n));

const openDb = () => { const db = new DatabaseSync(':memory:'); db.exec(SCHEMA); return db; };
const ladder = (db, role) => db.prepare(
  'SELECT position, model, runner FROM model_routes WHERE project IS NULL AND role = ? ORDER BY position',
).all(role).map((r) => `${r.position}:${r.model}:${r.runner}`);
const setting = (db, k) => db.prepare('SELECT value FROM settings WHERE key = ?').get(k)?.value;

const WANT = {
  'ci_log_handles.enabled': '0',
  'ci_log_handles.summary_max_bytes': '2000',
  'ci_log_handles.file_max_bytes': '2000000',
  'ci_log_handles.reader_input_bytes': '60000',
  'ci_log_handles.call_budget_usd': '0.05',
  'ci_log_handles.call_timeout_s': '120',
};

test('R1: ci.log-reader and stage.ci-log-reader are exactly review.trivial claude rung 0; no model literal', () => {
  assert.ok(FRAGMENT, 'worker/jobs/schema.d/<stamp>-bh-9045-ci-log-handles.sql');
  const db = openDb();
  const triv0 = ladder(db, 'review.trivial').find((r) => r.startsWith('0:') && r.endsWith(':claude'));
  assert.ok(triv0, 'review.trivial has a claude rung 0 to copy');
  assert.deepEqual(ladder(db, 'ci.log-reader'), [triv0]);
  assert.deepEqual(ladder(db, 'stage.ci-log-reader'), [triv0]);
  db.close();
  assert.doesNotMatch(readFileSync(`${SCHEMA_D}${FRAGMENT}`, 'utf8'), /claude-[a-z]+-\d/);
});

test('R2: an operator route edit and a tombstone survive a re-apply', () => {
  const db = openDb();
  db.prepare("UPDATE model_routes SET model = 'op-model', updated_by = 'op' WHERE project IS NULL AND role = 'ci.log-reader'").run();
  db.exec(SCHEMA);
  assert.deepEqual(ladder(db, 'ci.log-reader'), ['0:op-model:claude']);
  db.prepare("DELETE FROM model_routes WHERE project IS NULL AND role = 'ci.log-reader'").run();
  db.prepare(`INSERT INTO model_route_changes (scope, project, role, position, before_model, before_runner, actor, reason, at)
              VALUES ('hub', NULL, 'ci.log-reader', 0, 'x', 'claude', 'op', 'removed by hand', '2026-11-20T10:00:00Z')`).run();
  db.exec(SCHEMA);
  assert.deepEqual(ladder(db, 'ci.log-reader'), []);
  db.close();
});

test('S1: a fresh DB has the six rows with their seed values, and no project row', () => {
  const db = openDb();
  for (const [k, v] of Object.entries(WANT)) assert.equal(setting(db, k), v, k);
  const extra = db.prepare("SELECT key FROM settings WHERE key LIKE 'ci_log_handles.%'").all().map((r) => r.key).sort();
  assert.deepEqual(extra, Object.keys(WANT).sort());
  assert.equal(setting(db, 'ci_log_handles.cromford.enabled'), undefined);
  db.close();
});

test('S2: an operator value survives a re-apply', () => {
  const db = openDb();
  db.prepare("UPDATE settings SET value = '1', actor = 'op' WHERE key = 'ci_log_handles.enabled'").run();
  db.prepare("UPDATE settings SET value = '900' WHERE key = 'ci_log_handles.summary_max_bytes'").run();
  db.exec(SCHEMA);
  assert.equal(setting(db, 'ci_log_handles.enabled'), '1');
  assert.equal(setting(db, 'ci_log_handles.summary_max_bytes'), '900');
  db.close();
});
