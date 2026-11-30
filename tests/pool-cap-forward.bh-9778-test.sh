#!/bin/bash
# tests/pool-cap-forward.bh-9778-test.sh — BH-9778: a soft-capped round with no
# new work is not offered again as the same stage. The hub reads the round's
# cap signature from brief.md, records it per key, writes ONE alert on the
# first identical repeat, and on a forward puts `cap-forward: gate tree=<T>`
# first in the re-offer's cap_brief. The next machine skips EXECUTE when its
# adopted head has that tree, so the head goes to the gate stage.
#
# PINNED:
#   P1-P4   pcf_sig_line / pcf_parse round-trip; no line and malformed lines
#           (39 hex, uppercase, empty tree) parse as no signature (N8, N9).
#   D1-D4, N1-N10  the decision table through the fragment's real sig-file
#           I/O (config/fly-pool.d/3360-bh-9778-cap-forward.sh), with the
#           ALERTS.log line counted.
#   RT2     the .cap-sigs TSV: pruned to POOL_CAP_SIG_KEEP rows and
#           POOL_CAP_SIG_RETAIN_DAYS, the rows parse back; an old file of
#           another key is deleted and counted.
#   H1-H7   pcf_handover_due, and the REAL rb_execute with a stub CC: no
#           `CC execute` on a hand-over, one call when the tree differs.
#   F1-F4   DRIVEN reap (`bash bin/fly-pool.sh project-5`, fake fly): forward
#           requeue + directive + CAP FORWARD say line, counters unchanged,
#           exactly 1 ALERTS line over 2 and over 3 identical caps, none for
#           different trees (and no directive: the offer as today).
#   RT1     ps_cap_fire's brief on a real worktree -> reap -> queue file
#           cap_brief -> builder-runner's brief file -> pcf_handover_due rc 0.
#   R1      the BH-7921 replay (tests/fixtures/bh-9778/bh7921-rounds.tsv):
#           1 execute round, 1 gate hand-over, 0 further execute rounds; with
#           POOL_CAP_FORWARD=0 all 6 rounds execute (the contrast).
# Run from anywhere: bash tests/pool-cap-forward.bh-9778-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v git >/dev/null || { echo "git missing — skipping"; exit 0; }
export HOME="$T/home"; mkdir -p "$HOME"
PCF="$DIR/bin/lib/pool-cap-forward.sh"
FRAG="$DIR/config/fly-pool.d/3360-bh-9778-cap-forward.sh"
T1=1111111111111111111111111111111111111111
T2=2222222222222222222222222222222222222222

# ══ P: the signature line ═══════════════════════════════════════════════════
# shellcheck source=/dev/null
. "$PCF" 2>/dev/null || bad "P0: bin/lib/pool-cap-forward.sh does not source"
printf '# Soft-cap brief — BH-1\n\n- capped at stage: execute\n%s\n\nLast pipeline lines:\n' \
  "$(pcf_sig_line execute 7200 "$T1" none 2>/dev/null)" > "$T/brief-ok.md"
[ "$(pcf_parse "$T/brief-ok.md" 2>/dev/null)" = "execute 7200 $T1 none" ] && ok \
  || bad "P1: pcf_sig_line -> pcf_parse must round-trip: '$(cat "$T/brief-ok.md")'"
printf '# Soft-cap brief\n- capped at stage: execute\n' > "$T/brief-none.md"
pcf_parse "$T/brief-none.md" >/dev/null 2>&1 && bad "P2 (N8): a brief with no signature line must not parse" || ok
for badtree in "${T1:1}" "$(printf '%s' "$T1" | tr 1 A)abcdef0123456789abcdef0123456789abcdef0" "ABCDEF0123456789ABCDEF0123456789ABCDEF01" ""; do
  printf -- '- cap-signature: stage=execute cap=7200 tree=%s progress=none\n' "$badtree" > "$T/brief-bad.md"
  pcf_parse "$T/brief-bad.md" >/dev/null 2>&1 && bad "P3 (N9): a malformed tree '$badtree' must not parse" || ok
