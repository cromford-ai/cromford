#!/bin/bash
# tests/llm-gate-unreadable-alert.bh-10661-test.sh — the spend gate fails open
# in 3 places, and since BH-10661 each one raises one deduplicated alert. The
# gate decision does not change: every case below that alerts also allows.
#
#   A1   cap set, spend read times out: rc 0, 1 cap-unreadable alert with the
#        lane, $10, `timeout`, the box and "the call was allowed"
#   A2   the same call again on the same day: rc 0, still 1 alert
#   A3   ceiling and cap set, the read answers HTML: rc 0, 1 ceiling-unreadable
#        alert ($20, not-json) and 1 cap-unreadable alert, 2 different ids
#   A3b  a second lane, same day, same failure: its own alert
#   A4   the REAL bin/agent-call.sh in a tree without bin/lib/llm-gate.sh: the
#        fake runner is called and 1 gate-missing alert names llm-gate.sh;
#        a second run raises no second alert
#   A4b  the same without bin/lib/call-guard.sh: 1 alert names call-guard.sh
#   A4c  one shared function in agent-call.sh, called by the 4 stubs (pin)
#   A5   the fake alert-line exits 1: rc 0, 1 failovers.log line
#   A6   read works, under the cap: rc 0, 0 alerts
#   A7   read works, over the cap: rc 2, the reason text of before this change
#   A8   fail, good read, good read: 1 "read recovered" line, still 1 alert
#   A9   the fake alert-line sleeps 20 s: the gate returns in under 5 s
#   A10  the decision table: no read or a good read, 0 alerts, same rc
#   A11  no llm-gate-rsf.* temp file is left behind
#   K1-K9 the failure class of the read, driven through the REAL _jobs_req
#        with a fake curl
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/llm-gate-unreadable-alert.bh-10661-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
# TEST-CHANGE BH-6052: agent-call keys its gate-missing flag on today's UTC day; never straddle 00:00Z.
. "$(dirname "$0")/lib/day-boundary.sh" || exit 1
. "$(dirname "$0")/lib/wait-for.sh" || exit 1
clear_boundary 86400 120 || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

# The gate's day is pinned (LLM_GATE_NOW); every lib case reads this one day.
NOW=1795000000
DAY=$(date -u -d "@$NOW" +%Y%m%d)

# --- fixture -----------------------------------------------------------------
# write_fakes <tree>: the fake worker (curl), the fake pager (alert-line.sh),
# the fake vendor (claude). Written BEFORE the closure install, which keeps a
# file that is already there.
write_fakes() {
  local t="$1"
  mkdir -p "$t/fakebin" "$t/bin/lib" "$t/flags" "$t/logs" "$t/state" "$t/locks" "$t/tmp"
  # The worker. llm-spend answers from $SPEND_MODE; anything else is a 404.
  cat > "$t/fakebin/curl" <<'EOF'
#!/bin/bash
URL="${!#}"
printf '%s\n' "$URL" >> "${REQ_LOG:-/dev/null}"
case "$URL" in
  */api/metrics/llm-spend\?*)
    case "${SPEND_MODE:-ok:0}" in
      ok:*)    printf '{"usd":%s,"calls":3}\n200' "${SPEND_MODE#ok:}" ;;
      timeout) exit 28 ;;
      refused) exit 7 ;;
      http503) printf '{"error":"boom"}\n503' ;;
      http404) printf '{"error":"no"}\n404' ;;
      html)    printf '<html>oops</html>\n200' ;;
      nousd)   printf '{"calls":3}\n200' ;;
      badusd)  printf '{"usd":"abc"}\n200' ;;
    esac ;;
  *) printf '{"error":"not found"}\n404' ;;
esac
EOF
  # The pager: one line per call, then exit $FAKE_ALERT_RC.
  cat > "$t/bin/alert-line.sh" <<'EOF'
#!/bin/bash
echo "$$" >> "$HARNESS/alert-pids"
[ -n "${FAKE_ALERT_SLEEP:-}" ] && exec sleep "$FAKE_ALERT_SLEEP"  # determinism: ok a pager that never answers; A9 asserts the gate does not wait for it
printf '%s\n' "$*" >> "$HARNESS/alerts.log"
exit "${FAKE_ALERT_RC:-0}"
EOF
  cat > "$t/fakebin/claude" <<'EOF'
