#!/bin/bash
# tests/triage-gh-box-login.bh-9020-test.sh — the triage tick sees when the box
# `gh` login dies while the App installation token still works, and says so ONCE
# per box: one warn alert when the outage opens, one WARN log line per tick while
# it lasts, one resolved line when it ends (BH-9020).
#
# THE CASE THIS CLOSES (bh-hub-2, 2026-11-03). The keyring login answered HTTP
# 401 while every triage tick still minted an App token, for 16 hours, and
# nothing said so. "No login" is NOT that case: bin/ensure-box-gh-app-default.sh
# logs the keyring out on purpose on App-default boxes, so a probe that read any
# non-zero `gh auth status` as dead would alert on every such box. The probe
# reads `gh auth status --json hosts`, which names the state, and only "active
# github.com login state=error with HTTP 401" plus "App token answers
# rate_limit" is dead.
#
# Cases (plan.md, BH-9020): D1-D4 dead and its near miss, A1-A3 ok/absent,
# N1-N6 negatives, R1 round trip, I1-I2 one alert per outage, X1-X5 exit paths,
# P1 the session wrapper is skipped, W1 the driver call site, K1 the knobs,
# DRV the shipped auth block plus the dispatch line.
#
# The fake `gh` answers from per-case files, records every call, and writes
# UNEXPECTED (exit 99) on any other subcommand: 0 real GitHub calls. Each case
# has its own HARNESS dir under the scratch tree: no shared data, no order.
# Run from anywhere: bash tests/triage-gh-box-login.bh-9020-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null 2>&1 || { echo "triage-gh-box-login: jq missing — real skip"; exit 0; }

mkdir -p "$T/fakebin"
cat > "$T/fakebin/gh" <<'SH'
#!/bin/bash
d="${GHFAKE_DIR:?}"
case "${1:-} ${2:-}" in
  "auth status")
    echo "auth status GH_TOKEN=${GH_TOKEN:-unset} GITHUB_TOKEN=${GITHUB_TOKEN:-unset} args=$*" >> "$d/calls"
    [ -f "$d/scenario" ] && cat "$d/scenario"
    exit "$(cat "$d/auth_rc" 2>/dev/null || echo 0)" ;;
  "api rate_limit")
    echo "api rate_limit GH_TOKEN=${GH_TOKEN:-unset}" >> "$d/calls"
    [ "$(cat "$d/applimit" 2>/dev/null || echo 0)" = 0 ] && { echo 5000; exit 0; }
    echo "HTTP 401" >&2; exit 1 ;;
  *) echo "UNEXPECTED $*" >> "$d/calls"; exit 99 ;;
esac
SH
chmod +x "$T/fakebin/gh"

# --- fixtures: the live JSON shapes (gh 2.100.0, plan.md decision table) -----
E401='"state":"error","error":"HTTP 401: Bad credentials (https://api.github.com/)"'
J_D1='{"hosts":{"github.com":[{'"$E401"',"active":true,"host":"github.com","login":"boxuser","tokenSource":"/secret/path/hosts.yml"}]}}'
J_D2='{"hosts":{"github.com":[{'"$E401"',"active":true,"host":"github.com","login":"boxuser","tokenSource":"keyring"}]}}'
J_D3='{"hosts":{"github.com":[{"state":"success","active":false,"host":"github.com","login":"other","tokenSource":"keyring"},{'"$E401"',"active":true,"host":"github.com","login":"boxuser","tokenSource":"/secret/path/hosts.yml"}]}}'
J_A1='{"hosts":{}}'
J_A2='{"hosts":{"github.com":[{"state":"success","active":true,"host":"github.com","login":"boxuser","tokenSource":"/secret/path/hosts.yml","scopes":"repo"}]}}'
J_A3='{"hosts":{"ghe.example.com":[{'"$E401"',"active":true,"host":"ghe.example.com","login":"boxuser","tokenSource":"keyring"}]}}'
J_N1='{"hosts":{"github.com":[{"state":"error","error":"Get \"https://api.github.com/\": proxyconnect tcp: dial tcp 127.0.0.1:9: connect: connection refused","active":true,"host":"github.com","login":"boxuser","tokenSource":"/secret/path/hosts.yml"}]}}'
J_N2='{"hosts":{"github.com":[{"state":"error","error":"non-200 OK status code: 401 Unauthorized body: \"{\\\"message\\\":\\\"Bad credentials\\\"}\"","active":true,"host":"github.com","login":"","tokenSource":"GH_TOKEN"}]}}'
J_N5='{"hosts":{"github.com":[{"state":"success","active":true,"host":"github.com","login":"user401","tokenSource":"keyring"}]}}'
J_N6='{"hosts":{"github.com":[{'"$E401"',"active":false,"host":"github.com","login":"old","tokenSource":"keyring"},{"state":"success","active":true,"host":"github.com","login":"boxuser","tokenSource":"/secret/path/hosts.yml"}]}}'

