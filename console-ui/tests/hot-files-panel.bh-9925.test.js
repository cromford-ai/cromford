import test, { afterEach } from 'node:test';
import assert from 'node:assert/strict';
import { h, render as mount } from 'preact';
import { hotFileCells, hotFilesNote, shareText, shareValue } from '../src/lib/hot-files-panel.js';
import HotFilesPanel from '../src/screens/HotFilesPanel.js';
import { flush } from './helpers/settle.js';

// BH-9925 slice C0: the HOT FILES section of /p/<project>. Body shape from
// GET /api/hot-files (worker/jobs/src/routes/hot-files.js): { project,
// run: null | {...}, hot_files: [{ kind, name, changed_prs, pr_merges,
// share_pct, days_on_list, ... }], total, truncated, as_of }.
//   P1 rows render the visible name and "32 of 103 (31%)"; a function row has no link
//   P2 SHARE OF PRS sorts desc by default; a click sorts ascending, a second descending
//   P3 run null is NOT MEASURED YET; P4 an ok run with 0 rows is NO HOT FILES with
//      "N merged PRs in D days"; P5 a failed read is the error box with RETRY
//   D2 the real Project page mounts HOT FILES directly after CONTRACT CHANGES

const SHA = '0123456789abcdef0123456789abcdef01234567';
const NOW = Date.now();  // determinism: ok every fixture timestamp below is an offset from this one read
const iso = (minAgo) => new Date(NOW - minAgo * 60000).toISOString();
const okRun = (o) => ({ project: 'project-3', repo: 'example-org/project-3', box: 'project-3', status: 'ok', detail: null,
  window_days: 14, share_pct: 20, since: iso(20160), until: iso(60), ref_sha: SHA, pr_merges: 103, other_commits: 4,
  files_total: 410, functions_total: 3, excluded: 2, rows_stored: 3, run_at: iso(60), last_ok_at: iso(60), ...o });

// ---- the pure half ----

test('shareText and shareValue: the share of merged PRs, rounded down; no share is a dash and sorts last', () => {
  assert.equal(shareText(32, 103), '32 of 103 (31%)');
  assert.equal(shareText(21, 103), '21 of 103 (20%)', 'rounded down, as the measurer prints it');
  assert.equal(shareText(2, 3), '2 of 3 (66%)', 'rounded down, never up to 67%');
  for (const [c, p] of [[null, 103], [3, 0], ['x', 10], [1.5, 10], [-1, 10]]) assert.equal(shareText(c, p), '—', `${c}/${p}`);
  assert.ok(shareValue({ changed_prs: 21, pr_merges: 103 }) > shareValue({ changed_prs: 20, pr_merges: 200 }));
  assert.equal(shareValue({ changed_prs: 3, pr_merges: 0 }), -1);
});

test('hotFileCells: a file links to its history at the sha; a function and a run with no repo never link', () => {
  const c = hotFileCells({ kind: 'file', name: 'prisma/my schema.prisma', changed_prs: 32, pr_merges: 103 }, 'project-3', okRun());
  // TEST-CHANGE (BH-11341): field asserts in place of a whole-object deep-equal (payload-pin lint).
  assert.equal(c.kind, 'FILE');
  assert.equal(c.share, '32 of 103 (31%)');
  assert.equal(c.href, `https://github.com/example-org/project-3/commits/${SHA}/prisma/my%20schema.prisma`);
  assert.equal(hotFileCells({ kind: 'function', name: 'mk_erase_company', changed_prs: 25, pr_merges: 103 }, 'p', okRun()).href, null);
  assert.equal(hotFileCells({ kind: 'function', name: 'f' }, 'p', okRun()).kind, 'FUNCTION');
  assert.equal(hotFileCells({ kind: 'file', name: 'a.ts' }, 'p', okRun({ repo: null })).href, null, 'no repo');
  assert.equal(hotFileCells({ kind: 'file', name: 'a.ts' }, 'p', okRun({ ref_sha: null })).href, null, 'no sha');
  assert.equal(hotFileCells({ kind: 'file', name: 'a.ts' }, 'p', null).href, null, 'no run');
});