done
printf -- '- cap-signature: stage=execute cap=7200 tree=%s progress=maybe\n' "$T1" > "$T/brief-bad.md"
pcf_parse "$T/brief-bad.md" >/dev/null 2>&1 && bad "P4: an unknown progress word must not parse" || ok

# ══ D/N: the decision table, through the fragment's sig-file I/O ════════════
HD="$T/hd"; mkdir -p "$HD/logs" "$HD/state/pool/project-5" "$HD/state/pool-cap-sigs/project-5"
scratch_install_closure bin/lib/pool-cap-forward.sh "$HD" >/dev/null || { echo "closure install of bin/lib/pool-cap-forward.sh failed"; exit 1; }
scratch_install_closure bin/alert-line.sh "$HD" >/dev/null || { echo "closure install of bin/alert-line.sh failed"; exit 1; }
HARNESS="$HD"; P=project-5; PDIR="$HD/state/pool-cap-sigs/project-5"
say() { echo "$*" >> "$HD/say.log"; }
# shellcheck source=/dev/null
. "$FRAG" 2>/dev/null || bad "D0: the fragment $FRAG does not source"
command -v pool_cap_forward >/dev/null 2>&1 || bad "D0: the fragment defines no pool_cap_forward"
# capd <key> <stage> <cap> <tree> <progress> <after> -> runs pool_cap_forward, sets ACT (PCF_ACTION) and DIRV (PCF_DIRECTIVE)
capd() {
  local b="$T/capd-brief.md"
  printf '# Soft-cap brief — %s\n\n- capped at stage: %s\n%s\n' "$1" "$2" "$(pcf_sig_line "$2" "$3" "$4" "$5")" > "$b"
  KEY="$1"; PCF_ACTION=""; PCF_DIRECTIVE=""
  pool_cap_forward "CAPPED stage=$2 after=${6}s" "$b"
  ACT="$PCF_ACTION"; DIRV="$PCF_DIRECTIVE"
}
alerts() { local n; n=$(grep -c "] ${1:-[A-Z0-9-]*}: the same soft cap" "$HD/logs/ALERTS.log" 2>/dev/null); echo "${n:-0}"; }
rowsof() { grep -c . "$PDIR/$1.cap-sigs" 2>/dev/null || echo 0; }

capd K1 execute 7200 "$T1" none 7300
[ "$ACT" = forward ] && [ "$DIRV" = "cap-forward: gate tree=$T1" ] && [ "$(alerts)" = 0 ] && ok \
  || bad "D1: execute, no new work, no prior row -> forward with the directive, no alert: act=$ACT dir='$DIRV' alerts=$(alerts)"
capd K2 execute 7200 "$T1" new 7300
[ "$ACT" = offer ] && [ -z "$DIRV" ] && ok || bad "N2: the first cap with new work is offered as today: act=$ACT dir='$DIRV'"
capd K2 execute 7200 "$T1" new 7300
[ "$ACT" = forward ] && [ "$(alerts K2)" = 1 ] && ok \
  || bad "D2: new work but the same tree as the round before -> forward (a repeat: one alert): act=$ACT alerts=$(alerts K2)"
capd K3 execute 7200 "$T1" new 7000
capd K3 execute 7200 "$T2" new 7000
[ "$ACT" = offer ] && [ "$(alerts K3)" = 0 ] && ok || bad "N1: a different tree from the round before is offered, no alert: act=$ACT alerts=$(alerts K3)"
capd K3 execute 7200 "$T1" new 7000
[ "$ACT" = forward ] && [ "$(alerts K3)" = 1 ] && ok \
  || bad "D3: a prior row with the same stage+cap+tree (not the last row) -> forward + one alert: act=$ACT alerts=$(alerts K3)"
