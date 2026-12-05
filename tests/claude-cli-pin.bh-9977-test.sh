#!/bin/bash
# tests/claude-cli-pin.bh-9977-test.sh — BH-9977: follow-ups to the BH-9911
# Claude Code CLI pin (bin/lib/claude-cli-pin.sh, bin/claude-cli-pin.sh).
#
#   R1-R5  the shared red rule: ccp_effective_rows / ccp_red_step. A forced
#          run (run_id ends in "-force") that holds all five model steps cuts
#          the rows: only rows at or after its first row count.
#          R1 no forced run -> a red row is red; all green -> not red
#          R2 red, then a complete green forced run -> not red
#          R3 red, then an incomplete forced run -> red; a run_id with
#             "force" in the middle ("-forced-x") is not a forced run
#          R4 a red forced run -> red
#          R5 two forced runs -> the newest wins (old red + new green -> not
#             red; old green + new red -> red)
#   P-hold (item 4) the claude_cli.pinned_version GET answers 503 with the
#          pin on: ccp_pinned_version and ccp_target_version give rc 1 and
#          nothing; `bin/claude-cli-pin.sh promote` logs "pinned version not
#          readable" and makes no PUT; bin/claude-cli-smoke.sh logs it and
#          makes 0 agent calls. Near miss: no row -> the fallback 2.1.330.
#   T1-T6  (item 5) a red canary goes back to the pin on the canary box:
#          T1 canary box + a red row of C -> the pin (ccp_target_for with
#             canary-red 1 -> the pin; 4-arg shape unchanged)
#          T2 red, then a complete green forced run -> the canary
#          T3 a red row of another version -> the canary
#          T4 a box that is not the canary -> the pin, and no smoke GET
#          T5 the smoke GET fails -> the canary (today's target)
#          T6 drift with C red and the canary box on the pin -> 0 warns;
#             near miss: C green and the canary box on the pin -> 1 warn
#   W1-W6  (item 1) watch keeps a green canary. Pin 2.1.330, canary 2.1.331,
#          npm latest 2.1.332, `bin/claude-cli-pin.sh watch`:
#          W1 a green canary in its soak (and a canary with no rows yet) ->
#             no PUT, log "is not red"
#          W2 a red canary -> PUT canary 2.1.332 (and a red row cleared by a
#             complete green forced run -> no PUT)
#          W3 no canary -> PUT
#          W4 C == P -> PUT, and no smoke GET
#          W5 the smoke row read fails -> no PUT, log "not readable"
#          W6 red, but L == C -> no PUT
#   PE1    promote judges only the rows from the newest complete forced run:
#          an old red row, then a complete green forced run past the soak ->
#          the pin is written; near miss: the forced run is incomplete -> no
#          promotion.
#   K1     cron/lanes/784-claude-cli-pin.cron: the promote line comes before
#          the watch line, and its minute of the day is earlier.
#
# R: the functions are the repo's own lib, sourced with the jobs client. They
# make no read. P: the real scripts run against the file-backed fake worker
# (tests/lib/claude-cli-pin-fakes.sh) behind a curl wrapper that answers 503
# for one settings key. Zero network, zero vendor calls.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/claude-cli-pin.bh-9977-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/claude-cli-pin-fakes.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "FAIL: jq missing"; exit 1; }
NOWE=1795000000   # fixed clock (2026-11-18)
isoh() { date -u -d "@$((NOWE - $1 * 3600))" '+%Y-%m-%dT%H:%M:%SZ'; }