test('hotFilesNote: never measured, measured with its scope, and a failed latest run say only what is true', () => {
  assert.equal(hotFilesNote(null, NOW), 'never measured');
  assert.equal(hotFilesNote(okRun({ run_at: iso(120) }), NOW), 'last measured 2h ago, 103 merged PRs in 14 days, hot above 20%');
  assert.equal(hotFilesNote(okRun({ status: 'shallow', detail: 'shallow clone', run_at: iso(5), last_ok_at: iso(180) }), NOW),
    'latest run failed: shallow (shallow clone) — showing the list from 3h ago');
  assert.equal(hotFilesNote(okRun({ status: 'error', last_ok_at: null }), NOW), 'latest run failed: error — no successful run yet');
});

// ---- the component, mounted into a minimal DOM (conflict-hotspots-panel.bh-5267 pattern) ----
class FakeNode {
  constructor(nodeType, name, data) {
    Object.assign(this, { nodeType, localName: name, nodeName: name ? name.toUpperCase() : '#text', data,
      childNodes: [], parentNode: null, attrs: {}, style: {}, listeners: {} });
  }
  get firstChild() { return this.childNodes[0] || null; }
  get nextSibling() {
    if (!this.parentNode) return null;
    const s = this.parentNode.childNodes;
    return s[s.indexOf(this) + 1] || null;
  }
  insertBefore(n, ref) {
    if (n.parentNode) n.parentNode.removeChild(n);
    n.parentNode = this;
    const i = ref ? this.childNodes.indexOf(ref) : -1;
    if (i < 0) this.childNodes.push(n); else this.childNodes.splice(i, 0, n);
    return n;
  }
  appendChild(n) { return this.insertBefore(n, null); }
  removeChild(n) { this.childNodes.splice(this.childNodes.indexOf(n), 1); n.parentNode = null; return n; }
  remove() { if (this.parentNode) this.parentNode.removeChild(this); }
  setAttribute(k, v) { this.attrs[k] = String(v); }
  removeAttribute(k) { delete this.attrs[k]; }
  getAttribute(k) { return k in this.attrs ? this.attrs[k] : null; }
  addEventListener(t, fn) { this.listeners[t] = fn; }
  removeEventListener(t) { delete this.listeners[t]; }
  get onclick() { return null; } // preact lowercases the event name only when on<name> exists
  focus() {}
  querySelector() { return null; }
  querySelectorAll() { return []; }
  get textContent() { return this.nodeType === 3 ? String(this.data) : this.childNodes.map((c) => c.textContent).join(''); }
}
const all = (n, out = []) => { out.push(n); n.childNodes.forEach((c) => all(c, out)); return out; };
const byTag = (root, tag) => all(root).filter((n) => n.localName === tag);
const click = (n) => n.listeners.click.call(n, { type: 'click', target: n, currentTarget: n });
const mounted = [];
afterEach(() => { while (mounted.length) mount(null, mounted.pop()); });

const URL_LIST = '/api/coord/hot-files?project=project-3';
const hot = (o) => ({ kind: 'file', name: 'bin/a.sh', changed_prs: 21, pr_merges: 103, share_pct: 20, window_days: 14,
  since: iso(20160), until: iso(60), ref_sha: SHA, first_seen_day: '2026-11-28', last_seen_day: '2026-11-30',
  days_on_list: 3, run_at: iso(60), ...o });
const body = (o) => ({ project: 'project-3', run: okRun(), hot_files: [], total: 0, limit: 50, truncated: false, as_of: iso(0), ...o });
const fakeDoc = () => {
  const doc = new FakeNode(9, '#document');
  doc.createElement = (t) => new FakeNode(1, t);
  doc.createElementNS = (_, t) => new FakeNode(1, t);
  doc.createTextNode = (d) => new FakeNode(3, null, d);
  globalThis.document = doc;
  globalThis.window = globalThis.window || { dispatchEvent() {}, addEventListener() {}, removeEventListener() {} };
  return doc;
};
async function mountPanel(answer) {
  const doc = fakeDoc();
  const calls = [];
  globalThis.fetch = async (url, init = {}) => {
    calls.push({ url: String(url), method: init.method || 'GET' });
    const { status = 200, body: b } = answer(String(url), calls.length);
    return { ok: status < 400, status, text: async () => JSON.stringify(b) };
  };
  const root = doc.createElement('div');
  mount(h(HotFilesPanel, { project: 'project-3' }), root);
  mounted.push(root);
  await flush();
  await flush();
  return { root, calls };
}
// The order the GET answers (changed_prs desc); the default sort is by share.
const THREE = [
  hot({ name: 'prisma/schema.prisma', changed_prs: 32, days_on_list: 5 }),
  hot({ kind: 'function', name: 'mk_erase_company', changed_prs: 25, days_on_list: 1 }),
  hot({ name: 'src/h2.ts', changed_prs: 21, days_on_list: 2 })
];
const names = (root) => byTag(byTag(root, 'tbody')[0], 'tr').map((tr) => byTag(tr, 'td')[1].textContent.trim());

