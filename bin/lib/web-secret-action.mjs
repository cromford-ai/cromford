// bin/lib/web-secret-action.mjs — the type_secret(field) tool action of the
// web-task lane (BH-7891). Pure ES module: node built-ins only, no top-level
// side effect. Caller: bin/web-task-agent.mjs (BH-8250). It runs every record
// through redact() and takes every screenshot through its shoot(), which uses
// screenshotOptions() and createSecretFields().
//
//   createTypeSecret({ project, site, valueFor })
//     returns { typeSecret, redact, maskSelectors, holds }.
//     One instance per agent run. project and site are fixed here; the model
//     names only the field. The value goes to fill(value) (the page input),
//     and only there. The outcome string goes to the model; it never holds
//     the value.
//
//   typeSecret(field, fill, selector?) -> { outcome, terminal }, in order:
//     1. field must match the vault worker's FIELD_RE
//        (worker/jobs/src/routes/web-vault.js). No read.
//     2. a field that starts with totp_ is refused: a TOTP seed reaches a
//        page only as a code, through type_otp (bin/lib/web-otp-action.mjs).
//     3. valueFor(field) reads the value; it must be a non-empty string.
//     4. the value joins the run's redact set, then await fill(value).
//     5. on success, a non-empty selector joins the mask list.
//   Outcomes:
//     `ok: secret typed (<field>)`                      terminal false
//     `refused: bad field`                              terminal false, no read
//     `refused: field not allowed (use type_otp)`       terminal false, no read
//     `error: secret unavailable (<provider line>)`     terminal true, no fill
//     `error: secret fill failed (<message, masked>)`   terminal false
//
//   redact(text): every value typed in this run, longest first, replaced by
//   [secret]. Any length is redacted: a mangled log is cheaper than a leak.
//   holds(text): the names of the fields whose typed value is in text, [] for none.
//   maskSelectors(): input[type="password"] always, then each recorded
//   selector, deduped, in insert order.
//
//   screenshotOptions(page, secrets, base): { ...base, mask } with mask =
//   base.mask (kept) plus page.locator(s) for each of secrets.maskSelectors().
//   That is Playwright's page.screenshot({ mask }) option.
//
//   createSecretFields({ holds }) -> { hold, masks, exposed, clear } (BH-11952).
//     The fields of one run that a secret was typed into. A selector is not enough
//     for a mask: a show-password button makes the field a text field.
//     hold(handle, name)  marks the field with data-wt-secret="<name>" and keeps
//                         the element handle. Call it before the value is typed.
//     masks(page)         the locators to mask: every password field and every
//                         marked field, in every frame. It sets each mark again
//                         first, so a page that removed one gains nothing.
//     exposed(page)       true when a visible field that is not masked, or the page
//                         text, holds a typed value, in any frame. The values are
//                         read into this process and compared here with holds(text):
//                         no secret goes into a page. A field that holds the
//                         username only is marked, and so masked: a profile page
//                         shows it, and it is not the secret of the pair. It throws
//                         when a frame cannot be read; the caller takes no shot then.
//     clear()             empties every kept field, when a step ends without success.
//
//   Default valueFor: runs wv_read of bin/lib/web-vault.sh beside this file
//   through bash (argv: the lib path, project, site, field; never a value).
//   stdout is captured, never echoed; a failure throws its first stderr line.
import { execFile } from 'node:child_process';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = dirname(fileURLToPath(import.meta.url));
const WV_LIB = join(HERE, 'web-vault.sh');
// The vault worker's own field rule (worker/jobs/src/routes/web-vault.js), not a tunable.
const FIELD_RE = /^[a-z0-9_.-]{1,64}$/;
const PASSWORD_SELECTOR = 'input[type="password"]';
const REDACTED = '[secret]';
const MARK = 'data-wt-secret';
const MASKED = `${PASSWORD_SELECTOR}, [${MARK}]`;
const FIELDS = 'input:not([type="hidden"]), textarea, select, [contenteditable]';

// wv(project, site, field) — stdout of wv_read, or a throw with its first
// stderr line. The child's output is captured, never echoed.
function wv(project, site, field) {
  return new Promise((resolve, reject) => {
    execFile('bash', ['-c', '. "$1" || exit 9; wv_read "$2" "$3" "$4"', 'web-secret', WV_LIB, project, site, field],
      { maxBuffer: 1 << 16 }, (err, stdout, stderr) => {
        if (!err) return resolve(stdout);
        const line = String(stderr).split('\n').find((l) => l.trim() !== '');
        reject(new Error(line || 'web-secret: wv_read failed'));
      });
  });
}