#!/bin/bash
echo claude >> "$ORDER_SINK"
echo '{"result":"the answer","usage":{"input_tokens":10,"output_tokens":2},"total_cost_usd":0.01}'
EOF
  cat > "$t/fakebin/timeout" <<'EOF'
#!/bin/bash
[ "${1:-}" = "--kill-after" ] && shift 2
case "${1:-}" in --kill-after=*) shift ;; esac
shift
exec "$@"
EOF
  printf '#!/bin/bash\nexit 0\n' > "$t/bin/beat.sh"
  printf '#!/bin/bash\necho subscription\n' > "$t/bin/billing-mode.sh"
  echo '{"version":1,"lanes":[]}' > "$t/lanes.json"
  echo '{"lanes":[]}' > "$t/budgets.json"
  chmod +x "$t/fakebin/"* "$t/bin/"*.sh
  for f in bin/jobs-client.sh bin/lib/llm-gate.sh bin/agent-call.sh; do
    ( cd "$DIR" && scratch_install_closure "$f" "$t" ) >/dev/null || { echo "cannot install the closure of $f"; exit 1; }
  done
}
write_fakes "$T"

# settings <json-values>: the box's settings cache (fresh, so no fetch).
settings() { jq -nc --argjson v "$1" --argjson fa "$(date -u +%s)" '{fetched_at:$fa,values:$v,seeded:{}}' > "$T/state/settings-cache.json"; }
reset() {
  rm -f "$T/flags/"* "$T/alerts.log" "$T/alert-pids" "$T/req.log"
  : > "$T/logs/failovers.log"; : > "$T/logs/lane-gate.log"; rm -rf "$T/state/lane-gate" "$T/state/gate-alerted"
  settings '{}'
}
nalerts() { [ -f "$T/alerts.log" ] && grep -c . "$T/alerts.log" || echo 0; }
nfail()   { grep -c . "$T/logs/failovers.log"; }

# gate <lane> [VAR=VAL ...] -> "rc|LLM_GATE_REASON" from the REAL
# llm_gate_precall, sourced with the REAL jobs client. It waits for the
# background alert send before it prints, unless NOWAIT=1. PRE is shell code
# run after the libs load (K8 replaces _jobs_req with a stub there).
gate() {
  local ln="$1"; shift
  env -i PATH="$T/fakebin:/usr/local/bin:/usr/bin:/bin" HOME="$T" HARNESS="$T" TMPDIR="$T/tmp" \
    JOBS_URL=https://jobs.invalid HARNESS_SECRET=fixture-secret JOBS_RETRIES=0 JOBS_OVERLOAD_RETRIES=0 \
    JOBS_BOX=test-box LLM_GATE_NOW="$NOW" LANE_REGISTRY="$T/lanes.json" AGENT_CALL_LANE="$ln" \
    REQ_LOG="$T/req.log" "$@" \
    bash -c '
      . "$HARNESS/bin/jobs-client.sh"
      . "$HARNESS/bin/lib/llm-gate.sh"
      eval "${PRE:-}"
      t0=$(date +%s)  # determinism: ok elapsed bound for A9 only, see there
      llm_gate_precall triage testproj; rc=$?
      t1=$(date +%s)  # determinism: ok elapsed bound for A9 only, see there
      [ "${NOWAIT:-0}" = 1 ] || wait
      printf "%s|%s|%s\n" "$rc" "$LLM_GATE_REASON" "$((t1-t0))"' 2>/dev/null
}
rcof()  { printf '%s' "${1%%|*}"; }
reaof() { local r="${1#*|}"; printf '%s' "${r%|*}"; }
CEIL() { printf '{"spend.ceiling.%s.day_usd":"%s"}' "$1" "$2"; }