test('P1: rows show the name and "32 of 103 (31%)"; the function row is plain text, the file row a link', async () => {
  const { root, calls } = await mountPanel(() => ({ body: body({ hot_files: THREE, total: 3 }) }));
  assert.deepEqual(calls.map((c) => [c.method, c.url]), [['GET', URL_LIST]]);
  const text = root.textContent;
  assert.match(text, /prisma\/schema\.prisma/);
  assert.match(text, /32 of 103 \(31%\)/);
  assert.match(text, /mk_erase_company/);
  assert.match(text, /last measured 1h ago, 103 merged PRs in 14 days, hot above 20%/);
  const a = byTag(root, 'a');
  assert.ok(a.some((x) => x.attrs.href === `https://github.com/example-org/project-3/commits/${SHA}/prisma/schema.prisma`));
  assert.ok(!a.some((x) => x.textContent.includes('mk_erase_company')), 'a function never links');
  const fnRow = byTag(byTag(root, 'tbody')[0], 'tr').find((tr) => tr.textContent.includes('mk_erase_company'));
  assert.match(fnRow.textContent, /FUNCTION/);
  assert.match(fnRow.textContent, /25 of 103 \(24%\)/);
});

test('P2: every header sorts; SHARE OF PRS is desc by default, a click ascends, a second descends', async () => {
  const { root } = await mountPanel(() => ({ body: body({ hot_files: THREE, total: 3 }) }));
  const heads = () => byTag(root, 'th');
  assert.deepEqual(heads().map((t) => t.textContent.replace(/[↑↓]/g, '').trim()), ['KIND', 'NAME', 'SHARE OF PRS', 'PRS', 'DAYS ON LIST', 'TICKET']);
  assert.ok(heads().every((t) => byTag(t, 'button').length === 1), 'every header sorts');
  assert.ok(all(root).some((n) => n.attrs && /\btablewrap\b/.test(n.attrs.class || '')), 'the table scrolls inside its own wrapper');
  assert.equal(heads()[2].attrs['aria-sort'], 'descending');
  assert.match(heads()[2].textContent, /↓/);
  assert.deepEqual(names(root), ['prisma/schema.prisma', 'mk_erase_company', 'src/h2.ts']);
  click(byTag(heads()[2], 'button')[0]);
  await flush();
  assert.equal(heads()[2].attrs['aria-sort'], 'ascending');
  assert.match(heads()[2].textContent, /↑/);
  assert.deepEqual(names(root), ['src/h2.ts', 'mk_erase_company', 'prisma/schema.prisma']);
  click(byTag(heads()[2], 'button')[0]);
  await flush();
  assert.equal(heads()[2].attrs['aria-sort'], 'descending');
  assert.deepEqual(names(root), ['prisma/schema.prisma', 'mk_erase_company', 'src/h2.ts']);
  click(byTag(heads()[4], 'button')[0]);
  await flush();
  assert.deepEqual(names(root), ['mk_erase_company', 'src/h2.ts', 'prisma/schema.prisma'], 'DAYS ON LIST ascending');
});

test('P3: run null is "NOT MEASURED YET", not "NO HOT FILES"', async () => {
  const { root } = await mountPanel(() => ({ body: body({ run: null }) }));
  assert.match(root.textContent, /NOT MEASURED YET/);
  assert.match(root.textContent, /never measured/);
  assert.doesNotMatch(root.textContent, /NO HOT FILES|could not load/);
});

test('P4: an ok run with zero rows is "NO HOT FILES" with "N merged PRs in D days"', async () => {
  const { root } = await mountPanel(() => ({ body: body({ run: okRun({ pr_merges: 276, run_at: iso(120) }) }) }));
  assert.match(root.textContent, /NO HOT FILES/);
  assert.match(root.textContent, /276 merged PRs in 14 days/);
  assert.doesNotMatch(root.textContent, /NOT MEASURED YET|could not load/);
  assert.equal(byTag(root, 'table').length, 0);
});

