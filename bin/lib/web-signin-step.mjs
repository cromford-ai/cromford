// bin/lib/web-signin-step.mjs — the sign-in step of the web-task lane
// (BH-8226). Pure ES module: node built-ins only, no top-level side effect.
// Caller: vaultStep of bin/web-task-agent.mjs (BH-8250).
//
//   createSignIn({ site, allowed, secrets, selectors, timeoutS, maxAttempts, guard })
//     returns { signIn, attempts }.
//     One instance per agent run. site is the run's vault site (one host).
//     allowed is the run's allow-list (an array or a comma string; each entry
//     trimmed and lower-cased, empties dropped, as allowedSites in
//     worker/jobs/src/routes/web-vault.js). secrets is the run's one
//     createTypeSecret instance (bin/lib/web-secret-action.mjs), so its
//     redact set and mask list cover the sign-in. selectors overrides
//     { username, password, submit }. guard(info, act) decides whether act()
//     may type and submit (BH-11952): info is { step: 'username' | 'password',
//     field, afterName } (afterName: the name step of this sign-in just passed)
//     and act returns { outcome, terminal }, as guard must. It runs
//     before the first field, and again before the password of a two-step form.
//     The default runs act(). bin/web-task-agent.mjs passes its write gate, which
//     asks loginProof.
//
//   loginProof(page, field, hasPassword, afterName) -> Promise<string>. '' when the form
//     that owns the first element of field is a plain sign-in form, else why it is
//     not. With a password: one password field, visible, not a new-password one,
//     and at most one username field. With none: one username field. In both, no
//     other visible text field, and no change word (a delete, a payment, a new
//     account) in the form's action path or on its submit button. A form with only a
//     password must also say that it signs in (its path, a heading or its button),
//     unless afterName. Where the form
//     submits is the target gate's (below); a payment page is paymentReason's.
//
//   signIn(page) -> { outcome, terminal }. page is the Playwright subset:
//   url(), locator(sel) with count() and first(), fill(v), press(key),
//   click(), evaluate(fn), and waitForLoadState(state, { timeout }), plus
//   within(sel), optional: a promise of the same page whose locators see only the
//   form that owns the first element of sel (nothing, when it has no form). The
//   username field and the submit control come from the form of the field, so a
//   second form of the page gets no value and is not sent (BH-11952). fill gets
//   the field's name as a second argument. In order:
//     1. attempts >= cap: refused, terminal. No read, no fill.
//     2. the host gate on page.url(): https (http only on 127.0.0.1,
//        localhost or ::1), no userinfo, the host (lower-case, trailing dot
//        stripped) equals site exactly, and site is in allowed. Else refused.
//        No read, no fill, no attempt used.
//     3. a password input, else a username input. Neither: no form, no
//        attempt used. The submit target of the first field to type gets the
//        host gate too (the target gate, below). Else refused, no attempt used.
//     4. the attempt counts from here.
//     5. a username input: secrets.typeSecret('username', ...).
//     6. no password input yet (a two-step form): submit, wait, look again.
//     7. secrets.typeSecret('password', ...), then submit: click the submit
//        control, else press Enter on the password input.
//     8. waitForLoadState('load', { timeout: timeoutS * 1000 }).
//     9. no password input left on the page, and no field the password was typed
//        into (data-wt-secret, see web-secret-action.mjs): signed in. Else failed.
//    10. the host gate again on the page after the submit: a page off the run
//        site is failed, never ok.
//   The host gate also runs before each typeSecret (5, 7) and inside its fill:
//   a page that left the run site gets `refused: sign-in not allowed on <host>`
//   (before the read) or `error: secret fill failed (...)` (after it), and no
//   value is typed. The attempt stays used.
//   The target gate (BH-8226 review): the host gate on where the field's form
//   submits (the form's action, read with evaluate), before each typeSecret,
//   and on the submit control's target (its formaction, else its form's
//   action) before the click. An input with no form is gated on page.url().
//   A target off the run site gets `refused: sign-in not allowed on <host>`:
//   no value is typed into that form, and nothing is submitted to that host.
//   A non-ok type_secret outcome is returned as is, with its terminal flag.
//   Outcomes (each one through secrets.redact; none holds a value):
//     `ok: signed in (<host>)`                                     terminal false
//     `refused: sign-in not allowed on <host>`                     terminal false
//     `refused: sign-in refused (attempt cap <n>)`                 terminal true
//     `error: no sign-in form on <host>`                           terminal false
//     `error: sign-in failed (no password field after the username step)`
//     `error: sign-in failed (the sign-in form is still on the page)`
//     `error: sign-in failed (the page left <site> for <host>)`
//     `error: sign-in failed (<message, masked>)`                  a submit or wait throw
//     `error: sign-in timed out after <n>s`                        a TimeoutError
//   The errors are terminal false.
//
//   Knobs (catalog/lanes.d/_lib.web-signin.json, lib id web-signin):
//   WEB_TASK_SIGNIN_TIMEOUT_S (settings row lib.web-signin.web_task_signin_timeout_s),
//   an integer 5..120, and WEB_TASK_SIGNIN_ATTEMPTS (settings row
//   lib.web-signin.web_task_signin_attempts), an integer 1..3. The timeoutS and
//   maxAttempts options win over the env. A bad value throws
//   `web-signin: bad <ENV>`; it is never clamped.
//
//   gate, normHost and allowList are exported for the OTP step
//   (bin/lib/web-otp-step.mjs, BH-8172), so both steps use one host gate.
import { WRITE_VERBS } from './web-write-step.mjs';