# newcase <name> <json> — its own HARNESS: the shipped lib, a stub alert-line.sh,
# and a bin/gh-session/gh stub that writes SESSION-WRAPPER if anything calls it.
newcase() {
  local c="$T/c/$1"
  mkdir -p "$c/bin/lib" "$c/bin/gh-session" "$c/state" "$c/logs"
  scratch_install_closure bin/lib/triage-gh-token.sh "$c" >/dev/null || bad "$1: scratch_install_closure bin/lib/triage-gh-token.sh"
  printf '#!/bin/bash\necho "$*" >> "%s/alerts.txt"\n' "$c" > "$c/bin/alert-line.sh"; chmod +x "$c/bin/alert-line.sh"
  printf '#!/bin/bash\necho "SESSION-WRAPPER $*" >> "%s/calls"\nexit 98\n' "$c" > "$c/bin/gh-session/gh"; chmod +x "$c/bin/gh-session/gh"
  printf '%s' "$2" > "$c/scenario"
  : > "$c/calls"
}
# probe <name> [VAR=value…] — one call as the tick makes it, with the session
# wrapper FIRST on PATH (P1); prints "rc=<n> env=<same|changed>".
probe() {
  local n="$1"; shift
  local c="$T/c/$n"
  env PATH="$c/bin/gh-session:$T/fakebin:$PATH" HARNESS="$c" GHFAKE_DIR="$c" GH_TOKEN="ghs_fixture_$n" "$@" bash -c '
    . "$HARNESS/bin/lib/triage-gh-token.sh"
    before="${GH_TOKEN:-}|$PATH|${GITHUB_TOKEN:-}"
    triage_gh_box_login_probe "$1" "$HARNESS/logs/$1.log"; rc=$?
    [ "${GH_TOKEN:-}|$PATH|${GITHUB_TOKEN:-}" = "$before" ] && s=same || s=changed
    printf "rc=%s env=%s" "$rc" "$s"' _ "p-$n" 2>/dev/null
}
alerts()  { cat "$T/c/$1/alerts.txt" 2>/dev/null; }
nalerts() { local f="$T/c/$1/alerts.txt"; [ -f "$f" ] || { echo 0; return; }; grep -c -- "${2:-.}" "$f"; }
nlog()    { local f="$T/c/$1/logs/p-$1.log"; [ -f "$f" ] || { echo 0; return; }; grep -c -- "$2" "$f"; }
ncalls()  { local f="$T/c/$1/calls"; [ -f "$f" ] || { echo 0; return; }; grep -c -- "$2" "$f"; }
marker()  { [ -e "$T/c/$1/state/gh-box-login.down" ]; }
age()     { touch -d '-700 seconds' "$T/c/$1/state/gh-box-login.checked"; }
WARN_TXT='WARN triage github auth: box gh login rejected (HTTP 401) while the App token works'
INC_TXT='INFO triage github auth: box login probe inconclusive'

