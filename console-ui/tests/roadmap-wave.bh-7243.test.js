import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { h, render as mount } from 'preact';
import { flush } from './helpers/settle.js';
import { waitFor } from './helpers/wait-for.js';
import { installDom, routedFetch, all, fire, buttonIn, buttonsIn, isDisabled, byTestId } from './helpers/fake-dom.bh-5750.js';

// BH-7266 (BH-7243.3): flesh out a roadmap wave, the console half.
//
// W1  api.roadmapStartWave / roadmapWave / roadmapWaves hit the coord proxy paths
// W2  WaveSelectBar: FLESH OUT A WAVE is visible; disabled at 0 (and no request)
//     and at 9; enabled at 2; the worker's max_ideas sets the cap
// W3  a click with a reused:true answer for w9 posts once, the path becomes the
//     wave page, and the real App there renders w9's slices
// W4  the real App on a draft wave: every slice field is visible, Blocked by
//     slice 1; each source idea is a link to its idea page
// W5  the coord proxy: claim, release and result are 405 from a browser;
//     POST roadmap/waves forwards project, idea_ids and the stamped actor,
//     and drops status
// W6  empty and failed render their copy with the notes or the error
// W7  requested, then draft on the next poll (poll.ms from the answer): the
//     slices appear and no further GET; the poll gives up after poll.max;
//     W7d a draft that lands by poll shows a reload line and RELOAD, a
//     first-read draft does not
// W8  a {} answer renders "No wave with this id" and makes no second GET; a 500
//     is an error line, not the no-data line
// W9  the real App on the wave page: exactly one APPROVE AND FILE button and
//     one WaveActions bar (the view does not render WaveActions)
// W10 the entry point: the real App on the board, tick 2 ideas, FLESH OUT A
//     WAVE posts once with both ids and the wave page renders

installDom();
window.location.pathname = '/roadmap/cromford/wave/w1';
window.location.search = '';

const { App } = await import('../src/app.js');
const { api } = await import('../src/api.js');
const WV = await import('../src/screens/roadmap/wave-view.js');
const { WaveSelectBar } = await import('../src/screens/roadmap/wave-select.js');
const { onRequest } = await import('../functions/api/coord/[[path]].js');

const P = 'cromford';
const waveUrl = (id, project = P) => `/api/coord/roadmap/waves/${id}?project=${project}`;
const limit0 = (project = P) => `/api/coord/roadmap/waves?project=${project}&limit=0`;
const ISSUES_URL = `/api/coord/roadmap/waves/issues?id=w1&project=${P}`;
const BOARD_FIXTURE = JSON.parse(readFileSync(new URL('../../worker/jobs/test/fixtures/roadmap-board.bh-7243.json', import.meta.url), 'utf8'));

const slice = (n, blocked = []) => ({
  title: `Slice ${n} title`, body: `Body of slice ${n}.`, acceptance_tests: [`A${n} works`, `A${n} again`],
  spec_refs: [`docs/PRD-${n}.md#s`], files: [`bin/file-${n}.sh`], seam_files: [`bin/lib/seam-${n}.sh`], blocked_by: blocked
});
const wave = (id, status, extra = {}) => ({
  id, project: P, status, draft: null, model: null, cost_usd: null, error: null, requested_by: 'console',
  created_at: 't', updated_at: 't', idea_ids: ['i1', 'i2'], ...extra
});
const IDEAS = [{ id: 'i1', title: 'First idea', lane: 'ideas' }, { id: 'i2', title: 'Second idea', lane: 'next' }];
const DRAFT = { slices: [slice(1), slice(2, [1])], notes: 'Two slices, in order.' };
const answer = (w, extra = {}) => [200, { wave: w, ideas: IDEAS, poll: { ms: 10000, max: 120 }, ...extra }];

const mounted = new Set();
test.afterEach(async () => {
  for (const r of mounted) mount(null, r);
  mounted.clear();
  await flush();
});