// Fallback of the knob lib.web-signin.web_task_signin_timeout_s
// (WEB_TASK_SIGNIN_TIMEOUT_S): the wait for the page after a submit.
// Bounds are the registry's min and max.
const TIMEOUT_FALLBACK_S = 20;
const TIMEOUT_MIN_S = 5;
const TIMEOUT_MAX_S = 120;
// Fallback of the knob lib.web-signin.web_task_signin_attempts
// (WEB_TASK_SIGNIN_ATTEMPTS): one try, a second wrong password risks a lock.
const ATTEMPTS_FALLBACK = 1;
const ATTEMPTS_MIN = 1;
const ATTEMPTS_MAX = 3;
// Matching rules, not tunables.
const LOOPBACK = new Set(['127.0.0.1', 'localhost', '::1']);
const PASSWORD_SELECTOR = 'input[type="password"]';
const USERNAME_SELECTORS = ['input[autocomplete="username"]', 'input[type="email"]', 'input[name="username"]',
  'input[name="email"]', 'input[name="login"]'];
const SUBMIT_SELECTOR = 'button[type="submit"], input[type="submit"]';
const TYPED_PASSWORD = '[data-wt-secret="password"]';
// The words of a form that changes something: the write verbs of a click, less the
// two that a sign-in form uses itself (submit, confirm), and the words that only a
// form or its URL has.
const SIGNIN_OWN = ['submit', 'confirm'];
const CHANGE_WORDS = new RegExp(`\\b(${WRITE_VERBS.split('|').filter((w) => !SIGNIN_OWN.includes(w)).join('|')}|payments?|transfers|orders|register|create|join|invite|change|edit|close|add|enrol|enroll|generate|rotate|end( all| other)?( active)? sessions?)\\b`, 'i');

function intKnob(opt, env, fallback, min, max) {
  const raw = opt !== undefined ? String(opt) : process.env[env];
  if (raw === undefined || raw === '') return fallback;
  if (!/^[0-9]+$/.test(raw)) throw new Error(`web-signin: bad ${env}`);
  const n = Number(raw);
  if (n < min || n > max) throw new Error(`web-signin: bad ${env}`);
  return n;
}

