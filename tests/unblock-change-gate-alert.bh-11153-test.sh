#!/bin/bash
# tests/unblock-change-gate-alert.bh-11153-test.sh — BH-11153: a change-gate
# check that fails says why in logs/unblock.log, and a failure on N ticks in a
# row writes ONE alert. On the hub the check answered 503 "LIKE or GLOB pattern
# too complex" for hours: 1,412 failed gate lines, no reason in them, no alert.
#
# Driven through the REAL bin/lib/jobs/req.sh (_jobs_req) and the REAL
# bin/lib/unblock/change-gate.sh (ubg_check + ubg_log, as the queue and review
# collectors call them: queue first, then review, once per tick). The network
# is a curl stub on PATH; bin/lane-alert.sh is a stub that records its argv.
#
#   A1  a 503 with a D1 detail: the gate line holds `check=failed http=503
#       detail=D1_ERROR: LIKE or GLOB pattern too complex: SQLITE_ERROR`
#   A2  3 failing ticks -> exactly 1 lane-alert call: --severity warn, --id
#       unblock-change-gate-example-org__cromford, the repo and the detail
#       in the text; ticks 4-5 -> still 1
#   A3  tick 6 ok on both sites -> 1 --resolve with the same id; tick 7 -> none
#   A2b only queue fails, 5 ticks -> exactly 1 alert
#   A4  fail, fail, ok, fail, fail -> no alert
#   A5  example-org/cromford-x fails 3 ticks while cromford is ok: the
#       alert names only cromford-x
#   A6  UNBLOCK_GATE_FAIL_ALERT_TICKS=0 -> no call in 5 failing ticks; =abc ->
#       the fallback 3; =1 -> an alert on tick 1
#   A7  step shadow fails 3 ticks -> 1 alert; a transport failure (curl rc 7)
#       -> http=curl_rc=7; old-format lines (no check=failed) count as ok
#   B   budget (BH-7563): 0 gh calls; every curl call hit the stub
#
# MUTATIONS (D1), each tried once by hand: _ubg_fail ignores <G>/body -> A1
# red; _ubg_alert fires on s >= N -> A2b red (2 calls); the other-site check
# removed -> A2 red (2 calls); _ubg_streak counts a line with no check=failed
# -> A7c red; the exact-field compare made a prefix match -> A5 red (a
# resolve call for cromford).
# Run: HARNESS_TEST_SANDBOX=1 bash tests/unblock-change-gate-alert.bh-11153-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null 2>&1 && command -v tac >/dev/null 2>&1 || { echo "SKIP: jq or tac missing"; exit 0; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3] got [$2]"; }
has() { case "$2" in *"$3"*) ok ;; *) bad "$1: [$3] not in [$2]" ;; esac; }

SLUG=example-org/cromford
DETAIL='D1_ERROR: LIKE or GLOB pattern too complex: SQLITE_ERROR'
FB="$T/fakebin"
mkdir -p "$FB" || exit 1
# curl stub: the mode file says fail (503 + the D1 body), ok (a valid answer
# for pr 7) or rc7 (a transport failure). It prints body, newline, code, as
# curl -w '\n%{http_code}' does.
cat > "$FB/curl" <<SH
#!/bin/bash
echo "curl \$*" >> "$T/net.log"
case "\$(cat "$T/mode")" in
  fail) printf '%s\n503' '{"error":"unblock_change_marks unavailable","detail":"$DETAIL"}' ;;
  ok)   printf '%s\n200' '{"as_of":"2026-11-30T21:00:00Z","items":[{"pr":7,"due":true,"reason":"first","mark":0,"settled":1,"fields":{}}]}' ;;
  *)    exit 7 ;;
esac
SH
printf '#!/bin/bash\necho "gh $*" >> "%s/net.log"\nexit 7\n' "$T" > "$FB/gh"
chmod +x "$FB/curl" "$FB/gh"
export PATH="$FB:$PATH"

