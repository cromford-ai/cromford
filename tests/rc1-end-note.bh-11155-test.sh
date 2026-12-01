#!/bin/bash
# tests/rc1-end-note.bh-11155-test.sh — a non-claude call that ends rc != 0
# writes its reason on the cost row note (`end=`, last), as a claude call does
# since BH-10764.
#
# THE DEFECT (BH-11155). 0 of the rc 1 execute rows of 11-23..11-30 said why
# they ended. BH-10764 added `end=<subtype>/<is_error>/<first error line>` for
# claude; a codex, grok, openrouter or fireworks row with rc 1 still had none.
#
# Cases (DRIVEN through bin/agent-call.sh, codex primary):
#   E1   codex prints "ERROR: stream disconnected" and exits 1 -> the codex
#        row's note ends with end=none/-/ERROR: stream disconnected
#   E1b  codex's banner lines come first on stderr -> the reason is still the
#        error line, not the banner
#   E2   codex exits 1 with an empty stderr -> end=none/-/-
#   E3   codex exits 0 -> no end= on its row
#   E4   the claude fallback that fails keeps its BH-10764 envelope reason
#        (end=<subtype>/<is_error>/..., not end=none)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/model-route-stub.sh" || exit 1
mrs_fixture "$T" testproj
mkdir -p "$T/bin" "$T/bin/lib" "$T/fakebin" "$T/flags" "$T/locks" "$T/logs" "$T/state" "$T/env/accounts.d"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

cat > "$T/fakebin/codex" <<'EOF'
#!/bin/bash
echo "codex" >> "$ORDER_SINK"
case "${CODEX_MODE:-err}" in
  err)    echo "ERROR: stream disconnected" >&2; exit 1 ;;
  banner) printf 'OpenAI Codex v9.9 (fixture)\n--------\nworkdir: /tmp\nmodel: gpt-fixture\n' >&2
          echo "ERROR: unexpected status 429 Too Many Requests" >&2; echo "tokens used: 12" >&2; exit 1 ;;
  quiet)  exit 1 ;;
  ok)     echo "codex answered"; exit 0 ;;
esac
EOF
cat > "$T/fakebin/claude" <<'EOF'
#!/bin/bash
case " $* " in *" --help "*) printf -- '  --resume <sessionId>\n'; exit 0 ;; esac
echo "claude" >> "$ORDER_SINK"
case "${CLAUDE_MODE:-ok}" in
  fail) printf '{"type":"result","subtype":"error_during_execution","is_error":true,"result":"fixture failure","usage":{"input_tokens":5,"output_tokens":1}}\n'; exit 1 ;;
esac
printf '{"result":"claude answered","usage":{"input_tokens":5,"output_tokens":1},"total_cost_usd":0.01}\n'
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
: > "$T/net.log"

run_call() { # run_call <env...>
  : > "$T/order"; : > "$T/logs/failovers.log"; rm -f "$T/logs/cost.csv" "$T/out.txt" "$T/out.txt".*
  ( export ORDER_SINK="$T/order" PATH="$T/fakebin:$PATH" HARNESS="$T" HOME="$T" \
           ACCOUNTS_DIR="$T/env/accounts.d" LADDER_BACKOFF_SECS=0 LADDER_TIER2_GROK=0 LADDER_SAME_RETRIES=0 \
           RUNNER_EVAL=codex CODEX_API_KEY=x CALL_GUARD=0 FAILOVER_COST_ALERT_X=0 JOBS_URL=https://jobs.test \
           CONTEXT_BUDGETS="$DIR/catalog/context-budgets.json"
    env -u JOB_ID -u HARNESS_TICKET -u AGENT_CALL_TICKET -u AGENT_CALL_FP -u COST_KEY -u ACCOUNT_ROUTING \
      -u RUNNER_EVAL_FALLBACK -u OPENROUTER_API_KEY -u FIREWORKS_API_KEY -u CLAUDE_CODE_OAUTH_TOKEN \
      -u ANTHROPIC_API_KEY -u OPENROUTER_FALLBACK -u AGENT_CALL_RUNNERS \
      "$@" bash "$DIR/bin/agent-call.sh" eval testproj claude-opus-5 600 "$T/out.txt" "hello" \
      >/dev/null 2>&1 )
}
note_of() { awk -F, -v r="$1" '$5 == r { n = $24 } END { print n }' "$T/logs/cost.csv" 2>/dev/null; }
order() { tr '\n' ',' < "$T/order"; }

# E1
run_call env CODEX_MODE=err
grep -q '^codex$' "$T/order" && ok || bad "E1 fixture: codex never ran ($(order))"
case "$(note_of codex)" in *";end=none/-/ERROR: stream disconnected"|"end=none/-/ERROR: stream disconnected") ok ;;
  *) bad "E1 the codex rc 1 row note must end with end=none/-/ERROR: stream disconnected, got '$(note_of codex)'" ;; esac

# E1b
run_call env CODEX_MODE=banner
case "$(note_of codex)" in *"end=none/-/ERROR: unexpected status 429 Too Many Requests") ok ;;
  *) bad "E1b the reason must be the error line, not the banner: '$(note_of codex)'" ;; esac

# E2
run_call env CODEX_MODE=quiet
case "$(note_of codex)" in *"end=none/-/-") ok ;; *) bad "E2 an empty stderr must write end=none/-/-, got '$(note_of codex)'" ;; esac

# E3
run_call env CODEX_MODE=ok
N=$(note_of codex)
grep -q '^codex$' "$T/order" && [ -n "$(awk -F, '$5=="codex"' "$T/logs/cost.csv" 2>/dev/null)" ] && ok || bad "E3 fixture: no codex row"
case "$N" in *end=*) bad "E3 an rc 0 codex row must carry no end=: '$N'" ;; *) ok ;; esac

# E4
run_call env CODEX_MODE=err CLAUDE_MODE=fail
grep -q '^claude$' "$T/order" && ok || bad "E4 fixture: the claude fallback never ran ($(order))"
case "$(note_of claude)" in *"end=error_during_execution/1/"*) ok ;; *) bad "E4 the claude row must keep its envelope reason, got '$(note_of claude)'" ;; esac

[ ! -s "$T/net.log" ] && ok || bad "a network call was made: $(cat "$T/net.log")"
echo "rc1-end-note: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
