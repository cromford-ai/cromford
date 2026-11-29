import test from 'node:test';
import assert from 'node:assert/strict';
import { h } from 'preact';

// BH-9395: one line per finding. The pure formatter (lib/staff-finding-state.js)
// is driven directly; AgentDetailView, StaffAgentView and StaffFindingView
// render server-side with fixtures in the shapes the jobs worker answers
// (routes/staff-screen.js, routes/staff-activity.js).
//
//   U1 stateLine for an `on` row with a seen row
//   U2 stateLine for an `off` row
//   U3 no state is ''; an unparseable time is n/a, never now
//   U4 /staff/<agent> OPEN FINDINGS shows "still on, last checked 14:05Z" in
//      the row that links the finding; the header labels do not change
//   U5 LAST HEARTBEAT shows "last checked HH:MMZ"
//   U6 /staff/finding/<id> STATE HISTORY: every header sortable, the cap note;
//      activityRows maps a finding.state event to KIND state

globalThis.window = globalThis.window || {
  location: { pathname: '/staff', search: '' },
  dispatchEvent() {}, addEventListener() {}, removeEventListener() {},
  history: { pushState() {}, replaceState() {} }, scrollTo() {}
};

const { stateLine, hhmmz, stateEventSummary } = await import('../src/lib/staff-finding-state.js');
const { activityRows } = await import('../src/lib/staff-activity.js');
const { AgentDetailView, StaffAgentView, StaffFindingView } = await import('../src/screens/Staff.js');
const { render } = await import('preact-render-to-string');

