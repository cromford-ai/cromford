// Headless visual check of the hosted product board screens (BH-8919, BH-7913
// wave 2, plan task T10).
//
// Not a unit test. It serves the BUILT dist/ over http (the files `vite
// preview` serves) and answers every /api/* read from the fixtures below: one
// hosted project `acme` (adapter `board`, prefix /api/hosted-board/acme) with 3
// tickets, one of them mirrored (source `github`), and one snapshot project
// `snap`. It opens 4 screens in chromium, in the mill (dark) and paper (light)
// themes, at 1440 and 390 px:
//   board   /board/acme
//   create  /board/acme with the NEW TICKET modal open
//   ticket  /t/ACME-1?project=acme (the ticket actions)
//   kanban  /kanban, BOARDS tab (the hosted pane beside a snapshot pane)
// For each one it checks what a user sees:
//   V1 the screen's main element is visible (table rows, dialog, actions, pane)
//   V2 at 390: document.documentElement.scrollWidth <= 390
//   V3 no page errors
// and records getComputedStyle for the table row height, the cell font size,
// the header font and the modal width.
//
// The reference. The plan names cromford-web docs/design/mission-control-line.html
// first. That repo is not on the boxes, so the fallback is
// console-ui/design/Kanban.dc.html (rendered here, its card key and card text)
// plus the shared .tbl as the Kanban LIST view renders it (the board list uses
// the same SortableTable and adds no table override). The reference files hold
// no table and no modal, so the modal is compared with the .modal max-width.
// A px delta is a PR-body note, not a failure.
//
// Writes 16 PNGs and computed.json to /tmp/bh-8919-shots/ (or --shots <dir>),
// and prints the computed-value table as markdown.
//
//   npm run build && node tests/drive/board.bh-8919-drive.mjs
//
// Exit 0 = every check passed and the 16 PNGs are on disk, 1 = a check failed,
// 2 = no dist/ or a bad argument (nothing is written).

import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { createRequire } from 'node:module';
import { execSync } from 'node:child_process';

const here = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(here, '../..');
const dist = path.join(root, 'dist');
const refFile = path.join(root, 'design', 'Kanban.dc.html');

const args = process.argv.slice(2);
for (let i = 0; i < args.length; i += 2) {
  if (args[i] !== '--shots' || args[i + 1] === undefined) {
    console.error(`usage: node tests/drive/board.bh-8919-drive.mjs [--shots <dir>] (bad argument: ${args[i]})`);
    process.exit(2);
  }
}
const shotDir = path.resolve(args.includes('--shots') ? args[args.indexOf('--shots') + 1] : '/tmp/bh-8919-shots');
if (!fs.existsSync(path.join(dist, 'index.html'))) {
  console.error('dist/ is not built — run `npm run build` first');
  process.exit(2);
}

const require = createRequire(import.meta.url);
let chromium;
try {
  ({ chromium } = require('playwright'));
} catch {
  process.env.NODE_PATH = [process.env.NODE_PATH, execSync('npm root -g').toString().trim()].filter(Boolean).join(path.delimiter);
  require('node:module').Module._initPaths();
  ({ chromium } = require('playwright'));
}

const MIME = { '.html': 'text/html', '.js': 'text/javascript', '.css': 'text/css', '.woff2': 'font/woff2', '.svg': 'image/svg+xml', '.png': 'image/png', '.json': 'application/json' };