export function createTypeSecret({ project, site, valueFor } = {}) {
  const getValue = valueFor || ((field) => wv(project, site, field));
  const values = new Map(); // value -> the field it was typed for
  const selectors = [PASSWORD_SELECTOR];

  function redact(text) {
    let s = String(text);
    for (const v of [...values.keys()].sort((a, b) => b.length - a.length)) s = s.split(v).join(REDACTED);
    return s;
  }
  // mask(e) — an error message on one line, every typed value redacted.
  const mask = (e) => redact(e && e.message !== undefined ? e.message : e).replace(/\s+/g, ' ').trim();

  async function typeSecret(field, fill, selector) {
    if (typeof field !== 'string' || !FIELD_RE.test(field)) return { outcome: 'refused: bad field', terminal: false };
    if (field.startsWith('totp_')) return { outcome: 'refused: field not allowed (use type_otp)', terminal: false };
    let value;
    try { value = await getValue(field); } catch (e) {
      return { outcome: `error: secret unavailable (${mask(e)})`, terminal: true };
    }
    if (typeof value !== 'string' || value === '') {
      value = undefined;
      return { outcome: 'error: secret unavailable (web-secret: the provider gave no value)', terminal: true };
    }
    // One value for both fields is a password, not a username.
    if (field !== 'username' || !values.has(value)) values.set(value, field);
    try {
      await fill(value);
    } catch (e) {
      value = undefined;
      return { outcome: `error: secret fill failed (${mask(e)})`, terminal: false };
    }
    value = undefined;
    if (typeof selector === 'string' && selector !== '' && !selectors.includes(selector)) selectors.push(selector);
    return { outcome: `ok: secret typed (${field})`, terminal: false };
  }

  const holds = (text) => [...values].filter(([v]) => String(text).includes(v)).map(([, field]) => field);

  return { typeSecret, redact, maskSelectors: () => [...selectors], holds };
}

export function createSecretFields({ holds }) {
  let kept = [];
  // each(fn) — fn on every kept field. A field whose page is gone is dropped.
  async function each(fn) {
    const live = [];
    for (const f of kept) {
      try { await f.handle.evaluate(fn, { mark: MARK, name: f.name }); live.push(f); } catch { /* the element is gone */ }
    }
    kept = live;
  }
  const mark = (e, o) => e.setAttribute(o.mark, o.name);

  async function hold(handle, name) {
    await handle.evaluate(mark, { mark: MARK, name });
    kept.push({ handle, name });
  }

  async function masks(page) {
    await each(mark);
    return page.frames().map((f) => f.locator(MASKED));
  }

  async function exposedIn(frame) {
    const fields = frame.locator(FIELDS);
    const list = await fields.evaluateAll((els, masked) => els.map((e) => ({
      value: e.getClientRects().length === 0 || e.matches(masked) ? '' : String(e.value ?? e.innerText ?? ''),
    })), MASKED);
    for (let i = 0; i < list.length; i += 1) {
      const names = holds(list[i].value);
      if (names.some((n) => n !== 'username')) return true;
      if (names.length > 0) await fields.nth(i).evaluate(mark, { mark: MARK, name: 'username' });
    }
    const text = await frame.evaluate(() => (document.body && document.body.innerText) || '');
    return holds(text).some((n) => n !== 'username');
  }

  async function exposed(page) {
    await each(mark);
    for (const f of page.frames()) {
      try { if (await exposedIn(f)) return true; } catch (e) { if (!f.isDetached()) throw e; }
    }
    return false;
  }

  // The native setter: a page script that wraps `value` cannot keep the text.
  const clear = () => each((e) => {
    const proto = e instanceof HTMLTextAreaElement ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
    Object.getOwnPropertyDescriptor(proto, 'value').set.call(e, '');
    e.dispatchEvent(new Event('input', { bubbles: true }));
  });

  return { hold, masks, exposed, clear };
}

export function screenshotOptions(page, secrets, base = {}) {
  const kept = Array.isArray(base.mask) ? base.mask : [];
  return { ...base, mask: [...kept, ...secrets.maskSelectors().map((s) => page.locator(s))] };
}