# new_case <id> -> H: a scratch dir for the case; ROWS empties.
new_case() { H="$T/$1"; mkdir -p "$H"; : > "$H/rows.jsonl"; }
# run_rows <run_id> <hours_ago> <stdin> <late_stdin> <tool_call> <haiku> <lane_tick> [fail_classes]
# ok "-" leaves the step out (an incomplete run).
run_rows() {
  local r="$1" at s i=0 steps=(stdin late_stdin tool_call haiku lane_tick fail_classes)
  at=$(isoh "$2"); shift 2
  local oks=("$1" "$2" "$3" "$4" "$5" "${6:-1}")
  for s in "${steps[@]}"; do
    [ "${oks[$i]}" = - ] || jq -nc --arg r "$r" --arg s "$s" --argjson ok "${oks[$i]}" --arg at "$at" \
      '{box:"small",version:"2.1.331",run_id:$r,step:$s,ok:$ok,rc:0,ms:10,detail:"",at:$at}' >> "$H/rows.jsonl"
    i=$((i + 1))
  done
}
# The worker answers newest first; the rule must not depend on that order.
rows() { jq -sc 'sort_by(.at) | reverse' "$H/rows.jsonl"; }
# lib <bash code> -> OUT, RC with the jobs client and the lib loaded, $ROWS set.
lib() {
  OUT=$(env -i PATH=/usr/bin:/bin HOME="$H" HARNESS="$H" HARNESS_TEST_SANDBOX=1 ROWS="$(rows)" \
        bash -c '. "$1/bin/jobs-client.sh" 2>/dev/null; . "$1/bin/lib/claude-cli-pin.sh"; eval "$2"' _ "$DIR" "$1" 2>"$H/err"); RC=$?
}
red() { lib 'ccp_red_step "$ROWS"'; }

# ===========================================================================
# R — the shared red rule
# ===========================================================================
new_case r1a; run_rows 20261117T0100-1 30 1 0 1 1 1
red
[ "$RC" = 0 ] && [ "$OUT" = "late_stdin in run 20261117T0100-1" ] && ok || bad "R1 a red row with no forced run: rc=$RC out='$OUT' err=$(cat "$H/err")"
new_case r1b; run_rows 20261117T0100-1 30 1 1 1 1 1
red
[ "$RC" = 0 ] && [ -z "$OUT" ] && ok || bad "R1 all green is red: rc=$RC out='$OUT'"
lib 'ccp_effective_rows "$ROWS" | jq length'
[ "$OUT" = 6 ] && ok || bad "R1 no forced run must keep all rows (got '$OUT')"

new_case r2; run_rows 20261117T0100-1 30 0 1 1 1 1; run_rows 20261117T0700-2-force 25 1 1 1 1 1
red
[ "$RC" = 0 ] && [ -z "$OUT" ] && ok || bad "R2 red then a complete green forced run stays red: rc=$RC out='$OUT' err=$(cat "$H/err")"
lib 'ccp_effective_rows "$ROWS" | jq -r "[.[].run_id] | unique | join(\",\")"'
[ "$OUT" = "20261117T0700-2-force" ] && ok || bad "R2 the effective rows must be the forced run only (got '$OUT')"
# A green ordinary run after the forced run counts too.
run_rows 20261118T0100-3 2 1 1 0 1 1
red
[ "$OUT" = "tool_call in run 20261118T0100-3" ] && ok || bad "R2 a red row after the forced run must count (got '$OUT')"

new_case r3; run_rows 20261117T0100-1 30 0 1 1 1 1; run_rows 20261117T0700-2-force 25 1 1 - - -
red
[ "$OUT" = "stdin in run 20261117T0100-1" ] && ok || bad "R3 an incomplete forced run cleared the red (got '$OUT')"
new_case r3b; run_rows 20261117T0100-1 30 0 1 1 1 1; run_rows 20261117T0700-2-forced-x 25 1 1 1 1 1
red
[ "$OUT" = "stdin in run 20261117T0100-1" ] && ok || bad "R3 a run_id with force in the middle cleared the red (got '$OUT')"

new_case r4; run_rows 20261117T0100-1 30 1 1 1 1 1; run_rows 20261117T0700-2-force 25 1 1 1 0 1
red
[ "$OUT" = "haiku in run 20261117T0700-2-force" ] && ok || bad "R4 a red forced run is not red (got '$OUT')"

