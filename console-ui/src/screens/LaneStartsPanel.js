import { html, Link } from '../router.js';
import { useApi } from '../lib/hooks.js';
import { laneStartsReport } from '../lib/lane-starts.js';
import { SortableTable } from '../ui/SortableTable.js';
import { Section, Skeleton, ErrorBox, Empty } from '../ui/primitives.js';
import { fmtNum } from '../lib/format.js';

// The LANE STARTS TODAY section on /p/<project> (BH-10421): how each of this
// project's lanes started today (UTC), by an event (a wake) or by a timer (a
// cron tick), and how many timer starts found work an event should have
// started (MISSED, known only for a lane with a lane-wake gate). One GET of
// its own, in parallel with the page's other reads.

const TITLE = 'LANE STARTS TODAY';
const NOTE = 'event or timer starts of this project’s lanes, UTC day';
const NO_GATE = 'this lane has no lane-wake gate';

const isCount = (v) => Number.isInteger(v) && v >= 0;
const isShare = (v) => typeof v === 'number' && Number.isFinite(v) && v >= 0 && v <= 1;

// The shown percent as a number (75 for 0.75), or null: the sort reads this,
// so the column sorts on what it shows.
export const sharePct = (v) => (isShare(v) ? Math.round(v * 100) : null);
export const fmtShare = (v) => (isShare(v) ? `${sharePct(v)}%` : '—');
const fmtCount = (v) => (isCount(v) ? fmtNum(v) : '—');
const countOrNull = (v) => (isCount(v) ? v : null);

const laneHref = (lane) => `/lane-runs/lane/${encodeURIComponent(lane)}`;

export const LANE_START_COLUMNS = [
  { key: 'lane', label: 'LANE', cell: (r) => html`<${Link} to=${laneHref(r.lane)} class="cell-name mono">${r.lane}<//>` },
  { key: 'starts', label: 'STARTS', align: 'right', sort: (r) => countOrNull(r.starts), cell: (r) => fmtCount(r.starts) },
  { key: 'event', label: 'EVENT', align: 'right', sort: (r) => countOrNull(r.event), cell: (r) => fmtCount(r.event) },
  { key: 'timer', label: 'TIMER', align: 'right', sort: (r) => countOrNull(r.timer), cell: (r) => fmtCount(r.timer) },
  { key: 'event_share', label: 'EVENT SHARE', align: 'right', sort: (r) => sharePct(r.event_share), cell: (r) => fmtShare(r.event_share) },
  { key: 'missed', label: 'MISSED', align: 'right', sort: (r) => countOrNull(r.missed),
    cell: (r) => (isCount(r.missed) ? fmtNum(r.missed) : html`<span title=${NO_GATE}>—</span>`) },
];

// "total: 6 starts · 3 event · 3 timer · 50% event · 1 missed".
export function totalsLine(t) {
  const o = t && typeof t === 'object' ? t : {};
  return `total: ${fmtCount(o.starts)} starts · ${fmtCount(o.event)} event · ${fmtCount(o.timer)} timer · `
    + `${fmtShare(o.event_share)} event · ${fmtCount(o.missed)} missed`;
}

export function LaneStartsView({ loading, error, data, onRetry }) {
  if (loading) return html`<${Section} title=${TITLE} note=${NOTE}><${Skeleton} rows=${3} height=${18}/><//>`;
  if (error) return html`<${Section} title=${TITLE} note=${NOTE}><${ErrorBox} error=${error} onRetry=${onRetry}/><//>`;
  const lanes = data && Array.isArray(data.lanes) ? data.lanes : [];
  if (!lanes.length) {
    return html`<${Section} title=${TITLE} note=${NOTE}><${Empty} title="No lane starts recorded today for this project."/><//>`;
  }
  return html`
    <${Section} title=${TITLE} note=${NOTE}>
      <${SortableTable} columns=${LANE_START_COLUMNS} rows=${lanes} rowKey=${(r) => r.lane}
        defaultSort="starts" defaultDir="desc" wide/>
      <p class="section__note" style="margin:6px 0 0">${totalsLine(data.totals)}</p>
      ${data.truncated ? html`<p class="section__note" style="margin:4px 0 0">truncated: the worker returned the first lanes only.</p>` : null}
    <//>`;
}

export default function LaneStartsPanel({ project }) {
  const read = useApi(() => laneStartsReport(project), [project]);
  return html`<${LaneStartsView} loading=${!read.data && !read.error} error=${read.error}
    data=${read.data} onRetry=${read.reload}/>`;
}
