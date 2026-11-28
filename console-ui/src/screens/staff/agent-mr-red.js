// BH-9543 (T5 of BH-9532): the ACTIONS and CHARGES sections of /staff/mr-red.
// Mr Red takes one action per red check (bin/staff/mr-red.sh) and the judge
// charges it the red minutes. ACTIONS reads GET /api/mr-red/table, a server
// order (sort = time|repo|lever|state|charge, dir) with a keyset cursor, 25
// rows a page: a header click re-reads page 1 in the new order, MORE follows
// next_cursor and appends. CHARGES reads GET /api/mr-red/charges?days=30 (at
// most one row a day, all loaded, so its sort is a client sort). The two reads
// are independent and run in parallel. Both go through the coord GET
// passthrough (/api/coord/<rest> -> /api/<rest>) with a local get(), the
// lib/staff-scores.js pattern, so api.js stays untouched.
// AgentMrRedView is a pure function of props, so the tests render it
// server-side.
import { useRef, useState } from 'preact/hooks';
import { html } from '../../router.js';
import { AuthError } from '../../api.js';
import { useApi } from '../../lib/hooks.js';
import { SortableTable } from '../../ui/SortableTable.js';
import { Section, Skeleton, Empty, ErrorBox, Legend } from '../../ui/primitives.js';
import { safeHttpsUrl, fmtNum } from '../../lib/format.js';

export const MR_RED_AGENT = 'mr-red';
// The page size of one /table read (the route caps limit at 100).
export const MR_RED_PAGE = 25;
// The CHARGES window in days.
export const MR_RED_CHARGE_DAYS = 30;

async function get(path) {
  let res;
  try {
    res = await fetch(path, { credentials: 'same-origin' });
  } catch (e) {
    throw new Error('network unreachable');
  }
  let body = null;
  const text = await res.text();
  if (text) {
    try { body = JSON.parse(text); } catch { body = null; }
  }
  if (res.status === 403 || (res.status === 404 && body && body.error === 'unauthorized')) {
    throw new AuthError();
  }
  if (!res.ok) {
    const err = new Error(body && body.error ? body.error : `http_${res.status}`);
    err.status = res.status;
    throw err;
  }
  if (body === null) throw new Error('bad response');
  return body;
}

export function tableUrl({ sort, dir, cursor }) {
  const q = new URLSearchParams({ sort, dir, limit: String(MR_RED_PAGE) });
  if (cursor) q.set('cursor', cursor);
  return `/api/coord/mr-red/table?${q}`;
}
const fetchTable = (args) => get(tableUrl(args));
const fetchCharges = () => get(`/api/coord/mr-red/charges?days=${MR_RED_CHARGE_DAYS}`);

// null on a body with no actions list (a failed read, never an empty list).
export function actionRows(data) {
  if (!data || typeof data !== 'object' || !Array.isArray(data.actions)) return null;
  return data.actions.filter((r) => r && typeof r === 'object' && r.id !== undefined && r.id !== null);
}
export function chargeRows(data) {
  if (!data || typeof data !== 'object' || !Array.isArray(data.days)) return null;
  return data.days.filter((r) => r && typeof r === 'object' && typeof r.day === 'string');
}

const evidenceOf = (r) => {
  const e = r && r.evidence;
  if (e && typeof e === 'object') return e;
  if (typeof e === 'string') {
    try { const v = JSON.parse(e); return v && typeof v === 'object' ? v : {}; } catch { return {}; }
  }
  return {};
};

