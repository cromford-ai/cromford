#!/bin/bash
# tests/pool-intake.bh-11924-test.sh — BH-11924: the pool starts no machine and
# makes no build folder while no Claude account that a project may use can serve.
#
# hub-load: the hold is a `continue` in the real spawn loop, so P1-P9 drive the real bin/fly-pool.sh (through the real bin/fly-pool-tick.sh where a sweep matters).
#
# Drives bin/lib/pool-intake.sh, bin/pool-intake-sweep.sh, bin/fly-pool-tick.sh
# and bin/fly-pool.sh in a scratch harness. `fly` and `gh` are PATH stubs, the
# login probe is a stub lib (CRED_PROBE_LIB), bin/lane-alert.sh is a recorder:
# 0 network calls. Every token holds the word `fixture`.
#   P1  every account is empty, 5 tickets: 3 ticks start 0 machines, make 0
#       build folders, leave each row file byte-identical, open 1 alert
#   P2  one account gets capacity: the rows start in queue order, no comment,
#       the capacity alert resolves
#   P3  only an account pinned to project B has capacity: project A starts 0
#       machines and the lease never answers that account
#   P4  3 projects share the empty accounts: 1 capacity alert, the count is the sum
#   P5  the only account answers DEAD 401: 1 login alert (account, count), no
#       capacity alert, no label call; INCONCLUSIVE keeps it; ALIVE resolves it
#   P6  an unreadable meter: the build starts, exactly 1 intake log line
#   P7  an exhausted reap on `default` (and on a pinned label) writes the mark,
#       the next tick is closed, and after the reset time it is open
#   P8  POOL_INTAKE_CHECK=0: today's behavior
#   P9  while closed an RB- row starts, a reaped machine takes no ticket row,
#       and no stall or under-use page is sent
#   P10 `default` is dead or empty and the one good account is at its lease cap:
#       the rest of the tickets wait, a freed lease starts the next one, and an
#       exhausted `default` does not hold the project
#   T1/T2 the tables: is an account usable; may a project use it
# Run: HARNESS_TEST_SANDBOX=1 bash tests/pool-intake.bh-11924-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want '$3', got '$2'"; }
command -v jq >/dev/null || { echo "FAIL: jq is required"; exit 1; }
[ -f "$SRC/bin/lib/pool-intake.sh" ] || bad "bin/lib/pool-intake.sh does not exist"
[ -f "$SRC/bin/pool-intake-sweep.sh" ] || bad "bin/pool-intake-sweep.sh does not exist"
while IFS= read -r v; do unset "$v"; done < <(compgen -e | grep -E '^(POOL_|ACCOUNT_|PI_|CLAUDE_|ANTHROPIC_|FLY_|HOTFIX|QUOTA_|JOBS_|HARNESS$|HARNESS_SECRET$|HARNESS_ENV_DIR$|GH_TOKEN$|GITHUB_TOKEN$|TESTHOST_)')

NOW=$(date +%s)
FB="$T/fakebin"; TPL="$T/tpl"
mkdir -p "$FB" "$TPL"
scratch_install_closure bin/fly-pool.sh "$TPL" >/dev/null || bad "could not install the bin/fly-pool.sh closure"
scratch_install_closure bin/fly-pool-tick.sh "$TPL" >/dev/null || bad "could not install the bin/fly-pool-tick.sh closure"
[ -f "$SRC/bin/pool-intake-sweep.sh" ] && { scratch_install_closure bin/pool-intake-sweep.sh "$TPL" >/dev/null || bad "could not install the sweep closure"; }
scratch_install_closure bin/lib/flags.sh "$TPL" >/dev/null || bad "could not install bin/lib/flags.sh"
for f in account-pick.sh auth-fingerprint.sh pool-cap.sh result-prefix-ok.sh fleet-conf.sh; do cp "$SRC/bin/$f" "$TPL/bin/"; done
mkdir -p "$TPL/catalog" "$TPL/logs" "$TPL/flags" "$TPL/locks" "$TPL/fly" "$TPL/builds" \
         "$TPL/env/accounts.d" "$TPL/env/tokens.d" "$TPL/state/fly" "$TPL/state/quota" "$TPL/probe"