capd K4 execute 7200 "$T1" none 7300; capd K4 execute 7200 "$T1" none 7300; capd K4 execute 7200 "$T1" none 7300
[ "$ACT" = forward ] && [ "$(alerts K4)" = 1 ] && [ "$(rowsof K4)" = 3 ] && ok \
  || bad "D4: three identical caps -> forward, still ONE alert, 3 rows: act=$ACT alerts=$(alerts K4) rows=$(rowsof K4)"
[ "$(awk -F'\t' '$7 == 1' "$PDIR/K4.cap-sigs" | wc -l | tr -d ' ')" = 1 ] && ok \
  || bad "D4b: exactly one row carries alerted=1: $(cat "$PDIR/K4.cap-sigs")"
capd K5 execute 7200 "$T1" unknown 7300
[ "$ACT" = offer ] && ok || bad "N3: unknown progress with no matching prior tree is offered: act=$ACT"
capd K6 execute 7200 "$T1" new 7300; capd K6 execute 7200 "$T2" new 7300
[ "$ACT" = offer ] && [ "$(alerts K6)" = 0 ] && ok || bad "N4: another tree at the same stage+cap: offer, no alert: act=$ACT alerts=$(alerts K6)"
capd K7 execute 3600 "$T1" new 3700; capd K7 execute 7200 "$T1" new 7300
[ "$ACT" = forward ] && [ "$(alerts K7)" = 0 ] && ok \
  || bad "N5: the same tree in another cap bucket: forward on the tree (D2), no repeat alert: act=$ACT alerts=$(alerts K7)"
capd K8 plan 7200 "$T1" none 7300; A1="$ACT"; capd K8 plan 7200 "$T1" none 7300
[ "$A1" = offer ] && [ "$ACT" = offer ] && [ -z "$DIRV" ] && [ "$(alerts K8)" = 1 ] && ok \
  || bad "N6: a plan-stage repeat is offered as today (re-plan) with one alert: $A1/$ACT dir='$DIRV' alerts=$(alerts K8)"
capd K9 review 7200 "$T1" none 7300
[ "$ACT" = offer ] && [ "$(rowsof K9)" = 1 ] && ok || bad "N7: a review-stage cap is offered, its signature recorded: act=$ACT rows=$(rowsof K9)"
KEY=K10; PCF_ACTION=""; PCF_DIRECTIVE=""; pool_cap_forward "CAPPED stage=execute after=7300s" "$T/brief-none.md"
[ "${PCF_ACTION:-offer}" = offer ] && [ -z "$PCF_DIRECTIVE" ] && [ ! -e "$PDIR/K10.cap-sigs" ] && ok \
  || bad "N8: no signature line (an old machine): offer, no row written"
KEY=K10; pool_cap_forward "CAPPED stage=execute after=7300s" "$T/brief-bad.md"
[ -z "$PCF_DIRECTIVE" ] && [ ! -e "$PDIR/K10.cap-sigs" ] && ok || bad "N9: a malformed signature is no signature"
POOL_CAP_FORWARD=0; capd K11 execute 7200 "$T1" none 7300; A1="$ACT"; capd K11 execute 7200 "$T1" none 7300; unset POOL_CAP_FORWARD
[ "$A1" = offer ] && [ "$ACT" = offer ] && [ -z "$DIRV" ] && [ "$(alerts K11)" = 1 ] && [ "$(rowsof K11)" = 2 ] && ok \
  || bad "N10: POOL_CAP_FORWARD=0 offers as today, rows still recorded, the alert still written: $A1/$ACT alerts=$(alerts K11) rows=$(rowsof K11)"
AL=$(grep '] K4: ' "$HD/logs/ALERTS.log" 2>/dev/null)
grep -q 'stage execute' <<<"$AL" && grep -q '2 capped round(s)' <<<"$AL" && grep -q '4.1 runner hours' <<<"$AL" && ok \
  || bad "D3b: the alert names the key, the stage, the round count and the runner hours: '$AL'"