// { href, label } for a row's target. A `pr` target links to its pull on
// GitHub (digits only, a plain owner/name repo); anything else links to the
// evidence's run_url (or pr_url) when it is an https URL. No href: text only.
export function targetLink(r) {
  const raw = r && r.target !== null && r.target !== undefined ? String(r.target).trim() : '';
  if (r && r.target_kind === 'pr') {
    const n = raw.replace(/^#/, '');
    const repo = typeof r.repo === 'string' ? r.repo : '';
    if (/^\d+$/.test(n) && /^[\w.-]+\/[\w.-]+$/.test(repo)) {
      return { href: `https://github.com/${repo}/pull/${n}`, label: `#${n}` };
    }
    return { href: null, label: raw };
  }
  const e = evidenceOf(r);
  return { href: safeHttpsUrl(e.run_url) || safeHttpsUrl(e.pr_url), label: raw || 'run' };
}

const na = (v) => (v === null || v === undefined || v === '' ? html`<span class="na">—</span>` : v);
const stamp = (iso) => (typeof iso === 'string' && iso ? iso.replace('T', ' ').replace(/:\d\d(\.\d+)?Z$/, 'Z') : null);
const greenAt = (r) => r.cleared_at || r.verified_green_at || null;
const small = 'display:block;font-size:var(--fs-xs)';

function TargetCell({ row }) {
  const t = targetLink(row);
  if (!t.label && !t.href) return null;
  return t.href
    ? html`<a href=${t.href} target="_blank" rel="noopener noreferrer" style=${small}>${t.label}</a>`
    : html`<span class="na" style=${small}>${t.label}</span>`;
}

export function actionColumns({ open, onOpen }) {
  return [
    {
      key: 'time', label: 'TIME', sort: (r) => r.created_at,
      cell: (r) => html`<button type="button" class="btn btn--sm" aria-expanded=${open === r.id ? 'true' : 'false'}
        title="show the evidence" onClick=${() => onOpen(open === r.id ? null : r.id)}>${stamp(r.created_at) || '—'}</button>`
    },
    { key: 'repo', label: 'REPO', sort: (r) => r.repo, cell: (r) => na(r.repo) },
    {
      key: 'red', label: 'RED', sort: null,
      cell: (r) => html`<span>${na(r.red_check)}</span><${TargetCell} row=${r}/>`
    },
    { key: 'lever', label: 'LEVER', sort: (r) => r.lever, cell: (r) => na(r.lever) },
    { key: 'approach', label: 'APPROACH', sort: null, flex: true, cell: (r) => na(r.approach) },
    { key: 'dry', label: 'DRY', sort: null, cell: (r) => (r.dry_run === null || r.dry_run === undefined ? na(null) : (Number(r.dry_run) ? 'yes' : 'no')) },
    { key: 'state', label: 'STATE', sort: (r) => r.state, cell: (r) => na(r.state) },
    { key: 'green', label: 'GREEN', sort: null, cell: (r) => na(stamp(greenAt(r))) },
    {
      key: 'charge', label: 'CHARGE', unit: 'min', align: 'right', sort: (r) => r.charged_minutes,
      cell: (r) => (typeof r.charged_minutes === 'number' ? r.charged_minutes : na(null))
    }
  ];
}

const CHARGE_COLUMNS = [
  { key: 'day', label: 'DAY', cell: (r) => r.day },
  { key: 'minutes', label: 'CHARGED', unit: 'min', align: 'right', cell: (r) => na(r.minutes) },
  { key: 'rows', label: 'ROWS', align: 'right', cell: (r) => na(r.rows) },
  { key: 'returned', label: 'RETURNS', align: 'right', cell: (r) => na(r.returned) },
  { key: 'lessons', label: 'LESSONS', align: 'right', cell: (r) => na(r.lessons) }
];

const LEGEND = [
  { term: 'RED', text: 'the check that was red, with a link to its PR or run' },
  { term: 'GREEN', text: 'when the judge cleared the action (green for green_hours), else when it was first seen green' },
  { term: 'CHARGE', text: 'red minutes charged to the action; a red that returns on a cleared fingerprint is charged return_charge_factor times' },
  { term: 'TIME', text: 'click to open the evidence: statements, row counts, the verification query and test changes' }
];

const asText = (v) => (typeof v === 'string' ? v : JSON.stringify(v));
const Facts = ({ pairs }) => html`<dl class="lanekv">
  ${pairs.map(([k, v]) => html`<dt key=${`t-${k}`}>${k}</dt><dd key=${`d-${k}`}>${na(v === null || v === undefined ? null : asText(v))}</dd>`)}
</dl>`;

export function EvidenceDrawer({ row }) {
  const e = evidenceOf(row);
  const statements = Array.isArray(e.statements) ? e.statements : e.statements ? [e.statements] : [];
  const counts = e.row_counts;
  const changes = Array.isArray(e.test_changes) ? e.test_changes.filter((c) => c && typeof c === 'object') : [];
  const runUrl = safeHttpsUrl(e.run_url);
  const prUrl = safeHttpsUrl(e.pr_url);
  const ret = e.returned && typeof e.returned === 'object' ? e.returned : null;
  const lesson = e.lesson && typeof e.lesson === 'object' ? e.lesson : null;
  const nothing = !statements.length && counts === undefined && !e.verification_query && !changes.length
    && !e.why && !ret && !lesson && !runUrl && !prUrl;
  return html`<div data-testid="mr-red-evidence" style="display:flex;flex-direction:column;gap:8px;min-width:0">
    ${nothing ? html`<span class="na">no evidence recorded for this action</span>` : null}
    ${e.why ? html`<div><b>WHY</b> ${asText(e.why)}</div>` : null}
    ${statements.length ? html`<div><b>STATEMENTS</b>
      <ul>${statements.map((s, i) => html`<li key=${i}><code>${asText(s)}</code></li>`)}</ul></div>` : null}
    ${counts !== undefined && counts !== null ? html`<div><b>ROW COUNTS</b>
      ${typeof counts === 'object' && !Array.isArray(counts)
        ? html`<dl class="lanekv">${Object.entries(counts).map(([k, v]) => html`
            <dt key=${`t-${k}`}>${k}</dt><dd key=${`d-${k}`}>${typeof v === 'number' ? fmtNum(v) : asText(v)}</dd>`)}</dl>`
        : html`<pre style="overflow-x:auto;white-space:pre-wrap">${asText(counts)}</pre>`}</div>` : null}
    ${e.verification_query ? html`<div><b>VERIFICATION QUERY</b>
      <pre style="overflow-x:auto;white-space:pre-wrap">${asText(e.verification_query)}</pre></div>` : null}
    ${changes.length ? html`<div><b>TEST CHANGES</b>
      ${changes.map((c, i) => html`<div key=${i} style="min-width:0">
        <div><code>${asText(c.file || '')}</code>${c.loosened ? html` <span class="tag tag--warn">loosened</span>` : html` <span class="na">not loosened</span>`}</div>
        <div><b>BEFORE</b><pre style="overflow-x:auto;white-space:pre-wrap">${c.before === undefined ? '' : asText(c.before)}</pre></div>
        <div><b>AFTER</b><pre style="overflow-x:auto;white-space:pre-wrap">${c.after === undefined ? '' : asText(c.after)}</pre></div>
      </div>`)}</div>` : null}
    ${ret ? html`<div><b>RETURNED</b>
      <${Facts} pairs=${[['AT', ret.at], ['TARGET', ret.target], ['FACTOR', ret.factor], ['MINUTES', ret.minutes]]}/></div>` : null}
    ${lesson ? html`<div><b>LESSON</b>
      <${Facts} pairs=${[['TEST', lesson.test], ['RED TARGET', lesson.red_target], ['RED FP', lesson.red_fp], ['CHARGED', lesson.charged], ['STATE', lesson.state]]}/></div>` : null}
    ${runUrl || prUrl ? html`<div>
      ${runUrl ? html`<a href=${runUrl} target="_blank" rel="noopener noreferrer">run</a> ` : null}
      ${prUrl ? html`<a href=${prUrl} target="_blank" rel="noopener noreferrer">pull request</a>` : null}</div>` : null}
  </div>`;
}

// actions: the page-1 useApi state; rows: page 1 plus the pages MORE appended
// (default: page 1 alone); more: { loading, error } of the last MORE read.
export function AgentMrRedView({ actions, rows, charges, sort = 'time', dir = 'desc', onSort, onMore, more = null, hasMore = false, open = null, onOpen = () => {} }) {
  const list = rows === undefined ? actionRows(actions && actions.data) : rows;
  let body;
  if (list === null && actions && actions.loading) body = html`<${Skeleton} rows=${3} height=${20}/>`;
  else if (list === null) {
    const msg = actions && actions.error ? String(actions.error.message || actions.error) : 'the read returned no list';
    body = html`<div class="banner">
      <span>could not load Mr Red's actions — <b>${msg}</b></span>
      ${actions && actions.reload ? html`<button class="btn btn--sm" style="margin-left:auto" onClick=${actions.reload}>RETRY</button>` : null}
    </div>`;
  } else {
    const expand = (r) => (r.id === open ? { id: `mr-red-evidence-${r.id}`, body: html`<${EvidenceDrawer} row=${r}/>` } : null);
    body = html`
      <${SortableTable} wide columns=${actionColumns({ open, onOpen })} rows=${list} rowKey=${(r) => r.id}
        defaultSort=${sort} defaultDir=${dir} onSort=${onSort} expand=${expand} key=${`${sort}|${dir}`}
        empty=${html`<${Empty} title="no Mr Red actions yet" note="Mr Red writes one row for each red check it acts on"/>`}/>
      ${more && more.error ? html`<${ErrorBox} error=${more.error} onRetry=${onMore}/>` : null}
      ${hasMore ? html`<div class="footnote">
        <span>${fmtNum(list.length)} loaded · TIME, REPO, LEVER, STATE and CHARGE sort every action on the server</span>
        <span class="footnote__spacer"></span>
        <button type="button" class="btn btn--sm" disabled=${!!(more && more.loading)} onClick=${onMore}>${more && more.loading ? 'LOADING…' : 'MORE'}</button>
      </div>` : null}
      <${Legend} items=${LEGEND}/>`;
  }

  const days = chargeRows(charges && charges.data);
  let chargeBody;
  if (days === null && charges && charges.loading) chargeBody = html`<${Skeleton} rows=${3} height=${20}/>`;
  else if (days === null) {
    chargeBody = html`<${ErrorBox} error=${(charges && charges.error) || new Error('the charges read returned no list')} onRetry=${charges && charges.reload}/>`;
  } else {
    chargeBody = html`<${SortableTable} columns=${CHARGE_COLUMNS} rows=${days} rowKey=${(r) => r.day} defaultSort="day" defaultDir="desc"
      empty=${html`<${Empty} title=${`no charges in the last ${MR_RED_CHARGE_DAYS} days`}/>`}/>`;
  }

  return html`<div data-testid="agent-mr-red">
    <div data-testid="mr-red-actions">
      <${Section} title="ACTIONS" note="one row per red check Mr Red acted on; click a TIME to open its evidence">${body}<//>
    </div>
    <div data-testid="mr-red-charges">
      <${Section} title="CHARGES" note=${`red minutes charged per day, last ${MR_RED_CHARGE_DAYS} days`}>${chargeBody}<//>
    </div>
  </div>`;
}

export function AgentMrRed() {
  const [order, setOrder] = useState({ sort: 'time', dir: 'desc' });
  const [open, setOpen] = useState(null);
  // The two reads are independent: neither waits on the other.
  const actions = useApi(() => fetchTable(order), [order.sort, order.dir]);
  const charges = useApi(fetchCharges, []);
  // Pages MORE appended, bound to the page-1 answer they follow: a new page 1
  // (a sort change, a RETRY) drops them.
  const [extra, setExtra] = useState({ base: null, rows: [], cursor: null, loading: false, error: null });
  const latest = useRef(null);

  const d = actions.data;
  // An answer for another order (a late read after a header click) is not shown.
  const fresh = d && (!d.sort || (d.sort === order.sort && d.dir === order.dir)) ? d : null;
  latest.current = fresh;
  const first = actionRows(fresh);
  const own = extra.base === fresh && fresh !== null;
  const rows = first === null ? null : own ? first.concat(extra.rows) : first;
  const cursor = fresh ? (own ? extra.cursor : fresh.next_cursor) : null;

  const onSort = (sort, dir) => { setOpen(null); setOrder({ sort, dir }); };
  const onMore = async () => {
    if (!cursor || (own && extra.loading)) return;
    const base = fresh;
    const prev = own ? extra : { base, rows: [], cursor: fresh.next_cursor, loading: false, error: null };
    setExtra({ ...prev, base, loading: true, error: null });
    try {
      const page = await fetchTable({ ...order, cursor });
      if (latest.current !== base) return;
      const add = actionRows(page);
      if (add === null) throw new Error('the read returned no list');
      setExtra({ base, rows: prev.rows.concat(add), cursor: page.next_cursor || null, loading: false, error: null });
    } catch (e) {
      if (latest.current !== base) return;
      if (e instanceof AuthError) window.dispatchEvent(new CustomEvent('dash:unauthorized'));
      setExtra({ ...prev, base, loading: false, error: e });
    }
  };

  const view = { ...actions, data: fresh, loading: actions.loading || (!!d && !fresh) };
  return html`<${AgentMrRedView} actions=${view} rows=${rows} charges=${charges} sort=${order.sort} dir=${order.dir}
    onSort=${onSort} onMore=${onMore} more=${own ? extra : null} hasMore=${!!cursor} open=${open} onOpen=${setOpen}/>`;
}
