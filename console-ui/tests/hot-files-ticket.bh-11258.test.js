import test, { afterEach } from 'node:test';
import assert from 'node:assert/strict';
import { h, render as mount } from 'preact';
import { hotFileTicket } from '../src/lib/hot-files-panel.js';
import HotFilesPanel from '../src/screens/HotFilesPanel.js';
import { installDom, routedFetch, all, fire } from './helpers/fake-dom.bh-5750.js';
import { flush } from './helpers/settle.js';

// BH-11258 (T3): the TICKET column of the HOT FILES table on /p/<project>.
// GET /api/hot-files (worker/jobs/src/routes/hot-files.js, T2) puts
// ticket {id, key, url, status} | null on each row.
//   P1 a row with an open ticket renders a link with its key, href and target=_blank
//   P2 a row with no ticket renders '—'; a closed ticket renders 'BH-1 (closed)'
//   P3 a click on TICKET sorts ascending, a second click descending, with the indicator

const NOW = Date.now();  // determinism: ok every fixture timestamp below is an offset from this one read
const iso = (minAgo) => new Date(NOW - minAgo * 60000).toISOString();
const SHA = '0123456789abcdef0123456789abcdef01234567';
const run = { project: 'project-3', repo: 'example-org/project-3', status: 'ok', window_days: 14, share_pct: 20,
  ref_sha: SHA, pr_merges: 103, run_at: iso(60), last_ok_at: iso(60) };
const hot = (o) => ({ kind: 'file', name: 'bin/a.sh', changed_prs: 21, pr_merges: 103, share_pct: 20, window_days: 14,
  ref_sha: SHA, first_seen_day: '2026-11-28', last_seen_day: '2026-11-30', days_on_list: 3, run_at: iso(60),
  ticket: null, ...o });
const URL12 = 'https://github.com/o/r/issues/12000';
const ROWS = [
  hot({ name: 'prisma/schema.prisma', changed_prs: 32, ticket: { id: '12000', key: 'BH-12000', url: URL12, status: 'open' } }),
  hot({ kind: 'function', name: 'mk_erase_company', changed_prs: 25 }),
  hot({ name: 'src/h2.ts', changed_prs: 21, ticket: { id: '1', key: 'BH-1', url: 'https://github.com/o/r/issues/1', status: 'closed' } })
];

const byTag = (root, tag) => all(root).filter((n) => n.localName === tag);
const mounted = [];
afterEach(() => { while (mounted.length) mount(null, mounted.pop()); });
async function mountPanel(rows) {
  const doc = installDom();
  routedFetch(() => [200, { project: 'project-3', run, hot_files: rows, total: rows.length, limit: 50, truncated: false, as_of: iso(0) }]);
  const root = doc.createElement('div');
  mount(h(HotFilesPanel, { project: 'project-3' }), root);
  mounted.push(root);
  await flush();
  await flush();
  return root;
}
const heads = (root) => byTag(root, 'th');
const ticketHead = (root) => heads(root).find((t) => t.textContent.replace(/[↑↓]/g, '').trim() === 'TICKET');
const ticketCol = (root) => heads(root).indexOf(ticketHead(root));
const rowOf = (root, name) => byTag(byTag(root, 'tbody')[0], 'tr').find((tr) => tr.textContent.includes(name));
const ticketCell = (root, name) => byTag(rowOf(root, name), 'td')[ticketCol(root)];
const ticketTexts = (root) => byTag(byTag(root, 'tbody')[0], 'tr').map((tr) => byTag(tr, 'td')[ticketCol(root)].textContent.trim());

test('hotFileTicket: key, closed suffix, https-only href, sort key; no ticket is a dash', () => {
  assert.deepEqual(hotFileTicket({ ticket: { key: 'BH-12000', url: URL12, status: 'open' } }),
    { text: 'BH-12000', href: URL12, sort: 'BH-12000' });
  assert.deepEqual(hotFileTicket({ ticket: { key: 'BH-1', url: URL12, status: 'closed' } }),
    { text: 'BH-1 (closed)', href: URL12, sort: 'BH-1' });
  assert.equal(hotFileTicket({ ticket: { key: 'BH-2', url: 'http://x/2', status: 'open' } }).href, null, 'http is never a link');
  assert.equal(hotFileTicket({ ticket: { key: 'BH-2', url: 'javascript:alert(1)', status: 'open' } }).href, null);
  for (const r of [{ ticket: null }, {}, null, { ticket: { key: '', url: URL12 } }]) {
    assert.deepEqual(hotFileTicket(r), { text: '—', href: null, sort: '' }, JSON.stringify(r));
  }
});

test('P1: a row with an open ticket renders a link BH-12000 to its url in a new tab', async () => {
  const root = await mountPanel(ROWS);
  assert.ok(ticketHead(root), 'a TICKET header');
  const cell = ticketCell(root, 'prisma/schema.prisma');
  const a = byTag(cell, 'a');
  assert.equal(a.length, 1, 'the ticket cell holds one link');
  assert.equal(a[0].textContent.trim(), 'BH-12000');
  assert.equal(a[0].attrs.href, URL12);
  assert.equal(a[0].attrs.target, '_blank');
  assert.equal(a[0].attrs.rel, 'noopener noreferrer');
});

test('P2: no ticket is "—"; a closed ticket is "BH-1 (closed)"', async () => {
  const root = await mountPanel(ROWS);
  assert.equal(ticketCell(root, 'mk_erase_company').textContent.trim(), '—');
  assert.equal(byTag(ticketCell(root, 'mk_erase_company'), 'a').length, 0, 'no ticket, no link');
  assert.equal(ticketCell(root, 'src/h2.ts').textContent.trim(), 'BH-1 (closed)');
});

test('P3: TICKET sorts ascending on the first click, descending on the second, with the indicator', async () => {
  const root = await mountPanel(ROWS);
  assert.equal(byTag(ticketHead(root), 'button').length, 1, 'the TICKET header is a sort button');
  fire(byTag(ticketHead(root), 'button')[0], 'click');
  await flush();
  assert.equal(ticketHead(root).attrs['aria-sort'], 'ascending');
  assert.match(ticketHead(root).textContent, /↑/);
  assert.deepEqual(ticketTexts(root), ['BH-1 (closed)', 'BH-12000', '—'], 'no ticket sinks (the shared sort rule)');
  fire(byTag(ticketHead(root), 'button')[0], 'click');
  await flush();
  assert.equal(ticketHead(root).attrs['aria-sort'], 'descending');
  assert.match(ticketHead(root).textContent, /↓/);
  assert.deepEqual(ticketTexts(root), ['BH-12000', 'BH-1 (closed)', '—'], 'no ticket sinks either way');
});
