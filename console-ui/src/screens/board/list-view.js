// board/list-view — the list of the Board screen (../Board.js, BH-8919, BH-7913
// wave 2): a filters bar and the dense SortableTable over the loaded tickets.
// No card grid. Every key cell links to /t/<KEY>?project=<p> (ticketHref), so
// the ticket page knows the project of a ticket with no job row.
//
// The filters and the sort run over the rows the screen loaded. When the list
// has more pages, Board.js says so above this view; this view never claims a
// sort over rows it did not load.
import { useState, useMemo } from 'preact/hooks';
import { html, Link } from '../../router.js';
import { SortableTable } from '../../ui/SortableTable.js';
import { agoFromMinutes, minutesSince, fmtNum } from '../../lib/format.js';
import {
  FILTERS, HB_STATUSES, HB_TURNS, filterRows, sourceOptions, ticketHref
} from '../../lib/hosted-board.js';
import { SourceBadge } from './intake.js';

const na = (text) => html`<span class="na">${text}</span>`;

export function boardColumns(project) {
  return [
    { key: 'status', label: 'STATUS', cell: (r) => html`<span class="tag">${r.status}</span>` },
    {
      key: 'key', label: 'KEY', sort: (r) => Number(r.number) || r.key,
      cell: (r) => html`<${Link} to=${ticketHref(project, r.key)} class="cell-name">${r.key}<//>`
    },
    { key: 'title', label: 'TITLE', flex: true, cell: (r) => html`<span class="cell-wrap">${r.title}</span>` },
    { key: 'assignee', label: 'ASSIGNEE', sort: (r) => r.assigneeText, cell: (r) => r.assigneeText || na('unassigned') },
    { key: 'turn', label: 'TURN', sort: (r) => r.waitingOn, cell: (r) => r.waitingOn || na('none') },
    { key: 'verdict', label: 'VERDICT', sort: (r) => r.triageVerdict, cell: (r) => r.triageVerdict || na('not assessed') },
    { key: 'source', label: 'SOURCE', cell: (r) => html`<${SourceBadge} source=${r.source} externalUrl=${r.externalUrl}/>` },
    {
      key: 'age', label: 'AGE', sort: (r) => r.createdTs,
      cell: (r) => html`<span title=${`created ${r.createdAt || 'unknown'}`}>${r.createdTs === null ? '—' : agoFromMinutes(minutesSince(r.createdAt))}</span>`
    }
  ];
}

const Select = ({ name, label, value, options, onPick }) => html`
  <label class="hb-filter">
    <span class="hb-filter__label">${label}</span>
    <select class="knob__input" name=${name} value=${value} onChange=${(e) => onPick(e.currentTarget.value)}>
      ${['all', ...options].map((o) => html`<option key=${o} value=${o}>${o}</option>`)}
    </select>
  </label>`;

// rows: boardRows(...) of every loaded ticket.
export function ListView({ project, rows }) {
  const [f, setF] = useState(FILTERS);
  const set = (k) => (v) => setF((cur) => ({ ...cur, [k]: v }));
  const shown = useMemo(() => filterRows(rows, f), [rows, f]);
  const columns = useMemo(() => boardColumns(project), [project]);
  const sources = useMemo(() => sourceOptions(rows), [rows]);

  return html`
    <div class="hb-list">
      <div class="hb-filters" role="search">
        <${Select} name="hb-filter-status" label="status" value=${f.status} options=${HB_STATUSES} onPick=${set('status')}/>
        <${Select} name="hb-filter-turn" label="turn" value=${f.turn} options=${HB_TURNS} onPick=${set('turn')}/>
        <${Select} name="hb-filter-source" label="source" value=${f.source} options=${sources} onPick=${set('source')}/>
        <label class="hb-filter hb-filter--text">
          <span class="hb-filter__label">find</span>
          <input class="knob__input" type="search" name="hb-filter-text" placeholder="key or title"
            value=${f.text} onInput=${(e) => set('text')(e.currentTarget.value)}/>
        </label>
        <span class="hb-count section__note">${`${fmtNum(shown.length)} of ${fmtNum(rows.length)} shown`}</span>
      </div>
      <${SortableTable} columns=${columns} rows=${shown} rowKey=${(r) => r.id} defaultSort="age" defaultDir="desc" wide=${true}/>
    </div>`;
}
