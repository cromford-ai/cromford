#!/bin/bash
# tests/drain-doctor.bh-11225-test.sh — BH-11225 slice 1: the drain doctor
# detects stalled PRs from the conductor rows and log, sends ONE escalation per
# PR per UTC day, sends one daily table, and folds the conductor's per-state
# STUCK page into that table while DRAIN_DOCTOR_COLLAPSE is 1.
#
#   A1-A3  a PR held in prequeue-timeout for 3 conductor ticks: one classified
#          row, one escalation; two more runs that day send none; the next UTC
#          day sends one more
#   B1-B3  an owner question older than the threshold: one owner-question
#          escalation with the recommended answer; a person's later reply or a
#          question younger than the threshold is not one
#   C1-C4  not stalled (inside the threshold), no lead verdict, MERGED, or no
#          conductor line in the log tail (a PR the conductor no longer ticks):
#          no row
#   D1-D3  the daily table: one per UTC day with collapse on, none before the
#          table hour, none with DRAIN_DOCTOR_COLLAPSE=0
#   E1-E4  mc_stuck_check (the REAL bin/lib/mc/classify.sh): collapse on = 0
#          STUCK alert lines and one fold line; collapse 0, the doctor switched
#          off, or no doctor installed = the STUCK page as before; E5 the
#          conductor fragment not loaded = the STUCK page as before
#   F1-F2  DRAIN_DOCTOR_GH_READS_MAX=0: 0 GitHub reads, the log cause still
#          escalates; the kill switch stops the run
#
# Everything outside the repo is a fake: the once-ledger (job_ledger_get and
# job_ledger_claim over a file), gh_rest, the tracker read and lane-alert.sh.
# 0 network. Run: bash tests/drain-doctor.bh-11225-test.sh (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: drain-doctor: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

H="$T/h"; FX="$T/fx"
mkdir -p "$H/bin" "$H/logs" "$H/flags" "$H/state/merge-conductor" "$FX" || exit 1
cat > "$H/bin/lane-alert.sh" <<STUB
#!/bin/bash
printf '%s\n' "\$*" >> "$T/alerts.txt"
STUB
chmod +x "$H/bin/lane-alert.sh"
: > "$T/alerts.txt"; : > "$FX/ledger"; : > "$FX/gh.calls"
export DD_FX="$FX"

# The fakes, exported so the driver (a child bash) sees them and does not
# source the real libs (it sources each only when its function is missing).
job_ledger_get() { grep -qxF "$1|$2" "$DD_FX/ledger" 2>/dev/null || return 2; printf "escalated"; }
job_ledger_claim() { grep -qxF "$1|$2" "$DD_FX/ledger" 2>/dev/null && return 3; printf '%s|%s\n' "$1" "$2" >> "$DD_FX/ledger"; printf '%s' "$3"; return 0; }
gh_rest() { printf 'gh_rest %s\n' "$2" >> "$DD_FX/gh.calls"; local n="${2##*/}"; [ -r "$DD_FX/pr-$n.json" ] || return 44; cat "$DD_FX/pr-$n.json"; }
trk_gh_comments_since() { printf 'comments %s %s\n' "$TRK_SLUG" "$1" >> "$DD_FX/gh.calls"; if [ -r "$DD_FX/c-$1.json" ]; then cat "$DD_FX/c-$1.json"; else echo '[]'; fi; }
gh_auth_for() { return 1; }
gh_auth_reset() { return 0; }
export -f job_ledger_get job_ledger_claim gh_rest trk_gh_comments_since gh_auth_for gh_auth_reset

NOW=1796119200            # 2026-12-01T10:00:00Z
ROWS="$H/state/merge-conductor/pr-state.tsv"
MLOG="$H/logs/merge-conductor.log"
iso() { date -u -d "@$1" '+%Y-%m-%d %H:%M:%SZ'; }
SHA=4b1d2e30bd1d2e30bd1d2e30bd1d2e30bd1d2e30
row() { printf '%s\t%s\t%s\t%s\t%s\t-\t%s\t%s\n' "$1" "$2" "$3" "$SHA" "$4" "$5" "https://github.com/${1%#*}/pull/${1##*#}"; }
doctor() { # doctor <now> [VAR=value ...]
  local n="$1"; shift
  env HARNESS="$H" HARNESS_TEST_SANDBOX=1 DRAIN_DOCTOR_NOW="$n" "$@" bash "$DIR/bin/drain-doctor.sh" >/dev/null 2>"$T/doctor.err" || echo "doctor rc=$? $(cat "$T/doctor.err")"
}
esc_n() { local n; n=$(grep -c -- "--id drain-doctor-example-org_demo_$1-" "$T/alerts.txt"); printf '%s' "$n"; }

