// COSTS · IN PERIOD (BH-9305, BH-9120.1): the cost ledger of the URL period,
// on the COSTS screen under its headline. A PeriodPicker (with the oldest row
// both stores hold, a bucket select and the compare toggle), the totals with
// their change from the previous period, a PeriodChart of USD per bucket, and
// every ledger row of the period on a SortableTable whose cost, token, time,
// project, stage and model headers ask the worker to sort ALL rows of the
// period (GET /api/costs/period). "Load more" walks the cursor. A past range
// does not poll. The snapshot panels below keep their own reads.

import { html, Link, useSearchParam, currentSearch, navigate } from '../router.js';
import { SortableTable } from '../ui/SortableTable.js';
import { Section, Stat, Skeleton, Empty, ErrorBox } from '../ui/primitives.js';
import { TicketKey } from '../ui/TicketKey.js';
import { PeriodPicker } from '../ui/PeriodPicker.js';
import { PeriodChart } from '../ui/PeriodChart.js';
import { fmtNum } from '../lib/format.js';
import { fmtUsdExact } from '../lib/spend.js';
import { periodQuery } from '../lib/period.js';
import { api } from '../api.js';
import { logHref, logPollMs, seriesBucket, useLogPeriod, useCursorPages } from '../lib/log-period.js';
import { loadCostsPeriod, deltaOf, costsCsvHref, COSTS_PERIOD_COLUMNS } from '../lib/costs-period.js';

// The COSTS screen's own poll (Costs.js reads api.costs() every 60 s). An
// open range polls at the same pace; a past range never polls (logPollMs).
const COSTS_POLL_MS = 60000;

const errText = (e) => String(e && e.message ? e.message : e);
const signed = (v, fmt) => `${v < 0 ? '-' : '+'}${fmt(Math.abs(v))}`;

// The change from the previous period: "+$1.00 (+50%)", or "+3 (new)" when
// the previous period had none. Nothing when compare is off.
function deltaLine(cur, prev, fmt) {
  const d = deltaOf(cur, prev);
  if (d.abs === null) return null;
  const pct = d.pct === null ? 'new' : `${signed(d.pct, (n) => fmtNum(n, { decimals: 0 }))}%`;
  return html`<span class="stat__delta" style="display:block;font-size:var(--fs-sm);color:var(--faint)">
    ${signed(d.abs, fmt)} (${pct}) vs previous</span>`;
}

const TOTALS = [
  { key: 'calls', label: 'CALLS', fmt: (n) => fmtNum(n) },
  { key: 'usd', label: 'USD', fmt: fmtUsdExact },
  { key: 'input_toks', label: 'INPUT TOKS', fmt: (n) => fmtNum(n) },
  { key: 'output_toks', label: 'OUTPUT TOKS', fmt: (n) => fmtNum(n) }
];

// The table columns. A column the worker can sort (COSTS_PERIOD_COLUMNS
// `sort`) sends its key as `sort`; the others sort the loaded rows only.
const SERVER_SORT = new Set(COSTS_PERIOD_COLUMNS.filter((c) => c.sort).map((c) => c.key));
const SHOWN = ['ts', 'project', 'ticket', 'stage', 'model', 'input_toks', 'output_toks', 'cost_usd'];
const TABLE_COLUMNS = SHOWN.map((k) => COSTS_PERIOD_COLUMNS.find((c) => c.key === k)).map((c) => ({
  key: c.key,
  label: c.label,
  unit: c.unit,
  raw: c.key,
  cell: c.key === 'ticket' ? (r) => html`<${TicketKey} k=${r.ticket}/>`
    : c.key === 'cost_usd' ? (r) => fmtUsdExact(r.cost_usd)
      : c.num ? (r) => (r[c.key] === null || r[c.key] === undefined ? '—' : Number(r[c.key]))
        : (r) => r[c.key] || '—'
}));