// URL.hostname keeps the brackets of an IPv6 host; a site is written without them.
export const normHost = (h) => String(h || '').trim().toLowerCase().replace(/\.$/, '').replace(/^\[(.*)\]$/, '$1');

export function allowList(allowed) {
  const list = Array.isArray(allowed) ? allowed : String(allowed ?? '').split(',');
  return list.map((s) => String(s).trim().toLowerCase()).filter(Boolean);
}

// gate(url, site, allowed) — { host, ok }. host is for the outcome line only.
export function gate(url, site, allowed) {
  let u;
  try { u = new URL(String(url)); } catch { return { host: '(no host)', ok: false }; }
  const host = normHost(u.hostname);
  if (!host) return { host: '(no host)', ok: false };
  const schemeOk = u.protocol === 'https:' || (u.protocol === 'http:' && LOOPBACK.has(host));
  const ok = schemeOk && u.username === '' && u.password === '' && site !== '' && host === site && allowed.includes(site);
  return { host, ok };
}

// changeWord(text) — the first change word of a label or a URL path, or ''.
export function changeWord(text) {
  const m = CHANGE_WORDS.exec(String(text ?? '').replace(/([a-z0-9])([A-Z])/g, '$1 $2').replace(/[^A-Za-z0-9]+/g, ' '));
  return m ? m[0].toLowerCase() : '';
}