# A fresh scratch harness per case: logs/, the lane-alert stub.
newh() {
  H="$T/h-$1"; export HARNESS="$H" JOBS_HARNESS="$H"
  mkdir -p "$H/bin" "$H/logs" || exit 1
  printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/alerts.log"\nexit 0\n' "$H" > "$H/bin/lane-alert.sh"
  chmod +x "$H/bin/lane-alert.sh"
  : > "$H/alerts.log"
}
export JOBS_URL=https://jobs.invalid HARNESS_SECRET=fixture-secret-11153 JOBS_TIMEOUT=5 \
  JOBS_RETRIES=0 JOBS_OVERLOAD_RETRIES=0 HARNESS_DEPLOYMENT_FILE=/dev/null
unset UNBLOCK_GATE_FAIL_ALERT_TICKS
# shellcheck source=/dev/null
. "$REPO/bin/lib/jobs/req.sh" || { echo "FAIL: source req.sh"; exit 1; }
# shellcheck source=/dev/null
. "$REPO/bin/lib/unblock/change-gate.sh" || { echo "FAIL: source change-gate.sh"; exit 1; }
echo record > "$T/step"
ubp_step() { cat "$T/step"; }

# site <slug> <site> <mode>: one ubg_check + ubg_log, as a collector does.
GN=0
site() {
  local g; GN=$((GN+1)); g="$T/g$GN"; mkdir -p "$g"
  printf '{"pr":7,"head":"%s"}\n' "$(printf 'a%.0s' {1..40})" > "$g/items.jsonl"
  echo "$3" > "$T/mode"
  ubg_check "$1" "$2" "$g/items.jsonl" "$g"
  ubg_log "$g" 1
}
tick() { site "${3:-$SLUG}" queue "$1"; site "${3:-$SLUG}" review "$2"; }
fires()    { grep -v -- '--resolve' "$H/alerts.log" | grep -c -- "--id ${1:-unblock-change-gate-example-org__cromford} "; }
resolves() { grep -c -- '--resolve' "$H/alerts.log"; }

# ── A1 + A2 + A3 ────────────────────────────────────────────────────────────
newh a1
tick fail fail
line=$(grep " gate queue $SLUG " "$H/logs/unblock.log" | tail -n1)
has "A1 the gate line carries the reason" "$line" " check=failed http=503 detail=$DETAIL"
has "A1 the record line keeps its counts" "$line" "step=record checked=0 due=0 skipped=0 would_skip=0 unknown=1 stored=0 check=failed"
eq "A1 tick 1 no alert" "$(fires)" 0
tick fail fail
eq "A2 tick 2 no alert" "$(fires)" 0
tick fail fail
eq "A2 tick 3 one alert" "$(fires)" 1
a=$(grep -v -- '--resolve' "$H/alerts.log" | head -n1)
has "A2 severity warn" "$a" "--severity warn"
has "A2 lane unblock" "$a" " unblock change gate check failed for $SLUG on 3 ticks in a row (site queue, step record)"
has "A2 the detail" "$a" "http=503 detail=$DETAIL"
tick fail fail; tick fail fail
eq "A2 ticks 4-5 still one alert" "$(fires)" 1
eq "A2 no resolve while failing" "$(resolves)" 0
tick ok ok
eq "A3 tick 6 one resolve" "$(resolves)" 1
has "A3 the resolve id" "$(grep -- '--resolve' "$H/alerts.log")" "--resolve --id unblock-change-gate-example-org__cromford unblock"
tick ok ok
eq "A3 tick 7 nothing new" "$(wc -l < "$H/alerts.log")" 2
okline=$(grep " gate review $SLUG " "$H/logs/unblock.log" | tail -n1)
case "$okline" in *check=failed*) bad "A3 an ok line holds check=failed: $okline" ;; *) ok ;; esac
has "A3 the ok line is unchanged" "$okline" "step=record checked=1 due=1 skipped=0 would_skip=0 unknown=1 stored=0"

# A2b one site fails alone: still exactly one alert past N
newh a2b
for _ in 1 2 3 4 5; do tick fail ok; done
eq "A2b queue alone, 5 ticks: one alert" "$(fires)" 1