// ── Fixtures (the wave 1 shapes, the same as the BH-8919 unit tests) ──────
const P = 'acme';
const HB = `/api/hosted-board/${P}`;
const BOARD = 'product-board';
const TICKETS = [
  { id: 'id-1', key: 'ACME-1', number: 1, title: 'Beta report shows the wrong totals for the March close', status: 'todo', waitingOn: 'team', triageVerdict: null, source: 'hosted', externalUrl: null, assignee: null, createdAt: '2026-12-10T10:00:00Z', updatedAt: '2026-12-10T10:00:00Z' },
  { id: 'id-2', key: 'ACME-2', number: 2, title: 'Export the ledger as CSV', status: 'review', waitingOn: 'client', triageVerdict: 'ready', source: 'hosted', externalUrl: null, assignee: { kind: 'person', id: 'ann' }, createdAt: '2026-12-11T10:00:00Z', updatedAt: '2026-12-11T10:00:00Z' },
  { id: 'id-3', key: 'ACME-3', number: 3, title: 'Mirrored issue from GitHub', status: 'in_progress', waitingOn: 'team', triageVerdict: 'needs_clarification', source: 'github', externalUrl: 'https://github.com/acme/app/issues/7', assignee: { kind: 'agent', id: 'builder' }, createdAt: '2026-12-12T10:00:00Z', updatedAt: '2026-12-12T10:00:00Z' }
];
const TICKET_1 = {
  ...TICKETS[0], description: 'The March close total is 12 off.',
  comments: [
    { id: 'c2', author: { userId: 'u2', name: 'Bea' }, body: 'Seen on the March close only.', createdAt: '2026-12-10T12:00:00Z', isInternal: false },
    { id: 'c1', author: { userId: 'u1', name: 'Ann' }, body: 'First report from the client.', createdAt: '2026-12-10T11:00:00Z', isInternal: true }
  ]
};
const SNAPSHOT = {
  ok: true,
  generated_at_epoch: Math.floor(Date.now() / 1000), // determinism: ok only the age label reads it; no check depends on the value
  projects: { snap: { board_id: 'b-snap', tickets: [{ key: 'SNAP-7', title: 'snapshot ticket', status: 'in_progress', updatedAt: '2026-12-01T10:00:00Z' }] } }
};
const pcard = (id, ticket, project, stage) => ({ id, project, ticket, ticket_key: ticket, bkey: ticket, stage, age_min: 12, tier: 2 });
const PIPELINE = {
  snapshot_age_min: 3,
  counts: { queued: 1, building: 1, merge_queue: 0, review: 1, merged_deployed: 0, dead_failed: 0 },
  columns: {
    queued: [pcard(101, 'SNAP-8', 'snap', 'queued')],
    building: [pcard(102, 'SNAP-9', 'snap', 'executing')],
    merge_queue: [],
    review: [pcard(103, 'SNAP-10', 'snap', 'pr_created')],
    merged_deployed: [],
    dead_failed: []
  }
};
const API = {
  '/api/dash/fleet': { generated_at: '2026-12-14T00:00:00Z', boxes: [], projects: [P, 'snap'], open_alerts: 0 },
  '/api/dash/projects': { projects: [
    { project: P, repo: 'acme/app', board_api_prefix: HB },
    { project: 'snap', repo: 'snap/app', board_api_prefix: '/api' }
  ] },
  '/api/coord/connections': { connections: [
    { project: P, adapter: 'board', adapterSource: 'registry' },
    { project: 'snap', adapter: 'board', adapterSource: 'registry' }
  ] },
  '/api/coord/whoami': { access: 'on', email: 'operator@example.com' },
  '/api/coord/jobs': { jobs: [] },
  '/api/dash/tickets-snapshot': SNAPSHOT,
  '/api/dash/kanban/pipeline': PIPELINE,
  '/api/dash/kanban/waiting': { rows: [] },
  [`${HB}/boards`]: { boards: [{ id: BOARD, name: 'product-board' }] },
  [`${HB}/boards/${BOARD}/tickets`]: { tickets: TICKETS, nextCursor: null },
  [`${HB}/tickets/ACME-1`]: TICKET_1
};

