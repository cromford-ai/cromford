import test from 'node:test';
import assert from 'node:assert/strict';
import { render } from 'preact-render-to-string';
import { h } from 'preact';
import { overlayFixRounds, capKeyOf } from '../functions/_lib/verdict-overlay.js';
import {
  onRequest, _resetHeldCache, _resetClosedCache, _resetStageCache
} from '../functions/api/dash/kanban/pipeline.js';
import { pipelineRows } from '../src/lib/kanban.js';
import { verdictBadge } from '../src/lib/verdict-badge.js';
import { PipelineBoard, PipelineList } from '../src/screens/Kanban.js';

// BH-10181 — the console PR row shows the fix-round state of a lead or human
// BLOCK: "blocked, fix round queued / in flight / spent", from the
// blocked-resolver state (GET /api/fix-rounds, the br_record ledger row and
// the review.* settings rows). fetch is stubbed: 0 network calls. Every test
// builds its own fixtures.

const JOBS = 'https://harness-jobs.operator.workers.dev';
const CURRENT = `${JOBS}/api/verdict/current`;
const ENV = { HARNESS_SECRET: 'secret-fixture' };
const P = (n) => `https://github.com/example-org/demo-os/pull/${n}`;

const payload = () => ({
  columns: {
    queued: [{ id: 1, project: 'demo-os', ticket: 'DM-1', pr_url: P(1), age_min: 5 }],
    building: [
      { command_id: 'c-1', project: 'demo-os', pr_url: P(5), verdict: 'APPROVE', age_min: 5 },
      { queue_depth: 3, project: 'demo-os' },
    ],
    merge_queue: [{ id: 6, project: 'demo-os', ticket: 'DM-6', pr_url: P(6), verdict: 'APPROVE', age_min: 5 }],
    review: [
      { id: 2, project: 'demo-os', ticket: 'DM-2', pr_url: P(2), verdict: 'APPROVE', age_min: 5 },
      { id: 8, project: 'demo-os', ticket: 'DM-8', pr_url: P(8), verdict: 'APPROVE', age_min: 5 },
    ],
    merged_deployed: [{ id: 3, project: 'demo-os', ticket: 'DM-3', pr_url: P(3), verdict: 'APPROVE', age_min: 5 }],
    dead_failed: [{ id: 4, project: 'demo-os', ticket: 'DM-4', pr_url: P(4), verdict: 'APPROVE', age_min: 5 }],
  },
  counts: { queued: 1, building: 2, merge_queue: 1, review: 2, merged_deployed: 1, dead_failed: 1 },
});

const leadBlock = { verdict: 'BLOCK', by: 'lead', state: 'lead_blocked', reviewed_sha: 'a'.repeat(40), at: '2026-12-04T10:00:00Z' };
const approve = { verdict: 'APPROVE', by: 'builder', state: 'approved', reviewed_sha: 'b'.repeat(40), at: '2026-12-04T10:00:00Z' };
const builderBlock = { verdict: 'BLOCK', by: 'builder', state: 'blocked', reviewed_sha: 'c'.repeat(40), at: '2026-12-04T10:00:00Z' };

