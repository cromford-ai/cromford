import { html } from '../router.js';
import { api } from '../api.js';
import { useApi } from '../lib/hooks.js';
import { SortableTable } from '../ui/SortableTable.js';
import { Skeleton, Empty, ErrorBox } from '../ui/primitives.js';
import { hotFileCells, hotFileTicket, hotFilesNote, shareValue } from '../lib/hot-files-panel.js';
import { fmtNum } from '../lib/format.js';

const num = (v) => (v === null || v === undefined || v === '' ? '—' : v);

// The HOT FILES section on /p/<project> (BH-9925 slice C0): the files and SQL
// functions that more than the set share of merged PRs changed, in the window
// bin/hot-files-fleet.sh last measured on this project's box. Read-only: a
// file links to its GitHub history at the measured sha when the run named both.
// The read sends no limit: the worker's settings row lane.hot-files-fleet.hot_files_list_default
// sets the page, and the body's `truncated` and `total` say when more rows exist.
export default function HotFilesPanel({ project }) {
  const read = useApi(() => api.hotFiles(project), [project]);
  if (!read.data && !read.error) return html`<${Skeleton} rows=${3} height=${18}/>`;
  // A failed read, or a body without its hot_files array, is an error, never
  // an empty table and never "not measured yet".
  const list = read.data && read.data.hot_files;
  if (read.error || !Array.isArray(list)) {
    return html`<${ErrorBox} error=${read.error || new Error('no hot_files in the answer')} onRetry=${read.reload}/>`;
  }

  const run = read.data.run || null;
  const note = hotFilesNote(run);
  const failed = run && run.status !== 'ok';
  if (!list.length) {
    // No good list at all is "not measured", whatever the latest run did; a
    // good list with nothing in it is "no hot files".
    const measured = run && (run.status === 'ok' || run.last_ok_at);
    return measured
      ? html`<${Empty} title="NO HOT FILES" note=${note}/>`
      : html`<${Empty} title="NOT MEASURED YET" note=${note}/>`;
  }

  const rows = list.map((r) => ({ ...r, cells: hotFileCells(r, project, run), tk: hotFileTicket(r) }));
  const columns = [
    { key: 'kind', label: 'KIND', sort: (r) => r.cells.kind, cell: (r) => html`<span class="mono">${r.cells.kind}</span>` },
    { key: 'name', label: 'NAME', flex: true, cell: (r) => (r.cells.href
      ? html`<a class="mono cell-wrap" href=${r.cells.href} target="_blank" rel="noopener noreferrer">${r.name}</a>`
      : html`<span class="mono cell-wrap">${r.name}</span>`) },
    { key: 'share', label: 'SHARE OF PRS', align: 'right', sort: shareValue, cell: (r) => r.cells.share },
    { key: 'changed_prs', label: 'PRS', align: 'right', cell: (r) => num(r.changed_prs) },
    { key: 'days_on_list', label: 'DAYS ON LIST', align: 'right', cell: (r) => num(r.days_on_list) },
    // BH-11258: the split ticket bin/hot-files-split-ticket.sh filed for this file.
    { key: 'ticket', label: 'TICKET', sort: (r) => r.tk.sort, cell: (r) => (r.tk.href
      ? html`<a class="mono" href=${r.tk.href} target="_blank" rel="noopener noreferrer">${r.tk.text}</a>`
      : html`<span class="mono">${r.tk.text}</span>`) }
  ];
  const total = Number(read.data.total);
  return html`
    <div>
      <p class="section__note" style=${`margin:6px 0${failed ? ';color:var(--amber)' : ''}`}>${note}</p>
      <${SortableTable} columns=${columns} rows=${rows} rowKey=${(r) => `${r.kind}:${r.name}`} wide
        defaultSort="share" defaultDir="desc"/>
      ${read.data.truncated
        ? html`<p class="section__note" style="margin:6px 0 0">${Number.isFinite(total) && total > 0
          ? `showing ${fmtNum(rows.length)} of ${fmtNum(total)}` : `showing the top ${fmtNum(rows.length)}; more exist`}</p>`
        : null}
    </div>`;
}
