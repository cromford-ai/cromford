#!/bin/bash
# tests/resolver-per-tick-scale.bh-11290-test.sh — BH-11290 (#9557 item 4): a
# saturated resolver tick records how many PRs it left waiting, and the next
# tick's rung budget scales with that count.
#
# THE INCIDENT (#9557): six PRs were red on CI and parked to the resolver. The
# ci-red ladder starts a fix round, but every tick ended `reason=budget` with a
# fixed BR_PER_TICK, so the round never reached them.
#
#   S1-S12  brps_scale, pure, globals set here (the plan's decision table)
#   W1-W7   brps_wait_line, pure
#   D1-D7   driven ticks: a scratch harness, the real bin/blocked-resolver.sh,
#           its modules and every bin/blocked-resolver.d fragment, a gh on PATH
#           answered from fixture files, and a jobs client that records each
#           rung. 0 network calls: GH_TOKEN is empty and every vendor binary is
#           a stub. Each D case seeds its own state with SEED and CLEAN.
#
# Run from anywhere: tests/resolver-per-tick-scale.bh-11290-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "FAIL: jq missing"; exit 1; }
FRAG="$DIR/bin/blocked-resolver.d/bh-11290-per-tick-scale.sh"
[ -r "$FRAG" ] || bad "the fragment bin/blocked-resolver.d/bh-11290-per-tick-scale.sh is missing"
# ONE clock read for the whole file (bin/test-determinism-lint.sh).
NOW=$(date -u +%s)
ISO() { date -u -d "@$((NOW - ${1:-0}))" '+%Y-%m-%dT%H:%M:%SZ'; }

# ============================================================================
# S. brps_scale, pure.
# ============================================================================
# sc <label> <PER_TICK> <carry> <file content|-> <want EFF> <want lines> [VAR=val...]
#   file content uses \t and \n escapes (printf %b); `-` = no file.
SD="$T/s"; mkdir -p "$SD"
sc() {
  local lab="$1" pt="$2" carry="$3" content="$4" want="$5" wantl="$6" got lines
  shift 6
  scratch_rm "$SD/st"; mkdir -p "$SD/st"; : > "$SD/say"
  [ "$content" = - ] || printf '%b' "$content" > "$SD/st/.saturation.tsv"
  got=$(env -u BR_ONLY_PR -u BR_PER_TICK_SCALE_X -u BR_PER_TICK_SCALE_PER "$@" \
        FRAG="$FRAG" SAY="$SD/say" STD="$SD/st" PT="$pt" CI="$carry" bash -c '
    say() { printf "%s\n" "$*" >> "$SAY"; }
    . "$FRAG" || exit 9
    PER_TICK="$PT"; CARRY_IN="$CI"; EFF_PER_TICK=$(( PT + CI )); ST="$STD"; ONLY=""
    brps_scale; echo "$? $EFF_PER_TICK $BRPS_ADDED"' 2>/dev/null)
  lines=$(grep -c '^PER_TICK_SCALE: the last tick left' "$SD/say")
  case "$got" in
    "0 $want "*) [ "$lines" = "$wantl" ] || bad "$lab: $lines PER_TICK_SCALE line(s), want $wantl: [$(cat "$SD/say")]" ;;
    *) bad "$lab: [rc EFF ADDED] = [$got], want EFF $want: [$(cat "$SD/say")]"; return 0 ;;
  esac
  ok
}
sc S1-default-scale       4 0 'waiting\t6\tbudget\n'        7  1
grep -q 'PER_TICK_SCALE: the last tick left 6 park(s) waiting (reason=budget); rung budget 4 -> 7 (BR_PER_TICK=4, carry 0, +3, cap 3x)' "$SD/say" \
  && ok || bad "S1 the PER_TICK_SCALE line names the counts: [$(cat "$SD/say")]"
sc S2-cap-3x              4 0 'waiting\t40\tbudget\n'       12 1
sc S3-ceil-edge           4 0 'waiting\t1\tbudget\n'        5  1
sc S4-nothing-waits       4 0 'waiting\t0\tbudget\n'        4  0
sc S5-wall-bound          4 2 'waiting\t6\ttick-budget\n'   6  0
sc S6-kill                4 0 'waiting\t6\tbudget\n'        4  0 BR_PER_TICK_SCALE_X=0
sc S7-zero-lane           0 0 'waiting\t6\tbudget\n'        0  0
sc S8-no-file             4 0 -                             4  0
sc S9-bad-count           4 0 'waiting\tabc\tbudget\n'      4  0
sc S10-old-file           4 0 'streak\t3\talerted\t0\n'     4  0
sc S11-one-pr-run         4 0 'waiting\t6\tbudget\n'        4  0 BR_ONLY_PR=o/r#1
sc S12-bad-per            4 0 'waiting\t6\tbudget\n'        7  1 BR_PER_TICK_SCALE_PER=x
[ "$(grep -c "BR_PER_TICK_SCALE_PER='x' is not a whole number" "$SD/say")" = 1 ] && ok \
  || bad "S12 one say line for the bad BR_PER_TICK_SCALE_PER: [$(cat "$SD/say")]"