const jsonRes = (body, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json' } });

const job = (id, status, url, ck = 'demo-os-DM-2') => ({
  id, project: 'demo-os', cap_key: ck, status, box: 'hub',
  args: ['demo-os', `rk-${id}`, 'review-changes-requested', url, '-', 'DM-2'],
});

// world: { verdicts, queues: {queued, claimed, done} (arrays, or a function
// returning a Response/Error), records: {ledgerKey: row|404}, settings: {key: value} }
function makeRoute(world, board = payload) {
  return (u) => {
    if (u === CURRENT) return jsonRes({ verdicts: world.verdicts || {}, truncated: false });
    if (u.startsWith(`${JOBS}/api/fix-rounds?`)) {
      const st = new URL(u).searchParams.get('status');
      const q = world.queues;
      if (typeof q === 'function') return q(st);
      return jsonRes({ fix_round_jobs: (q && q[st]) || [], truncated: false });
    }
    if (u.startsWith(`${JOBS}/api/ledger?`)) {
      const sp = new URL(u).searchParams;
      if (sp.get('kind') === 'br_record') {
        if (typeof world.records === 'function') return world.records(sp.get('key'));
        const r = (world.records || {})[sp.get('key')];
        return r && r !== 404 ? jsonRes({ ledger: r }) : jsonRes({ error: 'not found' }, 404);
      }
      return jsonRes({ ledgers: [] });
    }
    if (u.startsWith(`${JOBS}/api/settings/`)) {
      const key = decodeURIComponent(u.slice(`${JOBS}/api/settings/`.length));
      if (typeof world.settings === 'function') return world.settings(key);
      const s = world.settings || {};
      return jsonRes({ key, setting: key in s ? { key, value: s[key] } : null });
    }
    if (u.startsWith(JOBS)) return jsonRes({});
    return jsonRes(board());
  };
}

function withFetch(route, fn) {
  const real = globalThis.fetch;
  const calls = [];
  globalThis.fetch = async (url, init) => {
    calls.push({ url: String(url), init });
    const a = route(String(url), init);
    if (a instanceof Error) throw a;
    return a;
  };
  const reset = () => { _resetHeldCache(); _resetClosedCache(); _resetStageCache(); };
  reset();
  return Promise.resolve(fn(calls)).finally(() => { globalThis.fetch = real; reset(); });
}

const req = () => new Request('https://console.example/api/dash/kanban/pipeline', { headers: { cookie: 'dash=tok' } });
const run = (world, board) => withFetch(makeRoute(world, board), async (calls) => {
  const res = await onRequest({ request: req(), env: ENV });
  assert.equal(res.status, 200);
  return { body: await res.json(), calls };
});
const card2 = (body) => body.columns.review.find((c) => c.id === 2);
const record = (status, detail) => ({ kind: 'br_record', key: 'demo-os/demo-os-DM-2', status, detail: JSON.stringify(detail) });

// ── F1 / F2: the badge ──────────────────────────────────────────────────
test('F1 verdictBadge: a lead BLOCK with a fix-round state gives the three texts, warn, a title with the state', () => {
  for (const [fr, words] of [['queued', 'queued'], ['in_flight', 'in flight'], ['spent', 'spent']]) {
    for (const by of ['lead', 'human']) {
      assert.deepEqual(verdictBadge({ verdict: 'BLOCK', verdictBy: by, verdictState: 'lead_blocked', fixRound: fr }),
        { cls: 'tag tag--warn', text: `blocked, fix round ${words}`, title: `BLOCK by ${by}; fix round ${words}` });
    }
  }
});

test('F2 verdictBadge: no fixRound, an unknown one, or a state that is not lead_blocked is today\'s badge', () => {
  const base = [
    { verdict: 'BLOCK', verdictBy: 'lead', verdictState: 'lead_blocked' },
    { verdict: 'BLOCK', verdictBy: 'builder', verdictState: 'blocked' },
    { verdict: 'APPROVE', verdictBy: 'builder', verdictState: 'approved' },
    { verdict: 'MERGE', verdictBy: 'lead', verdictState: 'approved' },
    { verdict: 'BLOCK' },
  ];
  for (const b of base) {
    const today = verdictBadge(b);
    if (b.verdictState !== 'lead_blocked') {
      for (const fr of ['queued', 'in_flight', 'spent']) assert.deepEqual(verdictBadge({ ...b, fixRound: fr }), today);
    }
    for (const fr of [null, undefined, 'bogus']) assert.deepEqual(verdictBadge({ ...b, fixRound: fr }), today);
  }
});

// ── F3: the route end to end, both views ─────────────────────────────────
test('F3 onRequest: lead BLOCK + queued fix round reads "blocked, fix round queued" on the card, the row, the board and the list', async () => {
  const { body } = await run({
    verdicts: { [P(2)]: leadBlock },
    queues: { queued: [job(11, 'queued', P(2))] },
  });
  assert.equal(card2(body).fix_round, 'queued');
  assert.equal(body.fix_round_known, true);
  const row = pipelineRows(body).find((r) => r.card.id === 2);
  assert.equal(row.fixRound, 'queued');
  const board = render(h(PipelineBoard, { board: body, external: [], onToggleAudit: () => {} }));
  const i = board.indexOf('>DM-2<');
  assert.notEqual(i, -1);
  const cardHtml = board.slice(board.lastIndexOf('<a', i), board.indexOf('</a>', i));
  assert.match(cardHtml, /<span class="tag tag--warn" title="BLOCK by lead; fix round queued">blocked, fix round queued<\/span>/);
  assert.doesNotMatch(cardHtml, />lead-blocked</);
  const list = render(h(PipelineList, { board: body, external: [], onToggleAudit: () => {} }));
  const tr = list.split('<tr').find((t) => t.includes('>DM-2<'));
  assert.match(tr, />blocked, fix round queued</);
  assert.doesNotMatch(tr, />lead-blocked</);
});

// ── F4: queue rows ───────────────────────────────────────────────────────
for (const [name, queues, want] of [
  ['claimed only', { claimed: [job(12, 'claimed', P(2))] }, 'in_flight'],
  ['done only', { done: [job(13, 'done', P(2))] }, 'in_flight'],
  ['queued + claimed', { queued: [job(14, 'queued', P(2))], claimed: [job(15, 'claimed', P(2))] }, 'queued'],
]) {
  test(`F4 ${name} -> ${want}`, async () => {
    const { body } = await run({ verdicts: { [P(2)]: leadBlock }, queues,
      records: { 'demo-os/demo-os-DM-2': record('ABANDONED', { fixrounds: 5, abandoned_url: P(2) }) } });
    assert.equal(card2(body).fix_round, want);
  });
}

// ── F5: spent from the resolver record and the cap ───────────────────────
for (const [name, rec, settings, want] of [
  ['record ABANDONED for this PR', record('ABANDONED', { fixrounds: 0, abandoned_url: P(2) }), {}, 'spent'],
  ['record ABANDONED for an older PR of the ticket, fixrounds 0', record('ABANDONED', { fixrounds: 0, abandoned_url: P(102) }), {}, undefined],
  ['record ABANDONED for an older PR of the ticket, fixrounds 2 (cap 2)', record('ABANDONED', { fixrounds: 2, abandoned_url: P(102) }), {}, undefined],
  ['record ABANDONED with no abandoned_url, fixrounds 0', record('ABANDONED', { fixrounds: 0 }), {}, 'spent'],
  ['fixrounds 2, no settings rows (cap 2)', record('open', { fixrounds: 2 }), {}, 'spent'],
  ['fixrounds 1, no settings rows', record('open', { fixrounds: 1 }), {}, undefined],
  ['fixrounds_review 2 counts over fixrounds 0 (BH-11152 detail)', record('open', { fixrounds: 0, fixrounds_review: 2 }), {}, 'spent'],
  ['fixrounds_review 0 counts over fixrounds 3 (BH-11152 detail)', record('open', { fixrounds: 3, fixrounds_review: 0 }), {}, undefined],
  ['review.fix_rounds_max.demo-os = 3, fixrounds 2', record('open', { fixrounds: 2 }), { 'review.fix_rounds_max.demo-os': '3' }, undefined],
  ['global review.fix_rounds_max = 1, fixrounds 1', record('open', { fixrounds: 1 }), { 'review.fix_rounds_max': '1' }, 'spent'],
  ['review.mode = cowboy, fixrounds 0', record('open', { fixrounds: 0 }), { 'review.mode': 'cowboy' }, 'spent'],
  ['review.mode.demo-os = levels beats global cowboy, fixrounds 0', record('open', { fixrounds: 0 }), { 'review.mode.demo-os': 'levels', 'review.mode': 'cowboy' }, undefined],
  ['review.fix_rounds_max.demo-os = x with global 5, fixrounds 2 (invalid stops at default 2)', record('open', { fixrounds: 2 }), { 'review.fix_rounds_max.demo-os': 'x', 'review.fix_rounds_max': '5' }, 'spent'],
]) {
  test(`F5 no open row: ${name} -> ${want ?? 'no field'}`, async () => {
    const { body } = await run({ verdicts: { [P(2)]: leadBlock },
      records: { 'demo-os/demo-os-DM-2': rec }, settings });
    if (want === undefined) assert.equal('fix_round' in card2(body), false);
    else assert.equal(card2(body).fix_round, want);
    assert.equal(body.fix_round_known, true);
  });
}

// ── F6: near misses ──────────────────────────────────────────────────────
test('F6 a queue row for another url does not mark the card', async () => {
  const { body } = await run({ verdicts: { [P(2)]: leadBlock }, queues: { queued: [job(21, 'queued', P(8), 'demo-os-DM-8')] } });
  assert.equal('fix_round' in card2(body), false);
});

test('F6 an APPROVE card and a builder BLOCK card with an open row get no field', async () => {
  const { body } = await run({
    verdicts: { [P(2)]: leadBlock, [P(8)]: approve, [P(6)]: builderBlock },
    queues: { queued: [job(22, 'queued', P(8), 'demo-os-DM-8'), job(23, 'queued', P(6), 'demo-os-DM-6')] },
  });
  assert.equal('fix_round' in body.columns.review.find((c) => c.id === 8), false);
  assert.equal('fix_round' in body.columns.merge_queue[0], false);
});

test('F6 a ledger 404 gives no field; the ledger key asked is the ticket cap key', async () => {
  const { body, calls } = await run({ verdicts: { [P(2)]: leadBlock } });
  assert.equal('fix_round' in card2(body), false);
  const keys = calls.filter((c) => c.url.includes('kind=br_record')).map((c) => new URL(c.url).searchParams.get('key'));
  assert.deepEqual(keys, ['demo-os/demo-os-DM-2']);
});

test('F6 a card with no ticket key asks the <owner>/<repo>#<n> cap key', async () => {
  const board = () => {
    const b = payload();
    delete b.columns.review[0].ticket;
    return b;
  };
  const { body, calls } = await run({ verdicts: { [P(2)]: leadBlock },
    records: { 'demo-os/example-org-demo-os-2': record('ABANDONED', { abandoned_url: P(2) }) } }, board);
  const keys = calls.filter((c) => c.url.includes('kind=br_record')).map((c) => new URL(c.url).searchParams.get('key'));
  assert.deepEqual(keys, ['demo-os/example-org-demo-os-2']);
  assert.equal(card2(body).fix_round, 'spent');
  assert.equal(capKeyOf({ project: 'demo-os', ticket: 'DM-2', pr_url: P(2) }), 'demo-os-DM-2');
  assert.equal(capKeyOf({ project: 'demo-os', pr_url: P(2) }), 'example-org-demo-os-2');
  assert.equal(capKeyOf({ project: 'demo-os' }), null);
});

test('F6 overlayFixRounds leaves merged, dead, command and queue cards unchanged even with a matching row', () => {
  const p = payload();
  for (const c of [...p.columns.merged_deployed, ...p.columns.dead_failed, p.columns.building[0]]) c.verdict_state = 'lead_blocked';
  const ans = { queues: { queued: [job(31, 'queued', P(3)), job(32, 'queued', P(4)), job(33, 'queued', P(5))], claimed: [], done: [] },
    truncated: false, records: {}, caps: {} };
  const out = overlayFixRounds(p, ans);
  assert.deepEqual(out.columns.merged_deployed, p.columns.merged_deployed);
  assert.deepEqual(out.columns.dead_failed, p.columns.dead_failed);
  assert.deepEqual(out.columns.building, p.columns.building);
});

// ── F7: failures fail closed ─────────────────────────────────────────────
for (const [name, queues] of [
  ['a queue read throws', () => new Error('network down (fixture)')],
  ['a queue read answers 503', () => jsonRes({ error: 'overloaded' }, 503)],
  ['a queue read answers junk', () => new Response('not json', { status: 200 })],
  ['one of three queue reads fails', (st) => (st === 'done' ? jsonRes({ error: 'x' }, 500) : jsonRes({ fix_round_jobs: [job(41, 'queued', P(2))] }))],
]) {
  test(`F7 ${name}: fix_round_known:false, no field, the badge reads lead-blocked`, async () => {
    const { body } = await run({ verdicts: { [P(2)]: leadBlock }, queues,
      records: { 'demo-os/demo-os-DM-2': record('ABANDONED', { abandoned_url: P(2) }) } });
    assert.equal(body.fix_round_known, false);
    assert.equal('fix_round' in card2(body), false);
    const tr = render(h(PipelineList, { board: body, external: [], onToggleAudit: () => {} })).split('<tr').find((t) => t.includes('>DM-2<'));
    assert.match(tr, />lead-blocked</);
  });
}

test('F7 a settings read that fails gives no spent from the count', async () => {
  const { body } = await run({ verdicts: { [P(2)]: leadBlock },
    records: { 'demo-os/demo-os-DM-2': record('open', { fixrounds: 9 }) },
    settings: () => jsonRes({ error: 'overloaded' }, 503) });
  assert.equal('fix_round' in card2(body), false);
});

test('F7 a ledger read that fails (503 or junk) gives no field', async () => {
  for (const r of [() => jsonRes({ error: 'x' }, 503), () => jsonRes({ ledgers: [] })]) {
    const { body } = await run({ verdicts: { [P(2)]: leadBlock }, records: r });
    assert.equal('fix_round' in card2(body), false);
  }
});

test('F7 a truncated queue answer never says spent', async () => {
  const { body } = await run({ verdicts: { [P(2)]: leadBlock },
    queues: (st) => jsonRes({ fix_round_jobs: [], truncated: st === 'done' }),
    records: { 'demo-os/demo-os-DM-2': record('ABANDONED', { abandoned_url: P(2) }) } });
  assert.equal('fix_round' in card2(body), false);
});

// ── F8: no lead-blocked card, no new reads ───────────────────────────────
test('F8 no lead-blocked card: 0 calls to fix-rounds, settings or br_record; no fix_round keys', async () => {
  const { body, calls } = await run({ verdicts: { [P(2)]: approve, [P(8)]: builderBlock } });
  assert.equal(calls.filter((c) => c.url.includes('/api/fix-rounds') || c.url.includes('/api/settings/') || c.url.includes('kind=br_record')).length, 0);
  assert.equal('fix_round_known' in body, false);
});

// ── F9: counts and other columns unchanged ───────────────────────────────
test('F9 counts, merged, dead, command and queue cards deep-equal the input', async () => {
  const { body } = await run({ verdicts: { [P(2)]: leadBlock }, queues: { queued: [job(51, 'queued', P(2))] } });
  const before = payload();
  assert.deepEqual(body.counts, before.counts);
  assert.deepEqual(body.columns.merged_deployed, before.columns.merged_deployed);
  assert.deepEqual(body.columns.dead_failed, before.columns.dead_failed);
  assert.deepEqual(body.columns.building, before.columns.building);
  assert.equal(card2(body).fix_round, 'queued');
});
