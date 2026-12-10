#!/bin/bash
# tests/pool-wake-poll-slots.bh-11623-test.sh — BH-11623: the REAL
# bin/pool-wake-poll.sh polls on fixed slots t = 0, S, 2S ... after its start
# while k*S <= POOL_WAKE_POLL_WINDOW_S, whatever the read time inside a slot.
# Main was red (shard 15, bh-9074 P2 "two polls" got 1): the lane measured the
# remaining window from a start truncated to a whole second plus the real read
# time, so a read that crossed a second boundary dropped the second poll.
#
# Setup as tests/pool-wake-poll.bh-9074-test.sh: the real jobs worker
# (tests/lib/wakes-worker.bh-9074.mjs), stub fly lanes, a curl net guard. A
# fake `date` on PATH makes the clock deterministic: `date +%s` prints
# FAKE_DATE_BASE + FAKE_DATE_STEP * <GET lines in the worker log>, so the clock
# moves only when a read happens. Every other date call runs the real date.
#
#   S1  S=1 WINDOW=1, each read takes 1 s: 2 GETs (the CI flake; old code 1)
#   S2  S=1 WINDOW=1, each read takes 2 s (past slot 1): 1 GET, < 3 s, no burst
#   S3  S=10 WINDOW=55, each read takes 10 s: 6 GETs (slots 0..50), < 5 s wall
#   S4  S=5 WINDOW=6 on the REAL clock: 2 GETs (slot 10 > 6), one real 5 s sleep
#   S5  0 calls to any host but the fake worker
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/pool-wake-poll-slots.bh-11623-test.sh
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/worker-catalogs.sh" || exit 1
worker_catalogs "$DIR" || exit 1
SRV="$DIR/tests/lib/wakes-worker.bh-9074.mjs"
SCRIPT_REL=bin/pool-wake-poll.sh
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: want [$3] got [$2]"; fi; }
command -v node >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 && command -v curl >/dev/null 2>&1 \
  && command -v setsid >/dev/null 2>&1 \
  || { echo "SKIP: node, jq, curl or setsid missing"; exit 0; }

export LANE_REGISTRY
LANE_REGISTRY=$(cd "$DIR" && . bin/lib/lanes-registry.sh && lanes_json_path "$DIR") \
  || { echo "setup: the lane registry did not compose"; exit 1; }

PIDS=()
stop_all() { local p; for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done; }
trap 'stop_all' EXIT

REAL_CURL=$(command -v curl)
REAL_DATE=$(command -v date)
mkdir -p "$T/netbin" "$T/datebin"
cat > "$T/netbin/curl" <<SH
#!/bin/bash
for a in "\$@"; do
  case "\$a" in http://127.0.0.1:*) exec "$REAL_CURL" "\$@" ;; http://*|https://*) printf 'curl %s\n' "\$a" >> "$T/net.log"; exit 7 ;; esac
done
exec "$REAL_CURL" "\$@"
SH
chmod +x "$T/netbin/curl"
: > "$T/net.log"
# The fake clock: only the exact call `date +%s` is faked.
cat > "$T/datebin/date" <<SH
#!/bin/bash
if [ "\$#" -eq 1 ] && [ "\$1" = "+%s" ] && [ -n "\${FAKE_DATE_LOG:-}" ]; then
  n=\$(grep -c '^GET /api/wakes' "\$FAKE_DATE_LOG" 2>/dev/null); n=\${n:-0}
  echo \$(( FAKE_DATE_BASE + FAKE_DATE_STEP * n ))
  exit 0
fi
exec "$REAL_DATE" "\$@"
SH
chmod +x "$T/datebin/date"
now() { "$REAL_DATE" +%s.%N; }

