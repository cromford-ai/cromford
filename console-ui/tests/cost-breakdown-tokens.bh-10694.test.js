import test from 'node:test';
import assert from 'node:assert/strict';
import { render } from 'preact-render-to-string';
import { h } from 'preact';
// Namespace import, so a missing export fails its own test rather than the file.
import * as Screen from '../src/screens/CostBreakdown.js';

// BH-10694: the 4 token sums GET /api/metrics/cost-breakdown now returns on each
// group (input_toks, output_toks, cache_read, cache_write) are 4 sortable
// columns of the /costs group tables. No new request: they ride the answer the
// section already fetches. Absent is not zero: a null sum renders '—'.

const data = {
  since: '2099-09-25T00:00:00Z', until: '2099-09-25T12:00:00Z', group: ['project'], filters: {},
  total: { usd: 3, cash_usd: 3, equiv_usd: 0, calls: 3, unpriced_calls: 0,
    input_toks: 1234567, output_toks: 89, cache_read: 4500, cache_write: null },
  groups: [
    { project: 'alpha', usd: 2, cash_usd: 2, equiv_usd: 0, calls: 2, unpriced_calls: 0, last_ts: '2099-09-25T11:00:00Z',
      input_toks: 1234567, output_toks: 89, cache_read: 4500, cache_write: null },
    { project: 'beta', usd: 1, cash_usd: 1, equiv_usd: 0, calls: 1, unpriced_calls: 0, last_ts: '2099-09-25T10:00:00Z',
      input_toks: null, output_toks: null, cache_read: null, cache_write: null }
  ],
  truncated: false, as_of: '2099-09-25T12:00:00Z'
};
const view = (d) => render(h(Screen.CostBreakdownView, {
  data: d, error: null, loading: false, reload: () => {}, win: 'today', onWin: () => {}, view: 'project', onView: () => {}
}));
const strip = (markup) => markup.replace(/<!--.*?-->/g, '').replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ');
const LABELS = ['IN TOK', 'OUT TOK', 'CACHE READ', 'CACHE WRITE'];

test('T1: the group table shows the 4 token headers, each a sort button, not hidden', () => {
  const out = view(data);
  for (const label of LABELS) {
    const i = out.indexOf(`${label}`);
    assert.ok(i >= 0, `${label} header is not rendered`);
    const th = out.slice(out.lastIndexOf('<th', i), out.indexOf('</th>', i));
    assert.match(th, /<button type="button"/, `${label} is not a sort button: ${th}`);
    assert.match(th, new RegExp(`title="sort by ${label.toLowerCase()}"`));
    assert.doesNotMatch(out.slice(0, i), /\shidden(=|\s|>)|display:\s*none|visibility:\s*hidden/, `${label} sits under a hidden element`);
  }
  // In the order the plan asks: after UNPRICED.
  const at = ['UNPRICED', ...LABELS].map((l) => out.indexOf(`${l}`));
  assert.deepEqual([...at].sort((a, b) => a - b), at, 'the token headers follow UNPRICED in order');
  // The table keeps its own horizontal scroll (a 390 px screen gets no body scroll).
  assert.match(out, /class="tablewrap tablewrap--wide"/);
});

test('T2: cells carry thousands separators; a null sum is a dash, never 0', () => {
  const text = strip(view(data));
  assert.match(text, /alpha .*?1,234,567 89 4,500 —/, text);
  assert.match(text, /beta .*?— — — —/, text);
});

test('T3: each token column sorts by the raw number', () => {
  const cols = Screen.countColumns;
  assert.ok(Array.isArray(cols), 'countColumns is exported');
  const want = { input_toks: 'IN TOK', output_toks: 'OUT TOK', cache_read: 'CACHE READ', cache_write: 'CACHE WRITE' };
  for (const [field, label] of Object.entries(want)) {
    const col = cols.find((c) => c.label === label);
    assert.ok(col, `${label} column`);
    assert.equal(col.align, 'right');
    assert.equal(typeof col.sort, 'function');
    assert.equal(col.sort({ [field]: 42 }), 42);
    assert.equal(col.sort({ [field]: null }), null);
    assert.equal(col.sort({}), null, 'absent sorts as null');
  }
});
