import test, { afterEach } from 'node:test';
import assert from 'node:assert/strict';
import { h, render as mount } from 'preact';
import { statusLine, tableReportView, sectionLabel, sectionShort, dash } from '../src/lib/table-report-panel.js';
import TableReportPanel from '../src/screens/TableReportPanel.js';
import { flush } from './helpers/settle.js';

// BH-11259 (slice C2 of BH-9925): the TABLE REPORT section of /p/<project>. Body shape
// from GET /api/table-report: { project, sections: [{ section, state, found, detail,
// box, run_at, last_ok_at }], rows: [{ section, name, value, age_days, detail, run_at }],
// total, limit, truncated, as_of }.
//   C1 rows render in a sortable table with 5 headers; C2 sections [] is NOT MEASURED YET;
//   C3 all not-configured is NOT CONFIGURED; C4 all ok with 0 rows is NOTHING FOUND;
//   C4b a timeout with 0 rows shows its state only; C5 a failed read is the error box
//   with RETRY; C6 the real Project page mounts TABLE REPORT directly after HOT FILES

const NOW = Date.now();  // determinism: ok every fixture timestamp below is an offset from this one read
const iso = (minAgo) => new Date(NOW - minAgo * 60000).toISOString();
const SECTIONS = ['empty-table', 'wide-table', 'idle-cron', 'dry-run-retention'];
const sec = (section, o) => ({ section, state: 'ok', found: 0, detail: null, box: 'project-3', run_at: iso(60), last_ok_at: iso(60), ...o });
const allSecs = (o) => SECTIONS.map((s) => sec(s, o));

// ---- the pure half ----

test('tableReportView: each empty state only in its own state', () => {
  assert.equal(tableReportView(null), 'error');
  assert.equal(tableReportView({ rows: [] }), 'error', 'no sections');
  assert.equal(tableReportView({ sections: [] }), 'error', 'no rows');
  assert.equal(tableReportView({ sections: [], rows: [] }), 'not-measured');
  assert.equal(tableReportView({ sections: allSecs({ state: 'not-configured' }), rows: [] }), 'not-configured');
  assert.equal(tableReportView({ sections: allSecs(), rows: [] }), 'nothing-found');
  assert.equal(tableReportView({ sections: [sec('empty-table', { state: 'timeout' }), ...allSecs().slice(1)], rows: [] }), 'status-only');
  assert.equal(tableReportView({ sections: [sec('empty-table', { state: 'not-configured' }), sec('idle-cron', { state: 'no-dsn' })], rows: [] }),
    'status-only', 'some not-configured, one failed: not NOT CONFIGURED');
  assert.equal(tableReportView({ sections: allSecs(), rows: [{ section: 'wide-table', name: 't' }] }), 'rows');
});

test('statusLine: ok, not-configured and a failed section say only what is true', () => {
  assert.equal(statusLine(sec('empty-table', { found: 3 }), NOW), 'EMPTY TABLES > 30 DAYS: ok, 3 found, measured 1h ago');
  assert.equal(statusLine(sec('wide-table', { state: 'not-configured' }), NOW), 'TABLES > 40 COLUMNS: not-configured');
  assert.equal(statusLine(sec('idle-cron', { state: 'no-dsn', detail: 'TABLE_REPORT_DATABASE_URL is not set', run_at: iso(5), last_ok_at: iso(120) }), NOW),
    'IDLE CRONS: no-dsn (TABLE_REPORT_DATABASE_URL is not set) — last good 2h ago');
  assert.equal(statusLine(sec('dry-run-retention', { state: 'error', last_ok_at: null }), NOW), 'RETENTION JOBS IN DRY RUN: error — no good run yet');
  assert.equal(statusLine(sec('empty-table', { found: 2, detail: '2 empty tables of unknown age' }), NOW),
    'EMPTY TABLES > 30 DAYS: ok, 2 found (2 empty tables of unknown age), measured 1h ago');
  assert.equal(sectionShort('dry-run-retention'), 'DRY-RUN RETENTION');
  assert.equal(sectionLabel('idle-cron'), 'IDLE CRONS');
  assert.equal(dash(null), '—');
  assert.equal(dash(0), 0);
});

// ---- the component, mounted into a minimal DOM (hot-files-panel.bh-9925 pattern) ----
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

