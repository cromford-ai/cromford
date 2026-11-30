#!/bin/bash
# tests/cli-end-reason.bh-10764-test.sh — BH-10764 T2: the claude CLI's own end
# reason rides a non-zero cost row's note as the LAST field `end=...`.
#
#   C1   rc 0 prints nothing.
#   C2   rc 1, envelope subtype=success is_error=false, empty stderr:
#        end=success/0/- (the shape of the project-3/project-2 rc 1 rows).
#   C3   rc 1, is_error=true, result "API Error: 500 ...": err1 from the result.
#   C4   rc 1, no envelope, stderr "Error: ...": end=none/-/Error: ...
#   C5   a token and an email on the stderr line are scrubbed.
#   C6   `;` `,` `=` folded to spaces, the first non-empty line only.
#   C7   a 500-char line is cut at CLI_END_ERR_MAX (default 120; 60 when set).
#   C8   bin/agent-call.sh (stage execute) with a fake claude that writes an
#        is_error:true envelope and exits 1: the cost row note ends
#        end=success/1/done, the rc stays 1, failovers.log has the line.
#   C9   the same fake exiting 0 with a success envelope: no end= on the row.
#
# BH-10764 T3: a finished session is not a failed call (cer_success_rc1).
#   F1   agent-call, MODEL claude-fable-5-1 (its ladder has a claude-opus rung,
#        another family), fake claude writes a success envelope and exits 1:
#        exactly 1 claude invocation (no re-buy), agent-call rc 0, cost row
#        rc 0, note carries cli_rc=1;end=success/0/-, one failovers line.
#   F2   the same with is_error:true: rc 1 kept, the ladder escalates.
#   F3   cer_success_rc1 table, reclassify: rc 1 + success/false/"done".
#   F4   keep: is_error true; subtype error_max_turns / error_during_execution
#        / error_max_budget_usd; empty or absent result.
#   F5   keep: no envelope; non-JSON envelope; a JSON array.
#   F6   keep: rc 2, rc 0, rc 143, rc 124 with a success envelope.
#   F7   agent-call: success envelope, exit 1, a $OUT.ctxkill marker on disk:
#        no reclassify (the marker block breaks first), rc not 0.
#   F8   agent-call with CLI_RC1_AS_FINISHED=0: rc 1 kept, the ladder escalates.
#   F9   the knob unset is the default 1 (F1 runs with it unset), and a value
#        that is not 0 or 1 reads as the default.
#
# 0 network calls: fake CLIs on PATH, JOBS_URL empty.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/model-route-stub.sh" || exit 1
. "$DIR/bin/lib/cli-end-reason.sh" || exit 1
mrs_fixture "$T" p-end
mkdir -p "$T/bin" "$T/fakebin" "$T/flags" "$T/locks" "$T/logs" "$T/state" "$T/env/accounts.d" "$T/u"
PASS=0; FAIL=0
unset CLI_RC1_AS_FINISHED CALL_MODEL
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: got [$2] want [$3]"; }

# ---------- C1-C7: cer_note --------------------------------------------------
U="$T/u"
printf '{"result":"done","subtype":"success","is_error":false,"total_cost_usd":1}\n' > "$U/ok.json"
: > "$U/empty.err"
eq C1 "$(HARNESS="$T" cer_note "$U/ok.json" "$U/empty.err" 0)" ""
eq C2 "$(HARNESS="$T" cer_note "$U/ok.json" "$U/empty.err" 1)" "end=success/0/-"

printf '{"result":"API Error: 500 {\\"type\\":\\"error\\"}","subtype":"success","is_error":true}\n' > "$U/err.json"
eq C3 "$(HARNESS="$T" cer_note "$U/err.json" "$U/empty.err" 1)" "end=success/1/API Error: 500 {type:error}"

printf 'Error: the session could not start\n' > "$U/start.err"
eq C4 "$(HARNESS="$T" cer_note "$U/none.json" "$U/start.err" 1)" "end=none/-/Error: the session could not start"

TOKV="sk-ant-oat""01-fixtureBH10764abcdefghijklmnop"
printf 'auth failed for ops.fixture@example.com with %s\n' "$TOKV" > "$U/tok.err"
C5=$(HARNESS="$T" cer_note "$U/none.json" "$U/tok.err" 1)
case "$C5" in *"$TOKV"*|*fixtureBH10764*) bad "C5 token on the note: $C5" ;; *) ok ;; esac
case "$C5" in *example.com*) bad "C5 email on the note: $C5" ;; *) ok ;; esac
case "$C5" in "end=none/-/auth failed for "*) ok ;; *) bad "C5 shape: $C5" ;; esac

printf '\n\n  a=b; c,d\nsecond line\nthird line\n' > "$U/fold.err"
eq C6 "$(HARNESS="$T" cer_note "$U/none.json" "$U/fold.err" 1)" "end=none/-/a b c d"

