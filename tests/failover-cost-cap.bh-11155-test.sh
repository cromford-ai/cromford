#!/bin/bash
# tests/failover-cost-cap.bh-11155-test.sh — a vendor change that costs many
# times the first runner alerts once a lane a day, and over a second bound it
# does not run (bin/lib/failover-cost-cap.sh, the rung gate in
# bin/agent-call.sh's run_attempt).
#
# THE DEFECT (BH-11155). project-3 triage on claude ended rc 1 at 0 USD on
# 2026-11-24/25, and the ladder then ran Codex on the same fingerprint at 18 to
# 20 times the claude cost per call (449 calls, 2,221 USD) with no alert.
#
# Cases:
#   F1  fcc_decide table: strict bounds, unknown alerts, 0 knobs.
#   F2  DRIVEN: claude fails rc 1, codex history 5x -> codex runs, one
#       lane-alert line with id failover-cost:testproj:eval:codex:<date>, and
#       codex's row note has failover=claude>codex:ratio=5.00:alert=1.
#   F3  a second such call the same day -> still one ALERTS.log line.
#   F4  codex history 20x -> codex is never called, rc 75,
#       AGENT_CALL_REFUSED failover-cost in $OUT.err under claude's own error,
#       a 0 USD refused row.
#   F5  codex history 2x -> codex runs, no alert, note alert=0.
#   F6  no codex history -> unknown ratio: alert and run; with no knob env the
#       defaults 3 and 10 are used.
#   F7  same-runner path: a claude primary that succeeds is never gated.
#
# No network: stub claude/codex/grok/curl on PATH; the real lane-alert.sh.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/model-route-stub.sh" || exit 1
mrs_fixture "$T" testproj
mkdir -p "$T/bin" "$T/bin/lib" "$T/fakebin" "$T/flags" "$T/locks" "$T/logs" "$T/state" "$T/env/accounts.d"
# The alert id carries the UTC date (one alert a lane a day): F2-F7 must not
# straddle midnight. 300 s covers the driven calls.
# TEST-CHANGE BH-6052: the day stamp below is read by the code and again here; never straddle 00:00Z.
. "$(dirname "$0")/lib/day-boundary.sh" || exit 1
clear_boundary 86400 300 || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

# =============================================================================
# F1. fcc_decide, pure.
# =============================================================================
(
  . "$DIR/bin/lib/failover-cost-cap.sh" || exit 1
  while IFS='|' read -r r ax rx want; do
    got=$(fcc_decide "$r" "$ax" "$rx")
    [ "$got" = "$want" ] || echo "F1 fcc_decide $r $ax $rx: want $want, got $got"
  done <<'EOF'
2.00|3|10|run
3.00|3|10|run
3.01|3|10|alert
5.00|3|10|alert
10.00|3|10|alert
10.01|3|10|refuse
20.00|3|10|refuse
unknown|3|10|alert
50.00|0|10|run
unknown|0|10|run
50.00|3|0|alert
EOF
) > "$T/f1.out" 2>&1
[ ! -s "$T/f1.out" ] && ok || { while IFS= read -r l; do bad "$l"; done < "$T/f1.out"; }

# =============================================================================
# The driven fixture.
# =============================================================================
cat > "$T/fakebin/claude" <<'EOF'
#!/bin/bash
case " $* " in *" --help "*) printf -- '  --resume <sessionId>\n'; exit 0 ;; esac
echo "claude" >> "$ORDER_SINK"
case "${CLAUDE_MODE:-fail}" in
  ok) printf '{"result":"claude answered","usage":{"input_tokens":5,"output_tokens":1},"total_cost_usd":0.01}\n'; exit 0 ;;
esac
echo "API Error: overloaded fixture" >&2
printf '{"result":"could not do it","usage":{"input_tokens":5,"output_tokens":1}}\n'; exit 1
EOF
cat > "$T/fakebin/codex" <<'EOF'
#!/bin/bash
echo "codex" >> "$ORDER_SINK"; echo "codex answered"; exit 0
EOF
cat > "$T/fakebin/grok" <<'EOF'
#!/bin/bash
echo "grok" >> "$ORDER_SINK"; echo "grok is not configured" >&2; exit 1
EOF
cat > "$T/fakebin/timeout" <<'EOF'
#!/bin/bash
[ "${1:-}" = "--kill-after" ] && shift 2
case "${1:-}" in --kill-after=*) shift ;; esac
shift
exec "$@"
EOF
for v in curl wget; do
  printf '#!/bin/bash\necho "%s $*" >> "%s/net.log"\nexit 7\n' "$v" "$T" > "$T/fakebin/$v"
