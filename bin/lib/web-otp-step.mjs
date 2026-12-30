// bin/lib/web-otp-step.mjs — the OTP step of the web-task lane (BH-8172):
// the page half of the type_otp() tool action. Pure ES module: node built-ins
// only, no top-level side effect. Caller: vaultStep of bin/web-task-agent.mjs
// (BH-8250), which also decides when a code may be typed (after a sign_in only).
//
//   createOtpStep({ site, allowed, otp, selectors, timeoutS, guard })
//     returns { passOtp, attempts }.
//     One instance per agent run. site and allowed are as in createSignIn
//     (bin/lib/web-signin-step.mjs), and the host gate is its gate. otp is the
//     run's one createTypeOtp instance (bin/lib/web-otp-action.mjs): it makes
//     the code at typing time, waits for the next window on a retry, and
//     holds the attempt cap. selectors overrides { otp, submit }. guard(info, act)
//     is as in createSignIn, with info { step: 'otp', field }. It runs before the
//     code is made. The agent asks codeProof.
//
//   codeProof(page, field, at, signedAt) -> Promise<string>. '' unless the form of the
//     code field reads as a change (/2fa/disable), then why (BH-11952). signedAt: the
//     pagePath where the last sign_in ended. Only there is `/2fa` or `/verify` alone
//     the second step of a sign-in.
//
//   passOtp(page) -> { outcome, terminal }. One call is one attempt; after a
//   not-accepted answer the caller calls it again. page is the Playwright
//   subset createSignIn uses. In order:
//     1. the host gate on page.url(). Else refused; no code made.
//     2. the OTP input: selectors.otp, else the first match of
//        input[autocomplete="one-time-code"], input[name="otp"],
//        input[name="totp"], input[name="code"]. A numeric field is not one: a
//        quantity or an amount is numeric too (BH-11952).
//        None: no otp field; no code made.
//     3. the target gate on where the input's form submits and, when that form
//        has a submit control, on the submit control's target (its
//        formaction, else its form's action). Off the run site: refused; no
//        code made.
//     4. otp(fill): fill runs the host gate again and then types the code into
//        the input. A non-ok outcome of otp is returned as is, with its
//        terminal flag; nothing is submitted. attempts() counts from here.
//     5. submit: the submit control (its target gated again just before the
//        click; off the run site: refused, nothing clicked), else Enter on the
//        input. Then waitForLoadState('load', { timeout: timeoutS * 1000 }).
//     6. the OTP input, or the field the code was typed into, still on the page: not accepted. The page off the run
//        site: failed, never ok. Else passed.
//   Outcomes (none holds the code; a thrown message has every run of 6 or
//   more digits masked):
//     `ok: otp passed (<host>)`                                     terminal false
//     `refused: otp not allowed on <host>`                          terminal false
//     `error: no otp field on <host>`                               terminal false
//     `error: otp not accepted (the otp form is still on the page)` terminal false
//     `error: otp failed (the page left <site> for <host>)`         terminal false
//     `error: otp failed (<message, masked>)`                       terminal false
//     `error: otp timed out after <n>s`                             terminal false
//     the outcome of otp: `refused: otp refused` and `error: otp unavailable
//     (...)` are terminal; `error: otp fill failed (...)` is not.
//
//   Knob (catalog/lanes.d/_lib.web-otp-step.json, lib id web-otp-step):
//   WEB_TASK_OTP_STEP_TIMEOUT_S (settings row
//   lib.web-otp-step.web_task_otp_step_timeout_s), an integer 5..120. The
//   timeoutS option wins over the env. A bad value throws
//   `web-otp-step: bad WEB_TASK_OTP_STEP_TIMEOUT_S`; it is never clamped.
import { allowList, accountPath, changeWord, formFacts, signinText, formWord, gate, normHost, pagesOf } from './web-signin-step.mjs';

// Fallback of the knob lib.web-otp-step.web_task_otp_step_timeout_s
// (WEB_TASK_OTP_STEP_TIMEOUT_S): the wait for the page after the code submit.
// Bounds are the registry's min and max.
const TIMEOUT_FALLBACK_S = 20;
const TIMEOUT_MIN_S = 5;
const TIMEOUT_MAX_S = 120;
// Matching rules, not tunables.
export const OTP_SELECTORS = ['input[autocomplete="one-time-code"]', 'input[name="otp"]', 'input[name="totp"]',
  'input[name="code"]'];
