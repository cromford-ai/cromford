#!/bin/bash
# tests/red-excuse.bh-9425-test.sh — the RED_TWICE excuse gate (BH-9425):
# bin/merge-conductor.d/bh-9425-red-excuse.sh, its call site in the pr_worker
# red block of bin/merge-conductor.sh and the MC_RED_HOLD line in the `red)`
# arm of mc_classify (bin/lib/mc/classify.sh).
#
# THE CLAIM. A head that is red again after the ladder's one rerun (rung 2) is
# not sent to RED_TWICE when the cause is "main was red" (main failed the same
# workflow) or "flaky" (every failing test is a known flake). While main is red
# it waits (WAIT_CI, no rerun). With main green it gets one more
# `gh run rerun --failed`, at most MC_RED_EXCUSE_MAX (2) per (PR, head), and
# only for a run BH-10008's gate (bin/lib/mc/rerun-gate.sh crg_check) allows:
# a deterministic red is allowed once with the `main-red:<workflow>` or
# `known-flake:<names>` hint. A real red, a spent cap, a red on two consecutive
# heads and MC_RED_EXCUSE_MAX=0 all still answer RED_TWICE.
#
# WHAT IT PINS (plan "Acceptance tests", excuse cases 1-18):
#   E1  main red: WAIT_CI `main is red`, 0 reruns, 0 redexcuse lines
#   E2  main green: 1 rerun on the App token, 1 redexcuse line,
#       `excused rerun 1 of 2`, logs/ci-rerun-gate.log class=main-red
#   E3  inside the settle window: WAIT_CI `in flight`, 0 reruns
#   E4  after settle, red again, a second failed run at attempt 1: the second
#       excused rerun (2 of 2); the first run, now at attempt 2, is refused
#   E5  after settle, red again: cap spent -> RED_TWICE, `cause=` logged once
#   E6  real: RED_TWICE at once, 0 reruns, and a later tick reads nothing
#   E7  flaky (all ledger tests), main green: 1 excused rerun, class=known-flake
#   E8  negatives: flag on workflow Deploy; flag on `CI / e2e`; mainredseen for
#       an older head; one ledger test plus one unknown -> RED_TWICE
#   E9  MC_RED_EXCUSE_MAX=0 -> RED_TWICE at rung 2, no read
#   E10 MC_RED_CONSEC set -> RED_TWICE (the gate is not called)
#   E11 failed runs unread -> WAIT_CI, no excuse spent
#   E12 live head moved -> no rerun, no mark
#   E13 gh refuses the dispatch: excuse spent (written first), claim released
#   E14 the only run is at attempt 2 (BH-10008 `once`): no rerun, RED_TWICE,
#       the log names BH-10008
#   E15 crg_check hint table: main-red:CI on a deterministic run at attempt 1
#       is allowed (main-red); attempt 2, an artifact red, another head,
#       `main-red` with no `:` and no hint are refused
#   E16 rvblock and parkcigreen lines of the same (key, head) are not excuses
#   E17 two scratch trees in parallel both pass (unique keys, no shared state)
#   E18 the fragment declares `# gh-identity: app-token` on line 2
#   B1  bin/merge-conductor.sh whole, main red, rung 2: WAIT_CI, never RED_TWICE
#   B2  the same with MC_RED_EXCUSE_MAX=0: RED_TWICE as before BH-9425
#
# gh is a stub on PATH that serves fixture files and records `run rerun`; any
# other call is logged with rc 97 and fails the suite. gh_rest (the jobs read
# inside crg_check) is a function stub over the same fixture dir. curl and
# wget are rc-97 stubs. 0 network calls.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/red-excuse.bh-9425-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: red-excuse: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
FRAG=bin/merge-conductor.d/bh-9425-red-excuse.sh
[ -f "$DIR/$FRAG" ] || { bad "$FRAG is missing"; echo "red-excuse: $PASS passed, $FAIL failed"; exit 1; }
TAB=$(printf '\t')

# E18 the identity marker the gh-app ratchet reads (tests/gh-app-ratchet-test.sh):
# line 2 of the header, and the file arms the token it declares (E2 proves the
# rerun goes out on it).
[ "$(sed -n 2p "$DIR/$FRAG")" = "# gh-identity: app-token" ] && ok || bad "E18 line 2 of $FRAG must be '# gh-identity: app-token', got '$(sed -n 2p "$DIR/$FRAG")'"