export function CostsPeriodSection() {
  const project = useSearchParam('project');
  const sort = useSearchParam('sort');
  const dir = useSearchParam('dir');
  useSearchParam('compare');
  const { period, knobs } = useLogPeriod();
  const filters = { project: project || null, sort: SERVER_SORT.has(sort) ? sort : null, dir: null };
  if (filters.sort) filters.dir = dir === 'asc' ? 'asc' : 'desc';
  const pages = useCursorPages((cursor) => (period
    ? loadCostsPeriod(api, period, { ...filters, cursor: cursor || undefined })
    : new Promise(() => {})),
  [period && period.from, period && period.to, period && period.bucket, period && period.compare, ...Object.values(filters)],
  'rows', logPollMs(period, Date.now(), COSTS_POLL_MS));
  const d = pages.first.data;

  const onSort = (key, next) => {
    if (SERVER_SORT.has(key)) navigate(logHref('/costs', currentSearch(), { sort: key, dir: next }));
  };

  let body;
  if (pages.first.error && !d) body = html`<${ErrorBox} error=${pages.first.error} onRetry=${pages.first.reload}/>`;
  else if (!d) body = html`<${Skeleton} rows=${6} height=${20}/>`;
  else {
    const totals = d.totals || {};
    const prev = period && period.compare ? d.previous : null;
    const notes = html`
      ${pages.first.error ? html`<div class="footnote" style="color:var(--amber)">refresh failed: ${errText(pages.first.error)}</div>` : null}
      ${d.archive === 'unreadable' ? html`<div class="footnote" style="color:var(--amber)">the archived rows could not be read: rows older than the hot store are missing</div>` : null}`;
    if (!Number(totals.calls)) {
      body = html`${notes}<${Empty} title="no data for this period" note="no model call was recorded in this range."/>`;
    } else {
      body = html`
        ${notes}
        <div class="stats">
          ${TOTALS.map((t) => html`<${Stat} key=${t.key} label=${t.label}
            value=${html`${t.fmt(totals[t.key])}${prev ? deltaLine(totals[t.key], prev[t.key], t.fmt) : null}`}/>`)}
        </div>
        <${PeriodChart} series=${d.series || []} bucket=${d.bucket || seriesBucket(period, Date.now())} format=${fmtUsdExact}/>
        <${SortableTable} columns=${TABLE_COLUMNS} rows=${pages.rows} rowKey=${(r) => r.id} wide=${true}
          onSort=${onSort} defaultSort=${filters.sort || 'ts'} defaultDir=${filters.sort ? filters.dir : 'desc'}
          key=${`${filters.sort || 'ts'}|${filters.dir || 'desc'}`}
          empty=${html`<${Empty} title="no rows on this page"/>`}/>
        <div class="footnote">
          <span>${fmtNum(pages.rows.length)} of ${fmtNum(Number(totals.calls))} loaded · the ticket header sorts the loaded rows; the other headers sort every row in the period</span>
          <span class="footnote__spacer"></span>
          ${pages.moreError ? html`<span style="color:var(--amber)">last page failed — ${errText(pages.moreError)}</span>` : null}
          ${pages.cursor ? html`<button type="button" class="btn btn--sm" disabled=${pages.moreLoading}
            onClick=${pages.loadMore}>${pages.moreLoading ? 'LOADING…' : 'LOAD MORE'}</button>` : null}
        </div>`;
    }
  }

  const links = period ? html`
    <div style="display:flex;flex-wrap:wrap;gap:8px;margin:10px 0">
      <a class="btn btn--sm" href=${costsCsvHref(period, filters)} download>Download CSV</a>
      <${Link} to=${`/reports/period?${periodQuery(period, { screen: 'costs' })}`} class="btn btn--sm">Period report<//>
    </div>` : null;

  return html`
    <div data-section="costs-period">
      <${Section} title=${`COSTS · IN PERIOD${d && d.totals && Number(d.totals.calls) ? ` · ${fmtNum(Number(d.totals.calls))} calls` : ''}`}
        note="every model call recorded in the period, hot and archived rows">
        <${PeriodPicker} period=${period} oldest=${d ? d.oldest : null} knobs=${knobs} bucket=${true} compare=${true}/>
        ${links}
        ${body}
      <//>
    </div>`;
}
