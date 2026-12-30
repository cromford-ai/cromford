// BH-8922 T9: the knobs of the tracker intake. A knob is a seed row
// (schema.d/*-bh-8922-hosted-board-intake.sql) and a code fallback, and the two
// must say the same number.
//   K1 the seed rows and their values
//   K2 each hosted_board.* and retention fallback in the worker is its seed
//   K3 each knob of the box lane has one row, and its registry default
//      (catalog/lanes.d/board-intake.knobs.d/) and the fallback in
//      bin/lib/hosted-board-intake.sh are that value
//   K4 the mirror and adopt are off after a deploy
// tests/hosted-board-intake.bh-8922-test.sh part `knobs` runs the lane on the rows.
import test from 'node:test';
import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { openDb } from './lib/d1-sqlite.bh-1030.js';
import { INTAKE_KNOB_DEFAULTS, TRACKER_WRITES_SHOWN, mirrorState } from '../src/lib/hosted-board-intake.js';
import RETENTION from '../src/routes/retention.d/bh-8922-hosted-board-tracker-writes.js';

const ROOT = fileURLToPath(new URL('../../../', import.meta.url));
const SEEDS = {
  'hosted_board.adopt_enabled': '0',
  'hosted_board.intake_lease_s': '300',
  'hosted_board.intake_overlap_s': '60',
  'hosted_board.intake_stale_hours': '24',
  'hosted_board.intake_stale_reads_max': '10',
  'hosted_board.tracker_error_max_chars': '300',
  'hosted_board.tracker_writes_shown': '10',
  'lane.board-intake.board_intake_alert_after': '3',
  'lane.board-intake.board_intake_apply_max_bytes': '100000',
  'lane.board-intake.board_intake_gh_timeout_s': '30',
  'lane.board-intake.board_intake_list_max': '1000',
  'lane.board-intake.board_intake_reads_max': '60',
  'retention.hosted_board_tracker_writes.days': '90',
};
async function rows(t) {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return null; }
  return new Map(o.db.prepare("SELECT key, value FROM settings WHERE note LIKE 'BH-8922:%'").all().map((r) => [r.key, r.value]));
}

test('K1 every knob of the intake has its seed row', async (t) => {
  const got = await rows(t); if (!got) return;
  assert.deepEqual(Object.fromEntries([...got].sort()), Object.fromEntries(Object.entries(SEEDS).sort()));
});

test('K2 the fallbacks of the worker are the seeds', async (t) => {
  const got = await rows(t); if (!got) return;
  for (const [key, def] of Object.entries(INTAKE_KNOB_DEFAULTS)) assert.equal(got.get(key), String(def), key);
  assert.equal(got.get('hosted_board.tracker_writes_shown'), String(TRACKER_WRITES_SHOWN));
  assert.equal(RETENTION.length, 1);
  assert.equal(got.get(RETENTION[0].key), String(RETENTION[0].def));
});

test('K3 the registry defaults and the fallbacks of the lane are the seeds', async (t) => {
  const got = await rows(t); if (!got) return;
  const dir = `${ROOT}catalog/lanes.d/board-intake.knobs.d/`;
  const knobs = readdirSync(dir).map((f) => JSON.parse(readFileSync(dir + f, 'utf8')));
  const rowOf = (env) => `lane.board-intake.${env.toLowerCase()}`;
  assert.deepEqual(knobs.map((k) => rowOf(k.env)).sort(), [...got.keys()].filter((k) => k.startsWith('lane.')).sort());
  for (const k of knobs) {
    assert.equal(got.get(rowOf(k.env)), String(k.default), k.env);
    assert.ok(k.default >= k.min && k.default <= k.max, `${k.env}: the default is in its own range`);
    const reads = [...readFileSync(ROOT + k.read_in, 'utf8').matchAll(new RegExp(`hbi_knob "\\$\\{${k.env}:-\\}" (\\d+)\\)`, 'g'))];
    assert.deepEqual(reads.map((m) => Number(m[1])), [k.default], `${k.env}: one read in ${k.read_in}, with this fallback`);
  }
});

test('K4 after a deploy no project is mirrored and adopt is off', async (t) => {
  const o = await openDb();
  if (!o) { t.skip('node:sqlite unavailable'); return; }
  assert.equal(o.db.prepare("SELECT COUNT(*) AS n FROM settings WHERE key LIKE 'tracker_mirror.%'").get().n, 0);
  assert.equal(mirrorState(undefined), 'off');
  assert.notEqual(o.db.prepare("SELECT value FROM settings WHERE key='hosted_board.adopt_enabled'").get().value, '1');
});