new_case r5a; run_rows 20261117T0100-1-force 30 0 1 1 1 1; run_rows 20261117T0700-2-force 25 1 1 1 1 1
red
[ "$RC" = 0 ] && [ -z "$OUT" ] && ok || bad "R5 old red forced + new green forced must be not red (got '$OUT')"
new_case r5b; run_rows 20261117T0100-1-force 30 1 1 1 1 1; run_rows 20261117T0700-2-force 25 1 1 1 1 0
red
[ "$OUT" = "lane_tick in run 20261117T0700-2-force" ] && ok || bad "R5 old green forced + new red forced must be red (got '$OUT')"

# Bad input is a failure, never "not red".
new_case r6; lib 'ccp_red_step "not json"'
[ "$RC" != 0 ] && [ -z "$OUT" ] && ok || bad "R unparseable rows must fail (rc=$RC out='$OUT')"
echo "R done"

# ===========================================================================
# P-hold — a failed pinned read holds (item 4)
# ===========================================================================
# p_case <id> [box-id] -> H with the fake worker (pin on, canary 2.1.331) and a
# curl wrapper first on PATH: <w>/503-<key> answers 503 for that key only.
p_case() {
  H="$T/$1"; mkdir -p "$H/logs" "$H/state" "$H/env" "$H/sbin" "$H/wrap"
  scratch_install_closure bin/claude-cli-pin.sh "$H" >/dev/null || bad "$1: closure install (pin)"
  scratch_install_closure bin/claude-cli-smoke.sh "$H" >/dev/null || bad "$1: closure install (smoke)"
  ccpf_new "$H/f"
  echo "${2:-small}" > "$H/state/box-id"
  printf '#!/bin/bash\necho "$*" >> "$HARNESS/beats.log"\n' > "$H/bin/beat.sh"
  printf '#!/bin/bash\necho "$*" >> "$HARNESS/logs/ALERTS.log"\n' > "$H/bin/alert-line.sh"
  cat > "$H/wrap/curl" <<'WRAP'
#!/bin/bash
URL="${!#}"
case "$URL" in */api/settings/*) k="${URL##*/api/settings/}"
  [ -e "$CCPF_W/503-$k" ] && { echo "GET /api/settings/$k 503" >> "$CCPF_W/req.log"; printf '{"error":"unavailable"}\n503\n'; exit 0; } ;;
esac
exec "$CCPF_FAKEBIN/curl" "$@"
WRAP
  printf '#!/bin/bash\necho "$*" >> "$HARNESS/ac.calls"\n' > "$H/sbin/agent-call"
  printf '#!/bin/bash\necho "$*" >> "$HARNESS/ac.calls"\n' > "$H/sbin/lane-probe"
  chmod +x "$H/bin/beat.sh" "$H/bin/alert-line.sh" "$H/wrap/curl" "$H/sbin/agent-call" "$H/sbin/lane-probe"
  ccpf_set "$H/f" claude_cli.pin.enabled 1
  ccpf_set "$H/f" claude_cli.pinned_version 2.1.330
  ccpf_set "$H/f" claude_cli.canary_version 2.1.331
  printf '2.1.332' > "$H/f/w/npm-view"
}
p_env() {
  echo PATH="$H/wrap:$H/f/fakebin:/usr/bin:/bin" HOME="$H" HARNESS="$H" JOBS_URL=https://jobs.test \
       HARNESS_SECRET=tok-fixture-bh9977 HARNESS_TEST_SANDBOX=1 CCPF_W="$H/f/w" CCPF_FAKEBIN="$H/f/fakebin" \
       JOBS_RETRY_SLEEP=0 JOBS_SETTINGS_CACHE_S=0 JOBS_OVERLOAD_RETRIES=0 CCP_NOW="$NOWE" \
       CCP_AGENT_CALL="$H/sbin/agent-call" CCP_LANE_PROBE="$H/sbin/lane-probe"
}
p_lib() { # p_lib <bash code> -> OUT, RC, $H/err
  # shellcheck disable=SC2046
  OUT=$(env -i $(p_env) bash -c '. "$1/bin/jobs-client.sh" 2>/dev/null; . "$1/bin/lib/claude-cli-pin.sh"; eval "$2"' _ "$DIR" "$1" 2>"$H/err"); RC=$?
}
p_run() { # p_run <script> [args] -> OUT, RC
  local sc="$1"; shift
  # shellcheck disable=SC2046
  OUT=$(env -i $(p_env) bash "$DIR/bin/$sc" "$@" 2>&1); RC=$?
}

