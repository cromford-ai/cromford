#!/bin/bash
# tests/agent-call-notools-isolation.bh-10531-test.sh — BH-10531 item 3
# (BH-10555 T3): a no-tools call loads no MCP server and no settings source.
#
# bin/agent-call.sh is driven for real from a scratch tree
# (scratch_install_closure), with a fake claude on PATH that writes its argv
# NUL-separated, so an empty argument is one counted element.
#
#   I1  NO_TOOLS=1, unprofiled: --tools "", --strict-mcp-config once,
#       --mcp-config once with {"mcpServers":{}}, --setting-sources once and
#       followed by an empty arg, no --dangerously-skip-permissions; the argv
#       is the plain argv plus 6 words (length asserted)
#   I2  NO_TOOLS=1 with a session profile that adds an MCP pair and a
#       --setting-sources pair: the profile's pairs are dropped, the same
#       counts as I1, and the box's MCP server file is not passed
#   I3  allowlist (AGENT_CALL_TOOLS) with the same profile: as today, the
#       empty MCP set once, the profile's --setting-sources user,project kept,
#       no empty --setting-sources
#   I4  plain call, unprofiled: no --strict-mcp-config, no --mcp-config, no
#       --setting-sources (as today)
#   I5  plain call, profiled: the profile's MCP file and its setting sources
#       ride as today
#   I6  bin/archie-replay-model.sh reaches agent-call with
#       AGENT_CALL_NO_TOOLS=1 (env dump of a stub agent-call)
# The staff model call's env dump is in tests/staff-held-policy.bh-10531-test.sh
# (P9), which already drives bin/staff.sh.
#
# WHAT THIS DOES NOT PROVE: that the real CLI loads no MCP server or settings
# source with these flags. That is a claim about the CLI, not this script.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/agent-call-notools-isolation.bh-10531-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null 2>&1 || { echo "agent-call-notools-isolation: jq is required"; exit 1; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3] got [$2]"; }

H="$T/h"
mkdir -p "$H/logs" "$H/locks" "$H/flags" "$H/state" "$T/fakebin" "$T/home/.claude" "$T/wt"
scratch_install_closure bin/agent-call.sh "$H" >/dev/null || bad "scratch_install_closure bin/agent-call.sh failed"

# The fake CLI: argv NUL-separated, then a json envelope like the real one.
cat > "$T/fakebin/claude" <<'EOF'
#!/bin/bash
printf '%s\0' "$@" > "$ARGV_SINK"
printf '{"result":"ok","usage":{"input_tokens":10,"output_tokens":2},"total_cost_usd":0.01}\n'
EOF
printf '#!/bin/bash\necho subscription\n' > "$T/fakebin/billing-mode.sh"
# GNU timeout is absent on macOS; the same shim tests/agent-call-notools-test.sh uses.
cat > "$T/fakebin/timeout" <<'EOF'
#!/bin/bash
[ "${1:-}" = "--kill-after" ] && shift 2
case "${1:-}" in --kill-after=*) shift ;; esac
shift
exec "$@"
EOF
chmod +x "$T/fakebin/claude" "$T/fakebin/billing-mode.sh" "$T/fakebin/timeout"
# The box's user config: one MCP server a profiled stage would keep.
cat > "$T/home/.claude.json" <<'EOF'
{"mcpServers":{"codegraph":{"type":"stdio","command":"codegraph","args":["serve","--mcp"]}}}
EOF

PROFILE=(SESSION_PROFILE_STAGES=all SESSION_PROFILE_MCP_MAP=default=codegraph SESSION_PROFILE_SETTING_SOURCES=user,project)
run_call() { # run_call <extra env...>: $T/argv holds the claude argv
  rm -f "$T/argv"
  ( cd "$T/wt" || exit 1
    export ARGV_SINK="$T/argv" PATH="$T/fakebin:$PATH" HARNESS="$H" HOME="$T/home" \
           CONTEXT_BUDGETS="$DIR/catalog/context-budgets.json" LANE_GATE_DISABLE=1 JOBS_URL=
    unset CLAUDE_CONFIG_DIR AGENT_CALL_NO_TOOLS AGENT_CALL_TOOLS SESSION_PROFILE_STAGES \
          SESSION_PROFILE_TTL_MAP SESSION_PROFILE_MCP_MAP SESSION_PROFILE_EFFORT_MAP \
          SESSION_PROFILE_PLUGINS_OFF SESSION_PROFILE_EXCLUDE_DYNAMIC SESSION_PROFILE_SETTING_SOURCES
    env "$@" bash "$H/bin/agent-call.sh" eval testproj claude-fable-5 60 "$T/out.txt" "hello" >/dev/null 2>&1 )
  [ -s "$T/argv" ] || bad "the claude lane was never invoked ($*)"
}
# argv helpers over the NUL file
words()  { tr '\0' '\n' < "$T/argv" | tr '\n' ' '; }
alen()   { tr -cd '\0' < "$T/argv" | wc -c | tr -d ' '; }
count()  { local n=0 a; while IFS= read -r -d '' a; do [ "$a" = "$1" ] && n=$((n+1)); done < "$T/argv"; echo "$n"; }
# after <flag>: every value that follows <flag>, one per line, `<empty>` for "".
after()  {
  local p=0 a
  while IFS= read -r -d '' a; do
    [ "$p" = 1 ] && { [ -n "$a" ] && printf '%s\n' "$a" || printf '<empty>\n'; }
    p=0; [ "$a" = "$1" ] && p=1
  done < "$T/argv"
}
EMPTY='{"mcpServers":{}}'