# ---------------------------------------------------------------------------
# A — prequeue-timeout held for 3 ticks.
# ---------------------------------------------------------------------------
S101=$((NOW - 3 * 3600))
{
  row "example-org/demo#101" READY "$S101" "$SHA" "clean, approved, checks green"
  row "example-org/demo#102" WAIT_CI "$((NOW - 1800))" "$SHA" "checks pending"
  row "example-org/demo#103" WAIT_CI "$((NOW - 9 * 3600))" "-" "checks pending"
  row "example-org/demo#104" MERGED "$((NOW - 9 * 3600))" "$SHA" "merged"
  row "example-org/demo#105" HEAD_MOVED "$((NOW - 40 * 86400))" "$SHA" "reviewed 4b1d2e30 head 0bd1d2e3"
} > "$ROWS"
{
  echo "$(iso $((S101 - 600))) example-org/demo#101 PREQUEUE_RED on 4b1d2e30: tests/old-test.sh"
  for i in 1 2 3; do
    echo "$(iso $((S101 + i * 1200))) example-org/demo#101 PREQUEUE_CALL call=resolve took=1.2s rc=0"
    echo "$(iso $((S101 + i * 1200 + 5))) example-org/demo#101 PREQUEUE_CALL_TIMEOUT call=resolve/impact-reuse budget=180s head=4b1d2e30"
    echo "$(iso $((S101 + i * 1200 + 6))) example-org/demo#101 STUCK 90m in READY on 4b1d2e30, past its 20m TTL — waiting on BLOCKED_HUMAN queue-ejected"
  done
} > "$MLOG"
echo '{"head":{"ref":"ticket/demo-101"}}' > "$FX/pr-101.json"

doctor "$NOW"
DL="$H/logs/drain-doctor.log"
# C — rows that are not stalled PRs with a lead verdict (the first run only:
# #102 crosses the 120m threshold on later runs, as it should).
for k in 102 103 104 105; do
  grep -q "row example-org/demo#$k " "$DL" && bad "C #$k has no row" || ok
done
grep -q "run status=ok stuck=1 unticked=1 " "$DL" && ok || bad "C4 a row with no conductor line in the tail is unticked, not stuck: $(grep ' run ' "$DL" | tail -1)"
n=$(grep -c "row example-org/demo#101 " "$DL"); [ "$n" = 1 ] && ok || bad "A1 one classified row for #101 (got $n)"
grep -q "row example-org/demo#101 state=READY hours=3.0 cause=prequeue-timeout esc=sent" "$DL" && ok || bad "A1 #101 is prequeue-timeout, sent: $(grep 'row example-org/demo#101' "$DL")"
[ "$(esc_n 101)" = 1 ] && ok || bad "A1 one escalation for #101 (got $(esc_n 101))"
L=$(grep -- "--id drain-doctor-example-org_demo_101-" "$T/alerts.txt" | head -1)
[[ "$L" == *"--severity warn"* && "$L" == *"cause prequeue-timeout"* && "$L" == *"PREQUEUE_CALL_TIMEOUT call=resolve/impact-reuse"* && "$L" == *"Recommended next step:"* && "$L" == *"Default if no reply:"* ]] \
  && ok || bad "A1 the escalation names cause, evidence, next step and default (got: $L)"
doctor $((NOW + 3600)); doctor $((NOW + 7200))
[ "$(esc_n 101)" = 1 ] && ok || bad "A2 three runs on one UTC day: still one escalation (got $(esc_n 101))"
doctor $((NOW + 86400))
[ "$(esc_n 101)" = 2 ] && ok || bad "A3 the next UTC day: one more escalation (got $(esc_n 101))"