p_case ph1; : > "$H/f/w/503-claude_cli.pinned_version"
p_lib 'ccp_pinned_version'
[ "$RC" = 1 ] && [ -z "$OUT" ] && ok || bad "P-hold ccp_pinned_version after a 503: want rc 1 and nothing, got rc=$RC out='$OUT'"
grep -q 'not readable' "$H/err" && ok || bad "P-hold ccp_pinned_version gave no WARN: $(cat "$H/err")"
p_lib 'ccp_target_version small'
[ "$RC" = 1 ] && [ -z "$OUT" ] && ok || bad "P-hold ccp_target_version after a 503: want rc 1 and nothing, got rc=$RC out='$OUT'"
p_run claude-cli-pin.sh promote
[ "$RC" = 0 ] && grep -q 'pinned version not readable' <<<"$OUT" && ok || bad "P-hold promote: want rc 0 and 'pinned version not readable', got rc=$RC: $OUT"
[ -s "$H/f/w/settings-put.log" ] && bad "P-hold promote wrote a setting: $(cat "$H/f/w/settings-put.log")" || ok
grep -q '^PUT ' "$H/f/w/req.log" && bad "P-hold promote sent a PUT: $(grep '^PUT ' "$H/f/w/req.log")" || ok
p_run claude-cli-pin.sh watch
[ "$RC" = 0 ] && grep -q 'pinned version not readable' <<<"$OUT" && [ ! -s "$H/f/w/settings-put.log" ] && ok \
  || bad "P-hold watch: want rc 0, the log line and no PUT, got rc=$RC: $OUT"
p_run claude-cli-smoke.sh
[ "$RC" = 0 ] && grep -q 'pinned version not readable' "$H/logs/claude-cli-smoke.log" 2>/dev/null && ok \
  || bad "P-hold smoke: want rc 0 and 'pinned version not readable' in the log, got rc=$RC: $OUT / $(cat "$H/logs/claude-cli-smoke.log" 2>/dev/null)"
[ -s "$H/ac.calls" ] && bad "P-hold smoke spent: $(cat "$H/ac.calls")" || ok

# Near miss: no pinned row -> the fallback, as BH-9911 P2.
p_case ph2; rm -f "$H/f/w/settings/claude_cli.pinned_version"
p_lib 'ccp_pinned_version'
[ "$RC" = 0 ] && [ "$OUT" = 2.1.330 ] && ok || bad "P-hold near miss: no row must give the fallback 2.1.330, got rc=$RC out='$OUT'"
p_lib 'ccp_target_version project-4'
[ "$RC" = 0 ] && [ "$OUT" = 2.1.330 ] && ok || bad "P-hold near miss: target with no row must be 2.1.330, got rc=$RC out='$OUT'"
echo "P-hold done"

# ===========================================================================
# T — a red canary goes back to the pin on the canary box (item 5)
# ===========================================================================
smoke_gets() { grep -c '^GET /api/claude-cli/smoke' "$H/f/w/req.log"; }
# seed_run <run_id> <hours_ago> <version> <ok of the five model steps...>
seed_run() {
  local r="$1" at v="$3" s i=0 steps=(stdin late_stdin tool_call haiku lane_tick)
  at=$(isoh "$2"); shift 3
  local oks=("$@")
  for s in "${steps[@]}"; do ccpf_row "$H/f" small "$v" "$r" "$s" "${oks[$i]}" "$at"; i=$((i + 1)); done
}

# The pure rule: no reads, the 5th argument decides.
p_case t0
p_lib 'ccp_target_for small 2.1.330 2.1.331 box-small 1; ccp_target_for small 2.1.330 2.1.331 box-small 0; ccp_target_for small 2.1.330 2.1.331 box-small; ccp_target_for project-4 2.1.330 2.1.331 box-small 1'
[ "$OUT" = $'2.1.330\n2.1.331\n2.1.331\n2.1.330' ] && ok || bad "T1 ccp_target_for: want pin/canary/canary/pin, got '$OUT'"
[ "$(smoke_gets)" = 0 ] && ok || bad "T1 ccp_target_for made a read: $(cat "$H/f/w/req.log")"