printf 'x%.0s' $(seq 1 500) > "$U/long.err"; echo >> "$U/long.err"
C7=$(HARNESS="$T" cer_note "$U/none.json" "$U/long.err" 1)
eq C7 "${#C7}" 131   # "end=none/-/" is 11 chars, then 120
C7b=$(CLI_END_ERR_MAX=60 HARNESS="$T" cer_note "$U/none.json" "$U/long.err" 1)
eq C7b "${#C7b}" 71
C7c=$(CLI_END_ERR_MAX=abc HARNESS="$T" cer_note "$U/none.json" "$U/long.err" 1)
eq C7c "${#C7c}" 131
# A missing stderr file and a missing envelope: still one field, rc 0.
HARNESS="$T" cer_note "$U/nope.json" "$U/nope.err" 2 >/dev/null; eq C7d "$?" 0

# ---------- C8/C9: the production entry point --------------------------------
cat > "$T/fakebin/claude" <<'EOF'
#!/bin/bash
case " $* " in *" --help "*) printf -- '  --session-id <uuid>\n'; exit 0 ;; esac
echo claude >> "$ORDER_SINK"
[ -n "${FAKE_MARKER:-}" ] && echo "ceiling=1 total=2 calls=1 session=x" > "$FAKE_MARKER"
printf '{"result":"done","subtype":"success","is_error":%s,"usage":{"input_tokens":5,"output_tokens":1},"total_cost_usd":1}\n' "${FAKE_IS_ERROR:-false}"
exit "${FAKE_CLAUDE_RC:-1}"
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
echo '{}' > "$T/catalog.json"

run_call() { # run_call [ENV=...] — bin/agent-call.sh execute, claude only
  : > "$T/order"; : > "$T/logs/failovers.log"; rm -f "$T/logs/cost.csv" "$T/out.txt"*
  ( export ORDER_SINK="$T/order" PATH="$T/fakebin:$PATH" HARNESS="$T" HOME="$T" \
           ACCOUNTS_DIR="$T/env/accounts.d" LADDER_BACKOFF_SECS=0 \
           RUNNER_EXECUTE=claude AGENT_CALL_RUNNERS=claude CONTEXT_BUDGETS="$DIR/catalog/context-budgets.json" \
           AUTH_ACCOUNTS_CATALOG="$T/catalog.json" JOBS_URL=
    env -u ACCOUNT_ROUTING -u RUNNER_EXECUTE_FALLBACK -u OPENROUTER_API_KEY -u FIREWORKS_API_KEY \
      -u CLAUDE_CODE_OAUTH_TOKEN -u ANTHROPIC_API_KEY -u ACCOUNT_OWN_PROJECTS -u HARNESS_TICKET -u JOB_ID \
      "$@" bash "$DIR/bin/agent-call.sh" execute p-end "${CALL_MODEL:-claude-opus-5}" 600 "$T/out.txt" "hello" >/dev/null 2>&1 )
  echo $?
}
claude_rows() { local n; n=$(grep -c ',p-end,execute,claude,' "$T/logs/cost.csv" 2>/dev/null); echo "${n:-0}"; }
claude_row()  { grep ',p-end,execute,claude,' "$T/logs/cost.csv" 2>/dev/null | head -1; }

RC=$(run_call FAKE_CLAUDE_RC=1 FAKE_IS_ERROR=true)
grep -q '^claude' "$T/order" && ok || bad "C8 the fake claude never ran: $(cat "$T/order")"
eq "C8 one claude row" "$(claude_rows)" 1
ROW=$(claude_row)
eq "C8 rc column" "$(awk -F, '{print $7}' <<<"$ROW")" 1
case "$ROW" in *",end=success/1/done,"*|*";end=success/1/done,"*) ok ;; *) bad "C8 the note does not end end=success/1/done: $ROW" ;; esac
grep -q 'execute claude: rc 1 end=success/1/done' "$T/logs/failovers.log" && ok || bad "C8 failovers line: $(cat "$T/logs/failovers.log")"
[ "$RC" != 0 ] && ok || bad "C8 agent-call rc $RC: an is_error rc 1 read as success"

RC=$(run_call FAKE_CLAUDE_RC=0)
eq "C9 rc" "$RC" 0
eq "C9 one claude row" "$(claude_rows)" 1
case "$(claude_row)" in *end=*) bad "C9 end= on an rc 0 row: $(claude_row)" ;; *) ok ;; esac

