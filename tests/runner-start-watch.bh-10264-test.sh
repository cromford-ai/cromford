#!/bin/bash
# tests/runner-start-watch.bh-10264-test.sh — BH-10264: a triage shard that fails
# at the RUNNER START (rc 126/127, or a missing module) on N shards in a row
# raises ONE critical alert that names the box and the CLI.
#
# The incident: on project-3-2 a full disk left /usr/bin/claude a 500-byte stub
# (rc=126) and codex without @openai/codex-linux-x64. Every triage shard failed
# for 44 minutes and nothing said why.
#
#   R1-R3  rc 126, rc 127, rc 1 + "Cannot find module" are start failures;
#   R4     an API overload, rc 74, rc 75, rc 0 with the text in the reply, and
#          "Permission denied" in a quoted log are NOT;
#   R5     5 start failures in a row: exactly 1 lane-alert call, critical,
#          id runner-start-<host>-claude, text names the host and claude;
#   R6     2 failures, a success, 2 failures: 0 calls;
#   R7     3 failures then a success: one --resolve call for the id;
#   R8     knob unset -> 3; TRIAGE_START_FAIL_N=2 fires at 2; "x" -> 3;
#   R9     the production entry point: bin/triage-shard.sh with a stub
#          agent-call that exits 126, run 3 times: one alert; the shard's own
#          exit code and its ALERTS line are unchanged.
# Run from anywhere: tests/runner-start-watch.bh-10264-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

LIB="$DIR/bin/lib/runner-start-watch.sh"
[ -f "$LIB" ] || { echo "FAIL: bin/lib/runner-start-watch.sh does not exist"; exit 1; }
# shellcheck source=bin/lib/runner-start-watch.sh
. "$LIB" || { echo "FAIL: cannot source the lib"; exit 1; }
HOST=$(hostname -s 2>/dev/null || echo unknown)

# A scratch harness with a stub lane-alert that records its argv, one line a call.
new_h() {
  local h; h=$(mktemp -d "$T/h-XXXXXX")
  mkdir -p "$h/bin" "$h/logs" "$h/rsw"
  cat > "$h/bin/lane-alert.sh" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$(dirname "$0")/../alert.calls"
SH
  chmod +x "$h/bin/lane-alert.sh"; : > "$h/alert.calls"
  echo "$h"
}
calls() { grep -c . "$1/alert.calls" 2>/dev/null || true; }
out_with() { local f; f=$(mktemp "$T/out-XXXXXX"); printf '%s\n' "$@" > "$f"; echo "$f"; }

EMPTY=$(out_with "")
NOMOD=$(out_with "node:internal/modules/cjs/loader:1228" "Error: Cannot find module '@openai/codex-linux-x64'" "Require stack:")
MNF=$(out_with "code: 'MODULE_NOT_FOUND'")
OVER=$(out_with '{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}')
REPLY=$(out_with "The build failed: Error: Cannot find module 'left-pad' in the test log.")
QUOTE=$(out_with "I read the log. It says: cp: cannot create /etc/x: Permission denied")
PERM=$(out_with "bash: /usr/bin/claude: Permission denied")

# ── R1-R4: the classifier ────────────────────────────────────────────────────
rsw_is_start_failure claude 126 "$EMPTY" && ok || bad "R1 rc 126 is a start failure"
rsw_is_start_failure claude 127 "$EMPTY" && ok || bad "R2 rc 127 is a start failure"
rsw_is_start_failure codex 1 "$NOMOD"    && ok || bad "R3 rc 1 + Cannot find module is a start failure"
rsw_is_start_failure codex 1 "$MNF"      && ok || bad "R3 rc 1 + MODULE_NOT_FOUND is a start failure"
rsw_is_start_failure claude 1 "$PERM"    && ok || bad "R3 rc 1 + Permission denied on the runner path is a start failure"
rsw_is_start_failure claude 1 "$OVER"    && bad "R4 an API overload is NOT a start failure" || ok
rsw_is_start_failure claude 74 "$EMPTY"  && bad "R4 rc 74 is NOT a start failure" || ok
rsw_is_start_failure claude 75 "$EMPTY"  && bad "R4 rc 75 is NOT a start failure" || ok
rsw_is_start_failure claude 0 "$REPLY"   && bad "R4 rc 0 with the text in a reply is NOT a start failure" || ok
rsw_is_start_failure claude 1 "$QUOTE"   && bad "R4 Permission denied in a quoted log is NOT a start failure" || ok
rsw_is_start_failure claude 1 "$T/no-such-out" && bad "R4 rc 1 with no out file is NOT a start failure" || ok

