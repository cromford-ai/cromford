#!/bin/bash
# tests/no-milestone-park.bh-11583-test.sh — BH-11583 slice 2b: the hub parks a
# key after N capped rounds in a row with no STRONG milestone, and a park ends
# the count so that a person's requeue starts from 1.
#
# Before: a key whose rounds each ended at the stall window with no step
# commit, no completed test file, no plan and no review verdict was offered
# again and again (bounded only by the spawn cap). And after a gate-retry park
# the old rows stayed in the key's cap-sigs file, so the first could-not-run
# after a person's requeue parked at once.
#
#   T   pure tables: pcf_ledger_strong (unknown is never zero), pcf_nm_decide,
#       pcf_park_row, and pcf_decide does not read a marker row.
#   C   the hub, driven through the real bin/fly-pool.sh reap: round 1 offered,
#       round 2 parked (queue row FAILED, one alert, nothing requeued), a strong
#       milestone starts the count again, work is weak, each unknown case is
#       offered, the row values 3 and 0, a gate round is not counted.
#   R   park -> a person requeues -> 1 forward (the gate-retry park and the
#       no-milestone park).
# Run from anywhere: bash tests/no-milestone-park.bh-11583-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v git >/dev/null || { echo "git missing — skipping"; exit 0; }
export HOME="$T/home"; mkdir -p "$HOME"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
PCF="$DIR/bin/lib/pool-cap-forward.sh"
T1=1111111111111111111111111111111111111111
T2=2222222222222222222222222222222222222222
T3=3333333333333333333333333333333333333333
W1=aaaaaaaaaaaaaaaa
has() { grep -qF -- "$2" "$1" 2>/dev/null; }   # has <file> <fixed text>
. "$PCF"

# ══ T: the pure tables ══════════════════════════════════════════════════════
declare -F pcf_nm_decide >/dev/null && declare -F pcf_ledger_strong >/dev/null && declare -F pcf_park_row >/dev/null && ok \
  || { bad "T0: bin/lib/pool-cap-forward.sh has no pcf_nm_decide / pcf_ledger_strong / pcf_park_row (red on main)"; echo "no-milestone-park.bh-11583: PASS=$PASS FAIL=$FAIL"; exit 1; }