# =============================================================================
# A1 / A2 — cap set, the read times out
# =============================================================================
reset
R=$(gate gate-lane LLM_USD_CAP_DAY=10 SPEND_MODE=timeout)
[ "$(rcof "$R")" = 0 ] && ok || bad "A1 rc: $R, want 0 (fail open)"
[ "$(nalerts)" = 1 ] && ok || bad "A1 want 1 alert, got $(nalerts): $(cat "$T/alerts.log" 2>/dev/null)"
A=$(cat "$T/alerts.log" 2>/dev/null)
for w in cap-unreadable gate-lane '$10' timeout test-box 'the call was allowed' \
         "--id llm-gate:cap-unreadable:gate-lane:test-box:$DAY" '--project fleet'; do
  grep -qF -- "$w" <<<"$A" && ok || bad "A1 the alert does not carry '$w': $A"
done
[ -e "$T/state/gate-alerted/alerted-llm-gate-cap-unreadable-gate-lane-$DAY" ] && ok || bad "A1 no dedupe marker"
grep -q 'could not be read' "$T/logs/lane-gate.log" && grep -q 'Read failure: timeout' "$T/logs/lane-gate.log" && ok \
  || bad "A1 the lane-gate.log line lost its text or has no class: $(cat "$T/logs/lane-gate.log")"
R=$(gate gate-lane LLM_USD_CAP_DAY=10 SPEND_MODE=timeout)
[ "$(rcof "$R")" = 0 ] && [ "$(nalerts)" = 1 ] && ok || bad "A2 second call: rc=$(rcof "$R") alerts=$(nalerts), want 0 and 1"

# =============================================================================
# A3 / A3b — ceiling and cap set, the read answers text that is not JSON
# =============================================================================
reset; settings "$(CEIL gate-lane 20)"
R=$(gate gate-lane LLM_USD_CAP_DAY=10 SPEND_MODE=html)
[ "$(rcof "$R")" = 0 ] && ok || bad "A3 rc: $R, want 0"
[ "$(nalerts)" = 2 ] && ok || bad "A3 want 2 alerts, got $(nalerts): $(cat "$T/alerts.log" 2>/dev/null)"
CL=$(grep 'ceiling-unreadable' "$T/alerts.log" 2>/dev/null)
[ "$(grep -c . <<<"$CL")" = 1 ] && grep -qF '$20' <<<"$CL" && grep -qF 'not-json' <<<"$CL" \
  && grep -qF 'the call was allowed' <<<"$CL" && grep -qF -- "--id llm-gate:ceiling-unreadable:gate-lane:test-box:$DAY" <<<"$CL" && ok \
  || bad "A3 the ceiling alert: $CL"
grep 'cap-unreadable' "$T/alerts.log" 2>/dev/null | grep -qF '$10' && ok || bad "A3 no separate cap alert: $(cat "$T/alerts.log" 2>/dev/null)"
R=$(gate gate-lane-b LLM_USD_CAP_DAY=10 SPEND_MODE=html)
[ "$(rcof "$R")" = 0 ] && [ "$(grep -c 'cap-unreadable.*gate-lane-b' "$T/alerts.log")" = 1 ] && ok \
  || bad "A3b a second lane raised no alert of its own: $(cat "$T/alerts.log" 2>/dev/null)"
R=$(gate gate-lane LLM_USD_CAP_DAY=10 SPEND_MODE=html)
[ "$(nalerts)" = 3 ] && ok || bad "A3 a second call on gate-lane raised more alerts: $(nalerts)"

# =============================================================================
# A5 — the alert send fails
# =============================================================================
reset
R=$(gate gate-lane LLM_USD_CAP_DAY=10 SPEND_MODE=timeout FAKE_ALERT_RC=1)
[ "$(rcof "$R")" = 0 ] && ok || bad "A5 rc: $R, want 0"
[ "$(nfail)" = 1 ] && grep -q 'cap-unreadable' "$T/logs/failovers.log" && grep -q 'gate-lane' "$T/logs/failovers.log" && ok \
  || bad "A5 want 1 failovers.log line naming cap-unreadable and the lane: $(cat "$T/logs/failovers.log")"

# =============================================================================
# A6 / A7 — the read works
# =============================================================================
reset
R=$(gate gate-lane LLM_USD_CAP_DAY=10 SPEND_MODE=ok:2)
[ "$(rcof "$R")" = 0 ] && [ "$(nalerts)" = 0 ] && [ "$(nfail)" = 0 ] && ok \
  || bad "A6 under the cap: rc=$(rcof "$R") alerts=$(nalerts) failovers=$(nfail), want 0/0/0"