done
printf '#!/bin/bash\necho subscription\n' > "$T/bin/billing-mode.sh"
printf '#!/bin/bash\nexit 0\n' > "$T/bin/beat.sh"
printf '#!/bin/bash\necho "test rules"\n' > "$T/bin/sync-agent-rules.sh"
printf '#!/bin/bash\necho "1 2 3 4"\n' > "$T/bin/codex-usage.sh"
cp "$DIR/bin/account-pick.sh" "$T/bin/account-pick.sh"
chmod +x "$T/fakebin/"* "$T/bin/"*.sh
# The REAL alert writer and its state machine: the once-a-day rule is its.
scratch_install_closure bin/lane-alert.sh "$T" >/dev/null || bad "fixture: cannot install bin/lane-alert.sh"
touch "$T/flags/alert-quarantine-disabled" "$T/flags/remediation-disabled"
: > "$T/alerts.conf"; : > "$T/net.log"

HDR="ts,host,project,stage,runner,model,rc,duration_s,input_toks,output_toks,cache_read,cache_write,cost_usd,billing_mode,auth_fp,auth_account,session_id,row_source,result_usd,ticket,job_id,pr,run_id,note,lane_id,guard_fp"
# history <codex-usd|none> — 10 rc-0 claude eval rows at 0.25 USD, 10 codex rows at <usd>.
history() {
  { echo "$HDR"
    for i in 1 2 3 4 5 6 7 8 9 10; do
      echo "2026-11-29T10:0$((i % 10)):00Z,box,testproj,eval,claude,claude-opus-5,0,30,1,1,1,1,0.25,subscription,none,unknown,s$i,transcript,,,,,,,,"
      # A failed claude row at 0 USD never moves the median.
      echo "2026-11-29T11:0$((i % 10)):00Z,box,testproj,eval,claude,<synthetic>,1,3,0,0,0,0,0,subscription,none,unknown,f$i,unbilled,,,,,,,,"
      [ "$1" = none ] || echo "2026-11-29T12:0$((i % 10)):00Z,box,testproj,eval,codex,gpt-x,0,60,1,1,1,1,$1,api,none,unknown,c$i,result,,,,,,,,"
    done
  } > "$T/logs/cost.csv"
}
RC=0
run_call() { # run_call <keep-alerts:0|1> <env...>
  local keep="$1"; shift
  : > "$T/order"; : > "$T/logs/failovers.log"; rm -f "$T/out.txt" "$T/out.txt".*
  [ "$keep" = 1 ] || { : > "$T/logs/ALERTS.log"; rm -rf "$T/state/alerts"; }
  ( export ORDER_SINK="$T/order" PATH="$T/fakebin:$PATH" HARNESS="$T" HOME="$T" \
           ACCOUNTS_DIR="$T/env/accounts.d" LADDER_BACKOFF_SECS=0 LADDER_TIER2_GROK=0 \
           RUNNER_EVAL=claude RUNNER_EVAL_FALLBACK=codex CODEX_API_KEY=x CALL_GUARD=0 \
           ALERTS_CONF="$T/alerts.conf" JOBS_URL=https://jobs.test \
           CONTEXT_BUDGETS="$DIR/catalog/context-budgets.json"
    env -u JOB_ID -u HARNESS_TICKET -u AGENT_CALL_TICKET -u AGENT_CALL_FP -u COST_KEY -u ACCOUNT_ROUTING -u OPENROUTER_API_KEY -u FIREWORKS_API_KEY \
      -u CLAUDE_CODE_OAUTH_TOKEN -u ANTHROPIC_API_KEY -u OPENROUTER_FALLBACK -u AGENT_CALL_RUNNERS \
      -u FAILOVER_COST_ALERT_X -u FAILOVER_COST_REFUSE_X -u FAILOVER_COST_MIN_SAMPLES -u FAILOVER_COST_HISTORY_ROWS \
      "$@" bash "$DIR/bin/agent-call.sh" eval testproj claude-opus-5 600 "$T/out.txt" "hello" \
      >/dev/null 2>&1 ); RC=$?
}
ran() { grep -c "^$1\$" "$T/order" 2>/dev/null || true; }
order() { tr '\n' ',' < "$T/order"; }
alerts() { grep -c 'failover-cost' "$T/logs/ALERTS.log" 2>/dev/null || true; }
codex_note() { awk -F, '$5 == "codex" && $17 !~ /^c[0-9]+$/ { n = $24 } END { print n }' "$T/logs/cost.csv"; }
TODAY=$(date -u +%F)

# F2 — codex at 5x: runs, one alert, note alert=1
history 1.25
run_call 0 env
[ "$(ran claude)" -ge 1 ] && ok || bad "F2 fixture: claude never ran ($(order))"
[ "$(ran codex)" = 1 ] && ok || bad "F2 codex at 5x must run once, ran $(ran codex) ($(order))"
[ "$(alerts)" = 1 ] && ok || bad "F2 want 1 failover-cost alert line, got $(alerts): $(cat "$T/logs/ALERTS.log")"
[ -f "$T/state/alerts/failover-cost:testproj:eval:codex:$TODAY.json" ] || ls "$T/state/alerts" 2>/dev/null | grep -q "failover-cost.testproj.eval.codex.$TODAY" \
  && ok || bad "F2 no open alert id failover-cost:testproj:eval:codex:$TODAY: $(ls "$T/state/alerts" 2>&1)"