# S13: the wait line sits after the streak and rungs lines, as the driver writes it.
sc S13-after-rungs        4 0 'streak\t1\talerted\t0\nrungs\tp1\t4\nwaiting\t6\tbudget\n' 7 1
# S14: BR_PER_TICK_SCALE_X=1 caps at BR_PER_TICK: nothing to add.
sc S14-x1                 4 0 'waiting\t6\tbudget\n'        4  0 BR_PER_TICK_SCALE_X=1
# S15: an out-of-range X falls back to 3, with one say line.
sc S15-x-too-big          4 0 'waiting\t40\tbudget\n'       12 1 BR_PER_TICK_SCALE_X=11
grep -q "BR_PER_TICK_SCALE_X='11' is not a whole number in 0..10" "$SD/say" && ok \
  || bad "S15 one say line for the out-of-range X: [$(cat "$SD/say")]"
# S16: a project run reads its own file, never the fleet file.
scratch_rm "$SD/st"; mkdir -p "$SD/st"
printf 'waiting\t6\tbudget\n' > "$SD/st/.saturation.tsv"
S16=$(FRAG="$FRAG" STD="$SD/st" bash -c 'say() { :; }; . "$FRAG"
  PER_TICK=4; CARRY_IN=0; EFF_PER_TICK=4; ST="$STD"; ONLY=p1; brps_scale; printf "%s" "$EFF_PER_TICK"
  printf "waiting\t2\tbudget\n" > "$STD/.saturation-p1.tsv"; brps_scale; printf " %s" "$EFF_PER_TICK"')
[ "$S16" = "4 5" ] && ok || bad "S16 a project run reads .saturation-<project>.tsv only: [$S16]"

# ============================================================================
# W. brps_wait_line, pure.
# ============================================================================
# wl <label> <want stdout> <BREAKAT> <DONE_KEYS> <STOPREASON> <row>...
#   row: "<project>:<rkey>". "<project>:" is a row that ends after its project
#   field: the driver's tab read folds empty fields, so that is the row shape
#   whose rkey reads empty.
wl() {
  local lab="$1" want="$2" ba="$3" dk="$4" sr="$5" got
  shift 5
  got=$(FRAG="$FRAG" BA="$ba" DK="$dk" SR="$sr" bash -c '
    say() { printf "%s\n" "$*" >&2; }
    . "$FRAG" || exit 9
    TAB=$(printf "\t"); CANDS=()
    for r in "$@"; do
      if [ -z "${r#*:}" ]; then CANDS+=("conductor${TAB}${r%%:*}"); continue; fi
      CANDS+=("conductor${TAB}${r%%:*}${TAB}${r#*:}${TAB}why${TAB}https://github.com/o/r/pull/1${TAB}-${TAB}TK-1${TAB}900")
    done
    BREAKAT="$BA"; DONE_KEYS="$DK"; STOPREASON="$SR"; N=1; EFF_PER_TICK=1; SAT_STREAK=1
    brps_wait_line' _ "$@" 2>/dev/null)
  [ "$got" = "$(printf '%b' "$want")" ] && ok || bad "$lab: [$got], want [$(printf '%b' "$want")]"
}
wl W1-three-keys   'waiting\t3\tbudget'      1 " "        budget      a:k0 a:k1 b:k2 c:k3
wl W2-two-heads    'waiting\t1\tbudget'      1 " "        budget      a:k0 a:k1 a:k1
wl W3-done-dup     'waiting\t1\tbudget'      1 " a/k1 "   budget      a:k1 a:k1 b:k2
wl W4-wall-bound   'waiting\t3\ttick-budget' 0 " "        tick-budget a:k1 b:k2 c:k3
wl W5-no-break     'waiting\t0\tbudget'      "" " "       budget      a:k1 b:k2
wl W6-empty-rkey   'waiting\t1\tbudget'      0 " "        budget      a: b:k2
W7ROWS=(); for i in $(seq 1 501); do W7ROWS+=("p$((i % 7)):k$i"); done
wl W7-501-keys     'waiting\t501\tbudget'    0 " "        budget      "${W7ROWS[@]}"
W8=$(FRAG="$FRAG" bash -c 'say() { printf "%s\n" "$*" >&2; }; . "$FRAG"
  TAB=$(printf "\t"); CANDS=("c${TAB}a${TAB}k1" "c${TAB}b${TAB}k2"); BREAKAT=1; DONE_KEYS=" a/k1 "
  STOPREASON=budget; N=1; EFF_PER_TICK=1; SAT_STREAK=2; brps_wait_line >/dev/null' 2>&1)
[ "$W8" = "SATURATED_WAIT: waiting=1 reason=budget rungs=1/1 streak=2" ] && ok \
  || bad "W8 the SATURATED_WAIT line goes to say, not stdout: [$W8]"

# ============================================================================
# D. Driven ticks. The real lane in a scratch harness.
# ============================================================================
H="$T/h"
mkdir -p "$H/bin/lib" "$H/logs" "$H/state" "$H/flags" "$H/locks" "$H/env" "$H/builds" \
         "$H/state/merge-conductor" "$T/fakebin" "$T/repos" "$T/issues"
scratch_install_closure bin/blocked-resolver.sh "$H" >/dev/null || { echo "FAIL: closure install"; exit 1; }
cp "$DIR/bin/fleet-conf.sh" "$DIR/bin/project-of.sh" "$DIR/bin/box-for.sh" "$H/bin/"
mkdir -p "$H/bin/blocked-resolver.d" && cp "$DIR"/bin/blocked-resolver.d/*.sh "$H/bin/blocked-resolver.d/"
chmod +x "$H/bin/"*.sh
for I in 1 2 3 4 5; do printf 'p%s o/p%s - - 2 box-p%s 192.0.2.%s\n' "$I" "$I" "$I" "$I"; done > "$H/fleet.conf"
: > "$H/env/global.env"
for f in beat.sh deploy-request.sh checks-run.sh pool-cap.sh run-build.sh agent-call.sh lane-alert.sh alert-line.sh; do
  printf '#!/bin/bash\nexit 0\n' > "$H/bin/$f"; chmod +x "$H/bin/$f"
done
cat > "$T/fakebin/gh" <<EOF
#!/bin/bash
N=\$(printf '%s' "\$*" | sed -nE 's#.*/(pull|pulls|issues)/([0-9]+).*#\2#p' | head -1)
case "\$*" in
  *"-i -X "*)
    GHT="$T"
    printf 'ticket/ts-%s' "\$N" > "$T/prbranch"
    printf 'TK-%s: a thing' "\$N" > "$T/prtitle"
    printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' > "$T/prhead"
    . "$DIR/tests/lib/gh-rest-stub.sh"; gh_rest_stub "\$@" ;;
  *"issues/"*"/comments"*) echo '[]' ;;
  *"repos/"*"/issues/"*)
    cat "$T/issues/\$N.json" 2>/dev/null || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; } ;;
  *"pr close"*|*"pr comment"*|*"issue comment"*) exit 0 ;;
  *"--json state"*)        echo OPEN ;;
  *"/pulls/"*)             echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa ticket/ts-\$N" ;;
  *"--json headRefOid,headRefName"*) echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa ticket/ts-\$N" ;;
  *"--json headRefName"*)  echo "ticket/ts-\$N" ;;
  *"--json headRefOid"*)   echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ;;
  *"pr list"*"--state merged"*) : ;;
  *) echo "" ;;