expect_rc() { case "$2" in "rc=0 env=same") ok ;; *) bad "$1: rc 0 and the caller env unchanged (got: $2)" ;; esac; }
# expect_dead <name> — the marker, one warn alert, one WARN line
expect_dead() {
  local n="$1"
  marker "$n" && ok || bad "$n: dead → state/gh-box-login.down exists"
  [ "$(nalerts "$n" '--severity warn --id gh-box-login-')" = 1 ] && ok || bad "$n: dead → one warn alert with id gh-box-login-<host> (alerts: $(alerts "$n"))"
  [ "$(nalerts "$n")" = 1 ] && ok || bad "$n: dead → no other alert (alerts: $(alerts "$n"))"
  [ "$(nlog "$n" "$WARN_TXT")" = 1 ] && ok || bad "$n: dead → one WARN line in the log (got $(nlog "$n" WARN))"
}
# expect_quiet <name> <inconclusive INFO count> — no marker, no alert, no WARN
expect_quiet() {
  local n="$1" info="$2"
  marker "$n" && bad "$n: no marker expected" || ok
  [ "$(nalerts "$n")" = 0 ] && ok || bad "$n: no alert expected (alerts: $(alerts "$n"))"
  [ "$(nlog "$n" WARN)" = 0 ] && ok || bad "$n: no WARN line expected"
  [ "$(nlog "$n" "$INC_TXT")" = "$info" ] && ok || bad "$n: expected $info inconclusive INFO line(s), got $(nlog "$n" inconclusive)"
}

# --- D: dead ------------------------------------------------------------------
newcase d1 "$J_D1"; out=$(probe d1); expect_rc d1 "$out"; expect_dead d1
grep -q 'HTTP 401' "$T/c/d1/alerts.txt" && grep -q 'App token works' "$T/c/d1/alerts.txt" && ok || bad "D1: warn text names the 401 and the working App token"
newcase d2 "$J_D2"; out=$(probe d2); expect_rc d2 "$out"; expect_dead d2
newcase d3 "$J_D3"; out=$(probe d3); expect_rc d3 "$out"; expect_dead d3
# D4 near miss: the 401 JSON, but the App token also fails rate_limit → inconclusive
newcase d4 "$J_D1"; echo 1 > "$T/c/d4/applimit"; out=$(probe d4); expect_rc d4 "$out"; expect_quiet d4 1

# --- A: absent / ok -------------------------------------------------------------
newcase a1 "$J_A1"; out=$(probe a1); expect_rc a1 "$out"; expect_quiet a1 0
[ "$(ncalls a1 'api rate_limit')" = 0 ] && ok || bad "A1: no App check when there is no login"
newcase a2 "$J_A2"; out=$(probe a2); expect_rc a2 "$out"; expect_quiet a2 0
newcase a3 "$J_A3"; out=$(probe a3); expect_rc a3 "$out"; expect_quiet a3 0

# --- N: negatives ---------------------------------------------------------------
newcase n1 "$J_N1"; out=$(probe n1); expect_rc n1 "$out"; expect_quiet n1 1
newcase n2 "$J_N2"; out=$(probe n2); expect_rc n2 "$out"; expect_quiet n2 1
# N2 extra (and every case): the box login is read with GH_TOKEN and GITHUB_TOKEN unset
grep -q '^auth status GH_TOKEN=unset GITHUB_TOKEN=unset args=auth status --hostname github.com --active --json hosts$' "$T/c/n2/calls" && ok \
  || bad "N2: auth status runs with GH_TOKEN/GITHUB_TOKEN unset and --json hosts (calls: $(cat "$T/c/n2/calls"))"
newcase n2g "$J_D1"; out=$(probe n2g GITHUB_TOKEN=ghp_fixture_other); expect_rc n2g "$out"; expect_dead n2g
grep -q '^auth status GH_TOKEN=unset GITHUB_TOKEN=unset ' "$T/c/n2g/calls" && ok || bad "N2: GITHUB_TOKEN is unset for the auth status call too"
grep -q '^api rate_limit GH_TOKEN=ghs_fixture_d1$' "$T/c/d1/calls" && ok || bad "D1: rate_limit runs on the tick's App token (calls: $(cat "$T/c/d1/calls"))"
newcase n3a "" ; echo 124 > "$T/c/n3a/auth_rc"; out=$(probe n3a); expect_rc n3a "$out"; expect_quiet n3a 1
newcase n3b "$J_D1"; echo 1 > "$T/c/n3b/auth_rc"; out=$(probe n3b); expect_rc n3b "$out"; expect_quiet n3b 1
newcase n4 "You are not logged into any GitHub hosts."; out=$(probe n4); expect_rc n4 "$out"; expect_quiet n4 1
newcase n4b 'null'; out=$(probe n4b); expect_rc n4b "$out"; expect_quiet n4b 1
newcase n5 "$J_N5"; out=$(probe n5); expect_rc n5 "$out"; expect_quiet n5 0
newcase n6 "$J_N6"; out=$(probe n6); expect_rc n6 "$out"; expect_quiet n6 0