[ -z "$(ls "$PDIR" | grep -vE '\.cap-sigs$')" ] && [ -z "$(ls "$HD/state/pool/project-5")" ] && ok \
  || bad "D5: the fragment writes no hold, terminal or other state file, and nothing under state/pool/: $(ls "$PDIR") / $(ls "$HD/state/pool/project-5")"

# ══ RT2: the TSV, its prune and its retention ═══════════════════════════════
for i in 1 2 3 4 5; do POOL_CAP_SIG_KEEP=3 capd K12 execute 7200 "$T1" new "$((7000 + i))"; done
[ "$(rowsof K12)" = 3 ] && [ "$(cut -f6 "$PDIR/K12.cap-sigs" | paste -sd,)" = 7003,7004,7005 ] && ok \
  || bad "RT2: POOL_CAP_SIG_KEEP=3 keeps the 3 newest rows: $(cat "$PDIR/K12.cap-sigs")"
[ "$(awk -F'\t' 'NF == 7 && $1 ~ /^[0-9]+$/ && $3 == 7200 && $4 ~ /^[0-9a-f]{40}$/ && $5 ~ /^(none|new|unknown)$/ && $6 ~ /^[0-9]+$/ && $7 ~ /^[01]$/' "$PDIR/K12.cap-sigs" | wc -l | tr -d ' ')" = 3 ] && ok \
  || bad "RT2b: each row parses back as epoch stage cap tree progress after alerted: $(cat "$PDIR/K12.cap-sigs")"
NOW0=$(date +%s)
printf '%s\texecute\t7200\t%s\tnone\t7300\t0\n' "$((NOW0 - 20 * 86400))" "$T1" > "$PDIR/K13.cap-sigs"
PCF_NOW=$NOW0 capd K13 execute 7200 "$T1" none 7300
[ "$(rowsof K13)" = 1 ] && [ "$(alerts K13)" = 0 ] && ok \
  || bad "RT2c: a row older than POOL_CAP_SIG_RETAIN_DAYS (14) is dropped before the decision: rows=$(rowsof K13) alerts=$(alerts K13)"
printf '%s\texecute\t7200\t%s\tnone\t7300\t0\n' "$((NOW0 - 20 * 86400))" "$T1" > "$PDIR/OLD-1.cap-sigs"
touch -d '20 days ago' "$PDIR/OLD-1.cap-sigs"; : > "$HD/say.log"
capd K14 execute 7200 "$T1" none 7300
[ ! -e "$PDIR/OLD-1.cap-sigs" ] && grep -q '1 cap-sigs file' "$HD/say.log" && ok \
  || bad "RT2d: a .cap-sigs file untouched for 14 days is deleted and counted: $(ls "$PDIR") / $(cat "$HD/say.log")"
unset KEY

# ══ H: the hand-over on the next machine ════════════════════════════════════
. "$(dirname "$0")/lib/rb-execute-fixture.bh-9778.sh" || exit 1
rbx_repo "$T/h1"; W="$T/h1/wt"
printf 'bh-7921 restored work\n' > "$W/feature.txt"
rbx_git -C "$W" add -A && rbx_git -C "$W" commit -qm 'wip: checkpoint cap' && git -C "$W" push -q origin ticket/bh-7 2>/dev/null
WT_TREE=$(git -C "$W" rev-parse 'HEAD^{tree}')
mkbrief() { printf '%s\n# Soft-cap brief — BH-7\n- capped at stage: execute\n' "$2" > "$1"; }
mkbrief "$T/h-go.md" "cap-forward: gate tree=$WT_TREE"
mkbrief "$T/h-other.md" "cap-forward: gate tree=$T2"
printf '# Soft-cap brief — BH-7\ncap-forward: gate tree=%s\n' "$WT_TREE" > "$T/h-line2.md"
hd() { # hd <wt> <brief> [replan] -> rc of pcf_handover_due; the log in $T/hd-build/pipeline.log
  local b="$T/hd-build"; scratch_rm "$b"; mkdir -p "$b"; : > "$b/pipeline.log"
  [ "${3:-}" = replan ] && : > "$b/replan-on-branch"
  ( cd "$1" && BUILD="$b" BASE=main PROJECT=project-5 KEY=BH-7; STAMP() { echo now; }
    . "$PCF"; pcf_handover_due "$2" )
}
hd "$W" "$T/h-go.md"; RC=$?
[ "$RC" = 0 ] && grep -q "EXECUTE skipped: gate hand-over from a capped round (BH-9778), tree ${WT_TREE:0:12}" "$T/hd-build/pipeline.log" && ok \
  || bad "H1: directive + equal tree + a diff -> rc 0 and the log line: rc=$RC $(cat "$T/hd-build/pipeline.log")"