esac
exit 0
EOF
chmod +x "$T/fakebin/gh"
printf '#!/bin/bash\nexit 0\n' > "$T/fakebin/flock"; chmod +x "$T/fakebin/flock"
printf '#!/bin/bash\nexit 0\n' > "$T/fakebin/br-ssh"; chmod +x "$T/fakebin/br-ssh"
export PATH="$T/fakebin:$PATH"
export GH_TOKEN=""
cat > "$H/bin/jobs-client.sh" <<EOF
queue_put() { printf '%s\n' "\$*" >> "$T/queue.txt"; echo queued; }
queue_done() { printf 'done %s\n' "\$*" >> "$T/queue.txt"; return 0; }
queue_list() { return 1; }
EOF
for I in 1 2 3 4 5; do mkdir -p "$H/state/build-queue/p$I"; touch "$H/flags/fly-pool-p$I"; done
# Each ticket has a local build-queue record, so br_park_time dates the park
# from the file and never asks the builds-of-record ledger (a jobs API read).
for n in 1 2 3 4 5 6; do
  jq -nc --argjson n "$n" --arg c "$(ISO 604800)" \
    '{number:$n,state:"open",labels:[{name:"ai-build"}],title:("TK-\($n): a parked ticket"),body:"## Scope",created_at:$c}' > "$T/issues/$n.json"
