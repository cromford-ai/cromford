import test from 'node:test';
import assert from 'node:assert/strict';
import { render } from 'preact-render-to-string';
import { h } from 'preact';
// Namespace import, so a missing export fails its own test rather than the file.
import * as Costs from '../src/screens/Costs.js';
import { spendRows } from '../src/lib/spend.js';
import { SortableTable } from '../src/ui/SortableTable.js';

// BH-9595: the GH CALLS / MERGED PR · 7D column on /costs. The value is
// summary.json projects.<p>.gh_calls_per_merged_pr_7d (bin/cost-rollup.sh),
// passed through spend[] by GET /api/costs and mapped by lib/spend.js.

const LABEL = 'GH CALLS / MERGED PR · 7D';
const KEY = 'gh_calls_per_merged_pr_7d';

const spendRow = (project, merged, gh, extra = {}) => ({
  project, cost_24h: 1, cost_7d: 7, cost_30d: 30, cost_per_merged_pr_7d: 1,
  merged_prs_7d: merged, triage_share_7d: 0.1, unpriced_calls_7d: 0, cash_cost_7d: 0,
  cash_cost_24h: 0, unknown_billing_calls_7d: 0, unknown_billing_calls_24h: 0,
  stages_7d: null, [KEY]: gh, ...extra,
});

const costs = {
  spend: [
    spendRow('alpha-os', 7, 100),
    spendRow('beta-os', 0, null),
    spendRow('gamma-os', 4, 1234),
  ],
  fleet_cost_24h: 3, fleet_cost_7d: 21, fleet_cost_30d: 90, spend_age_min: 10,
};

const ths = (markup) => String(markup).match(/<th\b[^>]*>[\s\S]*?<\/th>/g) || [];
const trs = (markup) => (String(markup).match(/<tbody>[\s\S]*<\/tbody>/) || [''])[0]
  .match(/<tr\b[^>]*>[\s\S]*?<\/tr>/g) || [];
const cells = (tr) => [...tr.matchAll(/<td\b[^>]*>([\s\S]*?)<\/td>/g)].map((m) => m[1].replace(/<[^>]+>/g, '').trim());

test('G1 spendRows maps gh_calls_per_merged_pr_7d; unavailable and non-numbers are null', () => {
  const rows = spendRows({
    spend: [
      spendRow('a', 7, 100),
      spendRow('b', 7, '42'),
      spendRow('c', 7, null),
      spendRow('d', 7, ''),
      { project: 'e', unavailable: true, [KEY]: 100 },
      { project: 'f' },
    ],
  });
  assert.deepEqual(rows.map((r) => r[KEY]), [100, 42, null, null, null, null]);
});

test('G2 SpendSection: the header sits in a <th> with a sort button, after MERGED 7D', () => {
  const out = render(h(Costs.SpendSection, { costs }));
  const heads = ths(out);
  const i = heads.findIndex((th) => th.includes(LABEL));
  assert.ok(i >= 0, `no <th> carries ${LABEL}`);
  assert.match(heads[i], /<button type="button"/, 'the header is a sort button');
  assert.match(heads[i - 1], /MERGED 7D/, 'the column comes right after MERGED 7D');
  assert.match(out, /class="tablewrap/, 'the table scrolls inside .tablewrap');
});

test('G3 SpendSection: 100 renders, merged 0 renders n/a, a big value has a comma', () => {
  const out = render(h(Costs.SpendSection, { costs }));
  const col = ths(out).findIndex((th) => th.includes(LABEL));
  const byProject = Object.fromEntries(trs(out).map(cells).map((c) => [c[0], c[col]]));
  assert.equal(byProject['alpha-os'], '100');
  assert.equal(byProject['beta-os'], 'n/a');
  assert.equal(byProject['gamma-os'], '1,234');
});

test('G4 the cell: null is a dash, never 0', () => {
  const out = render(Costs.ghCallsPerMergedPrColumn.cell({ merged_prs_7d: 3, [KEY]: null }));
  assert.match(out, />—</);
  assert.doesNotMatch(out, />0</);
});

test('G5 SortableTable sorts the column asc then desc, with aria-sort on its th', () => {
  const project = { key: 'project', label: 'PROJECT', sort: (r) => r.project, cell: (r) => r.project };
  const cols = [project, Costs.ghCallsPerMergedPrColumn];
  const rows = spendRows(costs).filter((r) => r[KEY] !== null);
  const order = (dir) => {
    const out = render(h(SortableTable, { columns: cols, rows, rowKey: (r) => r.project, defaultSort: KEY, defaultDir: dir }));
    const th = ths(out).find((t) => t.includes(LABEL));
    return { out, th, projects: trs(out).map((tr) => cells(tr)[0]) };
  };
  const asc = order('asc');
  const desc = order('desc');
  assert.deepEqual(asc.projects, ['alpha-os', 'gamma-os']);
  assert.deepEqual(desc.projects, ['gamma-os', 'alpha-os']);
  assert.match(asc.th, /aria-sort="ascending"/);
  assert.match(desc.th, /aria-sort="descending"/);
  assert.match(asc.th, /class="arrow"[^>]*>↑/);
  assert.match(desc.th, /class="arrow"[^>]*>↓/);
  assert.match(asc.out, /^<div class="tablewrap/);
});