# ── A4 ──────────────────────────────────────────────────────────────────────
newh a4
tick fail fail; tick fail fail; tick ok ok; tick fail fail; tick fail fail
eq "A4 fail,fail,ok,fail,fail: no alert" "$(fires)" 0

# ── A5 ──────────────────────────────────────────────────────────────────────
newh a5
for _ in 1 2 3; do tick ok ok; tick fail fail example-org/cromford-x; done
eq "A5 cromford-x alerted once" "$(fires unblock-change-gate-example-org__cromford-x)" 1
eq "A5 cromford: no call at all" "$(grep -c -- '--id unblock-change-gate-example-org__cromford ' "$H/alerts.log")" 0
has "A5 the text names cromford-x" "$(cat "$H/alerts.log")" "failed for example-org/cromford-x on 3"

# ── A6 ──────────────────────────────────────────────────────────────────────
newh a6-0
export UNBLOCK_GATE_FAIL_ALERT_TICKS=0
for _ in 1 2 3 4 5; do tick fail fail; done
eq "A6 knob 0: no call" "$(wc -l < "$H/alerts.log")" 0
newh a6-abc
export UNBLOCK_GATE_FAIL_ALERT_TICKS=abc
tick fail fail; tick fail fail
eq "A6 knob abc: none after 2" "$(fires)" 0
tick fail fail
eq "A6 knob abc: the fallback 3" "$(fires)" 1
newh a6-1
export UNBLOCK_GATE_FAIL_ALERT_TICKS=1
tick fail ok
eq "A6 knob 1: alert on tick 1" "$(fires)" 1
has "A6 knob 1 text" "$(cat "$H/alerts.log")" "on 1 ticks in a row (site queue"
unset UNBLOCK_GATE_FAIL_ALERT_TICKS

# ── A7 ──────────────────────────────────────────────────────────────────────
newh a7-shadow
echo shadow > "$T/step"
tick fail fail; tick fail fail; tick fail fail
eq "A7 shadow: one alert" "$(fires)" 1
has "A7 shadow line" "$(grep " gate queue $SLUG " "$H/logs/unblock.log" | tail -n1)" "unreadable (shadow: no effect) check=failed http=503 detail=$DETAIL"
has "A7 shadow text" "$(cat "$H/alerts.log")" "step shadow): http=503"
echo record > "$T/step"
newh a7-rc7
tick rc7 ok
has "A7 transport failure" "$(grep " gate queue $SLUG " "$H/logs/unblock.log" | tail -n1)" "check=failed http=curl_rc=7 detail=-"
newh a7-old
for _ in 1 2; do
  printf '2026-11-30T20:00:00Z gate queue %s step=record checked=0 due=0 skipped=0 would_skip=0 unknown=63 stored=0\n' "$SLUG"
  printf '2026-11-30T20:00:00Z gate review %s step=record checked=0 due=0 skipped=0 would_skip=0 unknown=63 stored=0\n' "$SLUG"
done >> "$H/logs/unblock.log"
tick fail fail
eq "A7c old-format lines count as ok" "$(fires)" 0
tick fail fail; tick fail fail
eq "A7c the new streak fires at 3" "$(fires)" 1
# a commit-failed line and a GATE_SHADOW line are not tick lines
newh a7-other
tick fail fail; tick fail fail
printf '2026-11-30T20:00:00Z gate queue %s commit failed rc=1 (the marks stay; the next tick reads again)\n' "$SLUG" >> "$H/logs/unblock.log"
tick fail fail
eq "A7 a commit-failed line breaks no streak" "$(fires)" 1

# ── B ───────────────────────────────────────────────────────────────────────
eq "B no gh call" "$(grep -c '^gh ' "$T/net.log")" 0
[ "$(grep -c '^curl ' "$T/net.log")" -gt 0 ] && ok || bad "B the curl stub was never called"
grep -q 'https://jobs.invalid/api/unblock/change-marks/check' "$T/net.log" && ok || bad "B the check went to the fixture URL"

echo "unblock-change-gate-alert.bh-11153: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