hd "$W" "$T/h-other.md"; RC=$?
[ "$RC" = 1 ] && grep -q 'hand-over refused' "$T/hd-build/pipeline.log" && ok || bad "H2: another tree -> rc 1 with the reason: rc=$RC $(cat "$T/hd-build/pipeline.log")"
rbx_repo "$T/h3"
mkbrief "$T/h-nodiff.md" "cap-forward: gate tree=$(git -C "$T/h3/wt" rev-parse 'HEAD^{tree}')"
hd "$T/h3/wt" "$T/h-nodiff.md"; RC=$?
[ "$RC" = 1 ] && grep -q 'no diff' "$T/hd-build/pipeline.log" && ok || bad "H3: a branch with no diff against base -> rc 1: rc=$RC $(cat "$T/hd-build/pipeline.log")"
hd "$W" "$T/h-go.md" replan; RC=$?
[ "$RC" = 1 ] && grep -q 'replan-on-branch' "$T/hd-build/pipeline.log" && ok || bad "H4: a replan-on-branch marker -> rc 1: rc=$RC"
hd "$W" "$T/h-line2.md"; RC=$?
[ "$RC" = 1 ] && ok || bad "H5: the directive not on line 1 -> rc 1"
hd "$W" "$T/no-such-brief.md"; RC=$?
[ "$RC" = 1 ] && [ ! -s "$T/hd-build/pipeline.log" ] && ok || bad "H6: no brief file -> rc 1, nothing logged"
# H7: the real rb_execute (D2: the production call site).
rbx_run "$W" "$T/rbx-go" "$T/h-go.md"
[ ! -e "$T/rbx-go/cc-calls" ] && [ -e "$T/rbx-go/rbx-returned" ] && grep -q 'EXECUTE skipped: gate hand-over' "$T/rbx-go/pipeline.log" && ok \
  || bad "H7: rb_execute with a matching hand-over makes no CC execute call: calls=$(cat "$T/rbx-go/cc-calls" 2>/dev/null) $(cat "$T/rbx-go/pipeline.log")"
rbx_run "$W" "$T/rbx-other" "$T/h-other.md"
[ "$(cat "$T/rbx-other/cc-calls" 2>/dev/null)" = execute ] && ok \
  || bad "H7b: a tree mismatch runs EXECUTE as today (one CC execute call): calls=$(cat "$T/rbx-other/cc-calls" 2>/dev/null) $(cat "$T/rbx-other/pipeline.log")"
rbx_run "$W" "$T/rbx-none" ""
[ "$(cat "$T/rbx-none/cc-calls" 2>/dev/null)" = execute ] && ok || bad "H7c: no brief at all runs EXECUTE as today"

