#!/bin/bash
# tests/drain-doctor-mainred.bh-11225-test.sh — BH-11225 slice 4: main-red
# within one drain-doctor run. Two PRs (or two red batch records) fail or are
# held on the SAME suite, and the selection-gate baseline store (the
# conductor's main-red probe) says that suite is red on the main head: ONE
# critical alert and ONE fix-main-red hotfix issue that name the suite, the
# failing line and the first red / newest green main heads; once per (suite,
# main head) through the once-ledger.
#
#   M1  two PRs red on tests/g1-test.sh, red on main: one critical alert, one
#       issue (title, labels, first red head, newest green head, failing line
#       from the builder base run), ledger row `filed`
#   M2  a second run on the same main head: no new alert, no new issue
#   M3  a suite red on two PRs but green on main: nothing
#   M4  one PR only (under DRAIN_DOCTOR_MAIN_RED_MIN_PRS): nothing
#   M5  two red merge-queue batch records on one suite, red on main: one issue
#   M6  DRAIN_DOCTOR_MAIN_RED=0: nothing; a ledger that does not answer:
#       nothing filed
#   M7  lines older than the window and PRs of another repo do not count
#   N1  never a pause, a revert or a push: no harness-ctl call, no gh_rest call
#
# Everything outside the repo is a fake: the once-ledger, lane-alert.sh,
# tracker_create and gh_rest. 0 network.
# determinism: ok-file every time is DRAIN_DOCTOR_NOW (a fixed epoch) or a
# value made from it.
# Run: bash tests/drain-doctor-mainred.bh-11225-test.sh (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: drain-doctor-mainred: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

H="$T/h"; FX="$T/fx"
mkdir -p "$H/bin" "$H/logs" "$H/flags" "$H/state/merge-conductor" "$FX" || exit 1
export DD_FX="$FX"
stub() { printf '#!/bin/bash\n%s\n' "$2" > "$H/bin/$1"; chmod +x "$H/bin/$1"; }
stub lane-alert.sh "printf '%s\n' \"\$*\" >> \"$FX/alerts\""
stub harness-ctl.sh "printf '%s\n' \"\$*\" >> \"$FX/ctl\""
stub fleet-conf.sh 'case "$1" in --projects) printf "demo\n" ;; demo) echo example-org/demo ;; esac'

job_ledger_get() { [ -f "$DD_FX/down" ] && return 1; grep -q "^$1|$2|" "$DD_FX/ledger" 2>/dev/null || return 2; printf "x"; }
job_ledger_claim() { # kind key status stale terminal
  [ -f "$DD_FX/down" ] && return 1
  local cur; cur=$(grep "^$1|$2|" "$DD_FX/ledger" 2>/dev/null | tail -n 1 | cut -d'|' -f3)
  if [ -n "$cur" ]; then case ",$5," in *",$cur,"*) printf '%s' "$cur"; return 3 ;; esac; [ "$cur" = "$3" ] && { printf '%s' "$cur"; return 3; }; fi
  printf '%s|%s|%s\n' "$1" "$2" "$3" >> "$DD_FX/ledger"; printf '%s' "$3"; return 0; }
job_ledger_put() { [ -f "$DD_FX/down" ] && return 1; printf '%s|%s|%s|%s\n' "$1" "$2" "$3" "${4:-}" >> "$DD_FX/ledger"; }
tracker_create() { # payload out
  [ -f "$DD_FX/trkfail" ] && return 1
  local n; n=$(( $(wc -l < "$DD_FX/issues" 2>/dev/null || echo 0) + 1 ))
  jq -c --arg s "$TRK_SLUG" '. + {slug: $s}' "$1" >> "$DD_FX/issues"
  printf '{"number": %s, "html_url": "https://github.com/%s/issues/%s"}' "$((900 + n))" "$TRK_SLUG" "$((900 + n))" > "$2"; }
gh_rest() { printf '%s\n' "$*" >> "$DD_FX/gh"; return 44; }
trk_gh_comments_since() { echo '[]'; }
gh_auth_for() { return 0; }
gh_auth_reset() { return 0; }
export -f job_ledger_get job_ledger_claim job_ledger_put tracker_create gh_rest trk_gh_comments_since gh_auth_for gh_auth_reset