# led <file> <kind>... -> a ledger with one row per kind
led() { local f="$1" i=0 k; shift; : > "$f"; for k in "$@"; do i=$((i+1)); printf '%s\texecute\t%s\tvalue %s\n' "$((i * 100))" "$k" "$i" >> "$f"; done; }
: > "$T/t.sigs"
ls1() { pcf_ledger_strong "$1" "$T/t.sigs" | cut -d' ' -f1; }
led "$T/l1" base work work;            [ "$(ls1 "$T/l1")" = 0 ] && ok || bad "T1: base + work rows are 0 strong milestones (work is weak): $(ls1 "$T/l1")"
led "$T/l2" base step work tests plan review; [ "$(ls1 "$T/l2")" = 4 ] && ok || bad "T2: step, tests, plan and review are the strong kinds: $(ls1 "$T/l2")"
[ "$(pcf_ledger_strong "$T/absent" "$T/t.sigs")" = "- -" ] && ok || bad "T3: no ledger file is unknown, not 0"
led "$T/l4" work work;                 [ "$(ls1 "$T/l4")" = - ] && ok || bad "T4: a ledger with no base row is unknown: $(ls1 "$T/l4")"
{ led "$T/l5" base; printf 'not a ledger row\n' >> "$T/l5"; }; [ "$(ls1 "$T/l5")" = - ] && ok || bad "T5: a row that is not the ledger's shape makes it unknown: $(ls1 "$T/l5")"
{ led "$T/l6" base; printf '300\texecute\tinvented\tx\n' >> "$T/l6"; }; [ "$(ls1 "$T/l6")" = - ] && ok || bad "T6: a kind the ledger does not have makes it unknown: $(ls1 "$T/l6")"
: > "$T/l7";                           [ "$(ls1 "$T/l7")" = - ] && ok || bad "T7: an empty ledger is unknown: $(ls1 "$T/l7")"
ID1=$(pcf_ledger_strong "$T/l1" "$T/t.sigs" | cut -d' ' -f2)
printf '1\texecute\t7200\t%s\tnew\t100\t0\t-\t-\t0\t%s\n' "$T1" "$ID1" > "$T/t7.sigs"
[ "$(pcf_ledger_strong "$T/l1" "$T/t7.sigs")" = "- -" ] && ok || bad "T8: the ledger of an earlier round of this key is unknown, not a second 0"
[ -n "$ID1" ] && [ "$ID1" != - ] && ok || bad "T8b: a good ledger has an id: '$ID1'"
# nrow <strong> -> one earlier round's row
nrow() { printf '1\texecute\t7200\t%s\tnew\t100\t0\t-\t-\t%s\t-\n' "$T1" "$1"; }
nd() { pcf_nm_decide "$1" "$T/n.sigs" "${2:-2}"; }
: > "$T/n.sigs";                         [ "$(nd 0)" = "offer 1" ] && ok || bad "T9: the first round with none is offered: $(nd 0)"
nrow 0 > "$T/n.sigs";                    [ "$(nd 0)" = "park 2" ] && ok || bad "T10: the second in a row parks at 2: $(nd 0)"
[ "$(nd 3)" = "offer 0" ] && ok || bad "T11: a round with a strong milestone is offered: $(nd 3)"
[ "$(nd -)" = "offer 0" ] && ok || bad "T12: an unknown round is offered, never parked: $(nd -)"
{ nrow 0; nrow 2; } > "$T/n.sigs";       [ "$(nd 0)" = "offer 1" ] && ok || bad "T13: a round with a strong milestone before it starts the count again: $(nd 0)"
{ nrow 0; nrow -; } > "$T/n.sigs";       [ "$(nd 0)" = "offer 1" ] && ok || bad "T14: an unknown round before it breaks the run: $(nd 0)"
{ nrow 0; printf '1\tgate\t7200\t%s\tnone\t100\t0\t0\t%s\t-\t-\n' "$T1" "$W1"; } > "$T/n.sigs"
[ "$(nd 0)" = "offer 1" ] && ok || bad "T15: a gate round is not counted and breaks the run: $(nd 0)"
{ nrow 0; nrow 0; } > "$T/n.sigs";       [ "$(nd 0 3)" = "park 3" ] && [ "$(nd 0 4)" = "offer 3" ] && ok || bad "T16: the limit is the row's value: $(nd 0 3) / $(nd 0 4)"
[ "$(nd 0 0)" = "offer 3" ] && ok || bad "T17: 0 = the rule is off: $(nd 0 0)"
printf '1\texecute\t7200\t%s\tnew\t100\t0\n' "$T1" > "$T/n.sigs"
[ "$(nd 0)" = "offer 1" ] && ok || bad "T18: a 7-field row of an older hub is unknown: $(nd 0)"
{ nrow 0; pcf_park_row 5 7200 "$T1"; } > "$T/n.sigs"
[ "$(nd 0)" = "offer 1" ] && ok || bad "T19: a park marker ends the run: $(nd 0)"
[ "$(pcf_park_row 5 7200 "$T1" | awk -F'\t' '{ print NF, $2 }')" = "11 park" ] && ok || bad "T20: the marker is an 11-field row with stage park"
# The marker row does not change pcf_decide's answer (it is not a round).
{ printf '1\texecute\t7200\t%s\tnew\t100\t0\n' "$T2"; pcf_park_row 5 7200 "$T1"; } > "$T/p.sigs"
[ "$(pcf_decide execute 7200 "$T1" new "$T/p.sigs" 1)" = "offer 0 new-work" ] && ok \
  || bad "T21: pcf_decide does not read a marker row as the round before: $(pcf_decide execute 7200 "$T1" new "$T/p.sigs" 1)"
{ printf '1\tgate\t7200\t%s\tnone\t100\t0\t0\t%s\t-\t-\n' "$T1" "$W1"; pcf_park_row 5 7200 "$T1"; } > "$T/g.sigs"
[ "$(pcf_gate_decide "$W1" 0 "$T/g.sigs" 2)" = "forward 1" ] && ok || bad "T22: a marker ends the gate-retry run: $(pcf_gate_decide "$W1" 0 "$T/g.sigs" 2)"

