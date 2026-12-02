import { html } from '../router.js';
import { api } from '../api.js';
import { useApi } from '../lib/hooks.js';
import { SortableTable } from '../ui/SortableTable.js';
import { Skeleton, Empty, ErrorBox } from '../ui/primitives.js';
import { sectionShort, statusLine, tableReportView, dash } from '../lib/table-report-panel.js';
import { fmtNum } from '../lib/format.js';

// The TABLE REPORT section on /p/<project> (BH-11259, slice C2 of BH-9925): the weekly
// findings of the project's own read-only database query (empty tables older than 30
// days, tables over 40 columns, crons that wrote 0 rows for 7 days, retention jobs
// still in dry run), with one status line per section. Read-only; a name has no detail
// page, so it never links.
export default function TableReportPanel({ project }) {
  const read = useApi(() => api.tableReport(project), [project]);
  if (!read.data && !read.error) return html`<${Skeleton} rows=${3} height=${18}/>`;
  // A failed read, or a body without its sections and rows arrays, is an error,
  // never an empty table and never an empty state.
  const view = read.error ? 'error' : tableReportView(read.data);
  if (view === 'error') {
    return html`<${ErrorBox} error=${read.error || new Error('no sections or rows in the answer')} onRetry=${read.reload}/>`;
  }
  if (view === 'not-measured') return html`<${Empty} title="NOT MEASURED YET" note="never measured"/>`;

  const status = html`${read.data.sections.map((s) => html`
    <p class="section__note" style=${`margin:6px 0${s && s.state !== 'ok' ? ';color:var(--amber)' : ''}`}>${statusLine(s)}</p>`)}`;
  if (view === 'not-configured') return html`<div>${status}<${Empty} title="NOT CONFIGURED"/></div>`;
  if (view === 'nothing-found') return html`<div>${status}<${Empty} title="NOTHING FOUND"/></div>`;
  if (view === 'status-only') return html`<div>${status}</div>`;

  const rows = read.data.rows;
  const columns = [
    { key: 'section', label: 'SECTION', sort: (r) => sectionShort(r.section), cell: (r) => html`<span class="mono">${sectionShort(r.section)}</span>` },
    { key: 'name', label: 'NAME', flex: true, cell: (r) => html`<span class="mono cell-wrap">${r.name}</span>` },
    { key: 'value', label: 'VALUE', align: 'right', sort: (r) => (r.value === null || r.value === undefined ? -1 : Number(r.value)), cell: (r) => dash(r.value) },
    { key: 'age_days', label: 'AGE (DAYS)', align: 'right', sort: (r) => (r.age_days === null || r.age_days === undefined ? -1 : Number(r.age_days)), cell: (r) => dash(r.age_days) },
    { key: 'detail', label: 'DETAIL', cell: (r) => (r.detail ? html`<span class="cell-wrap">${r.detail}</span>` : '—') }
  ];
  const total = Number(read.data.total);
  return html`
    <div>
      ${status}
      <${SortableTable} columns=${columns} rows=${rows} rowKey=${(r) => `${r.section}:${r.name}`} wide
        defaultSort="section" defaultDir="asc"/>
      ${read.data.truncated
        ? html`<p class="section__note" style="margin:6px 0 0">${Number.isFinite(total) && total > 0
          ? `showing ${fmtNum(rows.length)} of ${fmtNum(total)}` : `showing the top ${fmtNum(rows.length)}; more exist`}</p>`
        : null}
    </div>`;
}