# jobsjson <file> <head> <attempt> <job>|<step>[|<conclusion>] ... — a GitHub
# jobs list, the shape crg_classify reads.
jobsjson() {
  local f="$1" h="$2" a="$3"; shift 3
  printf '%s\n' "$@" | jq -Rnc --arg h "$h" --argjson a "$a" '[inputs | select(length > 0) | split("|")
    | {name: .[0], conclusion: (.[2] // "failure"), head_sha: $h, run_attempt: $a,
       completed_at: "2026-10-20T00:00:00Z",
       steps: [{name: "Set up job", conclusion: "success"}, {name: .[1], conclusion: "failure"}]}]
    | {total_count: length, jobs: .}' > "$f"
}

# ============================================================================
# PART A. The gate's functions and mc_classify, in a scratch harness.
# part_a <tree> <pr-number> — one whole run of cases E1-E16 in its own tree
# with its own PR key, so E17 can run two at once.
# ============================================================================
part_a() {
  local A="$1" NUM="$2" FX SLUG=example-org/demo-os KEY HEAD H0 out
  FX="$A/fx"; KEY="$SLUG#$NUM"
  HEAD=$(printf 'a%.0s' $(seq 40)); H0=$(printf '0%.0s' $(seq 40))
  export HARNESS="$A/h"
  mkdir -p "$A/h/bin/lib" "$A/h/logs" "$A/h/state" "$A/h/flags" "$A/h/env" "$FX" "$A/fakebin"
  scratch_install_closure bin/lib/merge-conductor-lib.sh "$A/h" >/dev/null || { bad "A0 closure install failed"; return 1; }
  scratch_install_closure "$FRAG" "$A/h" >/dev/null || { bad "A0 fragment closure install failed"; return 1; }
  [ -f "$A/h/bin/lib/red-twice-cause.sh" ] || { bad "A0 the fragment's closure must carry bin/lib/red-twice-cause.sh"; return 1; }
  [ -f "$A/h/bin/lib/mc/rerun-gate.sh" ] || { bad "A0 the closure must carry bin/lib/mc/rerun-gate.sh (BH-10008)"; return 1; }
  cat > "$A/fakebin/gh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$FX/gh-calls"
case "\$*" in
  "run rerun "*) printf '%s token=%s\n' "\$*" "\${GH_TOKEN:-none}" >> "$FX/reruns"; exit "\$(cat "$FX/rerun.rc" 2>/dev/null || echo 0)" ;;
  *"actions/runs?head_sha=$HEAD"*"select(.conclusion"*) cat "$FX/failed-runs" 2>/dev/null; exit 0 ;;
  "run view "*"--log-failed"*) id="\${3}"; cat "$FX/log.\$id" 2>/dev/null || exit 1; exit 0 ;;