# fresh — a new scratch harness H and a new worker; exports JOBS_URL and the
# fake clock's log.
N=0
fresh() {
  N=$((N+1))
  H="$T/h$N"
  mkdir -p "$H/bin" "$H/logs" "$H/locks" "$H/state" "$H/env" "$H/flags"
  local s
  for s in fly-dispatch fly-pool-tick; do
    cat > "$H/bin/$s.sh" <<STUB
#!/bin/bash
# stub: one epoch line per start
date +%s.%N >> "$T/started.$N.$s"
STUB
    chmod +x "$H/bin/$s.sh"
  done
  ( cd "$DIR" && scratch_install_closure "$SCRIPT_REL" "$H" && scratch_install_closure bin/jobs-client.sh "$H" ) \
    >/dev/null 2>&1 || bad "setup: closure install of $SCRIPT_REL"
  chmod +x "$H/bin/"*.sh 2>/dev/null
  : > "$T/w$N.log"; : > "$T/w$N.port"
  export HARNESS="$H" HARNESS_SECRET=fixture-harness-secret JOBS_SETTINGS_CACHE_S=0 JOBS_RETRIES=0 \
    JOBS_OVERLOAD_RETRIES=0 LANE_GATE_CACHE_S=0 BOX_NAME=hub
  unset POOL_WAKE_POLL_LIMIT LANE_SINGLE_RUN LANE_GATE_RUN FAKE_DATE_LOG
  node "$SRV" "$T/w$N.log" > "$T/w$N.port" 2> "$T/w$N.err" &
  WPID=$!; PIDS+=("$WPID")
  for _ in $(seq 1 200); do [ -s "$T/w$N.port" ] && break; kill -0 "$WPID" 2>/dev/null || break; sleep 0.05; done
  PORT=$(head -1 "$T/w$N.port")
  if [ -z "$PORT" ]; then wait "$WPID"; [ "$?" = 3 ] && { echo "SKIP: node:sqlite unavailable"; exit 0; }
    echo "setup: worker did not start: $(cat "$T/w$N.err")"; exit 1; fi
  export JOBS_URL="http://127.0.0.1:$PORT"
}
setcursor() { mkdir -p "$H/state/pool-wake-poll"; printf '%s\n' "$1" > "$H/state/pool-wake-poll/cursor"; }
wake() { curl -s -X PUT "$JOBS_URL/__wake" -d "{\"repo\":\"$1\",\"kind\":\"${2:-queue}\",\"key\":\"${3:-k$N}\"}" | jq -r .id; }
gets() { local c; c=$(grep -c '^GET /api/wakes?repo=harness%2Fbuild-queue&since=' "$T/w$N.log" 2>/dev/null); printf '%s' "${c:-0}"; }
started() { local c; c=$(grep -c . "$T/started.$N.$1" 2>/dev/null); printf '%s' "${c:-0}"; }
cnt() { local c; c=$(grep -cF -- "$1" "$H/logs/pool-wake-poll.log" 2>/dev/null); printf '%s' "${c:-0}"; }
# run <S> <WINDOW> <STEP> — the lane under the fake clock (STEP "real": the
# real clock); RC and WALL (s).
run() {
  local t0 t1 log="$T/w$N.log"
  [ "$3" = real ] && log=""
  t0=$(now)
  POOL_WAKE_POLL_S=$1 POOL_WAKE_POLL_WINDOW_S=$2 FAKE_DATE_BASE=1000 FAKE_DATE_STEP=$3 \
    FAKE_DATE_LOG="$log" PATH="$T/datebin:$T/netbin:$PATH" "$H/$SCRIPT_REL" > "$T/run.out" 2>&1
  RC=$?
  t1=$(now)
  WALL=$(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.1f", b - a}')
}
under() { awk -v w="$1" -v m="$2" 'BEGIN{print (w < m) ? "yes" : "no:" w}'; }

echo "S1 S=1 WINDOW=1, a read that crosses a second: two polls"
fresh
ID=$(wake harness/build-queue queue S1); setcursor "$ID"
run 1 1 1
eq "S1 exit 0" "$RC" 0
eq "S1 two GETs (slots 0 and 1)" "$(gets)" 2
eq "S1 no launch" "$(cnt launched)$(started fly-pool-tick)" 00

echo "S2 a read that runs past slot 1 skips it, no burst"
fresh
ID=$(wake harness/build-queue queue S2); setcursor "$ID"
run 1 1 2
eq "S2 exit 0" "$RC" 0
eq "S2 one GET" "$(gets)" 1
eq "S2 ends in < 3 s" "$(under "$WALL" 3)" yes

echo "S3 the prod shape S=10 WINDOW=55: six polls"
fresh
ID=$(wake harness/build-queue queue S3); setcursor "$ID"
run 10 55 10
eq "S3 exit 0" "$RC" 0
eq "S3 six GETs (slots 0..50)" "$(gets)" 6
eq "S3 no real sleep (< 5 s)" "$(under "$WALL" 5)" yes

echo "S4 S=5 WINDOW=6: slot 10 does not fit"
fresh
ID=$(wake harness/build-queue queue S4); setcursor "$ID"
run 5 6 real
eq "S4 exit 0" "$RC" 0
eq "S4 two GETs (slots 0 and 5)" "$(gets)" 2
eq "S4 one real 5 s sleep" "$(awk -v w="$WALL" 'BEGIN{print (w >= 4.5 && w < 8) ? "yes" : "no:" w}')" yes

echo "S5 budget: 0 vendor calls"
eq "S5 net.log is empty ($(head -3 "$T/net.log"))" "$(grep -c . "$T/net.log")" 0

echo "pool-wake-poll-slots: $PASS passed, $FAIL FAIL"
[ "$FAIL" -eq 0 ]