cp "$SRC/catalog/account-aliases.json" "$TPL/catalog/"
printf 'claude 40\n' > "$TPL/fly/account-capacity.conf"
printf 'CLAUDE_CODE_OAUTH_TOKEN=fixture-default\n' > "$TPL/env/global.env"
: > "$TPL/env/fly.env"
printf '#!/bin/bash\nexit 0\n' > "$TPL/bin/beat.sh"
printf '#!/bin/bash\nexit 0\n' > "$TPL/bin/fly-lock-guard.sh"
cat > "$TPL/bin/fly-envbundle.sh" <<'SH'
#!/bin/bash
mkdir -p "$2"; printf 'CLAUDE_CODE_OAUTH_TOKEN=fixture-default\n' > "$2/global.env"; : > "$2/$1.env"; exit 0
SH
# The two alert writers: one line per call.
cat > "$TPL/bin/lane-alert.sh" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$HARNESS/logs/lane-alerts"
SH
cat > "$TPL/bin/alert-line.sh" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$HARNESS/logs/alert-lines"
SH
# The probe seam. The answer of a token is the file probe/<token>; none = 429.
# The probe log has the account's token name only, and any API key seen.
cat > "$T/probe-lib.sh" <<'SH'
cred_probe() {
  local a
  printf '%s key=%s\n' "${CLAUDE_CODE_OAUTH_TOKEN:-none}" "${ANTHROPIC_API_KEY:-none}" >> "$HARNESS/logs/probes"
  a=$(cat "$HARNESS/probe/${CLAUDE_CODE_OAUTH_TOKEN:-none}" 2>/dev/null) || a="INCONCLUSIVE http 429"
  printf '%s\n' "$a"
  case "$a" in ALIVE*) return 0 ;; DEAD*) return 1 ;; *) return 2 ;; esac
}
SH
printf '#!/bin/bash\nexit 0\n' > "$FB/flock"
printf '#!/bin/bash\nshift; exec "$@"\n' > "$FB/timeout"
printf '#!/bin/bash\nexec /bin/sleep 0.05\n' > "$FB/sleep"  # soak-ok: the stub that makes every wait of the lane short
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$HARNESS/logs/gh-calls"\nexit 1\n' > "$FB/gh"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/net-calls"\nexit 7\n' "$T" > "$FB/curl"
cat > "$FB/fly" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$HARNESS/logs/fly-calls"
case "$*" in
  *"machine status"*) echo "State: started" ;;
  *"machines list"*) cat "$HARNESS/probe/listing" 2>/dev/null || echo '[]' ;;
  *"machine run"*) printf 'Machine ID: %s\n' "$(head -c 7 /dev/urandom | od -An -tx1 | tr -d ' \n')" ;;
  *"ssh console"*"head"*RESULT*)
    m=$(sed -n 's/.*--machine \([^ ]*\) .*/\1/p' <<<"$*"); cat "$HARNESS/probe/result-$m" 2>/dev/null ;;