# ---------------------------------------------------------------------------
# D — the daily table.
# ---------------------------------------------------------------------------
n=$(grep -c -- "--id drain-doctor-table-20261201" "$T/alerts.txt"); [ "$n" = 1 ] && ok || bad "D1 one table on 12-01 after 3 runs (got $n)"
L=$(grep -- "--id drain-doctor-table-20261201" "$T/alerts.txt")
[[ "$L" == *"example-org/demo#101 / READY / 3.0h / prequeue-timeout / "* ]] && ok || bad "D1 the table row: PR, state, hours, cause, last action (got: $L)"
: > "$T/alerts.txt"; : > "$FX/ledger"
doctor 1796108400   # 2026-12-01T07:00:00Z, before the table hour 8
n=$(grep -c -- "--id drain-doctor-table-" "$T/alerts.txt"); [ "$n" = 0 ] && ok || bad "D2 no table before DRAIN_DOCTOR_TABLE_HOUR (got $n)"
: > "$T/alerts.txt"; : > "$FX/ledger"
doctor "$NOW" DRAIN_DOCTOR_COLLAPSE=0
n=$(grep -c -- "--id drain-doctor-table-" "$T/alerts.txt"); [ "$n" = 0 ] && ok || bad "D3 no table with DRAIN_DOCTOR_COLLAPSE=0 (got $n)"
[ "$(esc_n 101)" = 1 ] && ok || bad "D3 the escalation still goes out with collapse 0"

# ---------------------------------------------------------------------------
# B — owner question.
# ---------------------------------------------------------------------------
: > "$T/alerts.txt"; : > "$FX/ledger"; : > "$FX/gh.calls"
S2=$((NOW - 5 * 3600))
{
  row "example-org/demo#202" BLOCKED_HUMAN "$S2" "$SHA" "stale-replan: no head or verdict change for 5d"
  row "example-org/demo#203" BLOCKED_HUMAN "$S2" "$SHA" "stale-replan: no head or verdict change for 5d"
  row "example-org/demo#204" BLOCKED_HUMAN "$S2" "$SHA" "stale-replan: no head or verdict change for 5d"
} > "$ROWS"
for k in 202 203 204; do echo "$(iso $((S2 + 60))) example-org/demo#$k -> BLOCKED_HUMAN head=4b1d2e30 reason=stale-replan"; done > "$MLOG"
qbody='We stopped before building this one.\n\n> needs-human: design collision (BH-5791)\n> - Other work changed `conf/a.conf` after this plan base. How do the two designs combine?\n\nRecommended answer: keep main'"'"'s newer conf/a.conf and build only the new part.'
mkq() { jq -n --arg at "$1" --arg b "$(printf '%b' "$qbody")" '[{created_at:"2026-11-29T23:00:00Z",user:{login:"cromford[bot]",type:"Bot"},body:"status"},{created_at:$at,user:{login:"cromford-builders[bot]",type:"Bot"},body:$b}]'; }
echo '{"head":{"ref":"ticket/demo-55"}}' > "$FX/pr-202.json"; mkq "2026-12-01T06:00:00Z" > "$FX/c-55.json"
echo '{"head":{"ref":"ticket/demo-56"}}' > "$FX/pr-203.json"
mkq "2026-12-01T06:00:00Z" | jq '. + [{created_at:"2026-12-01T07:00:00Z",user:{login:"operator",type:"User"},body:"Owner decision: rebuild."}]' > "$FX/c-56.json"
echo '{"head":{"ref":"ticket/demo-57"}}' > "$FX/pr-204.json"; mkq "2026-12-01T09:30:00Z" > "$FX/c-57.json"
doctor "$NOW"
L=$(grep -- "--id drain-doctor-example-org_demo_202-" "$T/alerts.txt")
[ "$(esc_n 202)" = 1 ] && [[ "$L" == *"cause owner-question"* ]] && ok || bad "B1 one owner-question escalation for #202 (got: $L)"
[[ "$L" == *"How do the two designs combine?"* && "$L" == *"Recommended answer: keep main's newer conf/a.conf and build only the new part."* && "$L" == *"Default if no reply:"* ]] \
  && ok || bad "B1 it quotes the question and the recommended answer (got: $L)"