# ══ F: the reap, driven ═════════════════════════════════════════════════════
mkdir -p "$T/reg/catalog"; cp -r "$DIR/catalog/lanes.d" "$T/reg/catalog/"
bash "$DIR/bin/lanes-build.sh" --root "$T/reg" --write >/dev/null 2>&1 || bad "F0: lanes-build.sh --write failed on a scratch copy"
REG="$T/reg/catalog/lanes.json"
unset HARNESS P PDIR
. "$(dirname "$0")/lib/pool-stage-fixture.bh-9065.sh" || exit 1
[ -f "$H/bin/lib/pool-cap-forward.sh" ] && ok || bad "F0b: bin/fly-pool.sh's closure must carry bin/lib/pool-cap-forward.sh"
MID=1234567890abcd
CSD="$H/state/pool-cap-sigs/project-5"
reap_cap() { # reap_cap <key> <tree> <progress> [keep-sigs] -> one CAPPED reap of <key>
  local keep=""
  [ "${4:-}" = keep-sigs ] && [ -f "$CSD/$1.cap-sigs" ] && keep=$(cat "$CSD/$1.cap-sigs")
  reset_case; [ -e "$CSD" ] && scratch_rm "$CSD"   # the sig store is its own dir, outside reset_case's state/pool
  [ -n "$keep" ] && mkdir -p "$CSD" && printf '%s\n' "$keep" > "$CSD/$1.cap-sigs"
  machine "$MID" "$1" compute "CAPPED stage=execute after=7300s" 4 1 2
  printf '# Soft-cap brief — %s\n\n- capped at stage: execute, after 7300s (cap 7200s)\n- cap-signature: stage=execute cap=7200 tree=%s progress=%s\n' "$1" "$2" "$3" > "$T/brief/$MID"
  printf '3\n' > "$PD/$1.ci-repair"; printf '1\n' > "$PD/$1.execute-empty"
  BEFORE=$(cd "$PD" && for f in *; do case "$f" in "$1.spawns"|*.cap-sigs) continue ;; esac; printf '%s %s\n' "$f" "$(md5sum < "$f")"; done)
  run_pool POOL_SPAWN=0
  AFTER=$(cd "$PD" && for f in *; do case "$f" in "$1.spawns"|*.cap-sigs) continue ;; esac; printf '%s %s\n' "$f" "$(md5sum < "$f")"; done)
}
: > "$H/logs/ALERTS.log"
reap_cap BH-2 "$T1" none
Q="$QD/BH-2.json"
[ "$(jq -r '.cap_brief' "$Q" 2>/dev/null | head -1)" = "cap-forward: gate tree=$T1" ] && [ "$(jq -r '.stage' "$Q")" = execute ] && ok \
  || bad "F1: no new work -> the queue file's cap_brief line 1 is the directive, stage execute: $(cat "$Q" 2>/dev/null) / $(log)"
jq -r '.cap_brief' "$Q" | grep -q 'capped at stage: execute' && ok || bad "F1b: the cut brief still follows the directive"
grep -q 'CAP FORWARD BH-2: no new work' "$H/logs/fly-pool.log" && ok || bad "F1c: one CAP FORWARD say line: $(log)"
[ "$(jq -c '[.attempt,.deferrals,.deaths]' "$Q")" = '[2,4,1]' ] && [ "$BEFORE" = "$AFTER" ] && [ "$(grep -c . "$CSD/BH-2.cap-sigs")" = 1 ] && [ ! -e "$PD/BH-2.cap-sigs" ] && ok \
  || bad "F2: counters unchanged, only <KEY>.cap-sigs is new: before=[$BEFORE] after=[$AFTER] q=$(cat "$Q")"
[ "$(grep -c 'same soft cap' "$H/logs/ALERTS.log")" = 0 ] && ok || bad "F2b: the first cap writes no alert"
reap_cap BH-2 "$T1" none keep-sigs
[ "$(grep -c 'same soft cap' "$H/logs/ALERTS.log")" = 1 ] && ok \
  || bad "F3: two caps with one signature write exactly one ALERTS line: $(cat "$H/logs/ALERTS.log")"
