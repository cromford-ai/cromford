// The period half of the CI and UTIL screens (BH-9307, BH-9120.3). The period
// itself (from, to, bucket, compare) is the contract's (lib/period.js) and the
// log screens' helpers (lib/log-period.js) give the URL period, the poll stop
// and the report panel. This file adds what CI and UTIL show on top of them:
// totals tiles with a delta to the previous period, the period chart, the CSV
// link, the Period report toggle and UTIL's per-project period table.
//
// Every value here comes from a worker answer: the route's `totals`,
// `previous`, `series` and `oldest` (worker/jobs/src/lib/ci-util-range.js).
// An empty period says "no data for this period" and never shows a 0 tile.

import { html, Link, currentSearch } from '../router.js';
import { PeriodChart } from '../ui/PeriodChart.js';
import { SortableTable } from '../ui/SortableTable.js';
import { Section, Stat, Skeleton, Empty, ErrorBox } from '../ui/primitives.js';
import { fmtNum, fmtDuration } from './format.js';
import { logHref, seriesBucket } from './log-period.js';

// The CI tiles: GET /api/ci-batches range totals.
export const CI_TILES = Object.freeze([
  { key: 'total', label: 'BATCHES' },
  { key: 'billed_min', label: 'BILLED', unit: 'min' },
  { key: 'wall_s', label: 'CI WALL TIME', format: fmtDuration },
  { key: 'failed', label: 'FAILED' }
]);

// The UTIL tiles: GET /api/utilization range totals (project-hours).
export const UTIL_TILES = Object.freeze([
  { key: 'total', label: 'PROJECT-HOURS' },
  { key: 'starved', label: 'STARVED', unit: 'h' },
  { key: 'paused', label: 'PAUSED', unit: 'h' },
  { key: 'blocked', label: 'BLOCKED', unit: 'h' },
  { key: 'busy', label: 'BUSY', unit: 'h' },
  { key: 'saturated', label: 'SATURATED', unit: 'h' }
]);

const n = (v) => (Number.isFinite(Number(v)) ? Number(v) : 0);

// deltaTiles(totals, previous, tiles) -> [{...tile, value, delta}]. delta is
// value minus the previous period's value, or null with no previous answer.
export function deltaTiles(totals, previous, tiles) {
  return tiles.map((t) => {
    const value = n((totals || {})[t.key]);
    return { ...t, value, delta: previous ? value - n(previous[t.key]) : null };
  });
}

// The delta line under a tile, or null.
export function deltaText(tile) {
  if (tile.delta === null || tile.delta === undefined) return null;
  if (tile.delta === 0) return 'same as previous period';
  const f = tile.format || fmtNum;
  return `${tile.delta > 0 ? '+' : '−'}${f(Math.abs(tile.delta))} vs previous period`;
}

// retentionNote(period, oldest, what) -> the note shown when the period starts
// before the oldest row the table still holds, else null.
export function retentionNote(period, oldest, what) {
  if (!period || !oldest) return null;
  const f = Date.parse(period.from);
  const o = Date.parse(oldest);
  if (!Number.isFinite(f) || !Number.isFinite(o) || f >= o) return null;
  return `data from ${String(oldest).slice(0, 10)}; ${what}`;
}

// The keep params of a ranged read: the series bucket of the period, plus `extra`.
export function rangedKeep(period, nowMs, extra = {}) {
  return { ...extra, series: seriesBucket(period, nowMs) };
}

// UTIL's per-project period table. PROJECT opens the project page; every
// column sorts on the number it shows.
const hours = (key, label) => ({
  key, label, unit: 'h', align: 'right', sort: (r) => r[key], cell: (r) => fmtNum(r[key])
});
export const utilPeriodColumns = [
  {
    key: 'project', label: 'PROJECT', sort: (r) => r.project,
    cell: (r) => html`<${Link} to=${`/p/${encodeURIComponent(r.project)}`} class="cell-name">${r.project}<//>`
  },
  hours('hours', 'HOURS'),
  {
    key: 'idle', label: 'IDLE', unit: 'h', align: 'right', sort: (r) => r.starved + r.paused + r.blocked,
    cell: (r) => fmtNum(r.starved + r.paused + r.blocked)
  },
  hours('starved', 'STARVED'), hours('paused', 'PAUSED'), hours('blocked', 'BLOCKED'),
  hours('busy', 'BUSY'), hours('saturated', 'SATURATED'), hours('unknown', 'UNKNOWN')
];

// The PERIOD block of a screen.
//   title   the block's name (CI, UTIL)
//   state   the useApi state of the ranged read ({data: {totals, previous, series}})
//   tiles   CI_TILES / UTIL_TILES
//   csv     the href of the CSV of the same read
//   path    the screen's path, for the Period report toggle (?report=1)
//   chart   the series' label
//   body    optional (data) => more markup under the chart
export function PeriodBlock({ title, state, tiles, csv, path, period, chart, body = null }) {
  const reportOpen = new URLSearchParams(currentSearch()).get('report') === '1';
  const right = html`<div style="display:flex;flex-wrap:wrap;gap:6px">
    ${csv ? html`<a class="btn btn--sm" href=${csv} download>Download CSV</a>` : null}
    <${Link} to=${logHref(path, currentSearch(), { report: reportOpen ? null : '1' })}
      class=${reportOpen ? 'tab tab--on' : 'tab'} aria-current=${reportOpen ? 'true' : undefined}>Period report<//>
  </div>`;
  let content;
  if (!period || (!state.data && !state.error)) content = html`<${Skeleton} rows=${3} height=${20}/>`;
  else if (state.error && !state.data) content = html`<${ErrorBox} error=${state.error} onRetry=${state.reload}/>`;
  else if (!state.data || !state.data.totals) {
    content = html`<${ErrorBox} error=${`unexpected answer for the ${title} period (no totals)`} onRetry=${state.reload}/>`;
  } else if (!n(state.data.totals.total)) {
    content = html`<${Empty} title="no data for this period" note="nothing was recorded in this range."/>`;
  } else {
    const d = state.data;
    content = html`
      <div style="display:flex;flex-wrap:wrap;gap:8px;margin-bottom:8px">
        ${deltaTiles(d.totals, d.previous, tiles).map((t) => html`
          <div key=${t.key} class="period-tile" style="flex:1 1 140px;min-width:0">
            <${Stat} label=${t.label} value=${t.format ? t.format(t.value) : t.value} unit=${t.unit}/>
            ${deltaText(t) ? html`<div class="footnote period-tile__delta" style="color:var(--faint)">${deltaText(t)}</div>` : null}
          </div>`)}
      </div>
      <div class="section__note" style="margin-bottom:4px">${chart}</div>
      <${PeriodChart} series=${d.series || []} bucket=${seriesBucket(period, Date.now())}/>
      ${body ? body(d) : null}`;
  }
  return html`
    <${Section} title=${`PERIOD · ${title}`} note=${`${period ? period.from : '…'} to ${period && period.to ? period.to : 'now'} (UTC)`}
      right=${right}>
      ${content}
    <//>`;
}

// UTIL's period table under the chart.
export function utilPeriodTable(data) {
  const rows = Array.isArray(data.rows) ? data.rows : [];
  return html`<${SortableTable} wide columns=${utilPeriodColumns} rows=${rows} rowKey=${(r) => r.project}
    defaultSort="idle" defaultDir="desc" empty=${html`<${Empty} title="no data for this period"/>`}/>`;
}
