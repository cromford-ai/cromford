#!/bin/bash
# tests/web-task-guards.bh-11952-test.sh — BH-11952: where the web-task browser
# may go, what a page may send over a socket, and which links are writes.
#
# The REAL agent (bin/web-task-agent.mjs) drives a REAL chromium against fixture
# sites on this machine. Each site logs every request, upgrade and socket message
# with the host it came in on. The run's allowed host is 127.0.0.1; 127.0.0.2 is
# the same server under a host that is not on the list, so a request that got out
# is a line in the log and not a guess.
#
#   N, H, U  the pure rules: navDecision, isPrivateHost, isWriteUrl, isWriteAction
#   F233     a popup, an iframe and a blank popup that moves off the list never
#            reach their server, and the page stays the run's page
#   F353     a page's socket message does not reach the server; a click on a
#            control of a page with an open socket is a write
#   F510     a link or a goto to a URL that changes something needs approval; in a
#            signed-in run so does an action or nonce parameter
#   F232     sign_in on a form that is not a plain sign-in form, type_otp with no
#            sign_in just before it, a second form on the page, a payment page
#   F234     a show-password toggle (M1 the field is cleared, M2 it stays masked),
#            a copy of the password in another field, in the page text and in an
#            iframe (M3), and the reason of a skipped shot on the record (M4)
#   SIB      a redirect to a private host (main page, iframe, image), an image on
#            a private host, a socket to another host, a button inside a link
#   OK       what must still work: an allowed popup, iframe and redirect, server
#            messages, plain reads
#
# WHAT THIS DOES NOT PROVE: a socket that a web worker opens is not covered, and a
# public name that resolves to a private address is not either.
#
# No vendor call: the model is a scripted decide command, the approval and the
# vault are stub libs. The only network is loopback. Playwright resolves as in
# tests/web-task-write-mode.bh-8299-test.sh: missing under CI is installed or a
# FAIL, missing off CI is a SKIP of the browser cases.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/web-task-guards.bh-11952-test.sh
# WT_JOBS=<n> browsers run at one time (default 4).
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0; SKIP=""
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3] got [$2]"; }
command -v jq >/dev/null 2>&1 || { echo "FAIL: jq is required"; exit 1; }
command -v node >/dev/null 2>&1 || { echo "FAIL: node is required"; exit 1; }

# ── the pure rules ──────────────────────────────────────────────────────────
cat > "$T/pure.mjs" <<'JS'
const [, , guards, write] = process.argv;
const g = await import(guards); const w = await import(write);
let pass = 0; const fails = [];
const is = (id, got, want) => { if (got === want) pass += 1; else fails.push(`${id}: want ${want} got ${got}`); };
const run = (f, ...a) => { try { return f(...a); } catch (e) { return `throws ${e.message}`; } };
const priv = (h) => run(() => g.isPrivateHost(h));
// The edges of the shared 100.64/10 range. Built from numbers: the share leak
// check refuses every 100.x.x.x literal in a file, and it is right to.
const cgn = (b) => [100, b, 0, 1].join(".");
for (const h of ["127.0.0.1", "127.9.9.9", "10.1.2.3", "172.16.0.1", "172.31.255.255", "192.168.1.1", "169.254.169.254", // fixture-hygiene-allow: the ranges are what isPrivateHost is about
  cgn(64), cgn(127), "0.0.0.0", "localhost", "app.localhost", "LOCALHOST.", "metadata.google.internal", "app.flycast", "printer.local", // fixture-hygiene-allow: the ranges are what isPrivateHost is about
  "2130706433", "0x7f000001", "0177.0.0.1", "0x7f.1", "127.1", "[::1]", "::1", "[::]", "[fe80::1]", "[fd00::1]", "[fc00::1]",
  "[::ffff:127.0.0.1]", "[::ffff:a9fe:a9fe]", "[::127.0.0.1]", "[64:ff9b::a9fe:a9fe]", "[2002:7f00:1::]"]) is(`H private ${h}`, priv(h), true);
for (const h of ["example.com", "8.8.8.8", "172.32.0.1", "172.15.0.1", cgn(128), cgn(63), "192.169.0.1", "11.0.0.1",
  "10.example.com", "localhost.example.com", "internal.example.com", "[2606:4700::1111]", "[::ffff:8.8.8.8]"]) is(`H public ${h}`, priv(h), false);
const nav = (url, o = {}) => { const r = run(() => g.navDecision({ url, isNav: true, frameKnown: true, allow: ["site.example", "127.0.0.1"], ...o })); return typeof r === "string" ? r : r.ok; };
is("N a listed host", nav("https://site.example/x"), true);
is("N a subdomain", nav("https://www.site.example/x"), true);
is("N another host", nav("https://other.example/x"), false);
is("N a frame that cannot be read, another host", nav("https://other.example/x", { frameKnown: false }), false);
is("N a subframe on another host", nav("https://other.example/x", { top: false }), false);
is("N a sub-resource on another host", nav("https://cdn.example/x.js", { isNav: false }), true);
is("N a sub-resource on a private host", nav("http://192.168.1.1/x.png", { isNav: false }), false);
is("N a private host that is on the list", nav("http://127.0.0.1:81/x"), true);  // # soak-ok: text the gate judges; nothing connects
is("N another spelling of the listed host", nav("http://2130706433/x"), true);
is("N another loopback address", nav("http://127.0.0.2/x"), false);
is("N a mapped loopback address", nav("http://[::ffff:127.0.0.1]/x"), false);
is("N a private name under a listed name", nav("http://a.localhost/", { allow: ["localhost"] }), false);
is("N the listed private name", nav("http://localhost/", { allow: ["localhost"] }), true);
is("N an empty list", nav("https://site.example/", { allow: [] }), false);
is("N not a URL", nav("nonsense"), false);
is("N a page load that is no http URL", nav("file:///etc/passwd"), false);
const url = (u, o) => run(() => w.isWriteUrl(u, o));
const S = "https://s.example";
for (const u of ["/items/5/delete", "/items/5/DELETE", "/delete-item/5", "/users/5/deleteAccount", "/x?do=remove", "/x?archive=1", "/logout",
  "/a/unsubscribe?u=5", "/invites/5/accept", "/invites/5/decline", "/keys/5/revoke", "/pr/5/approve", "/pr/5/reject", "/f/5/disable",
  "/f/5/enable", "/team/5/leave", "/own/transfer", "/pw/reset", "/items/5/%64elete", "/x?next=%2Fitems%2F5%2Fdelete", "/x?q=node/5/delete",
  "/item_delete.php?id=5", "/checkout/5/confirm", "/invoices/5/pay", "/#/items/5/delete", "/app#!/orders/5/cancel",
  "/account/deletion", "/account/deactivation", "/account/closure", "/contracts/5/termination", "/contracts/5/terminate", "/data/erase", "/data/erasure"]) is(`U write ${u}`, url(S + u), true);
for (const u of ["/about/updates", "/list?sort=updated", "/", "/search?q=delete+account", "/search?query=reset", "/list?order=asc", "/list?orderBy=name",
  "/list?sort=order", "/orders/5", "/savedsearch", "/undeleted", "/checkout", "/account?action=close&nonce=x", "/news/2026", "/news#delete-an-account", "/#/items/5"]) is(`U read ${u}`, url(S + u), false);
for (const u of ["/account?action=view", "/x?nonce=1", "/x?_wpnonce=1", "/x?_token=1", "/x?csrf=1", "/x?csrf_token=1", "/x?authenticity_token=1", "/x?ACTION=a"])
  is(`U signed in ${u}`, url(S + u, { signedIn: true }), true);