# ── R5: N in a row fires once ────────────────────────────────────────────────
H=$(new_h)
for i in 1 2 3 4 5; do RSW_DIR="$H/rsw" rsw_note "$H" claude 126 "$EMPTY" "project-3/TK-$i"; done
[ "$(calls "$H")" = 1 ] && ok || bad "R5 5 start failures must send exactly 1 alert (got $(calls "$H"): $(cat "$H/alert.calls"))"
L=$(head -1 "$H/alert.calls")
case "$L" in *"--severity critical"*) ok ;; *) bad "R5 the alert is critical: $L" ;; esac
case "$L" in *"--id runner-start-$HOST-claude "*) ok ;; *) bad "R5 the id is runner-start-$HOST-claude: $L" ;; esac
case "$L" in *"$HOST: claude fails at start on 3 triage shards in a row"*) ok ;; *) bad "R5 the text names the host and claude: $L" ;; esac
case "$L" in *"project-3/TK-3"*) ok ;; *) bad "R5 the text names the shard that crossed the line: $L" ;; esac
grep -q '^count=5 ' "$H/rsw/claude" && ok || bad "R5 the counter reads count=5 ($(cat "$H/rsw/claude" 2>/dev/null))"

# ── R6: a success between resets the count ───────────────────────────────────
H=$(new_h)
for rc in 126 126 0 126 126; do RSW_DIR="$H/rsw" rsw_note "$H" claude "$rc" "$EMPTY" p/K; done
[ "$(calls "$H")" = 0 ] && ok || bad "R6 2+2 failures split by a success must send 0 alerts (got $(calls "$H"))"
grep -q '^count=2 ' "$H/rsw/claude" && ok || bad "R6 the round trip: written 2, read 2 ($(cat "$H/rsw/claude" 2>/dev/null))"
RSW_DIR="$H/rsw" rsw_note "$H" claude 126 "$EMPTY" p/K
[ "$(calls "$H")" = 1 ] && ok || bad "R6 a third write fires ($(calls "$H"))"
# rc 74 / 75 neither count nor reset
H=$(new_h)
for rc in 126 126 74 75 126; do RSW_DIR="$H/rsw" rsw_note "$H" claude "$rc" "$EMPTY" p/K; done
[ "$(calls "$H")" = 1 ] && ok || bad "R6 rc 74 and 75 neither count nor reset (got $(calls "$H"))"
# one runner's count is not another's
H=$(new_h)
for r in claude codex claude codex; do RSW_DIR="$H/rsw" rsw_note "$H" "$r" 126 "$EMPTY" p/K; done
[ "$(calls "$H")" = 0 ] && ok || bad "R6 counts are per runner (got $(calls "$H"))"

# ── R7: recovery resolves ────────────────────────────────────────────────────
H=$(new_h)
for rc in 126 126 126 0 0; do RSW_DIR="$H/rsw" rsw_note "$H" codex "$rc" "$NOMOD" p/K; done
[ "$(calls "$H")" = 2 ] && ok || bad "R7 3 failures then 2 successes = 1 alert + 1 resolve (got $(calls "$H"))"
grep -q -- "--resolve --id runner-start-$HOST-codex run-triage" "$H/alert.calls" && ok || bad "R7 one --resolve for the id: $(cat "$H/alert.calls")"
[ "$(grep -c -- '--resolve' "$H/alert.calls")" = 1 ] && ok || bad "R7 exactly one --resolve"