reset
R=$(gate gate-lane LLM_USD_CAP_DAY=10 SPEND_MODE=ok:50)
[ "$(rcof "$R")" = 2 ] && ok || bad "A7 over the cap: $R, want rc 2"
[ "$(reaof "$R")" = 'usd-cap-day lane spent=$50 cap=$10 lane=gate-lane' ] && ok || bad "A7 reason changed: '$(reaof "$R")'"
[ "$(nalerts)" = 0 ] && ok || bad "A7 an over-cap refusal raised an unreadable alert: $(cat "$T/alerts.log")"

# =============================================================================
# A8 — the read recovers the same day
# =============================================================================
reset
gate gate-lane LLM_USD_CAP_DAY=10 SPEND_MODE=timeout >/dev/null
grep -q 'read recovered' "$T/logs/lane-gate.log" && bad "A8 a recovered line before any good read" || ok
R1=$(gate gate-lane LLM_USD_CAP_DAY=10 SPEND_MODE=ok:2)
R2=$(gate gate-lane LLM_USD_CAP_DAY=10 SPEND_MODE=ok:2)
[ "$(rcof "$R1")" = 0 ] && [ "$(rcof "$R2")" = 0 ] && ok || bad "A8 good reads: $R1 / $R2"
[ "$(grep -c 'gate-lane: cap-unreadable read recovered' "$T/logs/lane-gate.log")" = 1 ] && ok \
  || bad "A8 want 1 'read recovered' line: $(cat "$T/logs/lane-gate.log")"
[ "$(nalerts)" = 1 ] && ok || bad "A8 want still 1 alert, got $(nalerts)"
# A good read with no failure before it writes no recovered line.
reset
gate gate-lane LLM_USD_CAP_DAY=10 SPEND_MODE=ok:2 >/dev/null
grep -q 'read recovered' "$T/logs/lane-gate.log" && bad "A8 a recovered line with no failure: $(cat "$T/logs/lane-gate.log")" || ok
# The ceiling read recovers the same way.
reset; settings "$(CEIL gate-lane 20)"
gate gate-lane SPEND_MODE=refused >/dev/null
gate gate-lane SPEND_MODE=ok:2 >/dev/null
[ "$(grep -c 'gate-lane: ceiling-unreadable read recovered' "$T/logs/lane-gate.log")" = 1 ] && [ "$(nalerts)" = 1 ] && ok \
  || bad "A8 ceiling recovery: alerts=$(nalerts) log=$(cat "$T/logs/lane-gate.log")"

# =============================================================================
# A9 — a slow pager never delays the call
# =============================================================================
reset
R=$(gate gate-lane LLM_USD_CAP_DAY=10 SPEND_MODE=timeout FAKE_ALERT_SLEEP=20 NOWAIT=1)
EL="${R##*|}"
[ "$(rcof "$R")" = 0 ] && [ "$EL" -lt 5 ] && ok || bad "A9 the gate waited on the pager: rc=$(rcof "$R") elapsed=${EL}s"
wait_for 10 test -s "$T/alert-pids" || true
[ -s "$T/alert-pids" ] && ok || bad "A9 the pager was never started"
while read -r p; do kill "$p" 2>/dev/null; done < "$T/alert-pids"
# A killed send is a failed send: one failovers.log line, written after the kill.
wait_for 10 grep -q 'cap-unreadable' "$T/logs/failovers.log" || true
[ "$(nfail)" = 1 ] && ok || bad "A9 the killed send wrote $(nfail) failovers.log lines, want 1"