const ok = (data) => ({ data, error: null, loading: false, reload() {} });
const section = (out, title) => {
  const i = out.indexOf(`>${title}</span>`);
  assert.ok(i >= 0, `section ${title}`);
  const j = out.indexOf('class="section"', i);
  return out.slice(i, j < 0 ? undefined : j);
};
const tbody = (out) => (out.split('<tbody>')[1] || '').split('</tbody>')[0];
const headers = (out) => [...out.matchAll(/<th\b([^>]*)>([\s\S]*?)<\/th>/g)].map((m) => ({ attrs: m[1], inner: m[2] }));
const labelOf = (inner) => inner.replace(/<[^>]+>/g, '').replace(/[↑↓]/g, '').trim();
const text = (html) => html.replace(/<!--.*?-->/g, '').replace(/<[^>]+>/g, '').replace(/&#x2014;|&mdash;/g, '—');

const ROSTER = {
  agents: [{ name: 'watchman', kind: 'staff', role: 'security', accountable: 'operator@example.com', autonomy: 'automation', cap: 'augmentation', status: 'active', open_findings: 2, precision: null, spend_usd: null, last_tick_at: '2026-11-10T14:05:09Z' }],
  sources: {}, as_of: '2026-11-10T15:00:00Z'
};
const base = { agent: 'watchman', source_kind: 'alert', source_url: 'https://example.com/alerts/fixture-1', status: 'claimed', ticket_url: null, observed_at: '2026-11-10T12:59:00Z', claimed_at: '2026-11-10T13:00:00Z', updated_at: '2026-11-10T13:00:00Z' };
const FINDINGS = {
  agent: 'watchman',
  findings: [
    { ...base, id: 12, fingerprint: 'c'.repeat(64), title: 'Token in a log line', seen_count: 3, first_seen_at: '2026-11-10T13:00:00Z', last_checked_at: '2026-11-10T14:05:09Z', state: 'on', severity: null, state_at: '2026-11-10T13:00:00Z' },
    { ...base, id: 11, fingerprint: 'd'.repeat(64), title: 'Dead feed: otter', seen_count: 2, first_seen_at: '2026-11-10T12:00:00Z', last_checked_at: '2026-11-10T13:00:00Z', state: 'off', severity: null, state_at: '2026-11-10T15:30:00Z' },
    { ...base, id: 10, fingerprint: 'e'.repeat(64), title: 'Legacy finding', seen_count: null, first_seen_at: null, last_checked_at: null, state: null, severity: null, state_at: null }
  ],
  truncated: false
};
const ACTIVITY = {
  agent: 'watchman',
  events: [
    { kind: 'finding.state', ts: '2026-11-10T15:30:00Z', id: 4, cursor: '2026-11-10T15:30:00Z~finding.state~4', state: 'off', severity: null, reason: 'cleared', finding_id: 11, title: 'Dead feed: otter' }
  ],
  next: null,
  last_tick: { id: 21, started_at: '2026-11-10T14:05:00Z', ended_at: '2026-11-10T14:05:09Z', phase: 'done' },
  cost_status: 'ok', as_of: '2026-11-10T15:31:00Z'
};

test('U1 stateLine: still on, last checked, seen N times since', () => {
  assert.equal(stateLine({ state: 'on', last_checked_at: '2026-11-10T14:05:09Z', seen_count: 3, first_seen_at: '2026-11-10T13:00:00Z' }),
    '— still on, last checked 14:05Z (seen 3 times since 2026-11-10 13:00Z)');
  assert.equal(stateLine({ state: 'on', last_checked_at: '2026-11-10T14:05:09Z', seen_count: 1, first_seen_at: '2026-11-10T13:00:00Z' }),
    '— still on, last checked 14:05Z (seen 1 time since 2026-11-10 13:00Z)');
  assert.equal(stateLine({ state: 'on', last_checked_at: '2026-11-10T14:05:09Z', seen_count: null }), '— still on, last checked 14:05Z');
});

test('U2 stateLine: off, cleared at', () => {
  assert.equal(stateLine({ state: 'off', state_at: '2026-11-10T15:30:00Z' }), '— off, cleared at 15:30Z');
});

test('U3 no state is empty; an unparseable time is n/a, never now', () => {
  assert.equal(stateLine({}), '');
  assert.equal(stateLine(null), '');
  assert.equal(stateLine({ state: 'weird' }), '');
  assert.equal(hhmmz('not a time'), 'n/a');
  assert.equal(hhmmz(null), 'n/a');
  assert.equal(hhmmz('2026-11-10T09:07:00Z'), '09:07Z');
  assert.equal(stateLine({ state: 'off', state_at: 'garbage' }), '— off, cleared at n/a');
  assert.doesNotMatch(stateLine({ state: 'on', last_checked_at: 'x' }), /now/);
});

test('U4 /staff/<agent> OPEN FINDINGS: the state line sits in the finding row', () => {
  const out = render(h(AgentDetailView, { agent: 'watchman', roster: ok(ROSTER), findings: ok(FINDINGS), activity: ok(ACTIVITY) }));
  const sec = section(out, 'OPEN FINDINGS');
  const rows = tbody(sec).split(/<tr[\s>]/).slice(1);
  assert.equal(rows.length, 3);
  const r12 = rows.find((r) => r.includes('href="/staff/finding/12"'));
  assert.ok(r12, 'the row links /staff/finding/12');
  assert.match(text(r12), /Token in a log line\s*— still on, last checked 14:05Z \(seen 3 times since 2026-11-10 13:00Z\)/);
  const r11 = rows.find((r) => r.includes('href="/staff/finding/11"'));
  assert.match(text(r11), /— off, cleared at 15:30Z/);
  const r10 = rows.find((r) => r.includes('href="/staff/finding/10"'));
  assert.doesNotMatch(text(r10), /still on|cleared at/);
  assert.deepEqual(headers(sec).map((x) => labelOf(x.inner)), ['ID', 'TITLE', 'STATUS', 'SOURCE', 'OBSERVED', 'CLAIMED', 'TICKET']);
  // The BH-5567 name for the same view renders the same line.
  assert.match(text(section(render(h(StaffAgentView, { agent: 'watchman', roster: ok(ROSTER), findings: ok(FINDINGS) })), 'OPEN FINDINGS')),
    /still on, last checked 14:05Z/);
});

test('U5 LAST HEARTBEAT says last checked HH:MMZ', () => {
  const out = render(h(AgentDetailView, { agent: 'watchman', roster: ok(ROSTER), findings: ok(FINDINGS), activity: ok(ACTIVITY) }));
  const i = out.indexOf('LAST HEARTBEAT');
  assert.ok(i >= 0);
  const dd = out.slice(i, out.indexOf('</dd>', i));
  assert.match(text(dd), /last checked 14:05Z/);
  assert.match(dd, /href="\/staff\/tick\/21"/);
});

test('U6 STATE HISTORY is a sortable table with a cap note; a finding.state event is a state row', () => {
  const finding = { ...FINDINGS.findings[1], source_labels: [], source_filed_by: null };
  const states = [
    { id: 4, state: 'off', severity: null, reason: 'cleared', opened_at: '2026-11-10T15:30:00Z', last_checked_at: '2026-11-10T15:30:00Z', closed_at: null, closed_by: null },
    { id: 3, state: 'on', severity: 'high', reason: 'new', opened_at: '2026-11-10T12:00:00Z', last_checked_at: '2026-11-10T13:00:00Z', closed_at: '2026-11-10T15:30:00Z', closed_by: 'dispatcher-20261110t153000z-1' }
  ];
  const out = render(h(StaffFindingView, { id: '11', finding: ok({ finding, states, states_truncated: true, states_max: 50 }) }));
  const sec = section(out, 'STATE HISTORY');
  const hs = headers(sec);
  assert.deepEqual(hs.map((x) => labelOf(x.inner)), ['STATE', 'SEVERITY', 'REASON', 'OPENED', 'LAST CHECKED', 'CLOSED']);
  for (const x of hs) {
    assert.match(x.attrs, /aria-sort=/, `${labelOf(x.inner)} has aria-sort`);
    assert.match(x.inner, /<button/, `${labelOf(x.inner)} is a button`);
  }
  assert.equal((tbody(sec).match(/<tr[\s>]/g) || []).length, 2);
  assert.match(text(sec), /capped/);
  const none = section(render(h(StaffFindingView, { id: '11', finding: ok({ finding, states: [], states_truncated: false }) })), 'STATE HISTORY');
  assert.match(text(none), /no state rows yet/);

  const res = activityRows(ACTIVITY);
  const r = res.rows[0];
  assert.deepEqual([r.kindLabel, r.href, r.result], ['state', '/staff/finding/11', 'off']);
  assert.equal(r.summary, 'Dead feed: otter — off, cleared at 15:30Z');
  assert.equal(stateEventSummary({ reason: 'severity', severity: 'low', title: 'X' }), 'X — severity low');
  assert.equal(stateEventSummary({ reason: 'reopened', title: 'X' }), 'X — on again');
  const act = section(render(h(AgentDetailView, { agent: 'watchman', roster: ok(ROSTER), findings: ok(FINDINGS), activity: ok(ACTIVITY) })), 'ACTIVITY');
  assert.match(text(act), /Dead feed: otter — off, cleared at 15:30Z/);
});