function visible(node, root) {
  for (let n = node; n; n = n.parentNode) {
    if (n.attrs && 'hidden' in n.attrs) return false;
    const css = `${(n.attrs && n.attrs.style) || ''};${(n.style && n.style.cssText) || ''}`;
    if (/display\s*:\s*none/.test(css) || (n.style && n.style.display === 'none')) return false;
    if (n === root) return true;
  }
  return false; // not attached under root
}
// A text node that holds this string and is visible under root.
const shows = (root, text) => all(root).some((n) => n.nodeType === 3 && String(n.data).includes(text) && visible(n, root));

function freshDom(path) {
  const doc = installDom();
  doc.documentElement = doc.createElement('html');
  doc.querySelector = () => null;
  const u = new URL(path, 'https://mc.fixture.invalid');
  window.location.pathname = u.pathname;
  window.location.search = u.search;
  // A pushState that moves location, so navigate() is observable.
  window.history.pushState = window.history.replaceState = (_s, _t, to) => {
    const v = new URL(to, 'https://mc.fixture.invalid');
    window.location.pathname = v.pathname;
    window.location.search = v.search;
  };
  return doc;
}

// The real App (the production entry point) at the wave route. `answers` is the
// queue of GET /waves/:id answers; the last one repeats.
function mountApp({ id = 'w1', answers, issues = [200, {}] }) {
  const doc = freshDom(`/roadmap/${P}/wave/${id}`);
  const queue = [...answers];
  const calls = routedFetch((url, method) => {
    if (url === waveUrl(id) && method === 'GET') return queue.length > 1 ? queue.shift() : queue[0];
    if (url.startsWith('/api/coord/roadmap/waves/issues')) return issues;
    return [200, {}];
  });
  const root = doc.createElement('div');
  mounted.add(root);
  mount(h(App), root);
  return { root, calls };
}
const waveGets = (calls, id = 'w1') => calls.filter((c) => c.url === waveUrl(id) && c.method === 'GET');

function mountBar(selected, { project = P, start = [201, { wave: wave('w9', 'requested'), reused: false }], maxIdeas = 8 } = {}) {
  const doc = freshDom(`/roadmap/${project}`);
  const calls = routedFetch((url, method) => {
    if (url === limit0(project) && method === 'GET') return [200, { waves: [], max_ideas: maxIdeas }];
    if (url === '/api/coord/roadmap/waves' && method === 'POST') return start;
    return [200, {}];
  });
  const root = doc.createElement('div');
  mounted.add(root);
  mount(h(WaveSelectBar, { project, selected }), root);
  return { root, calls };
}
const fleshOut = (root) => all(root).find((n) => n.localName === 'button' && n.attrs['data-action'] === 'flesh-out');

test('W1 the three wave calls hit the coord proxy paths', async () => {
  assert.equal(typeof api.roadmapStartWave, 'function');
  assert.equal(typeof api.roadmapWave, 'function');
  assert.equal(typeof api.roadmapWaves, 'function');
  const calls = routedFetch(() => [200, { ok: true }]);
  await api.roadmapStartWave({ project: P, idea_ids: ['i1', 'i2'] });
  await api.roadmapWave(P, 'w1');
  await api.roadmapWaves(P, { limit: 0 });
  assert.equal(calls.length, 3);
  assert.equal(`${calls[0].method} ${calls[0].url}`, 'POST /api/coord/roadmap/waves');
  assert.equal(calls[0].body.project, P);
  assert.deepEqual(calls[0].body.idea_ids, ['i1', 'i2']);
  assert.equal(`${calls[1].method} ${calls[1].url}`, `GET ${waveUrl('w1')}`);
  assert.equal(`${calls[2].method} ${calls[2].url}`, `GET ${limit0()}`);
});