esac
printf '97 %s\n' "\$*" >> "$FX/gh97"; exit 97
EOF
  printf '#!/bin/bash\nprintf "97 curl %%s\\n" "$*" >> "%s/gh97"\nexit 97\n' "$FX" > "$A/fakebin/curl"
  printf '#!/bin/bash\nprintf "97 wget %%s\\n" "$*" >> "%s/gh97"\nexit 97\n' "$FX" > "$A/fakebin/wget"
  chmod +x "$A/fakebin/gh" "$A/fakebin/curl" "$A/fakebin/wget"
  (
    export PATH="$A/fakebin:$PATH"
    unset GH_TOKEN GITHUB_TOKEN JOBS_URL
    # shellcheck source=/dev/null
    . "$A/h/bin/lib/merge-conductor-lib.sh" || exit 1
    mc_init
    H="$A/h"
    # shellcheck source=/dev/null
    . "$A/h/$FRAG" || exit 1
    command -v crg_check >/dev/null 2>&1 || { echo "FAIL: red-excuse: A0 the fragment must load crg_check"; exit 1; }
    # Seams: the flake ledger (jobs client), the live PR head (one REST read),
    # the jobs read inside crg_check (gh_rest) and the App token (gh_auth_for).
    metric_flakes_list() { cat "$FX/ledger" 2>/dev/null; }
    mc_pr_live_head() { cat "$FX/live-head" 2>/dev/null || return 1; }
    gh_rest() { local id="${2#*/actions/runs/}"; id="${id%%/*}"; cat "$FX/jobs.$id.json" 2>/dev/null || return 1; }
    gh_auth_for() { export GH_TOKEN="app-tok-fixture-$1"; return 0; }
    # The CI read of this head ran (BH-9210 globals) with no required set, so
    # mca_rerun_filter passes every run, as on a repo with no .mergify.yml.
    MC_CI_REQ_SHA="$HEAD"; MC_CI_REQ_APPLIED=0
    NOWS=1793000000; mc_now() { echo "$NOWS"; }
    ACTIONS=1; P=demo
    CRGLOG="$H/logs/ci-rerun-gate.log"
    reset() {
      : > "$MC_LOG"; : > "$MC_ATTEMPTS"; rm -f "$FX"/reruns "$FX"/rerun.rc "$FX"/log.* "$FX"/jobs.*.json "$H/flags/"main-red-*
      rm -f "$H/state/ci-rerun-gate/once.txt" "$CRGLOG"; unset GH_TOKEN
      printf '%s\n' "$HEAD" > "$FX/live-head"; : > "$FX/ledger"
      printf '900|.github/workflows/ci.yml|CI|%s\n' "$HEAD" > "$FX/failed-runs"
      printf '2026-10-20T00:00:00Z    \xc3\x97 auth > rejects an expired token 3ms\n' > "$FX/log.900"
      # Run 900 failed a deterministic test step at attempt 1: the ladder's
      # rung-1 rerun was refused by BH-10008, so the rung was spent at once.
      jobsjson "$FX/jobs.900.json" "$HEAD" 1 "unit|Run tests"
      MAIN_RED=""; NOWS=1793000000
      unset MC_RED_EXCUSE_MAX
    }
    mainred() { # mainred <workflow>
      printf 'sha=%s\nworkflow=%s\njob=unit\n' "$H0" "$1" > "$H/flags/main-red-example-org-demo-os"
      MAIN_RED=main-red-example-org-demo-os
    }
    known() { local h; for h in h1 h2 h3; do printf '9999-12-31\t%s\tci.yml\t%s\t%s\tflake\n' "$SLUG" "$1" "$h" >> "$FX/ledger"; done; }
    # redtick [consec] — the call site's lines (config/merge-conductor.d/
    # 1450-bh-9425-red-excuse.txt) at rung 2, then mc_classify's answer as
    # "STATE<TAB>why". Part B runs the real driver.
    redtick() {
      MC_RED_RUNG=2; MC_RED_CONSEC="${1:-}"; MC_RED_HOLD=""; CI=red
      _FLAKY_KNOWN_SLUG=""
      if [ "$CI" = red ] && [ -z "${MC_CI_MIGRATION_GATE:-}" ]; then
        command -v mc_red_seen_main >/dev/null 2>&1 && mc_red_seen_main "$KEY" "$HEAD"
        if [ "$ACTIONS" = 1 ] && [ "${MC_RED_RUNG:-0}" -ge 2 ] 2>/dev/null && [ -z "$MC_RED_CONSEC" ] && command -v mc_red_excuse >/dev/null 2>&1; then
          mc_red_excuse "$SLUG" "$KEY" "$HEAD" || true
        fi
      fi
      mc_classify OPEN CLEAN MERGEABLE "$HEAD" "$HEAD" APPROVE claude red 2 0 0 0 WAIT_CI -
    }
    nre() { if [ -f "$FX/reruns" ]; then grep -c . "$FX/reruns"; else echo 0; fi; }
    nex() { mc_attempt_count redexcuse "$KEY" "$HEAD"; }
    st() { cut -f1 <<<"$out"; }

    # E1 main red on workflow CI, the failing run is CI.
    reset; mainred CI; out=$(redtick); redtick >/dev/null
    [ "$(st)" = WAIT_CI ] && grep -q 'main is red' <<<"$out" && ok || bad "E1 main red holds WAIT_CI 'main is red', got '$out'"
    [ "$(nre)" = 0 ] && ok || bad "E1 no rerun while main is red, got $(nre)"
    [ "$(nex)" = 0 ] && ok || bad "E1 no excuse spent while main is red, got $(nex)"
    mc_attempt_has "mainredseen $KEY $HEAD ci" && ok || bad "E1 the main-red sighting is recorded (mainredseen ... ci)"
    # E2 main green now, same head: one excused rerun, through BH-10008.
    rm -f "$H/flags/main-red-example-org-demo-os"; MAIN_RED=""
    redtick > "$FX/out"; out=$(cat "$FX/out")
    [ "$(st)" = WAIT_CI ] && grep -q 'excused rerun 1 of 2' <<<"$out" && ok || bad "E2 WAIT_CI 'excused rerun 1 of 2', got '$out'"
    [ "$(nre)" = 1 ] && grep -q '^run rerun 900 --failed' "$FX/reruns" && ok || bad "E2 one 'run rerun 900 --failed', got '$(cat "$FX/reruns" 2>/dev/null)'"
    grep -q '^run rerun 900 .* token=app-tok-fixture-example-org/demo-os$' "$FX/reruns" && ok || bad "E2 the rerun goes out on the repo's App token (mc_use_token), got '$(cat "$FX/reruns" 2>/dev/null)'"
    [ "$(nex)" = 1 ] && ok || bad "E2 one redexcuse line, got $(nex)"
    grep -q "cause main-red: re-ran 1 failed run" "$MC_LOG" && ok || bad "E2 the dispatch line, log: $(tail -2 "$MC_LOG")"
    grep -q "allowed repo=$SLUG run=900 .*caller=red-excuse class=main-red" "$CRGLOG" 2>/dev/null && ok || bad "E2 the BH-10008 record names class=main-red, got '$(cat "$CRGLOG" 2>/dev/null)'"
    # E3 inside the settle window: in flight, no new rerun, nothing read.
    NOWS=$(( NOWS + 60 )); : > "$FX/gh-calls"; redtick > "$FX/out"; out=$(cat "$FX/out")
    [ "$(st)" = WAIT_CI ] && grep -q 'in flight' <<<"$out" && ok || bad "E3 WAIT_CI 'in flight', got '$out'"
    [ "$(nre)" = 1 ] && [ ! -s "$FX/gh-calls" ] && ok || bad "E3 no new rerun and no read in the settle window, reruns $(nre), calls: $(cat "$FX/gh-calls")"
    # E4 after settle, red again: GitHub now has 900 at attempt 2, and a second
    # failed run 901 (another workflow file, same CI name) at attempt 1.
    jobsjson "$FX/jobs.900.json" "$HEAD" 2 "unit|Run tests"
    jobsjson "$FX/jobs.901.json" "$HEAD" 1 "e2e|Run e2e"
    printf '901|.github/workflows/ci-e2e.yml|CI|%s\n' "$HEAD" >> "$FX/failed-runs"
    NOWS=$(( NOWS + 400 )); redtick > "$FX/out"; out=$(cat "$FX/out")
    [ "$(nre)" = 2 ] && grep -q 'excused rerun 2 of 2' <<<"$out" && ok || bad "E4 the second excused rerun, got '$out', reruns $(nre)"
    [ "$(tail -1 "$FX/reruns" | cut -d' ' -f3)" = 901 ] && ok || bad "E4 the second rerun is run 901, got '$(tail -1 "$FX/reruns")'"
    grep -q "refused repo=$SLUG run=900 .*class=once" "$CRGLOG" && ok || bad "E4 run 900 at attempt 2 is refused 'once', got '$(cat "$CRGLOG")'"
    # E5 after settle, red again: the cap is spent.
    NOWS=$(( NOWS + 400 )); redtick > "$FX/out"; out=$(cat "$FX/out")
    [ "$(st)" = RED_TWICE ] && ok || bad "E5 cap spent is RED_TWICE, got '$out'"
    [ "$(nre)" = 2 ] && ok || bad "E5 no third rerun, got $(nre)"
    grep -q "$KEY RED_TWICE cause=main-red on aaaaaaaa: excused reruns spent (2 of 2)" "$MC_LOG" && ok || bad "E5 the cause= line, log: $(tail -2 "$MC_LOG")"
    redtick >/dev/null
    [ "$(grep -c 'excused reruns spent' "$MC_LOG")" = 1 ] && ok || bad "E5 the cause= line is logged once per (key, head)"

    # E6 real: no flag, no sighting, test not in the ledger.
    reset; redtick > "$FX/out"; out=$(cat "$FX/out")
    [ "$(st)" = RED_TWICE ] && ok || bad "E6 a real red is RED_TWICE, got '$out'"
    [ "$(nre)" = 0 ] && [ "$(nex)" = 0 ] && ok || bad "E6 no excused rerun for a real red"
    grep -q "$KEY RED_TWICE cause=real on aaaaaaaa" "$MC_LOG" && ok || bad "E6 cause=real logged"
    : > "$FX/gh-calls"; redtick >/dev/null
    [ ! -s "$FX/gh-calls" ] && ok || bad "E6 a decided head reads nothing on a later tick: $(cat "$FX/gh-calls")"

    # E7 flaky: every failing test is in the ledger, main green.
    reset; known 'auth > rejects an expired token'; redtick > "$FX/out"; out=$(cat "$FX/out")
    [ "$(st)" = WAIT_CI ] && grep -q 'cause flaky' <<<"$out" && [ "$(nre)" = 1 ] && ok || bad "E7 a flaky red gets an excused rerun, got '$out', reruns $(nre)"
    grep -q "allowed repo=$SLUG run=900 .*class=known-flake" "$CRGLOG" 2>/dev/null && ok || bad "E7 the BH-10008 record names class=known-flake, got '$(cat "$CRGLOG" 2>/dev/null)'"

    # E8 negatives.
    reset; mainred Deploy; redtick > "$FX/out"; out=$(cat "$FX/out")
    [ "$(st)" = RED_TWICE ] && ok || bad "E8a main red on workflow Deploy does not excuse a CI red, got '$out'"
    reset; mainred 'CI / e2e'; redtick > "$FX/out"; out=$(cat "$FX/out")
    [ "$(st)" = RED_TWICE ] && ok || bad "E8b a flag on 'CI / e2e' is not workflow CI, got '$out'"
    reset; mc_attempt_put "mainredseen $KEY $H0 ci"; redtick > "$FX/out"; out=$(cat "$FX/out")
    [ "$(st)" = RED_TWICE ] && ok || bad "E8c a sighting for an older head does not excuse this head, got '$out'"
    reset; known 'auth > rejects an expired token'
    printf '2026-10-20T00:00:00Z    \xc3\x97 auth > rejects an expired token 3ms\n2026-10-20T00:00:00Z    \xc3\x97 billing > rounds 1ms\n' > "$FX/log.900"
    redtick > "$FX/out"; out=$(cat "$FX/out")
    [ "$(st)" = RED_TWICE ] && ok || bad "E8d one ledger test plus one unknown is real, got '$out'"
    [ "$(nre)" = 0 ] && ok || bad "E8 no negative sends a rerun, got $(nre)"

    # E9 knob 0: the old ladder, and no read.
    reset; mainred CI; export MC_RED_EXCUSE_MAX=0; : > "$FX/gh-calls"
    redtick > "$FX/out"; out=$(cat "$FX/out")
    [ "$(st)" = RED_TWICE ] && ok || bad "E9 MC_RED_EXCUSE_MAX=0 is RED_TWICE at rung 2, got '$out'"
    [ ! -s "$FX/gh-calls" ] && [ "$(nre)" = 0 ] && ok || bad "E9 knob 0 reads nothing: $(cat "$FX/gh-calls")"
    unset MC_RED_EXCUSE_MAX

    # E10 red on two consecutive heads: RED_TWICE, gate not called.
    reset; mainred CI; redtick "11111111 aaaaaaaa|CI" > "$FX/out"; out=$(cat "$FX/out")
    [ "$(st)" = RED_TWICE ] && grep -q 'consecutive heads' <<<"$out" && [ "$(nre)" = 0 ] && ok || bad "E10 MC_RED_CONSEC keeps RED_TWICE, got '$out'"

    # E11 the failed runs cannot be read: hold, no excuse spent.
    reset; mainred CI; : > "$FX/failed-runs"; redtick > "$FX/out"; out=$(cat "$FX/out")
    [ "$(st)" = WAIT_CI ] && grep -q 'failed runs unread' <<<"$out" && [ "$(nex)" = 0 ] && ok || bad "E11 an empty read holds, got '$out', excuses $(nex)"

    # E12 the live head moved: no rerun, no mark.
    reset; known 'auth > rejects an expired token'; printf '%s\n' "$(printf 'b%.0s' $(seq 40))" > "$FX/live-head"
    redtick > "$FX/out"; out=$(cat "$FX/out")
    [ "$(st)" = WAIT_CI ] && [ "$(nre)" = 0 ] && [ "$(nex)" = 0 ] && ok || bad "E12 head moved: WAIT_CI, no rerun, no mark; got '$out', reruns $(nre), marks $(nex)"

    # E13 gh refuses the dispatch: the excuse is still spent (written first),
    # and the BH-10008 once-claim is given back.
    reset; known 'auth > rejects an expired token'; echo 1 > "$FX/rerun.rc"
    redtick > "$FX/out"; out=$(cat "$FX/out")
    [ "$(nex)" = 1 ] && ok || bad "E13 a refused dispatch still spends the excuse, got $(nex)"
    grep -q 'no rerun could be dispatched' "$MC_LOG" && ok || bad "E13 the refusal is logged"
    grep -q "released repo=$SLUG run=900 " "$CRGLOG" 2>/dev/null && ok || bad "E13 the crg claim is released, got '$(cat "$CRGLOG" 2>/dev/null)'"
    grep -q "#900@$HEAD" "$H/state/ci-rerun-gate/once.txt" 2>/dev/null && bad "E13 the once file must not keep the claim" || ok

    # E14 BH-10008 wins: the only failed run is at attempt 2 (the ladder or a
    # person re-ran it), cause main-red. No rerun; RED_TWICE; the log says why.
    reset; mainred CI; redtick >/dev/null; rm -f "$H/flags/main-red-example-org-demo-os"; MAIN_RED=""
    jobsjson "$FX/jobs.900.json" "$HEAD" 2 "unit|Run tests"
    redtick > "$FX/out"; out=$(cat "$FX/out")
    [ "$(st)" = RED_TWICE ] && [ "$(nre)" = 0 ] && ok || bad "E14 a run at attempt 2 gets no excused rerun, got '$out', reruns $(nre)"
    grep -q "RED_TWICE cause=main-red on aaaaaaaa: no failed run may be re-run (BH-10008)" "$MC_LOG" && ok || bad "E14 the log names BH-10008, log: $(tail -3 "$MC_LOG")"
    [ "$(nex)" = 0 ] && ok || bad "E14 nothing re-run spends no excuse, got $(nex)"

    # E15 the crg_check hint table (bin/lib/mc/rerun-gate.sh).
    reset
    crgrc() { local rc; crg_check "$SLUG" "$1" "$2" test-hint ${3:+"$3"} >/dev/null 2>&1; rc=$?; printf '%s/%s' "$rc" "$CRG_CLASS"; }
    jobsjson "$FX/jobs.701.json" "$HEAD" 1 "unit|Run tests"
    [ "$(crgrc 701 "$HEAD" main-red:CI)" = 0/main-red ] && ok || bad "E15a main-red:CI on a deterministic run at attempt 1 is allowed, got $(crgrc 701 "$HEAD" main-red:CI)"
    jobsjson "$FX/jobs.702.json" "$HEAD" 2 "unit|Run tests"
    [ "$(crgrc 702 "$HEAD" main-red:CI)" = 1/once ] && ok || bad "E15b attempt 2 is refused once"
    jobsjson "$FX/jobs.703.json" "$HEAD" 1 "unit|Unpack the build"
    [ "$(crgrc 703 "$HEAD" main-red:CI)" = 1/artifact ] && ok || bad "E15c an artifact red is refused"
    jobsjson "$FX/jobs.704.json" "$H0" 1 "unit|Run tests"
    [ "$(crgrc 704 "$HEAD" main-red:CI)" = 1/other-head ] && ok || bad "E15d another head is refused"
    jobsjson "$FX/jobs.705.json" "$HEAD" 1 "unit|Run tests"
    [ "$(crgrc 705 "$HEAD" main-red)" = 1/deterministic ] && ok || bad "E15e 'main-red' with no ':' is no override, got $(crgrc 705 "$HEAD" main-red)"
    [ "$(crgrc 705 "$HEAD" main-red:)" = 1/deterministic ] && ok || bad "E15f 'main-red:' with no workflow is no override"
    [ "$(crgrc 705 "$HEAD")" = 1/deterministic ] && ok || bad "E15g no hint: deterministic refused as before"
    [ "$(crgrc 701 "$HEAD" main-red:CI)" = 1/once ] && ok || bad "E15h the second ask for an allowed run is refused (one claim per run and head)"
    grep -q "allowed repo=$SLUG run=701 .*class=main-red attempt=1: main failed the same job (CI) at that time" "$CRGLOG" && ok || bad "E15 the record reason names the workflow, got '$(grep 'run=701' "$CRGLOG")'"

    # E16 another ticket's kind on the same (key, head) is not an excuse.
    reset; mc_attempt_put "rvblock $KEY $HEAD"; mc_attempt_put "parkcigreen $KEY $HEAD"
    [ "$(nex)" = 0 ] && ok || bad "E16 rvblock and parkcigreen lines are not counted as excuses"

    [ -s "$FX/gh97" ] && bad "A a call left the fixture map: $(head -3 "$FX/gh97")" || ok
    printf '%s %s\n' "$PASS" "$FAIL" > "$A/result"
  )
  [ -s "$A/result" ] || { bad "A part_a in $A did not finish"; return 1; }
}

