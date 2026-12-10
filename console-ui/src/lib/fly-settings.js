// The Fly and Tailscale settings rows the fleet Machines page reads
// (BH-7978). Pure: no api import, so Onboard and ProjectReady can reuse the
// gate copy and a test can drive it with seeded rows.
//
// The hub writes `fly.token_present` and `tailscale.key_present` after it
// consumed a token envelope (BH-7939.2). A flag is set only when its value,
// trimmed, is exactly '1'. Any other value, or no row, is "not added".

export const FLY_GATE_TEXT = 'Add your Fly API token first';
export const FLY_TOKEN_HREF = '/settings/fleet/machines#fly-token';

// A Fly org slug: lower-case letters, digits and '-', 1 to 63 chars, the first
// a letter or digit. A format check, not a knob.
const FLY_ORG_RE = /^[a-z0-9][a-z0-9-]{0,62}$/;
const FLY_ORG_RULE = 'Use 1 to 63 lower-case letters, digits and -, starting with a letter or digit.';

// The api.settings() answer is an array of rows or { settings: [rows] }.
// boxImage (BH-8266) is the trimmed `onboard.box_image` row: the dedicated box
// station fails "no box image set" without it.
export function flySettingsFrom(res) {
  const rows = Array.isArray(res) ? res : (res && Array.isArray(res.settings) ? res.settings : []);
  const val = (k) => { const r = rows.find((x) => x && x.key === k); return r ? r.value : undefined; };
  const isOne = (v) => String(v ?? '').trim() === '1';
  return {
    org: String(val('fly.org') ?? '').trim(),
    tokenPresent: isOne(val('fly.token_present')),
    tailscalePresent: isOne(val('tailscale.key_present')),
    boxImage: String(val('onboard.box_image') ?? '').trim()
  };
}

export function checkFlyOrg(raw) {
  const value = String(raw ?? '').trim();
  if (!FLY_ORG_RE.test(value)) return { ok: false, message: FLY_ORG_RULE };
  return { ok: true, value };
}

// Every Fly control asks this: with no token it is disabled and says why.
export function flyGate({ tokenPresent } = {}) {
  return tokenPresent === true
    ? { enabled: true }
    : { enabled: false, reason: FLY_GATE_TEXT, href: FLY_TOKEN_HREF };
}

// ---- BH-8266: the box choices, the envelope scopes and the box-only run ----

export const TAILSCALE_OFF_TEXT = 'Tailscale off needs a box you already have. This form cannot name one yet.';
export const BOX_IMAGE_TEXT = 'Set the box image first';
export const BOX_IMAGE_HREF = '/config/setting/onboard.box_image';

// The worker's project rule (worker/jobs/src/routes/onboarding.js FIELDS). A
// format check, not a knob.
const PROJECT_RE = /^[a-z0-9][a-z0-9-]{0,39}$/;

// The envelope scope of the Fly API token (bin/lib/envelope-fleet.sh).
export const FLY_SCOPE = (org) => `fleet:fly:${org}`;
// The fleet Tailscale key, and one project's key. null when the project fails
// the worker's rule, so a bad name never reaches the envelope POST.
export const TAILSCALE_FLEET_SCOPE = 'fleet:tailscale';
export function tailscaleScope(project) {
  const p = String(project ?? '').trim();
  return PROJECT_RE.test(p) ? `${TAILSCALE_FLEET_SCOPE}:${p}` : null;
}

// The inputs of a run whose only station is box. tailscale goes only with a
// dedicated box: the pool path does not read it.
export function boxRunInputs({ project, repo, path, tailscale } = {}) {
  const inputs = { project, repo, box: path, stations: 'box' };
  if (path === 'dedicated') inputs.tailscale = tailscale === false ? 'off' : 'on';
  return inputs;
}

// The three box options of Onboard step 1 Advanced. Shared is always on;
// dedicated and the Fly pool need the Fly token.
const BOX_OPTIONS = [
  { id: 'shared', label: 'Shared', hint: 'Builds run on the fleet boxes.' },
  { id: 'dedicated', label: 'Dedicated', hint: 'A Fly machine for this project only.' },
  { id: 'fly', label: 'Fly pool', hint: 'Builds run on the shared Fly builder pool.' }
];
export function boxChoices({ tokenPresent } = {}) {
  const gate = flyGate({ tokenPresent });
  return BOX_OPTIONS.map((o) => (o.id === 'shared' || gate.enabled
    ? { ...o, disabled: false }
    : { ...o, disabled: true, reason: gate.reason, href: gate.href }));
}

// The Provision / Start gate of a box path. Reasons in order: no token,
// Tailscale off on dedicated, no box image on dedicated. The pool path reads
// neither Tailscale nor the box image.
export function provisionGate({ tokenPresent, boxImage, path, tailscale } = {}) {
  const gate = flyGate({ tokenPresent });
  if (!gate.enabled) return gate;
  if (path === 'dedicated') {
    if (tailscale === false) return { enabled: false, reason: TAILSCALE_OFF_TEXT };
    if (!String(boxImage ?? '').trim()) return { enabled: false, reason: BOX_IMAGE_TEXT, href: BOX_IMAGE_HREF };
  }
  return { enabled: true };
}