# ---------- F3-F6: cer_success_rc1 decision table -----------------------------
yes_() { cer_success_rc1 "$2" "$3" && ok || bad "$1: want reclassify ($2 rc $3)"; }
no_()  { cer_success_rc1 "$2" "$3" && bad "$1: want keep rc ($2 rc $3)" || ok; }
w() { printf '%s\n' "$2" > "$U/$1.json"; }
w ok2   '{"result":"done","subtype":"success","is_error":false}'
w ie    '{"result":"done","subtype":"success","is_error":true}'
w mt    '{"result":"done","subtype":"error_max_turns","is_error":false}'
w dx    '{"subtype":"error_during_execution","is_error":false}'
w mb    '{"result":"done","subtype":"error_max_budget_usd","is_error":false}'
w er    '{"result":"","subtype":"success","is_error":false}'
w nr    '{"subtype":"success","is_error":false}'
w noie  '{"result":"done","subtype":"success"}'
w arr   '[{"result":"done","subtype":"success","is_error":false}]'
printf 'not json at all\n' > "$U/bad.json"
yes_ F3 "$U/ok2.json" 1
no_ F4-is_error "$U/ie.json" 1
no_ F4-max_turns "$U/mt.json" 1
no_ F4-during_execution "$U/dx.json" 1
no_ F4-max_budget "$U/mb.json" 1
no_ F4-empty_result "$U/er.json" 1
no_ F4-no_result "$U/nr.json" 1
no_ F4-no_is_error "$U/noie.json" 1
no_ F5-no_envelope "$U/absent.json" 1
no_ F5-non_json "$U/bad.json" 1
no_ F5-array "$U/arr.json" 1
no_ F5-no_path "" 1
no_ F6-rc2 "$U/ok2.json" 2
no_ F6-rc0 "$U/ok2.json" 0
no_ F6-rc143 "$U/ok2.json" 143
no_ F6-rc124 "$U/ok2.json" 124
no_ F6-rc-empty "$U/ok2.json" ""

# ---------- F1/F2/F7/F8/F9: the production entry point ------------------------
# claude-fable-5-1 walks claude.ladder: fable-5-1, opus-5-5, opus-5. The next
# rung is another family, so an ordinary rc 1 re-buys the session on opus.
claude_calls() { grep -c '^claude' "$T/order"; }

RC=$(CALL_MODEL=claude-fable-5-1 run_call FAKE_CLAUDE_RC=1)
eq "F1 claude invocations (no re-buy)" "$(claude_calls)" 1
eq "F1 agent-call rc" "$RC" 0
eq "F1 one claude row" "$(claude_rows)" 1
ROW=$(claude_row)
eq "F1 rc column" "$(awk -F, '{print $7}' <<<"$ROW")" 0
case "$ROW" in *"cli_rc=1;end=success/0/-"*) ok ;; *) bad "F1 the note lacks cli_rc=1;end=success/0/-: $ROW" ;; esac
grep -q 'exited 1 with a success envelope' "$T/logs/failovers.log" && ok || bad "F1 failovers line: $(cat "$T/logs/failovers.log")"
grep -q 'retrying as' "$T/logs/failovers.log" && bad "F1 the ladder re-bought the session" || ok
eq "F1 \$OUT is the result" "$(head -1 "$T/out.txt" 2>/dev/null)" "done"

RC=$(CALL_MODEL=claude-fable-5-1 run_call FAKE_CLAUDE_RC=1 FAKE_IS_ERROR=true)
[ "$RC" != 0 ] && ok || bad "F2 agent-call rc $RC: an is_error rc 1 read as finished"
grep -q 'retrying as' "$T/logs/failovers.log" && ok || bad "F2 the ladder did not escalate: $(cat "$T/logs/failovers.log")"
grep -q 'cli_rc=1' "$T/logs/cost.csv" 2>/dev/null && bad "F2 cli_rc=1 on an is_error row" || ok

RC=$(CALL_MODEL=claude-fable-5-1 run_call FAKE_CLAUDE_RC=1 FAKE_MARKER="$T/out.txt.ctxkill")
[ "$RC" != 0 ] && ok || bad "F7 agent-call rc $RC: a context-killed session read as finished"
eq "F7 claude invocations" "$(claude_calls)" 1
grep -q 'cli_rc=1' "$T/logs/cost.csv" 2>/dev/null && bad "F7 cli_rc=1 on a context-killed row" || ok

RC=$(CALL_MODEL=claude-fable-5-1 run_call FAKE_CLAUDE_RC=1 CLI_RC1_AS_FINISHED=0)
[ "$RC" != 0 ] && ok || bad "F8 agent-call rc $RC with the knob off"
grep -q 'retrying as' "$T/logs/failovers.log" && ok || bad "F8 the knob off did not keep the old ladder: $(cat "$T/logs/failovers.log")"
grep -q 'cli_rc=1' "$T/logs/cost.csv" 2>/dev/null && bad "F8 cli_rc=1 with the knob off" || ok

RC=$(CALL_MODEL=claude-fable-5-1 run_call FAKE_CLAUDE_RC=1 CLI_RC1_AS_FINISHED=yes)
eq "F9 a bad knob value reads as the default (rc)" "$RC" 0
eq "F9 claude invocations" "$(claude_calls)" 1
eq "F9 knob row default" "$(jq -r '.libs[0].knobs[] | select(.env=="CLI_RC1_AS_FINISHED") | .default' "$DIR/catalog/lanes.d/_lib.cli-end-reason.json")" 1

echo "cli-end-reason.bh-10764: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