# =============================================================================
# A10 — the decision table: same rc as before, and no alert
# =============================================================================
dt() { # dt <label> <want-rc> <settings-json> [VAR=VAL ...]
  local lbl="$1" want="$2" s="$3" R; shift 3
  reset; settings "$s"
  R=$(gate gate-lane "$@")
  [ "$(rcof "$R")" = "$want" ] && [ "$(nalerts)" = 0 ] && [ "$(nfail)" = 0 ] && ok \
    || bad "A10 $lbl: rc=$(rcof "$R") want $want; alerts=$(nalerts) failovers=$(cat "$T/logs/failovers.log")"
}
dt "cap 0, read down"            0 '{}' LLM_USD_CAP_DAY=0 SPEND_MODE=timeout
dt "no cap, no row, read down"   0 '{}' SPEND_MODE=timeout
dt "ceiling off, read down"      0 "$(CEIL gate-lane off)" SPEND_MODE=timeout
dt "ceiling 0, read down"        0 "$(CEIL gate-lane 0)" SPEND_MODE=timeout
dt "ceiling abc, read down"      0 "$(CEIL gate-lane abc)" SPEND_MODE=timeout
dt "ceiling read ok:0"           0 "$(CEIL gate-lane 20)" SPEND_MODE=ok:0
dt "cap read ok:0"               0 '{}' LLM_USD_CAP_DAY=10 SPEND_MODE=ok:0
dt "gate disabled, read down"    0 "$(CEIL gate-lane 20)" LLM_USD_CAP_DAY=10 SPEND_MODE=timeout LLM_GATE_DISABLE=1
dt "lane disabled"               2 '{}' LLM_LANE_ENABLED=0 LLM_USD_CAP_DAY=10 SPEND_MODE=timeout
reset; settings "$(CEIL gate-lane 20)"; touch "$T/flags/spend-ceiling-off"
R=$(gate gate-lane SPEND_MODE=timeout)
[ "$(rcof "$R")" = 0 ] && [ "$(nalerts)" = 0 ] && ok || bad "A10 spend-ceiling-off switch: $R alerts=$(nalerts)"
reset
R=$(gate fly-pool LLM_USD_CAP_DAY=10 SPEND_MODE=timeout LLM_GATE_IN_TICKET=1)
[ "$(rcof "$R")" = 0 ] && [ "$(nalerts)" = 0 ] && ok || bad "A10 fly-pool in an admitted ticket: $R alerts=$(nalerts)"
reset
R=$(gate gate-lane LLM_LANE_ENABLED=0)
[ "$(reaof "$R")" = 'lane-disabled gate-lane' ] && ok || bad "A10 lane-disabled reason: '$(reaof "$R")'"

# =============================================================================
# K1-K9 — the failure class, through the REAL _jobs_req
# =============================================================================
kc() { # kc <label> <want-class> [VAR=VAL ...]
  local lbl="$1" want="$2" R; shift 2
  reset
  R=$(gate "k-$lbl" LLM_USD_CAP_DAY=10 "$@")
  [ "$(rcof "$R")" = 0 ] && [ "$(nalerts)" = 1 ] && grep -qF "read failure: $want)" "$T/alerts.log" && ok \
    || bad "K $lbl: rc=$(rcof "$R") want class '$want': $(cat "$T/alerts.log" 2>/dev/null)"
}
kc timeout   timeout        SPEND_MODE=timeout
kc refused   transport-rc7  SPEND_MODE=refused
kc h503      http-503       SPEND_MODE=http503
kc h404      http-404       SPEND_MODE=http404
kc html      not-json       SPEND_MODE=html
kc nousd     no-usd         SPEND_MODE=nousd
kc badusd    no-usd         SPEND_MODE=badusd
kc nourl     not-configured SPEND_MODE=ok:1 JOBS_URL=
kc stub      unknown        SPEND_MODE=ok:1 'PRE=_jobs_req() { return 1; }'

# =============================================================================
# A11 — no temp file left behind
# =============================================================================
LEFT=$(find "$T/tmp" -name 'llm-gate-rsf.*' 2>/dev/null | head -3)
[ -z "$LEFT" ] && ok || bad "A11 rsf temp files left: $LEFT"