# --- R1: dead, WARN per tick inside the interval, then ok clears it --------------
newcase r1 "$J_D1"; probe r1 >/dev/null; expect_dead r1
: > "$T/c/r1/calls"; out=$(probe r1); expect_rc r1 "$out"
[ "$(nlog r1 "$WARN_TXT")" = 2 ] && ok || bad "R1: a second tick inside the interval writes one more WARN line (got $(nlog r1 WARN))"
[ -s "$T/c/r1/calls" ] && bad "R1: a tick inside the interval calls gh (calls: $(cat "$T/c/r1/calls"))" || ok
age r1; printf '%s' "$J_A2" > "$T/c/r1/scenario"; out=$(probe r1); expect_rc r1 "$out"
marker r1 && bad "R1: ok removes the marker" || ok
[ "$(nalerts r1 "--severity resolved --id gh-box-login-")" = 1 ] && ok || bad "R1: ok → one resolved line (alerts: $(alerts r1))"
id_w=$(grep -- '--severity warn' "$T/c/r1/alerts.txt" | grep -o -- '--id [^ ]*'); id_r=$(grep -- '--severity resolved' "$T/c/r1/alerts.txt" | grep -o -- '--id [^ ]*')
[ -n "$id_w" ] && [ "$id_w" = "$id_r" ] && ok || bad "R1: resolved uses the warn alert's id ($id_w vs $id_r)"
grep -q 'recovered.*(ok)' "$T/c/r1/alerts.txt" && ok || bad "R1: resolved text says ok"
[ "$(nlog r1 'INFO triage github auth: box gh login recovered (ok)')" = 1 ] && ok || bad "R1: one recovered INFO line"
[ "$(nlog r1 WARN)" = 2 ] && ok || bad "R1: the resolving tick writes no WARN line"
age r1; out=$(probe r1)
[ "$(nalerts r1)" = 2 ] && ok || bad "R1: a later ok tick sends nothing new (alerts: $(alerts r1))"
left=$(ls "$T/c/r1/state"); grep -q 'gh-box-login.down\.' <<<"$left" && bad "R1: the claimed marker copy is left behind" || ok
# R1 absent: no login also clears the outage, and says "no login"
newcase r1b "$J_D1"; probe r1b >/dev/null; age r1b; printf '%s' "$J_A1" > "$T/c/r1b/scenario"; probe r1b >/dev/null
marker r1b && bad "R1: no login removes the marker" || ok
grep -q -- '--severity resolved .*recovered.*(no login)' "$T/c/r1b/alerts.txt" && ok || bad "R1: no login → resolved text says 'no login' (alerts: $(alerts r1b))"

# --- I: one alert per outage per box ----------------------------------------------
newcase i1 "$J_D1"; probe i1 >/dev/null; age i1; probe i1 >/dev/null; age i1; probe i1 >/dev/null
[ "$(nalerts i1)" = 1 ] && ok || bad "I1: three dead probes → one alert (alerts: $(alerts i1))"
[ "$(nlog i1 "$WARN_TXT")" = 3 ] && ok || bad "I1: three dead probes → three WARN lines (got $(nlog i1 WARN))"
newcase i1m "$J_D1"; : > "$T/c/i1m/state/gh-box-login.down"; probe i1m >/dev/null
[ "$(nalerts i1m)" = 0 ] && ok || bad "I1: a still-dead box with the marker open raises no new alert"
[ "$(nlog i1m "$WARN_TXT")" = 1 ] && ok || bad "I1: one WARN line per tick, not two, when the marker is open"
newcase i2 "$J_D1"
for _ in 1 2 3 4 5; do probe i2 >/dev/null & done; wait
[ "$(nalerts i2 '--severity warn')" = 1 ] && ok || bad "I2: concurrent probes on one box → one warn alert (alerts: $(alerts i2))"