AL=$(grep 'same soft cap' "$H/logs/ALERTS.log")
grep -q 'BH-2' <<<"$AL" && grep -q 'stage execute' <<<"$AL" && grep -q '2 capped round(s)' <<<"$AL" && grep -q '4.1 runner hours' <<<"$AL" && ok \
  || bad "F3b: the alert names the ticket, the stage, the round count and the runner hours: '$AL'"
[ -s "$QD/BH-2.json" ] && [ -z "$(ls "$PD" | grep -E '\.(terminal|held|hold)$')" ] && ok \
  || bad "F3c: the alert does not stop the ticket: it is requeued, no hold or terminal file: $(ls "$PD")"
reap_cap BH-2 "$T1" none keep-sigs
[ "$(grep -c 'same soft cap' "$H/logs/ALERTS.log")" = 1 ] && [ "$(jq -r '.cap_brief' "$QD/BH-2.json" | head -1)" = "cap-forward: gate tree=$T1" ] && ok \
  || bad "F3d: the third identical cap: still 1 alert, and not offered as an execute round (the directive leads): $(cat "$H/logs/ALERTS.log")"
: > "$H/logs/ALERTS.log"
reap_cap BH-5 "$T1" new
reap_cap BH-5 "$T2" new keep-sigs
[ "$(grep -c 'same soft cap' "$H/logs/ALERTS.log")" = 0 ] && ok || bad "F4: two caps with different trees write no alert: $(cat "$H/logs/ALERTS.log")"
[ "$(jq -r '.cap_brief' "$QD/BH-5.json" | head -1)" = "# Soft-cap brief — BH-5" ] && [ "$(jq -r '.stage' "$QD/BH-5.json")" = execute ] \
  && ! grep -q 'CAP FORWARD' "$H/logs/fly-pool.log" && ok \
  || bad "F4b (T4): new work is offered again as today: no directive, no CAP FORWARD line: $(cat "$QD/BH-5.json") / $(log)"

# ══ RT1: machine brief -> reap -> queue file -> next machine ════════════════
HC="$T/hc"; mkdir -p "$HC/logs"
scratch_install_closure bin/lane-checkpoint.sh "$HC" >/dev/null || { echo "closure install of bin/lane-checkpoint.sh failed"; exit 1; }
rbx_repo "$T/rt1"; RW="$T/rt1/wt"
printf 'bh-7921 restored work\n' > "$RW/feature.txt"
rbx_git -C "$RW" add -A && GIT_COMMITTER_DATE="@$(( $(date +%s) - 9000 ))" rbx_git -C "$RW" commit -qm 'wip: checkpoint lane' \
  && git -C "$RW" push -q origin ticket/bh-7 2>/dev/null
RB="$T/rt1/build"; mkdir -p "$RB"; : > "$RB/pipeline.log"; printf '# Plan\n' > "$RB/plan.md"
( HARNESS="$HC"; BUILD="$RB"; WT="$RW"; BRANCH=ticket/bh-7; BASE=main; PROJECT=project-5; KEY=BH-6
  export POOL_SOFT_CAP_S=7200 PS_UPTIME_S=7300 LANE_GATE_DISABLE=1 GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
  STAMP() { echo now; }; RESULT() { echo "$*" > "$BUILD/RESULT"; }
  preplan_record() { return 1; }; preplan_put() { return 1; }
  . "$DIR/bin/lib/pool-stage.sh"; ps_cap_fire execute )
grep -q "^- cap-signature: stage=execute cap=7200 tree=$(git -C "$RW" rev-parse 'HEAD^{tree}') progress=none$" "$RB/brief.md" 2>/dev/null && ok \
  || bad "RT1a: ps_cap_fire writes the signature (a clean pushed round, no commit since boot): $(cat "$RB/brief.md" 2>/dev/null) / $(cat "$RB/pipeline.log")"