done
PRS="$H/state/merge-conductor/pr-state.tsv"
# park <project> <n> <age s> [ci-red] — one conductor row. A ci-red park is the
# RED_TWICE shape the conductor writes (br_ladder_class red-twice = ci-red).
park() {
  printf '{}\n' > "$H/state/build-queue/$1/TK-$2.json"
  if [ "${4:-}" = ci-red ]; then
    printf 'o/%s#%s\tRED_TWICE\t%s\tabc123\tabc123\t-\tred-twice: CI red again on the same head after one rerun\thttps://github.com/o/%s/pull/%s\n' "$1" "$2" "$((NOW - $3))" "$1" "$2" >> "$PRS"
  else
    printf 'o/%s#%s\tBLOCKED_HUMAN\t%s\tabc123\tabc123\t-\tmerge-failed-twice: gh pr merge refused\thttps://github.com/o/%s/pull/%s\n' "$1" "$2" "$((NOW - $3))" "$1" "$2" >> "$PRS"
  fi
}
unpark() { local tmp="$PRS.tmp"; grep -v "^o/$1#$2	" "$PRS" > "$tmp"; mv -f "$tmp" "$PRS"; }
CLEAN() { scratch_rm "$H/state/blocked-resolver"
          scratch_rm "$H/state/merge-conductor/handoff-released"
          : > "$PRS"; : > "$T/queue.txt"
          : > "$H/logs/blocked-resolver.log"; rm -f "$H/logs/ALERTS.log"; : > "$T/run.log"; }
BRENV=()
RUN() { ( HARNESS="$H" FLEET_CONF="$H/fleet.conf" REPOS_ROOT="$T/repos" \
           BR_SSH="$T/fakebin/br-ssh" env BR_PER_TICK=1 BR_REBUILDS_PER_TICK=60 ${BRENV[*]:+"${BRENV[@]}"} \
           bash "$H/bin/blocked-resolver.sh" "$@" >>"$T/run.log" 2>&1 ) || true; }
LOG="$H/logs/blocked-resolver.log"
SAT="$H/state/blocked-resolver/.saturation.tsv"
# mark — the log line count now, so a later check reads only the next tick's lines.
mark() { wc -l < "$LOG"; }
since() { tail -n +"$(( $1 + 1 ))" "$LOG"; }
tickline() { grep 'tick: candidates=' <<<"$(since "$1")" | tail -1; }
WANT_WAIT=$(printf 'waiting\t2\tbudget')

# D1 + D2 + D3 + D6: three parks in p1, p2, p3; p3's is ci-red. BR_PER_TICK=1.
CLEAN; park p1 1 9000; park p2 2 8000; park p3 3 7000 ci-red
M0=$(mark); RUN
T1=$(tickline "$M0")
case "$T1" in *"rungs=1/1 reason=budget"*) ok ;; *) bad "D1 tick 1 is a budget tick at 1/1: [$T1]; run.log: $(tail -3 "$T/run.log")" ;; esac
grep -qxF "$WANT_WAIT" "$SAT" 2>/dev/null && ok || bad "D1 .saturation.tsv holds 'waiting 2 budget': [$(cat "$SAT" 2>/dev/null)]"
[ "$(grep -c 'SATURATED_WAIT:' "$LOG")" = 1 ] && grep -q 'SATURATED_WAIT: waiting=2 reason=budget rungs=1/1 streak=1$' "$LOG" && ok \
  || bad "D1 exactly 1 'SATURATED_WAIT: waiting=2 reason=budget rungs=1/1 streak=1': [$(grep SATURATED_WAIT "$LOG")]"
# The conductor moves p1 on (its rebuild superseded the PR), so tick 2 sees
# the two parks tick 1 left waiting.
unpark p1 1
M1=$(mark); RUN
T2=$(tickline "$M1")
case "$T2" in *"rungs=2/2 "*) ok ;; *) bad "D2 tick 2 spends 2 of a scaled budget of 2: [$T2]" ;; esac
grep -q '^p2 TK-2 2 fly ' "$T/queue.txt" && ok || bad "D2 p2's park got its rebuild row in tick 2: [$(cat "$T/queue.txt")]"
grep -q 'p3/o-p3-3 \[red-twice/ci-red\]: ladder rung:' <<<"$(since "$M1")" && ok \
  || bad "D2 the ci-red park got its ladder rung in tick 2: [$(grep 'p3/' <<<"$(since "$M1")" | tail -3)]"
