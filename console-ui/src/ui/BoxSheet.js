// owner: BH-8266
// The box sheet: put one project on the Fly builder pool (`fly`) or give it a
// dedicated Fly box (`dedicated`). It files a run whose only station is box
// (api-fly.js provisionBox). Project Ready opens it with a project; the fleet
// Machines page opens it with no project, so it shows a project picker.
//
// Reads on open, in parallel: api.flySettings() only when no `fly` prop,
// api.projects() only when no `project` prop. No native dialog: the sheet is
// the AI account sheet's bottom sheet (.aisheet, ai-accounts.css), with its
// focus and Escape handling (useSheetFocus).
//
// Dedup before the spend: the run POST carries an Idempotency-Key from a
// per-sheet map (same inputs, same key; the makeStarter rule), and a click
// while a POST is out sends nothing. The worker refuses a second box-only run
// for a project with one in flight (409 run_in_flight).
//
// The optional per-project Tailscale key leaves the page only as an envelope
// (scope fleet:tailscale:<project>), sent before the run POST. If it fails, no
// run is filed. The key is cleared from state on every exit.

import { useRef, useState } from 'preact/hooks';
import { html, Link, navigate } from '../router.js';
import { api as realApi, AuthError } from '../api.js';
import { useApi } from '../lib/hooks.js';
import { Skeleton } from './primitives.js';
import { useSheetFocus } from '../screens/AiAccountSheet.js';
import { loadSheetConfig } from '../lib/ai-accounts.js';
import { sealSecret } from '../lib/envelope.js';
import { provisionBox } from '../api-fly.js';
import { boxRunInputs, provisionGate, tailscaleScope } from '../lib/fly-settings.js';
import { parseSlug } from '../lib/onboard.js';

const unauthorized = () => window.dispatchEvent(new CustomEvent('dash:unauthorized'));
const setupHref = (p, id) => `/projects/${encodeURIComponent(p)}/setup/${encodeURIComponent(id)}`;
const projectRows = (res) => (res && Array.isArray(res.projects) ? res.projects : Array.isArray(res) ? res : [])
  .filter((r) => r && typeof r.project === 'string' && r.project);

const TITLE = { fly: 'FLY BUILDER POOL', dedicated: 'DEDICATED BOX AND TAILSCALE' };
const HINT = {
  fly: 'Builds for this project run on the shared Fly builder pool.',
  dedicated: 'A Fly machine for this project only. It joins the tailnet when Tailscale is on.'
};