test('W2 FLESH OUT A WAVE is visible; disabled at 0 (no request) and at 9, enabled at 2', async () => {
  const nine = Array.from({ length: 9 }, (_, i) => `i${i}`);
  let capReads = 0;
  for (const [sel, disabled, why] of [[[], true, /Pick at least one idea\./], [nine, true, /Pick at most 8 ideas\./], [['i1', 'i2'], false, null]]) {
    const { root, calls } = mountBar(sel, { project: 'cap-eight' });
    // The cap is read once per project: on the first non-empty selection only.
    if (sel.length && !capReads) await waitFor(() => calls.some((c) => c.url === limit0('cap-eight')), 'the max_ideas read');
    await flush();
    capReads += calls.filter((c) => c.url === limit0('cap-eight')).length;
    // The board screen loads with one roadmap read: no request with nothing selected.
    if (!sel.length) assert.equal(calls.length, 0, 'no request with nothing selected');
    const btn = fleshOut(root);
    assert.ok(btn, 'the button exists');
    assert.equal(btn.textContent.trim(), 'FLESH OUT A WAVE');
    assert.ok(visible(btn, root), 'the button is visible');
    assert.equal(isDisabled(btn), disabled, `${sel.length} selected`);
    if (why) assert.match(root.textContent, why);
    assert.match(root.textContent, new RegExp(`${sel.length} selected`));
    mount(null, root); mounted.delete(root);
  }
  assert.equal(capReads, 1, 'one max_ideas read for the project, memoized');
  // The cap comes from the worker's answer, not the fallback: max 2 disables 3.
  const { root, calls } = mountBar(['a', 'b', 'c'], { project: 'cap-two', maxIdeas: 2 });
  await waitFor(() => /Pick at most 2 ideas\./.test(root.textContent), 'the cap of 2', () => root.textContent);
  assert.equal(isDisabled(fleshOut(root)), true);
  assert.equal(calls.filter((c) => c.url === limit0('cap-two')).length, 1, 'one max_ideas read');
});

test('W3 a reused answer posts once and opens the existing wave in the real App', async () => {
  const { root, calls } = mountBar(['i1', 'i2'], { start: [200, { wave: wave('w9', 'draft'), reused: true }] });
  await waitFor(() => fleshOut(root) && !isDisabled(fleshOut(root)), 'an enabled button');
  const btn = fleshOut(root);
  fire(btn, 'click');
  fire(btn, 'click');
  await waitFor(() => window.location.pathname === `/roadmap/${P}/wave/w9`, 'the navigation', () => window.location.pathname);
  const posts = calls.filter((c) => c.method === 'POST');
  assert.equal(posts.length, 1, 'one POST for two clicks');
  assert.equal(posts[0].url, '/api/coord/roadmap/waves');
  assert.deepEqual(posts[0].body.idea_ids, ['i1', 'i2']);
  // The page the navigation opened: the real App at that path shows wave w9.
  const app = mountApp({ id: 'w9', answers: [answer(wave('w9', 'draft', { draft: DRAFT }))] });
  await waitFor(() => byTestId(app.root, 'wave-slice').length === 2, 'the w9 slices', () => app.root.textContent);
  assert.ok(shows(app.root, 'Slice 1 title'));
});

test('W3b a refused start shows the worker error inline and does not navigate', async () => {
  const { root } = mountBar(['i1'], { start: [400, { error: 'unknown idea', ids: ['i1'] }] });
  await waitFor(() => fleshOut(root) && !isDisabled(fleshOut(root)), 'an enabled button');
  fire(fleshOut(root), 'click');
  await waitFor(() => all(root).some((n) => n.attrs && n.attrs.role === 'alert'), 'the error line', () => root.textContent);
  const alertNode = all(root).find((n) => n.attrs && n.attrs.role === 'alert');
  assert.match(alertNode.textContent, /unknown idea/);
  assert.ok(visible(alertNode, root));
  assert.equal(window.location.pathname, `/roadmap/${P}`);
  assert.equal(isDisabled(fleshOut(root)), false, 'the button is back for a retry');
});

