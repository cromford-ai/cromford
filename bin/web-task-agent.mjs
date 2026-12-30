#!/usr/bin/env node
// bin/web-task-agent.mjs — the browser loop of the web-task lane (BH-7594,
// slice S1: read-only tasks; BH-8250: a sign-in and a TOTP code through the
// vault, on one allow-listed site per run; BH-8299: write mode through the
// BH-7599 write gate).
//
// usage: node bin/web-task-agent.mjs --task <task.md> --out <dir>
//          --domains <comma list> --max-steps <n> --max-s <seconds>
//          --decide <command> [--mode read|write] [--text-chunk <chars>] [--max-elements <n>]
//          [--decide-max-s <s>] [--decide-grace-s <s>] [--keep-shots <n>]
//          [--max-hops <n>] [--nav-timeout-s <s>] [--action-timeout-s <s>]
//          [--shot-timeout-s <s>] [--backstop-pad-s <s>]
//          [--history-actions <n>] [--history-refusals <n>]
//          [--npm-root-timeout-s <s>] [--close-timeout-s <s>] [--settle-ms <ms>]
//          [--scroll-wait-ms <ms>] [--scroll-px <px>] [--session-dir <dir>]
//
// The bracketed caps are knobs of catalog/lanes.d/web-task.json
// (WEB_TASK_TEXT_CHUNK, WEB_TASK_MAX_ELEMENTS, WEB_TASK_DECIDE_MAX_S,
// WEB_TASK_DECIDE_GRACE_S, WEB_TASK_MAX_SHOTS, WEB_TASK_MAX_HOPS,
// WEB_TASK_NPM_ROOT_TIMEOUT_S, WEB_TASK_CLOSE_TIMEOUT_S, WEB_TASK_SETTLE_MS,
// WEB_TASK_SCROLL_WAIT_MS, WEB_TASK_SCROLL_PX and the rest named by their
// flag); bin/web-task.sh passes each one. A missing or out-of-range value is
// the knob's default.
//
// One step = one observation, one screenshot, one model decision, one action.
// The decide command is run as `<command> <obs.json> <task.md> <action.json>`
// with WEB_TASK_DECIDE_TIMEOUT set to the seconds it may take; it writes ONE
// action object and exits 0, or exits 74..79 when nothing was billed (the
// agent-call contract). bin/web-task.sh passes bin/lib/web-task/decide.sh.
// Actions: goto {url}, click {ref}, type {ref, text}, scroll {dir}, read {},
// sign_in {}, type_otp {}, done {answer}. Anything else is fed back as
// invalid in the next observation.
//
// sign_in and type_otp (BH-8250) name no value and no field. The tool layer
// runs createSignIn (bin/lib/web-signin-step.mjs) or createOtpStep
// (bin/lib/web-otp-step.mjs) on the page. The username and password come from
// the vault through createTypeSecret (bin/lib/web-secret-action.mjs), and the
// code is made at typing time by createTypeOtp (bin/lib/web-otp-action.mjs).
// Both use their default providers and the project WEB_TASK_PROJECT. These
// modules load on the first such action, so a read-only run needs none of them.
//   - The vault site of a run is the page host at the first sign_in or
//     type_otp, and only when that host is an exact entry of --domains. Else
//     `refused: sign-in not allowed on <host>` (`otp` for type_otp), with no
//     vault read. A later call on another host gets
//     `refused: this run signs in on <site> only`.
//   - A terminal step outcome (the attempt cap, a vault read that failed, a
//     bad step knob, no WEB_TASK_PROJECT) stops the run: status error, reason
//     `stopped: <outcome>`.
//   - The record of either action is {step, action, outcome} (and shot, below).
//   - Neither runs on any page it is asked to (BH-11952). sign_in needs a plain
//     sign-in form (loginProof), before each step of a two-step form. Any other
//     form, or a payment page, goes through the write gate below: refused in read
//     mode, one Approve in write mode. type_otp runs only after a sign_in with an
//     `ok:` outcome and no type action after it; a code form that reads as a
//     change goes through the write gate too. Both send only the form that owns
//     the field, and no POST passes while a person decides.
//   - Every sink is scrubbed: each value typed in this run becomes [secret] and
//     each code typed becomes [code], in the obs files (the prompt input), the
//     outcomes, result.json and the result line. After the first step, every
//     screenshot masks the password inputs, the inputs a secret was typed into
//     (screenshotOptions, and createSecretFields for a field that a
//     show-password button turned into a text field) and the OTP inputs
//     (OTP_SELECTORS). When a password or a code is still readable on the page, or
//     the check fails, there is no shot: the action record has
//     shot: "shot skipped: secret visible", and a write click has no before-shot,
//     so the run stops with nothing written. The fields are emptied when the step
//     ends without success.
//
// --mode (BH-8299): `read` (the default) or `write`; any other value is an
// error before the browser starts. Every click and type goes through ONE write
// gate per run (createWriteGate of bin/lib/web-write-step.mjs, built at the
// first click or type; its site is the page host then):
//   - a payment page whose host is not in ALLOW_PAYMENT_SITES is refused in
//     every mode (refusal kind `payment`), and the run stops;
//   - read mode: a click that isWriteAction classes as a write is refused with
//     S1's text and refusal kind `control`; the run goes on;
//   - write mode: such a click waits for one Approve (S5's wh_request_human,
//     kind approve, with the before-shot). Only Approve clicks it, once.
//     Cancel, no answer in WEB_TASK_WRITE_WAIT_S or an approval error stops the
//     run with nothing written. The click runs in the approved-write window
//     (st.approved): a non-GET request to an allow-listed host passes. If a
//     request is refused in that window or the click throws, the write is
//     recorded `unknown`, never retried, and the run stops. A write click on
//     another host than the gate's site is refused (`this run writes on <site>
//     only`). A type is never a write.
//   - a write click pins the control to an element handle
//     before the ask and clicks that handle. The gate re-checks the page after
//     the Approve: the URL, validate() (the control's HTML, its form action
//     and method, and the form fields, each equal to the pin) and the payment
//     state. A change stops the run with nothing written.
//
// The decide child runs in its own process group. The group is killed when the
// run stops (finish) and on SIGTERM, SIGINT and SIGHUP.
//
// THE GUARDS ARE IN THIS TOOL LAYER, NOT IN THE PROMPT:
//   - every navigation (a goto, a click, a script, an iframe, a new window) is
//     checked against --domains; an unlisted host is aborted. One rule decides:
//     navDecision of bin/lib/web-task/guards.mjs (BH-11952). A refused iframe is
//     on the record (kind `frame`) and the page around it stays. A redirect response is
//     never handed to the browser, because Playwright does not route the
//     browser's own follow-up of a redirect: the guard aborts it, checks the
//     Location, and the tool layer re-issues that hop as a new navigation, so
//     every hop of a chain passes the same check (at most MAX_HOPS). In an
//     iframe the guard answers with a page that loads the next hop, so that hop
//     comes back through the guard too;
//   - a request to this machine or its network (isPrivateHost) is aborted, for an
//     image or a script too, unless that exact host is in --domains (kind
//     `private`). The browser also gets no address for such a host
//     (resolverRules), which covers the redirects of a sub-resource;
//   - a new window becomes the page only after its first URL passes the same
//     check. Else it is closed and the run keeps its page (kind `popup`). A blank
//     window is held until it loads something, at most --action-timeout-s;
//   - a WebSocket opens to an allowed host only (kind `socket`). Server messages
//     reach the page. A message of the page is dropped (kind `socket-send`),
//     except while one approved write click runs. While a socket is open, a click
//     on anything that is not a link to another page is a write.
//     NOT COVERED: a socket that a web worker opens (Playwright routes the
//     sockets of a page only);
//   - a link or a goto whose URL reads as a change (isWriteUrl, for example
//     /items/5/delete) is a write: refused in read mode, and one Approve in write
//     mode. After a sign-in, so is a URL with an action, nonce or CSRF parameter;
//   - every request whose method is not GET, HEAD or OPTIONS is aborted, so a
//     form POST or a script write never leaves the browser. ONE exception, the
//     write window: while a sign_in or type_otp step runs, a POST passes when
//     its URL passes the step's host gate (gate() of web-signin-step.mjs: the
//     exact vault site, https or loopback http, no userinfo). The guard follows
//     the redirects of such a POST navigation itself (at most MAX_HOPS). Every
//     hop must pass the allow-list. A 307/308 hop repeats the POST only on the
//     vault site, and a 301/302/303 hop becomes a GET with no body. The window
//     closes when the step returns. The approved-write window of write mode
//     is the second exception (see --mode); its 307/308 hops repeat the
//     request only on an allow-listed host;
//   - a click on a submit-like control (bin/lib/web-task/guards.mjs) is refused
//     before the click, and an init script cancels every submit event. The one
//     exception is the next submit after a click or Enter of the step itself:
//     the tool layer sets a one-shot flag just before it. A page script that
//     sets the flag gains nothing: the network guard still aborts its POST;
//   - `type` strips CR and LF and never presses Enter.
// Sub-resources (CSS, images, scripts) of other hosts load; they are not
// navigations.
//
// --session-dir (BH-9577, S4 R1b of #7597): a private directory the lane made
// outside --out. When the run ends `done` and at least one sign_in action has
// an `ok:` outcome, the agent writes the browser storageState of the context
// (cookies and local storage) to <dir>/storage-state.json, mode 600, before
// the browser closes. The export waits at most --close-timeout-s. Nothing is
// written when the flag is absent, the path is not an existing directory, the
// directory is --out or inside it (real paths), the file exists already, or
// the export fails (a partial file is removed). The session is never put in
// result.json, the result line, stdout or stderr. The lane saves the file with
// wt_session_save and then removes it.
//
// Writes <out>/obs-NN.json and <out>/shot-NN.jpg per step, then
// <out>/result.json {status, answer, steps, calls, actions, refusals,
// final_url, screenshots (the last 5), reason, vault_site (the vault site, or
// "" when no sign_in or type_otp ran), mode, writes (the gate's writes():
// [{n, action, before, after, status}], [] when no write ran)}, and prints
// ONE line:
//   WEB_TASK_RESULT status=<s> steps=<n> calls=<c> refusals=<r> reason="<...>"
// status: done | step-cap | time-cap | refused-spend | error
// exit:   0 done, 3 a cap stopped it, 4 the spend gate refused, 1 error.
//
// Playwright resolves from WEB_TASK_PW_ROOT (only under HARNESS_TEST_SANDBOX=1),
// NODE_PATH, `npm root -g`, /usr/local/lib/node_modules, /usr/lib/node_modules,
// then the newest ~/.npm/_npx cache. ESM resolution ignores the global root,
// so every root goes through createRequire (the bin/e2e-smoke.mjs rule).
// Test seam, only under HARNESS_TEST_SANDBOX=1: WEB_TASK_TOTP_CLOCK names a file
// that holds the TOTP clock in unix seconds. type_otp reads it as now(), and a
// wait for the next window moves it instead of sleeping.
import { createRequire } from "module";
import { writeFileSync, readFileSync, readdirSync, statSync, existsSync, realpathSync, unlinkSync } from "fs";
import { spawn, execFileSync } from "child_process";
import { join, sep } from "path";
import { isPrivateHost, sanitizeTyped, normDomains, navDecision, resolverRules } from "./lib/web-task/guards.mjs";
import { createWriteGate, isWriteAction, isWriteUrl, paymentReason } from "./lib/web-write-step.mjs";