p_case t1; seed_run 20261117T0100-1 3 2.1.331 1 0 1 1 1
p_lib 'ccp_target_version small'
[ "$RC" = 0 ] && [ "$OUT" = 2.1.330 ] && ok || bad "T1 canary box with C red: want the pin 2.1.330, got rc=$RC out='$OUT' err=$(cat "$H/err")"
p_lib 'ccp_target_version box-small'
[ "$RC" = 0 ] && [ "$OUT" = 2.1.330 ] && ok || bad "T1 canary host name with C red: want 2.1.330, got rc=$RC out='$OUT'"

p_case t2; seed_run 20261117T0100-1 30 2.1.331 0 1 1 1 1; seed_run 20261117T0700-2-force 25 2.1.331 1 1 1 1 1
p_lib 'ccp_target_version small'
[ "$RC" = 0 ] && [ "$OUT" = 2.1.331 ] && ok || bad "T2 red then a complete green forced run: want the canary 2.1.331, got rc=$RC out='$OUT'"

p_case t3; seed_run 20261117T0100-1 3 2.1.329 0 0 0 0 0; seed_run 20261117T0200-2 2 2.1.331 1 1 1 1 1
p_lib 'ccp_target_version small'
[ "$RC" = 0 ] && [ "$OUT" = 2.1.331 ] && ok || bad "T3 a red row of another version: want the canary 2.1.331, got rc=$RC out='$OUT'"

p_case t4; seed_run 20261117T0100-1 3 2.1.331 0 0 0 0 0
p_lib 'ccp_target_version project-4'
[ "$RC" = 0 ] && [ "$OUT" = 2.1.330 ] && ok || bad "T4 a box that is not the canary: want the pin, got rc=$RC out='$OUT'"
[ "$(smoke_gets)" = 0 ] && ok || bad "T4 a box that is not the canary read smoke rows: $(grep smoke "$H/f/w/req.log")"
# Near miss for T4: the canary box does read the rows (the read is the canary's only).
p_lib 'ccp_target_version small'
[ "$(smoke_gets)" = 1 ] && grep -q '^GET /api/claude-cli/smoke?box=small&version=2.1.331&limit=' "$H/f/w/req.log" && ok \
  || bad "T4 near miss: the canary box must make 1 smoke GET for (small, 2.1.331): $(grep smoke "$H/f/w/req.log")"

p_case t5; seed_run 20261117T0100-1 3 2.1.331 0 0 0 0 0; : > "$H/f/w/fail-smoke-get"
p_lib 'ccp_target_version small'
[ "$RC" = 0 ] && [ "$OUT" = 2.1.331 ] && ok || bad "T5 the smoke GET fails: want the canary 2.1.331, got rc=$RC out='$OUT'"

# T6 drift: boxes small (canary, on the pin) and project-4 (on the pin).
t6_boxes() {
  jq -nc --arg s "$(isoh 1)" --arg v "$1" '{boxes:[{box:"small",cli_version:$v,cli_checked_at:$s},{box:"project-4",cli_version:"2.1.330",cli_checked_at:$s}]}' > "$H/f/w/boxes.json"
}
beats() { [ -f "$H/beats.log" ] && wc -l < "$H/beats.log" | tr -d ' ' || echo 0; }
p_case t6; seed_run 20261117T0100-1 3 2.1.331 1 1 0 1 1; t6_boxes 2.1.330
p_run claude-cli-pin.sh drift
[ "$RC" = 0 ] && [ "$(beats)" = 0 ] && ok || bad "T6 drift with C red and the canary box on the pin: want 0 warns, got rc=$RC $(beats): $(cat "$H/beats.log" 2>/dev/null) / $OUT"
grep -q '0 of 2 boxes' <<<"$OUT" && ok || bad "T6 drift summary: $OUT"
[ "$(smoke_gets)" = 1 ] && ok || bad "T6 drift must read the canary rows once: $(grep smoke "$H/f/w/req.log")"
# Near miss: C green, the canary box still on the pin -> 1 warn (it must move to C).
p_case t6n; seed_run 20261117T0100-1 3 2.1.331 1 1 1 1 1; t6_boxes 2.1.330
p_run claude-cli-pin.sh drift
[ "$RC" = 0 ] && [ "$(beats)" = 1 ] && grep -q 'box small runs claude 2.1.330, the pin wants 2.1.331' "$H/beats.log" && ok \
  || bad "T6 near miss: C green and the canary on the pin: want 1 warn, got $(beats): $(cat "$H/beats.log" 2>/dev/null) / $OUT"
