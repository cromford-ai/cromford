// board/intake — what the console shows of a mirrored project (BH-8922,
// BH-7913 wave 5): where a ticket comes from, how the mirror is doing, the
// writes that wait for the tracker, and the one-way adopt.
//
// The data is part of the reads the screens make already: GET boards has
// `mirror`, GET tickets/<KEY> has `externalStatus` and `writes`. Nothing here
// polls. The one write is POST /api/hosted-board/<project>/adopt.
import { useState, useRef } from 'preact/hooks';
import { html } from '../../router.js';
import { api, AuthError } from '../../api.js';
import { Modal } from '../../ui/Modal.js';
import { agoFromMinutes, minutesSince, fmtNum, safeHttpsUrl } from '../../lib/format.js';
import { newIdemKey, refusalText } from '../../lib/hosted-board.js';

// "open in <source>" for a mirrored ticket whose URL is https, else nothing.
export function SourceLink({ source, externalUrl }) {
  const href = source && source !== 'hosted' ? safeHttpsUrl(externalUrl) : null;
  return href ? html`<a href=${href} target="_blank" rel="noopener noreferrer">${`open in ${source}`}</a>` : null;
}

export const SourceBadge = ({ source, externalUrl }) => html`
  <span class="hb-source"><span class="tag">${source}</span><${SourceLink} source=${source} externalUrl=${externalUrl}/></span>`;

// ── The mirror of a board ────────────────────────────────────────────────
function copiedWhen(iso) {
  const min = minutesSince(iso);
  return min === 0 ? 'just now' : `${agoFromMinutes(min)} ago`;
}

function mirrorLines({ source, state, lastOkAt, error }) {
  if (state === 'adopted') return [`Adopted from ${source}`, 'The board owns the tickets.'];
  return [
    state === 'on' ? `Mirrored from ${source}` : `The mirror from ${source} is off`,
    lastOkAt ? `last copy ${copiedWhen(lastOkAt)}` : 'The first copy is not finished yet.',
    ...(error ? [`The last try failed: ${error}`] : [])
  ];
}

// mirror: {source, state, lastOkAt, error} of GET boards. children: the adopt action.
export function MirrorBanner({ mirror, children }) {
  const warn = mirror.state !== 'adopted' && (mirror.state !== 'on' || mirror.error);
  return html`
    <div class=${warn ? 'banner banner--warn hb-mirror' : 'footnote hb-mirror'} data-testid="hb-mirror">
      <span class="hb-mirror__text">${mirrorLines(mirror).join(' · ')}</span>
      ${children}
    </div>`;
}

// ── Adopt ────────────────────────────────────────────────────────────────
const Remaining = ({ list }) => (list.length ? html`
  <p>Set these connection settings next:</p>
  <ul class="hb-remaining">
    ${list.map((r) => html`<li key=${r.row}>${r.where}: <code>${`${r.row} → ${r.value}`}</code></li>`)}
  </ul>` : html`<p>Every connection setting is set.</p>`);

// The button and its modal. An adopt that was done before changes nothing on
// the server and answers what is left to set, so an adopted project asks for
// that list with the same call. onAdopted runs when the modal closes after an
// adopt, so the list stays on screen until the operator has read it.
export function AdoptAction({ project, mirror, onAdopted }) {
  const [open, setOpen] = useState(false);
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState(null);
  const [done, setDone] = useState(null);
  const inFlight = useRef(false);
  const adopted = mirror.state === 'adopted';

  const send = async () => {
    if (inFlight.current) return;
    inFlight.current = true;
    setBusy(true);
    setErr(null);
    try {
      setDone(await api.hbAdopt(project, newIdemKey()));
    } catch (e) {
      if (e instanceof AuthError) window.dispatchEvent(new CustomEvent('dash:unauthorized'));
      setErr(refusalText(e));
    }
    inFlight.current = false;
    setBusy(false);
  };
  const start = () => { setErr(null); setDone(null); setOpen(true); if (adopted) send(); };
  const close = () => {
    if (inFlight.current) return;
    setOpen(false);
    if (done && !adopted) onAdopted();
  };

  const ask = adopted
    ? html`<p>${busy ? 'Reading the connection settings…' : 'The connection settings were not read.'}</p>`
    : html`
      <p>${`The board becomes the owner of every ticket that was copied from ${mirror.source}, and the mirror stops.`}</p>
      <p>${`This is one way: it cannot be undone here. ${mirror.source} is not changed.`}</p>`;
  const result = done && html`
    ${done.already ? null : html`<p>${`The board owns ${fmtNum(done.tickets)} ticket${done.tickets === 1 ? '' : 's'} now.`}</p>`}
    <${Remaining} list=${done.remaining || []}/>`;

  return html`
    <button type="button" class="btn btn--sm" onClick=${start}>${adopted ? 'WHAT IS LEFT TO SET' : 'ADOPT'}</button>
    ${open ? html`<${Modal}
      title=${adopted ? `CONNECTION · ${project}` : `ADOPT · ${project}`}
      tone=${done || adopted ? undefined : 'warn'}
      cancelLabel="CLOSE"
      confirmLabel=${done ? 'DONE' : busy ? 'WAIT…' : adopted ? 'TRY AGAIN' : 'ADOPT, ONE WAY'}
      body=${html`<div class="hb-adopt">
        ${result || ask}
        ${err ? html`<span class="hb-form__err" role="alert">${err}</span>` : null}
      </div>`}
      onConfirm=${done ? close : send}
      onCancel=${close}/>` : null}`;
}

// ── The writes of a mirrored ticket ──────────────────────────────────────
const WRITE_TEXT = {
  pending: (w, source) => `${w.verb} waiting to be sent to ${source}`,
  sending: (w, source) => `${w.verb} is being sent to ${source}`,
  sent: (w, source) => `${w.verb} sent to ${source}, not read back yet`,
  failed: (w) => `${w.verb} failed: ${w.error || 'no reason was given'}`
};

// The writes to show, of a list with the newest first. A finished one is on
// the ticket already. A failed move or turn is over when a newer one exists; a
// failed comment is not, because each comment is its own text.
export const shownWrites = (writes) => (writes || []).filter((w, i, list) => WRITE_TEXT[w.status]
  && !(w.status === 'failed' && w.verb !== 'comment' && list.slice(0, i).some((n) => n.verb === w.verb)));

export function WriteStatus({ source, writes, onRefresh }) {
  const shown = shownWrites(writes);
  if (!shown.length) return null;
  return html`
    <div class="hb-writes" role="status">
      <ul class="hb-writes__list" data-testid="hb-writes">
        ${shown.map((w) => html`
          <li key=${w.id} class=${w.status === 'failed' ? 'hb-action__err' : 'section__note'} title=${`asked ${w.createdAt}`}>${WRITE_TEXT[w.status](w, source)}</li>`)}
      </ul>
      <button type="button" class="btn btn--sm" onClick=${onRefresh}>REFRESH</button>
    </div>`;
}