// BoxSheet({kind, project?, repo?, fly?, api?, seal?, uuid?, onDone}).
// onDone({status:'filed', id, project}) after a run is filed (the page then
// moves to its setup line), or onDone({status:'closed'}).
export function BoxSheet({ kind, project = null, repo = null, fly = null, api = realApi, seal = sealSecret,
  uuid = () => crypto.randomUUID(), onDone }) {
  const flyQ = useApi(() => (fly ? Promise.resolve(fly) : api.flySettings()), []);
  const projQ = useApi(() => (project ? Promise.resolve(null) : api.projects()), []);
  const [pick, setPick] = useState('');
  const [tailscale, setTailscale] = useState(true);
  const [tsKey, setTsKey] = useState('');
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState(null);
  const inFlight = useRef(false);
  const keys = useRef(new Map());
  const ref = useRef(null);
  const close = () => { setTsKey(''); if (onDone) onDone({ status: 'closed' }); };
  useSheetFocus(true, ref, close);

  const rows = project ? [] : projectRows(projQ.data);
  const p = project || pick;
  const row = project ? null : rows.find((r) => r.project === pick);
  const slug = parseSlug(project ? repo : (row && row.repo));
  const r = slug ? slug.slug : null;
  const flyData = flyQ.data || {};
  const loading = (flyQ.loading && !flyQ.data) || (!project && projQ.loading && !projQ.data);

  let gate = provisionGate({ ...flyData, path: kind, tailscale });
  if (gate.enabled && !p) gate = { enabled: false, reason: 'Pick a project first.' };
  else if (gate.enabled && !r) gate = { enabled: false, reason: `No repo is known for ${p}.` };
  const label = kind === 'fly' ? `Put ${p || 'the project'} on the Fly pool` : 'Provision a dedicated box';

  // The Tailscale key as an envelope. true when there is no key or it was
  // stored; false (and the error shown) when no run may be filed.
  const sendKey = async (key) => {
    if (!key) return true;
    const config = await loadSheetConfig(api);
    if (!config.publicKey) { setErr({ text: 'The hub key is not set yet, so nothing was sent.' }); return false; }
    const scope = tailscaleScope(p);
    if (!scope) { setErr({ text: 'The Tailscale key was not sent: the project name is not valid.' }); return false; }
    let ciphertext;
    try { ciphertext = await seal(config.publicKey, key); } catch (e) {
      setErr({ text: `The Tailscale key was not sent: it could not be sealed (${e.message}). No run was filed.` });
      return false;
    }
    try { await api.postEnvelope({ scope, ciphertext }); } catch (e) {
      if (e instanceof AuthError) throw e;
      setErr({ text: `The Tailscale key was not sent: the envelope store refused it (${e.message}). No run was filed.` });
      return false;
    }
    return true;
  };

  const onProvision = async () => {
    if (inFlight.current || !gate.enabled) return;
    inFlight.current = true;
    setBusy(true);
    setErr(null);
    const key = kind === 'dedicated' && tailscale ? tsKey.trim() : '';
    try {
      if (!(await sendKey(key))) return;
      const form = { project: p, repo: r, path: kind, tailscale };
      const id = JSON.stringify(boxRunInputs(form));
      if (!keys.current.has(id)) keys.current.set(id, uuid());
      const res = await provisionBox(api, form, keys.current.get(id));
      if (!res || typeof res.id !== 'string' || !res.id) { setErr({ text: 'The setup service gave no run id.' }); return; }
      navigate(setupHref(p, res.id));
      if (onDone) onDone({ status: 'filed', id: res.id, project: p });
    } catch (e) {
      if (e instanceof AuthError) { unauthorized(); return; }
      if (e && e.status === 409 && e.body && e.body.error === 'run_in_flight' && typeof e.body.id === 'string') {
        setErr({ text: `A setup run for ${p} is already going.`, href: setupHref(p, e.body.id), link: 'Open its setup line' });
      } else if (e && e.status === 400 && e.body && typeof e.body.field === 'string') {
        setErr({ text: `The setup service refused the ${e.body.field} field.` });
      } else {
        setErr({ text: `Could not file the run: ${e && e.message ? e.message : String(e)}` });
      }
    } finally {
      inFlight.current = false;
      setTsKey('');
      setBusy(false);
    }
  };

  return html`
    <div class="aisheet__scrim" onClick=${(e) => { if (e.target === e.currentTarget) close(); }}>
      <div class="aisheet aisheet--open" role="dialog" aria-modal="true" aria-label=${TITLE[kind]} ref=${ref}>
        <span class="aisheet__title">${TITLE[kind]}${project ? ` FOR ${project}` : ''}</span>
        <span class="aisheet__hint">${HINT[kind]}</span>
        ${loading ? html`<${Skeleton} rows=${3} />` : html`
          ${project ? null : html`
            <label class="aisheet__field" for="box-sheet-project"><span>PROJECT</span>
              ${projQ.error ? html`<span class="knob__note knob__note--bad">could not read the projects: ${String(projQ.error.message || projQ.error)}</span>`
                : html`<select id="box-sheet-project" value=${pick} disabled=${busy} onChange=${(e) => setPick(e.currentTarget.value)}>
                  <option value="">choose a project</option>
                  ${rows.map((x) => html`<option key=${x.project} value=${x.project}>${x.project}</option>`)}
                </select>`}
            </label>`}
          ${kind === 'dedicated' ? html`
            <label class="aisheet__field" for="box-sheet-tailscale">
              <input type="checkbox" id="box-sheet-tailscale" checked=${tailscale} disabled=${busy}
                onChange=${(e) => setTailscale(e.currentTarget.checked === true)} />
              <span>Join the tailnet (Tailscale)</span>
            </label>
            ${tailscale ? html`<label class="aisheet__field" for="box-sheet-ts-key">
              <span>Tailscale auth key for this project (optional)</span>
              <input id="box-sheet-ts-key" type="password" autocomplete="off" value=${tsKey} disabled=${busy}
                onInput=${(e) => setTsKey(e.currentTarget.value)} />
            </label>` : null}` : null}
          ${gate.enabled ? null : html`<p class="aisheet__hint" role="note">${gate.reason}${gate.href
            ? html` <${Link} to=${gate.href}>Open the setting<//>` : null}</p>`}`}
        ${err ? html`<p class="aisheet__status aisheet__status--error" role="status">${err.text}${err.href
          ? html` <${Link} to=${err.href}>${err.link}<//>` : null}</p>` : null}
        <div class="aisheet__actions">
          <button type="button" class="btn" data-action="provision" disabled=${loading || busy || !gate.enabled}
            onClick=${onProvision}>${label}</button>
          <button type="button" class="btn" onClick=${close}>CLOSE</button>
        </div>
      </div>
    </div>`;
}
