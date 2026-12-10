// owner: BH-8266
// The fleet key sheet: add or replace the fleet Fly API token (target `fly`,
// scope fleet:fly:<org>) or the fleet Tailscale key (target `tailscale`, scope
// fleet:tailscale). The fleet Machines page opens it.
//
// The value leaves the page only sealed, as an envelope: loadSheetConfig (the
// memoized settings read) gives the hub key, the seal runs in the page, and
// api.postEnvelope stores the ciphertext. The value is cleared from state on
// every exit. It is never logged, kept or shown. Then the sheet polls the
// envelope status with pollStatus and the existing knob rows
// ai_account_status_poll_s / ai_account_status_wait_s (no new knob).
//
// No native dialog: the AI account sheet's bottom sheet (.aisheet), with its
// focus and Escape handling (useSheetFocus), as BoxSheet does.

import { useRef, useState } from 'preact/hooks';
import { html } from '../router.js';
import { api as realApi, AuthError } from '../api.js';
import { useSheetFocus } from '../screens/AiAccountSheet.js';
import { loadSheetConfig, pollStatus } from '../lib/ai-accounts.js';
import { sealSecret } from '../lib/envelope.js';
import { FLY_SCOPE, TAILSCALE_FLEET_SCOPE } from '../lib/fly-settings.js';

const unauthorized = () => window.dispatchEvent(new CustomEvent('dash:unauthorized'));
const sleepMs = (ms) => new Promise((r) => setTimeout(r, ms));
const why = (e) => (e && e.message ? e.message : String(e));

const TITLE = { fly: 'FLY API TOKEN', tailscale: 'FLEET TAILSCALE KEY' };
const HINT = {
  fly: 'The token the hub uses to start Fly machines for the fleet.',
  tailscale: 'The auth key a fleet box uses to join the tailnet.'
};
export const KEY_SHEET_TEXT = {
  noOrg: 'Save the Fly org first',
  noKey: 'The hub key is not set yet, so nothing was sent.',
  sending: 'Sealing and sending…',
  polling: 'Sent. Waiting for the hub to apply it…',
  proved: 'Added.',
  failed: 'The hub could not apply it.',
  waiting: 'Sent. The hub has not applied it yet. This page updates when it does.'
};

// FleetKeySheet({target, org?, api?, seal?, sleep?, onClose, onApplied}).
export function FleetKeySheet({ target, org = '', api = realApi, seal = sealSecret, sleep = sleepMs,
  onClose, onApplied }) {
  const [value, setValue] = useState('');
  const [phase, setPhase] = useState('idle');
  const [err, setErr] = useState(null);
  const inFlight = useRef(false);
  const ref = useRef(null);
  const close = () => { setValue(''); if (onClose) onClose(); };
  useSheetFocus(true, ref, close);

  const orgName = String(org || '').trim();
  const noOrg = target === 'fly' && !orgName;
  const scope = target === 'fly' ? (orgName ? FLY_SCOPE(orgName) : null) : TAILSCALE_FLEET_SCOPE;
  const busy = phase === 'sending' || phase === 'polling';

  const onSave = async () => {
    const secret = value.trim();
    if (inFlight.current || noOrg || !scope || !secret) return;
    inFlight.current = true;
    setErr(null);
    setPhase('sending');
    let envelopeId = null;
    let config = null;
    try {
      config = await loadSheetConfig(api);
      if (!config.publicKey) { setPhase('idle'); setErr(KEY_SHEET_TEXT.noKey); return; }
      let ciphertext;
      try { ciphertext = await seal(config.publicKey, secret); } catch (e) {
        setPhase('idle'); setErr(`Nothing was sent: the value could not be sealed (${why(e)}).`); return;
      }
      const res = await api.postEnvelope({ scope, ciphertext });
      if (!res || typeof res.id !== 'string' || !res.id) { setPhase('idle'); setErr('The envelope store gave no id.'); return; }
      envelopeId = res.id;
    } catch (e) {
      if (e instanceof AuthError) { unauthorized(); return; }
      setPhase('idle');
      setErr(`Not sent: ${why(e)}`);
      return;
    } finally {
      // The value never outlives the attempt, whatever it answered.
      setValue('');
      if (!envelopeId) inFlight.current = false;
    }
    setPhase('polling');
    const end = await pollStatus({ api, envelopeId, pollS: config.pollS, waitS: config.waitS, sleep, now: () => Date.now() });
    inFlight.current = false;
    setPhase(end);
    if (end === 'proved' && onApplied) onApplied();
  };

  const status = KEY_SHEET_TEXT[phase] || null;
  const id = `fleet-key-${target}`;
  return html`
    <div class="aisheet__scrim" onClick=${(e) => { if (e.target === e.currentTarget) close(); }}>
      <div class="aisheet aisheet--open" role="dialog" aria-modal="true" aria-label=${TITLE[target]} ref=${ref}>
        <span class="aisheet__title">${TITLE[target]}${target === 'fly' && orgName ? ` FOR ${orgName}` : ''}</span>
        <span class="aisheet__hint">${HINT[target]}</span>
        <label class="aisheet__field" for=${id}>
          <span>${target === 'fly' ? 'Fly API token' : 'Tailscale auth key'}</span>
          <input id=${id} type="password" autocomplete="off" value=${value} disabled=${busy}
            onInput=${(e) => setValue(e.currentTarget.value)} />
        </label>
        ${noOrg ? html`<p class="aisheet__hint" role="note">${KEY_SHEET_TEXT.noOrg}</p>` : null}
        ${err ? html`<p class="aisheet__status aisheet__status--error" role="status">${err}</p>`
          : status ? html`<p class=${`aisheet__status${phase === 'failed' ? ' aisheet__status--error' : ''}`} role="status">${status}</p>` : null}
        <div class="aisheet__actions">
          <button type="button" class="btn" data-action="save" disabled=${busy || noOrg || !value.trim()}
            onClick=${onSave}>SAVE</button>
          <button type="button" class="btn" onClick=${close}>CLOSE</button>
        </div>
      </div>
    </div>`;
}
