#!/bin/bash
# tests/exec-headroom.bh-10764-test.sh — BH-10764 T3: the dollar-headroom
# pre-flight for a project pinned to its own claude account.
#
#   H1   spend_limit_reached=1: refuse.
#   H2   in_overage=1, limit 500, used 490 (headroom 10 < 25): refuse.
#   H3   in_overage=1, limit 500, used 470 (headroom 30): run (near miss).
#   H4   in_overage=0, used 499, limit 500: run (inside the weekly credits).
#   H5   status=no-login (the live project-3 meter): run, one log line.
#   H6   no snapshot row: run, one log line.
#   H7   the read fails (curl rc 7 shape): run, one log line.
#   H8   a snapshot 2 h old: run, one log line.
#   H9   stage plan: run, no read.
#   H10  pin claude:project-6 (not own:): run, no read.
#   H11  EXEC_HEADROOM=0: run, no read.
#   H11b the meter label comes from catalog/cost-accounts.json through the
#        aliases (own:project-2 -> project-2), else the pin without own:.
#   H12  bin/agent-call.sh execute, pin own:testco, meter spend_limit_reached=1:
#        0 fake-claude calls, $OUT line 1 AGENT_CALL_NO_HEADROOM, rc 76,
#        no claude cost row, routing row headroom_preflight.
#   H13  the same with status=no-login: 1 call, one exec-headroom.log line.
#   H14  stage plan with the spend limit reached: 1 call.
#   H15  every knob unset: the defaults refuse below $25 (24.99) and run at 25.
#
# The jobs worker is reached only through a stubbed _jobs_req (0 network calls).
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/model-route-stub.sh" || exit 1
. "$DIR/bin/lib/exec-headroom.sh" || exit 1
mrs_fixture "$T" p-own
mkdir -p "$T/bin" "$T/fakebin" "$T/flags" "$T/locks" "$T/logs" "$T/state" "$T/env/accounts.d" "$T/catalog"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: got [$2] want [$3]"; }

NOW=1795000000
iso() { date -u -d "@$1" '+%Y-%m-%dT%H:%M:%SZ'; }
FRESH=$(iso $((NOW - 600))); OLD=$(iso $((NOW - 7200)))
# snap <box> <ts> <status> <slr> <ovr> <limit> <used> — the live row shape of
# GET /api/metrics/extra-usage (worker/jobs/src/routes/usage.js).
snap() {
  jq -cn --arg b "$1" --arg ts "$2" --arg st "$3" --argjson slr "$4" --argjson ovr "$5" --argjson lim "$6" --argjson used "$7" \
    '{snapshots:[{box:$b,ts:$ts,session_pct:10,weekly_pct:100,extra_enabled:1,extra_used_usd:$used,
      spend_limit_reached:$slr,in_overage:$ovr,extra_limit_usd:$lim,extra_pct:null,status:$st,error_body:null}],until:null}'
}
EMPTY='{"snapshots":[],"until":null}'

# ---------- H1-H11: ehp_check against a stubbed _jobs_req --------------------
# The stub answers from $RESP and counts calls in $T/reads; READ_FAIL=1 is a
# failed transport (rc 1, what _jobs_req returns on curl rc 7).
_jobs_req() {
  echo "$1 $2 to=${JOBS_TIMEOUT:-}" >> "$T/reads"
  [ "${READ_FAIL:-0}" = 1 ] && return 1
  printf '%s' "$RESP"
}
check() { # check <stage> <pin> -> "rc reads loglines"
  : > "$T/reads"; : > "$T/logs/exec-headroom.log"
  local out rc
  out=$(HARNESS_TEST_SANDBOX=1 HARNESS="$T" EHP_NOW=$NOW ehp_check p-own "$1" "$2"); rc=$?
  printf '%s' "$out" > "$T/last-out"
  printf '%s %s %s' "$rc" "$(grep -c . "$T/reads")" "$(grep -c . "$T/logs/exec-headroom.log")"
}