run_a() { # run_a <tree> <num> — part_a in a subshell; prints its "pass fail"
  ( PASS=0; FAIL=0; part_a "$1" "$2"; printf '%s %s\n' "$PASS" "$FAIL" > "$1.sum" ) > "$1.out" 2>&1
}
mkdir -p "$T/a1" "$T/a2" "$T/a3"
run_a "$T/a1" 11
cat "$T/a1.out"
read -r p1 f1 < "$T/a1/result" 2>/dev/null || { p1=0; f1=1; }
read -r _sp sf < "$T/a1.sum" 2>/dev/null || sf=1
PASS=$(( PASS + p1 )); FAIL=$(( FAIL + f1 + sf ))
# E17 two trees at once.
run_a "$T/a2" 21 & PA=$!
run_a "$T/a3" 22 & PB=$!
wait "$PA"; wait "$PB"
for x in a2 a3; do
  read -r p f < "$T/$x/result" 2>/dev/null || { p=0; f=1; }
  [ "$f" = 0 ] && [ "$p" -gt 0 ] && ok || { bad "E17 the parallel run in $x failed ($p passed, $f failed)"; cat "$T/$x.out"; }
done

# ============================================================================
# PART B. bin/merge-conductor.sh whole: a PR at rung 2 with main red.
# ============================================================================
part_b() {
  # shellcheck source=tests/lib/gh-list-bridge.sh
  . "$DIR/tests/lib/gh-list-bridge.sh" || { bad "B0 gh-list-bridge did not load"; return; }
  # shellcheck source=tests/lib/verdict-fixture.sh
  . "$DIR/tests/lib/verdict-fixture.sh" || { bad "B0 verdict-fixture did not load"; return; }
  vpf_export || { bad "B0 vpf_export failed"; return; }
  local B="$T/b" SLUG=example-org/demo-os NUM=31 H1 K MCD ROWS MCLOG REC U
  H1=$(printf 'c%.0s' $(seq 40)); K="$SLUG#$NUM"; U="https://github.com/$SLUG/pull"
  mkdir -p "$B/h/bin/lib" "$B/h/logs" "$B/h/state" "$B/h/flags" "$B/h/locks" "$B/h/builds" "$B/h/env" "$B/h/tmp" "$B/fakebin" "$B/repos"
  cat > "$B/h/bin/lib/ticket-ownership.sh" <<'EOF'
to_lane_hold() { return 1; }
to_lane_lead_fence() { TO_LEAD_CLEARED=0; return 1; }
to_lead_merge_hold() { return 1; }
EOF
  : > "$B/h/bin/lib/pr-snapshot.sh"
  scratch_install_closure bin/merge-conductor.sh "$B/h" >/dev/null || { bad "B0 closure install failed"; return; }
  scratch_install_closure bin/jobs-client.sh "$B/h" >/dev/null || { bad "B0 closure install failed"; return; }
  # The closure installer does not follow the driver's fragment glob: the
  # fragment under test (and its lib) ride in on their own closure.
  scratch_install_closure "$FRAG" "$B/h" >/dev/null || { bad "B0 fragment closure install failed"; return; }
  scratch_rm "$B/h/bin/lib/gh-limit-logger.sh"
  cp "$DIR/bin/fleet-conf.sh" "$B/h/bin/" || { bad "B0 fleet-conf copy"; return; }
  cp "$DIR/tests/lib/rest-emit.sh" "$B/fakebin/restpr" && chmod +x "$B/fakebin/restpr" || { bad "B0 restpr"; return; }
  local s
  for s in agent-call beat deploy-request pre-arm-guards codegraph-ensure; do printf '#!/bin/bash\nexit 0\n' > "$B/h/bin/$s.sh"; chmod +x "$B/h/bin/$s.sh"; done
  printf '#!/bin/bash\necho "[lane-alert] $*" >> "%s/h/logs/ALERTS.log"\n' "$B" > "$B/h/bin/lane-alert.sh"; chmod +x "$B/h/bin/lane-alert.sh"
  printf 'demo %s - - 2 box-demo\n' "$SLUG" > "$B/h/fleet.conf"
  : > "$B/h/env/global.env"
  REC="$B/h/builds/pool-demo-BH-31-202610050001"; mkdir -p "$REC"
  MCD="$B/h/state/merge-conductor"; ROWS="$MCD/pr-state.tsv"; MCLOG="$B/h/logs/merge-conductor.log"
  cat > "$B/fakebin/gh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$B/gh-calls"
case "\$*" in
  *"auth token"*) echo faketoken-fixture ;;
  *"api rate_limit"*) echo '{"resources":{"core":{"remaining":5000,"limit":5000,"reset":2000000000},"graphql":{"remaining":5000,"limit":5000,"reset":2000000000}}}' ;;
  "run rerun "*) printf '%s\n' "\$*" >> "$B/reruns" ;;
  *"select(.conclusion"*) printf '900|.github/workflows/ci.yml|CI|$H1\n' ;;
  *"actions/runs?head_sha=$H1"*) restpr --runs 'completed|failure|900|CI' ;;
  *"actions/runs/900/jobs"*) echo unit ;;
  "run view 900 "*) printf '2026-10-20T00:00:00Z    \xc3\x97 auth > rejects an expired token 3ms\n' ;;
  *"contents/.mergify.yml"*) restpr --raw 404 '{"message":"Not Found"}' ;;
  *"api -i -X GET repos/"*"/issues/"*"/comments"*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/"*"/pulls -f state="*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/"*"/pulls/"*"/files"*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/$SLUG/pulls/$NUM"*) restpr OPEN "$H1" ticket/bh-31 main "" MERGEABLE CLEAN operator "" "Closes #31" ;;
  *"pr list -R $SLUG --state open"*)
    printf '[{"number":$NUM,"url":"$U/$NUM","headRefOid":"$H1","headRefName":"ticket/bh-31","baseRefName":"main","isDraft":false,"mergeStateStatus":"CLEAN","mergeable":"MERGEABLE","state":"OPEN","isInMergeQueue":false,"labels":[]}]\n' ;;
  *"pr list"*) echo "[]" ;;
  *"pr merge"*|*"pr comment"*|*"issue close"*|*"pr close"*) printf '%s\n' "\$*" >> "$B/gh-writes" ;;
