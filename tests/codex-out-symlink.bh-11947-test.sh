#!/bin/bash
# tests/codex-out-symlink.bh-11947-test.sh — the codex lanes of bin/agent-call.sh
# give codex the physical path of the answer file (BH-11947).
#
# codex 0.180.0 refuses --output-last-message when a folder in the path is a
# symlink ("Not a directory (os error 20)"), so no codex, openrouter or
# fireworks rung started on a box with such a build folder. The real
# bin/agent-call.sh runs here with a fake codex that refuses the same way.
#   L1  symlinked folder, one case per lane: rc 0, answer in the caller's $OUT
#   L2  no symlink: codex gets the caller's path unchanged
# hub-load: the codex argv is built inside the lane ladder of bin/agent-call.sh; no lib carries it
# Run from anywhere: tests/codex-out-symlink.bh-11947-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=tests/lib/model-route-stub.sh
. "$DIR/tests/lib/model-route-stub.sh" || exit 1
R=$(cd "$T" && pwd -P)
PASS=0; FAIL=0
eq() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1: got '$2' want '$3'"; fi; }

mrs_fixture "$T/h" testproj
mkdir -p "$T/h/bin/lib" "$T/h/logs" "$T/h/flags" "$T/h/locks" "$T/fakebin" "$R/real" "$T/home"
ln -s "$R/real" "$R/link"
printf '#!/bin/bash\necho subscription\n' > "$T/h/bin/billing-mode.sh"
printf '#!/bin/bash\necho "1 2 3 4"\n' > "$T/h/bin/codex-usage.sh"
cat > "$T/fakebin/codex" <<'EOF2'
#!/bin/bash
out=""
while [ $# -gt 0 ]; do
  case "$1" in --output-last-message) out="$2"; shift 2 ;; *) shift ;; esac
done
printf '%s\n' "$out" >> "$SEEN"
d=${out%/*}
if [ "$(cd "$d" && pwd -P)" != "$d" ]; then
  echo "Error: Failed to open last message file \"$out\": Not a directory (os error 20)" >&2; exit 1
fi
echo "the answer" > "$out"
EOF2
cat > "$T/fakebin/timeout" <<'EOF2'
#!/bin/bash
case "${1:-}" in --kill-after=*) shift ;; esac
shift
exec "$@"
EOF2
chmod +x "$T/fakebin/"* "$T/h/bin/"*.sh

drive() { # drive <lane> <out> — one call, this lane only; prints the exit code
  : > "$T/seen"
  ( unset XAI_API_KEY GROK_CODE_XAI_API_KEY OPENAI_API_KEY GEMINI_API_KEY ANTHROPIC_API_KEY \
          CLAUDE_CODE_OAUTH_TOKEN HARNESS_SECRET CODEX_HOME CODEX_MODEL
    export HOME="$T/home" HARNESS="$T/h" PATH="$T/fakebin:$PATH" SEEN="$T/seen" \
           OPENROUTER_API_KEY=fake FIREWORKS_API_KEY=fake CODEX_API_KEY=fake \
           ACCOUNT_ROUTING=0 LADDER_BACKOFF_SECS=0 AGENT_CALL_LEDGER=0 AGENT_CALL_RUNNERS="$1" \
           CONTEXT_BUDGETS="$DIR/catalog/context-budgets.json" \
           RUNNER_TRIAGE="$1" RUNNER_TRIAGE_FALLBACK="$1"
    bash "$DIR/bin/agent-call.sh" triage testproj claude-fable-5-1 60 "$2" "hello $1" >/dev/null 2>&1 )
  echo $?
}

for lane in codex openrouter fireworks; do
  eq "L1 $lane: a symlinked folder ends rc 0" "$(drive "$lane" "$R/link/$lane.txt")" 0
  eq "L1 $lane: codex got the physical path" "$(sort -u "$T/seen")" "$R/real/$lane.txt"
  eq "L1 $lane: the answer is in the caller's file" "$(cat "$R/link/$lane.txt" 2>/dev/null)" "the answer"
  eq "L2 $lane: no symlink ends rc 0" "$(drive "$lane" "$R/real/$lane-2.txt")" 0
  eq "L2 $lane: codex got the caller's path" "$(sort -u "$T/seen")" "$R/real/$lane-2.txt"
done
echo "codex-out-symlink.bh-11947: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