# --- X: exit paths ------------------------------------------------------------------
newcase x1 "$J_D1"; out=$(probe x1 TRIAGE_GH_HEALTH_TIMEOUT_S=0); expect_rc x1 "$out"
[ -s "$T/c/x1/calls" ] && bad "X1: TRIAGE_GH_HEALTH_TIMEOUT_S=0 → no gh call" || ok
[ -e "$T/c/x1/state/gh-box-login.checked" ] && bad "X1: probe off → no stamp" || ok
expect_quiet x1 0
newcase x2 "$J_D1"; out=$(probe x2 GH_TOKEN=ghp_fixture_x); expect_rc x2 "$out"
[ -s "$T/c/x2/calls" ] && bad "X2: a PAT in GH_TOKEN → no gh call" || ok
newcase x2b "$J_D1"; out=$(probe x2b GH_TOKEN=); expect_rc x2b "$out"
[ -s "$T/c/x2b/calls" ] && bad "X2: GH_TOKEN empty → no gh call" || ok
expect_quiet x2b 0
newcase x3 "$J_D1"; touch "$T/c/x3/state/gh-box-login.checked"; probe x3 >/dev/null
[ -s "$T/c/x3/calls" ] && bad "X3: a fresh stamp → no gh call" || ok
expect_quiet x3 0
newcase x3m "$J_D1"; touch "$T/c/x3m/state/gh-box-login.checked"; : > "$T/c/x3m/state/gh-box-login.down"; probe x3m >/dev/null
[ "$(nlog x3m "$WARN_TXT")" = 1 ] && ok || bad "X3: a fresh stamp with the marker open → one WARN line"
[ -s "$T/c/x3m/calls" ] && bad "X3: a fresh stamp with the marker → still no gh call" || ok
newcase x4 "$J_D1"; touch -d '-300 seconds' "$T/c/x4/state/gh-box-login.checked"; probe x4 TRIAGE_GH_HEALTH_INTERVAL_S=abc >/dev/null
[ -s "$T/c/x4/calls" ] && bad "X4: INTERVAL=abc reads 600 → a 300 s old stamp skips the probe" || ok
newcase x4b "$J_D1"; age x4b; probe x4b TRIAGE_GH_HEALTH_INTERVAL_S=abc >/dev/null; expect_dead x4b
newcase x4c "$J_D1"; out=$(probe x4c TRIAGE_GH_HEALTH_TIMEOUT_S=abc); expect_rc x4c "$out"; expect_dead x4c
newcase x4d "$J_D1"; touch -d '-120 seconds' "$T/c/x4d/state/gh-box-login.checked"; probe x4d TRIAGE_GH_HEALTH_INTERVAL_S=5 >/dev/null; expect_dead x4d
# X5: the probe only reads (no `gh auth login/logout/refresh`), and calls nothing else
bad_calls=$(cat "$T"/c/*/calls 2>/dev/null | grep -v -e '^auth status GH_TOKEN=unset GITHUB_TOKEN=unset args=auth status --hostname github.com --active --json hosts$' -e '^api rate_limit GH_TOKEN=ghs_' | head -3)
[ -z "$bad_calls" ] && ok || bad "X5: the fake gh saw calls other than auth status / api rate_limit: $bad_calls"
# no gh output text, token or tokenSource path reaches the log or the alert
for f in "$T"/c/*/alerts.txt "$T"/c/*/logs/*.log; do
  [ -f "$f" ] || continue
  grep -qE 'ghs_fixture|/secret/path|Bad credentials|proxyconnect|boxuser' "$f" && bad "X5: gh output or a token leaked into $f" || ok
done

# --- P1: the BH-9354 session wrapper is never the gh the probe runs -----------------
[ "$(cat "$T"/c/*/calls 2>/dev/null | grep -c SESSION-WRAPPER)" = 0 ] && ok || bad "P1: the probe called bin/gh-session/gh"
# and the gh() shell function of gh-limit-logger.sh is skipped too
newcase p1f "$J_D1"
env PATH="$T/fakebin:$PATH" HARNESS="$T/c/p1f" GHFAKE_DIR="$T/c/p1f" GH_TOKEN=ghs_fixture_p1f bash -c '
  gh() { echo "SHELL-FUNCTION $*" >> "$GHFAKE_DIR/calls"; return 97; }
  . "$HARNESS/bin/lib/triage-gh-token.sh"; triage_gh_box_login_probe p-p1f "$HARNESS/logs/p-p1f.log"' >/dev/null 2>&1