const argv = process.argv.slice(2);
const opt = {};
for (let i = 0; i < argv.length; i += 2) opt[String(argv[i]).replace(/^--/, "")] = argv[i + 1];
// knob(<arg>, <fallback>, <min>, <max>): each fallback is the default of the
// knob row named in the header, never a cap of its own.
function knob(name, dflt, min, max) {
  const v = Number(opt[name]);
  return Number.isInteger(v) && v >= min && v <= max ? v : dflt;
}
const TEXT_CHUNK = knob("text-chunk", 6000, 500, 50000);
const MAX_ELEMENTS = knob("max-elements", 60, 5, 500);
const DECIDE_MAX_S = knob("decide-max-s", 120, 10, 600);
const DECIDE_GRACE_S = knob("decide-grace-s", 5, 0, 60);
const KEEP_SHOTS = knob("keep-shots", 5, 1, 5);
const MAX_HOPS = knob("max-hops", 10, 1, 20);
const NAV_MS = knob("nav-timeout-s", 30, 1, 300) * 1000;
const ACT_MS = knob("action-timeout-s", 10, 1, 120) * 1000;
const SHOT_MS = knob("shot-timeout-s", 15, 1, 120) * 1000;
const BACKSTOP_PAD_S = knob("backstop-pad-s", 30, 1, 600);
const HISTORY_ACTIONS = knob("history-actions", 8, 1, 50);
const HISTORY_REFUSALS = knob("history-refusals", 10, 1, 50);
const NPM_ROOT_MS = knob("npm-root-timeout-s", 15, 1, 120) * 1000;
const CLOSE_MS = knob("close-timeout-s", 5, 1, 60) * 1000;
const SETTLE_MS = knob("settle-ms", 300, 0, 5000);
const SCROLL_WAIT_MS = knob("scroll-wait-ms", 200, 0, 5000);
const SCROLL_PX = knob("scroll-px", 700, 100, 5000);
const OUT = opt.out || "";
const TASK = opt.task || "";
const DECIDE = opt.decide || "";
const SESSION_DIR = opt["session-dir"] || "";
const DOMAINS = normDomains(opt.domains || "");
const MAX_STEPS = Number(opt["max-steps"]);
const MAX_S = Number(opt["max-s"]);
const MODE = opt.mode === undefined ? "read" : ["read", "write"].includes(opt.mode) ? opt.mode : null;
// The text of a read-only refusal of a write control (S1, unchanged).
const READ_ONLY_REFUSAL = "refused: write action in read-only mode";
const SHOT_SKIPPED = "shot skipped: secret visible";

const st = {
  steps: 0, calls: 0, actions: [], refusals: [], shots: [], textOffset: 0, lastUrl: "", lastGood: "", hop: null,
  // BH-8250: the vault site and the step instances of this run, the codes it
  // typed, the open write window ({ site } or null), the landing URL of a
  // POST in that window, why the guard aborted that POST (writeAbort), and
  // the outcome that stopped the run.
  // fields: the fields a secret was typed into (BH-11952). shotNote: why this step
  // has no screenshot, or "".
  fields: null, shotNote: "",
  vaultSite: null, secrets: null, signin: null, otpStep: null, codes: new Set(), write: null, landed: null, writeAbort: null, stop: "",
  // The path of the page where the last sign_in ended, or "" (BH-11952).
  signedAt: "",
  // BH-8299: the write gate of this run and its site, and the approved-write
  // window (true only around one approved write click).
  gate: null, writeSite: "", approved: false,
  // BH-11952: how many refusals stopped what the action itself did (a refused
  // iframe, image or socket is not one), the last of those, the decision on a
  // new window that is still open, and the open sockets.
  blocked: 0, lastBlocked: null, popup: null, sockets: new Set(),
};
let browser = null;
let ctx = null;
let page = null;
// The last value of data-wt-form (stepPage().within).
let formMark = 0;
// The step modules, loaded on the first sign_in or type_otp (steps()).
let lib = null;
let finished = false;
// The running decide child (its pid is its process group), or null.
let decideChild = null;