test('W3c a 400 with max_ideas updates the cap; a 403 dispatches dash:unauthorized', async () => {
  const a = mountBar(['a', 'b', 'c'], { project: 'cap-400', start: [400, { error: 'too many ideas', max_ideas: 2 }] });
  await waitFor(() => fleshOut(a.root) && !isDisabled(fleshOut(a.root)), 'an enabled button');
  fire(fleshOut(a.root), 'click');
  await waitFor(() => /Pick at most 2 ideas\./.test(a.root.textContent), 'the cap of 2', () => a.root.textContent);
  assert.equal(isDisabled(fleshOut(a.root)), true);
  mount(null, a.root); mounted.delete(a.root);

  const seen = [];
  const real = window.dispatchEvent;
  window.dispatchEvent = (e) => { seen.push(e.type); };
  try {
    const b = mountBar(['i1'], { start: [403, { error: 'unauthorized' }] });
    await waitFor(() => fleshOut(b.root) && !isDisabled(fleshOut(b.root)), 'an enabled button');
    fire(fleshOut(b.root), 'click');
    await waitFor(() => seen.includes('dash:unauthorized'), 'the unauthorized event');
  } finally { window.dispatchEvent = real; }
});

test('W4 a draft renders every slice field; each source idea links to its idea page', async () => {
  const { root } = mountApp({ answers: [answer(wave('w1', 'draft', { draft: DRAFT, model: 'stub-model' }))] });
  assert.equal(byTestId(root, 'roadmap-wave-skeleton').length, 1, 'the first render is the skeleton');
  await waitFor(() => byTestId(root, 'wave-slice').length === 2, 'two slices', () => root.textContent);
  assert.ok(shows(root, 'Draft ready. 2 slices.'), root.textContent);
  for (const s of DRAFT.slices) {
    for (const text of [s.title, s.body, ...s.acceptance_tests, ...s.spec_refs, ...s.files, ...s.seam_files]) {
      assert.ok(shows(root, text), `visible: ${text}`);
    }
  }
  const [s1, s2] = byTestId(root, 'wave-slice');
  for (const label of ['ACCEPTANCE TESTS', 'SPEC REFS', 'FILES', 'SEAM FILES', 'BLOCKED BY']) assert.match(s1.textContent, new RegExp(label));
  assert.match(s1.textContent, /BLOCKED BY\s*none/);
  assert.match(s2.textContent, /BLOCKED BY\s*slice 1/);
  assert.ok(shows(root, 'Two slices, in order.'), 'the notes');
  for (const i of IDEAS) {
    const a = all(root).find((n) => n.localName === 'a' && n.attrs.href === `/roadmap/${P}/idea/${i.id}`);
    assert.ok(a, `a link to ${i.id}`);
    assert.equal(a.textContent, i.title);
    assert.ok(visible(a, root));
  }
});

test('W4b model text renders as text, never as markup; an unread idea still links by id', async () => {
  const evil = { ...slice(1), title: '<img src=x onerror=alert(1)>' };
  const { root } = mountApp({ answers: [answer(wave('w1', 'draft', { draft: { slices: [evil] } }), { ideas: [] })] });
  await waitFor(() => byTestId(root, 'wave-slice').length === 1, 'one slice', () => root.textContent);
  assert.equal(all(root).some((n) => n.localName === 'img'), false);
  assert.ok(shows(root, '<img src=x onerror=alert(1)>'));
  assert.ok(all(root).some((n) => n.localName === 'a' && n.attrs.href === `/roadmap/${P}/idea/i2` && n.textContent === 'i2'));
});