isolated() { # isolated <tag>: the no-tools isolation contract on $T/argv
  eq "$1 --tools value" "$(after --tools)" "<empty>"
  eq "$1 --strict-mcp-config count" "$(count --strict-mcp-config)" 1
  eq "$1 --mcp-config values" "$(after --mcp-config)" "$EMPTY"
  eq "$1 --setting-sources values" "$(after --setting-sources)" "<empty>"
  eq "$1 --dangerously-skip-permissions" "$(count --dangerously-skip-permissions)" 0
}

# ═════ I4 first: the plain baseline, unprofiled ════════════════════════════════
run_call
PLAIN_LEN=$(alen)
eq "I4 --strict-mcp-config" "$(count --strict-mcp-config)" 0
eq "I4 --mcp-config" "$(count --mcp-config)" 0
eq "I4 --setting-sources" "$(count --setting-sources)" 0
eq "I4 --tools" "$(count --tools)" 0
eq "I4 --dangerously-skip-permissions" "$(count --dangerously-skip-permissions)" 1

# ═════ I1: NO_TOOLS, unprofiled ═══════════════════════════════════════════════
run_call AGENT_CALL_NO_TOOLS=1
isolated I1
# -1 (--dangerously-skip-permissions) +2 (--tools "") +3 (strict, --mcp-config,
# the set) +2 (--setting-sources "") = +6 words.
eq "I1 argv length" "$(alen)" "$((PLAIN_LEN + 6))"

# ═════ I2: NO_TOOLS with a profile that adds MCP and setting sources ═════════
run_call AGENT_CALL_NO_TOOLS=1 "${PROFILE[@]}"
isolated I2
eq "I2 user,project dropped" "$(count user,project)" 0
eq "I2 dynamic sections kept" "$(count --exclude-dynamic-system-prompt-sections)" 1

# ═════ I3: allowlist with the same profile: as today ═════════════════════════
run_call AGENT_CALL_TOOLS=WebSearch "${PROFILE[@]}"
eq "I3 --tools value" "$(after --tools)" WebSearch
eq "I3 --strict-mcp-config count" "$(count --strict-mcp-config)" 1
eq "I3 --mcp-config values" "$(after --mcp-config)" "$EMPTY"
eq "I3 --setting-sources values" "$(after --setting-sources)" user,project
eq "I3 --dangerously-skip-permissions" "$(count --dangerously-skip-permissions)" 1

# ═════ I5: plain, profiled: as today ═════════════════════════════════════════
run_call "${PROFILE[@]}"
eq "I5 --strict-mcp-config count" "$(count --strict-mcp-config)" 1
mf=$(after --mcp-config)
case "$mf" in
  "$H"/state/session-profile-mcp-*.json) ok ;;
  *) bad "I5: --mcp-config is not the profile's file: [$mf] (argv: $(words))" ;;
esac
[ "$(jq -c '.mcpServers | keys' "$mf" 2>/dev/null)" = '["codegraph"]' ] && ok \
  || bad "I5: the profile's MCP file does not keep codegraph: $(cat "$mf" 2>/dev/null)"
eq "I5 --setting-sources values" "$(after --setting-sources)" user,project
eq "I5 --tools" "$(count --tools)" 0

# ═════ I6: archie-replay-model.sh is a no-tools caller ════════════════════════
AR="$T/ar"
mkdir -p "$AR/logs"
scratch_install_closure bin/archie-replay-model.sh "$AR" >/dev/null || bad "scratch_install_closure bin/archie-replay-model.sh failed"
cat > "$AR/bin/agent-call.sh" <<'SH'
#!/bin/bash
printf '%s|NO_TOOLS=%s\n' "$1" "${AGENT_CALL_NO_TOOLS:-unset}" >> "$AC_LOG"
printf 'fixture replay reply\n' > "$5"
exit 0
SH
chmod +x "$AR/bin/agent-call.sh"
printf 'lane_role_model() { printf "stub-model\\n"; }\n' > "$T/ar-fx.sh"
printf 'Fixture replay prompt bh-10531-i6\n' > "$T/ar-prompt.md"
out=$(env HARNESS="$AR" HARNESS_TEST_SANDBOX=1 ARCHIE_LEARN_FIXTURE="$T/ar-fx.sh" AC_LOG="$T/ar-ac.log" \
  JOBS_URL= PATH="$T/fakebin:$PATH" bash "$AR/bin/archie-replay-model.sh" "$T/ar-prompt.md" "$T/wt" 2>"$T/ar-err.txt")
rc=$?
eq "I6 rc" "$rc" 0
eq "I6 reply" "$out" "fixture replay reply"
eq "I6 agent-call env" "$(cat "$T/ar-ac.log" 2>/dev/null)" "archie-replay|NO_TOOLS=1"

echo "agent-call-notools-isolation.bh-10531: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