NOW=1796119200            # 2026-12-01T10:00:00Z
MLOG="$H/logs/merge-conductor.log"
DL="$H/logs/drain-doctor.log"
BD="$H/state/selection-gate/baseline"
RUNS="$H/state/ci-batch-red/runs"
iso() { date -u -d "@$1" '+%Y-%m-%d %H:%M:%SZ' 2>/dev/null || date -u -r "$1" '+%Y-%m-%d %H:%M:%SZ'; }
isot() { date -u -d "@$1" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -r "$1" '+%Y-%m-%dT%H:%M:%SZ'; }
G0=1111111111111111111111111111111111111111   # oldest: green
R1=2222222222222222222222222222222222222222   # first red
R2=3333333333333333333333333333333333333333   # the main head: red
S1=tests/g1-test.sh; S2=tests/g2-test.sh
prime() { # prime <sha> <age-min> <suite>=<v>...
  local sha="$1" age="$2" kv; shift 2
  mkdir -p "$BD/$sha"; printf 'primed %s suites=%s red=0 green=0 unknown=0\n' "$(isot $((NOW - age * 60)))" "$#" > "$BD/$sha/.primed"
  for kv in "$@"; do printf '%s\n' "${kv#*=}" > "$BD/$sha/$(printf '%s' "${kv%%=*}" | tr / _)"; done
}
mline() { printf '%s %s\n' "$(iso $((NOW - $1 * 60)))" "$2"; }
reset() {
  local d; for d in "$BD" "$RUNS" "$H/builds"; do [ ! -e "$d" ] || scratch_rm "$d"; done
  rm -f "$FX/down" "$FX/trkfail" "$DL"
  : > "$FX/alerts"; : > "$FX/ledger"; : > "$FX/issues"; : > "$FX/ctl"; : > "$FX/gh"; : > "$MLOG"
  prime "$G0" 300 "$S1=green" "$S2=green"
  prime "$R1" 180 "$S1=red" "$S2=green"
  prime "$R2" 60 "$S1=red" "$S2=green"
  mkdir -p "$H/builds/pool-demo-1/selection-gate"
  printf '===== %s (rc 0) =====\nPASS\n===== %s (rc 1) =====\n  ok 1 setup\n  FAIL: g1: G1 project literal in bin/x.sh\n=====\n' "$S2" "$S1" \
    > "$H/builds/pool-demo-1/selection-gate/baseline-run.txt"
}
doctor() { # doctor [VAR=value ...]
  env HARNESS="$H" HARNESS_TEST_SANDBOX=1 HARNESS_REPO=example-org/demo DRAIN_DOCTOR_NOW="$NOW" \
    DRAIN_DOCTOR_SETTINGS_CHECK=0 DRAIN_DOCTOR_START_TESTHOST=0 "$@" \
    bash "$DIR/bin/drain-doctor.sh" >/dev/null 2>"$T/doctor.err" || echo "doctor rc=$? $(cat "$T/doctor.err")"
}
cnt() { local n; n=$(grep -c -- "$1" "$2" 2>/dev/null); printf '%s' "${n:-0}"; }
two_prs() { # two_prs <suite>
  { mline 30 "example-org/demo#501 PREQUEUE_RED on 4b1d2e30: $1 fail merged onto main ${R2:0:12} — not enqueued"
    mline 20 "MAIN_RED_SUITE_HOLD example-org/demo#502 9c9c9c9c9c9c main=${R2:0:12} suites=tests/other-test.sh,$1"; } >> "$MLOG"
}