test('W5 the coord proxy: lane writes are 405; POST roadmap/waves forwards project, idea_ids and the stamped actor', async () => {
  const JOBS = 'https://harness-jobs.operator.workers.dev';
  const CONSOLE = 'https://harness-console.operator.workers.dev';
  const seen = [];
  const real = globalThis.fetch;
  globalThis.fetch = async (input, init = {}) => {
    const target = typeof input === 'string' ? input : input.url;
    if (target.startsWith(CONSOLE)) return new Response('', { status: 200 });
    seen.push({ url: target, method: init.method, body: init.body });
    return new Response('{}', { status: 201, headers: { 'content-type': 'application/json' } });
  };
  let seq = 0;
  const call = (rest, method, body) => onRequest({
    request: new Request(`https://console.example.pages.dev/api/coord/${rest}`, {
      method, headers: { cookie: `dash=bh7266-${++seq}`, 'content-type': 'application/json' }, body: JSON.stringify(body)
    }),
    env: { HARNESS_SECRET: 'fixture-harness-secret' },
    params: { path: rest.split('/') }
  });
  try {
    for (const verb of ['claim', 'release', 'result']) {
      const res = await call(`roadmap/waves/${verb}`, 'POST', { id: 'w1', box: 'hub', status: 'draft' });
      assert.equal(res.status, 405, verb);
    }
    assert.equal(seen.length, 0, 'a refused write forwards nothing');
    const res = await call('roadmap/waves', 'POST', { project: P, idea_ids: ['i1', 'i2'], status: 'draft', actor: 'evil' });
    assert.equal(res.status, 201);
    assert.equal(seen.length, 1);
    assert.equal(seen[0].url, `${JOBS}/api/roadmap/waves`);
    const b = JSON.parse(seen[0].body);
    assert.equal(b.project, P);
    assert.deepEqual(b.idea_ids, ['i1', 'i2']);
    assert.equal(b.actor, 'console', 'the caller actor is never forwarded');
    assert.equal('status' in b, false, 'status is dropped');
    // idea_ids that is not an array of strings is dropped here; the worker's 400 refuses the rest.
    await call('roadmap/waves', 'POST', { project: P, idea_ids: 'i1' });
    await call('roadmap/waves', 'POST', { project: P, idea_ids: ['i1', 7] });
    assert.equal(seen.length, 3);
    for (const s of seen.slice(1)) assert.equal('idea_ids' in JSON.parse(s.body), false);
  } finally { globalThis.fetch = real; }
});

test('W6 empty and failed say so, with the notes or the error', async () => {
  const e = mountApp({ answers: [answer(wave('w1', 'empty', { draft: { slices: [], notes: 'Every idea is already built.' } }))] });
  await waitFor(() => /The model found nothing to build/.test(e.root.textContent), 'the empty copy', () => e.root.textContent);
  assert.ok(shows(e.root, 'The model found nothing to build in these ideas.'));
  assert.ok(shows(e.root, 'Every idea is already built.'));
  assert.equal(byTestId(e.root, 'wave-slice').length, 0);
  mount(null, e.root); mounted.delete(e.root);
  const f = mountApp({ answers: [answer(wave('w1', 'failed', { error: 'draft did not parse: not json' }))] });
  await waitFor(() => /Drafting failed:/.test(f.root.textContent), 'the failed copy', () => f.root.textContent);
  assert.ok(shows(f.root, 'Drafting failed: draft did not parse: not json'), f.root.textContent);
});

test('W7 requested, then draft on the next poll: the slices appear and no further GET', async () => {
  const poll = { ms: 15, max: 120 };
  const { root, calls } = mountApp({ answers: [
    answer(wave('w1', 'requested'), { poll }),
    answer(wave('w1', 'shaping'), { poll }),
    answer(wave('w1', 'draft', { draft: DRAFT }), { poll })
  ] });
  assert.equal(byTestId(root, 'roadmap-wave-skeleton').length, 1, 'the first render is the skeleton');
  await waitFor(() => /Waiting for the shaping lane\./.test(root.textContent), 'the requested line', () => root.textContent);
  await waitFor(() => byTestId(root, 'wave-slice').length === 2, 'the slices', () => root.textContent);
  const n = waveGets(calls).length;
  assert.equal(n, 3, 'one load and two polls');
  await flush(120); // fixed-wait: ok an observation window for "no GET after draft", not a render barrier
  assert.equal(waveGets(calls).length, n, 'no GET after draft');
});

