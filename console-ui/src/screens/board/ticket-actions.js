// board/ticket-actions — the actions of a hosted-board ticket on the ticket
// page (/t/<KEY>, ../Ticket.js mounts it for a hosted project). BH-8919,
// BH-7913 wave 2.
//
// One read: GET tickets/<KEY> (the ticket, its comments, its relations). A
// skeleton shows while it is pending. The panel then shows the thread (oldest
// first), a comment composer, MOVE, TURN and ASSIGN (person or agent, by id;
// members are wave 3).
//
// Every write is one POST with an Idempotency-Key that is made when the action
// starts (a double click is one POST). A retry of the SAME request after a
// network error sends the same key, so the server replays its stored answer.
// After a 2xx the panel reads the ticket again and shows what the server
// stored; it never shows a write as done before the answer. A refusal (409
// `mirrored` until wave 5, or a 400) shows its reason in a role=alert next to
// that control and changes nothing on screen.
import { useState, useRef } from 'preact/hooks';
import { html } from '../../router.js';
import { api, AuthError } from '../../api.js';
import { useApi } from '../../lib/hooks.js';
import { Skeleton, ErrorBox } from '../../ui/primitives.js';
import { safeHttpsUrl } from '../../lib/format.js';
import { HB_STATUSES, HB_TURNS, assigneeLabel, newIdemKey, roleRefusal } from '../../lib/hosted-board.js';

export const ASSIGNEE_KINDS = ['person', 'agent'];

// The answer text of a refused write: the role on a 403, the 409
// `reason`, else the server error.
export function refusalText(e) {
  const refused = roleRefusal(e);
  if (refused) return refused;
  if (e && e.body && typeof e.body.reason === 'string' && e.body.reason) return e.body.reason;
  if (e && e.status === 400 && e.body && e.body.error) return `${e.body.error} is not valid`;
  return `failed: ${e && e.message ? e.message : String(e)}`;
}

// useWrite(run, onDone) -> { busy, err, go(payload) }. One write at a time.
// The key is kept for a retry of the same payload after a failure with no
// HTTP answer (the server may have stored it); any answer ends the key.
function useWrite(onDone) {
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState(null);
  const inFlight = useRef(false);
  const pending = useRef(null); // { sig, key } of a try with no HTTP answer

  const go = async (call, payload) => {
    if (inFlight.current) return false;
    inFlight.current = true;
    setBusy(true);
    setErr(null);
    const sig = JSON.stringify(payload);
    const key = pending.current && pending.current.sig === sig ? pending.current.key : newIdemKey();
    let ok = false;
    try {
      await call(key);
      pending.current = null;
      ok = true;
    } catch (e) {
      if (e instanceof AuthError) window.dispatchEvent(new CustomEvent('dash:unauthorized'));
      pending.current = e && e.status ? null : { sig, key };
      setErr(refusalText(e));
    }
    inFlight.current = false;
    setBusy(false);
    if (ok) onDone();
    return ok;
  };
  return { busy, err, go };
}

const Alert = ({ text }) => (text ? html`<span class="hb-action__err" role="alert">${text}</span>` : null);

const fmtTime = (iso) => (iso ? String(iso).replace('T', ' ').replace(/:\d\d(\.\d+)?Z$/, 'Z') : '');

function Thread({ comments }) {
  const list = [...(comments || [])].sort((a, b) => String(a.createdAt).localeCompare(String(b.createdAt)));
  if (!list.length) return html`<p class="section__note" data-testid="hb-thread">no comments yet</p>`;
  return html`
    <ol class="hb-thread" data-testid="hb-thread">
      ${list.map((c) => html`
        <li class="hb-thread__item" key=${c.id}>
          <div class="hb-thread__meta">
            <b>${(c.author && (c.author.name || c.author.userId)) || 'unknown'}</b>
            <span class="section__note">${fmtTime(c.createdAt)}</span>
            ${c.isInternal ? html`<span class="tag">internal</span>` : null}
          </div>
          <div class="hb-thread__body">${c.body}</div>
        </li>`)}
    </ol>`;
}

// BH-8921: who the ticket is assigned to. The server adds name and role only
// for a live agent member; a builder is green, because that assign starts a build.
const isBuilder = (a) => Boolean(a && a.kind === 'agent' && a.role === 'builder');

// A lane's comment is not a person's turn: while it is the newest one, the gate
// answers newest-comment-system, also for a ticket that a builder has. A person's
// later assign to the builder (buildRequestedAt, BH-12021) starts the build.
function waitsForComment(t) {
  const c = (t.comments || []).reduce((a, b) => (!a || String(b.createdAt) >= String(a.createdAt) ? b : a), null);
  if (!c || !c.author || c.author.userId !== 'system') return false; // the role of a lane token
  return !(t.buildRequestedAt && String(t.buildRequestedAt).slice(0, 19) > String(c.createdAt).slice(0, 19));
}

function AssigneeChip({ a }) {
  const named = a && a.name && a.name.toLowerCase() !== String(a.id).toLowerCase() ? ` (${a.name})` : '';
  return html`
    <span class=${`tag${isBuilder(a) ? ' tag--green' : ''}`} data-testid="hb-assignee">
      ${a ? `${assigneeLabel(a)}${named}` : 'unassigned'}
      ${a && a.role ? html`<b data-testid="hb-assignee-role" style="white-space:nowrap">${`role ${a.role}`}</b>` : null}
    </span>`;
}