# The smoke GET fails in drift: today's target (the canary) and one log line.
p_case t6f; seed_run 20261117T0100-1 3 2.1.331 0 1 1 1 1; t6_boxes 2.1.331; : > "$H/f/w/fail-smoke-get"
p_run claude-cli-pin.sh drift
[ "$RC" = 0 ] && [ "$(beats)" = 0 ] && grep -q 'smoke rows for 2.1.331 on small not readable' <<<"$OUT" && ok \
  || bad "T6 drift with a failed smoke read: want the canary target, 0 warns and the log line, got $(beats): $OUT"
echo "T done"

# ===========================================================================
# W — watch keeps a green canary (item 1)
# ===========================================================================
puts() { cat "$H/f/w/settings-put.log" 2>/dev/null; }
canary() { cat "$H/f/w/settings/claude_cli.canary_version" 2>/dev/null; }

p_case w1; seed_run 20261118T0100-1 1 2.1.331 1 1 1 1 1
p_run claude-cli-pin.sh watch
[ "$RC" = 0 ] && [ -z "$(puts)" ] && [ "$(canary)" = 2.1.331 ] && grep -q 'canary 2.1.331 is not red' <<<"$OUT" && ok \
  || bad "W1 a green canary in its soak: want no PUT and 'is not red', got rc=$RC puts='$(puts)': $OUT"
[ "$(smoke_gets)" = 1 ] && grep -q '^GET /api/claude-cli/smoke?box=small&version=2.1.331&limit=' "$H/f/w/req.log" && ok \
  || bad "W1 watch must read the canary box rows of C once: $(grep smoke "$H/f/w/req.log")"
p_case w1n
p_run claude-cli-pin.sh watch
[ "$RC" = 0 ] && [ -z "$(puts)" ] && grep -q 'is not red' <<<"$OUT" && ok \
  || bad "W1 a canary with no rows yet: want no PUT, got puts='$(puts)': $OUT"

p_case w2; seed_run 20261118T0100-1 3 2.1.331 1 0 1 1 1
p_run claude-cli-pin.sh watch
[ "$RC" = 0 ] && [ "$(canary)" = 2.1.332 ] && grep -q 'NEW CANARY 2.1.332' <<<"$OUT" && grep -q 'late_stdin in run 20261118T0100-1' <<<"$OUT" && ok \
  || bad "W2 a red canary and a newer release: want canary 2.1.332 and the red step named, got '$(canary)': $OUT"
p_case w2n; seed_run 20261117T0100-1 30 2.1.331 0 1 1 1 1; seed_run 20261117T0700-2-force 25 2.1.331 1 1 1 1 1
p_run claude-cli-pin.sh watch
[ "$RC" = 0 ] && [ -z "$(puts)" ] && ok || bad "W2 near miss: red then a complete green forced run: want no PUT, got '$(puts)': $OUT"

p_case w3; rm -f "$H/f/w/settings/claude_cli.canary_version"
p_run claude-cli-pin.sh watch
[ "$RC" = 0 ] && [ "$(canary)" = 2.1.332 ] && [ "$(smoke_gets)" = 0 ] && ok \
  || bad "W3 no canary: want canary 2.1.332 and no smoke GET, got '$(canary)' gets=$(smoke_gets): $OUT"