# ══ C: the hub reap, driven ═════════════════════════════════════════════════
mkdir -p "$T/reg/catalog"; cp -r "$DIR/catalog/lanes.d" "$T/reg/catalog/"
bash "$DIR/bin/lanes-build.sh" --root "$T/reg" --write >/dev/null 2>&1 || bad "C0: lanes-build.sh --write failed on a scratch copy"
REG="$T/reg/catalog/lanes.json"
unset HARNESS P PDIR
. "$(dirname "$0")/lib/pool-stage-fixture.bh-9065.sh" || exit 1
MID=1234567890abcd
CSD="$H/state/pool-cap-sigs/project-5"
LN=0
# The fixture's fake fly serves RESULT and brief.md. This suite adds the
# round's ledger: milestones.tsv of machine <mid> comes from $T/mls/<mid>.
mkdir -p "$T/mls"
awk -v t="$T" '{ print } /"\/brief\.md"\*\)/ && !d { d = 1
  print "      *\"base64 -w0 \"*\"/milestones.tsv\"*) [ -f \"" t "/mls/$M\" ] && base64 -w0 \"" t "/mls/$M\" ;;" }' "$T/fakebin/fly" > "$T/fakebin/fly.new" \
  && grep -qF '/milestones.tsv' "$T/fakebin/fly.new" && mv -f "$T/fakebin/fly.new" "$T/fakebin/fly" && chmod +x "$T/fakebin/fly" \
  || { bad "C0b: could not add milestones.tsv to the fixture's fake fly"; }
# reap_cap <key> <stage> <tree> <prog> <ledger: none|same|kinds,comma> [keep-sigs] [VAR=val...]
#   one `CAPPED stage=<stage>` reap. Each ledger gets its own clock values, so
#   two rounds never give the same file unless `same` asks for the last one.
reap_cap() {
  local k="$1" st="$2" tr="$3" pr="$4" lg="$5" keep="" kd i=0
  shift 5
  if [ "${1:-}" = keep-sigs ]; then shift; [ -f "$CSD/$k.cap-sigs" ] && keep=$(cat "$CSD/$k.cap-sigs"); fi
  [ "$lg" = same ] && cp "$T/mls/$MID" "$T/last-ledger"
  reset_case; [ -e "$CSD" ] && scratch_rm "$CSD"; [ -e "$T/mls/$MID" ] && scratch_rm "$T/mls/$MID"
  [ -n "$keep" ] && mkdir -p "$CSD" && printf '%s\n' "$keep" > "$CSD/$k.cap-sigs"
  [ -n "${CAP_ROWS:-}" ] && rows $CAP_ROWS
  machine "$MID" "$k" compute "CAPPED stage=$st after=7300s" 4 1 2
  printf '# Soft-cap brief — %s\n%s\n' "$k" "$(pcf_sig_line "$st" 7200 "$tr" "$pr")" > "$T/brief/$MID"
  case "$lg" in
    none) ;;
    same) cp "$T/last-ledger" "$T/mls/$MID" ;;
    raw:*) printf '%s\n' "${lg#raw:}" > "$T/mls/$MID" ;;
    *) LN=$((LN + 1)); : > "$T/mls/$MID"
       for kd in ${lg//,/ }; do i=$((i + 1)); printf '%s\t%s\t%s\tvalue %s\n' "$((LN * 1000 + i))" "$st" "$kd" "$i" >> "$T/mls/$MID"; done ;;
  esac
  run_pool POOL_SPAWN=0 "$@"
}
parks() { local n; n=$(grep -c "NO-MILESTONE PARK" "$H/logs/ALERTS.log" 2>/dev/null); echo "${n:-0}"; }
gparks() { local n; n=$(grep -c "GATE-RETRY PARK" "$H/logs/ALERTS.log" 2>/dev/null); echo "${n:-0}"; }
: > "$H/logs/ALERTS.log"
reap_cap BH-2 execute "$T1" new base,work
[ -s "$QD/BH-2.json" ] && [ "$(parks)" = 0 ] && grep -q $'^put\tproject-5\tBH-2\t' "$H/qrow.log" && ok || bad "C1: round 1 with no strong milestone is offered again, no park: $(log)"
[ "$(awk -F'\t' '$2 == "execute" && $10 == "0" && $11 ~ /^[0-9]+-[0-9]+$/' "$CSD/BH-2.cap-sigs" | grep -c .)" = 1 ] && ok \
  || bad "C1b: the round's row carries the strong count 0 and the ledger id: $(cat "$CSD/BH-2.cap-sigs" 2>/dev/null)"