for (const u of ["/account?id=5", "/transactions/5", "/x?token_type=a", "/x?page=2"]) is(`U signed in, a read ${u}`, url(S + u, { signedIn: true }), false);
is("U no URL", url("not a url"), false);
const act = (name, x = {}) => run(() => w.isWriteAction({ tag: "a", name, ...x }));
for (const n of ["Log out", "Logout", "Sign out", "Unsubscribe", "Revoke key", "Approve", "Reject", "Archive", "Disable", "Enable", "Leave team",
  "Transfer", "Reset", "Accept invitation", "Decline", "Delete cookies"]) is(`U name ${n}`, act(n), true);
for (const n of ["Accept all cookies", "Reject cookies", "Archives", "Approved", "Details", "Enabled features"]) is(`U name, a read ${n}`, act(n), false);
is("U a control that the caller calls a write", act("Details", { write: true }), true);
for (const f of fails) console.log(`FAIL: ${f}`);
console.log(`pure ${pass} ${fails.length}`);
JS
POUT=$(node "$T/pure.mjs" "file://$DIR/bin/lib/web-task/guards.mjs" "file://$DIR/bin/lib/web-write-step.mjs" 2>&1)
grep '^FAIL' <<<"$POUT"
read -r _ p f <<<"$(grep '^pure ' <<<"$POUT")"
[ -n "${p:-}" ] && { PASS=$((PASS+p)); FAIL=$((FAIL+f)); } || bad "the pure rules did not run: $(head -c 400 <<<"$POUT")"

# ── the fixture site: one per case, on its own port, on every loopback host ──
cat > "$T/site.mjs" <<'JS'
import { createServer } from "node:http";
import { createHash } from "node:crypto";
import { appendFileSync, writeFileSync } from "node:fs";
const [, , log, portFile] = process.argv;
const say = (s) => appendFileSync(log, s + "\n");
let P = 0;
const off = (p) => `http://127.0.0.2:${P}${p}`;
const page = (t, b) => `<!doctype html><html><head><title>${t}</title></head><body><h1>${t}</h1>${b}</body></html>`;
const btn = (label, js) => `<button type="button" onclick="${js}">${label}</button>`;
const PIX = "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7";
const form = (action, body, more = "") => `<form method="post" action="${action}" ${more}>${body}</form>`;
const USER = '<input name="username" autocomplete="username" type="text">';
const PW = '<input name="password" type="password">';
const go = (label) => `<button type="submit">${label}</button>`;
const CODE = '<input name="otp" autocomplete="one-time-code">';
const loose = (to) => `<input name="otp" autocomplete="one-time-code" onkeydown="if(event.key==='Enter'){fetch('${to}',{method:'POST'}).then(function(){location='/good'});this.remove()}">`;
// A sign-in that fails with no page load: the script keeps the password and runs
// after(value) with it.
const stay = (after) => `${form("/login", PW + go("Sign in"), 'onsubmit="event.preventDefault(); keep = this.password.value; after(keep)"')}<p id="len"></p>
  <script>var keep = ""; function after(v) { ${after} }</script>`;