esac
exit 0
SH
chmod +x "$TPL/bin"/*.sh "$FB"/*
# The credentials a spawn needs since BH-11972; this suite's subject is the intake.
. "$(dirname "$0")/lib/pool-creds.bh-11972.sh" || exit 1
pool_creds "$TPL"
: > "$T/net-calls"

# newh <name> — a scratch harness; H is its root.
newh() {
  H="$T/$1"; cp -a "$TPL" "$H"
  : > "$H/logs/lane-alerts"; : > "$H/logs/alert-lines"; : > "$H/logs/fly-calls"; : > "$H/logs/fly-pool.log"
  : > "$H/logs/gh-calls"; : > "$H/logs/probes"; : > "$H/fleet.conf"
  settings '{}'
}
settings() { jq -nc --argjson v "$1" --argjson n "$(date +%s)" '{fetched_at:$n,values:$v,seeded:{}}' > "$H/state/settings-cache.json"; }
proj() { # proj <p> [queued-n]
  local p="$1" i
  mkdir -p "$H/state/fly-pool/$p" "$H/state/build-queue/$p"
  : > "$H/flags/fly-pool-$p"; printf 'pool-%s\n' "$p" > "$H/flags/fly-pool-app-$p"
  printf '{"app":"pool-%s"}\n' "$p" > "$H/state/fly/$p.json"
  printf 'registry.fly.io/pool-%s:deployment-01\n' "$p" > "$H/state/fly/$p.image"
  printf 'FLY_API_TOKEN_%s=fixture-fly\n' "$(tr '[:lower:]' '[:upper:]' <<<"$p")" >> "$H/env/fly.env"
  printf '%s fixture/%s - - 0 local\n' "$p" "$p" >> "$H/fleet.conf"
  for i in $(seq 1 "${2:-0}"); do row "$p" "TK-$i" "$i"; done
}
row() { # row <p> <key> <n>
  jq -nc --arg k "$2" --arg t "$3" '{ticket_id:$t,key:$k,attempt:0,deferrals:0,deaths:0}' > "$H/state/build-queue/$1/$2.json"
  touch -d "@$((NOW - 10000 + $3))" "$H/state/build-queue/$1/$2.json"
}
acct() { # acct <name> — a registered, shippable claude account
  printf 'ACCOUNT_NAME=%s\nACCOUNT_VENDOR=claude\nACCOUNT_ENABLED=1\nACCOUNT_PRIORITY=50\nACCOUNT_LABEL=claude:%s\nCLAUDE_CODE_OAUTH_TOKEN=fixture-%s\n' "$1" "$1" "$1" > "$H/env/accounts.d/$1.env"
  printf 'CLAUDE_CODE_OAUTH_TOKEN=fixture-%s\n' "$1" > "$H/env/tokens.d/$1-setup-token.env"
  chmod 600 "$H/env/accounts.d/$1.env" "$H/env/tokens.d/$1-setup-token.env"
}
label() { printf 'CLAUDE_CODE_OAUTH_TOKEN=fixture-%s\n' "$2" > "$H/env/accounts.d/$1.env"; } # label <own:x> <token-word>
quota() { # quota <account> <status> <5h|null> <week|null> [age-s]
  jq -nc --arg a "$1" --arg s "$2" --arg t "$(date -u -d "@$(( $(date +%s) - ${5:-60} ))" +%Y-%m-%dT%H:%M:%SZ)" --argjson f "$3" --argjson w "$4" \
    '{account:$a,vendor:"claude",status:$s,polled_at:$t,five_hour:(if $f==null then null else {pct:$f} end),
      seven_day:(if $w==null then null else {pct:$w} end),per_model:{}}' > "$H/state/quota/$1.json"
}
probe() { printf '%s\n' "$2" > "$H/probe/$1"; }   # probe <token> <answer>
age_words() { local f; for f in "$H/state/quota/pool-intake"/login-*; do [ -f "$f" ] && touch -d '2 hours ago' "$f"; done; return 0; }
henv() { env -u GH_TOKEN PATH="$FB:$PATH" HARNESS="$H" FLY_BIN_DIR="$FB" FLEET_CONF="$H/fleet.conf" JOBS_URL= \
             CRED_PROBE_LIB="$T/probe-lib.sh" ANTHROPIC_API_KEY=fixture-key "$@"; }
tick()  { henv "$@" bash "$H/bin/fly-pool-tick.sh" > "$H/logs/tick.out" 2>&1; }       # every project, after the sweep
ptick() { local p="$1"; shift; henv "$@" bash "$H/bin/fly-pool.sh" "$p" > "$H/logs/ptick.out" 2>&1; }
runs()  { grep -c 'machine run' "$H/logs/fly-calls"; }
keys()  { local f; for f in "$H/state/fly-pool/$1"/*.json; do [ -f "$f" ] && jq -r .key "$f"; done | sort -t- -k2,2n | tr '\n' ' '; }
sums()  { local f; for f in "$H/state/build-queue/$1"/*.json; do printf '%s %s %s\n' "${f##*/}" "$(stat -c %Y "$f")" "$(sha256sum < "$f")"; done; }
opened()   { grep -v -- '--resolve' "$H/logs/lane-alerts" | grep -c -- "--id $1" || true; }
resolved() { grep -- '--resolve' "$H/logs/lane-alerts" | grep -c -- "--id $1" || true; }
lib() { henv "${LENV[@]+"${LENV[@]}"}" bash -c '. "$HARNESS/bin/lib/pool-account.sh"; . "$HARNESS/bin/lib/pool-intake.sh" || exit 9; "$@"' _ "$@" 2>/dev/null; }
LENV=()
verdict() { lib pi_verdict "$1"; case $? in 0) echo open ;; 1) echo closed ;; *) echo "error" ;; esac; }
usable()  { lib pi_account_ok "$1" "$2"; case $? in 0) echo yes ;; 1) echo no ;; *) echo error ;; esac; }
empty_all() { local a; for a in "$@" default; do quota "$a" ok 20 100; done; }

# Each group owns its scratch harness (newh sets H in the group's subshell), so
# the groups run at the same time; the last block adds their counts.
# ══ P1, P2 ═══════════════════════════════════════════════════════════════════
g_p1() {
newh p1; proj pa 5; acct a; acct b; empty_all a b
B4=$(sums pa)
for i in 1 2 3; do tick; done
eq "P1 3 closed ticks start no machine" "$(runs)" 0
eq "P1 no build folder" "$(ls -A "$H/builds" | wc -l | tr -d ' ')" 0
[ "$(sums pa)" = "$B4" ] && ok || bad "P1 the row files changed: $(sums pa)"
eq "P1 one capacity alert in 3 ticks" "$(opened pool-intake-capacity-shared)" 1
eq "P1 no login alert" "$(opened pool-intake-login)" 0
AL=$(grep -- '--id pool-intake-capacity-shared' "$H/logs/lane-alerts" | head -1)
case "$AL" in *"5 waiting ticket"*) ok ;; *) bad "P1 the alert does not say 5 waiting tickets: $AL" ;; esac
case "$AL" in *a*b*default*) ok ;; *) bad "P1 the alert does not name the accounts: $AL" ;; esac
case "$AL" in *"--severity warn"*) ok ;; *) bad "P1 the alert is not severity warn: $AL" ;; esac
eq "P1 one closed line a tick" "$(grep -c 'intake closed' "$H/logs/fly-pool.log")" 3
grep -qE 'pool pa: .*intake' "$H/logs/fly-pool.log" && bad "P1 the intake line uses the 'pool <p>:' prefix that the tick readers parse" || ok
quota a ok 5 10
tick POOL_LAUNCH_PER_TICK=2
eq "P2 the first open tick starts the two oldest rows" "$(keys pa)" "TK-1 TK-2 "
eq "P2 the capacity alert resolves" "$(resolved pool-intake-capacity-shared)" 1
tick POOL_LAUNCH_PER_TICK=3
eq "P2 the next tick starts the rest, in order" "$(keys pa)" "TK-1 TK-2 TK-3 TK-4 TK-5 "
eq "P2 the alert resolves once" "$(resolved pool-intake-capacity-shared)" 1
grep -qE 'POST|comments' "$H/logs/gh-calls" && bad "P2 a comment call was made: $(cat "$H/logs/gh-calls")" || ok
eq "P2 every machine leases the account with capacity" \
  "$(jq -r '.auth_account // "default"' "$H/state/fly-pool/pa"/*.json | sort -u | tr '\n' ' ')" "a "
}