has "$H/logs/fly-pool.log" "ROUND MILESTONES BH-2: stage=execute strong=0" && ok || bad "C1c: one ROUND MILESTONES say line: $(log)"
reap_cap BH-2 execute "$T2" new base,work,work keep-sigs
[ ! -e "$QD/BH-2.json" ] && ! grep -q $'^put\t' "$H/qrow.log" && ok || bad "C2: round 2 with none parks: no queue file, no put: $(ls "$QD") / $(cat "$H/qrow.log")"
grep -q $'^done\tproject-5\tBH-2\tfailed\tno-milestone park: 2 capped rounds in a row' "$H/qrow.log" && ok || bad "C2b: the queue row is closed FAILED with the no-milestone park reason: $(cat "$H/qrow.log")"
PR=$(grep $'\tno-milestone park: ' "$H/qrow.log" | head -1)
case "$PR" in *"deferred "*times*|*"died "*times*|*"died twice"*|*"spawn cap"*) bad "C2c: the reason must not match a pattern br_from_queue rebuilds: '$PR'" ;; *) ok ;; esac
case "$PR" in *REVIEW_BLOCKED*|*BUILD_DEFERRED*|*APPROVE*|*PASS*) bad "C2d: the park is not a review finding, not a deferral word and not a pass: '$PR'" ;; *) ok ;; esac
[ "$(parks)" = 1 ] && ok || bad "C2e: exactly one NO-MILESTONE PARK alert: $(cat "$H/logs/ALERTS.log")"
AL=$(grep "NO-MILESTONE PARK" "$H/logs/ALERTS.log")
[[ "$AL" == *"BH-2"* ]] && [[ "$AL" == *"stage=execute"* ]] && [[ "$AL" == *"not a pass"* ]] && [[ "$AL" == *"pool_no_milestone_rounds_max"* ]] && [[ "$AL" != *REVIEW_BLOCKED* ]] && ok \
  || bad "C2f: the alert names the ticket, the stage and the row, and says it is not a pass: '$AL'"
[ -z "$(ls "$PD" | grep -E '\.(terminal|held|hold)$')" ] && ok || bad "C2g: the park writes no hold or terminal file: $(ls "$PD")"
has "$H/logs/fly-pool.log" "NO-MILESTONE PARK BH-2 on $MID" && ok || bad "C2h: the say line names the park kind: $(log)"
DSC=$(awk '/^      case "\$rsn" in$/ { f = 1 } f { print } f && /^      esac$/ { exit }' "$DIR/bin/lib/br/discovery.sh")
[ -n "$DSC" ] && OUT=$( rsn="${PR##*$'\t'failed$'\t'}"; p=project-5; k=BH-2; br_rkey() { echo "$1"; }; for _ in 1; do eval "$DSC"; echo not-skipped; done ) && [ -z "$OUT" ] && ok \
  || bad "C2i: br_from_queue's own case block skips the park reason (no rebuild): '$OUT'"