function killDecide() {
  const c = decideChild;
  decideChild = null;
  if (c && c.pid) { try { process.kill(-c.pid, "SIGKILL"); } catch { /* already gone */ } }
}

function oneLine(s, n = 200) { return String(s ?? "").replace(/\s+/g, " ").replace(/"/g, "'").trim().slice(0, n); }
function pad(n) { return String(n).padStart(2, "0"); }

// scrub(x) — x with every value typed in this run as [secret] and every code
// as [code], over all strings of an object. The secrets go first: a code
// inside a longer value must not split that value before it is redacted.
function scrubText(v) {
  let t = String(v);
  if (st.secrets) t = st.secrets.redact(t);
  for (const c of st.codes) t = t.split(c).join("[code]");
  return t;
}
function scrub(x) {
  if (!st.secrets && st.codes.size === 0) return x;
  if (typeof x === "string") return scrubText(x);
  if (Array.isArray(x)) return x.map(scrub);
  if (x && typeof x === "object") return Object.fromEntries(Object.entries(x).map(([k, v]) => [k, scrub(v)]));
  return x;
}

async function finish(status, extra = {}) {
  if (finished) return;
  finished = true;
  killDecide();
  let finalUrl = "";
  try { finalUrl = page ? page.url() : ""; } catch { /* the page is gone */ }
  const res = scrub({
    status, answer: extra.answer ?? "", steps: st.steps, calls: st.calls,
    actions: st.actions, refusals: st.refusals, final_url: finalUrl,
    screenshots: st.shots.slice(-KEEP_SHOTS), reason: extra.reason ?? "",
    vault_site: st.vaultSite || "",
    mode: MODE || "", writes: st.gate ? st.gate.writes() : [],
  });
  if (OUT) { try { writeFileSync(join(OUT, "result.json"), JSON.stringify(res, null, 2) + "\n"); } catch { /* reported below */ } }
  console.log(`WEB_TASK_RESULT status=${status} steps=${st.steps} calls=${st.calls} refusals=${st.refusals.length} reason="${oneLine(res.reason)}"`);
  if (status === "done") await saveSession();
  // Offline first (BH-11952): a closing browser drops the network guard before its
  // pages, and a page script's POST then reached the site.
  const close = async () => { if (ctx) await ctx.setOffline(true).catch(() => {}); await browser.close().catch(() => {}); };
  if (browser) { await Promise.race([close(), new Promise((r) => setTimeout(r, CLOSE_MS))]); }
  process.exit({ done: 0, "step-cap": 3, "time-cap": 3, "refused-spend": 4 }[status] ?? 1);
}

// sessionFile() — <dir>/storage-state.json of --session-dir when the real
// path is an existing directory that is neither --out nor inside it, else "".
function sessionFile() {
  if (!SESSION_DIR || !OUT) return "";
  try {
    const d = realpathSync(SESSION_DIR);
    const o = realpathSync(OUT);
    if (!statSync(d).isDirectory() || d === o || d.startsWith(o.endsWith(sep) ? o : o + sep)) return "";
    return join(d, "storage-state.json");
  } catch { return ""; }
}

// saveSession() — the storageState export of a done run that signed in (see
// --session-dir). Every failure is silent: the run's result does not change.
async function saveSession() {
  if (!ctx || !signedIn()) return;
  const f = sessionFile();
  if (!f) return;
  let timer = null;
  let opened = false;
  try {
    const state = await Promise.race([ctx.storageState(),
      new Promise((_, rej) => { timer = setTimeout(() => rej(new Error("timeout")), CLOSE_MS); })]);
    const json = JSON.stringify(state);
    // wx: never follow or replace a file that is already there.
    writeFileSync(f, "", { mode: 0o600, flag: "wx" });
    opened = true;
    writeFileSync(f, json, { flag: "w" });
  } catch {
    if (opened) { try { unlinkSync(f); } catch { /* gone already */ } }
  } finally { clearTimeout(timer); }
}

function resolvePlaywright() {
  const roots = [];
  if (process.env.HARNESS_TEST_SANDBOX === "1" && process.env.WEB_TASK_PW_ROOT) roots.push(process.env.WEB_TASK_PW_ROOT);
  roots.push(...(process.env.NODE_PATH || "").split(":").filter(Boolean));
  try { roots.push(execFileSync("npm", ["root", "-g"], { encoding: "utf8", timeout: NPM_ROOT_MS, stdio: ["ignore", "pipe", "ignore"] }).trim()); } catch { /* no npm */ }
  roots.push("/usr/local/lib/node_modules", "/usr/lib/node_modules");
  if (process.env.HOME) {
    const base = join(process.env.HOME, ".npm", "_npx");
    try {
      roots.push(...readdirSync(base).map((d) => join(base, d, "node_modules"))
        .filter((d) => existsSync(join(d, "playwright")))
        .sort((a, b) => statSync(b).mtimeMs - statSync(a).mtimeMs));
    } catch { /* no npx cache */ }
  }
  for (const r of roots) {
    if (!r) continue;
    try {
      const m = createRequire(r.endsWith("/") ? r : r + "/")("playwright");
      if (m && m.chromium) return m.chromium;
    } catch { /* try the next root */ }
  }
  return null;
}

function refuse(r) {
  st.refusals.push({ step: st.steps, ...r });
  st.blocked += 1;
  st.lastBlocked = r;
}

// refuseSide(r) — a refusal beside the action: the page loaded, a part of it did
// not. One line per kind and host, so a page full of ads cannot fill the record.
const sideSeen = new Set();
function refuseSide(r) {
  let host = "";
  try { host = new URL(r.url).host; } catch { host = r.url; }
  if (sideSeen.has(`${r.kind} ${host}`)) return;
  sideSeen.add(`${r.kind} ${host}`);
  st.refusals.push({ step: st.steps, ...r });
}

// navOk(url) — may a page load this URL?
const navOk = (url) => navDecision({ url, allow: DOMAINS }).ok;
// writeUrl(url) — does loading this URL change something? See isWriteUrl.
const signedIn = () => st.actions.some((a) => a.action === "sign_in" && String(a.outcome ?? "").startsWith("ok:"));
const writeUrl = (url) => isWriteUrl(url, { signedIn: signedIn() });
// The redirects that each iframe followed in a row.
const frameHops = new WeakMap();

// The network guard. Every request of the context passes here.
async function guard(route) {
  const req = route.request();
  const method = req.method().toUpperCase();
  const url = req.url();
  const nav = req.isNavigationRequest();
  // The first request of a new window has no frame yet: frame() throws.
  let frame = null;
  try { frame = req.frame(); } catch { frame = null; }
  const top = !frame || !frame.parentFrame();
  const d = navDecision({ url, isNav: nav, frameKnown: frame !== null, top, allow: DOMAINS });
  if (method !== "GET" && method !== "HEAD" && method !== "OPTIONS") {
    // The write windows: a POST to the exact vault site while a vault step
    // runs, or any write request to an allow-listed host while one approved
    // write click runs. canRepost is the rule for a 307/308 hop of it.
    const w = st.write;
    let canRepost = null;
    if (w && lib && method === "POST" && lib.gate(url, w.site, lib.allowList(DOMAINS)).ok) {
      canRepost = (to) => lib.gate(to, w.site, lib.allowList(DOMAINS)).ok;
    } else if (st.approved && navOk(url)) {
      canRepost = navOk;
    }
    if (!canRepost || !d.ok) {
      refuse({ kind: "method", method, url });
      return route.abort("blockedbyclient");
    }
    if (!nav) return route.continue();
    return writeNav(route, url, canRepost, d.main);
  }
  if (!d.ok) {
    if (d.main) refuse({ kind: d.kind, url }); else refuseSide({ kind: d.kind, url });
    return route.abort("blockedbyclient");
  }
  if (!nav) return route.continue();
  let resp;
  try { resp = await route.fetch({ maxRedirects: 0 }); } catch { return route.abort("failed"); }
  const code = resp.status();
  const loc = resp.headers()["location"];
  if ([301, 302, 303, 307, 308].includes(code) && loc) {
    let to = loc;
    try { to = new URL(loc, url).href; } catch { /* keep the raw value */ }
    if (d.main && !navOk(to)) {
      refuse({ kind: "redirect", from: url, to });
      return route.abort("blockedbyclient");
    }
    // An iframe loads the hop itself, so this guard judges that request next.
    if (!d.main) {
      const n = (frameHops.get(frame) || 0) + 1;
      frameHops.set(frame, n);
      if (n > MAX_HOPS) return route.abort("failed");
      return route.fulfill({ status: 200, contentType: "text/html", body: `<meta http-equiv="refresh" content="0;url=${to.replace(/&/g, "&amp;").replace(/"/g, "&quot;")}">` });
    }
    // An allowed hop: the tool layer navigates to it (followHops), back
    // through this guard.
    st.hop = { from: url, to };
    return route.abort("aborted");
  }
  if (!d.main) frameHops.delete(frame);
  return route.fulfill({ response: resp });
}

// writeNav — a POST navigation inside the write window. The guard follows its
// redirect chain itself, so the browser never follows a hop unchecked: every
// hop must pass the allow-list, a 307/308 repeats the POST only where
// canRepost(to) says so (the vault site, or an allow-listed host in the
// approved-write window), and a 301/302/303 becomes a GET with no body. The last response is
// handed to the browser; st.landed is the last hop, so the tool layer can
// navigate there and the next observation shows the real URL (main frame only).
// Each abort also sets st.writeAbort, so vaultStep reports the step as an
// error: the aborted navigation can leave a page with no form on it, which
// the step alone would read as a pass. A write click reads it the same way.
async function writeNav(route, url, canRepost, main) {
  let resp, from = url, post = true, hops = 0;
  const abort = (why, how) => { st.writeAbort = why; return route.abort(how); };
  try { resp = await route.fetch({ maxRedirects: 0 }); } catch { return abort("the POST did not complete", "failed"); }
  for (;;) {
    const code = resp.status();
    const loc = resp.headers()["location"];
    if (![301, 302, 303, 307, 308].includes(code) || !loc) break;
    let to = loc;
    try { to = new URL(loc, from).href; } catch { /* keep the raw value */ }
    if (!navOk(to)) {
      refuse({ kind: "redirect", from, to });
      return abort("a redirect was refused", "blockedbyclient");
    }
    const repost = post && (code === 307 || code === 308);
    if (repost && !canRepost(to)) {
      refuse({ kind: "redirect", from, to });
      return abort("a redirect was refused", "blockedbyclient");
    }
    if (++hops > MAX_HOPS) return abort(`more than ${MAX_HOPS} redirects`, "failed");
    try {
      resp = repost ? await route.fetch({ url: to, maxRedirects: 0 })
        : await ctx.request.fetch(to, { method: "GET", maxRedirects: 0, timeout: NAV_MS });
    } catch { return abort("a redirect did not complete", "failed"); }
    post = repost;
    from = to;
    if (main) st.landed = to;
  }
  return route.fulfill({ response: resp });
}

// firstUrl(np) — the first URL that a new window loads, or "" when it closes or
// stays blank for ACT_MS.
function firstUrl(np) {
  const isBlank = (u) => u === "" || u.startsWith("about:blank");
  if (!isBlank(np.url())) return np.url();
  return new Promise((resolve) => {
    const timer = setTimeout(() => resolve(""), ACT_MS);
    const done = (u) => { clearTimeout(timer); resolve(u); };
    np.on("framenavigated", (f) => { if (f === np.mainFrame() && !isBlank(f.url())) done(f.url()); });
    np.on("requestfailed", (r) => { if (r.isNavigationRequest()) done(""); });
    np.on("close", () => done(""));
  });
}

// onPopup(np) — a link or a script opened a new window. An allowed one becomes
// the page and the old page closes; any other one is closed. One at a time.
function onPopup(np) {
  if (np === page) return;
  const before = st.popup;
  const mine = (async () => {
    await before;
    const url = await firstUrl(np);
    if (navOk(url)) {
      const old = page;
      page = np;
      await old.close().catch(() => {});
      return;
    }
    // A window on an unlisted host never got here: the guard refused its request.
    if (/^https?:/.test(url)) refuse({ kind: "popup", url });
    await np.close().catch(() => {});
  })().catch(() => {}).finally(() => { if (st.popup === mine) st.popup = null; });
  st.popup = mine;
}

// onSocket(ws) — a page opens a WebSocket. See the guards above.
function onSocket(ws) {
  const url = ws.url();
  if (!navOk(url.replace(/^ws/i, "http"))) {
    refuseSide({ kind: "socket", url });
    ws.close({ code: 1008, reason: "blocked" });
    return;
  }
  const server = ws.connectToServer();
  st.sockets.add(ws);
  ws.onMessage((m) => { if (st.approved) server.send(m); else refuseSide({ kind: "socket-send", url }); });
  ws.onClose((code, reason) => { st.sockets.delete(ws); server.close({ code, reason }).catch(() => {}); });
  server.onClose((code, reason) => { st.sockets.delete(ws); ws.close({ code, reason }).catch(() => {}); });
}

// followHops — navigate to each allowed redirect hop the guard parked, until
// there is none or MAX_HOPS is reached. Returns "" or an outcome note.
async function followHops(remainingMs) {
  let n = 0;
  while (st.hop) {
    const { to } = st.hop;
    st.hop = null;
    if (++n > MAX_HOPS) return `error: more than ${MAX_HOPS} redirects`;
    try {
      await page.goto(to, { waitUntil: "domcontentloaded", timeout: Math.max(1000, Math.min(NAV_MS, remainingMs)) });
    } catch (e) {
      if (!st.hop) return "";
    }
  }
  return "";
}

async function observe(n) {
  let url = "", title = "";
  try { url = page.url(); title = await page.title(); } catch { /* keep empty */ }
  if (url !== st.lastUrl) { st.textOffset = 0; st.lastUrl = url; }
  const info = await page.evaluate((max) => {
    document.querySelectorAll("[data-wt-ref]").forEach((e) => e.removeAttribute("data-wt-ref"));
    const text = (document.body && document.body.innerText) || "";
    const sel = "a[href], button, input:not([type=hidden]), select, textarea, summary, [role=button], [role=link], [role=tab], [role=menuitem], [role=checkbox], [contenteditable=true]";
    const els = [];
    for (const e of document.querySelectorAll(sel)) {
      if (els.length >= max) break;
      const r = e.getBoundingClientRect();
      const cs = getComputedStyle(e);
      if (r.width === 0 || r.height === 0 || cs.visibility === "hidden" || cs.display === "none") continue;
      const ref = String(els.length + 1);
      e.setAttribute("data-wt-ref", ref);
      const name = (e.getAttribute("aria-label") || e.innerText || e.value || e.getAttribute("title")
        || e.getAttribute("placeholder") || e.getAttribute("name") || "").trim().replace(/\s+/g, " ").slice(0, 80);
      els.push({ ref, tag: e.tagName.toLowerCase(), role: e.getAttribute("role") || "",
        type: (e.getAttribute("type") || "").toLowerCase(), name, href: e.tagName === "A" ? e.href : "" });
    }
    return { text, els };
  }, MAX_ELEMENTS).catch(() => ({ text: "", els: [] }));
  const shot = join(OUT, `shot-${pad(n)}.jpg`);
  try { await takeShot(page, { path: shot, type: "jpeg", quality: 60, timeout: SHOT_MS }); st.shots.push(shot); } catch { /* a step without a shot */ }
  const obs = scrub({
    step: n, url, title,
    text: info.text.slice(st.textOffset, st.textOffset + TEXT_CHUNK),
    text_offset: st.textOffset, text_total: info.text.length,
    elements: info.els,
    history: st.actions.slice(-HISTORY_ACTIONS),
    refusals: st.refusals.slice(-HISTORY_REFUSALS),
    steps_left: MAX_STEPS - n,
  });
  const path = join(OUT, `obs-${pad(n)}.json`);
  writeFileSync(path, JSON.stringify(obs, null, 2) + "\n");
  return { obs, path, textTotal: info.text.length };
}

function runDecide(obsPath, actPath, timeoutS) {
  return new Promise((resolve) => {
    let out = "";
    let killed = false;
    let child;
    try {
      child = spawn(DECIDE, [obsPath, TASK, actPath], {
        env: { ...process.env, WEB_TASK_DECIDE_TIMEOUT: String(timeoutS) },
        stdio: ["ignore", "pipe", "pipe"], detached: true,
      });
    } catch (e) { resolve({ code: 127, killed, out: e.message }); return; }
    decideChild = child;
    const keep = (d) => { if (out.length < 4096) out += d; };
    child.stdout.on("data", keep);
    child.stderr.on("data", keep);
    const timer = setTimeout(() => {
      killed = true;
      try { process.kill(-child.pid, "SIGKILL"); } catch { /* already gone */ }
    }, (timeoutS + DECIDE_GRACE_S) * 1000);
    const done = () => { clearTimeout(timer); if (decideChild === child) decideChild = null; };
    child.on("error", (e) => { done(); resolve({ code: 127, killed, out: e.message }); });
    child.on("close", (code) => { done(); resolve({ code: code ?? 137, killed, out }); });
  });
}

async function element(ref) {
  const loc = page.locator(`[data-wt-ref="${String(ref).replace(/[^0-9]/g, "")}"]`).first();
  if (!/^[0-9]+$/.test(String(ref ?? "")) || (await loc.count()) === 0) return null;
  const desc = await loc.evaluate((e) => ({
    tag: e.tagName.toLowerCase(), type: (e.getAttribute("type") || "").toLowerCase(),
    role: e.getAttribute("role") || "",
    name: (e.getAttribute("aria-label") || e.innerText || e.value || e.getAttribute("title") || "").trim().replace(/\s+/g, " ").slice(0, 80),
    inForm: !!(e.form || e.closest("form")), href: ((a) => {                       // in an SVG, href is an object that also holds xlink:href
      if (!a || !a.href) return "";
      return typeof a.href === "string" ? a.href : a.href.baseVal ? new URL(a.href.baseVal, document.baseURI).href : "";
    })(e.closest("a, area")),
    editable: e.isContentEditable || ["input", "textarea"].includes(e.tagName.toLowerCase()),
  })).catch(() => null);
  return desc ? { loc, desc } : null;
}

async function settle(remainingMs) {
  if (SETTLE_MS > 0) await page.waitForTimeout(SETTLE_MS).catch(() => {});
  const wait = Math.max(1000, Math.min(ACT_MS, remainingMs));
  if (st.popup) { let t; await Promise.race([st.popup, new Promise((r) => { t = setTimeout(r, wait); })]); clearTimeout(t); }
  await page.waitForLoadState("domcontentloaded", { timeout: wait }).catch(() => {});
}

// takeShot(pg, base) — every screenshot of the run. Before the first sign-in step,
// base unchanged. After it, with the masks of screenshotOptions (the password input
// and each input a secret was typed into), of the marked fields in every frame, and
// of the OTP inputs. It throws, and leaves no file, when a secret is readable
// outside the masks before or after the shot, or when that check fails.
async function takeShot(pg, base) {
  if (!st.secrets) { await pg.screenshot(base); return; }
  const safe = async () => {
    let t;
    const late = new Promise((_, rej) => { t = setTimeout(() => rej(new Error("timeout")), SHOT_MS); });
    let hidden = false;
    try { hidden = !(await Promise.race([st.fields.exposed(pg), late])); } catch { hidden = false; } finally { clearTimeout(t); }
    if (!hidden) { st.shotNote = SHOT_SKIPPED; throw new Error(SHOT_SKIPPED); }
  };
  await safe();
  const o = lib.screenshotOptions(pg, st.secrets, base);
  await pg.screenshot({ ...o, mask: [...o.mask, ...await st.fields.masks(pg), ...lib.OTP_SELECTORS.map((s) => pg.locator(s))] });
  try { await safe(); } catch (e) { try { unlinkSync(base.path); } catch { /* no file */ } throw e; }
}

async function steps() {
  if (!lib) {
    const mods = await Promise.all(["./lib/web-signin-step.mjs", "./lib/web-otp-step.mjs", "./lib/web-secret-action.mjs",
      "./lib/web-otp-action.mjs"].map((m) => import(m)));
    lib = Object.assign({}, ...mods);
  }
  return lib;
}

// stepPage() — the page subset the steps use. Its click and press open the
// submit flag first, so the next submit event of the document passes the init
// script once. fill marks the field before the value goes in. within(sel) is the
// same page, with only the controls of the form that owns the first match of sel,
// or, when it has none, the controls around it that have no form either.
function stepPage(narrow = (l) => l) {
  const open = () => page.evaluate(() => { window.__wtSubmitOpen = true; });
  return {
    url: () => page.url(),
    evaluate: (fn, arg) => page.evaluate(fn, arg),
    waitForLoadState: (state, o) => page.waitForLoadState(state, o),
    within: async (sel) => {
      const own = String(++formMark);
      await page.locator(sel).first().evaluate((el, n) => {
        document.querySelectorAll("[data-wt-form]").forEach((e) => e.removeAttribute("data-wt-form"));
        // A field with no form: the controls with no form in its dialog, else on the page.
        const box = (!el.form && el.closest('dialog, [role="dialog"], [aria-modal="true"]')) || document;
        for (const e of box.querySelectorAll("input, button")) if (e.form === el.form) e.setAttribute("data-wt-form", n);
      }, own);
      return stepPage((l) => l.and(page.locator(`[data-wt-form="${own}"]`)));
    },
    locator: (sel) => ({
      count: () => narrow(page.locator(sel)).count(),
      first: () => {
        const f = narrow(page.locator(sel)).first();
        return {
          fill: async (v, name) => {
            const h = await f.elementHandle({ timeout: ACT_MS });
            await st.fields.hold(h, name);
            return h.fill(v, { timeout: ACT_MS });
          },
          evaluate: (fn, arg) => f.evaluate(fn, arg),
          press: async (key) => { await open(); return f.press(key, { timeout: ACT_MS }); },
          click: async () => { await open(); return f.click({ timeout: ACT_MS }); },
        };
      },
    }),
  };
}

// totpClock() — { now, sleep } of the WEB_TASK_TOTP_CLOCK test seam, or {}.
function totpClock() {
  const f = process.env.HARNESS_TEST_SANDBOX === "1" ? process.env.WEB_TASK_TOTP_CLOCK || "" : "";
  if (!f) return {};
  const now = () => Number(readFileSync(f, "utf8").trim());
  return { now, sleep: async (s) => { writeFileSync(f, `${now() + s}\n`); } };
}

// vaultGuard(kind, info, act) — the guard of both steps. act() types and submits,
// with the write window open. A plain sign-in or code form runs it at once. Any
// other form, and a payment page, is a write: it goes through the write gate, with
// the window closed while a person decides.
async function vaultGuard(kind, { step, field, afterName = false }, act) {
  const windowed = async () => {
    const was = st.write;
    st.write = { site: st.vaultSite };
    try { return await act(); } finally { st.write = was; }
  };
  // After the first POST of a two-step form the browser still shows the URL it
  // posted to. The gate must judge the page that the site sent (st.landed).
  const at = st.landed;
  const view = at ? new Proxy(page, { get: (p, k) => (k === "url" ? () => at : typeof p[k] === "function" ? p[k].bind(p) : p[k]) }) : page;
  let why = "";
  try { why = await paymentReason(view) ? "it is a payment page" : ""; } catch { why = "the payment check failed"; }
  if (!why) why = kind === "sign_in" ? await lib.loginProof(page, field, step === "password", afterName, at) : await lib.codeProof(page, field, at, st.signedAt);
  if (!why) return windowed();
  if (MODE === "write" && st.gate && st.vaultSite !== st.writeSite) return { outcome: `refused: this run writes on ${st.writeSite} only`, terminal: false };
  const pin = MODE === "write" ? await pinWrite({ loc: page.locator(field).first() }) : null;
  if (MODE === "write" && !pin) return { outcome: `error: the form of ${kind} could not be pinned for the write`, terminal: false };
  const was = st.write;
  st.write = null;
  let r = null;
  let outcome = "";
  try {
    // The gate records an act() that throws as `unknown` and never retries it.
    outcome = await gated({ write: true, label: kind, action: `${kind} (${why})`, why }, async () => {
      r = await windowed();
      if (!r.outcome.startsWith("ok:")) throw new Error(r.outcome);
      if (st.writeAbort) throw new Error(st.writeAbort);
    }, pin ? pin.validate : undefined, view);
  } finally { st.write = was; }
  return outcome.startsWith("ok:") ? r : { outcome, terminal: st.stop !== "" };
}

// codeAllowed() — a code goes in right after a sign_in that passed: no type action
// since (a retry of type_otp, a read or a goto is fine).
function codeAllowed() {
  const at = st.actions.map((a) => a.action === "sign_in" && String(a.outcome ?? "").startsWith("ok:")).lastIndexOf(true);
  return at >= 0 && !st.actions.slice(at).some((a) => a.action === "type");
}

// vaultStep <sign_in|type_otp> -> the outcome text. A terminal outcome is
// also put in st.stop, and main() ends the run on it.
async function vaultStep(kind, remainingMs) {
  const what = kind === "sign_in" ? "sign-in" : "otp";
  const stop = (o) => { st.stop = scrubText(o).replace(/^stopped: /, ""); return scrubText(o); };
  try { await steps(); } catch (e) { return stop(`error: the ${what} step did not load (${oneLine(e && e.message, 120)})`); }
  let host = "";
  try { host = lib.normHost(new URL(page.url()).hostname); } catch { host = ""; }
  const early = kind === "type_otp" && !codeAllowed()
    ? "refused: type_otp runs only after a sign_in that passed, with no type action after it" : "";
  if (!st.vaultSite) {
    if (!host || !lib.allowList(DOMAINS).includes(host)) return `refused: ${what} not allowed on ${host || "(no host)"}`;
    if (early) return early;
    const project = process.env.WEB_TASK_PROJECT || "";
    if (!project) return stop("error: no project for the vault (WEB_TASK_PROJECT)");
    try {
      const secrets = lib.createTypeSecret({ project, site: host });
      const guardOf = (k) => (info, run) => vaultGuard(k, info, run);
      const signin = lib.createSignIn({ site: host, allowed: DOMAINS, secrets, guard: guardOf("sign_in") });
      const typeOtp = lib.createTypeOtp({ project, site: host, ...totpClock() });
      const otpStep = lib.createOtpStep({
        site: host, allowed: DOMAINS, guard: guardOf("type_otp"),
        otp: (fill) => typeOtp((code) => { st.codes.add(code); return fill(code); }),
      });
      const holds = (t) => [...secrets.holds(t), ...[...st.codes].filter((c) => t.includes(c)).map(() => "code")];
      Object.assign(st, { vaultSite: host, secrets, signin, otpStep, fields: lib.createSecretFields({ holds }) });
    } catch (e) { return stop(`error: ${oneLine(e && e.message, 150)}`); }
  } else if (host !== st.vaultSite) return `refused: this run signs in on ${st.vaultSite} only`;
  if (early) return early;
  st.landed = null;
  st.writeAbort = null;
  if (kind === "sign_in") st.signedAt = "";
  let r;
  try {
    r = kind === "sign_in" ? await st.signin.signIn(stepPage()) : await st.otpStep.passOtp(stepPage());
  } catch (e) {
    r = { outcome: `error: ${what} step failed (${oneLine(e && e.message, 120)})`, terminal: false };
  } finally {
    st.write = null;
    await page.evaluate(() => { window.__wtSubmitOpen = false; }).catch(() => {});
  }
  const landed = st.landed;
  st.landed = null;
  if (r.outcome.startsWith("ok:") && st.writeAbort) r = { outcome: `error: ${what} failed (${st.writeAbort})`, terminal: false };
  st.writeAbort = null;
  if (!r.outcome.startsWith("ok:")) await st.fields.clear();
  if (r.outcome.startsWith("ok:") && landed && landed !== page.url()) {
    try {
      await page.goto(landed, { waitUntil: "domcontentloaded", timeout: Math.max(1000, Math.min(NAV_MS, remainingMs)) });
      if (st.hop) await followHops(remainingMs);
    } catch { /* the outcome stands; the next observation shows where the page is */ }
  }
  if (kind === "sign_in" && r.outcome.startsWith("ok:")) st.signedAt = lib.pagePath(page.url());
  return r.terminal ? stop(r.outcome) : scrubText(r.outcome);
}

// pinWrite(el) — the element handle of a write control and its validate():
// true only while the URL, the control's HTML, its form action and method and
// the form fields (name, type, value) equal what they were at the pin. Null
// when the control cannot be pinned. The values stay in memory; none is logged.
async function pinWrite(el) {
  let handle = null;
  try { handle = await el.loc.elementHandle({ timeout: ACT_MS }); } catch { handle = null; }
  if (!handle) return null;
  const snap = () => handle.evaluate((e) => {
    const f = e.form || e.closest("form");
    return JSON.stringify({
      connected: e.isConnected, html: e.outerHTML,
      action: f ? String(f.action || "") : "", method: f ? String(f.method || "") : "",
      fields: f ? Array.from(f.elements).map((x) => [x.name || "", x.type || "", x.value === undefined ? "" : String(x.value)]) : [],
    });
  });
  let url0 = "";
  let snap0 = "";
  try { url0 = page.url(); snap0 = await snap(); } catch { return null; }
  if (!JSON.parse(snap0).connected) return null;
  const validate = async () => {
    try { return page.url() === url0 && (await snap()) === snap0; } catch { return false; }
  };
  return { handle, validate };
}

function hostOf(url) { try { return new URL(url).hostname.toLowerCase().replace(/\.+$/, ""); } catch { return ""; } }

// writeGate(at) — the write gate of this run, built at the first click, type or
// write goto. Its site is the host of the page, or of at, the URL of that goto. A gate that cannot be built (a bad
// WEB_TASK_WRITE_WAIT_S) stops the run: { error }.
function writeGate(at) {
  if (st.gate) return { gate: st.gate };
  const host = hostOf(at || page.url());
  try {
    st.gate = createWriteGate({
      mode: MODE, project: process.env.WEB_TASK_PROJECT || "", site: host, issue: process.env.WEB_TASK_ISSUE || "",
      redact: scrubText,
      // The before and after shots mask what every step shot masks.
      shoot: async (pg, name) => {
        const path = join(OUT, `${name}.png`);
        await takeShot(pg, { path, timeout: SHOT_MS });
        return path;
      },
    });
  } catch (e) { return { error: `error: the write gate did not start (${oneLine(e && e.message, 120)})` }; }
  st.writeSite = host;
  return { gate: st.gate };
}

// gated(desc, run, validate) — run() through the write gate; the outcome
// text. validate (a write click only) is pinWrite's re-check after approval.
// A terminal gate outcome is put in st.stop (without its own `stopped: `), and
// main() ends the run on it. pg: the page the gate judges.
async function gated(desc, run, validate, pg = page) {
  const g = writeGate(desc.at);
  if (g.error) { st.stop = g.error; return g.error; }
  const r = await g.gate.gate(pg, desc, run, validate);
  if (r.outcome === READ_ONLY_REFUSAL) {
    refuse({ kind: "control", label: desc.label });
    return `refused: '${desc.label}' reads as a submit or write control${desc.why ? `, because ${desc.why}` : ""} (read-only run)`;
  }
  if (r.terminal) {
    if (r.outcome.startsWith("refused: payment page")) refuse({ kind: "payment", url: pg.url() });
    st.stop = r.outcome.replace(/^stopped: /, "");
  }
  return r.outcome;
}

// click(el) — a click that is not a write: the outcome text.
async function click(el, label, remainingMs) {
  const before = st.blocked;
  try { await el.loc.click({ timeout: Math.max(1000, Math.min(ACT_MS, remainingMs)) }); } catch (e) { return `error: ${oneLine(e.message, 120)}`; }
  await settle(remainingMs);
  const hopNote = st.hop ? await followHops(remainingMs) : "";
  const refused = st.blocked > before;
  if (hopNote && !refused) return hopNote;
  return refused ? "refused: a request was blocked" : `ok: clicked '${label}'`;
}

// writeClick(el) — one approved write click on the pinned handle (el.handle,
// else the locator), inside the approved-write
// window. It throws when the click fails or any request is refused or aborted
// while the window is open, so the gate records the write `unknown` and never
// retries it. After a write navigation it goes to the landing URL, so the next
// observation shows the real page.
async function writeClick(el, remainingMs) {
  const before = st.blocked;
  st.approved = true;
  st.landed = null;
  st.writeAbort = null;
  let err = "";
  try {
    await page.evaluate(() => { window.__wtSubmitOpen = true; });
    await (el.handle || el.loc).click({ timeout: Math.max(1000, Math.min(ACT_MS, remainingMs)) });
    await settle(remainingMs);
  } catch (e) {
    err = oneLine(e && e.message, 120);
  } finally {
    st.approved = false;
    await page.evaluate(() => { window.__wtSubmitOpen = false; }).catch(() => {});
  }
  const landed = st.landed;
  const abort = st.writeAbort;
  st.landed = null;
  st.writeAbort = null;
  if (err) throw new Error(err);
  if (abort) throw new Error(abort);
  if (st.blocked > before) throw new Error("a request was refused during the write");
  if (landed && landed !== page.url()) {
    try {
      await page.goto(landed, { waitUntil: "domcontentloaded", timeout: Math.max(1000, Math.min(NAV_MS, remainingMs)) });
    } catch { /* the write stands; the next observation shows where the page is */ }
  }
  if (st.hop) await followHops(remainingMs);
  return "";
}

// gotoUrl(url) — load an allowed URL in the page: the outcome text.
async function gotoUrl(url, remainingMs) {
  const before = st.blocked;
  let err = "";
  try {
    await page.goto(url, { waitUntil: "domcontentloaded", timeout: Math.max(1000, Math.min(NAV_MS, remainingMs)) });
  } catch (e) { err = e.message; }
  const hopNote = st.hop ? await followHops(remainingMs) : "";
  if (st.blocked > before) return `refused: ${oneLine(st.lastBlocked.to || st.lastBlocked.url)} is not on the allowed list`;
  if (hopNote) return hopNote;
  if (err && !/^https?:/.test(page.url())) return `error: ${oneLine(err, 120)}`;
  return `ok: at ${page.url()}`;
}

// act <action> -> the outcome text ("ok…", "refused…", "error…", "invalid…")
async function act(a, remainingMs, textTotal) {
  const kind = a && typeof a.action === "string" ? a.action : "";
  if (kind === "goto") {
    let url;
    try { url = new URL(String(a.url ?? ""), /^https?:/.test(page.url()) ? page.url() : undefined).href; } catch { return "invalid: goto needs an absolute http(s) url"; }
    if (!navOk(url)) { refuse({ kind: "host", url }); return `refused: ${url} is not on the allowed list`; }
    if (!writeUrl(url)) return gotoUrl(url, remainingMs);
    if (MODE === "write" && st.gate && hostOf(url) !== st.writeSite) return `refused: this run writes on ${st.writeSite} only`;
    // The gate records an act() that throws as `unknown` and never retries it.
    return gated({ write: true, at: url, label: url, action: `goto ${url}`, why: "its URL reads as a change" }, async () => {
      const o = await gotoUrl(url, remainingMs);
      if (!o.startsWith("ok:")) throw new Error(o);
    });
  }
  if (kind === "click" || kind === "type") {
    const el = await element(a.ref);
    if (!el) return `invalid: no element with ref ${oneLine(a.ref, 10)}`;
    a.label = el.desc.name || el.desc.tag;
    if (kind === "click") {
      // A link that stays on its own page is a control, not a link.
      const href = el.desc.href;
      const leaves = /^https?:/i.test(href) && href.split("#")[0] !== page.url().split("#")[0];
      // A one-page site keeps its route in the hash: `#/items/5/delete` can act too.
      const routes = /^https?:[^#]*#!?\//i.test(href) && href !== page.url();
      let why = "";
      if (isWriteAction(el.desc)) why = "";
      else if ((leaves || routes) && writeUrl(href)) why = `its link ${href} reads as a change`;
      else if (!leaves && st.sockets.size > 0) why = "the page has an open live connection";
      if (why) Object.assign(el.desc, { write: true, why });
      const write = isWriteAction(el.desc);
      // An off-list link is refused before the gate, except a write control
      // in read mode: S1 refuses that one as a control first.
      if (/^https?:/i.test(el.desc.href) && !navOk(el.desc.href) && !(write && MODE === "read")) {
        refuse({ kind: "host", url: el.desc.href });
        return `refused: the link goes to ${el.desc.href}, which is not on the allowed list`;
      }
      if (write && MODE === "write" && st.gate) {
        if (hostOf(page.url()) !== st.writeSite) return `refused: this run writes on ${st.writeSite} only`;
      }
      let validate;
      if (write && MODE === "write") {
        const pin = await pinWrite(el);
        if (!pin) return `error: the control '${a.label}' could not be pinned for the write`;
        el.handle = pin.handle;
        validate = pin.validate;
      }
      return gated({ ...el.desc, label: a.label, action: `click '${a.label}'${why ? ` (${why})` : ""}` }, () => (write ? writeClick(el, remainingMs) : click(el, a.label, remainingMs)), validate);
    }
    if (!el.desc.editable) return `invalid: '${a.label}' is not a text field`;
    const text = sanitizeTyped(a.text);
    // A type names no tag, type, name or role, so the gate never reads it as
    // a write: only the payment-page check applies.
    return gated({ label: a.label, action: `type into '${a.label}'` }, async () => {
      try { await el.loc.fill(text, { timeout: Math.max(1000, Math.min(ACT_MS, remainingMs)) }); } catch (e) { return `error: ${oneLine(e.message, 120)}`; }
      return `ok: typed ${text.length} characters into '${a.label}'`;
    });
  }
  if (kind === "scroll") {
    const up = String(a.dir ?? "down").toLowerCase() === "up";
    await page.mouse.wheel(0, up ? -SCROLL_PX : SCROLL_PX).catch(() => {});
    if (SCROLL_WAIT_MS > 0) await page.waitForTimeout(SCROLL_WAIT_MS).catch(() => {});
    return `ok: scrolled ${up ? "up" : "down"}`;
  }
  if (kind === "sign_in" || kind === "type_otp") return vaultStep(kind, remainingMs);
  if (kind === "read") {
    if (st.textOffset + TEXT_CHUNK >= textTotal) return "ok: that was the end of the page text";
    st.textOffset += TEXT_CHUNK;
    return `ok: the next observation shows the page text from character ${st.textOffset}`;
  }
  return `invalid: unknown action ${oneLine(JSON.stringify(a ?? null), 120)}`;
}

async function main() {
  if (!OUT || !TASK || !DECIDE || !existsSync(OUT) || !existsSync(TASK)) return finish("error", { reason: "usage: --task <file> --out <dir> --domains <list> --max-steps <n> --max-s <s> --decide <cmd>" });
  if (!Number.isInteger(MAX_STEPS) || MAX_STEPS < 1 || MAX_STEPS > 200) return finish("error", { reason: `--max-steps must be an integer 1..200, got '${opt["max-steps"]}'` });
  if (!Number.isInteger(MAX_S) || MAX_S < 1 || MAX_S > 3600) return finish("error", { reason: `--max-s must be an integer 1..3600, got '${opt["max-s"]}'` });
  if (DOMAINS.length === 0) return finish("error", { reason: "no allowed domain: the lane refuses (empty = refuse, never all)" });
  if (!MODE) return finish("error", { reason: `--mode must be read or write, got '${oneLine(opt.mode, 40)}'` });
  const deadline = Date.now() + MAX_S * 1000;
  // The backstop: a browser call that hangs past the wall cap still ends the run.
  setTimeout(() => finish("time-cap", { reason: `stopped by the wall-time cap of ${MAX_S}s (WEB_TASK_MAX_S) while a step was still running` }),
    (MAX_S + BACKSTOP_PAD_S) * 1000);
  const chromium = resolvePlaywright();
  if (!chromium) return finish("error", { reason: "playwright not found" });
  try {
    browser = await chromium.launch({ headless: true, args: [`--host-resolver-rules=${resolverRules(DOMAINS)}`] });
    const context = ctx = await browser.newContext({ viewport: { width: 1280, height: 800 }, acceptDownloads: false, serviceWorkers: "block" });
    await context.addInitScript(() => {
      document.addEventListener("submit", (e) => {
        if (window.__wtSubmitOpen === true) { window.__wtSubmitOpen = false; return; }
        e.preventDefault(); e.stopImmediatePropagation();
      }, true);
    });
    // The guard hands each page to the browser itself, so Chromium does not know the
    // address of the page and refuses its socket to a private host, its own too. The
    // permission is for a run that lists a private host. In every other run the check
    // stays: it also stops a public name that points to a private address.
    // An old Playwright refuses the unknown permission name; the run goes on without it.
    if (DOMAINS.some(isPrivateHost)) await context.grantPermissions(["local-network-access"]).catch(() => {});
    await context.route("**/*", guard);
    if (typeof context.routeWebSocket !== "function") throw new Error("this playwright cannot guard WebSockets (it needs 1.48 or later)");
    await context.routeWebSocket(/.*/, onSocket);
    page = await context.newPage();
    // A link that opens a new window: follow it there and drop the old page.
    context.on("page", onPopup);
  } catch (e) {
    return finish("error", { reason: `browser start failed: ${oneLine(e.message, 150)}` });
  }

  for (;;) {
    if (st.steps >= MAX_STEPS) return finish("step-cap", { reason: `stopped after ${MAX_STEPS} steps (WEB_TASK_MAX_STEPS) without an answer` });
    if (Date.now() >= deadline) return finish("time-cap", { reason: `stopped by the wall-time cap of ${MAX_S}s (WEB_TASK_MAX_S) without an answer` });
    st.steps += 1;
    const n = st.steps;
    if (st.hop) await followHops(deadline - Date.now());
    st.shotNote = "";
    const { path: obsPath, textTotal } = await observe(n);
    const actPath = join(OUT, `action-${pad(n)}.json`);
    const left = Math.floor((deadline - Date.now()) / 1000);
    if (left < 1) return finish("time-cap", { reason: `stopped by the wall-time cap of ${MAX_S}s (WEB_TASK_MAX_S) without an answer` });
    const d = await runDecide(obsPath, actPath, Math.min(DECIDE_MAX_S, left));
    if (d.code >= 74 && d.code <= 79) {
      return finish("refused-spend", { reason: `the model call was refused before any spend (rc ${d.code}): ${oneLine(d.out.split("\n")[0], 150)}` });
    }
    if (d.killed) {
      if (Date.now() >= deadline) return finish("time-cap", { reason: `stopped by the wall-time cap of ${MAX_S}s (WEB_TASK_MAX_S) during a model step` });
      st.calls += 1;
      st.actions.push({ step: n, action: "none", outcome: "error: the model step timed out" });
      continue;
    }
    if (d.code !== 0) {
      st.calls += 1;
      return finish("error", { reason: `the model step failed (rc ${d.code}): ${oneLine(d.out.split("\n")[0], 150)}` });
    }
    st.calls += 1;
    let a = null;
    try { a = JSON.parse(readFileSync(actPath, "utf8")); } catch { a = null; }
    if (a && a.action === "done") {
      const answer = String(a.answer ?? "").trim();
      if (answer) {
        st.actions.push({ step: n, action: "done", outcome: "ok: answered" });
        return finish("done", { answer });
      }
      st.actions.push({ step: n, action: "done", outcome: "invalid: done needs a non-empty answer" });
      continue;
    }
    if (Date.now() >= deadline) return finish("time-cap", { reason: `stopped by the wall-time cap of ${MAX_S}s (WEB_TASK_MAX_S) without an answer` });
    const outcome = await act(a, deadline - Date.now(), textTotal);
    const rec = { step: n, action: a && typeof a.action === "string" ? a.action : "invalid", outcome };
    const vaultAct = rec.action === "sign_in" || rec.action === "type_otp";
    if (!vaultAct) for (const k of ["url", "ref", "label", "dir"]) if (a && a[k] !== undefined) rec[k] = String(a[k]).slice(0, 300);
    if (a && a.action === "type") rec.text = sanitizeTyped(a.text).slice(0, 80);
    if (st.shotNote) rec.shot = st.shotNote;
    st.actions.push(rec);
    if (st.stop) return finish("error", { reason: `stopped: ${st.stop}` });
    // After a refused navigation the page can sit on the browser's error page:
    // go back to the last allowed page so the next observation is a real one.
    let cur = "";
    try { cur = page.url(); } catch { /* keep empty */ }
    if (/^https?:/.test(cur) && navOk(cur)) st.lastGood = cur;
    else if (cur !== "about:blank" && st.lastGood) await page.goto(st.lastGood, { waitUntil: "domcontentloaded", timeout: SHOT_MS }).catch(() => {});
  }
}

// A stop signal kills the decide child group, then ends the run. A signal
// that comes while finish() already runs exits at once.
for (const sig of ["SIGTERM", "SIGINT", "SIGHUP"]) process.on(sig, () => {
  killDecide();
  if (finished) process.exit(1);
  finish("error", { reason: `stopped by ${sig}` });
});

main().catch((e) => finish("error", { reason: `agent crashed: ${oneLine(e && e.message, 150)}` }));