# ── R8: the knob ─────────────────────────────────────────────────────────────
H=$(new_h)
for i in 1 2; do RSW_DIR="$H/rsw" TRIAGE_START_FAIL_N=2 rsw_note "$H" claude 126 "$EMPTY" p/K; done
[ "$(calls "$H")" = 1 ] && ok || bad "R8 TRIAGE_START_FAIL_N=2 fires at 2 (got $(calls "$H"))"
H=$(new_h)
for i in 1 2; do RSW_DIR="$H/rsw" rsw_note "$H" claude 126 "$EMPTY" p/K; done
[ "$(calls "$H")" = 0 ] && ok || bad "R8 unset knob = 3: 2 failures send nothing"
H=$(new_h)
for i in 1 2 3; do RSW_DIR="$H/rsw" TRIAGE_START_FAIL_N=x rsw_note "$H" claude 126 "$EMPTY" p/K; done
[ "$(calls "$H")" = 1 ] && ok || bad "R8 TRIAGE_START_FAIL_N=x reads as 3 (got $(calls "$H"))"
grep -q '"default": 3' "$DIR/catalog/lanes.d/run-triage.knobs.d/TRIAGE_START_FAIL_N.json" 2>/dev/null && ok \
  || bad "R8 the knob fragment's default is the code fallback 3"
# fallback dir: no RSW_DIR and /dev/shm not usable -> $HARNESS/state/runner-start-watch
H=$(new_h)
: > "$T/not-a-dir"
HARNESS_TEST_SANDBOX= RSW_SHM="$T/not-a-dir/shm" rsw_note "$H" claude 126 "$EMPTY" p/K
[ -f "$H/state/runner-start-watch/claude" ] && ok || bad "R8 fallback counter under state/runner-start-watch"
H=$(new_h)
HARNESS_TEST_SANDBOX= RSW_SHM="$T/shm-tmpfs" rsw_note "$H" claude 126 "$EMPTY" p/K
ls "$T"/shm-*/claude >/dev/null 2>&1 && [ ! -e "$H/state/runner-start-watch/claude" ] && ok || bad "R8 a writable tmpfs dir holds the counter"
H=$(new_h)
# Set here, not inherited: CI shards run the suites without HARNESS_TEST_SANDBOX.
HARNESS_TEST_SANDBOX=1 rsw_note "$H" claude 126 "$EMPTY" p/K
[ -f "$H/state/runner-start-watch/claude" ] && ok || bad "R8 under HARNESS_TEST_SANDBOX=1 the counter stays in the scratch harness"

# ── R9: the production entry point, bin/triage-shard.sh ──────────────────────
S="$T/shard"
mkdir -p "$S/bin/lib" "$S/logs" "$S/locks" "$S/env" "$S/state"
cp "$DIR/bin/triage-shard.sh" "$S/bin/"
# scratch-closure-allow: only the shard, the watch lib and env-path are installed on purpose; every other collaborator (jobs-client, triage libs, agent-call) is absent or stubbed so no worker or vendor is reached
cp "$DIR/bin/lib/runner-start-watch.sh" "$DIR/bin/lib/env-path.sh" "$S/bin/lib/"
cat > "$S/bin/agent-call.sh" <<'SH'
#!/bin/bash
# stub: argv = stage project model timeout out prompt
OUT="$5"
printf 'bash: /usr/bin/claude: cannot execute binary file\n' > "$OUT"
echo claude > "$OUT.runner"
exit 126
SH
printf '#!/bin/bash\necho "CONTRACT"\n' > "$S/bin/triage-contract.sh"
printf '#!/bin/bash\nexit 0\n' > "$S/bin/decision-log.sh"
printf '#!/bin/bash\nexit 0\n' > "$S/bin/beat.sh"
cat > "$S/bin/lane-alert.sh" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$(dirname "$0")/../alert.calls"
SH
chmod +x "$S/bin/"*.sh; : > "$S/alert.calls"; : > "$S/env/global.env"
echo "triage this ticket" > "$T/prompt.txt"
for i in 1 2 3; do
  env -u TRIAGE_START_FAIL_N PATH="$PATH" HARNESS="$S" RSW_DIR="$S/rsw" TSH_MODEL=test-model TSH_RUNNER=claude \
    bash "$S/bin/triage-shard.sh" project-3 TK-9 "$T/prompt.txt" > "$T/shard.out" 2>&1; RC=$?
  [ "$RC" = 0 ] && ok || bad "R9 run $i: the shard's own exit code is unchanged (0), got $RC: $(tail -3 "$T/shard.out")"