// formFacts(page, field) — what the form of the first element of field holds, or
// null when it has no form. Names and counts only, never a value. The form's own
// properties are read through the prototype: a field named `elements` hides them.
export function formFacts(page, field, submitSel = SUBMIT_SELECTOR) {
  return page.locator(field).first().evaluate((el, [userSels, pressSel]) => {
    const { form } = el;
    if (!form) return null;
    const all = Array.from(Object.getOwnPropertyDescriptor(HTMLFormElement.prototype, 'elements').get.call(form));
    const seen = (e) => e.getClientRects().length > 0 && getComputedStyle(e).visibility !== 'hidden';
    const quiet = ['hidden', 'submit', 'button', 'reset', 'image', 'checkbox'];
    const fields = all.filter((e) => /^(INPUT|TEXTAREA|SELECT)$/.test(e.tagName) && !quiet.includes(e.type));
    const pws = fields.filter((e) => e.type === 'password');
    const texts = fields.filter((e) => e.type !== 'password' && seen(e));
    const users = texts.filter((e) => e.matches(userSels));
    // The button that the step presses: its own selector first, in its order. With
    // no match the step presses Enter, and that is the form's default button.
    // `elements` leaves out an image button, so the buttons are read from the tree.
    const buttons = Array.from(el.getRootNode().querySelectorAll('button, input')).filter((e) => e.form === form);
    const button = buttons.find((e) => e.matches(pressSel)) || buttons.find((e) => e.type === 'submit' || e.type === 'image');
    // The headings of the form. A form with none takes the last one in front of it.
    const HEADS = 'h1, h2, h3, h4, legend, [role="heading"]';
    const own = Array.from(form.querySelectorAll(HEADS)).filter(seen);
    const front = Array.from(document.querySelectorAll(HEADS)).filter((e) => seen(e) && (e.compareDocumentPosition(form) & 4));
    const heads = (own.length ? own : front.slice(-1)).concat(Array.from(document.querySelectorAll('h1')).filter(seen));
    // What the form says that it does: a hidden method or action field, and the
    // value that the pressed button sends.
    const does = /^_?(method|action|operation|op|do|cmd|command|intent|event|task)$/i;
    const acts = all.filter((e) => e.type === 'hidden' && does.test(e.name)).map((e) => [e.name, e.value]);
    if (button && button.name && button.value) acts.push([button.name, button.value]);
    // A second box of a code (one character each) and a shown, locked field change nothing.
    const extra = texts.filter((e) => e !== el && e.maxLength !== 1 && !e.readOnly && !e.disabled);
    const url = new URL((button && button.getAttribute('formaction')) || form.getAttribute('action') || '', document.baseURI);
    const label = button ? [button.innerText, button.tagName === 'INPUT' ? button.value : '', button.alt, button.getAttribute('aria-label'), button.title] : [];
    return {
      passwords: pws.length, visible: pws.filter(seen).length,
      fresh: pws.some((e) => /new-password/i.test(e.getAttribute('autocomplete') || '')),
      users: users.length, others: texts.length - users.length, extra: extra.length,
      action: url.pathname, query: url.search, acts,
      // The route of a one-page site is in its hash (`/#/account/delete`).
      page: location.pathname + (/^#!?\//.test(location.hash) ? location.hash : ''), pageQuery: location.search,
      title: document.title, heads: heads.map((e) => e.innerText || ''), label: label.filter(Boolean).join(' '),
    };
  }, [USERNAME_SELECTORS.join(', '), submitSel]).then((f) => f && { ...f, query: queryWords(f.query), pageQuery: queryWords(f.pageQuery) });
}

// The page to go back to (?next=/account/edit) is not what the form does.
const BACK = /^(next|continue|url)$|return|redirect|callback|referr?er/i;
const queryWords = (q) => Array.from(new URLSearchParams(q)).filter(([k, v]) => !(BACK.test(k) && v.includes('/'))).map((p) => p.join(' ')).join(' ');

// pagesOf(f, at) — the facts for each address of the page. After a POST that ends in
// a redirect the browser still shows the URL it posted to: at is where it landed.
export function pagesOf(f, at) {
  try { const u = new URL(at); return [f, { ...f, page: u.pathname, pageQuery: queryWords(u.search) }]; } catch { return [f]; }
}

// accountPath(p) — a page that holds the settings of an account. An admin site signs
// in at `/admin/login/otp`.
const ACCOUNT_PATH = /\b(settings?|preferences|profile|security|account|admin)\b/i;
const LOGIN_PART = /^(log|sign)[-_]?in$/i;
export const accountPath = (p) => ACCOUNT_PATH.test(plain(p).replace(/[^A-Za-z0-9]+/g, ' ')) && !p.split('/').some((x) => LOGIN_PART.test(x));

// What a sign-in page also offers, in a heading (`Sign in or create an account`)
// and in the address that a sign-out leaves (`/login?logout=1`).
const SIGNIN_HEAD = /\b(log|sign)[ -]?in\b/i;
const OFFERS = /\b(create|register|join|sign[ -]?up)\b/gi;
const SIGNED_OUT = /(log|sign)[-_ ]?out/gi;
const plain = (s) => { try { return decodeURIComponent(s); } catch { return s; } };  // a bad escape: read it as it is

// formWord(f, login) — the first change word of anything that formFacts read, or
// ''. One reader for both proofs, so a new fact is known to both. login: the form
// is a sign-in form. `/session/create` is where one posts, so `create` in a path
// is no change there; a `Create account` button and heading are.
export function formWord(f, login = false) {
  const path = (s) => changeWord(login ? plain(s).replace(/\bcreate\b/gi, '') : plain(s));
  const head = (s) => changeWord(login && SIGNIN_HEAD.test(s) ? s.replace(OFFERS, '') : s);
  const act = ([k, v]) => (/^_?method$/i.test(k) && !/^(get|post)?$/i.test(v) ? `method ${v}`.slice(0, 20) : path(v));
  return path(f.action) || changeWord(f.query) || changeWord(f.label) || path(f.page)
    || changeWord(login ? f.pageQuery.replace(SIGNED_OUT, '') : f.pageQuery)
    || f.heads.map(head).find(Boolean) || f.acts.map(act).find(Boolean) || '';
}

// The address of a sign-in page or of where its form posts: its last part is one
// of these words. `/settings/login-and-security` is not one.
const SIGNIN_PART = /^(((log|sign)[-_]?(in|on))|auth(enticate)?|sso|sessions?)(\.[a-z]+)?$/i;
const signinPath = (p) => SIGNIN_PART.test(String(p).split('/').filter(Boolean).pop() || '');
// signinText(f) — the button, a heading or the title says `Sign in`. `Sign-in and
// security` is the name of a settings page.
const SIGNIN_SETTINGS = /\b(log|sign)[ -]?in\b[\s&+-]*(and\s+)?(security|settings?|methods?|details|history|options?|preferences)\b/gi;
export const signinText = (f) => [f.label, f.title, ...f.heads].some((t) => SIGNIN_HEAD.test(String(t ?? '').replace(SIGNIN_SETTINGS, '')));

// afterName: the same sign-in has just passed its name step, so a page with only a
// password is its second step. Every other form must show that it signs in: an
// account page also asks for the password, and `Add user` for a name and a password.
// at: where the page landed, or nothing.
export async function loginProof(page, field, hasPassword, afterName = false, at = '') {
  let f;
  try { f = await formFacts(page, field); } catch { return 'its form cannot be read'; }
  if (!f) return 'the field has no form';
  if (hasPassword) {
    if (f.passwords !== 1 || f.visible !== 1) return 'its form does not have exactly one password field';
    if (f.fresh) return 'its form sets a new password';
    if (f.users > 1) return 'its form has more than one name field';
  } else if (f.users !== 1) return 'its form does not have exactly one name field';
  if (f.others > 0) return 'its form has other fields';
  // A page that is itself about a change (/account/delete) can post to a neutral URL.
  const pages = pagesOf(f, at);
  const word = pages.map((x) => formWord(x, true)).find(Boolean);
  if (word) return `its form reads as a change (${word})`;
  // `/account/sessions` is where an account ends its sessions.
  const paths = [f.action, ...pages.map((x) => x.page)];
  return afterName || signinText(f) || (paths.some(signinPath) && !paths.some(accountPath)) ? '' : 'nothing says that its form signs in';
}

export function createSignIn({ site, allowed, secrets, selectors = {}, timeoutS, maxAttempts, guard = (info, act) => act() } = {}) {
  if (!secrets || typeof secrets.typeSecret !== 'function' || typeof secrets.redact !== 'function') {
    throw new Error('web-signin: secrets is required');
  }
  const timeout = intKnob(timeoutS, 'WEB_TASK_SIGNIN_TIMEOUT_S', TIMEOUT_FALLBACK_S, TIMEOUT_MIN_S, TIMEOUT_MAX_S);
  const cap = intKnob(maxAttempts, 'WEB_TASK_SIGNIN_ATTEMPTS', ATTEMPTS_FALLBACK, ATTEMPTS_MIN, ATTEMPTS_MAX);
  const runSite = normHost(site);
  const list = allowList(allowed);
  const pwSel = selectors.password || PASSWORD_SELECTOR;
  const userSels = selectors.username ? [selectors.username] : USERNAME_SELECTORS;
  const submitSel = selectors.submit || SUBMIT_SELECTOR;
  let attempts = 0;

  const out = (outcome, terminal = false) => ({ outcome: secrets.redact(outcome), terminal });
  const msg = (e) => String(e && e.message !== undefined ? e.message : e).replace(/\s+/g, ' ').trim();

  const within = async (page, sel) => (typeof page.within === 'function' ? page.within(sel) : page);
  async function find(page, sels) {
    for (const s of sels) if (await page.locator(s).count() > 0) return s;
    return null;
  }
  // target(page, sel) — the host gate on where the element's form submits.
  // A button's formaction wins over its form's action, as in the browser.
  async function target(page, sel) {
    const t = await page.locator(sel).first().evaluate((el) => {
      const fa = el.getAttribute && el.getAttribute('formaction');
      if (fa) return el.formAction;
      if (!el.form) return '';
      // A field named `action` hides the property of the form.
      const to = el.form.action;
      return typeof to === 'string' ? to : new URL(el.form.getAttribute('action') || '', document.baseURI).href;
    });
    return gate(t || page.url(), runSite, list);
  }
  const refusedOn = (g) => ({ outcome: `refused: sign-in not allowed on ${g.host}`, terminal: false });
  // submit(...) — null, or a refused outcome when the submit control posts
  // off the run site (then nothing is clicked).
  async function submit(page, fieldSel) {
    const own = await within(page, fieldSel);
    if (await own.locator(submitSel).count() > 0) {
      const t = await target(own, submitSel);
      if (!t.ok) return refusedOn(t);
      await own.locator(submitSel).first().click();
    } else await page.locator(fieldSel).first().press('Enter');
    await page.waitForLoadState('load', { timeout: timeout * 1000 });
    return null;
  }
  // typed(field, sel, page) — the host gate runs again before each secret, and
  // once more inside fill, after the vault read, so a page that moved off the
  // run site (a two-step submit, a JS redirect) never gets a value typed.
  async function typed(field, sel, page) {
    const g = gate(page.url(), runSite, list);
    if (!g.ok) return refusedOn(g);
    const t = await target(page, sel);
    if (!t.ok) return refusedOn(t);
    return secrets.typeSecret(field, (v) => {
      const g2 = gate(page.url(), runSite, list);
      if (!g2.ok) throw new Error(`sign-in not allowed on ${g2.host}`);
      return page.locator(sel).first().fill(v, field);
    }, sel);
  }

  async function signIn(page) {
    if (attempts >= cap) return out(`refused: sign-in refused (attempt cap ${cap})`, true);
    const g = gate(page.url(), runSite, list);
    if (!g.ok) return out(`refused: sign-in not allowed on ${g.host}`);
    const pw = await find(page, [pwSel]);
    const own = pw ? await within(page, pw) : page;
    const user = await find(own, userSels);
    if (!pw && !user) return out(`error: no sign-in form on ${g.host}`);
    const t = await target(user ? own : page, user || pw);
    if (!t.ok) return out(refusedOn(t).outcome);
    return guard({ step: pw ? 'password' : 'username', field: pw || user }, async () => {
      attempts += 1;
      return attempt(page, own, user, pw);
    });
  }

  async function attempt(page, own, user, pw) {
    try {
      if (user) {
        const r = await typed('username', user, own);
        if (!r.outcome.startsWith('ok:')) return out(r.outcome, r.terminal);
      }
      if (pw) return await finishWith(page, pw);
      const sr = await submit(page, user);
      if (sr) return out(sr.outcome, sr.terminal);
      const next = await find(page, [pwSel]);
      if (!next) return out('error: sign-in failed (no password field after the username step)');
      return await guard({ step: 'password', field: next, afterName: true }, () => finishWith(page, next));
    } catch (e) { return failed(e); }
  }

  function failed(e) {
    if (e && e.name === 'TimeoutError') return out(`error: sign-in timed out after ${timeout}s`);
    return out(`error: sign-in failed (${msg(e)})`);
  }

  // finishWith(page, pw) — the password, the submit, and what the page then shows.
  async function finishWith(page, pw) {
    try {
      const r = await typed('password', pw, page);
      if (!r.outcome.startsWith('ok:')) return out(r.outcome, r.terminal);
      const sr = await submit(page, pw);
      if (sr) return out(sr.outcome, sr.terminal);
    } catch (e) { return failed(e); }
    if (await page.locator(pwSel).count() > 0 || await page.locator(TYPED_PASSWORD).count() > 0) return out('error: sign-in failed (the sign-in form is still on the page)');
    const after = gate(page.url(), runSite, list);
    if (!after.ok) return out(`error: sign-in failed (the page left ${runSite} for ${after.host})`);
    return out(`ok: signed in (${after.host})`);
  }

  return { signIn, attempts: () => attempts };
}