reset_case
machine "$MID" BH-6 compute "$(cat "$RB/RESULT" 2>/dev/null)"
cp "$RB/brief.md" "$T/brief/$MID" 2>/dev/null
run_pool POOL_SPAWN=0
# builder-runner.sh: `jq -r '.cap_brief' "$JOB" > "$brief_f"`
jq -r '.cap_brief' "$QD/BH-6.json" > "$T/rt1-next-brief.md" 2>/dev/null
git clone -q -b ticket/bh-7 "$T/rt1/remote.git" "$T/rt1/next" 2>/dev/null && git -C "$T/rt1/next" fetch -q origin main:main 2>/dev/null
hd "$T/rt1/next" "$T/rt1-next-brief.md"; RC=$?
[ "$RC" = 0 ] && ok || bad "RT1: the next machine, on the adopted head, takes the gate hand-over: rc=$RC brief=$(head -3 "$T/rt1-next-brief.md") log=$(cat "$T/hd-build/pipeline.log") pool=$(log)"

# ══ R1: the BH-7921 replay ══════════════════════════════════════════════════
RF="$DIR/tests/fixtures/bh-9778/bh7921-rounds.tsv"
rbx_repo "$T/r1"; RW="$T/r1/wt"
printf 'bh-7921 restored work\n' > "$RW/feature.txt"
rbx_git -C "$RW" add -A && rbx_git -C "$RW" commit -qm 'wip: checkpoint restore'
FTREE=$(awk -F'\t' '!/^#/ && NF >= 6 { print $5; exit }' "$RF")
[ "$(git -C "$RW" rev-parse 'HEAD^{tree}')" = "$FTREE" ] && ok || bad "R0: the fixture checkout must have the fixture's tree $FTREE"
replay() { # replay [POOL_CAP_FORWARD value] -> "<execute rounds> <hand-overs> <further execute rounds> <alerts>"
  local ex=0 ho=0 fu=0 pending="" round stage cap after tree prog al0
  rm -f "$PDIR/BH-7921.cap-sigs"; al0=$(alerts BH-7921)
  while IFS=$'\t' read -r round stage cap after tree prog; do
    case "$round" in ''|\#*) continue ;; esac
    if [ -n "$pending" ] && hd "$RW" "$pending"; then
      ho=$((ho + 1)); break   # this machine starts after EXECUTE: the gate stage
    fi
    ex=$((ex + 1)); [ "$ho" -gt 0 ] && fu=$((fu + 1))
    printf '# Soft-cap brief — BH-7921\n- capped at stage: %s, after %ss (cap %ss)\n%s\n' "$stage" "$after" "$cap" \
      "$(pcf_sig_line "$stage" "$cap" "$tree" "$prog")" > "$T/r1-brief.md"
    KEY=BH-7921; POOL_CAP_FORWARD="${1:-1}" pool_cap_forward "CAPPED stage=$stage after=${after}s" "$T/r1-brief.md"
    pending=""
    if [ -n "$PCF_DIRECTIVE" ]; then printf '%s\n' "$PCF_DIRECTIVE" > "$T/r1-next.md"; cat "$T/r1-brief.md" >> "$T/r1-next.md"; pending="$T/r1-next.md"; fi
  done < "$RF"
  echo "$ex $ho $fu $(( $(alerts BH-7921) - al0 ))"
}
HARNESS="$HD"; P=project-5; PDIR="$HD/state/pool-cap-sigs/project-5"
say() { echo "$*" >> "$HD/say.log"; }
. "$FRAG"
R=$(replay)
[ "$R" = "1 1 0 0" ] && ok || bad "R1: the BH-7921 rounds must give 1 execute round, 1 gate hand-over, 0 further execute rounds: got '$R' (exec handover further alerts)"
R=$(replay 0)
[ "$R" = "6 0 0 1" ] && ok || bad "R1b: with POOL_CAP_FORWARD=0 all 6 rounds execute (today) and one alert is written: got '$R'"

echo "pool-cap-forward (BH-9778): $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