# --- M1 ---------------------------------------------------------------------
reset; two_prs "$S1"
doctor
A=$(grep -- "--id drain-doctor-main-red-" "$FX/alerts")
[ "$(cnt "--id drain-doctor-main-red-" "$FX/alerts")" = 1 ] && ok || bad "M1 one main-red alert (got: $(cat "$FX/alerts"))"
[[ "$A" == *"--severity critical"* ]] && ok || bad "M1 the alert is critical, not the digest ($A)"
[[ "$A" == *"$S1"* && "$A" == *"${R2:0:12}"* ]] && ok || bad "M1 the alert names the suite and the main head ($A)"
[[ "$A" == *"FAIL: g1: G1 project literal in bin/x.sh"* ]] && ok || bad "M1 the alert names the failing line ($A)"
[[ "$A" == *"first recorded red main head ${R1:0:12}"* && "$A" == *"newest recorded green main head ${G0:0:12}"* ]] && ok || bad "M1 the alert names the first red and newest green main heads ($A)"
[ "$(wc -l < "$FX/issues")" -eq 1 ] && ok || bad "M1 one issue (got $(wc -l < "$FX/issues"))"
I=$(head -n 1 "$FX/issues")
[ "$(jq -r .slug <<<"$I")" = example-org/demo ] && ok || bad "M1 the issue is on HARNESS_REPO ($I)"
[[ "$(jq -r .title <<<"$I")" == "fix-main-red: $S1 fails on main ${R2:0:12}" ]] && ok || bad "M1 the title names the suite and the head ($(jq -r .title <<<"$I"))"
[ "$(jq -r '.labels | join(",")' <<<"$I")" = "ai-build,hotfix,fix-main-red" ] && ok || bad "M1 the labels ($(jq -c .labels <<<"$I"))"
B=$(jq -r .body <<<"$I")
[[ "$B" == *"first recorded red main head ${R1:0:12}"* && "$B" == *"FAIL: g1: G1"* && "$B" == *"example-org/demo#501"* && "$B" == *"example-org/demo#502"* ]] && ok || bad "M1 the body carries the evidence ($B)"
grep -qxF "drain_doctor_main_red|$S1 ${R2:0:12}|filed|https://github.com/example-org/demo/issues/901" "$FX/ledger" && ok || bad "M1 the ledger row is filed with the URL ($(cat "$FX/ledger"))"
grep -q "mainred $S1 prs=2 drafts=0 main=${R2:0:12} on_main=red first_red=${R1:0:12} newest_green=${G0:0:12} esc=sent" "$DL" && ok || bad "M1 the mainred log line ($(grep mainred "$DL"))"
# --- M2 ---------------------------------------------------------------------
doctor
[ "$(cnt "--id drain-doctor-main-red-" "$FX/alerts")" = 1 ] && [ "$(wc -l < "$FX/issues")" -eq 1 ] && ok || bad "M2 a second run does not re-alert or re-file ($(wc -l < "$FX/issues") issues)"
grep -q "mainred $S1 .*esc=already" "$DL" && ok || bad "M2 the second run logs already ($(grep mainred "$DL" | tail -n 1))"
# --- N1 ---------------------------------------------------------------------
[ ! -s "$FX/ctl" ] && [ ! -s "$FX/gh" ] && ok || bad "N1 no settings write, pause, revert or push ($(cat "$FX/ctl" "$FX/gh"))"
# --- M3 ---------------------------------------------------------------------
reset; two_prs "$S2"
doctor
[ ! -s "$FX/alerts" ] && [ ! -s "$FX/issues" ] && ok || bad "M3 a suite green on main: nothing ($(cat "$FX/alerts"))"
grep -q "mainred $S2 prs=2 .*on_main=green .*esc=none" "$DL" && ok || bad "M3 the log says green on main ($(grep mainred "$DL"))"
# --- M4 ---------------------------------------------------------------------
reset
mline 30 "example-org/demo#501 PREQUEUE_RED on 4b1d2e30: $S1 fail merged onto main ${R2:0:12}" > "$MLOG"
mline 25 "example-org/demo#501 PREQUEUE_RED on 4b1d2e30: $S1 fail merged onto main ${R2:0:12}" >> "$MLOG"
doctor
[ ! -s "$FX/alerts" ] && [ ! -s "$FX/issues" ] && ok || bad "M4 one PR (twice) is under the minimum: nothing"
# --- M5 ---------------------------------------------------------------------
reset
mkdir -p "$RUNS"
for id in 7001 7002; do
  printf 'run %s attempt 1 created %s concl red tree abc prs 501\nran\t%s\nfail\t%s\t1\n' "$id" "$((NOW - 1800))" "$S1" "$S1" > "$RUNS/$id"
done
printf 'run 7003 attempt 1 created %s concl green tree def prs 503\nran\t%s\n' "$((NOW - 1800))" "$S1" > "$RUNS/7003"
doctor
[ "$(wc -l < "$FX/issues")" -eq 1 ] && ok || bad "M5 two red batches on one suite red on main: one issue ($(wc -l < "$FX/issues"))"
grep -q "mainred $S1 prs=0 drafts=2 .*esc=sent" "$DL" && ok || bad "M5 the log counts two drafts ($(grep mainred "$DL"))"
# --- M6 ---------------------------------------------------------------------
reset; two_prs "$S1"
doctor DRAIN_DOCTOR_MAIN_RED=0
[ ! -s "$FX/alerts" ] && [ ! -s "$FX/issues" ] && ok || bad "M6 the knob at 0: nothing"
grep -q "mainred=off" "$DL" && ok || bad "M6 the run line says mainred=off"
touch "$FX/down"; doctor
[ ! -s "$FX/issues" ] && [ ! -s "$FX/alerts" ] && ok || bad "M6 a ledger that does not answer: nothing sent"
grep -q "mainred $S1 .*esc=ledger-down" "$DL" && ok || bad "M6 ledger-down is logged ($(grep mainred "$DL"))"
# A failed create leaves the claim `filing`: the next run inside the hour files nothing.
rm -f "$FX/down"; : > "$FX/ledger"; touch "$FX/trkfail"; doctor
grep -q "mainred $S1 .*esc=file-failed" "$DL" && ok || bad "M6 a failed create is logged ($(grep mainred "$DL" | tail -n 1))"
# --- M7 ---------------------------------------------------------------------
reset
{ mline 600 "example-org/demo#501 PREQUEUE_RED on 4b1d2e30: $S1 fail merged onto main ${R2:0:12}"
  mline 30 "example-org/demo#502 PREQUEUE_RED on 4b1d2e30: $S1 fail merged onto main ${R2:0:12}"
  mline 20 "example-org/other#7 PREQUEUE_RED on 4b1d2e30: $S1 fail merged onto main ${R2:0:12}"; } > "$MLOG"
doctor
[ ! -s "$FX/issues" ] && ok || bad "M7 a line past the window and another repo's PR do not count"

echo "drain-doctor-mainred: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
