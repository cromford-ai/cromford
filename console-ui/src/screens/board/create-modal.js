// board/create-modal — NEW TICKET on the Board screen (../Board.js, BH-8919,
// BH-7913 wave 2). It is ui/Modal.js (role=dialog, Escape cancels, focus stays
// inside), never a native dialog.
//
// Fields: title (required), description, type, priority, parent (a select of
// the loaded tickets, key shown, id sent), dependsOn (a checkbox list of the
// loaded tickets, ids sent). A blank optional field is not sent; dependsOn is
// always sent, [] when none is picked.
//
// Exactly-once: the modal makes ONE Idempotency-Key when it opens (mount) and
// sends that key on every try. A refusal (400) and a network error keep the
// modal open and keep the key, so a retry after a lost answer replays the
// stored one on the server (hosted_board_idem). While a create is in flight
// confirm does nothing, so a double click is one POST. On 201 the parent
// closes the modal; the next open mounts a new one with a new key.
import { useState, useEffect, useRef } from 'preact/hooks';
import { html } from '../../router.js';
import { api, AuthError } from '../../api.js';
import { Modal } from '../../ui/Modal.js';
import { newIdemKey, roleRefusal } from '../../lib/hosted-board.js';

// The server's 400 {error:<name>} names the body field; the form shows it
// under the field that sends it. Any other name is a form-level alert.
const FIELD_OF = { title: 'title', description: 'description', type: 'type', priority: 'priority', parentId: 'parent', dependsOn: 'dependsOn' };

const blank = (v) => !String(v || '').trim();

export function createBody(f) {
  const out = { title: f.title.trim() };
  if (!blank(f.description)) out.description = f.description;
  if (!blank(f.type)) out.type = f.type.trim();
  if (!blank(f.priority)) out.priority = f.priority.trim();
  if (f.parentId) out.parentId = f.parentId;
  out.dependsOn = [...f.dependsOn];
  return out;
}

const errText = (e) => (e && e.message ? e.message : String(e));

const FieldError = ({ text }) => (text ? html`<span class="hb-field__err" role="alert">${text}</span>` : null);

function Field({ label, err, children }) {
  return html`
    <label class="knob hb-field">
      <span class="knob__label">${label}</span>
      ${children}
      <${FieldError} text=${err}/>
    </label>`;
}

// The form body. Its values live in the parent's state, so a re-render of the
// screen never resets what is being typed. onBlocked is Modal's setBlocked.
function CreateForm({ form, set, toggleDep, tickets, errs, busy, onBlocked }) {
  const blocked = blank(form.title) || busy;
  useEffect(() => { onBlocked(blocked); }, [blocked]);
  const fe = errs.field || {};
  return html`
    <div class="hb-form">
      <${Field} label="TITLE" err=${fe.title}>
        <input class="knob__input" type="text" name="hb-new-title" aria-label="title" required
          value=${form.title} onInput=${(e) => set('title', e.currentTarget.value)}/>
      <//>
      <${Field} label="DESCRIPTION" err=${fe.description}>
        <textarea class="knob__input hb-textarea" name="hb-new-description" aria-label="description" rows="4"
          value=${form.description} onInput=${(e) => set('description', e.currentTarget.value)}></textarea>
      <//>
      <div class="hb-form__row">
        <${Field} label="TYPE" err=${fe.type}>
          <input class="knob__input" type="text" name="hb-new-type" aria-label="type" placeholder="feature"
            value=${form.type} onInput=${(e) => set('type', e.currentTarget.value)}/>
        <//>
        <${Field} label="PRIORITY" err=${fe.priority}>
          <input class="knob__input" type="text" name="hb-new-priority" aria-label="priority" placeholder="medium"
            value=${form.priority} onInput=${(e) => set('priority', e.currentTarget.value)}/>
        <//>
      </div>
      <${Field} label="PARENT" err=${fe.parent}>
        <select class="knob__input" name="hb-new-parent" aria-label="parent" value=${form.parentId}
          onChange=${(e) => set('parentId', e.currentTarget.value)}>
          <option value="">none</option>
          ${tickets.map((t) => html`<option key=${t.id} value=${t.id}>${`${t.key} · ${t.title}`}</option>`)}
        </select>
      <//>
      <fieldset class="hb-deps">
        <legend class="knob__label">DEPENDS ON</legend>
        ${tickets.length ? html`
          <div class="hb-deps__list">
            ${tickets.map((t) => html`
              <label class="hb-deps__item" key=${t.id}>
                <input type="checkbox" name="hb-new-depends" value=${t.id} checked=${form.dependsOn.includes(t.id)}
                  onChange=${(e) => toggleDep(t.id, e.currentTarget.checked)}/>
                <span>${`${t.key} · ${t.title}`}</span>
              </label>`)}
          </div>` : html`<span class="section__note">no loaded tickets</span>`}
        <${FieldError} text=${fe.dependsOn}/>
      </fieldset>
      ${errs.form ? html`<span class="hb-form__err" role="alert">${errs.form}</span>` : null}
    </div>`;
}

// tickets: the loaded list rows. onCreated(answer) closes the modal and
// reloads the list; onClose closes it with no write.
export function CreateTicketModal({ project, board, tickets = [], onCreated, onClose }) {
  const key = useRef(newIdemKey());
  const inFlight = useRef(false);
  const [form, setForm] = useState({ title: '', description: '', type: '', priority: '', parentId: '', dependsOn: [] });
  const [busy, setBusy] = useState(false);
  const [errs, setErrs] = useState({ field: {}, form: null });

  const set = (k, v) => setForm((f) => ({ ...f, [k]: v }));
  const toggleDep = (id, on) => setForm((f) => ({
    ...f, dependsOn: on ? (f.dependsOn.includes(id) ? f.dependsOn : [...f.dependsOn, id]) : f.dependsOn.filter((d) => d !== id)
  }));

  const onConfirm = async () => {
    if (inFlight.current || blank(form.title)) return;
    inFlight.current = true;
    setBusy(true);
    setErrs({ field: {}, form: null });
    try {
      const out = await api.hbCreate(project, board.id, createBody(form), key.current);
      inFlight.current = false;
      onCreated(out);
      return;
    } catch (e) {
      if (e instanceof AuthError) window.dispatchEvent(new CustomEvent('dash:unauthorized'));
      const name = e && e.status === 400 && e.body && e.body.error;
      const field = name && FIELD_OF[name];
      const refused = roleRefusal(e);
      if (refused) setErrs({ field: {}, form: refused });
      else if (field) setErrs({ field: { [field]: `${field} is not valid` }, form: null });
      else if (name) setErrs({ field: {}, form: `${name} is not valid` });
      else setErrs({ field: {}, form: `create failed: ${errText(e)}. Try again; the retry is the same request.` });
    }
    inFlight.current = false;
    setBusy(false);
  };

  return html`<${Modal}
    title=${`NEW TICKET · ${project}`}
    confirmLabel=${busy ? 'CREATING…' : 'CREATE'}
    confirmBlocked=${true}
    body=${({ setBlocked }) => html`<${CreateForm} form=${form} set=${set} toggleDep=${toggleDep} tickets=${tickets}
      errs=${errs} busy=${busy} onBlocked=${setBlocked}/>`}
    onConfirm=${onConfirm}
    onCancel=${() => { if (!inFlight.current) onClose(); }}/>`;
}