test('P4: a failed run with no good list yet is "NOT MEASURED YET"; with one it keeps the rows under the note', async () => {
  const a = await mountPanel(() => ({ body: body({ run: okRun({ status: 'fetch-failed', last_ok_at: null }) }) }));
  assert.match(a.root.textContent, /NOT MEASURED YET/);
  assert.doesNotMatch(a.root.textContent, /NO HOT FILES/);
  mount(null, mounted.pop());
  const b = await mountPanel(() => ({ body: body({ run: okRun({ status: 'timeout', run_at: iso(5), last_ok_at: iso(180) }),
    hot_files: THREE, total: 3 }) }));
  const text = b.root.textContent;
  assert.match(text, /latest run failed: timeout — showing the list from 3h ago/);
  assert.ok(text.indexOf('latest run failed') < text.indexOf('prisma/schema.prisma'), 'the note sits above the table');
  assert.equal(byTag(byTag(b.root, 'tbody')[0], 'tr').length, 3);
});

test('P4: truncated shows the capped note', async () => {
  const { root } = await mountPanel(() => ({ body: body({ hot_files: THREE, total: 120, truncated: true }) }));
  assert.match(root.textContent, /showing 3 of 120/);
});

for (const [name, answer] of [
  ['a 500', () => ({ status: 500, body: { error: 'boom' } })],
  ['a body without hot_files', () => ({ body: { project: 'project-3', run: null } })]
]) {
  test(`P5: ${name} is an ErrorBox with RETRY, never an empty state or an empty table`, async () => {
    const { root, calls } = await mountPanel(answer);
    assert.match(root.textContent, /could not load/);
    assert.doesNotMatch(root.textContent, /NO HOT FILES|NOT MEASURED YET/);
    assert.equal(byTag(root, 'table').length, 0);
    const retry = byTag(root, 'button').find((b) => b.textContent.trim() === 'RETRY');
    assert.ok(retry, 'a RETRY button');
    click(retry);
    await flush();
    assert.equal(calls.length, 2, 'RETRY issues a second read');
    assert.ok(calls.every((c) => c.method === 'GET' && c.url === URL_LIST));
  });
}

test('before the first answer it is a skeleton, neither an error nor an empty state', async () => {
  const doc = fakeDoc();
  globalThis.fetch = () => new Promise(() => {});
  const root = doc.createElement('div');
  mount(h(HotFilesPanel, { project: 'project-3' }), root);
  mounted.push(root);
  await flush();
  assert.ok(all(root).some((n) => n.attrs && n.attrs.class === 'skel'), 'a skeleton while loading');
  assert.doesNotMatch(root.textContent, /could not load|NO HOT FILES|NOT MEASURED YET/);
});

test('D2: the real Project page mounts HOT FILES directly after CONTRACT CHANGES and reads 50 rows', async () => {
  const doc = fakeDoc();
  const calls = [];
  globalThis.fetch = async (url, init = {}) => {
    const u = String(url);
    calls.push({ url: u, method: init.method || 'GET' });
    const b = u.startsWith('/api/dash/p/') ? { board: {}, runs: [], builds: [], alerts: [], events: [] }
      : u.startsWith('/api/coord/hot-files?') ? body({ project: 'cromford', hot_files: THREE, total: 3 }) : {};
    return { ok: true, status: 200, text: async () => JSON.stringify(b) };
  };
  const { ProjectScreen } = await import('../src/screens/Project.js');
  const root = doc.createElement('div');
  mount(h(ProjectScreen, { project: 'cromford' }), root);
  mounted.push(root);
  await flush();
  await flush();
  const titles = all(root).filter((n) => n.attrs && n.attrs.class === 'section__title').map((n) => n.textContent);
  assert.equal(titles.filter((t) => t === 'HOT FILES').length, 1, titles.join(', '));
  assert.equal(titles.indexOf('HOT FILES'), titles.indexOf('CONTRACT CHANGES') + 1, titles.join(', '));
  const section = all(root).find((n) => n.attrs && n.attrs.class === 'section__title'
    && n.textContent === 'HOT FILES').parentNode.parentNode;
  assert.match(section.textContent, /files and SQL functions that more than the set share of merged PRs changed, measured daily/);
  assert.match(section.textContent, /32 of 103 \(31%\)/);
  assert.deepEqual(calls.filter((c) => /hot-files/.test(c.url)).map((c) => `${c.method} ${c.url}`),
    ['GET /api/coord/hot-files?project=cromford']);
});