done
[ "$(calls "$S")" = 1 ] && ok || bad "R9 3 shards that fail at start send one alert (got $(calls "$S"): $(cat "$S/alert.calls"))"
grep -q -- "--severity critical --id runner-start-$HOST-claude run-triage" "$S/alert.calls" && ok || bad "R9 alert id and lane: $(cat "$S/alert.calls")"
grep -q 'project-3/TK-9' "$S/alert.calls" && ok || bad "R9 alert names project/key"
[ "$(grep -c 'triage shard exited rc=126' "$S/logs/ALERTS.log" 2>/dev/null)" = 3 ] && ok \
  || bad "R9 each failed shard still writes its own ALERTS line ($(grep -c . "$S/logs/ALERTS.log" 2>/dev/null))"

# ── R10: the lock-wait knob reaches flock -w ────────────────────────────────
FB="$T/flockbin"; mkdir -p "$FB"
printf '#!/bin/bash\necho "$*" >> "$FLOCK_LOG"\nexit 0\n' > "$FB/flock"; chmod +x "$FB/flock"
H=$(new_h); export FLOCK_LOG="$T/flock.log"
: > "$FLOCK_LOG"; PATH="$FB:$PATH" RSW_DIR="$H/rsw" rsw_note "$H" claude 126 "$EMPTY" p/K
grep -q -- '-w 10 ' "$FLOCK_LOG" && ok || bad "R10 unset knob waits 10 s: $(cat "$FLOCK_LOG")"
: > "$FLOCK_LOG"; PATH="$FB:$PATH" TRIAGE_START_LOCK_WAIT_S=3 RSW_DIR="$H/rsw" rsw_note "$H" claude 126 "$EMPTY" p/K
grep -q -- '-w 3 ' "$FLOCK_LOG" && ok || bad "R10 TRIAGE_START_LOCK_WAIT_S=3 reaches flock -w: $(cat "$FLOCK_LOG")"
: > "$FLOCK_LOG"; PATH="$FB:$PATH" TRIAGE_START_LOCK_WAIT_S=0 RSW_DIR="$H/rsw" rsw_note "$H" claude 126 "$EMPTY" p/K
grep -q -- '-w 10 ' "$FLOCK_LOG" && ok || bad "R10 knob 0 reads as 10: $(cat "$FLOCK_LOG")"
: > "$FLOCK_LOG"; PATH="$FB:$PATH" TRIAGE_START_LOCK_WAIT_S=x RSW_DIR="$H/rsw" rsw_note "$H" claude 126 "$EMPTY" p/K
grep -q -- '-w 10 ' "$FLOCK_LOG" && ok || bad "R10 knob x reads as 10: $(cat "$FLOCK_LOG")"
grep -q '"default": 10' "$DIR/catalog/lanes.d/run-triage.knobs.d/TRIAGE_START_LOCK_WAIT_S.json" 2>/dev/null && ok \
  || bad "R10 the knob fragment's default is the code fallback 10"

echo "runner-start-watch.bh-10264: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