# ══ P3 ═══════════════════════════════════════════════════════════════════════
g_p3() {
newh p3; proj pa 2; proj pb 1; acct a; acct b; empty_all a; quota b ok 5 5
settings '{"account.pb":"b"}'
tick
eq "P3 project A starts 0 machines" "$(keys pa)" ""
eq "P3 project B starts on its own account" "$(keys pb)" "TK-1 "
mkdir -p "$H/bun"; printf 'CLAUDE_CODE_OAUTH_TOKEN=fixture-default\n' > "$H/bun/global.env"
LA=$(lib pool_account_lease pa TK-9 "$H/bun/global.env" m-p3)
case "$LA" in name=b\ *) bad "P3 the lease gave project A the account of project B: $LA" ;; name=*) ok ;; *) bad "P3 no lease answer: $LA" ;; esac
grep -q 'fixture-b' "$H/bun/global.env" && bad "P3 project B's token is in project A's bundle" || ok
lib pool_account_others_ok a pa && bad "P3 pool_account_others_ok counts an account pinned to another project" || ok

# ══ P4 ═══════════════════════════════════════════════════════════════════════
newh p4; proj pa 2; proj pb 3; proj pc 1; acct a; empty_all a
tick
eq "P4 no machine for 3 projects" "$(runs)" 0
eq "P4 one capacity alert for 3 projects" "$(opened pool-intake-capacity)" 1
grep -q '6 waiting ticket' "$H/logs/lane-alerts" && ok || bad "P4 the count is not the sum 6: $(cat "$H/logs/lane-alerts")"
}

# ══ P5 ═══════════════════════════════════════════════════════════════════════
g_p5() {
newh p5; proj pa 3; label own:pa own-pa; settings '{"account.pa":"own:pa"}'; probe fixture-own-pa "DEAD 401"
tick; tick
eq "P5 a dead login starts no machine" "$(runs)" 0
eq "P5 one login alert" "$(opened pool-intake-login)" 1
eq "P5 no capacity alert" "$(opened pool-intake-capacity)" 0
AL=$(grep -- '--id pool-intake-login' "$H/logs/lane-alerts" | head -1)
case "$AL" in *own:pa*401*"3 waiting ticket"*) ok ;; *) bad "P5 the alert must name the account, the fault and 3 waiting tickets: $AL" ;; esac
grep -qE '(POST|PUT|DELETE|edit).*label' "$H/logs/gh-calls" && bad "P5 a label call was made" || ok
eq "P5 one probe inside the TTL" "$(grep -c 'fixture-own-pa' "$H/logs/probes")" 1
grep -q 'key=fixture-key' "$H/logs/probes" && bad "P5 the probe environment holds ANTHROPIC_API_KEY" || ok
probe fixture-own-pa "INCONCLUSIVE http 429"; age_words; tick
eq "P5 INCONCLUSIVE does not resolve" "$(resolved pool-intake-login)" 0
eq "P5 INCONCLUSIVE keeps the intake closed" "$(runs)" 0
probe fixture-own-pa "ALIVE http 200"; age_words; tick
eq "P5 ALIVE resolves the login alert" "$(resolved pool-intake-login)" 1
eq "P5 ALIVE starts the 3 tickets" "$(keys pa)" "TK-1 TK-2 TK-3 "
grep -rq 'fixture-' "$H/logs/lane-alerts" "$H/logs/fly-pool.log" "$H/state/quota/pool-intake" && bad "P5 a token reached an alert, a log or a state file" || ok
# One dead account, one with capacity: 1 login alert, open, the lease skips the dead one.
newh p5b; proj pa 1; acct a; acct b; quota a ok 1 1; quota b ok 50 50; probe fixture-a "DEAD 403"
tick
eq "P5b one login alert for the dead account" "$(opened pool-intake-login-a)" 1
eq "P5b the lease skips the dead account" "$(jq -r .auth_account "$H/state/fly-pool/pa"/*.json 2>/dev/null)" b
# The dead account leaves the registry: its alert resolves.
rm -f "$H/env/accounts.d/a.env" "$H/env/tokens.d/a-setup-token.env"; tick
eq "P5b an account that leaves the registry resolves its alert" "$(resolved pool-intake-login-a)" 1

