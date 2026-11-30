import { useState, useCallback } from 'preact/hooks';
import { html, Link } from '../router.js';
import { useApi } from '../lib/hooks.js';
import { flowPanel, flowActions } from '../lib/flow-api.js';
import { ticketPath } from '../lib/line.js';
import { minutesSince, whenLabel, fmtNum } from '../lib/format.js';
import { SortableTable } from '../ui/SortableTable.js';
import { Skeleton, Empty, ErrorBox, Age } from '../ui/primitives.js';

// The FLOW section of /p/<project> (BH-9958, BH-9924.10): why ready tickets
// wait, one cause code per ticket, and the flow agent's last action
// (bin/flow-agent.sh). One read for the list (GET /api/coord/flow-agent/panel),
// and one read per opened row for its action log
// (GET /api/coord/flow-agent/actions). Its own useApi and Skeleton, so it
// loads apart from the other sections of the page.
//
// OUTCOME prints the word the lane recorded, unchanged: a log-mode `would`
// stays `would` and a `failed` stays `failed`. Only `done` is unblocked work,
// and this panel never prints "unblocked" for anything.

const dash = html`<span class="na">—</span>`;
const text = (v) => (v === null || v === undefined || v === '' ? dash : String(v));

// The evidence the lane stored for the waiting row is one comma-joined string.
export const evidenceLines = (evidence) =>
  (typeof evidence === 'string' ? evidence.split(',').map((s) => s.trim()).filter(Boolean) : []);

const actionColumns = [
  { key: 'created_at', label: 'TIME', sort: (a) => a.created_at, cell: (a) => html`<span title=${a.created_at || ''}>${whenLabel(a.created_at)}</span>` },
  { key: 'code', label: 'CODE', sort: (a) => a.code, cell: (a) => text(a.code) },
  { key: 'action', label: 'ACTION', sort: (a) => a.action, cell: (a) => text(a.action) },
  { key: 'outcome', label: 'OUTCOME', sort: (a) => a.outcome, cell: (a) => (a.outcome ? html`<span class="tag">${a.outcome}</span>` : dash) },
  { key: 'detail', label: 'DETAIL', flex: true, sort: (a) => a.detail, cell: (a) => text(a.detail) }
];

// The action log of one opened row: one read on open, its own skeleton and ErrorBox.
export function FlowActions({ project, ticket }) {
  const state = useApi(() => flowActions(project, ticket), [project, ticket]);
  let body;
  if (state.loading && !state.data) body = html`<${Skeleton} rows=${2}/>`;
  else if (state.error && !state.data) body = html`<${ErrorBox} error=${state.error} onRetry=${state.reload}/>`;
  else {
    const rows = state.data && Array.isArray(state.data.rows) ? state.data.rows : [];
    body = rows.length
      ? html`<${SortableTable} columns=${actionColumns} rows=${rows} defaultSort="created_at" defaultDir="desc" rowKey=${(a) => a.id}/>`
      : html`<span class="section__note" style="margin:0">no actions recorded</span>`;
  }
  return html`<div data-testid="flow-actions">${body}</div>`;
}

function FlowDetail({ project, row }) {
  const lines = evidenceLines(row.evidence);
  return html`
    <div style="display:flex;flex-direction:column;gap:8px">
      <span class="section__note" style="margin:0">EVIDENCE</span>
      ${lines.length
        ? html`<ul data-testid="flow-evidence" style="margin:0;padding-left:18px">
            ${lines.map((l, i) => html`<li key=${i}>${l}</li>`)}
          </ul>`
        : html`<div data-testid="flow-evidence">${dash}</div>`}
      <span class="section__note" style="margin:0">ACTION LOG</span>
      <${FlowActions} project=${project} ticket=${row.ticket_key}/>
    </div>`;
}

export function FlowView({ state, project, onRetry }) {
  const [open, setOpen] = useState(() => new Set());
  const toggle = useCallback((key) => setOpen((s) => {
    const n = new Set(s);
    if (n.has(key)) n.delete(key); else n.add(key);
    return n;
  }), []);

  if (state.loading && !state.data) return html`<${Skeleton} rows=${4}/>`;
  if (state.error && !state.data) return html`<${ErrorBox} error=${state.error} onRetry=${onRetry}/>`;
  const d = state.data || {};
  const rows = Array.isArray(d.rows) ? d.rows : [];
  if (rows.length === 0) {
    return html`<${Empty} title="no waiting tickets" note="The flow agent sees no ready ticket of this project waiting."/>`;
  }

  const columns = [
    {
      key: 'ticket_key', label: 'TICKET', sort: (r) => r.ticket_key,
      cell: (r) => {
        const isOpen = open.has(r.ticket_key);
        return html`<span style="display:inline-flex;gap:6px;align-items:center">
          <button type="button" class="btn btn--sm" aria-expanded=${isOpen ? 'true' : 'false'}
            aria-controls=${`flow-${r.ticket_key}`} title=${isOpen ? 'hide the evidence and actions' : 'show the evidence and actions'}
            onClick=${() => toggle(r.ticket_key)}>${isOpen ? '▾' : '▸'}</button>
          <${Link} to=${ticketPath(r.ticket_key)} class="tk">${r.ticket_key}<//>
        </span>`;
      }
    },
    { key: 'cause_code', label: 'CAUSE', sort: (r) => r.cause_code, cell: (r) => html`<span class="tag">${r.cause_code || '—'}</span>` },
    { key: 'since', label: 'WAITING SINCE', sort: (r) => r.since, cell: (r) => html`<span title=${r.since || ''}><${Age} min=${minutesSince(r.since)} warnAt=${Infinity}/></span>` },
    { key: 'last_action', label: 'LAST ACTION', sort: (r) => r.last_action, cell: (r) => text(r.last_action) },
    { key: 'last_outcome', label: 'OUTCOME', sort: (r) => r.last_outcome, cell: (r) => (r.last_outcome ? html`<span class="tag">${r.last_outcome}</span>` : dash) },
    {
      key: 'saved_min_est', label: 'SAVED (est.)', unit: 'min', sort: (r) => r.saved_min_est,
      cell: (r) => (r.saved_min_est === null || r.saved_min_est === undefined ? dash : Number(r.saved_min_est))
    }
  ];

  return html`
    <div style="display:flex;flex-direction:column;gap:8px">
      ${d.truncated ? html`<span class="section__note" style="margin:0">${`the oldest ${fmtNum(rows.length)} waiting tickets; more wait`}</span>` : null}
      <${SortableTable} wide columns=${columns} rows=${rows} defaultSort="since" rowKey=${(r) => r.ticket_key}
        expand=${(r) => (open.has(r.ticket_key)
          ? { id: `flow-${r.ticket_key}`, body: html`<${FlowDetail} project=${project} row=${r}/>` }
          : null)}/>
    </div>`;
}

export default function FlowPanel({ project }) {
  const state = useApi(() => flowPanel(project), [project]);
  return html`<div data-testid="flow-panel"><${FlowView} state=${state} project=${project} onRetry=${state.reload}/></div>`;
}