test('W7d a draft that lands by poll shows the reload line and RELOAD; a first-read draft does not', async () => {
  const poll = { ms: 15, max: 120 };
  const { root } = mountApp({ answers: [
    answer(wave('w1', 'requested'), { poll }),
    answer(wave('w1', 'draft', { draft: DRAFT }), { poll })
  ] });
  await waitFor(() => byTestId(root, 'wave-slice').length === 2, 'the slices', () => root.textContent);
  assert.ok(shows(root, 'The draft is ready. Reload the page to approve or reject it.'), root.textContent);
  const reload = all(root).find((x) => x.localName === 'button' && x.attrs['data-action'] === 'reload');
  assert.ok(reload && visible(reload, root), 'a visible RELOAD button');
  assert.equal(reload.textContent.trim(), 'RELOAD');
  assert.match(`${reload.attrs.style || ''};${(reload.style && reload.style.cssText) || ''}`, /min-height:\s*44px/, 'a 44px tap target');
  let reloaded = 0;
  const real = window.location.reload;
  window.location.reload = () => { reloaded += 1; };
  try { fire(reload, 'click'); } finally { window.location.reload = real; }
  assert.equal(reloaded, 1);
  mount(null, root); mounted.delete(root);

  const first = mountApp({ answers: [answer(wave('w1', 'draft', { draft: DRAFT }))] });
  await waitFor(() => byTestId(first.root, 'wave-slice').length === 2, 'the slices', () => first.root.textContent);
  await flush();
  assert.equal(all(first.root).some((x) => x.localName === 'button' && x.attrs['data-action'] === 'reload'), false, 'no RELOAD on a first-read draft');
  assert.doesNotMatch(first.root.textContent, /Reload the page to approve/);
});

test('W7b the poll gives up after poll.max and says so', async () => {
  const { root, calls } = mountApp({ answers: [answer(wave('w1', 'shaping'), { poll: { ms: 5, max: 3 } })] });
  await waitFor(() => /Still shaping\. Reload the page to check again\./.test(root.textContent), 'the give-up line', () => root.textContent);
  assert.equal(waveGets(calls).length, 4, 'one load and 3 polls');
  await flush(60); // fixed-wait: ok an observation window for "no poll past max", not a render barrier
  assert.equal(waveGets(calls).length, 4);
});

test('W7c pollOf: the answer sets the poll; a missing or bad poll uses the fallback', () => {
  assert.deepEqual(WV.pollOf({ poll: { ms: 15, max: 3 } }), { ms: 15, max: 3 });
  assert.deepEqual(WV.pollOf({}), { ms: 10000, max: 120 });
  assert.deepEqual(WV.pollOf({ poll: { ms: 'x', max: -1 } }), { ms: 10000, max: 120 });
});

test('W8 a {} answer renders "No wave with this id" and makes no second GET; a 500 is an error line', async () => {
  const { root, calls } = mountApp({ answers: [[200, {}]] });
  await waitFor(() => /No wave with this id in cromford\./.test(root.textContent), 'the not-found line', () => root.textContent);
  await flush(40); // fixed-wait: ok an observation window for "no second GET", not a render barrier
  assert.equal(waveGets(calls).length, 1);
  mount(null, root); mounted.delete(root);
  const nf = mountApp({ answers: [[404, { error: 'wave not found' }]] });
  await waitFor(() => /No wave with this id in cromford\./.test(nf.root.textContent), 'the 404 line', () => nf.root.textContent);
  mount(null, nf.root); mounted.delete(nf.root);
  const bad = mountApp({ answers: [[500, { error: 'd1_overloaded' }]] });
  await waitFor(() => /Could not load the wave/.test(bad.root.textContent), 'the error line', () => bad.root.textContent);
  assert.match(bad.root.textContent, /d1_overloaded/);
  assert.doesNotMatch(bad.root.textContent, /No wave with this id/);
});

