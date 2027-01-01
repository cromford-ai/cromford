// BH-11929: the seeds of the send-money lens, over the REAL composed schema.
//
//   W1  the five review.specialist.send-money.* rows equal the TSV, each at most 256
//       characters (the limit of the console CONFIG screen)
//   W2  route review-send-money is the review-access ladder, with its codex rung, and
//       stage.review-send-money has one rung 0 on claude; a second apply adds nothing,
//       and a role that an operator changed is not put back
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { jobsSchemaSql } from './lib/jobs-schema.js';

const TSV = new URL('../../../catalog/review-specialists.tsv', import.meta.url);
const SKIP = (await openDb()) === null && 'node:sqlite unavailable in this runtime';
const ladder = (db, role) => db.prepare('SELECT position, model, runner FROM model_routes WHERE project IS NULL AND role=? ORDER BY position')
  .all(role).map((r) => ({ ...r }));

test('W1 the trigger rows equal the TSV', { skip: SKIP }, async () => {
  const { db } = await openDb();
  const want = readFileSync(TSV, 'utf8').split('\n').map((l) => l.split('\t')).filter(([lens]) => lens === 'send-money')
    .map(([lens, rule, match, reason]) => [`review.specialist.${lens}.${rule}`, match, reason]);
  assert.deepEqual(want.map(([k]) => k.split('.').pop()), ['money-diff', 'send-diff', 'send-path', 'ticket', 'vendor-diff']);
  const got = db.prepare("SELECT key, value, note FROM settings WHERE key LIKE 'review.specialist.send-money.%' ORDER BY key").all()
    .map((r) => [r.key, r.value, r.note]);
  assert.deepEqual(got, want);
  for (const [k, v] of got) assert.ok(v.length <= 256, `${k} has ${v.length} characters`);
});

test('W2 the route copies review-access, once, and an operator wins', { skip: SKIP }, async () => {
  const { db } = await openDb();
  const sql = jobsSchemaSql();
  const access = ladder(db, 'review-access');
  assert.ok(access.length > 0);
  assert.deepEqual(ladder(db, 'review-send-money'), access);
  assert.ok(access.some((r) => r.runner === 'codex'), 'a rung of another vendor');
  const stage = ladder(db, 'stage.review-send-money');
  assert.deepEqual(stage, ladder(db, 'stage.review-access'));
  assert.deepEqual(stage.map((r) => [r.position, r.runner]), [[0, 'claude']]);
  db.exec(sql);
  assert.deepEqual(ladder(db, 'review-send-money'), access, 'a second apply adds nothing');
  assert.equal(ladder(db, 'stage.review-send-money').length, 1);
  // An operator cut the ladder to one rung: the rest is not added again.
  db.exec("DELETE FROM model_routes WHERE role='review-send-money' AND position > 0");
  db.exec(sql);
  assert.equal(ladder(db, 'review-send-money').length, 1);
  // An operator removed both roles: the change rows keep them out.
  for (const role of ['review-send-money', 'stage.review-send-money']) {
    db.prepare('DELETE FROM model_routes WHERE role=?').run(role);
    db.prepare("INSERT INTO model_route_changes (scope, project, role, position, actor, at) VALUES ('hub', NULL, ?, 0, 'op', 't')").run(role);
  }
  db.exec(sql);
  assert.deepEqual(ladder(db, 'review-send-money'), []);
  assert.deepEqual(ladder(db, 'stage.review-send-money'), []);
});