const unknownApi = new Set();
const send = (res, status, body) => { res.writeHead(status, { 'content-type': 'application/json' }); res.end(JSON.stringify(body)); };
const server = http.createServer((req, res) => {
  const url = new URL(req.url, 'http://localhost');
  const p = url.pathname;
  if (p.startsWith('/api/')) {
    req.on('data', () => {});
    req.on('end', () => {
      if (Object.prototype.hasOwnProperty.call(API, p)) return send(res, 200, API[p]);
      if (p.startsWith('/api/hosted-board/')) { unknownApi.add(p); return send(res, 404, { error: 'not in this fixture' }); }
      return send(res, 200, {});
    });
    return;
  }
  let file = path.join(dist, p === '/' ? 'index.html' : p.slice(1));
  if (!fs.existsSync(file) || fs.statSync(file).isDirectory()) file = path.join(dist, 'index.html');
  res.writeHead(200, { 'content-type': MIME[path.extname(file)] || 'application/octet-stream' });
  res.end(fs.readFileSync(file));
});

const fail = [];
const check = (ok, what) => {
  console.log(`${ok ? 'pass' : 'FAIL'} ${what}`);
  if (!ok) fail.push(what);
};
const visible = (loc) => loc.isVisible().catch(() => false);

// In the page: the computed values for the PR body table.
function measure() {
  const q = (s) => document.querySelector(s);
  const cs = (el, p) => (el ? getComputedStyle(el)[p] : null);
  const row = q('.tbl tbody tr');
  const td = q('.tbl tbody td');
  const th = q('.tbl thead th');
  const modal = q('.modal[role="dialog"]');
  const key = q('.card .card__key a, .card .card__key');
  const body = q('.card .card__body');
  return {
    scrollWidth: document.documentElement.scrollWidth,
    innerWidth,
    rowHeight: row ? `${Math.round(row.getBoundingClientRect().height)}px` : null,
    cellFont: td ? `${cs(td, 'fontSize')} ${cs(td, 'fontFamily').split(',')[0]}` : null,
    headerFont: th ? `${cs(th, 'fontSize')}/${cs(th, 'fontWeight')} ${cs(th, 'textTransform')} ls ${cs(th, 'letterSpacing')}` : null,
    modalWidth: modal ? `${Math.round(modal.getBoundingClientRect().width)}px (max ${cs(modal, 'maxWidth')})` : null,
    cardKey: key ? `${cs(key, 'fontSize')}/${cs(key, 'fontWeight')}` : null,
    cardBody: body ? `${cs(body, 'fontSize')} lh ${cs(body, 'lineHeight')}` : null,
    framePad: q('.hb-board') ? cs(q('.hb-board'), 'paddingLeft') : null,
    bg: cs(document.body, 'backgroundColor'),
    text: cs(document.body, 'color')
  };
}

// In the reference page (Kanban.dc.html): the first card's key and text.
function measureRef() {
  const a = [...document.querySelectorAll('a')].find((el) => /^[A-Z]+-\d+$/.test(el.textContent.trim()));
  const text = a && a.closest('div[style*="flex-direction: column"]')?.querySelector('span[style*="line-height"]');
  const cs = (el, p) => (el ? getComputedStyle(el)[p] : null);
  return {
    cardKey: a ? `${cs(a, 'fontSize')}/${cs(a, 'fontWeight')}` : null,
    cardBody: text ? `${cs(text, 'fontSize')} lh ${cs(text, 'lineHeight')}` : null,
    bg: cs(document.body, 'backgroundColor'),
    text: cs(document.body, 'color')
  };
}

const THEMES = [['mill', 'dark'], ['paper', 'light']];
const VIEWPORTS = [[1440, 900], [390, 844]];
const SCREENS = ['board', 'create', 'ticket', 'kanban'];
const rows = [];
const shots = [];

async function newPage(browser, themeId, scheme, width, height, extra = {}) {
  const page = await browser.newPage({ viewport: { width, height }, deviceScaleFactor: 1, colorScheme: scheme });
  await page.addInitScript(([id, ls]) => {
    window.localStorage.setItem('ui.theme', id);
    for (const [k, v] of Object.entries(ls)) window.localStorage.setItem(k, v);
  }, [themeId, extra]);
  const errors = [];
  page.on('pageerror', (e) => errors.push(String(e)));
  return { page, errors };
}