test('W9 the wave page through App shows exactly one actions bar', async () => {
  const { root } = mountApp({
    answers: [answer(wave('w1', 'draft', { draft: DRAFT }))],
    issues: [200, { wave: { id: 'w1', status: 'draft', slice_count: 2, repo: 'example-org/cromford' }, issues: [] }]
  });
  await waitFor(() => byTestId(root, 'wave-slice').length === 2 && buttonIn(root, 'APPROVE AND FILE'), 'the slices and the bar', () => root.textContent);
  await flush();
  assert.equal(buttonsIn(root).filter((b) => b.textContent.trim() === 'APPROVE AND FILE').length, 1, 'one APPROVE AND FILE');
  const bars = all(root).filter((n) => n.attrs && 'data-wave-actions' in n.attrs);
  assert.equal(bars.length, 1, 'one WaveActions bar');
  assert.equal(bars[0].localName, 'section');
  assert.ok(visible(buttonIn(root, 'APPROVE AND FILE'), root));
});

test('W10 from the board: tick 2 ideas, FLESH OUT A WAVE posts both ids and opens the wave page', async () => {
  const doc = freshDom(`/roadmap/${P}?view=board`);
  const calls = routedFetch((url, method) => {
    const u = new URL(url, 'https://mc.fixture.invalid');
    if (method === 'GET' && u.pathname === '/api/coord/roadmap/board') return [200, BOARD_FIXTURE];
    if (method === 'GET' && url === limit0()) return [200, { waves: [], max_ideas: 8 }];
    if (method === 'POST' && url === '/api/coord/roadmap/waves') return [201, { wave: wave('w5', 'requested', { idea_ids: ['f1', 'f2'] }), reused: false }];
    if (method === 'GET' && url === waveUrl('w5')) return answer(wave('w5', 'requested', { idea_ids: ['f1', 'f2'] }));
    return [200, {}];
  });
  const root = doc.createElement('div');
  mounted.add(root);
  mount(h(App), root);
  const pick = (id) => all(byTestId(root, 'roadmap-card').find((c) => c.attrs['data-id'] === id)).find((n) => n.attrs && n.attrs.name === 'wave-pick');
  await waitFor(() => byTestId(root, 'roadmap-card').length && pick('f1') && pick('f2'), 'the board', () => root.textContent.slice(0, 400));
  assert.ok(isDisabled(fleshOut(root)), 'disabled with nothing ticked');
  fire(pick('f1'), 'change', { target: { checked: true } });
  fire(pick('f2'), 'change', { target: { checked: true } });
  await waitFor(() => fleshOut(root) && !isDisabled(fleshOut(root)), 'an enabled button', () => root.textContent.slice(0, 400));
  assert.ok(visible(fleshOut(root), root), 'the button is visible on the board');
  fire(fleshOut(root), 'click');
  await waitFor(() => window.location.pathname === `/roadmap/${P}/wave/w5`, 'the navigation', () => window.location.pathname);
  const posts = calls.filter((c) => c.method === 'POST' && c.url === '/api/coord/roadmap/waves');
  assert.equal(posts.length, 1);
  assert.deepEqual([...posts[0].body.idea_ids].sort(), ['f1', 'f2']);
  assert.equal(posts[0].body.project, P);
  await waitFor(() => /Waiting for the shaping lane\./.test(root.textContent), 'the wave page', () => root.textContent.slice(0, 400));
  assert.ok(shows(root, 'Waiting for the shaping lane.'));
});
