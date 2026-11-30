import test, { afterEach } from 'node:test';
import assert from 'node:assert/strict';
import { render } from 'preact-render-to-string';
import { h, render as mount } from 'preact';
import { installDom, routedFetch, all } from './helpers/fake-dom.bh-5750.js';
import { flush } from './helpers/settle.js';
import { AuthError } from '../src/api.js';
import { laneStartsReport } from '../src/lib/lane-starts.js';
import { LaneStartsView } from '../src/screens/LaneStartsPanel.js';

// BH-10421 T4: the LANE STARTS TODAY section of /p/<project>. Its data is
// GET /api/coord/lane-starts/report?project=<p> (the coord GET passthrough to
// the jobs worker's /api/lane-starts/report).
//   L1 lib: URL building, project and day encoded; a 403 is an AuthError
//   V1 six sortable headers (aria-sort), share 75%, null missed is a dash with
//      its title, the lane cell links to the lane-runs page, totals line
//   V2 0 lanes: the empty state; truncated: a note
//   V3 loading: a skeleton; error: an error box with RETRY
//   P1 the real Project page mounts the panel for project-3 with one report GET

const DATA = {
  day: '2000-01-02',
  project: 'project-3',
  lanes: [
    { project: 'project-3', lane: 'run-triage', starts: 4, event: 3, timer: 1, event_share: 0.75, missed: 1 },
    { project: 'project-3', lane: 'fake-lane-b', starts: 2, event: 0, timer: 2, event_share: 0, missed: null },
  ],
  totals: { starts: 6, event: 3, timer: 3, event_share: 0.5, missed: 1 },
  truncated: false,
  as_of: '2000-01-02T03:04:05Z',
};
const view = (props) => render(h(LaneStartsView, props));
const mounted = [];
afterEach(() => { while (mounted.length) mount(null, mounted.pop()); });

test('L1 laneStartsReport builds the coord URL and maps a 403 to AuthError', async () => {
  const calls = routedFetch(() => [200, DATA]);
  assert.deepEqual(await laneStartsReport('project-3'), DATA);
  await laneStartsReport('a b&c', '2000-01-02');
  assert.deepEqual(calls.map((c) => `${c.method} ${c.url}`), [
    'GET /api/coord/lane-starts/report?project=project-3',
    'GET /api/coord/lane-starts/report?project=a%20b%26c&day=2000-01-02',
  ]);
  routedFetch(() => [403, { error: 'unauthorized' }]);
  await assert.rejects(laneStartsReport('project-3'), AuthError);
  routedFetch(() => [500, { error: 'boom' }]);
  await assert.rejects(laneStartsReport('project-3'), (e) => e.message === 'boom' && e.status === 500);
});

test('V1 headers, share, missed, lane link and totals', () => {
  const out = view({ data: DATA });
  assert.match(out, /LANE STARTS TODAY/);
  assert.match(out, /event or timer starts of this project(’|&#39;|')s lanes, UTC day/);
  const ths = out.match(/<th\b[^>]*>/g) || [];
  assert.equal(ths.length, 6, ths.join('\n'));
  assert.ok(ths.every((t) => /aria-sort=/.test(t)), ths.join('\n'));
  for (const l of ['LANE', 'STARTS', 'EVENT', 'TIMER', 'EVENT SHARE', 'MISSED']) {
    assert.match(out, new RegExp(`<button[^>]*>\\s*${l}\\b`), l);
  }
  assert.match(out, /<td[^>]*>75%<\/td>/);
  assert.match(out, /<td[^>]*>0%<\/td>/);
  assert.match(out, /<td[^>]*><span title="this lane has no lane-wake gate">—<\/span><\/td>/);
  assert.match(out, /<a href="\/lane-runs\/lane\/run-triage"[^>]*>run-triage<\/a>/);
  assert.match(out, /tablewrap--wide/);
  assert.match(out, /total: 6 starts · 3 event · 3 timer · 50% event · 1 missed/);
  assert.doesNotMatch(out, /truncated/);
});

test('V2 0 lanes: the empty state; truncated: a note', () => {
  const out = view({ data: { ...DATA, lanes: [], totals: { starts: 0, event: 0, timer: 0, event_share: null, missed: null } } });
  assert.match(out, /No lane starts recorded today for this project\./);
  assert.doesNotMatch(out, /<table/);
  const tr = view({ data: { ...DATA, truncated: true } });
  assert.match(tr, /truncated/);
  const nulls = view({ data: { ...DATA, totals: { ...DATA.totals, event_share: null, missed: null } } });
  assert.match(nulls, /total: 6 starts · 3 event · 3 timer · — event · — missed/);
});

test('V3 a skeleton while loading; an error box with retry on error', () => {
  const ld = view({ loading: true });
  assert.match(ld, /LANE STARTS TODAY/);
  assert.match(ld, /class="skel"/);
  assert.doesNotMatch(ld, /<table/);
  const er = view({ error: new Error('boom'), onRetry: () => {} });
  assert.match(er, /could not load/);
  assert.match(er, /boom/);
  assert.match(er, /RETRY/);
  assert.doesNotMatch(er, /<table/);
});

test('P1 the real Project page mounts LANE STARTS TODAY for project-3 and reads the report once', async () => {
  const doc = installDom();
  const URL_R = '/api/coord/lane-starts/report?project=project-3';
  const calls = routedFetch((u) => [200, u.startsWith('/api/dash/p/') ? { board: {}, runs: [], builds: [], alerts: [], events: [] }
    : u === URL_R ? DATA : {}]);
  const { ProjectScreen } = await import('../src/screens/Project.js');
  const root = doc.createElement('div');
  mount(h(ProjectScreen, { project: 'project-3' }), root);
  mounted.push(root);
  await flush();
  await flush();
  const titles = all(root).filter((n) => n.attrs && n.attrs.class === 'section__title').map((n) => n.textContent);
  assert.equal(titles.filter((t) => t === 'LANE STARTS TODAY').length, 1, titles.join(', '));
  const link = all(root).find((n) => n.localName === 'a' && n.attrs.href === '/lane-runs/lane/run-triage');
  assert.ok(link, 'the lane link on the project page');
  assert.deepEqual(calls.filter((c) => c.url.includes('/lane-starts/')).map((c) => `${c.method} ${c.url}`), [`GET ${URL_R}`]);
});