RESP=$(snap testco "$FRESH" ok 1 1 500 500);   R=$(check execute own:testco); eq H1 "$R" "1 1 0"
case "$(cat "$T/last-out")" in *"spend limit is reached"*) ok ;; *) bad "H1 reason: $(cat "$T/last-out")" ;; esac
grep -q 'GET /api/metrics/extra-usage?box=testco&limit=1 to=5' "$T/reads" && ok || bad "H1 read: $(cat "$T/reads")"
RESP=$(snap testco "$FRESH" ok 0 1 500 490);   R=$(check execute own:testco); eq H2 "$R" "1 1 0"
case "$(cat "$T/last-out")" in *'$10.00 headroom, under $25'*) ok ;; *) bad "H2 reason: $(cat "$T/last-out")" ;; esac
RESP=$(snap testco "$FRESH" ok 0 1 500 470);   R=$(check execute own:testco); eq H3 "$R" "0 1 0"
RESP=$(snap testco "$FRESH" ok 0 0 500 499);   R=$(check execute own:testco); eq H4 "$R" "0 1 0"
RESP=$(snap testco "$FRESH" no-login 1 1 500 500); R=$(check execute own:testco); eq H5 "$R" "0 1 1"
grep -q ' p-own execute testco unread:status=no-login$' "$T/logs/exec-headroom.log" && ok || bad "H5 log: $(cat "$T/logs/exec-headroom.log")"
RESP="$EMPTY";                                 R=$(check execute own:testco); eq H6 "$R" "0 1 1"
RESP=$(snap testco "$FRESH" ok 1 1 500 500); R=$(READ_FAIL=1 check execute own:testco); eq H7 "$R" "0 1 1"
grep -q 'unread:read-failed$' "$T/logs/exec-headroom.log" && ok || bad "H7 log: $(cat "$T/logs/exec-headroom.log")"
RESP=$(snap testco "$OLD" ok 1 1 500 500);     R=$(check execute own:testco); eq H8 "$R" "0 1 1"
grep -q 'unread:stale=7200s$' "$T/logs/exec-headroom.log" && ok || bad "H8 log: $(cat "$T/logs/exec-headroom.log")"
RESP=$(snap testco "$FRESH" ok 1 1 500 500);   R=$(check plan own:testco); eq H9 "$R" "0 0 0"
R=$(check execute claude:project-6); eq H10 "$R" "0 0 0"
R=$(EXEC_HEADROOM=0 check execute own:testco); eq H11 "$R" "0 0 0"
R=$(EXEC_HEADROOM_STAGES="plan,execute" check plan own:testco); eq "H11 stages knob" "$R" "1 1 0"
# A row for another meter in the answer is not this account's.
RESP=$(snap other "$FRESH" ok 1 1 500 500);    R=$(check execute own:testco); eq "H11 other box" "$R" "0 1 1"

# H11b the meter label
cat > "$T/catalog/account-aliases.json" <<'EOF'
{"own:project-2": ["claude:project-2-dedicated"]}
EOF
cat > "$T/catalog/cost-accounts.json" <<'EOF'
{"_comment":["fixture"],"accounts":{"project-2":{"auth_accounts":["claude:project-2-dedicated"]},"other":{"auth_accounts":[]}}}
EOF
eq "H11b alias" "$(HARNESS="$T" _ehp_meter_label own:project-2)" project-2
eq "H11b fallback" "$(HARNESS="$T" _ehp_meter_label own:testco)" testco

# H15 the defaults, every knob unset
unset EXEC_HEADROOM EXEC_HEADROOM_STAGES EXEC_HEADROOM_MIN_USD EXEC_HEADROOM_MAX_AGE_S EXEC_HEADROOM_TIMEOUT_S
RESP=$(snap testco "$FRESH" ok 0 1 100 75.01); R=$(check execute own:testco); eq "H15 24.99 refused" "$R" "1 1 0"
RESP=$(snap testco "$FRESH" ok 0 1 100 75);    R=$(check execute own:testco); eq "H15 25.00 runs" "$R" "0 1 0"
RESP=$(snap testco "$(iso $((NOW - 3600)))" ok 1 1 500 500); R=$(check execute own:testco); eq "H15 3600 s is fresh" "$R" "1 1 0"
RESP=$(snap testco "$(iso $((NOW - 3601)))" ok 1 1 500 500); R=$(check execute own:testco); eq "H15 3601 s is stale" "$R" "0 1 1"
unset -f _jobs_req

# ---------- H12-H14: the production entry point ------------------------------
OWN="sk-ant-oat""01-bh10764-own-pin-fixture"
printf 'CLAUDE_CODE_OAUTH_TOKEN=%s\n' "$OWN" > "$T/env/accounts.d/own:testco.env"; chmod 600 "$T/env/accounts.d/own:testco.env"
jq -n --argjson fa "$(date -u +%s)" '{fetched_at:$fa,values:{"account.p-own":"own:testco"},seeded:{}}' > "$T/state/settings-cache.json"
# The jobs client agent-call sources from $HARNESS/bin: _jobs_req only, from a
# fixture file. Any other path answers "not found".
cat > "$T/bin/jobs-client.sh" <<'EOF'
_jobs_req() {
  echo "$1 $2" >> "$JOBS_READS"
  case "$2" in /api/metrics/extra-usage\?*) cat "$JOBS_FIXTURE"; return 0 ;; esac
  return 2
}
EOF
cat > "$T/fakebin/claude" <<'EOF'
#!/bin/bash
case " $* " in *" --help "*) printf -- '  --session-id <uuid>\n'; exit 0 ;; esac
echo claude >> "$ORDER_SINK"
printf '{"result":"ok","subtype":"success","is_error":false,"usage":{"input_tokens":5,"output_tokens":1},"total_cost_usd":0.01}\n'; exit 0
EOF
cat > "$T/fakebin/timeout" <<'EOF'
#!/bin/bash
[ "${1:-}" = "--kill-after" ] && shift 2
case "${1:-}" in --kill-after=*) shift ;; esac
shift
exec "$@"
EOF
for r in grok codex; do printf '#!/bin/bash\necho %s >> "$ORDER_SINK"; exit 1\n' "$r" > "$T/fakebin/$r"; done
printf '#!/bin/bash\necho subscription\n' > "$T/bin/billing-mode.sh"
printf '#!/bin/bash\nexit 0\n' > "$T/bin/beat.sh"
printf '#!/bin/bash\necho "test rules"\n' > "$T/bin/sync-agent-rules.sh"
chmod +x "$T/fakebin/"* "$T/bin/"*.sh
echo '{}' > "$T/auth-catalog.json"