case "$(codex_note)" in *"failover=claude>codex:ratio=5.00:alert=1"*) ok ;; *) bad "F2 codex row note '$(codex_note)' lacks failover=claude>codex:ratio=5.00:alert=1" ;; esac
[ "$RC" = 0 ] && ok || bad "F2 want rc 0 from the codex rung, got $RC"

# F3 — a second call the same day: the alert is counted, not sent again
run_call 1 env
[ "$(ran codex)" = 1 ] && ok || bad "F3 codex must run on the second call too ($(order))"
[ "$(alerts)" = 1 ] && ok || bad "F3 two calls in one day must send 1 alert line, got $(alerts): $(cat "$T/logs/ALERTS.log")"

# F4 — codex at 20x: refused, never called, rc 75
history 5.00
run_call 0 env
[ "$(ran codex)" = 0 ] && ok || bad "F4 codex at 20x must never be called ($(order))"
[ "$RC" = 75 ] && ok || bad "F4 want rc 75, got $RC"
grep -q '^AGENT_CALL_REFUSED failover-cost ratio=20.00 refuse_x=10' "$T/out.txt.err" 2>/dev/null \
  && ok || bad "F4 \$OUT.err lacks the refusal marker: $(cat "$T/out.txt.err" 2>/dev/null)"
grep -q 'overloaded fixture' "$T/out.txt.err" 2>/dev/null && ok || bad "F4 claude's own error text was lost from \$OUT.err"
grep -q 'FAILOVER-COST REFUSED' "$T/logs/failovers.log" && ok || bad "F4 no failovers.log line: $(cat "$T/logs/failovers.log")"
awk -F, '$5 == "codex" && $18 == "refused" && $13 == "0" && $24 ~ /refused:failover-cost:ratio=20.00/' "$T/logs/cost.csv" | grep -q . \
  && ok || bad "F4 no 0 USD refused codex row: $(grep ',codex,' "$T/logs/cost.csv" | tail -2)"
[ "$(alerts)" = 1 ] && ok || bad "F4 a refusal must alert too, got $(alerts)"

# F5 — codex at 2x: runs, no alert, note alert=0
history 0.50
run_call 0 env
[ "$(ran codex)" = 1 ] && ok || bad "F5 codex at 2x must run ($(order))"
[ "$(alerts)" = 0 ] && ok || bad "F5 2x must not alert: $(cat "$T/logs/ALERTS.log")"
case "$(codex_note)" in *"failover=claude>codex:ratio=2.00:alert=0"*) ok ;; *) bad "F5 codex row note '$(codex_note)' lacks ratio=2.00:alert=0" ;; esac

# F6 — no codex history: unknown, alert and run
history none
run_call 0 env
[ "$(ran codex)" = 1 ] && ok || bad "F6 an unknown ratio must still run ($(order))"
[ "$(alerts)" = 1 ] && ok || bad "F6 an unknown ratio must alert, got $(alerts)"
case "$(codex_note)" in *"failover=claude>codex:ratio=unknown:alert=1"*) ok ;; *) bad "F6 codex row note '$(codex_note)'" ;; esac
# F6b — the refuse knob: 20x with FAILOVER_COST_REFUSE_X=0 alerts and runs.
history 5.00
run_call 0 env FAILOVER_COST_REFUSE_X=0
[ "$(ran codex)" = 1 ] && ok || bad "F6b FAILOVER_COST_REFUSE_X=0 must never refuse ($(order))"
# F6c — FAILOVER_COST_ALERT_X=0 turns the cap off.
run_call 0 env FAILOVER_COST_ALERT_X=0
[ "$(ran codex)" = 1 ] && [ "$(alerts)" = 0 ] && ok || bad "F6c FAILOVER_COST_ALERT_X=0 must run with no alert (codex $(ran codex), alerts $(alerts))"

# F7 — claude succeeds: no vendor change, no gate, no note
history 5.00
run_call 0 env CLAUDE_MODE=ok
[ "$(ran codex)" = 0 ] && [ "$RC" = 0 ] && [ "$(alerts)" = 0 ] && ok || bad "F7 a claude success must not touch the gate (rc $RC, $(order), alerts $(alerts))"
grep -q 'failover=' "$T/logs/cost.csv" && bad "F7 a failover= token on a call with no vendor change" || ok

[ ! -s "$T/net.log" ] && ok || bad "a network call was made: $(cat "$T/net.log")"
echo "failover-cost-cap: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