# ══ P6 ═══════════════════════════════════════════════════════════════════════
newh p6; proj pa 1; acct a; quota a unreadable null null; quota default unreadable null null
tick
eq "P6 an unreadable meter starts the build" "$(keys pa)" "TK-1 "
eq "P6 exactly one intake line" "$(grep -c 'intake' "$H/logs/fly-pool.log")" 1
eq "P6 no alert" "$(opened pool-intake)" 0
}

# ══ P7 ═══════════════════════════════════════════════════════════════════════
g_p7() {
machine() { # machine <p> <mid> <key> [auth_account]
  jq -nc --arg m "$2" --arg k "$3" --arg t "${3#*-}" --arg aa "${4:-}" \
    '{machine:$m,key:$k,ticket_id:$t,attempt:0,deferrals:0,deaths:0,spawned_at:"2026-12-27T00:00:00Z"} + (if $aa == "" then {} else {auth_account:$aa} end)' \
    > "$H/state/fly-pool/$1/$2.json"
}
exhausted() { printf 'BUILD_DEFERRED execute session ended RUNNER_EXHAUSTED class=account-exhausted(quota) seen=account-exhausted runner=claude rc=1 exhausted=%s resets_at=%s\n' "$2" "$3" > "$H/probe/result-$1"; }
nohold() { rm -f "$H/state/pool/pa/_spawn-hold"; }
for pin in "" own:pa; do
  n=$([ -n "$pin" ] && echo pinned || echo default)
  newh "p7$n"; proj pa 1
  [ -n "$pin" ] && { label own:pa own-pa; settings '{"account.pa":"own:pa"}'; }
  machine pa mx TK-1; exhausted mx claude $((NOW + 7200)); rm -f "$H/state/build-queue/pa"/*.json; row pa TK-2 2
  ptick pa; nohold
  eq "P7 $n: the reap writes one mark" "$(ls "$H/state/quota/pool-intake" 2>/dev/null | grep -c '^empty-')" 1
  N0=$(runs); ptick pa
  eq "P7 $n: the next tick is closed" "$(runs)" "$N0"
  eq "P7 $n: the verdict is closed" "$(verdict pa)" closed
  LENV=(POOL_INTAKE_NOW=$((NOW + 7300))); eq "P7 $n: after the reset time it is open" "$(verdict pa)" open; LENV=()
  ptick pa POOL_INTAKE_NOW=$((NOW + 7300))
  [ "$(runs)" -gt "$N0" ] && ok || bad "P7 $n: the first tick after the reset starts nothing"
done
# Another runner's exhaustion and an api-key machine mark nothing.
newh p7n; proj pa 0; machine pa mo TK-1; exhausted mo openrouter $((NOW + 7200)); ptick pa
eq "P7 an exhausted openrouter marks no claude account" "$(ls "$H/state/quota/pool-intake" 2>/dev/null | grep -c '^empty-')" 0
newh p7k; proj pa 0; machine pa mk TK-1 apikey:pa; exhausted mk claude $((NOW + 7200)); ptick pa
eq "P7 an api-key machine marks no account" "$(ls "$H/state/quota/pool-intake" 2>/dev/null | grep -c '^empty-')" 0
}

# ══ P8 ═══════════════════════════════════════════════════════════════════════
g_p8() {
newh p8; proj pa 5; acct a; empty_all a
tick POOL_INTAKE_CHECK=0
eq "P8 the switch off starts the 5 tickets" "$(keys pa)" "TK-1 TK-2 TK-3 TK-4 TK-5 "
eq "P8 the switch off sends no alert" "$(opened pool-intake)" 0
eq "P8 the switch off probes nothing" "$(grep -c . "$H/logs/probes")" 0
newh p8r; proj pa 1; proj pb 1; acct a; empty_all a
settings '{"lane.fly-pool.pa.pool_intake_check":"0"}'; mkdir -p "$H/catalog"
henv bash "$SRC/bin/lanes-build.sh" --root "$SRC" --to "$H/catalog/lanes.json" >/dev/null 2>&1
tick
eq "P8 a project row turns it off for that project" "$(keys pa)" "TK-1 "
eq "P8 the other project stays closed" "$(keys pb)" ""
}

# ══ P9 ═══════════════════════════════════════════════════════════════════════
g_p9() {
newh p9; proj pa 6; acct a; empty_all a; row pa RB-77 77; row pa FXR-88 88
mkdir -p "$H/state/pool-stall" "$H/state/pool-underuse"
printf '{"since":%s}\n' $((NOW - 90000)) | tee "$H/state/pool-stall/pa.json" > "$H/state/pool-underuse/pa.json"
# A usable listing with nothing building: 6 waiting tickets would page today.
printf '[{"id":"other1","state":"started","updated_at":"2026-12-27T00:00:00Z"}]\n' > "$H/probe/listing"
ptick pa POOL_STALL_ALERT_S=60 POOL_UNDERUSE_ALERT_S=60
eq "P9 only the RB- row starts while closed" "$(keys pa)" "RB-77 "
grep -qE 'under-used|queued [0-9]+, building' "$H/logs/alert-lines" && bad "P9 a stall or under-use page: $(cat "$H/logs/alert-lines")" || ok
grep -q 'under-used for' "$H/logs/fly-pool.log" && bad "P9 the tick counted held tickets as under-use: $(grep 'under-used for' "$H/logs/fly-pool.log")" || ok
# The one slot is held by a machine that is not started: a stall, if tickets counted.
newh p9s; proj pa 6; acct a; empty_all a; mkdir -p "$H/state/pool-stall"
printf '{"since":%s}\n' $((NOW - 90000)) > "$H/state/pool-stall/pa.json"
printf '[{"id":"other1","state":"starting","created_at":"%s","updated_at":"%s"}]\n' "$(date -u +%FT%TZ)" "$(date -u +%FT%TZ)" > "$H/probe/listing"
jq -nc --arg t "$(date -u +%FT%TZ)" '{machine:"other1",key:"TK-50",ticket_id:"50",attempt:0,deferrals:0,deaths:0,spawned_at:$t}' > "$H/state/fly-pool/pa/other1.json"
printf '1\n' > "$H/flags/fly-pool-pa"
ptick pa POOL_STALL_ALERT_S=60
grep -q 'intake closed' "$H/logs/fly-pool.log" && ok || bad "P9 stall case: the tick did not reach the intake"
grep -q 'stall: queued' "$H/logs/fly-pool.log" && bad "P9 the tick counted held tickets as a stall: $(grep 'stall: queued' "$H/logs/fly-pool.log")" || ok
# The reuse loop of a healthy machine whose account can serve: the verdict of
# the project is what holds the ticket row (sourced alone, as the reap runs it).
reuse() { # reuse <held-rc> <own-rc> -> DESTROYED | REUSED
  mkdir -p "$H/ru/q" "$H/ru/pool" "$H/ru/bin"; rm -f "$H/ru/q"/* "$H/ru/pool"/*; : > "$H/ru/log"
  jq -nc '{key:"TK-NEXT",ticket_id:"2",attempt:0}' > "$H/ru/q/TK-NEXT.json"
  jq -nc '{machine:"m1",key:"TK-DONE"}' > "$H/ru/pool/m1.json"
  sed -n '/^next_job_or_destroy() {/,/^}/p' "$SRC/bin/fly-pool.sh" > "$H/ru/fn.sh"
  ( set +u
    HARNESS="$H/ru"; P=pa; APP=app; FLY=fly; QDIR="$H/ru/q"; POOL="$H/ru/pool"; LOG="$H/ru/log"
    MID=m1; MSTATE=started; KEY=TK-DONE; MF="$POOL/m1.json"; MACCT=a
    STAMP() { echo now; }; say() { echo "$*" >> "$LOG"; }; mexec() { return 0; }; mput() { return 0; }; push_preplan() { :; }
    fly() { echo "$*" >> "$LOG"; }; timeout() { shift; "$@"; }
    eval "pi_row_held() { return $1; }; pi_own_ok() { return $2; }"
    . "$H/ru/fn.sh"; next_job_or_destroy ) >/dev/null 2>&1
  [ -f "$H/ru/q/TK-NEXT.json" ] && echo DESTROYED || echo REUSED
}
eq "P9 a held row is not handed to a reaped machine" "$(reuse 0 0)" DESTROYED
eq "P9 a machine whose own account is unusable is not reused" "$(reuse 1 1)" DESTROYED
eq "P9 an open row on a good account is reused as today" "$(reuse 1 0)" REUSED
}

# ══ P10 ══════════════════════════════════════════════════════════════════════
accts() { jq -r '.auth_account // "default"' "$H/state/fly-pool/pa"/*.json 2>/dev/null | sort | uniq -c | awk '{print $2"="$1}' | tr '\n' ' '; }
rest() { sums pa | grep -v '^TK-1.json '; }
g_p10() {
local how B4
for how in dead empty; do
  newh "p10$how"; proj pa 4; acct a; quota a ok 5 5; printf 'claude 1\n' > "$H/fly/account-capacity.conf"
  if [ "$how" = dead ]; then probe fixture-default "DEAD 401"; else lib pi_mark_empty default $((NOW + 7200)) pa; fi
  B4=$(rest); tick; tick
  eq "P10 $how: one machine, on the good account" "$(accts)" "a=1 "
  eq "P10 $how: the oldest ticket has it" "$(keys pa)" "TK-1 "
  [ "$(rest)" = "$B4" ] && ok || bad "P10 $how: a waiting row file changed: $(rest)"
  eq "P10 $how: no waiting ticket spent a spawn-cap entry" "$(cat "$H/state/pool/pa"/TK-[234].spawns 2>/dev/null | wc -l | tr -d ' ')" 0
  eq "P10 $how: one line a tick names the wait" "$(grep -c 'intake: 3 ticket(s) of pa wait for a free account lease' "$H/logs/fly-pool.log")" 2
  grep -q "ships the owning box's default" "$H/logs/fly-pool.log" && bad "P10 $how: a machine shipped the default token" || ok
  # The first build ends: its lease is free, so the next ticket starts.
  rm -f "$H/state/fly-pool/pa"/*.json "$H/state/quota/leases/a"/*
  tick
  eq "P10 $how: a freed lease starts the next ticket" "$(keys pa)" "TK-2 "
done
}
g_p10b() {
local B4
# A default that can serve still takes the overflow, as before.
# Two ticks: the spawns of one tick run at the same time, and with no jobs
# service two of them can read the same free lease from the files.
newh p10ok; proj pa 1; acct a; quota a ok 5 5; printf 'claude 1\n' > "$H/fly/account-capacity.conf"
tick; row pa TK-2 2; row pa TK-3 3; tick
eq "P10 a default that can serve takes the overflow" "$(accts)" "a=1 default=2 "
# The race: the loop saw a free lease and another project took it before the
# spawn. The lease stub answers what the real one answers then.
newh p10r; proj pa 1; acct a; quota a ok 5 5; probe fixture-default "DEAD 401"
printf '\npool_account_lease() { printf "name=default reason=all_leased label= leases=0 five_h=\\n"; }\n' >> "$H/bin/lib/pool-account.sh"
B4=$(sums pa); tick
eq "P10 race: no machine on the dead default" "$(runs)" 0
[ "$(sums pa)" = "$B4" ] && ok || bad "P10 race: the row file changed"
grep -q 'no account lease (all_leased) and the default token cannot serve' "$H/logs/fly-pool.log" && ok || bad "P10 race: spawn_one did not say why: $(tail -3 "$H/logs/fly-pool.log")"
eq "P10 race: the spawn-cap entry is given back" "$(cat "$H/state/pool/pa/TK-1.spawns" 2>/dev/null | wc -l | tr -d ' ')" 0
# An exhausted default marks itself; the healthy account goes on with no hold.
newh p10h; proj pa 0; acct a; quota a ok 5 5
jq -nc --arg t "$(date -u +%FT%TZ)" '{machine:"mx",key:"TK-1",ticket_id:"1",attempt:0,deferrals:0,deaths:0,spawned_at:$t}' > "$H/state/fly-pool/pa/mx.json"
printf 'BUILD_DEFERRED execute session ended RUNNER_EXHAUSTED class=account-exhausted(quota) seen=account-exhausted runner=claude rc=1 exhausted=claude resets_at=%s\n' $((NOW + 7200)) > "$H/probe/result-mx"
ptick pa
[ ! -e "$H/state/pool/pa/_spawn-hold" ] && ok || bad "P10 an exhausted default holds the project while account a can serve"
ptick pa
eq "P10 the requeued ticket starts on the healthy account" "$(accts)" "a=1 "
}

# ══ T1: is an account usable ════════════════════════════════════════════════
g_t1() {
newh t1; proj pa 1; acct a
word() { mkdir -p "$H/state/quota/pool-intake"; printf '%s\t%s\n' "$2" "$(( $(date +%s) - ${3:-10} ))" > "$H/state/quota/pool-intake/login-$1"; }
clr() { scratch_rm "$H/state/quota"; mkdir -p "$H/state/quota"; }
clr; quota a ok 10 100;                eq "T1 meter capped (week)" "$(usable a pa)" no
clr; quota a ok 10 10; word a "DEAD 401"; eq "T1 login DEAD 401" "$(usable a pa)" no
clr; quota a ok 10 10; word a "DEAD 401" 4000; eq "T1 a DEAD word older than 3 TTLs is unknown" "$(usable a pa)" yes
clr; quota a ok 10 10; mkdir -p "$H/state/quota/cooldown/claude"; date +%s > "$H/state/quota/cooldown/claude/a"
                                       eq "T1 cooling on this box" "$(usable a pa)" no
clr; quota a ok 10 10
R=$(henv bash -c '. "$HARNESS/bin/lib/pool-account.sh"; . "$HARNESS/bin/lib/pool-intake.sh"; fcd_live() { [ "$3" = a ]; }; pi_account_ok a pa; echo $?' 2>/dev/null)
                                       eq "T1 cooling in the fleet row only" "$R" 1
clr; lib pi_mark_empty default $((NOW + 7200)) pa; eq "T1 empty mark, reset in 2 h" "$(usable default pa)" no
clr; quota a unreadable null null;     eq "T1 meter unreadable" "$(usable a pa)" yes
clr; quota a ok 10 10 999999;          eq "T1 meter stale" "$(usable a pa)" yes
eq "T1 a stale meter leaves the intake open" "$(verdict pa)" open
clr; quota a ok 10 10; word a "UNKNOWN"; eq "T1 login INCONCLUSIVE" "$(usable a pa)" yes
clr; lib pi_mark_empty default $((NOW + 7200)) pa; quota default ok 5 5 -30
                                       eq "T1 empty mark older than a metered reading" "$(usable default pa)" yes
clr; lib pi_mark_empty default "" pa;  eq "T1 a mark with no reset time uses the cooldown window" "$(usable default pa)" no
LENV=(POOL_INTAKE_NOW=$((NOW + 21700))); eq "T1 and ends after ACCOUNT_COOLDOWN_SECS" "$(usable default pa)" yes; LENV=()
# Known-empty default, stale others: the lease must not ship default.
clr; quota a ok 10 10 999999; lib pi_mark_empty default $((NOW + 7200)) pa
mkdir -p "$H/bun"; printf 'CLAUDE_CODE_OAUTH_TOKEN=fixture-default\n' > "$H/bun/global.env"
LA=$(henv bash -c '. "$HARNESS/bin/lib/pool-account.sh"; . "$HARNESS/bin/lib/pool-intake.sh"; pi_verdict pa; pool_account_lease pa TK-1 "$1" m-t1' _ "$H/bun/global.env" 2>/dev/null)
case "$LA" in name=a\ *) ok ;; *) bad "T1 default is empty and a is stale: the lease must rank a, got '$LA'" ;; esac
# An API-key project and a non-claude first rung are never held.
clr; empty_all a; settings '{"claude_auth.pa":"api-key"}'; eq "T1 an api-key project is open" "$(verdict pa)" open
settings '{}'; eq "T1 the same accounts close an oauth project" "$(verdict pa)" closed
mkdir -p "$H/state/model-routes"; printf '0\tfixture-model\tcodex\n' > "$H/state/model-routes/build.execute@pa.tsv"
eq "T1 a codex first rung is open" "$(verdict pa)" open
printf '0\tfixture-model\tclaude\n' > "$H/state/model-routes/build.execute@pa.tsv"; eq "T1 a claude first rung is closed" "$(verdict pa)" closed
R=$(env -u HARNESS -u H bash -c '. "$1"; pi_verdict pa && pi_account_ok a pa && ! pi_row_held TK-1; echo $?' _ "$SRC/bin/lib/pool-intake.sh" 2>/dev/null)
eq "T1 with no harness root everything is open" "$R" 0
}

# ══ T2: may a project use an account ════════════════════════════════════════
g_t2() {
newh t2; proj pa 1; proj po 1; acct a; acct b; label own:project-3 own-project-3; quota a ok 1 1; quota b ok 1 1
settings '{"account.po":"own:project-3","account.pb":"b","account.ps":"shared"}'
eq "T2 shared project, unpinned registry account" "$(usable a pa)" yes
eq "T2 pinned project, its own label" "$(usable own:project-3 po)" yes
eq "T2 pinned project, its own label by alias" "$(usable claude:project-3-dedicated po)" yes
eq "T2 the row value shared is not a pin" "$(usable a ps)" yes
eq "T2 shared project, an account pinned by another project" "$(usable b pa)" no
eq "T2 pinned project, a free pool account" "$(usable a po)" no
eq "T2 pinned project, default" "$(usable default po)" no

quota claude:project-3-dedicated ok 1 100; eq "T2 a capped meter under the alias closes the pinned project" "$(verdict po)" closed
}

GROUPS_ALL="${INTAKE_TEST_GROUPS:-g_p1 g_p3 g_p5 g_p7 g_p8 g_p9 g_p10 g_p10b g_t1 g_t2}"
for g in $GROUPS_ALL; do
  ( PASS=0; FAIL=0; "$g"; printf 'COUNT %s %s\n' "$PASS" "$FAIL" ) > "$T/$g.out" 2>&1 &
done
wait
for g in $GROUPS_ALL; do
  grep -v '^COUNT ' "$T/$g.out"
  read -r _ gp gf < <(grep '^COUNT ' "$T/$g.out") || bad "group $g did not finish"
  PASS=$((PASS + ${gp:-0})); FAIL=$((FAIL + ${gf:-0})); gp=""; gf=""
done

[ ! -s "$T/net-calls" ] && ok || bad "a network call was made: $(head -3 "$T/net-calls")"
echo "pool-intake: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