[ "$(grep -c "CAP SIGNATURE BH-2: stage=execute .* — park (" "$H/logs/fly-pool.log")" = 1 ] && ok || bad "C2k: the CAP SIGNATURE line of the parked round says park, not offer: $(log)"
[ "$(awk -F'\t' '$2 == "park"' "$CSD/BH-2.cap-sigs" | grep -c .)" = 1 ] && ok || bad "C2j: the park appends one marker row: $(cat "$CSD/BH-2.cap-sigs")"
# A strong milestone starts the count again.
: > "$H/logs/ALERTS.log"
reap_cap BH-3 execute "$T1" new base,work; reap_cap BH-3 execute "$T2" new base,step,work keep-sigs
[ -s "$QD/BH-3.json" ] && [ "$(parks)" = 0 ] && ok || bad "C3: a step milestone in round 2 is progress: offered again: $(log)"
# Note 3 of the #11609 review: a round with a strong milestone has no run to print.
has "$H/logs/fly-pool.log" "ROUND MILESTONES BH-3: stage=execute strong=1 — strong=1, count reset — offer" && ok || bad "C3a: the say line of a round with a strong milestone reads 'strong=1, count reset', not 'round 0 of N with none': $(log | grep 'ROUND MILESTONES')"
reap_cap BH-3 fix "$T3" new base,work keep-sigs
[ -s "$QD/BH-3.json" ] && [ "$(parks)" = 0 ] && ok || bad "C3b: the round after it with none is round 1 of the count: $(log)"
reap_cap BH-3 fix "$T1" new base keep-sigs
[ ! -e "$QD/BH-3.json" ] && [ "$(parks)" = 1 ] && ok || bad "C3c: the next round with none parks (rounds of any stage but gate are counted): $(log)"
# Each unknown case is offered, and it breaks the run.
: > "$H/logs/ALERTS.log"
reap_cap BH-5 execute "$T1" new base,work; reap_cap BH-5 execute "$T2" new none keep-sigs
[ -s "$QD/BH-5.json" ] && [ "$(parks)" = 0 ] && has "$H/logs/fly-pool.log" "strong=- — unknown" && ok || bad "C5: a round with no ledger is unknown: offered, one say line: $(log)"
reap_cap BH-5 execute "$T3" new base,work keep-sigs
[ -s "$QD/BH-5.json" ] && [ "$(parks)" = 0 ] && ok || bad "C5b: the round after an unknown one is round 1 again: $(log)"
: > "$H/logs/ALERTS.log"
reap_cap BH-6 execute "$T1" new base,work; reap_cap BH-6 execute "$T2" new work,work keep-sigs
[ -s "$QD/BH-6.json" ] && [ "$(parks)" = 0 ] && ok || bad "C5c: a ledger with no base row is unknown: offered: $(log)"
: > "$H/logs/ALERTS.log"
reap_cap BH-7 execute "$T1" new base,work; reap_cap BH-7 execute "$T2" new "raw:this is not a ledger" keep-sigs
[ -s "$QD/BH-7.json" ] && [ "$(parks)" = 0 ] && ok || bad "C5d: a ledger that cannot be read as one is unknown: offered: $(log)"
: > "$H/logs/ALERTS.log"
reap_cap BH-8 execute "$T1" new base,work; reap_cap BH-8 execute "$T2" new same keep-sigs
[ -s "$QD/BH-8.json" ] && [ "$(parks)" = 0 ] && ok || bad "C5e: the ledger of the round before (another round) is unknown: offered: $(log)"
# The row's value.
: > "$H/logs/ALERTS.log"
CAP_ROWS="pool_no_milestone_rounds_max=3"
reap_cap BH-9 execute "$T1" new base; reap_cap BH-9 execute "$T2" new base keep-sigs
A2=$(parks); Q2=$([ -s "$QD/BH-9.json" ] && echo queued)
reap_cap BH-9 execute "$T3" new base keep-sigs
[ "$A2" = 0 ] && [ "$Q2" = queued ] && [ ! -e "$QD/BH-9.json" ] && [ "$(parks)" = 1 ] && ok \
  || bad "C6: row lane.fly-pool.project-5.pool_no_milestone_rounds_max=3 offers round 2 and parks round 3: a2=$A2 q2=$Q2 parks=$(parks) $(log)"
: > "$H/logs/ALERTS.log"
CAP_ROWS="pool_no_milestone_rounds_max=0"
reap_cap BH-10 execute "$T1" new base; reap_cap BH-10 execute "$T2" new base keep-sigs; reap_cap BH-10 execute "$T3" new base keep-sigs
[ -s "$QD/BH-10.json" ] && [ "$(parks)" = 0 ] && ok || bad "C6b: the row value 0 turns the rule off: $(log)"
: > "$H/logs/ALERTS.log"
CAP_ROWS="pool_no_milestone_rounds_max=10 pool_cap_sig_keep=2"
reap_cap BH-12 execute "$T1" new base; reap_cap BH-12 execute "$T2" new base keep-sigs; A2=$(parks); Q2=$([ -s "$QD/BH-12.json" ] && echo queued)
reap_cap BH-12 execute "$T3" new base keep-sigs
[ "$A2" = 0 ] && [ "$Q2" = queued ] && [ ! -e "$QD/BH-12.json" ] && [ "$(parks)" = 1 ] && ok \
  || bad "C6c: a limit above the rows the file keeps (10, keep 2) is read as keep + 1 = 3, so round 3 parks: a2=$A2 q2=$Q2 parks=$(parks) $(log)"
unset CAP_ROWS
# A gate round is not counted by this rule.
: > "$H/logs/ALERTS.log"
reap_cap BH-11 execute "$T1" new base,work
KEEP=$(cat "$CSD/BH-11.cap-sigs"); reset_case; scratch_rm "$CSD"; scratch_rm "$T/mls/$MID"; mkdir -p "$CSD"; printf '%s\n' "$KEEP" > "$CSD/BH-11.cap-sigs"
machine "$MID" BH-11 compute "CAPPED stage=gate after=5400s" 4 1 2
{ pcf_sig_line gate 7200 "$T1" none; pcf_gate_line "builder gate" cause "$T1" "$W1" 0 unknown none; } > "$T/brief/$MID"
printf '5\tgate\tbase\tx\n' > "$T/mls/$MID"
run_pool POOL_SPAWN=0
[ -s "$QD/BH-11.json" ] && [ "$(parks)" = 0 ] && [ "$(gparks)" = 0 ] && [ "$(awk -F'\t' '$2 == "gate" { print $10 }' "$CSD/BH-11.cap-sigs")" = - ] && ok \
  || bad "C8: a gate round has no strong count and is not parked by this rule: $(cat "$CSD/BH-11.cap-sigs") / $(log)"
reap_cap BH-11 execute "$T2" new base,work keep-sigs
[ -s "$QD/BH-11.json" ] && [ "$(parks)" = 0 ] && ok || bad "C8b: the round after a gate round is round 1 of the count: $(log)"

# ══ R: park -> a person requeues -> 1 forward ═══════════════════════════════
# reap_gate <key> [keep-sigs] -> one gate-only try with no new progress
reap_gate() {
  local k="$1" keep=""
  [ "${2:-}" = keep-sigs ] && [ -f "$CSD/$k.cap-sigs" ] && keep=$(cat "$CSD/$k.cap-sigs")
  reset_case; [ -e "$CSD" ] && scratch_rm "$CSD"; [ -e "$T/mls/$MID" ] && scratch_rm "$T/mls/$MID"
  [ -n "$keep" ] && mkdir -p "$CSD" && printf '%s\n' "$keep" > "$CSD/$k.cap-sigs"
  machine "$MID" "$k" compute "CAPPED stage=gate after=5400s" 4 1 2
  { pcf_sig_line gate 7200 "$T1" none; pcf_gate_line "builder gate" "DATABASE_URL (suite rc 124)" "$T1" "$W1" 0 unknown none; } > "$T/brief/$MID"
  run_pool POOL_SPAWN=0
}
: > "$H/logs/ALERTS.log"
reap_gate BH-20; reap_gate BH-20 keep-sigs
[ ! -e "$QD/BH-20.json" ] && [ "$(gparks)" = 1 ] && ok || bad "R1: two gate tries with no new progress park (the 2a rule): $(log)"
[ "$(awk -F'\t' '$2 == "park"' "$CSD/BH-20.cap-sigs" | grep -c .)" = 1 ] && ok || bad "R1b: the gate-retry park appends one marker row: $(cat "$CSD/BH-20.cap-sigs")"
# A person requeues the ticket. The next machine's gate could not run again.
: > "$H/logs/ALERTS.log"
reap_gate BH-20 keep-sigs
[ "$(jq -r '.cap_brief' "$QD/BH-20.json" 2>/dev/null | head -1)" = "cap-forward: gate tree=$T1 lenses=none" ] && [ "$(gparks)" = 0 ] && has "$H/logs/fly-pool.log" "GATE RETRY BH-20: try 1 of 2" && ok \
  || bad "R2: the first gate try after a park and a requeue goes forward as try 1 (it parked at once before): $(cat "$QD/BH-20.json" 2>/dev/null) / $(log)"
reap_gate BH-20 keep-sigs
[ ! -e "$QD/BH-20.json" ] && [ "$(gparks)" = 1 ] && ok || bad "R3: the try after it with no new progress parks again: $(log)"
# The same for the no-milestone park.
: > "$H/logs/ALERTS.log"
reap_cap BH-21 execute "$T1" new base; reap_cap BH-21 execute "$T2" new base keep-sigs
P1=$(parks); : > "$H/logs/ALERTS.log"
reap_cap BH-21 execute "$T3" new base keep-sigs
[ "$P1" = 1 ] && [ -s "$QD/BH-21.json" ] && [ "$(parks)" = 0 ] && ok || bad "R4: the first round with none after a park and a requeue is offered as round 1: p1=$P1 $(log)"

echo "no-milestone-park.bh-11583: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