function Panel({ project, t, reload }) {
  const [comment, setComment] = useState('');
  const [toStatus, setToStatus] = useState(t.status);
  const [turnTo, setTurnTo] = useState(t.waitingOn === 'client' ? 'team' : 'client');
  const [kind, setKind] = useState((t.assignee && t.assignee.kind) || 'person');
  const [who, setWho] = useState((t.assignee && t.assignee.id) || '');

  const cw = useWrite(() => { setComment(''); reload(); });
  const mw = useWrite(reload);
  const tw = useWrite(reload);
  const aw = useWrite(reload);

  const send = () => {
    if (!comment.trim()) return;
    cw.go((key) => api.hbComment(project, t.id, comment, key), { comment });
  };
  const move = () => mw.go((key) => api.hbMove(project, t.id, toStatus, key), { toStatus });
  const turn = () => tw.go((key) => api.hbTurn(project, t.id, turnTo, key), { turnTo });
  const assign = () => {
    if (!who.trim()) return;
    const a = { kind, id: who.trim() };
    aw.go((key) => api.hbAssign(project, t.id, a, key), a);
  };
  const unassign = () => aw.go((key) => api.hbAssign(project, t.id, null, key), null);

  const mirrored = t.source && t.source !== 'hosted';
  const ext = mirrored ? safeHttpsUrl(t.externalUrl) : null;

  return html`
    <div class="hb-actions">
      <div class="hb-actions__now">
        <span class="tag" data-testid="hb-status">${`status: ${t.status}`}</span>
        <span class="tag" data-testid="hb-turn-now">${`turn: ${t.waitingOn || 'none'}`}</span>
        <${AssigneeChip} a=${t.assignee}/>
        ${mirrored ? html`
          <span class="tag tag--warn" data-testid="hb-mirrored">
            ${`mirrored from ${t.source}`}
            ${ext ? html` · <a href=${ext} target="_blank" rel="noopener noreferrer">open</a>` : null}
          </span>` : null}
      </div>

      <div class="hb-actions__controls">
        <div class="hb-action" data-testid="hb-move-block">
          <label class="knob">
            <span class="knob__label">MOVE TO</span>
            <select class="knob__input" name="hb-move" value=${toStatus} onChange=${(e) => setToStatus(e.currentTarget.value)}>
              ${HB_STATUSES.map((s) => html`<option key=${s} value=${s}>${s}</option>`)}
            </select>
          </label>
          <button type="button" class="btn btn--sm" disabled=${mw.busy} onClick=${move}>MOVE</button>
          <${Alert} text=${mw.err}/>
        </div>

        <div class="hb-action" data-testid="hb-turn-block">
          <label class="knob">
            <span class="knob__label">TURN</span>
            <select class="knob__input" name="hb-turn" value=${turnTo} onChange=${(e) => setTurnTo(e.currentTarget.value)}>
              ${HB_TURNS.map((s) => html`<option key=${s} value=${s}>${s}</option>`)}
            </select>
          </label>
          <button type="button" class="btn btn--sm" disabled=${tw.busy} onClick=${turn}>SET TURN</button>
          <${Alert} text=${tw.err}/>
        </div>

        <div class="hb-action" data-testid="hb-assign-block">
          <label class="knob">
            <span class="knob__label">ASSIGN</span>
            <select class="knob__input" name="hb-assign-kind" value=${kind} onChange=${(e) => setKind(e.currentTarget.value)}>
              ${ASSIGNEE_KINDS.map((s) => html`<option key=${s} value=${s}>${s}</option>`)}
            </select>
          </label>
          <label class="knob">
            <span class="knob__label">ID</span>
            <input class="knob__input" type="text" name="hb-assign-id" aria-label="assignee id" placeholder="for example builder"
              value=${who} onInput=${(e) => setWho(e.currentTarget.value)}/>
          </label>
          <button type="button" class="btn btn--sm" disabled=${aw.busy || !who.trim()} onClick=${assign}>ASSIGN</button>
          <button type="button" class="btn btn--sm" disabled=${aw.busy || !t.assignee} onClick=${unassign}>UNASSIGN</button>
          <${Alert} text=${aw.err}/>
          ${t.assignTrigger && !isBuilder(t.assignee) ? html`
            <span class="section__note" data-testid="hb-assign-note">No build starts for this ticket yet. Assign it to a builder agent to start one.</span>` : null}
          ${t.assignTrigger && isBuilder(t.assignee) && waitsForComment(t) ? html`
            <span class="section__note" data-testid="hb-comment-note">The newest comment is by the harness. Add a comment to start the build.</span>` : null}
        </div>
      </div>

      <${Thread} comments=${t.comments}/>

      <div class="hb-action hb-composer" data-testid="hb-comment-block">
        <label class="knob hb-composer__field">
          <span class="knob__label">COMMENT</span>
          <textarea class="knob__input hb-textarea" name="hb-comment" aria-label="comment" rows="3"
            value=${comment} onInput=${(e) => setComment(e.currentTarget.value)}></textarea>
        </label>
        <button type="button" class="btn btn--sm btn--primary" disabled=${cw.busy || !comment.trim()} onClick=${send}>SEND</button>
        <${Alert} text=${cw.err}/>
      </div>
    </div>`;
}

// project: the project name; ticket: the ticket key (or id).
export function TicketActions({ project, ticket }) {
  const r = useApi(() => api.hbTicket(project, ticket), [project, ticket]);
  if (!r.data && r.loading) return html`<${Skeleton} rows=${5}/>`;
  if (!r.data) return html`<${ErrorBox} error=${r.error} onRetry=${r.reload}/>`;
  // Keyed on the ticket id: the controls start from the ticket they act on.
  // A failed re-read keeps the last answer on screen and says the read failed.
  return html`
    ${r.error ? html`<${ErrorBox} error=${r.error} onRetry=${r.reload}/>` : null}
    <${Panel} key=${r.data.id} project=${project} t=${r.data} reload=${r.reload}/>`;
}