esac
exit 0
EOF
  chmod +x "$B/fakebin/gh"
  cat > "$B/fakebin/curl" <<'EOF'
#!/bin/bash
URL="${!#}"; M=GET
while [ $# -gt 0 ]; do case "$1" in -X) M="$2"; shift 2 ;; *) shift ;; esac; done
case "$M $URL" in
  "PUT "*) printf '{"ok":true}\n200\n' ;;
  "GET "*/api/verdicts\?*) printf '{"standing":null}\n200\n' ;;
  *) printf '{"error":"not found"}\n404\n' ;;
esac
EOF
  chmod +x "$B/fakebin/curl"
  breset() {
    rm -f "$B/tick.err" "$B/reruns" "$B/gh-writes"; : > "$B/gh-calls"
    scratch_rm "$MCD"; scratch_rm "$B/h/tmp/conductor"; rm -f "$B/h/logs/"*.log
    mkdir -p "$MCD"; : > "$ROWS"
    echo "PR_CREATED $U/$NUM" > "$REC/RESULT"; printf 'findings\nTIER: 2\nVERDICT: APPROVE\n' > "$REC/review.md"
    echo "$H1" > "$REC/reviewed-sha"; : > "$REC/pipeline.log"
    touch "$B/h/flags/merge-conductor-actions"
    printf 'sha=%s\nworkflow=CI\njob=unit\n' "$(printf '0%.0s' $(seq 40))" > "$B/h/flags/main-red-example-org-demo-os"
    # Rung 2: the ladder's one rerun of this head was dispatched 10 min ago.
    echo "red $K $H1" >> "$MCD/attempts.txt"
    echo "cirerun $K $H1 $(( $(date -u +%s) - 600 ))" >> "$MCD/attempts.txt"
  }
  btick() {
    ( cd "$B" && env -u GH_TOKEN -u GITHUB_TOKEN PATH="$B/fakebin:$PATH" HARNESS="$B/h" HARNESS_SECRET=x FLEET_CONF="$B/h/fleet.conf" \
      MC_REPOS="$B/repos" MC_MERGE_BUDGET=5 MC_MAIN_RED_DETECT=0 MC_DETACHED_REBASE=0 PR_DEP_GATE_TICKET=0 MC_FIX_NOW_ON=0 MC_MAIN_RED_TEST_PATHS="tests/*" MC_MAIN_RED_LABEL=fix-main-red "$@" \
      bash "$B/h/bin/merge-conductor.sh" >/dev/null 2>"$B/tick.err" ) \
      || { echo "tick rc=$? stderr:"; tail -5 "$B/tick.err"; }
  }
  bstate() { awk -F'\t' -v k="$K" '$1==k {print $2}' "$ROWS"; }

  # B1 main red, rung 2: held WAIT_CI with the main-red reason, never RED_TWICE.
  breset; btick
  [ "$(bstate)" = WAIT_CI ] && ok || bad "B1 a main-red head at rung 2 must stay WAIT_CI, got '$(bstate)' (log: $(grep -F "$K" "$MCLOG" 2>/dev/null | tail -4))"
  grep -q "$K .*-> RED_TWICE" "$MCLOG" 2>/dev/null && bad "B1 no '-> RED_TWICE' transition for a main-red cause" || ok
  grep -qF "main is red (flags/main-red-example-org-demo-os)" "$ROWS" && ok || bad "B1 the row's reason names the main-red flag, rows: $(cat "$ROWS")"
  [ ! -s "$B/reruns" ] && ok || bad "B1 no rerun while main is red: $(cat "$B/reruns")"
  grep -q "^mainredseen $K $H1 ci$" "$MCD/attempts.txt" && ok || bad "B1 the sighting is written by the call site, attempts: $(cat "$MCD/attempts.txt")"
  # B2 the knob off: the old ladder, RED_TWICE at rung 2.
  breset; btick MC_RED_EXCUSE_MAX=0
  [ "$(bstate)" = RED_TWICE ] && ok || bad "B2 MC_RED_EXCUSE_MAX=0 must be RED_TWICE at rung 2, got '$(bstate)' (log: $(grep -F "$K" "$MCLOG" 2>/dev/null | tail -4))"
  [ ! -s "$B/gh-writes" ] && ok || bad "B no merge/comment/close write: $(cat "$B/gh-writes")"
}
part_b

echo "red-excuse: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