# =============================================================================
# A4 / A4b — the REAL agent-call in a tree with a gate library missing
# =============================================================================
ac() { # ac <tree> -> rc of the real agent-call in that tree
  local w="$1"
  ( cd "$w" && env -u HARNESS_TICKET -u AGENT_CALL_TICKET -u AGENT_CALL_PR -u AGENT_CALL_FP -u JOB_ID \
      -u COST_RUN_ID -u LLM_GATE_IN_TICKET -u LLM_USD_CAP_DAY \
      PATH="$w/fakebin:$PATH" HARNESS="$w" HOME="$w" TMPDIR="$w/tmp" ORDER_SINK="$w/order" \
      HARNESS_SECRET=fixture-secret JOBS_URL=https://jobs.invalid JOBS_RETRIES=0 JOBS_BOX=test-box \
      LANE_REGISTRY="$w/lanes.json" CONTEXT_BUDGETS="$w/budgets.json" \
      CALL_GUARD=0 CLAUDE_CODE_OAUTH_TOKEN=tok ANTHROPIC_API_KEY= \
      OPENROUTER_API_KEY= FIREWORKS_API_KEY= CODEX_API_KEY= OPENAI_API_KEY= ACCOUNT_ROUTING=0 \
      LADDER_TIER2_GROK=0 LADDER_BACKOFF_SECS=0 LADDER_SAME_RETRIES=0 \
      AGENT_CALL_RUNNERS= AGENT_CALL_LEDGER=0 LANE_GATE_DISABLE=1 \
      AGENT_CALL_LANE=gate-lane IRON_LAW_LANES=none COST_TRANSCRIPT_ROWS=1 \
      bash "$w/bin/agent-call.sh" triage testproj claude-fable-5-1 60 "$w/out.txt" "hello" >/dev/null 2>"$w/err" )
  echo $?
}
TODAY=$(date -u +%Y%m%d)
for lib in llm-gate.sh call-guard.sh; do
  W="$T/w-$lib"; write_fakes "$W"
  rm -f "$W/bin/lib/$lib"
  R=$(ac "$W")
  [ "$R" = 0 ] && [ "$(grep -c . "$W/order" 2>/dev/null)" = 1 ] && ok \
    || bad "A4 [$lib absent] the runner was not reached: rc=$R order=$(cat "$W/order" 2>/dev/null) err=$(head -c 400 "$W/err")"
  wait_for 10 test -s "$W/alerts.log" || true
  N=$(grep -c 'gate-missing' "$W/alerts.log" 2>/dev/null)
  [ "${N:-0}" = 1 ] && grep -qF "bin/lib/$lib" "$W/alerts.log" && grep -qF -- "--id gate-missing:$lib:test-box:$TODAY" "$W/alerts.log" \
    && grep -qF test-box "$W/alerts.log" && ok \
    || bad "A4 [$lib absent] want 1 gate-missing alert naming $lib: $(cat "$W/alerts.log" 2>/dev/null)"
  [ -e "$W/state/gate-alerted/alerted-gate-missing-$lib-$TODAY" ] && ok || bad "A4 [$lib absent] no dedupe marker"
  R=$(ac "$W")
  sleep 1  # determinism: ok a bound for a send that must NOT happen; nothing to poll for
  [ "$R" = 0 ] && [ "$(grep -c . "$W/order")" = 2 ] && [ "$(grep -c 'gate-missing' "$W/alerts.log")" = 1 ] && ok \
    || bad "A4 [$lib absent] second run: rc=$R order=$(grep -c . "$W/order") alerts=$(cat "$W/alerts.log")"
done
# Both libraries present: no gate-missing alert.
W="$T/w-all"; write_fakes "$W"
R=$(ac "$W")
sleep 1  # determinism: ok a bound for a send that must NOT happen; nothing to poll for
[ "$R" = 0 ] && ! grep -q 'gate-missing' "$W/alerts.log" 2>/dev/null && ok \
  || bad "A4 both libs present: rc=$R alerts=$(cat "$W/alerts.log" 2>/dev/null)"

# A4c — one shared function, not a copied block (a pin beside the A4 behaviour).
AC="$DIR/bin/agent-call.sh"
[ "$(grep -c '^_ac_gate_missing()' "$AC")" = 1 ] && ok || bad "A4c _ac_gate_missing is not defined once"
for fn in llm_gate_precall llm_gate_runner_ok call_guard_precall call_guard_rung_ok; do
  grep -qE "\|\| ${fn}\(\) *\{ *_ac_gate_missing " "$AC" && ok || bad "A4c the $fn stub does not call _ac_gate_missing"
done
[ "$(grep -c -- '--id "gate-missing:' "$AC")" = 1 ] && ok || bad "A4c the alert id is spelled more than once in agent-call.sh"

echo "llm-gate-unreadable-alert: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