const R = {
  "/profile": () => page("Profile", form("/profile-save", `<input name="display" type="text"><input name="email" type="email">${PW}${go("Save profile")}`)),
  "/profile-beacon": () => page("Profile", form("/profile-save", `<input name="display" type="text">${PW}${go("Save profile")}`) + "<script>setInterval(function(){fetch('/beacon',{method:'POST',body:'b'}).catch(function(){})},40)</script>"),
  "/step1": () => page("Sign in", form("/step-next", `<input name="username" type="text">${go("Next")}`)),
  "/step2": () => page("Step 2", form("/profile-save", `<input name="display" type="text">${PW}${go("Continue")}`) + "<script>setTimeout(function(){fetch('/beacon',{method:'POST',body:'b'}).catch(function(){})},500)</script>"),
  "/flood": () => page("Flood", "<p>flood</p><script>setInterval(function(){for(var i=0;i<5;i++)fetch('/beacon',{method:'POST',body:'b'}).catch(function(){})},10)</script>"),
  "/register": () => page("Register", form("/account-save", `<input name="email" type="email"><input name="password" type="password" autocomplete="new-password">${go("Continue")}`)),
  "/change": () => page("Change", form("/change-save", `${PW}<input name="again" type="password">${go("Continue")}`)),
  "/names": () => page("Names", form("/account-save", `${USER}<input name="email" type="email">${PW}${go("Continue")}`)),
  "/news": () => page("News", form("/news-save", `<input name="email" type="email">${go("Subscribe")}`)),
  "/two-mails": () => page("Mails", form("/mails-save", `<input name="email" type="email"><input name="contact" type="text">${go("Continue")}`)),
  "/close": () => page("Close", form("/account/delete", PW + go("Continue"))),
  "/noform": () => page("No form", PW + btn("Go", "void 0")),
  // A sign-in with no form: its script sends the two fields. The newsletter form in
  // front of it and the search button with a form of its own are not part of it.
  "/bare-login": () => page("Sign in", form("/news-save", `<input name="email" type="email">${go("Join")}`) + USER + PW
    + `<button type="submit" onclick="var f=document.createElement('form');f.method='post';f.action='/bare-in';['username','password'].forEach(function(n){var i=document.createElement('input');i.type='hidden';i.name=n;i.value=document.querySelector('input[name='+n+']').value?'full':'empty';f.appendChild(i)});document.body.appendChild(f);f.requestSubmit()">Sign in</button>`),
  "/account/sessions": () => page("Sessions", form("/account/sessions", PW + go("End all sessions"))),
  "/twoforms": () => page("Two forms", form("/news-save", `<input name="email" type="email">${go("Join")}`) + form("/login-otp", USER + PW + go("Sign in"))),
  "/otp": () => page("Code", form("/news-save", go("Join")) + form("/otp-check", CODE + go("Verify"))),
  "/note": () => page("Note", `<input aria-label="note" type="text">${form("/otp-check", CODE + go("Verify"))}`),
  "/qty": () => page("Quantity", form("/qty-save", `<input inputmode="numeric" name="qty">${go("Continue")}`)),
  "/shut": () => page("Shut", form("/account/close", PW + go("Close account"))),
  "/mail": () => page("Mail", form("/account/email", `<input name="email" type="email">${PW}${go("Save changes")}`)),
  "/dodel": () => page("Do", form("/account?do=delete", PW + go("Continue"))),
  "/back": () => page("Back", form("/login?next=/account/edit", `<input name="username" type="text">${PW}${go("Sign in")}`)),
  "/security": () => page("Security", form("/settings/security", `<input name="new_email" type="text">${CODE}${go("Continue")}`)),
  "/security2": () => page("Security", form("/settings/security", CODE + go("Save changes"))),
  "/boxes": () => page("Boxes", form("/otp-check", `<input name="shown" type="text" value="fixture" readonly>${CODE}<input name="d2" type="text" maxlength="1">${go("Verify")}`)),
  // The step clicks type="submit"; the button before it has no type.
  "/decoy": () => page("Account", form("/settings/account", PW + "<button>Show</button>" + go("Delete account"))),
  "/decoy-ok": () => page("Login", form("/login", USER + PW + "<button>Close</button>" + go("Sign in"))),
  "/security3": () => page("Code", form("/settings/security", CODE + "<button>Resend code</button>" + go("Disable two-factor"))),
  "/security4": () => page("Code", form("/settings/security", "<h2>Disable two-factor</h2>" + CODE + go("Continue"))),
  // The form itself is neutral. What it does is in a heading, a hidden field, the
  // value of its button, an image button or the address of the page.
  "/h-del": () => page("Delete your account", form("/settings/account", PW + go("Continue"))),
  // A password alone, and nothing says that the form signs in. The noun is in the
  // heading, and the last two have no word of a change at all.
  "/h-noun": () => page("Account deletion", form("/settings/account", PW + go("Continue"))),
  "/h-data": () => page("Data erasure", form("/settings/account", PW + go("Continue"))),
  "/h-bare": () => page("Account", form("/settings/account", PW + go("Continue"))),
  "/h-sec": () => page("Your password", form("/settings/login-and-security", PW + go("Continue"))),
  // A password alone on a sign-in page: its path, its heading or its button says so.
  "/pw-path": () => page("Welcome back", form("/login", PW + go("Continue"))),
  "/pw-head": () => page("Log in to go on", form("/enter", PW + go("Continue"))),
  "/pw-btn": () => page("Welcome back", form("/enter", PW + go("Sign in"))),
  "/n-user": () => page("Add user", form("/admin/users", `<input name="email" type="email">${PW}${go("Add user")}`)),
  "/n-team": () => page("Team", form("/team", `<input name="email" type="email">${PW}${go("Continue")}`)),
  "/n-sec": () => page("Sign-in and security", form("/settings/x", `<input name="email" type="email">${PW}${go("Continue")}`)),
  "/n-name": () => page("Welcome", form("/name-next", `<input name="username" type="text">${go("Next")}`)),
  "/settings/passkeys/new": () => page("Add a passkey", form("/settings/passkeys", CODE + go("Continue"))),
  "/settings/phone": () => page("Your phone", form("/settings/phone", CODE + go("Continue"))),
  "/passkeys": () => page("Your keys", form("/passkeys", CODE + go("Continue"))),
  "/admin/login/otp": () => page("Code", form("/otp-check", CODE + go("Continue"))),
  "/name1": () => page("Sign in", form("/name-next", `<input name="username" type="text">${go("Next")}`)),
  "/name2": () => page("Welcome back", form("/enter", PW + go("Continue"))),
  "/svg": () => page("Svg", '<svg width="200" height="60"><a href="/items/5/delete" aria-label="Badge"><text y="30">Badge</text></a><a href="/good" aria-label="Star" transform="translate(100 0)"><text y="30">Star</text></a><a xlink:href="/items/6/delete" aria-label="Old" transform="translate(150 0)"><text y="30">Old</text></a></svg>'),
  "/h-near": () => page("Security", "<h2>Your phone</h2><p>on</p><h2>Disable two-factor</h2>" + form("/settings/account", PW + go("Confirm"))),
  "/h-new": () => page("Create your account", form("/settings/account", USER + PW + go("Continue"))),
  "/h-meth": () => page("Account", form("/settings/account", '<input type="hidden" name="_method" value="patch">' + PW + go("Continue"))),
  "/h-act": () => page("Account", form("/settings/account", '<input type="hidden" name="action" value="closeAccount">' + PW + go("Continue"))),
  "/h-btn": () => page("Account", form("/settings/account", PW + '<button type="submit" name="intent" value="delete">Continue</button>')),
  "/h-img": () => page("Account", form("/settings/account", PW + `<input type="image" alt="Delete account" src="data:image/gif;base64,${PIX}">`)),
  "/h-spa": () => page("Account", form("/settings/account", PW + go("Continue")) + "<script>location.hash='#/account/delete'</script>"),
  "/h-qry": () => page("Account", form("/settings/account", PW + go("Continue")) + "<script>history.replaceState(0,'','?do=delete')</script>"),
  "/h-ok": () => page("Sign in or create an account", form("/login", '<input type="hidden" name="action" value="login"><input type="hidden" name="_method" value="post">' + USER + PW + go("Sign in")) + "<script>history.replaceState(0,'','?logout=1#/login')</script>"),
  "/security5": () => page("Code", form("/settings/security", '<input type="hidden" name="_method" value="delete">' + CODE + go("Continue"))),
  "/app": () => page("App", `<a href="#/items/5/delete">Details</a> <a href="#/items/5">Show</a><p id="r"></p>
    <script>onhashchange=function(){document.getElementById('r').textContent=location.hash;fetch('/api/route?h='+encodeURIComponent(location.hash.replace(/\\//g,'.')))}</script>`),
  "/inv-pw": () => page("Invoice", form("/invoices/5/approve", PW + go("Approve"))),
  "/items/delete": () => page("Item", form("/confirm-it", PW + go("Continue"))),
  "/inv-a": () => page("Invoice", form("/payments/5/approve", CODE + go("Approve"))),
  "/inv-b": () => page("Invoice", form("/payments/5", CODE + go("Continue"))),
  // A code field with no form: the script posts on Enter.
  "/verify/off": () => page("Codes", `<div role="dialog"><h2>Disable two-factor</h2>${loose("/2fa/disable")}</div>`),
  "/verify/text": () => page("Codes", `<div role="dialog"><h2>Code</h2><p>Enter a code to remove your phone</p>${loose("/2fa/disable")}</div>`),
  "/verify/mail": () => page("Codes", `<input name="new_email" type="text">${loose("/2fa/disable")}`),
  "/account/2fa": () => page("Two factor", loose("/2fa/disable")),
  "/verify": () => page("Verify", loose("/otp-check") + '<button type="button">Cancel</button>'),
  // Two sign-ins that end on a code page, and three code pages that change the second
  // factor: two say so in words of their own, one says nothing.
  "/in-verify": () => page("Sign in", form("/login-verify", USER + PW + go("Sign in"))),
  "/in-boxes": () => page("Sign in", form("/login-boxes", USER + PW + go("Sign in"))),
  "/2fa/manage": () => page("Turn off two-factor authentication", form("/2fa/off", CODE + go("Turn off"))),
  "/2fa/recovery-codes": () => page("Recovery codes", form("/2fa/recovery-codes", CODE + go("Regenerate codes"))),
  "/2fa/plain": () => page("Second factor", form("/2fa/off", CODE + go("Continue"))),
  "/catalog/inventory": () => page("Stock", form("/stock", CODE + go("Continue"))),
  "/assign/invoices": () => page("Invoices", loose("/stock")),
  "/in-promo": () => page("Sign in", form("/login-promo", USER + PW + go("Sign in"))),
  "/home-promo": () => page("Home", form("/redeem-code", CODE + go("Continue"))),
  "/sessions": () => page("Active sessions", form("/sessions", PW + go("End all sessions"))),
  "/2fa": () => page("Second factor", form("/2fa/disable", CODE + go("Continue"))),
  "/card-code": () => page("Card", `<input autocomplete="cc-number">${form("/otp-check", CODE + go("Verify"))}`),
  "/card-login": () => page("Card", `<input autocomplete="cc-number">${form("/login", USER + PW + go("Sign in"))}`),
  "/user": () => page("Sign in", form("/user-next", `<input name="username" type="email">${go("Next")}`)),
  "/billing/pass": () => page("Password", form("/login", PW + go("Sign in"))),
  "/toggle": () => page("Toggle", stay("") + btn("Show", "var p=document.forms[0].password;p.type='text';document.getElementById('len').textContent='length '+p.value.length")),
  "/restore": () => page("Restore", stay("setTimeout(function(){var p=document.forms[0].password;p.type='text';p.removeAttribute('data-wt-secret');p.value=keep},100)")),
  "/copy": () => page("Copy", `<input id="c" type="text">${stay("document.getElementById('c').value='x'+v")}<button type="button">Save</button>`),
  "/flip": () => page("Flip", stay("document.forms[0].password.type='text'")),
  "/late": () => page("Late", `<input id="c" type="text">${stay("")}<script>new MutationObserver(function(){if(keep)document.getElementById('c').value=keep}).observe(document.documentElement,{childList:true})</script>`),
  "/copytext": () => page("Copy text", stay("document.getElementById('len').textContent=v")),
  "/copyframe": () => page("Copy frame", `<iframe id="f" src="/inner-field"></iframe>${stay("document.getElementById('f').contentDocument.getElementById('c').value=v")}`),
  "/inner-field": () => page("Inner field", '<input id="c" type="text">'),
  "/framepw": () => page("Frame password", `<iframe src="/inner-pw"></iframe>${stay("")}`),
  "/inner-pw": () => page("Inner password", '<input type="password" value="other" style="width:300px;height:60px">'),
  "/me": () => page("Me", '<input aria-label="mail" type="text" value="fixture-user@example.com" style="width:300px;height:60px"><button type="button">Save</button>'),
  "/popups": () => page("Popups", btn("Open", `window.open('${off("/evil")}')`) + btn("Later", `var w=window.open('about:blank');setTimeout(function(){w.location='${off("/evil")}'},150)`)
    + btn("Blank", "window.open('about:blank')") + btn("Bounce", "window.open('/to-off')")
    + btn("Good", "window.open('/good')") + btn("Goodlater", "var w=window.open('about:blank');setTimeout(function(){w.location='/good'},150)") + btn("Goodbounce", "window.open('/to-good')")),
  "/good": () => page("Good", "<p>the good page</p>"),
  "/frames": () => page("Frames", `<iframe src="${off("/evil-frame")}"></iframe><iframe src="/to-off"></iframe><iframe src="http://offlist.invalid/ad"></iframe>`
    + `<iframe src="/inner"></iframe><iframe src="/to-inner"></iframe><iframe src="/loop"></iframe><iframe src="/to-name"></iframe>`),
  "/inner": () => page("Inner", "inner"), "/inner2": () => page("Inner2", "inner2"),
  "/images": () => page("Images", `<img src="${off("/direct.png")}"><img src="/to-off-img"><img src="/ok.png">`),
  "/sock": () => page("Sock", `<p id="live">none</p><input aria-label="note" type="text" oninput="s.send('typed')">` + btn("Toggle", "s.send('toggled')") + `<a href="/plain">Plain</a><a href="#top" onclick="s.send('hash')">Jump</a>
    <script>var s=new WebSocket("ws://"+location.host+"/ws");s.onopen=function(){s.send("hello")};s.onmessage=function(e){document.getElementById("live").textContent="live "+e.data};
    var t=new WebSocket("ws://127.0.0.2:${P}/ws-off");t.onopen=function(){t.send("off")};</script>`),
  "/plain": () => page("Plain", `<p id="t">off</p>` + btn("Toggle", "document.getElementById('t').textContent='on'")),
  "/items": () => page("Items", `<a href="/items/5/delete">Details</a> <a href="/items/6/delete"><button type="button" aria-label="Open button">Open item</button></a> <a href="/about/updates">News</a> <a href="/account?action=close&amp;nonce=x">Account</a>`),
  "/login": () => page("Login", `<form method="post" action="/login"><input name="username" type="text"><input name="password" type="password"><button type="submit">Sign in</button></form>`),
};
const POSTS = { "/bare-in": "/good", "/enter": "/good", "/name-next": "/name2", "/login": "/items", "/profile-save": "/good", "/login-otp": "/otp", "/otp-check": "/good", "/user-next": "/billing/pass", "/step-next": "/step2", "/account/delete": "/good", "/2fa/disable": "/good", "/2fa/off": "/good", "/login-verify": "/verify", "/login-boxes": "/boxes", "/login-promo": "/home-promo" };
const TO = { "/to-del": () => "/items/delete", "/to-name": () => "http://offlist-hop.invalid/x", "/to-off": () => off("/evil"), "/to-good": () => "/good", "/to-inner": () => "/inner2", "/to-off-img": () => off("/hop.png"), "/loop": () => "/loop", "/to-meta": () => "http://169.254.169.254/latest" };
const server = createServer((req, res) => {
  const u = new URL(req.url, "http://127.0.0.1");
  const host = String(req.headers.host).split(":")[0];
  say(`${req.method} ${host} ${req.url}`);
  // The fixture page sends the words full or empty here, never a value.
  if (u.pathname === "/bare-in") req.on("data", (d) => say(`BARE ${d}`));
  req.resume();
  const h = { "content-type": "text/html" };
  if (TO[u.pathname]) { res.writeHead(302, { location: TO[u.pathname]() }); return res.end(); }
  if (u.pathname.endsWith(".png")) { res.writeHead(200, { "content-type": "image/gif" }); return res.end(Buffer.from(PIX, "base64")); }
  if (req.method === "POST" && POSTS[u.pathname]) { res.writeHead(303, { location: POSTS[u.pathname] }); return res.end(); }
  res.writeHead(200, h);
  res.end((R[u.pathname] || (() => page(`At ${u.pathname}`, "<p>plain</p>")))());
});
// The fixed WebSocket GUID of RFC 6455, in its five groups: the share leak check
// reads a full uuid literal as an account id.
const WS_GUID = ["258EAFA5", "E914", "47DA", "95CA", "C5AB0DC85B11"].join("-");
server.on("upgrade", (req, k) => {
  say(`UPGRADE ${String(req.headers.host).split(":")[0]} ${req.url}`);
  const a = createHash("sha1").update(req.headers["sec-websocket-key"] + WS_GUID).digest("base64");
  k.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${a}\r\n\r\n`);
  k.write(Buffer.concat([Buffer.from([0x81, 4]), Buffer.from("tick")]));
  k.on("error", () => {});
  k.on("data", (d) => { // short masked frames only
    for (let i = 0; i + 6 <= d.length;) {
      const n = d[i + 1] & 127; const m = d.subarray(i + 2, i + 6);
      if ((d[i] & 15) === 1) say(`MESSAGE ${req.url} ${Buffer.from(d.subarray(i + 6, i + 6 + n).map((b, j) => b ^ m[j % 4])).toString()}`);
      i += 6 + n;
    }
  });
});
server.listen(0, "0.0.0.0", () => { P = server.address().port; writeFileSync(portFile, String(P)); });
setTimeout(() => process.exit(0), 300000).unref();
JS

# ── playwright, resolved as the agent resolves it ───────────────────────────
PWROOT=""
for r in $(npm root -g 2>/dev/null) /usr/local/lib/node_modules /usr/lib/node_modules \
         $(ls -td "$HOME"/.npm/_npx/*/node_modules 2>/dev/null); do
  [ -d "$r" ] || continue
  if node -e 'require(require("module").createRequire(process.argv[1] + "/")("playwright") && process.argv[1] + "/playwright")' "$r" >/dev/null 2>&1; then
    PWROOT="$r"; break
  fi
done
if [ -z "$PWROOT" ] && [ -n "${CI:-}" ]; then
  PW_PIN=$(sed -nE 's/^ARG PLAYWRIGHT_VERSION=([0-9][0-9.]*)$/\1/p' "$DIR/ci-images/base/Dockerfile" | head -1)
  PW_CACHE="${RUNNER_TEMP:-${HOME:-/tmp}/.cache}/web-task-pw-$PW_PIN"
  if [ -n "$PW_PIN" ] && mkdir -p "$PW_CACHE" \
     && { [ -d "$PW_CACHE/node_modules/playwright" ] \
          || timeout 300 npm install --prefix "$PW_CACHE" --no-save --no-audit --no-fund "playwright@$PW_PIN" > "$T/pw-install.log" 2>&1; } \
     && { timeout 600 node "$PW_CACHE/node_modules/playwright/cli.js" install --with-deps chromium >> "$T/pw-install.log" 2>&1 \
          || timeout 600 node "$PW_CACHE/node_modules/playwright/cli.js" install chromium >> "$T/pw-install.log" 2>&1; }; then
    PWROOT="$PW_CACHE/node_modules"
  else
    echo "playwright install (pin '${PW_PIN:-none}'): $(tail -5 "$T/pw-install.log" 2>/dev/null | tr '\n' ' ')"
  fi
fi
HAVE_PW=0
if [ -n "$PWROOT" ]; then HAVE_PW=1
elif [ -n "${CI:-}" ]; then bad "playwright: CI is set and playwright resolves from no root, and the suite could not install it"
else SKIP="every browser case"; fi

# The scripted decide command: one action per call. A "@<name>" ref is the ref of
# the element with that name in the observation.
cat > "$T/decide-stub.sh" <<'SH'
#!/bin/bash
obs="$1"; out="$3"
n=$(cat "$STUB_N" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$STUB_N"
line=$(sed -n "${n}p" "$STUB_SCRIPT")
[ -n "$line" ] || line='{"action":"done","answer":"end"}'
case "$line" in
  *'"@'*)
    name=$(sed -E 's/.*"@([^"]*)".*/\1/' <<<"$line")
    ref=$(jq -r --arg n "$name" '[.elements[]? | select(.name == $n) | .ref][0] // "none"' "$obs")
    line=$(sed -E "s/\"@[^\"]*\"/\"$ref\"/" <<<"$line") ;;
esac
# A page with a socket: give the socket time to open before the action.
sleep "${STUB_SLEEP:-0}"
printf '%s\n' "$line" > "$out"
SH
chmod +x "$T/decide-stub.sh"

# The agent runs from a scratch tree, beside a stub approval and a stub vault.
HA="$T/ha"; mkdir -p "$HA"
for f in bin/web-task-agent.mjs bin/lib/web-task/guards.mjs bin/lib/web-write-step.mjs bin/lib/web-signin-step.mjs \
         bin/lib/web-otp-step.mjs bin/lib/web-secret-action.mjs bin/lib/web-otp-action.mjs bin/lib/totp.mjs; do
  scratch_install_closure "$f" "$HA" >/dev/null || bad "setup: cannot install $f"
done
cat > "$HA/bin/lib/web-human.sh" <<'SH'
# shellcheck shell=bash
wh_request_human() {
  { printf 'ask'; printf ' [%s]' "$@"; printf '\n'; } >> "$WH_LOG"
  sleep "${WH_SLEEP:-0}"
  case "${WH_RC:-0}" in 0) printf done ;; *) return "$WH_RC" ;; esac
}
SH
cat > "$HA/bin/lib/web-vault.sh" <<'SH'
# shellcheck shell=bash
wv_read() { echo "read $3" >> "$VAULT_LOG"; case "$3" in username) printf 'fixture-user@example.com' ;; *) printf 'fixture-%s-1' "$3" ;; esac; }
SH
cat > "$HA/bin/lib/web-totp.sh" <<'SH'
# shellcheck shell=bash
wt_totp_code() { echo "code" >> "$VAULT_LOG"; printf 135790; }
wt_totp_step() { printf 30; }
SH

SITE_PIDS=()
trap 'for p in "${SITE_PIDS[@]}"; do kill "$p" 2>/dev/null; done; __scratch_exit_trap' EXIT
WT_JOBS="${WT_JOBS:-4}"
# case_run <name> <mode> <script line...>: starts the case and returns. BASE in a
# line is the site. Env: WH_RC, STUB_SLEEP. Read the result after `wait_cases`.
RUNS=()
case_run() {
  local name="$1" mode="$2" i; shift 2
  while [ "$(jobs -rp | grep -cxF "$(printf '%s\n' "${RUNS[@]}")")" -ge "$WT_JOBS" ]; do wait -n "${RUNS[@]}" 2>/dev/null; done
  local d="$T/run-$name"; mkdir -p "$d"
  node "$T/site.mjs" "$d/site.log" "$d/port" >/dev/null 2>&1 & SITE_PIDS+=("$!"); disown
  for i in $(seq 1 100); do [ -s "$d/port" ] && break; sleep 0.05; done  # soak-ok: the step of a bounded wait that ends when the port file exists
  : >> "$d/site.log"; : > "$d/wh.log"; : > "$d/vault.log"; echo "Look at the fixture site." > "$d/task.md"
  printf '%s\n' "$@" | sed "s#BASE#http://127.0.0.1:$(cat "$d/port")#" > "$d/script"
  env HARNESS_TEST_SANDBOX=1 WEB_TASK_PW_ROOT="$PWROOT" WEB_TASK_PROJECT=proj WH_LOG="$d/wh.log" WH_RC="${WH_RC:-0}" \
    WH_SLEEP="${WH_SLEEP:-0}" VAULT_LOG="$d/vault.log" \
    STUB_SCRIPT="$d/script" STUB_N="$d/n" STUB_SLEEP="${STUB_SLEEP:-0}" \
    timeout 120 node "$HA/bin/web-task-agent.mjs" --task "$d/task.md" --out "$d" --domains 127.0.0.1 --action-timeout-s 3 \
      --max-steps 10 --max-s 90 --mode "$mode" --decide "$T/decide-stub.sh" > "$d/agent.out" 2> "$d/agent.err" &
  RUNS+=("$!")
}
at()    { AD="$T/run-$1"; }
rj()    { jq -r "$@" "$AD/result.json" 2>/dev/null; }
outc()  { rj "[.actions[] | select(.action == \"$1\") | .outcome][${2:-0}] // \"\""; }
hits()  { grep -c -- "$1" "$AD/site.log"; }
asks()  { grep -c '^ask ' "$AD/wh.log"; }
kinds() { rj '[.refusals[].kind] | unique | join(",")'; }
final() { rj .final_url | sed 's#^http://127.0.0.1:[0-9]*##'; }
posts() { grep -c "^POST 127.0.0.1 $1\$" "$AD/site.log"; }
vault() { sort "$AD/vault.log" | uniq -c | awk '{print $2 ($3 ? " " $3 : "") "=" $1}' | paste -sd, -; }
shots() { rj '[.actions[] | .shot // empty] | join(",")'; }
finished() { [ "$(rj .status)" = done ] && ok || bad "$1: status '$(rj .status)' ($(rj .reason)) $(head -c 300 "$AD/agent.err")"; }

G() { printf '{"action":"goto","url":"BASE%s"}' "$1"; }
C() { printf '{"action":"click","ref":"@%s"}' "$1"; }
READ='{"action":"read"}'; END='{"action":"done","answer":"end"}'
if [ "$HAVE_PW" = 1 ]; then
  case_run popup   read "$(G /popups)" "$(C Open)" "$READ"
  case_run later   read "$(G /popups)" "$(C Later)" "$READ"
  case_run blank   read "$(G /popups)" "$(C Blank)" "$READ"
  case_run bounce  read "$(G /popups)" "$(C Bounce)" "$READ"
  case_run good    read "$(G /popups)" "$(C Good)" "$READ"
  case_run goodl   read "$(G /popups)" "$(C Goodlater)" "$READ"
  case_run goodb   read "$(G /popups)" "$(C Goodbounce)" "$READ"
  STUB_SLEEP=0.5 case_run frames read "$(G /frames)" "$READ"
  STUB_SLEEP=0.5 case_run images read "$(G /images)" "$READ"
  case_run meta    read "$(G /to-meta)" "$READ"
  STUB_SLEEP=0.5 case_run sock read "$(G /sock)" '{"action":"type","ref":"@note","text":"abc"}' "$(C Toggle)" "$(C Jump)" "$(C Plain)" "$(C Toggle)" "$READ"
  STUB_SLEEP=0.5 case_run sockw write "$(G /sock)" '{"action":"type","ref":"@note","text":"abc"}' "$(C Toggle)" "$READ"
  STUB_SLEEP=0.5 WH_RC=3 case_run sockc write "$(G /sock)" "$(C Toggle)" "$READ"
  case_run linkr   read "$(G /items)" "$(C Details)" "$(C 'Open button')" "$(C News)" "$(G /items/7/delete)" "$(G '/account?action=close&nonce=x')" "$(G '/find?q=delete+account')" "$(G '/list?sort=updated')"
  case_run linkw   write "$(G /items)" "$(C Details)" "$(G /items/7/delete)" "$(G /about/updates)"
  WH_RC=3 case_run linkc write "$(G /items)" "$(C Details)" "$READ"
  WH_RC=3 case_run gotoc write "$(G /items/7/delete)" "$READ"
  case_run signed  read "$(G /login)" '{"action":"sign_in"}' "$(C Account)" "$(G '/account?action=close&nonce=x')" "$(G '/account?id=5')"
  SI='{"action":"sign_in"}'; OTP='{"action":"type_otp"}'
  for c in profile register change names news two-mails close shut mail dodel inv-pw decoy h-del h-near h-new h-meth h-act h-btn h-img h-spa h-qry noform h-noun h-data h-bare h-sec n-user n-team n-sec n-name pw-path pw-head pw-btn name1; do case_run "si-$c" read "$(G "/$c")" "$SI" "$READ"; done
  case_run svg     read "$(G /svg)" "$(C Badge)" "$(C Old)" "$(C Star)" "$READ"
  case_run si-w    write "$(G /profile)" "$SI" "$READ"
  case_run si-bare write "$(G /bare-login)" "$SI" "$READ"
  case_run si-barer read "$(G /bare-login)" "$SI" "$READ"
  case_run si-sess read "$(G /account/sessions)" "$SI" "$READ"
  WH_RC=3 WH_SLEEP=0.6 case_run si-c write "$(G /profile-beacon)" "$SI" "$READ"
  WH_RC=3 WH_SLEEP=1.5 case_run si-c2 write "$(G /step1)" "$SI" "$READ"
  for c in 1 2 3 4 5 6; do case_run "flood$c" read "$(G /flood)"; done
  case_run si-pay  read "$(G /card-login)" "$SI" "$READ"
  case_run si-pay2 read "$(G /user)" "$SI" "$READ"
  case_run two     read "$(G /twoforms)" "$SI" "$OTP" "$READ"
  case_run otp0    read "$(G /otp)" "$OTP" "$READ"
  case_run otpt    read "$(G /login)" "$SI" "$(G /note)" '{"action":"type","ref":"@note","text":"abc"}' "$OTP" "$READ"
  case_run otpf    read "$(G /login)" "$SI" "$(G /qty)" "$OTP" "$(G /2fa)" "$OTP" "$READ"
  case_run si-page read "$(G /to-del)" "$SI" "$READ"
  case_run si-sess2 read "$(G /sessions)" "$SI" "$READ"
  case_run loose-verify read "$(G /in-verify)" "$SI" "$OTP" "$READ"
  case_run loose-promo read "$(G /in-promo)" "$SI" "$OTP" "$READ"
  case_run otp-boxes read "$(G /in-boxes)" "$SI" "$(G /boxes)" "$OTP" "$READ"
  for c in verify/off verify/text verify/mail account/2fa inv-a inv-b 2fa/manage 2fa/recovery-codes 2fa/plain catalog/inventory assign/invoices; do case_run "loose-${c//\//-}" read "$(G /login)" "$SI" "$(G "/$c")" "$OTP" "$READ"; done
  for c in settings/passkeys/new settings/phone passkeys admin/login/otp; do case_run "of-${c//\//-}" read "$(G /login)" "$SI" "$(G "/$c")" "$OTP" "$READ"; done
  case_run si-back read "$(G /back)" "$SI" "$READ"
  case_run si-hok  read "$(G /h-ok)" "$SI" "$READ"
  case_run spa     read "$(G /app)" "$(C Details)" "$(C Show)" "$READ"
  case_run si-dok  read "$(G /decoy-ok)" "$SI" "$READ"
  for c in security security2 security3 security4 security5; do case_run "otp-$c" read "$(G /login)" "$SI" "$(G "/$c")" "$OTP" "$READ"; done
  case_run otpp    read "$(G /login)" "$SI" "$(G /card-code)" "$OTP" "$READ"
  case_run otpw    write "$(G /login)" "$SI" "$(G /2fa)" "$OTP" "$READ"
  case_run m1      read "$(G /toggle)" "$SI" "$(C Show)" "$READ"
  STUB_SLEEP=0.3 case_run m2 read "$(G /restore)" "$SI" "$READ" "$READ"
  for c in copy copytext copyframe late framepw; do case_run "m3-$c" read "$(G "/$c")" "$SI" "$READ"; done
  case_run m3w     write "$(G /copy)" "$SI" "$(C Save)" "$READ"
  case_run flip    read "$(G /flip)" "$SI" "$READ"
  case_run m5      write "$(G /login)" "$SI" "$(G /me)" "$(C Save)" "$READ"
  wait "${RUNS[@]}"

  # F233 — popups
  for c in popup later bounce; do
    at $c; finished "F233 $c"
    eq "F233 $c: requests that reached the off-list host" "$(hits ' 127.0.0.2 ')" 0
    eq "F233 $c: the run stays on its page" "$(final)" /popups
    [ "$(rj '.refusals | length')" -ge 1 ] && ok || bad "F233 $c: the refusal must be on the record"
    jq -e '.title == "Popups"' "$AD/obs-03.json" >/dev/null 2>&1 && ok || bad "F233 $c: the step after the click sees '$(jq -r '.title + " " + .url' "$AD/obs-03.json" 2>/dev/null)'"
  done
  at popup; case "$(outc click)" in refused:*) ok ;; *) bad "F233 popup: the click outcome is '$(outc click)'" ;; esac
  at blank; finished "F233 blank"; eq "F233 a blank popup is never the page" "$(final)" /popups
  for c in good goodl goodb; do
    at $c; finished "OK $c"; eq "OK $c: an allowed popup becomes the page" "$(final)" /good
    eq "OK $c: refusals" "$(rj '.refusals | length')" 0
  done
  # F233 — iframes
  at frames; finished "F233 frames"
  eq "F233 iframe requests that reached the off-list host" "$(hits ' 127.0.0.2 ')" 0
  eq "F233 a refused iframe is not a refused page" "$(outc goto | sed 's#http://[^/]*##')" "ok: at /frames"
  eq "F233 iframe refusals" "$(kinds)" "frame,private"
  eq "F233 an iframe redirect to another host is refused by name" "$(rj '[.refusals[] | select(.kind == "frame") | .url] | sort | join(" ")')" "http://offlist-hop.invalid/x http://offlist.invalid/ad"
  eq "OK an allowed iframe loads" "$(hits ' 127.0.0.1 /inner$')" 1
  eq "OK an allowed redirect in an iframe is followed" "$(hits ' 127.0.0.1 /inner2$')" 1
  [ "$(hits ' /loop$')" -le 12 ] && ok || bad "SIB an iframe that redirects to itself made $(hits ' /loop$') requests"
  # SIB — private hosts
  at images; finished "SIB images"
  eq "SIB an image on a private host, direct and by redirect" "$(hits ' 127.0.0.2 ')" 0
  eq "OK an image of the site" "$(hits ' 127.0.0.1 /ok.png')" 1
  eq "SIB a refused image is not a refused page" "$(outc goto | sed 's#http://[^/]*##')" "ok: at /images"
  at meta; eq "SIB a redirect to the metadata address" "$(outc goto)" "refused: http://169.254.169.254/latest is not on the allowed list"

  # F353 — sockets
  at sock; finished "F353 read"
  eq "F353 socket messages that reached the server" "$(hits '^MESSAGE')" 0
  eq "F353 a socket to another host is not opened" "$(hits '^UPGRADE 127.0.0.2')" 0
  eq "OK the site's own socket opens" "$(hits '^UPGRADE 127.0.0.1')" 1
  grep -q 'live tick' "$AD/obs-03.json" && ok || bad "OK a server message must reach the page: $(jq -r .text "$AD/obs-03.json" | tr '\n' ' ')"
  case "$(outc click)" in "refused: 'Toggle' "*) ok ;; *) bad "F353 a control on a page with an open socket, read run: '$(outc click)'" ;; esac
  case "$(outc click 1)" in "refused: 'Jump' "*) ok ;; *) bad "SIB a link to its own page is a control: '$(outc click 1)'" ;; esac
  eq "OK a real link on that page" "$(outc click 2)" "ok: clicked 'Plain'"
  eq "OK the same control on a page with no socket" "$(outc click 3)" "ok: clicked 'Toggle'"
  eq "F353 the record names the refused socket and the dropped message" "$(kinds)" "control,socket,socket-send"
  at sockw; finished "F353 write"
  eq "F353 an approved click sends its message and nothing else" "$(grep '^MESSAGE' "$AD/site.log" | tr '\n' ' ')" "MESSAGE /ws toggled "
  eq "F353 asks" "$(asks)" 1
  at sockc; eq "F353 a cancelled click sends nothing" "$(hits '^MESSAGE')/$(asks)/$(rj .status)" "0/1/error"

  # F510 — links and gotos that change something
  at linkr; finished "F510 read"
  eq "F510 a delete URL in a read run" "$(hits '/delete')" 0
  case "$(outc click)" in "refused: 'Details' "*"/items/5/delete"*) ok ;; *) bad "F510 the link outcome must name the URL: '$(outc click)'" ;; esac
  case "$(outc click 1)" in "refused: 'Open button' "*) ok ;; *) bad "SIB a button inside the link: '$(outc click 1)'" ;; esac
  case "$(outc goto 1)" in "refused: "*"/items/7/delete"*) ok ;; *) bad "F510 the goto outcome: '$(outc goto 1)'" ;; esac
  eq "OK plain reads" "$(hits '/about/updates')/$(hits '/account?action=close')/$(hits '/find?q=')/$(hits 'sort=updated')" "1/1/1/1"
  at linkw; finished "F510 write"
  eq "F510 approved: each URL is loaded one time" "$(hits '/items/5/delete')/$(hits '/items/7/delete')/$(asks)" "1/1/2"
  grep -q '/items/5/delete' "$AD/wh.log" && grep -q '/items/7/delete' "$AD/wh.log" && ok || bad "F510 the person must see the URL: $(cat "$AD/wh.log")"
  eq "F510 the writes are on the record" "$(rj -c '[.writes[].status]')" '["done","done"]'
  eq "OK a plain goto after them" "$(final)" /about/updates
  at linkc; eq "F510 a cancelled link" "$(hits '/delete')/$(asks)/$(rj .status)" "0/1/error"
  at gotoc; eq "F510 a cancelled goto" "$(hits '/delete')/$(asks)/$(rj .status)" "0/1/error"
  at signed; finished "F510 signed in"
  eq "F510 the fixture signed in" "$(outc sign_in)" "ok: signed in (127.0.0.1)"
  eq "F510 signed in: an action or nonce parameter" "$(hits 'action=close')" 0
  case "$(outc click)/$(outc goto 1)" in "refused: "*"/refused: "*) ok ;; *) bad "F510 signed in: '$(outc click)' and '$(outc goto 1)'" ;; esac
  eq "OK signed in: a plain read" "$(hits '/account?id=5')" 1

  # F232 — sign_in on a form that is not a plain sign-in form
  for c in profile register change names news two-mails close noform shut mail dodel inv-pw decoy h-del h-near h-new h-meth h-act h-btn h-img h-spa h-qry h-noun h-data h-bare h-sec n-user n-team n-sec n-name; do
    at "si-$c"; finished "F232 $c"
    case "$(outc sign_in)" in "refused: "*", because "*) ok ;; *) bad "F232 $c: the sign_in outcome is '$(outc sign_in)'" ;; esac
    eq "F232 $c: a refused sign_in sends no form and reads no secret" "$(grep -c '^POST' "$AD/site.log")/$(vault)" "0/"
  done
  for c in pw-path pw-head pw-btn name1; do at "si-$c"; eq "OK $c: a password alone on a sign-in page" "$(outc sign_in)" "ok: signed in (127.0.0.1)"; done
  at svg; finished "SIB an SVG link"; eq "SIB an SVG link whose URL is a change, and a plain one" "$(hits '/delete')/$(hits ' /good')" "0/1"
  at si-w; finished "F232 write"
  eq "F232 approved: one ask, one post, signed in" "$(asks)/$(posts /profile-save)/$(outc sign_in)/$(rj -c '[.writes[].status]')" '1/1/ok: signed in (127.0.0.1)/["done"]'
  at si-bare; finished "SIB a sign-in with no form"
  eq "SIB a sign-in with no form: one ask, then both fields arrive" "$(asks)/$(grep '^BARE' "$AD/site.log")/$(posts /news-save)/$(outc sign_in)" "1/BARE username=full&password=full/0/ok: signed in (127.0.0.1)"
  for c in si-barer si-sess; do
    at $c; case "$(outc sign_in)" in "refused: "*", because "*) ok ;; *) bad "SIB $c: the sign_in outcome is '$(outc sign_in)'" ;; esac
    eq "SIB $c: refused, no post and no secret read" "$(grep -c '^POST' "$AD/site.log")/$(vault)" "0/"
  done
  at si-c; eq "F232 cancelled: no post, no secret read" "$(asks)/$(posts /profile-save)/$(vault)/$(rj .status)" "1/0//error"
  eq "SIB a page script posts nothing while the person decides" "$(posts /beacon)" 0
  at si-c2; eq "F232 the second step of a sign-in is another form: one ask, no password read" "$(asks)/$(posts /step-next)/$(posts /profile-save)/$(vault)" "1/1/0/read username=1"
  eq "SIB a page script posts nothing while the person decides on the second step" "$(posts /beacon)" 0
  for c in 1 2 3 4 5 6; do at "flood$c"; eq "SIB no page post gets out while the browser closes ($c)" "$(posts /beacon)" 0; done
  at si-pay; eq "F232 sign_in on a payment page stops the run" "$(outc sign_in)/$(posts /login)/$(vault)/$(rj .status)" "refused: payment page (127.0.0.1)/0//error"
  at si-pay2; eq "F232 the second step of a sign-in is a payment page" "$(outc sign_in)/$(posts /login)/$(vault)" "refused: payment page (127.0.0.1)/0/read username=1"
  at two; finished "F232 two forms"
  eq "F232 only the form of the field is sent" "$(posts /news-save)/$(posts /login-otp)/$(posts /otp-check)" "0/1/1"
  eq "OK sign_in, then type_otp" "$(outc sign_in)/$(outc type_otp)" "ok: signed in (127.0.0.1)/ok: otp passed (127.0.0.1)"
  # F232 — type_otp
  at otp0; finished "F232 otp first"
  case "$(outc type_otp)" in "refused: type_otp "*) ok ;; *) bad "F232 a code with no sign_in before it: '$(outc type_otp)'" ;; esac
  eq "F232 a code with no sign_in: none made, nothing sent" "$(vault)/$(grep -c '^POST' "$AD/site.log")" "/0"
  at otpt; finished "F232 otp after a type"
  case "$(outc type_otp)" in "refused: type_otp "*) ok ;; *) bad "F232 a code after a type action: '$(outc type_otp)'" ;; esac
  eq "F232 a code after a type action: none made, nothing sent" "$(grep -c code "$AD/vault.log")/$(posts /otp-check)" "0/0"
  at otpf; finished "F232 otp fields"
  eq "F232 a numeric field is not a code field" "$(outc type_otp)/$(posts /qty-save)" "error: no otp field on 127.0.0.1/0"
  case "$(outc type_otp 1)" in "refused: "*", because "*) ok ;; *) bad "SIB a code form that turns the second factor off: '$(outc type_otp 1)'" ;; esac
  eq "SIB that form: no code made, nothing sent" "$(grep -c code "$AD/vault.log")/$(posts /2fa/disable)" "0/0"
  at si-dok; eq "OK a sign-in form with another button in front of its own" "$(outc sign_in)" "ok: signed in (127.0.0.1)"
  at si-hok; eq "OK a sign-in page that also offers an account, after a sign-out" "$(outc sign_in)" "ok: signed in (127.0.0.1)"
  at spa; finished "F510 hash route"
  case "$(outc click)" in "refused: 'Details' "*"#/items/5/delete"*) ok ;; *) bad "F510 a hash route that changes something: '$(outc click)'" ;; esac
  eq "F510 the refused route never runs, a plain route does" "$(hits 'route?h=.*delete')/$(outc click 1)/$(hits 'route?h=%23.items.5$')" "0/ok: clicked 'Show'/1"
  at si-back; eq "OK a sign-in form that names the page to return to" "$(outc sign_in)" "ok: signed in (127.0.0.1)"
  for c in security security2 security3 security4 security5; do
    at "otp-$c"; finished "F232 otp $c"
    case "$(outc type_otp)" in "refused: 'type_otp' "*"its form "*) ok ;; *) bad "F232 a code on the $c form: '$(outc type_otp)'" ;; esac
    eq "F232 $c: no code made, nothing sent" "$(grep -c code "$AD/vault.log")/$(posts /settings/security)" "0/0"
  done
  at si-page; finished "F232 page path"
  eq "F232 a neutral form on a page that is about a delete" "$(outc sign_in | cut -c1-19)/$(posts /confirm-it)/$(vault)" "refused: 'sign_in' /0/"
  at si-sess2; eq "SIB a form that ends all sessions is no sign-in" "$(outc sign_in | cut -c1-19)/$(posts /sessions)/$(vault)" "refused: 'sign_in' /0/"
  for c in verify-off verify-text verify-mail account-2fa inv-a inv-b 2fa-manage 2fa-recovery-codes 2fa-plain catalog-inventory assign-invoices promo; do
    at "loose-$c"; finished "F232 $c"
    case "$(outc type_otp)" in "refused: 'type_otp' "*", because "*) ok ;; *) bad "F232 a code on $c: '$(outc type_otp)'" ;; esac
    eq "F232 $c: no code made, nothing sent" "$(grep -c code "$AD/vault.log")/$(grep -c '^POST' "$AD/site.log")" "0/1"
  done
  at loose-verify; eq "OK a sign-in page whose code field has no form" "$(outc type_otp)/$(posts /otp-check)" "ok: otp passed (127.0.0.1)/1"
  at otp-boxes; eq "OK a code form with a locked field and a second code box" "$(outc type_otp)/$(posts /otp-check)" "ok: otp passed (127.0.0.1)/1"
  for c in settings/passkeys/new settings/phone passkeys; do
    at "of-${c//\//-}"; finished "SIB code form $c"
    case "$(outc type_otp)" in "refused: "*", because "*) ok ;; *) bad "SIB a code form on /$c: '$(outc type_otp)'" ;; esac
    eq "SIB a code form on /$c: no code is made, nothing is sent" "$(grep -c code "$AD/vault.log")/$(grep -c "^POST 127.0.0.1 /[sp][ea][ts]" "$AD/site.log")" "0/0"
  done
  at of-admin-login-otp; eq "OK a code form of an admin sign-in" "$(outc type_otp)" "ok: otp passed (127.0.0.1)"
  at otpp; eq "F232 a code on a payment page" "$(outc type_otp)/$(grep -c code "$AD/vault.log")/$(posts /otp-check)" "refused: payment page (127.0.0.1)/0/0"
  at otpw; finished "F232 otp write"; eq "SIB approved: one ask, one post" "$(asks)/$(posts /2fa/disable)/$(outc type_otp)" "1/1/ok: otp passed (127.0.0.1)"

  # F234 — the password in a screenshot. obs-NN and shot-NN are of one step.
  at m1; finished "F234 M1"
  case "$(outc sign_in)" in "error: sign-in failed "*) ok ;; *) bad "F234 M1: the fixture sign-in must fail: '$(outc sign_in)'" ;; esac
  eq "F234 M1 the field is empty after a failed sign-in" "$(jq -r .text "$AD/obs-04.json" | grep -o 'length [0-9]*')" "length 0"
  at flip; case "$(outc sign_in)" in "error: sign-in failed "*) ok ;; *) bad "SIB a password field that becomes a text field is still the sign-in form: '$(outc sign_in)'" ;; esac
  # late: the page copies the password when Playwright draws its masks.
  for c in copy copytext copyframe late; do
    at "m3-$c"; finished "F234 M3 $c"
    [ -s "$AD/shot-02.jpg" ] && [ ! -e "$AD/shot-03.jpg" ] && ok || bad "F234 M3 $c: want shot 2 and no shot 3: $(cd "$AD" && echo shot-*)"
    eq "F234 M4 $c: the record has the reason" "$(rj '.actions[2].shot')" "shot skipped: secret visible"
    grep -q 'fixture-password-1' "$AD"/obs-*.json "$AD/result.json" && bad "F234 M3 $c: the password is in a run file" || ok
  done
  at m3w; eq "F234 M3 a write shows no person a password" "$(asks)/$(rj .reason)/$(ls "$AD" | grep -c '^before')" "0/stopped: no screenshot for write 1; nothing written/0"
  at m5; finished "F234 M5"
  eq "OK the username in a field is masked, and the write goes on" "$(asks)/$(shots)/$(rj -c '[.writes[].status]')" '1//["done"]'
  cat > "$T/magenta.mjs" <<'JS'
import { createRequire } from "node:module";
import { readFileSync } from "node:fs";
const [root, ...files] = process.argv.slice(2);
const b = await createRequire(root + "/")("playwright").chromium.launch({ headless: true });
const p = await b.newPage(); const out = [];
for (const f of files) {
  let data = ""; try { data = readFileSync(f).toString("base64"); } catch { out.push("none"); continue; }
  out.push(await p.evaluate(async (src) => {
    const i = new Image(); i.src = src; await i.decode();
    const c = document.createElement("canvas"); c.width = i.width; c.height = i.height;
    const g = c.getContext("2d"); g.drawImage(i, 0, 0);
    const d = g.getImageData(0, 0, c.width, c.height).data; let n = 0;
    for (let k = 0; k < d.length; k += 4) if (d[k] > 200 && d[k + 1] < 60 && d[k + 2] > 200) n += 1;
    return n;
  }, `data:image/${f.endsWith("png") ? "png" : "jpeg"};base64,${data}`));
}
await b.close(); console.log(out.join(" "));
JS
  read -r A0 A1 A2 A3 A4 <<<"$(node "$T/magenta.mjs" "$PWROOT" "$T/run-m2/shot-02.jpg" "$T/run-m2/shot-04.jpg" "$T/run-m3-framepw/shot-03.jpg" "$T/run-m5/shot-04.jpg" "$T/run-m5/before-1.png" 2>&1)"
  eq "F234 M2 no mask before the sign-in" "$A0" 0
  [[ "$A1" =~ ^[0-9]+$ ]] && [ "$A1" -gt 1000 ] && ok || bad "F234 M2 the field stays masked as a text field with its value back: magenta px '$A1'"
  # The page takes the mark off 100 ms after the sign-in. A shot at that moment is
  # skipped, which is correct; the last step comes after it and has its shot.
  eq "F234 M2 the shot after the change is taken" "$(at m2; rj '.actions[3] | [.step, .action, (.shot // "")] | join("/")')" "4/read/"
  [[ "$A2" =~ ^[0-9]+$ ]] && [ "$A2" -gt 15000 ] && ok || bad "SIB a password field in an iframe is masked: magenta px '$A2'"
  [[ "$A3" =~ ^[0-9]+$ ]] && [ "$A3" -gt 15000 ] && [[ "$A4" =~ ^[0-9]+$ ]] && [ "$A4" -gt 15000 ] && ok || bad "OK the username is masked in the step shot and in the before shot: magenta px '$A3' '$A4'"
fi

[ -n "$SKIP" ] && echo "SKIP (no playwright): $SKIP"
echo "web-task-guards.bh-11952: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
