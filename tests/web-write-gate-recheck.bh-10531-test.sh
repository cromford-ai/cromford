#!/bin/bash
# tests/web-write-gate-recheck.bh-10531-test.sh — BH-10531 item 12 (BH-10555
# G9): an approved write re-checks the page before it acts.
# createWriteGate().gate(page, desc, act, validate) of bin/lib/web-write-step.mjs
# reads the page again after the approval: the URL, validate() and the payment
# state. A change gives `stopped: ... nothing written` and act() is not called.
#
#   V1  unchanged page, validate() true: act runs once, the write is recorded
#   V2  the URL changes while the approval waits: stopped, act not called
#   V3  validate() answers false: stopped, act not called
#   V4  validate() throws: stopped, act not called
#   V5  a card field shows up on a host not on the allow-list: stopped
#   V6  the same card field on an allow-listed host: act runs once
#   V7  no validate given (a caller of the old shape): unchanged page acts once
#   V8  bin/web-task-agent.mjs passes a validate to the gate for a write click
#
# A fake page object (no browser, no network) and an injected approve, shoot
# and sleep: 0 vendor calls, no wall clock.
# Run from anywhere: tests/web-write-gate-recheck.bh-10531-test.sh (exit 0 = pass)
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
MOD="$DIR/bin/lib/web-write-step.mjs"
AGENT="$DIR/bin/web-task-agent.mjs"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }

for f in "$MOD" "$AGENT"; do
  [ -s "$f" ] && ok "source exists: ${f#"$DIR"/}" || bad "missing source ${f#"$DIR"/}"
done
command -v node >/dev/null 2>&1 || { echo "SKIP: node missing"; [ "$FAIL" = 0 ]; exit; }
if [ "$FAIL" != 0 ]; then echo "web-write-gate-recheck: $PASS passed, $FAIL failed"; exit 1; fi
mkdir -p "$T/shots"

cat > "$T/cases.mjs" <<'JS'
const [modPath, shotDir] = process.argv.slice(2);
const { createWriteGate } = await import(modPath);
const { writeFileSync } = await import('node:fs');
const { join } = await import('node:path');
const say = (pass, name, detail = '') => console.log(`${pass ? 'ok' : 'FAIL'} ${name}${pass ? '' : ' :: ' + detail}`);

// A fake page: a URL and a set of selectors that match one element each.
function fakePage(url) {
  const p = { href: url, cards: new Set() };
  p.url = () => p.href;
  p.locator = (sel) => ({ count: async () => (p.cards.has(sel) ? 1 : 0) });
  return p;
}
let seq = 0;
// One gate per case; each case has its own id, so the shots never collide.
function gateFor(id, onApprove, extra = {}) {
  return createWriteGate({
    mode: 'write', project: 'p-10531', site: 'shop.example.test', issue: id, waitS: 60,
    allowPaymentSites: extra.allow || '',
    approve: async () => { if (onApprove) await onApprove(); return 'approve'; },
    shoot: async (_page, name) => { const f = join(shotDir, `${id}-${name}-${++seq}.png`); writeFileSync(f, 'png'); return f; },
    sleep: () => new Promise(() => {}),
  });
}
const desc = { tag: 'button', type: 'submit', name: 'Save', action: "click 'Save'" };
const counter = () => { const c = { n: 0 }; c.act = async () => { c.n += 1; return ''; }; return c; };
const stoppedNothing = (r) => !!r && r.terminal === true && /^stopped: .*nothing written$/.test(r.outcome);

