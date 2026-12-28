import test from 'node:test';
import assert from 'node:assert/strict';
import { render } from 'preact-render-to-string';
import { h } from 'preact';
import { flakeRows } from '../src/lib/ci-health.js';
import { sortRows } from '../src/lib/sort.js';
import { CiHealthView, flakeTermColumns } from '../src/screens/CiHealth.js';

// BH-11760 (Part B): a quarantine row carries an owner and a deadline. The /ci
// FLAKES table shows them (sortable), marks an overdue row, and scrolls in its
// own container. Unique repo name per run, no shared state. The owner of a
// console ON is stamped by the coord proxy (tests/quarantine-owner.bh-11760.test.js).

const RUN = `example-org/terms-${process.pid}-${Date.now()}`; // determinism: ok a unique run id only, never a time the test asserts on
const NOW = Date.parse('2026-12-13T12:00:00Z');
const PAST = '2026-12-01T00:00:00Z';
const FUTURE = '2026-12-20T00:00:00Z';

const flake = (repo, test, head, day = '2026-12-10') =>
  ({ repo, workflow: 'harness-ci', test, head, kind: 'flake', day, created_at: `${day}T10:00:00Z` });
const qrow = (repo, test, extra = {}) =>
  ({ repo, test, active: 1, actor: 'console', reason: 'flaky', updated_at: '2026-12-01T00:00:00Z', ...extra });

const loaded = (data) => ({ data, error: null, loading: false, reload: () => {} });
const view = (props) => render(h(CiHealthView, {
  onToggle: () => {}, onOpen: () => {}, pending: null, msg: null, nowMs: NOW,
  health: loaded({ rows: [] }), flakes: loaded({ flakes: [] }), quarantine: loaded({ rows: [] }), ...props
}));

// The FLAKES section's own markup: everything after its title.
const flakesSection = (out) => out.slice(out.indexOf(`FLAKES · ${RUN}`));

const quarantine = { rows: [
  qrow(RUN, 'late', { owner: 'operator', deadline: PAST }),
  qrow(RUN, 'soon', { owner: 'dana', deadline: FUTURE }),
  qrow(RUN, 'legacy'),
] };
const flakes = { flakes: [flake(RUN, 'late', 'A'), flake(RUN, 'soon', 'B'), flake(RUN, 'legacy', 'C'), flake(RUN, 'free', 'D')] };

test('C1 the FLAKES table has OWNER and DEADLINE headers, sortable, and the values', () => {
  const out = flakesSection(view({ repo: RUN, repoFlakes: loaded(flakes), repoQuarantine: loaded(quarantine) }));
  for (const label of ['OWNER', 'DEADLINE']) {
    assert.match(out, new RegExp(`<th\\b[^>]*aria-sort="[^"]*"[^>]*>(?:(?!</th>).)*${label}`, 's'), `${label} header is sortable`);
  }
  assert.ok(out.includes('dana'));
  assert.ok(out.includes('operator'));
  assert.ok(out.includes('2026-12-20'), 'the deadline date is shown');
});

test('C2 the DEADLINE sort orders by date; a legacy row has no owner and shows —', () => {
  const { rows } = flakeRows(flakes, quarantine, RUN, NOW);
  const by = Object.fromEntries(rows.map((r) => [r.test, r]));
  assert.equal(by.late.owner, 'operator');
  assert.equal(by.late.deadline, PAST);
  assert.equal(by.legacy.owner, null);
  assert.equal(by.legacy.deadline, null);
  const deadline = flakeTermColumns.find((c) => c.key === 'deadline');
  const owner = flakeTermColumns.find((c) => c.key === 'owner');
  assert.equal(typeof deadline.sort, 'function');
  assert.equal(typeof owner.sort, 'function');
  assert.deepEqual(sortRows(rows, deadline.sort, 'asc').map((r) => r.test).slice(0, 2), ['late', 'soon']);
  assert.deepEqual(sortRows(rows, deadline.sort, 'desc').map((r) => r.test).slice(0, 2), ['soon', 'late'], 'desc puts the later deadline first');
  assert.deepEqual(sortRows(rows, owner.sort, 'asc').map((r) => r.test).slice(0, 2), ['soon', 'late'], 'owner order differs from deadline order');
  assert.equal(render(owner.cell(by.legacy)), '—');
  const legacyRow = flakesSection(view({ repo: RUN, repoFlakes: loaded(flakes), repoQuarantine: loaded(quarantine) }))
    .match(/<tr\b[^>]*>(?:(?!<\/tr>).)*legacy(?:(?!<\/tr>).)*<\/tr>/s);
  assert.ok(legacyRow && legacyRow[0].includes('—'), 'the legacy row shows —');
});

test('C3 a past deadline is overdue and marked; a future deadline is not', () => {
  const { rows } = flakeRows(flakes, quarantine, RUN, NOW);
  const by = Object.fromEntries(rows.map((r) => [r.test, r]));
  assert.equal(by.late.overdue, true);
  assert.equal(by.soon.overdue, false);
  assert.equal(by.legacy.overdue, false);
  assert.equal(by.free.overdue, false, 'a test not quarantined is never overdue');
  const out = flakesSection(view({ repo: RUN, repoFlakes: loaded(flakes), repoQuarantine: loaded(quarantine) }));
  const rowOf = (t) => (out.match(new RegExp(`<tr\\b[^>]*>(?:(?!</tr>).)*>${t}</button>(?:(?!</tr>).)*</tr>`, 's')) || [''])[0];
  assert.match(rowOf('late'), /^<tr class="[^"]*overdue/);
  assert.match(rowOf('late'), /tag tag--bad[^>]*>OVERDUE/);
  assert.doesNotMatch(rowOf('soon'), /OVERDUE/);
  assert.doesNotMatch(rowOf('soon'), /^<tr class="[^"]*overdue/);
});

test('C4 the FLAKES table scrolls inside its own wide tablewrap', () => {
  const out = flakesSection(view({ repo: RUN, repoFlakes: loaded(flakes), repoQuarantine: loaded(quarantine) }));
  assert.match(out, /^(?:(?!<table).)*class="tablewrap tablewrap--wide"/s);
});
