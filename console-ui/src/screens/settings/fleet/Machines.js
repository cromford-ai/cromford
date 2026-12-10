import { html } from '../../../router.js';
import { useState, useEffect } from 'preact/hooks';
import { api } from '../../../api.js';
import { useApi } from '../../../lib/hooks.js';
import { Section, Skeleton, ErrorBox } from '../../../ui/primitives.js';
import { PageHeadline } from '../../../ui/line.js';
import { checkFlyOrg, flyGate } from '../../../lib/fly-settings.js';
import { saveFlyOrg } from '../../../api-fly.js';
import { FleetKeySheet } from '../../../ui/FleetKeySheet.js';
import { BoxSheet } from '../../../ui/BoxSheet.js';
import { sealSecret } from '../../../lib/envelope.js';

// The fleet Machines page (BH-7978, BH-8266; /settings/fleet/machines): the
// Fly org, the Fly API token, the fleet Tailscale key and the Provision a box
// action. The page reads only the two *_present flags, never a token value.
//
// ADD / REPLACE opens the key sheet (ui/FleetKeySheet.js): the key leaves the
// page only as an envelope, scope fleet:fly:<org> or fleet:tailscale. The Fly
// token needs a saved org (its scope names it). When the hub applied the key,
// the page reads the settings again, so the row says "added".
//
// PROVISION A BOX is enabled only with the Fly token. It opens the box sheet
// (ui/BoxSheet.js) for a dedicated box, with a project picker; the sheet
// applies the box-image and Tailscale gates and files the box-only run.

// ONE read on mount: the settings rows, through the Fly seam (api-fly.js).
// The sheets read only when they open.
export function FleetMachinesScreen({ seal = sealSecret } = {}) {
  const res = useApi(() => api.flySettings(), []);
  const onSaveOrg = (value) => saveFlyOrg(api, value);
  return html`<${FleetMachinesView} fly=${res.data} error=${res.error}
    onRetry=${res.reload} onSaveOrg=${onSaveOrg} seal=${seal}/>`;
}

// fly: the flySettingsFrom shape ({org, tokenPresent, tailscalePresent, boxImage}).
export function FleetMachinesView({ fly, error, onRetry, onSaveOrg, seal = sealSecret }) {
  // The open sheet: null, 'fly', 'tailscale' or 'provision'.
  const [sheet, setSheet] = useState(null);
  const close = () => setSheet(null);
  let body;
  if (error && !fly) body = html`<${ErrorBox} error=${error} onRetry=${onRetry}/>`;
  else if (!fly) body = html`<${Skeleton} rows=${3}/>`;
  else {
    const s = fly;
    body = html`
      <${Section} title="FLY">
        <${OrgField} org=${s.org} onSave=${onSaveOrg} onSaved=${onRetry}/>
        <${KeyRow} id="fly-token" label="Fly API token" present=${s.tokenPresent}
          blocked=${s.org ? null : 'Save the Fly org first'} onOpen=${() => setSheet('fly')}/>
      <//>
      <${Section} title="TAILSCALE">
        <${KeyRow} id="tailscale-key" label="Tailscale key" present=${s.tailscalePresent}
          onOpen=${() => setSheet('tailscale')}/>
      <//>
      <${Section} title="BOXES">
        <${Provision} gate=${flyGate(s)} onOpen=${() => setSheet('provision')}/>
      <//>
      ${sheet === 'fly' || sheet === 'tailscale' ? html`
        <${FleetKeySheet} target=${sheet} org=${s.org} api=${api} seal=${seal}
          onClose=${close} onApplied=${onRetry}/>` : null}
      ${sheet === 'provision' ? html`
        <${BoxSheet} kind="dedicated" fly=${s} api=${api} seal=${seal} onDone=${close}/>` : null}`;
  }
  return html`
    <div class="page">
      <${PageHeadline} chip="Settings" line1="Machines and Tailscale." line2="Fly org, Fly API token, fleet Tailscale key."/>
      ${body}
    </div>`;
}

function OrgField({ org, onSave, onSaved }) {
  const [draft, setDraft] = useState(org);
  const [status, setStatus] = useState({ tone: '', text: '' });
  // A reload that changed the stored org wins over a stale draft.
  useEffect(() => { setDraft(org); }, [org]);
  const save = async () => {
    const check = checkFlyOrg(draft);
    if (!check.ok) { setStatus({ tone: 'bad', text: check.message }); return; }
    setStatus({ tone: '', text: 'saving…' });
    try {
      await onSave(check.value);
      setStatus({ tone: '', text: 'saved' });
      if (onSaved) onSaved();
    } catch (e) {
      setStatus({ tone: 'bad', text: `could not save — ${e && e.message ? e.message : String(e)}` });
    }
  };
  return html`
    <div style="display:flex;flex-direction:column;gap:6px;margin-bottom:12px">
      <label for="fly-org">Fly org</label>
      <span class="knob">
        <input id="fly-org" name="fly-org" class=${status.tone === 'bad' ? 'knob__input knob__input--bad' : 'knob__input'}
          style="width:100%" type="text" value=${draft} placeholder="your-fly-org" autocomplete="off" spellcheck="false"
          maxlength="63" aria-describedby="fly-org-status" aria-invalid=${status.tone === 'bad' ? 'true' : 'false'}
          onInput=${(e) => setDraft(e.target.value)}
          onKeyDown=${(e) => { if (e.key === 'Enter') save(); }}/>
        <button type="button" class="btn btn--sm" disabled=${status.text === 'saving…'} onClick=${save}>SAVE</button>
      </span>
      <span id="fly-org-status" role="status" class=${status.tone === 'bad' ? 'knob__note knob__note--bad' : 'knob__note'}>${status.text}</span>
    </div>`;
}

// blocked: the reason the key cannot be added yet (the button is disabled).
function KeyRow({ id, label, present, blocked = null, onOpen }) {
  const noteId = `${id}-note`;
  return html`
    <div id=${id} style="display:flex;flex-wrap:wrap;align-items:center;gap:8px;margin-bottom:8px">
      <span>${label}</span>
      ${present
        ? html`<span class="tag tag--green">added</span>`
        : html`<span class="tag tag--warn">not added</span>`}
      <button type="button" class="btn btn--sm" disabled=${Boolean(blocked)}
        aria-describedby=${blocked ? noteId : undefined}
        onClick=${() => { if (!blocked) onOpen(); }}>${present ? 'REPLACE' : 'ADD'}</button>
      ${blocked ? html`<span id=${noteId} class="knob__note">${blocked}</span>` : null}
    </div>`;
}

// With no token the reason is the Fly gate and links to the token row on this
// page (a plain anchor, so it scrolls). With the token it opens the box sheet.
function Provision({ gate, onOpen }) {
  return html`
    <div style="display:flex;flex-wrap:wrap;align-items:center;gap:8px">
      <button type="button" class="btn" disabled=${!gate.enabled}
        aria-describedby=${gate.enabled ? undefined : 'provision-reason'}
        onClick=${() => { if (gate.enabled) onOpen(); }}>PROVISION A BOX</button>
      ${gate.enabled
        ? html`<span class="knob__note">A dedicated Fly box for one project. Pick the project in the next step.</span>`
        : html`<span id="provision-reason" class="knob__note">${gate.reason}. <a href=${gate.href}>Go to the Fly API token</a></span>`}
    </div>`;
}