p_case w4; ccpf_set "$H/f" claude_cli.canary_version 2.1.330
p_run claude-cli-pin.sh watch
[ "$RC" = 0 ] && [ "$(canary)" = 2.1.332 ] && [ "$(smoke_gets)" = 0 ] && ok \
  || bad "W4 canary == pin: want canary 2.1.332 and no smoke GET, got '$(canary)' gets=$(smoke_gets): $OUT"

p_case w5; seed_run 20261118T0100-1 3 2.1.331 0 0 0 0 0; : > "$H/f/w/fail-smoke-get"
p_run claude-cli-pin.sh watch
[ "$RC" = 0 ] && [ -z "$(puts)" ] && grep -q 'smoke rows for 2.1.331 on small not readable' <<<"$OUT" && ok \
  || bad "W5 the row read fails: want no PUT and the log line, got puts='$(puts)': $OUT"

p_case w6; seed_run 20261118T0100-1 3 2.1.331 0 0 0 0 0; printf '2.1.331' > "$H/f/w/npm-view"
p_run claude-cli-pin.sh watch
[ "$RC" = 0 ] && [ -z "$(puts)" ] && grep -q 'not newer than the canary 2.1.331' <<<"$OUT" && ok \
  || bad "W6 red but L == C: want no PUT, got puts='$(puts)': $OUT"
echo "W done"

# ===========================================================================
# PE1 — promote judges the rows from the newest complete forced run
# ===========================================================================
fc_row() { ccpf_row "$H/f" small 2.1.331 "$1" fail_classes 1 "$(isoh "$2")"; }
pins() { cat "$H/f/w/settings/claude_cli.pinned_version" 2>/dev/null; }
p_case pe1; seed_run 20261116T0100-1 50 2.1.331 1 0 1 1 1; fc_row 20261116T0100-1 50
seed_run 20261116T0900-2-force 40 2.1.331 1 1 1 1 1; fc_row 20261116T0900-2-force 40
p_run claude-cli-pin.sh promote
[ "$RC" = 0 ] && [ "$(pins)" = 2.1.331 ] && grep -q 'PROMOTED 2.1.330 -> 2.1.331' <<<"$OUT" && ok \
  || bad "PE1 old red then a complete green forced run past the soak: want the pin 2.1.331, got '$(pins)': $OUT"
p_case pe1n; seed_run 20261116T0100-1 50 2.1.331 1 0 1 1 1; fc_row 20261116T0100-1 50
seed_run 20261116T0900-2 40 2.1.331 1 1 1 1 1; fc_row 20261116T0900-2 40
ccpf_row "$H/f" small 2.1.331 20261116T1000-3-force stdin 1 "$(isoh 39)"
p_run claude-cli-pin.sh promote
[ "$RC" = 0 ] && [ "$(pins)" = 2.1.330 ] && grep -q 'late_stdin in run 20261116T0100-1' <<<"$OUT" && ok \
  || bad "PE1 near miss: an incomplete forced run must not clear the red, got '$(pins)': $OUT"
echo "PE done"

# ===========================================================================
# K1 — promote runs before watch
# ===========================================================================
CRONF="$DIR/cron/lanes/784-claude-cli-pin.cron"
mins() { awk -v v="claude-cli-pin.sh $1" 'index($0, v) && $0 !~ /^#/ { print $2 * 60 + $1; exit }' "$CRONF"; }
lno() { grep -n "claude-cli-pin.sh $1" "$CRONF" | grep -v ':#' | head -1 | cut -d: -f1; }
PM=$(mins promote); WM=$(mins watch); PL=$(lno promote); WL=$(lno watch)
[ -n "$PM" ] && [ -n "$WM" ] && [ "$PM" -lt "$WM" ] && [ "$PL" -lt "$WL" ] && ok \
  || bad "K1 promote must run before watch: promote min=$PM line=$PL, watch min=$WM line=$WL"
[ "$(mins promote)" = $((4 * 60 + 37)) ] && [ "$(mins watch)" = $((4 * 60 + 47)) ] && ok \
  || bad "K1 want promote 04:37 and watch 04:47, got $PM and $WM minutes"
echo "K done"

echo "claude-cli-pin.bh-9977-test: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