run_call() { # run_call <stage> — bin/agent-call.sh with claude as the only runner
  local st="$1"; shift
  : > "$T/order"; : > "$T/jobs-reads"; : > "$T/logs/exec-headroom.log"; : > "$T/logs/failovers.log"
  rm -f "$T/logs/cost.csv" "$T/out.txt"*
  local up; up=$(printf '%s' "$st" | tr a-z A-Z)
  ( export HARNESS_TEST_SANDBOX=1 ORDER_SINK="$T/order" JOBS_READS="$T/jobs-reads" JOBS_FIXTURE="$T/meter.json" EHP_NOW=$NOW \
           PATH="$T/fakebin:$PATH" HARNESS="$T" HOME="$T" ACCOUNTS_DIR="$T/env/accounts.d" LADDER_BACKOFF_SECS=0 \
           "RUNNER_$up=claude" AGENT_CALL_RUNNERS=claude CONTEXT_BUDGETS="$DIR/catalog/context-budgets.json" \
           AUTH_ACCOUNTS_CATALOG="$T/auth-catalog.json" JOBS_URL=
    env -u ACCOUNT_ROUTING -u OPENROUTER_API_KEY -u FIREWORKS_API_KEY -u CLAUDE_CODE_OAUTH_TOKEN -u ANTHROPIC_API_KEY \
      -u ACCOUNT_OWN_PROJECTS -u HARNESS_TICKET -u JOB_ID -u EXEC_HEADROOM -u EXEC_HEADROOM_STAGES \
      "$@" bash "$DIR/bin/agent-call.sh" "$st" p-own claude-opus-5 600 "$T/out.txt" "hello" >/dev/null 2>&1 )
  echo $?
}
calls()       { grep -c '^claude' "$T/order" 2>/dev/null || true; }
claude_rows() { local n; n=$(grep -c ',p-own,[a-z]*,claude,' "$T/logs/cost.csv" 2>/dev/null); echo "${n:-0}"; }

# H12 the spend limit is reached: nothing is called
snap testco "$FRESH" ok 1 1 500 500 > "$T/meter.json"
RC=$(run_call execute)
eq "H12 claude calls" "$(calls)" 0
eq "H12 rc" "$RC" 76
case "$(head -1 "$T/out.txt" 2>/dev/null)" in "AGENT_CALL_NO_HEADROOM pinned account own:testco: the spend limit is reached"*) ok ;;
  *) bad "H12 \$OUT line 1: $(head -1 "$T/out.txt" 2>/dev/null)" ;; esac
eq "H12 claude cost rows" "$(claude_rows)" 0
grep -q ',p-own,execute,claude-opus-5,own:testco,headroom_preflight$' "$T/logs/account-routing.log" && ok \
  || bad "H12 routing row: $(tail -1 "$T/logs/account-routing.log" 2>/dev/null)"
grep -q 'headroom pre-flight refused pinned account own:testco' "$T/logs/failovers.log" && ok || bad "H12 failovers: $(cat "$T/logs/failovers.log")"
grep -q 'extra-usage?box=testco&limit=1' "$T/jobs-reads" && ok || bad "H12 meter read: $(cat "$T/jobs-reads")"

# H13 the meter cannot be read (no-login): the call runs
snap testco "$FRESH" no-login 1 1 500 500 > "$T/meter.json"
RC=$(run_call execute)
eq "H13 claude calls" "$(calls)" 1
eq "H13 rc" "$RC" 0
eq "H13 log lines" "$(grep -c 'p-own execute testco unread:status=no-login' "$T/logs/exec-headroom.log")" 1

# H14 stage plan: no pre-flight
snap testco "$FRESH" ok 1 1 500 500 > "$T/meter.json"
RC=$(run_call plan)
eq "H14 claude calls" "$(calls)" 1
grep -q 'extra-usage' "$T/jobs-reads" && bad "H14 the meter was read for stage plan" || ok

echo "exec-headroom.bh-10764: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