{ // V1
  const page = fakePage('https://shop.example.test/cart');
  const c = counter(); let v = 0;
  const g = gateFor('v1', null);
  const r = await g.gate(page, desc, c.act, async () => { v += 1; return true; });
  say(c.n === 1 && /^ok: write 1 done/.test(r.outcome) && g.writes().length === 1 && v >= 1,
    'V1 unchanged page and validate true: act once, write recorded', JSON.stringify({ r, act: c.n, v, writes: g.writes() }));
}
{ // V2
  const page = fakePage('https://shop.example.test/cart');
  const c = counter();
  const g = gateFor('v2', () => { page.href = 'https://shop.example.test/cart/other'; });
  const r = await g.gate(page, desc, c.act, () => true);
  say(c.n === 0 && stoppedNothing(r) && g.writes().length === 0 && g.stopped() === true,
    'V2 URL change after approval: stopped, nothing written, act not called', JSON.stringify({ r, act: c.n }));
}
{ // V3
  const page = fakePage('https://shop.example.test/cart');
  const c = counter();
  const g = gateFor('v3', null);
  const r = await g.gate(page, desc, c.act, () => false);
  say(c.n === 0 && stoppedNothing(r) && g.writes().length === 0,
    'V3 validate false: stopped, nothing written, act not called', JSON.stringify({ r, act: c.n }));
}
{ // V4
  const page = fakePage('https://shop.example.test/cart');
  const c = counter();
  const g = gateFor('v4', null);
  const r = await g.gate(page, desc, c.act, async () => { throw new Error('element detached'); });
  say(c.n === 0 && stoppedNothing(r),
    'V4 validate throws: stopped, nothing written, act not called', JSON.stringify({ r, act: c.n }));
}
{ // V5
  const page = fakePage('https://shop.example.test/cart');
  const c = counter();
  const g = gateFor('v5', () => { page.cards.add('input[autocomplete="cc-number"]'); });
  const r = await g.gate(page, desc, c.act, () => true);
  say(c.n === 0 && stoppedNothing(r) && /payment/.test(r.outcome),
    'V5 payment field after approval on a non-allowed host: stopped, act not called', JSON.stringify({ r, act: c.n }));
}
{ // V6
  const page = fakePage('https://shop.example.test/cart');
  const c = counter();
  const g = gateFor('v6', () => { page.cards.add('input[autocomplete="cc-number"]'); }, { allow: 'shop.example.test' });
  const r = await g.gate(page, desc, c.act, () => true);
  say(c.n === 1 && /^ok: write 1 done/.test(r.outcome),
    'V6 payment field on an allow-listed host: act once', JSON.stringify({ r, act: c.n }));
}
{ // V7
  const page = fakePage('https://shop.example.test/cart');
  const c = counter();
  const g = gateFor('v7', null);
  const r = await g.gate(page, desc, c.act);
  const page2 = fakePage('https://shop.example.test/cart');
  const c2 = counter();
  const g2 = gateFor('v7b', () => { page2.href = 'https://shop.example.test/elsewhere'; });
  const r2 = await g2.gate(page2, desc, c2.act);
  say(c.n === 1 && /^ok: write 1 done/.test(r.outcome) && c2.n === 0 && stoppedNothing(r2),
    'V7 no validate: unchanged page acts once, a URL change still stops', JSON.stringify({ r, r2, act: c.n, act2: c2.n }));
}
JS

out=$(node "$T/cases.mjs" "$MOD" "$T/shots" 2>&1); rc=$?
[ "$rc" = 0 ] || bad "cases.mjs exit $rc: $out"
while IFS= read -r line; do
  case "$line" in
    "ok "*) ok "${line#ok }" ;;
    "FAIL "*) bad "${line#FAIL }" ;;
    *) [ -n "$line" ] && echo "  .... $line" ;;
  esac
done <<< "$out"
[ "$(grep -c '^ok \|^FAIL ' <<< "$out")" = 7 ] || bad "expected 7 case lines from cases.mjs"

# V8: the agent's write click hands the gate a validate (URL, control HTML,
# form action and method, fields) and clicks the pinned handle. Chromium is not
# run on the PR path: a static read of the call shape plus node --check.
if node --check "$AGENT" 2>"$T/check.err"; then ok "V8a node --check bin/web-task-agent.mjs"; else bad "V8a node --check: $(cat "$T/check.err")"; fi
# TEST-CHANGE BH-11952 (F232): gated() takes the page it judges as an argument (pg).
grep -q 'g\.gate\.gate(pg, desc, run, validate)' "$AGENT" \
  && ok "V8b gated() passes validate to gate()" || bad "V8b gated() does not pass validate to gate()"
grep -q 'el\.loc\.elementHandle(' "$AGENT" \
  && ok "V8c the write control is pinned to an element handle" || bad "V8c no elementHandle() pin in the agent"
grep -q 'for (const sig of \["SIGTERM", "SIGINT", "SIGHUP"\]) process\.on(sig' "$AGENT" \
  && ok "V8d SIGTERM, SIGINT and SIGHUP have a handler that kills the decide group" || bad "V8d no SIGTERM/SIGINT/SIGHUP handler in the agent"

echo "web-write-gate-recheck: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