[ "$(ncalls p1f SHELL-FUNCTION)" = 0 ] && ok || bad "P1: the probe called a gh() shell function"
expect_dead p1f

# --- W1: the shipped call site --------------------------------------------------------
w_end=$(grep -n '^# <<< triage github auth' "$DIR/bin/run-triage.sh" | head -1 | cut -d: -f1)
w_probe=$(grep -n 'triage_gh_box_login_probe "\$PROJECT" "\$LOG"' "$DIR/bin/run-triage.sh" | head -1 | cut -d: -f1)
w_arm=$(grep -n 'triage_gh_session_arm "\$TRIAGE_GH_SLUG"' "$DIR/bin/run-triage.sh" | head -1 | cut -d: -f1)
[ -n "$w_end" ] && [ -n "$w_probe" ] && [ -n "$w_arm" ] && [ "$w_probe" -gt "$w_end" ] && [ "$w_probe" -lt "$w_arm" ] && ok \
  || bad "W1: the probe line sits after '# <<< triage github auth' and before triage_gh_session_arm (end=$w_end probe=$w_probe arm=$w_arm)"

# --- DRV: the shipped auth block plus the dispatch line, as a tick runs it -------------
awk '/^# >>> triage github auth/{f=1} f{print} /^# <<< triage github auth/{if(f){if((getline l)>0) print l; exit}}' "$DIR/bin/run-triage.sh" > "$T/block.sh"
newcase drv "$J_D1"
cat > "$T/c/drv/bin/lib/gh-app-auth.sh" <<'SH'
# fixture minter: the App arms this tick
gh_default_auth_for_project() { export GH_TOKEN=ghs_fixture_drv; }
SH
env PATH="$T/fakebin:$PATH" HARNESS="$T/c/drv" GHFAKE_DIR="$T/c/drv" GH_TOKEN=pattok bash -c '
  PROJECT=p-drv; REPO=/nonexistent/p-drv; LOG="$HARNESS/logs/p-drv.log"
  . "$1"' _ "$T/block.sh" >/dev/null 2>&1
expect_dead drv
grep -q 'App installation token' "$T/c/drv/logs/p-drv.log" && ok || bad "DRV: the fixture minter armed the block"

# --- K1: the knob fragments --------------------------------------------------------
KD="$DIR/catalog/lanes.d/run-triage.knobs.d"
for kv in TRIAGE_GH_HEALTH_TIMEOUT_S:10 TRIAGE_GH_HEALTH_INTERVAL_S:600; do
  k="${kv%%:*}"; d="${kv##*:}"; f="$KD/$k.json"
  [ "$(jq -r '.env' "$f" 2>/dev/null)" = "$k" ] && ok || bad "K1: $f parses and names env $k"
  [ "$(jq -r '.default' "$f" 2>/dev/null)" = "$d" ] && ok || bad "K1: $k default is $d"
  [ "$(jq -r '.read_in' "$f" 2>/dev/null)" = "bin/lib/triage-gh-token.sh" ] && ok || bad "K1: $k read_in is bin/lib/triage-gh-token.sh"
done

# Budget — 0 real vendor calls: the fake saw nothing it does not know
all_calls=$(cat "$T"/c/*/calls 2>/dev/null)
if grep -q UNEXPECTED <<<"$all_calls"; then bad "budget: an unexpected gh call"; else ok; fi

echo "triage-gh-box-login: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