// Open one screen and wait for the element a user looks at. Returns that locator.
async function open(page, origin, screen) {
  if (screen === 'kanban') {
    await page.goto(`${origin}/kanban`, { waitUntil: 'domcontentloaded' });
    const tab = page.locator('.tabs .tab', { hasText: 'BOARDS' });
    await tab.waitFor({ state: 'visible', timeout: 15000 });
    await tab.click();
    const pane = page.locator('.card .card__key a[href="/t/ACME-1?project=acme"]');
    await pane.first().waitFor({ state: 'visible', timeout: 10000 }).catch(() => {});
    return pane.first();
  }
  if (screen === 'ticket') {
    await page.goto(`${origin}/t/ACME-1?project=${P}`, { waitUntil: 'domcontentloaded' });
    const el = page.locator('[data-testid="hb-move-block"]');
    await el.waitFor({ state: 'visible', timeout: 15000 }).catch(() => {});
    return el;
  }
  await page.goto(`${origin}/board/${P}`, { waitUntil: 'domcontentloaded' });
  const link = page.locator('.tbl tbody a[href="/t/ACME-1?project=acme"]');
  await link.waitFor({ state: 'visible', timeout: 15000 }).catch(() => {});
  if (screen === 'board') return link;
  await page.locator('.hb-toolbar button', { hasText: 'NEW TICKET' }).click();
  const dlg = page.locator('.modal[role="dialog"]');
  await dlg.waitFor({ state: 'visible', timeout: 5000 }).catch(() => {});
  return dlg;
}

async function run(browser) {
  await new Promise((r) => server.listen(0, r));
  const origin = `http://127.0.0.1:${server.address().port}`;

  // The prototype reference, rendered (inline styles; it loads no app CSS).
  const refPage = await browser.newPage({ viewport: { width: 1440, height: 900 } });
  await refPage.route(/^https?:/, (r) => r.abort());
  await refPage.goto(pathToFileURL(refFile).href, { waitUntil: 'domcontentloaded' });
  const ref = await refPage.evaluate(measureRef);
  await refPage.close();
  check(Boolean(ref.cardKey), `reference: Kanban.dc.html card key measured (${ref.cardKey})`);

  for (const [themeId, scheme] of THEMES) {
    for (const [width, height] of VIEWPORTS) {
      const tag = `${themeId} ${width}px`;

      // The in-app table reference: the shared .tbl on the Kanban LIST view.
      const lr = await newPage(browser, themeId, scheme, width, height, { 'mc.kanban.view.v1': 'list' });
      await lr.page.goto(`${origin}/kanban`, { waitUntil: 'domcontentloaded' });
      await lr.page.locator('.tbl tbody tr').first().waitFor({ state: 'visible', timeout: 15000 }).catch(() => {});
      const listRef = await lr.page.evaluate(measure);
      check(Boolean(listRef.rowHeight), `${tag} reference: the Kanban LIST .tbl row measured (${listRef.rowHeight})`);
      await lr.page.close();
      rows.push({ screen: 'ref: kanban LIST .tbl', theme: themeId, width, ...listRef });

      for (const screen of SCREENS) {
        const { page, errors } = await newPage(browser, themeId, scheme, width, height);
        const what = `${tag} ${screen}`;
        const main = await open(page, origin, screen);
        check(await visible(main), `${what} V1: the main element is visible`);
        if (screen === 'board') {
          check(await page.locator('.tbl tbody tr').count() === 3, `${what} V1: 3 ticket rows`);
          check(await visible(page.locator('.tbl tbody td', { hasText: 'github' }).first()), `${what} V1: the mirrored row shows source github`);
        }
        if (screen === 'create') {
          check(await visible(page.locator('.modal input[name="hb-new-title"]')), `${what} V1: the title field is visible`);
        }
        if (screen === 'ticket') {
          check(await visible(page.locator('[data-testid="hb-thread"]')), `${what} V1: the comment thread is visible`);
          check(await visible(page.locator('textarea[name="hb-comment"]')), `${what} V1: the comment box is visible`);
        }
        if (screen === 'kanban') {
          const open = page.locator('a.btn[href="/board/acme"]', { hasText: 'OPEN BOARD' });
          check(await visible(open), `${what} V1: OPEN BOARD is visible on the hosted pane`);
          check(await visible(page.locator('.card', { hasText: 'SNAP-7' }).first()), `${what} V1: the snapshot pane still shows SNAP-7`);
        }
        // Let the layout settle after the last read before the measure.
        await page.waitForTimeout(150);
        const m = await page.evaluate(measure);
        if (width === 390) {
          check(m.scrollWidth <= 390, `${what} V2: document.documentElement.scrollWidth <= 390 (${m.scrollWidth})`);
        } else {
          check(m.scrollWidth <= m.innerWidth, `${what} V2: no horizontal body scroll (${m.scrollWidth} <= ${m.innerWidth})`);
        }
        if (screen === 'board' || screen === 'create') {
          // The board screen sits in the shared .page frame, as every screen
          // does: its table is not flush against the side menu.
          check(parseFloat(m.framePad) > 0, `${what} V2: the board frame has the page padding (${m.framePad})`);
        }
        if (screen === 'create' && m.modalWidth) {
          check(parseInt(m.modalWidth, 10) <= Math.min(width, 460), `${what} V2: the modal fits (${m.modalWidth})`);
        }
        const file = path.join(shotDir, `board-${screen}-${themeId}-${width}.png`);
        await page.screenshot({ path: file, fullPage: true });
        shots.push(file);
        rows.push({ screen, theme: themeId, width, ...m });
        check(errors.length === 0, `${what} V3: no page errors${errors.length ? ` (${errors.join(' | ')})` : ''}`);
        await page.close();
      }
    }
  }
  return ref;
}