const URL_REPORT = '/api/coord/table-report?project=project-3';
const body = (o) => ({ project: 'project-3', sections: allSecs(), rows: [], total: 0, limit: 200, truncated: false, as_of: iso(0), ...o });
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
  mount(h(TableReportPanel, { project: 'project-3' }), root);
  mounted.push(root);
  await flush();
  await flush();
  return { root, calls };
}
// The order the GET answers: section, name.
const ROWS = [
  { section: 'dry-run-retention', name: 'purge_old_events', value: 45, age_days: null, detail: 'dry_run row is 1', run_at: iso(60) },
  { section: 'empty-table', name: 'legacy_notes', value: null, age_days: 92, detail: null, run_at: iso(60) },
  { section: 'wide-table', name: 'companies', value: 57, age_days: null, detail: null, run_at: iso(60) }
];
const SECS3 = allSecs().map((s) => ({ ...s, found: ROWS.filter((r) => r.section === s.section).length }));
const names = (root) => byTag(byTag(root, 'tbody')[0], 'tr').map((tr) => byTag(tr, 'td')[1].textContent.trim());

test('C1: rows render in a sortable table with SECTION, NAME, VALUE, AGE (DAYS), DETAIL', async () => {
  const { root, calls } = await mountPanel(() => ({ body: body({ sections: SECS3, rows: ROWS, total: 3 }) }));
  assert.deepEqual(calls.map((c) => [c.method, c.url]), [['GET', URL_REPORT]]);
  const heads = () => byTag(root, 'th');
  assert.deepEqual(heads().map((t) => t.textContent.replace(/[↑↓]/g, '').trim()), ['SECTION', 'NAME', 'VALUE', 'AGE (DAYS)', 'DETAIL']);
  assert.ok(heads().every((t) => byTag(t, 'button').length === 1), 'every header sorts');
  assert.ok(all(root).some((n) => n.attrs && /\btablewrap\b/.test(n.attrs.class || '')), 'the table scrolls inside its own wrapper');
  assert.equal(heads()[0].attrs['aria-sort'], 'ascending');
  assert.deepEqual(names(root), ['purge_old_events', 'legacy_notes', 'companies']);
  const text = root.textContent;
  assert.match(text, /DRY-RUN RETENTION/);
  assert.match(text, /EMPTY TABLE/);
  assert.match(text, /WIDE TABLE/);
  assert.match(text, /EMPTY TABLES > 30 DAYS: ok, 1 found, measured 1h ago/);
  const empty = byTag(byTag(root, 'tbody')[0], 'tr').find((tr) => tr.textContent.includes('legacy_notes'));
  assert.equal(byTag(empty, 'td')[2].textContent.trim(), '—', 'null value is a dash');
  assert.equal(byTag(empty, 'td')[3].textContent.trim(), '92');
  assert.equal(byTag(root, 'a').length, 0, 'a name never links');
  assert.doesNotMatch(text, /NOTHING FOUND|NOT CONFIGURED|NOT MEASURED YET|could not load/);
  click(byTag(heads()[2], 'button')[0]);
  await flush();
  assert.equal(heads()[2].attrs['aria-sort'], 'ascending');
  assert.deepEqual(names(root), ['legacy_notes', 'purge_old_events', 'companies'], 'VALUE ascending, null first');
  click(byTag(heads()[2], 'button')[0]);
  await flush();
  assert.equal(heads()[2].attrs['aria-sort'], 'descending');
  assert.deepEqual(names(root), ['companies', 'purge_old_events', 'legacy_notes']);
});

test('C1: truncated shows "showing N of TOTAL"', async () => {
  const { root } = await mountPanel(() => ({ body: body({ sections: SECS3, rows: ROWS, total: 1200, truncated: true }) }));
  assert.match(root.textContent, /showing 3 of 1,200/);
});

test('C2: sections [] is "NOT MEASURED YET", never NOTHING FOUND or NOT CONFIGURED', async () => {
  const { root } = await mountPanel(() => ({ body: body({ sections: [] }) }));
  assert.match(root.textContent, /NOT MEASURED YET/);
  assert.doesNotMatch(root.textContent, /NOTHING FOUND|NOT CONFIGURED|could not load/);
  assert.equal(byTag(root, 'table').length, 0);
});

test('C3: every section not-configured is "NOT CONFIGURED", with no table', async () => {
  const { root } = await mountPanel(() => ({ body: body({ sections: allSecs({ state: 'not-configured', found: null, run_at: iso(5), last_ok_at: null }) }) }));
  assert.match(root.textContent, /NOT CONFIGURED/);
  assert.match(root.textContent, /IDLE CRONS: not-configured/);
  assert.doesNotMatch(root.textContent, /NOTHING FOUND|NOT MEASURED YET|could not load/);
  assert.equal(byTag(root, 'table').length, 0);
});

test('C4: every section ok with 0 rows is "NOTHING FOUND"', async () => {
  const { root } = await mountPanel(() => ({ body: body() }));
  assert.match(root.textContent, /NOTHING FOUND/);
  assert.match(root.textContent, /TABLES > 40 COLUMNS: ok, 0 found, measured 1h ago/);
  assert.doesNotMatch(root.textContent, /NOT CONFIGURED|NOT MEASURED YET|could not load/);
  assert.equal(byTag(root, 'table').length, 0);
});