grep -q "row example-org/demo#203 .*cause=owner-question" "$DL" && bad "B2 a person answered after the question: not owner-question" || ok
grep -q "row example-org/demo#204 .*cause=owner-question" "$DL" && bad "B3 a question 30m old is under the 120m threshold" || ok
grep -q "comments example-org/demo 55" "$FX/gh.calls" && ok || bad "B1 the ticket thread is read through the tracker seam"
doctor $((NOW + 600))
[ "$(esc_n 202)" = 1 ] && ok || bad "B1 a second run that day sends nothing more (got $(esc_n 202))"

# ---------------------------------------------------------------------------
# U — the reasons the hub saw as `unknown` (BH-11225 fix: 25 of 36 rows on
# 2026-12-01). Each gets its own class and a recommended next step, and none
# acts (escalation only).
# ---------------------------------------------------------------------------
: > "$T/alerts.txt"; : > "$FX/ledger"
S3=$((NOW - 4 * 3600))
{
  row "example-org/demo#701" BLOCKED_HUMAN "$S3" "$SHA" "stale-replan: no head or verdict change for 5d"
  row "example-org/demo#702" BLOCKED_HUMAN "$S3" "$SHA" "head-not-reapproved"
  row "example-org/demo#703" READY "$S3" "$SHA" "clean"
  row "example-org/demo#704" READY "$S3" "$SHA" "clean"
  row "example-org/demo#705" READY "$S3" "$SHA" "clean"
} > "$ROWS"
{
  echo "$(iso $((S3 + 60))) example-org/demo#701 PARKED stale-replan on 4b1d2e30"
  echo "$(iso $((S3 + 60))) example-org/demo#702 -> BLOCKED_HUMAN head=4b1d2e30 reason=head-not-reapproved"
  echo "$(iso $((S3 + 60))) example-org/demo#703 HOLD block-gate on 4b1d2e30: CHANGES_REQUESTED by a reviewer stands"
  echo "$(iso $((S3 + 60))) example-org/demo#704 READY and HELD by the main-red freeze on 4b1d2e30"
  echo "$(iso $((S3 + 60))) example-org/demo#705 READY why=prequeue-restamp: the restamp rebase waits (slots); asked next tick"
} > "$MLOG"
doctor "$NOW" DRAIN_DOCTOR_GH_READS_MAX=0
for kc in 701:stale-replan 702:head-not-reapproved 703:block-gate 704:main-red 705:prequeue-restamp; do
  k=${kc%%:*}; c=${kc#*:}
  grep -q "row example-org/demo#$k .*cause=$c esc=sent act=- " "$DL" && ok || bad "U1 #$k is $c, escalated, no action: $(grep "row example-org/demo#$k " "$DL")"
  L=$(grep -- "--id drain-doctor-example-org_demo_$k-" "$T/alerts.txt")
  [[ "$L" == *"cause $c"* && "$L" != *"Read the conductor lines for this PR"* ]] && ok || bad "U2 #$k has its own recommended next step (got: $L)"
done
grep -q "row .*cause=unknown" "$DL" && bad "U1 no row is unknown ($(grep 'cause=unknown' "$DL"))" || ok

# ---------------------------------------------------------------------------
# F — GitHub budget 0 and the kill switch.
# ---------------------------------------------------------------------------
: > "$T/alerts.txt"; : > "$FX/ledger"; : > "$FX/gh.calls"
row "example-org/demo#301" READY "$S101" "$SHA" "clean" > "$ROWS"
echo "$(iso $((S101 + 60))) example-org/demo#301 PREQUEUE_RENDER_CLASH hold head=4b1d2e30 with=#300 render=bin/x.sh" > "$MLOG"
doctor "$NOW" DRAIN_DOCTOR_GH_READS_MAX=0
[ ! -s "$FX/gh.calls" ] && ok || bad "F1 0 GitHub reads with DRAIN_DOCTOR_GH_READS_MAX=0 ($(cat "$FX/gh.calls"))"
grep -q -- "--id drain-doctor-example-org_demo_301-.*cause render-clash" "$T/alerts.txt" && ok || bad "F1 the log cause still escalates: render-clash"
: > "$T/alerts.txt"; : > "$FX/ledger"; touch "$H/flags/lane-off-drain-doctor"
doctor "$NOW"
[ ! -s "$T/alerts.txt" ] && ok || bad "F2 the kill switch stops the run"
rm -f "$H/flags/lane-off-drain-doctor"

# ---------------------------------------------------------------------------
# E — the conductor's STUCK page with collapse on and off.
# ---------------------------------------------------------------------------
unset -f gh_rest
# shellcheck source=tests/lib/fixture-harness.sh
. "$DIR/tests/lib/fixture-harness.sh" || exit 1
fx_mc_harness "$DIR" "$T/e" || exit 1
export HARNESS="$T/e/h"
cat > "$HARNESS/bin/lane-alert.sh" <<STUB
#!/bin/bash
printf '%s\n' "\$*" >> "$T/stuck.txt"
STUB
chmod +x "$HARNESS/bin/lane-alert.sh"
# The fixture's copy of the REAL bin/lib/merge-conductor-lib.sh (fx_mc_harness
# copies it and bin/lib/mc/classify.sh), plus the REAL conductor fragment
# bin/merge-conductor.d/bh-11225-drain-doctor-collapse.sh that defines
# mc_stuck_collapsed (the driver sources it; this suite drives the lib alone).
# shellcheck source=/dev/null
. "$HARNESS/bin/lib/merge-conductor-lib.sh"
# shellcheck source=bin/merge-conductor.d/bh-11225-drain-doctor-collapse.sh
. "$DIR/bin/merge-conductor.d/bh-11225-drain-doctor-collapse.sh"
mc_init
CLK=1792999367; SINCE=1792614840
mc_now() { printf '%s\n' "$CLK"; }
KEY="example-org/cromford#7750"; URL="https://github.com/example-org/cromford/pull/7750"
RESET() { : > "$T/stuck.txt"; : > "$MC_LOG"; scratch_rm "$MC_STUCK_DIR"; mkdir -p "$MC_STUCK_DIR"; : > "$MC_ATTEMPTS"; }
stuck() { mc_stuck_check "$KEY" HEAD_MOVED "$SINCE" "$SHA" "$URL" "-" "verdict=APPROVE ci=pending"; }
printf '#!/bin/bash\nexit 0\n' > "$HARNESS/bin/drain-doctor.sh"; chmod +x "$HARNESS/bin/drain-doctor.sh"
# The switch is read through lane_switch; LANE_GATE_DISABLE=1 is its no-row
# hatch, so the fixture's flags/ file decides and no settings read is made.
scratch_install_closure bin/lib/lane-switch.sh "$HARNESS" >/dev/null || exit 1
export LANE_GATE_DISABLE=1

RESET; stuck; rc=$?
n=$(grep -c "STUCK:" "$T/stuck.txt"); [ "$rc" = 0 ] && [ "$n" = 0 ] && ok || bad "E1 collapse on: rc 0 (re-kick still runs) and 0 STUCK alert lines (rc $rc, n $n)"
grep -q "folded into the drain-doctor daily table" "$MC_LOG" && ok || bad "E1 the conductor log says the page was folded"
RESET; DRAIN_DOCTOR_COLLAPSE=0 stuck
n=$(grep -c "STUCK:" "$T/stuck.txt"); [ "$n" = 1 ] && ok || bad "E2 collapse 0: the per-state STUCK alert stays (n $n)"
RESET; touch "$HARNESS/flags/lane-off-drain-doctor"; stuck
n=$(grep -c "STUCK:" "$T/stuck.txt"); [ "$n" = 1 ] && ok || bad "E3 the doctor switched off: the STUCK alert stays (n $n)"
rm -f "$HARNESS/flags/lane-off-drain-doctor"
RESET; rm -f "$HARNESS/bin/drain-doctor.sh"; stuck
n=$(grep -c "STUCK:" "$T/stuck.txt"); [ "$n" = 1 ] && ok || bad "E4 no doctor installed: the STUCK alert stays (n $n)"

touch "$HARNESS/bin/drain-doctor.sh"; chmod +x "$HARNESS/bin/drain-doctor.sh"
RESET; ( unset -f mc_stuck_collapsed; stuck )
n=$(grep -c "STUCK:" "$T/stuck.txt"); [ "$n" = 1 ] && ok || bad "E5 the conductor fragment not loaded: the STUCK alert stays (n $n)"

echo "drain-doctor: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