const cellOf = (v) => (v === null || v === undefined ? '—' : String(v));
function table(ref) {
  const head = '| screen | theme | width | row height | cell font | header font | modal width | card key | card text | scrollWidth |';
  const lines = [head, '|---|---|---|---|---|---|---|---|---|---|'];
  lines.push(`| ref: Kanban.dc.html | prototype | 1440 | — | — | — | — | ${cellOf(ref.cardKey)} | ${cellOf(ref.cardBody)} | — |`);
  for (const r of rows) {
    lines.push(`| ${r.screen} | ${r.theme} | ${r.width} | ${cellOf(r.rowHeight)} | ${cellOf(r.cellFont)} | ${cellOf(r.headerFont)} | ${cellOf(r.modalWidth)} | ${cellOf(r.cardKey)} | ${cellOf(r.cardBody)} | ${r.scrollWidth} |`);
  }
  return lines.join('\n');
}

let browser = null;
let ref = null;
try {
  fs.mkdirSync(shotDir, { recursive: true });
  browser = await chromium.launch(process.env.CHROMIUM_PATH ? { executablePath: process.env.CHROMIUM_PATH } : {});
  ref = await run(browser);
  check(unknownApi.size === 0, `every hosted-board read had a fixture${unknownApi.size ? ` (missing: ${[...unknownApi].join(', ')})` : ''}`);
  const onDisk = shots.filter((f) => fs.existsSync(f) && fs.statSync(f).size > 0);
  const want = THEMES.length * VIEWPORTS.length * SCREENS.length;
  check(onDisk.length === want, `${onDisk.length} of ${want} screenshots on disk in ${shotDir}`);
  fs.writeFileSync(path.join(shotDir, 'computed.json'), `${JSON.stringify({ reference: ref, rows }, null, 2)}\n`);
} catch (e) {
  check(false, `the drive threw: ${e && e.message ? e.message : e}`);
} finally {
  if (browser) await browser.close().catch(() => {});
  if (server.listening) server.close();
}
if (ref) console.log(`\n${table(ref)}\n`);
console.log(fail.length ? `${fail.length} check(s) failed` : 'ok: all checks passed');
process.exit(fail.length ? 1 : 0);