test('C4b: one section timed out with 0 rows shows its state, never NOTHING FOUND or NOT CONFIGURED', async () => {
  const secs = [sec('empty-table', { state: 'timeout', found: null, detail: 'query ran past 30s', run_at: iso(5), last_ok_at: iso(180) }), ...allSecs().slice(1)];
  const { root } = await mountPanel(() => ({ body: body({ sections: secs }) }));
  assert.match(root.textContent, /EMPTY TABLES > 30 DAYS: timeout \(query ran past 30s\) — last good 3h ago/);
  const line = all(root).find((n) => n.localName === 'p' && /timeout/.test(n.textContent));
  assert.match(line.style.cssText || '', /var\(--amber\)/, 'a non-ok line is amber');
  const okLine = all(root).find((n) => n.localName === 'p' && /IDLE CRONS: ok/.test(n.textContent));
  assert.doesNotMatch(okLine.style.cssText || '', /amber/);
  assert.doesNotMatch(root.textContent, /NOTHING FOUND|NOT CONFIGURED|NOT MEASURED YET|could not load/);
  assert.equal(byTag(root, 'table').length, 0);
});

for (const [name, answer] of [
  ['a 500', () => ({ status: 500, body: { error: 'boom' } })],
  ['a body without sections', () => ({ body: { project: 'project-3', rows: [] } })],
  ['a body without rows', () => ({ body: { project: 'project-3', sections: [] } })]
]) {
  test(`C5: ${name} is an ErrorBox with RETRY, never an empty state or an empty table`, async () => {
    const { root, calls } = await mountPanel(answer);
    assert.match(root.textContent, /could not load/);
    assert.doesNotMatch(root.textContent, /NOTHING FOUND|NOT CONFIGURED|NOT MEASURED YET/);
    assert.equal(byTag(root, 'table').length, 0);
    const retry = byTag(root, 'button').find((b) => b.textContent.trim() === 'RETRY');
    assert.ok(retry, 'a RETRY button');
    click(retry);
    await flush();
    assert.equal(calls.length, 2, 'RETRY issues a second read');
    assert.ok(calls.every((c) => c.method === 'GET' && c.url === URL_REPORT));
  });
}

test('before the first answer it is a skeleton, neither an error nor an empty state', async () => {
  const doc = fakeDoc();
  globalThis.fetch = () => new Promise(() => {});
  const root = doc.createElement('div');
  mount(h(TableReportPanel, { project: 'project-3' }), root);
  mounted.push(root);
  await flush();
  assert.ok(all(root).some((n) => n.attrs && n.attrs.class === 'skel'), 'a skeleton while loading');
  assert.doesNotMatch(root.textContent, /could not load|NOTHING FOUND|NOT CONFIGURED|NOT MEASURED YET/);
});

test('C6: the real Project page mounts TABLE REPORT directly after HOT FILES and reads it once', async () => {
  const doc = fakeDoc();
  const calls = [];
  globalThis.fetch = async (url, init = {}) => {
    const u = String(url);
    calls.push({ url: u, method: init.method || 'GET' });
    const b = u.startsWith('/api/dash/p/') ? { board: {}, runs: [], builds: [], alerts: [], events: [] }
      : u.startsWith('/api/coord/table-report?') ? body({ project: 'cromford', sections: SECS3, rows: ROWS, total: 3 }) : {};
    return { ok: true, status: 200, text: async () => JSON.stringify(b) };
  };
  const { ProjectScreen } = await import('../src/screens/Project.js');
  const root = doc.createElement('div');
  mount(h(ProjectScreen, { project: 'cromford' }), root);
  mounted.push(root);
  await flush();
  await flush();
  const titles = all(root).filter((n) => n.attrs && n.attrs.class === 'section__title').map((n) => n.textContent);
  assert.equal(titles.filter((t) => t === 'TABLE REPORT').length, 1, titles.join(', '));
  assert.equal(titles.indexOf('TABLE REPORT'), titles.indexOf('HOT FILES') + 1, titles.join(', '));
  const section = all(root).find((n) => n.attrs && n.attrs.class === 'section__title'
    && n.textContent === 'TABLE REPORT').parentNode.parentNode;
  assert.match(section.textContent, /empty tables older than 30 days, tables over 40 columns/);
  assert.match(section.textContent, /legacy_notes/);
  assert.match(section.textContent, /companies/);
  assert.deepEqual(calls.filter((c) => /table-report/.test(c.url)).map((c) => `${c.method} ${c.url}`),
    ['GET /api/coord/table-report?project=cromford']);
});