const TYPED_CODE = '[data-wt-secret="code"]';
const SUBMIT_SELECTOR = 'button[type="submit"], input[type="submit"]';

function timeoutKnob(opt) {
  const raw = opt !== undefined ? String(opt) : process.env.WEB_TASK_OTP_STEP_TIMEOUT_S;
  if (raw === undefined || raw === '') return TIMEOUT_FALLBACK_S;
  if (!/^[0-9]+$/.test(raw)) throw new Error('web-otp-step: bad WEB_TASK_OTP_STEP_TIMEOUT_S');
  const n = Number(raw);
  if (n < TIMEOUT_MIN_S || n > TIMEOUT_MAX_S) throw new Error('web-otp-step: bad WEB_TASK_OTP_STEP_TIMEOUT_S');
  return n;
}

// mask(e) — the message of a throw, one line, every digit run of 6+ masked.
const mask = (e) => String(e && e.message !== undefined ? e.message : e)
  .replace(/\d{6,}/g, (m) => '*'.repeat(m.length)).replace(/\s+/g, ' ').trim();

// The path of a page that asks for a code to sign in.
// Two words need their edges: "catalog inventory" has "log in" in it.
const SIGNIN_PATH = /login|signin|\b(log in|sign in|auth|oauth|sso)\b/i;
// A page to turn the second factor off can have these words too (`/2fa`). They count
// only on the page where the sign_in of this run ended. The bare word `code` counts
// in the page's own path only: a form that posts to /redeem-code is no sign-in.
const CODE_PATH = /\b(session|otp|totp|mfa|2fa|two factor|second factor|verify|verification|challenge|passcode)\b/i;
// pagePath(url) — the path of a page as formFacts reads it, with the route of a one-page site.
export const pagePath = (url) => { try { const u = new URL(url); return u.pathname + (/^#!?\//.test(u.hash) ? u.hash : ''); } catch { return ''; } };
const onSignin = (paths, here, signedAt) => paths.some((p) => SIGNIN_PATH.test(wordsOf(p)))
  || (signedAt !== '' && here.includes(signedAt)
    && (paths.some((p) => CODE_PATH.test(wordsOf(p))) || here.some((p) => /\bcode\b/i.test(wordsOf(p)))));
const wordsOf = (p) => { let t = p; try { t = decodeURIComponent(p); } catch { /* read it as it is */ } return t.replace(/[^A-Za-z0-9]+/g, ' '); };

// looseProof(page, field) — '' when a code field with no form is on a sign-in page
// and nothing around it is about a change. Around it = its dialog, else the page.
async function looseProof(page, field, signedAt) {
  let f;
  try {
    f = await page.locator(field).first().evaluate((el) => {
      const seen = (e) => e.getClientRects().length > 0 && getComputedStyle(e).visibility !== 'hidden';
      const box = el.closest('dialog, [role="dialog"], [role="alertdialog"], [aria-modal="true"]');
      const root = box || document.body;
      const quiet = ['hidden', 'submit', 'button', 'reset', 'image', 'checkbox'];
      const others = Array.from(root.querySelectorAll('input, textarea, select')).filter((e) => e !== el && !quiet.includes(e.type)
        && (e.type === 'password' || (seen(e) && e.maxLength !== 1 && !e.readOnly && !e.disabled)));
      const names = Array.from(root.querySelectorAll('button, input[type="submit"], input[type="button"], [role="button"], h1, h2, h3, h4, legend, [role="heading"]'))
        .filter(seen).map((e) => (e.innerText || e.value || e.getAttribute('aria-label') || '').trim());
      return { others: others.length, names, text: box ? `${box.getAttribute('aria-label') || ''} ${box.innerText}` : '', path: location.pathname + (/^#!?\//.test(location.hash) ? location.hash : ''), query: location.search };
    });
  } catch { return 'its page cannot be read'; }
  if (f.others > 0) return 'it has no form, and its page has other fields';
  const words = wordsOf(f.path);
  if (!onSignin([f.path], [f.path], signedAt) || accountPath(f.path)) return 'it has no form, and its page is not a sign-in page';
  // A button that only leaves the step changes nothing.
  const word = [words, f.query, ...f.names.filter((n) => !/^(cancel|close|back)$/i.test(n))].map(changeWord).find(Boolean)
    || changeWord(f.text.replace(/\b(cancel|close)\b/gi, ''));
  return word ? `it has no form, and its page reads as a change (${word})` : '';
}

export async function codeProof(page, field, at = '', signedAt = '') {
  let f;
  try { f = await formFacts(page, field); } catch { return 'its form cannot be read'; }
  if (!f) return looseProof(page, field, signedAt);
  if (f.passwords > 0 || f.extra > 0) return 'its form has other fields';
  const pages = pagesOf(f, at);
  const word = pages.map((x) => formWord(x)).find(Boolean);
  if (word) return `its form reads as a change (${word})`;
  const paths = [f.action, ...pages.map((x) => x.page)];
  if (paths.some(accountPath)) return 'its form belongs to the settings of an account';
  return onSignin(paths, pages.map((x) => x.page), signedAt) || signinText(f) ? '' : 'nothing says that its form signs in';
}

export function createOtpStep({ site, allowed, otp, selectors = {}, timeoutS, guard = (info, act) => act() } = {}) {
  if (typeof otp !== 'function') throw new Error('web-otp-step: otp is required');
  const timeout = timeoutKnob(timeoutS);
  const runSite = normHost(site);
  const list = allowList(allowed);
  const otpSels = selectors.otp ? [selectors.otp] : OTP_SELECTORS;
  const submitSel = selectors.submit || SUBMIT_SELECTOR;
  let attempts = 0;

  const refusedOn = (g) => ({ outcome: `refused: otp not allowed on ${g.host}`, terminal: false });
  const out = (outcome) => ({ outcome, terminal: false });
  async function find(page) {
    for (const s of otpSels) if (await page.locator(s).count() > 0) return s;
    return null;
  }
  // target(page, sel) — the host gate on where the element's form submits;
  // a button's formaction wins over its form's action, as in the browser.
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
  const within = async (page, sel) => (typeof page.within === 'function' ? page.within(sel) : page);
  const hasSubmit = async (page) => await page.locator(submitSel).count() > 0;

  async function passOtp(page) {
    const g = gate(page.url(), runSite, list);
    if (!g.ok) return refusedOn(g);
    const sel = await find(page);
    if (!sel) return out(`error: no otp field on ${g.host}`);
    const t = await target(page, sel);
    if (!t.ok) return refusedOn(t);
    const own = await within(page, sel);
    if (await hasSubmit(own)) {
      const ts = await target(own, submitSel);
      if (!ts.ok) return refusedOn(ts);
    }
    return guard({ step: 'otp', field: sel }, () => attempt(page, sel));
  }

  async function attempt(page, sel) {
    attempts += 1;
    // fill runs after the vault read: a page that left the run site by then
    // gets no code typed.
    const r = await otp((code) => {
      const g2 = gate(page.url(), runSite, list);
      if (!g2.ok) throw new Error(`otp not allowed on ${g2.host}`);
      return page.locator(sel).first().fill(code, 'code');
    });
    if (!r.outcome.startsWith('ok:')) return { outcome: r.outcome, terminal: r.terminal === true };
    try {
      const own = await within(page, sel);
      if (await hasSubmit(own)) {
        const ts = await target(own, submitSel);
        if (!ts.ok) return refusedOn(ts);
        await own.locator(submitSel).first().click();
      } else await page.locator(sel).first().press('Enter');
      await page.waitForLoadState('load', { timeout: timeout * 1000 });
    } catch (e) {
      if (e && e.name === 'TimeoutError') return out(`error: otp timed out after ${timeout}s`);
      return out(`error: otp failed (${mask(e)})`);
    }
    if (await find(page) || await page.locator(TYPED_CODE).count() > 0) return out('error: otp not accepted (the otp form is still on the page)');
    const after = gate(page.url(), runSite, list);
    if (!after.ok) return out(`error: otp failed (the page left ${runSite} for ${after.host})`);
    return out(`ok: otp passed (${after.host})`);
  }

  return { passOtp, attempts: () => attempts };
}