[ "$(grep -c 'PER_TICK_SCALE:' <<<"$(since "$M1")")" = 1 ] \
  && grep -q 'PER_TICK_SCALE: the last tick left 2 park(s) waiting (reason=budget); rung budget 1 -> 2 (BR_PER_TICK=1, carry 0, +1, cap 3x)' "$LOG" && ok \
  || bad "D3 exactly 1 PER_TICK_SCALE line naming 1 -> 2: [$(grep PER_TICK_SCALE "$LOG")]"
# D6: tick 2 drained, so the file is the plain streak 0 line, and tick 3 (a
# budget tick again) does not scale.
[ "$(cat "$SAT" 2>/dev/null)" = "$(printf 'streak\t0\talerted\t0')" ] && ok \
  || bad "D6 a drained tick rewrites the file without a waiting line: [$(cat "$SAT" 2>/dev/null)]"
park p1 1 9000; park p4 4 6000
M2=$(mark); RUN
T3=$(tickline "$M2")
case "$T3" in *"rungs=1/1 reason=budget"*) ok ;; *) bad "D6 the tick after a drained tick is not scaled: [$T3]" ;; esac
grep -q 'PER_TICK_SCALE:' <<<"$(since "$M2")" && bad "D6 no PER_TICK_SCALE line after a drained tick" || ok

# D4: the fragment off (BR_OPT_OFF): today's behaviour.
CLEAN; park p1 1 9000; park p2 2 8000; park p3 3 7000 ci-red
BRENV=(BR_OPT_OFF=bh-11290-per-tick-scale)
RUN; unpark p1 1; M1=$(mark); RUN
BRENV=()
T2=$(tickline "$M1")
case "$T2" in *"rungs=1/1 reason=budget"*) ok ;; *) bad "D4 with the fragment off tick 2 stays at 1/1: [$T2]" ;; esac
grep -q 'PER_TICK_SCALE:\|SATURATED_WAIT:' "$LOG" && bad "D4 no PER_TICK_SCALE or SATURATED_WAIT line with the fragment off" || ok
grep -q '^waiting' "$SAT" 2>/dev/null && bad "D4 no waiting line with the fragment off: [$(cat "$SAT")]" || ok
grep -qxF "$(printf 'streak\t2\talerted\t0')" "$SAT" 2>/dev/null && ok || bad "D4 with the fragment off the saturated arm still writes its file (streak 2): [$(cat "$SAT" 2>/dev/null)]"

# D5: 5 parks, BR_PER_TICK_SCALE_X=2. Tick 1 leaves 4 waiting; tick 2 is capped
# at 2 rungs, stops on the budget again, and the streak reads through the line.
CLEAN; park p1 1 9000; park p2 2 8000; park p3 3 7000; park p4 4 6000; park p5 5 5000
BRENV=(BR_PER_TICK_SCALE_X=2)
RUN
grep -qxF "$(printf 'waiting\t4\tbudget')" "$SAT" 2>/dev/null && ok || bad "D5 tick 1 leaves 4 waiting: [$(cat "$SAT" 2>/dev/null)]"
unpark p1 1; M1=$(mark); RUN
BRENV=()
T2=$(tickline "$M1")
case "$T2" in *"rungs=2/2 reason=budget"*) ok ;; *) bad "D5 tick 2 is capped at 2x: [$T2]" ;; esac
grep -qxF "$(printf 'streak\t2\talerted\t0')" "$SAT" 2>/dev/null && grep -qxF "$WANT_WAIT" "$SAT" && ok \
  || bad "D5 the file holds streak 2 and a new 'waiting 2 budget' line: [$(cat "$SAT" 2>/dev/null)]"

# D7: a project run writes its own file; the fleet tick after it does not read it.
CLEAN; park p1 1 9000; park p1 6 8000
RUN p1
grep -qxF "$(printf 'waiting\t1\tbudget')" "$H/state/blocked-resolver/.saturation-p1.tsv" 2>/dev/null && ok \
  || bad "D7 the project run writes 'waiting 1 budget' into .saturation-p1.tsv: [$(cat "$H/state/blocked-resolver/.saturation-p1.tsv" 2>/dev/null)] tick: $(grep 'tick:' "$LOG" | tail -1)"
grep -q '^waiting' "$SAT" 2>/dev/null && bad "D7 the fleet file has no waiting line: [$(cat "$SAT")]" || ok
M1=$(mark); RUN
grep -q 'PER_TICK_SCALE:' <<<"$(since "$M1")" && bad "D7 the fleet tick does not scale from a project file" || ok

echo "resolver-per-tick-scale.bh-11290: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
