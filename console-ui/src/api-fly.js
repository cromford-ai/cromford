// owner: BH-7939.4
// The Fly calls of the console `api` object. api.js spreads this factory, so
// the Fly calls live here without editing api.js. BH-8266 adds the settings
// read, the fly.org write and the Provision a box call.
//
// flyApi: the read, spread into `api` as api.flySettings() (GET the coord
// settings rows -> flySettingsFrom). The factory gets no PUT or keyed POST
// helper, so the two writes are plain functions that take the `api` object:
//   saveFlyOrg(api, raw)            one PUT of the `fly.org` settings row.
//   provisionBox(api, inputs, key)  one keyed POST of a run whose only station
//                                   is box (path dedicated or fly).
import { flySettingsFrom, checkFlyOrg, boxRunInputs } from './lib/fly-settings.js';

export const flyApi = ({ get, coordPath }) => ({
  flySettings: () => get(coordPath('/api/settings')).then(flySettingsFrom)
});

// A bad slug throws the rule text and sends nothing.
export function saveFlyOrg(api, raw) {
  const c = checkFlyOrg(raw);
  if (!c.ok) return Promise.reject(new Error(c.message));
  return api.setCoordSetting({ key: 'fly.org', value: c.value, reason: 'fleet machines page: fly org' });
}

// `key` is the form's Idempotency-Key: a double click or a retry is one run.
export function provisionBox(api, { project, repo, path, tailscale } = {}, key) {
  return api.onboardRun(boxRunInputs({ project, repo, path, tailscale }), key);
}
