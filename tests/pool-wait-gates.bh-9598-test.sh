#!/bin/bash
# tests/pool-wait-gates.bh-9598-test.sh — BH-9598 (C1 of #9283): a wait
# deferral never parks on a count, the blocked-resolver skips a row whose
# blocker PR is open, and a child branch that carries an OPEN parent's commits
# opens as a draft and waits as a stack-wait.
#
# THE INCIDENT (project-6, 2026-11-06/07). TK-3660 waited on TK-3659 (PR
# #3661). The pool parked it FAILED at the 6th stand-down (about 50 minutes),
# the resolver rebuilt it while #3661 was open (deferral 7 at 04:30Z), and the
# child opened #3662 as a normal PR with the parent's commits in it.
#
#   O1-O8  wb_open_pr: the open-PR rule, pages, the cache, an unreadable list
#   S1-S6  wb_stop_line round-trips through defer_wait_key, _dfs_blocker and
#          wb_stop_record
#   W1-W8  bin/fly-pool.sh reap: a wait deferral (After, stack-wait,
#          Blocked-by) is requeued at the cap; any other deferral parks
#   P1-P7  bin/fly-pool.sh spawn: the stack-foreign stop draft (a draft PR
#          whose body has the key's stop marker) does not block the rebuild,
#          whatever the newest build record is; any other open PR does
#   J1-J2  bin/jobs-watchdog.sh deferral sweep: the same park rule
#   R1-R9  br_from_queue: a deferred row whose blocker PR is open is skipped
#   G1-G4  GPC_DRAFT=1 opens the PR as a draft on rung graphql and the REST post
#   F1-F9  bin/lib/rb/pr.sh on the #3662 git fixture: the stop
#
# No network, no LLM. Every gh, fly and GitHub REST call is a fake.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/pool-wait-gates.bh-9598-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
# ONE clock read for the file (bin/test-determinism-lint.sh).
NOW=$(date -u +%s)
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
WB="$DIR/bin/lib/wait-blocker.sh"
[ -f "$WB" ] || bad "setup: bin/lib/wait-blocker.sh is missing"

# ════ O1-O8: wb_open_pr ═════════════════════════════════════════════════════
# pr_json <number> <head ref> <title>
pr_json() { jq -nc --argjson n "$1" --arg r "$2" --arg t "$3" '{number:$n,head:{ref:$r},title:$t,draft:false}'; }
# o_run <page-dir> <key> [<key2>] -> "rc|out|reads" for one call, or two calls
# in one shell (the cache) when key2 is set.
o_run() {
  ( PAGES="$1" CALLS="$T/o-calls"; : > "$CALLS"
    gh_rest() {
      local p="${2##*page=}"; echo "$2" >> "$CALLS"
      if [ -f "$PAGES/$p.502" ]; then GH_REST_STATUS=502; return 75; fi
      if [ -f "$PAGES/$p.json" ]; then GH_REST_STATUS=200; cat "$PAGES/$p.json"; return 0; fi
      GH_REST_STATUS=200; echo '[]'; return 0
    }
    . "$WB"
    # Into files, not $( ): the cache lives in this shell.
    wb_open_pr example-org/project-6 "$2" > "$T/o-out1"; rc=$?; o=$(cat "$T/o-out1")
    if [ -n "${3:-}" ]; then wb_open_pr example-org/project-6 "$3" > "$T/o-out2"; rc=$rc,$?; o="$o/$(cat "$T/o-out2")"; fi
    printf '%s|%s|%s' "$rc" "$(printf '%s' "$o" | tr '\t' ',')" "$(grep -c . "$CALLS")" ) 2>/dev/null
}
od() { local d="$T/o-$1"; mkdir -p "$d"; shift; printf '%s\n' "$@" | jq -sc . > "$d/1.json"; printf '%s' "$d"; }
ocase() { # ocase <id> <want> <dir> <key> [key2]
  local g; g=$(o_run "$3" "$4" "${5:-}")
  [ "$g" = "$2" ] && ok || bad "$1: wb_open_pr ${4}${5:+ then $5} wants '$2', got '$g'"
}
# One process reads the list once, and keeps both answers.
D=$(od o1 "$(pr_json 890 ticket/bh-890 'BH-890: x')" "$(pr_json 77 ticket/bh-8900 'BH-8900: y')")
ocase O1 "0,1|890,ticket/bh-890/|1" "$D" BH-890 BH-891
D=$(od o2 "$(pr_json 891 ticket/bh-890-r12 'other title')")
ocase O2 "0|891,ticket/bh-890-r12|1" "$D" BH-890
D=$(od o3 "$(pr_json 892 feature/x 'BH-890: by title')")
ocase O3 "0|892,feature/x|1" "$D" BH-890
D=$(od o4 "$(pr_json 77 ticket/bh-8900 'BH-8900: y')")
ocase O4 "1||1" "$D" BH-890
D=$(od o5 "$(pr_json 78 ticket/bh-890-2 'split child')")
ocase O5 "1||1" "$D" BH-890
D=$(od o6 "$(pr_json 79 ticket/bh-890-local 'local')")
ocase O6 "1||1" "$D" BH-890
D=$(od o7 "$(pr_json 80 ticket/x 'Re BH-890: x')")
ocase O7 "1||1" "$D" BH-890
# O8: ten full pages and no short one is not an answer; a 502 is not either.
D="$T/o-o8"; mkdir -p "$D"
for p in 1 2 3 4 5 6 7 8 9 10; do
  for i in $(seq 1 100); do pr_json $((p * 1000 + i)) "ticket/zz-$p$i" "ZZ-$p$i: x"; done | jq -sc . > "$D/$p.json"
done
ocase O8 "2||10" "$D" BH-890
D="$T/o-o8b"; mkdir -p "$D"; : > "$D/1.502"
ocase O8b "2||1" "$D" BH-890
# O8c: the knob caps the pages read.
G=$(WAIT_BLOCKER_LIST_PAGES=3 o_run "$T/o-o8" BH-890)
[ "$G" = "2||3" ] && ok || bad "O8c: WAIT_BLOCKER_LIST_PAGES=3 reads 3 pages, got '$G'"
# O8d: data on page 2 (R4 uses the same shape).
D="$T/o-o8d"; mkdir -p "$D"
for i in $(seq 1 100); do pr_json "$i" "ticket/zz-$i" "ZZ-$i: x"; done | jq -sc . > "$D/1.json"
pr_json 893 ticket/bh-890-r2 'x' | jq -sc . > "$D/2.json"
ocase O8d "0|893,ticket/bh-890-r2|2" "$D" BH-890

# ════ S1-S6: the stop line ══════════════════════════════════════════════════
s_eval() { ( . "$DIR/bin/lib/deferral-after.sh"; . "$DIR/bin/lib/defer-after-stop.sh"; . "$WB"; eval "$1" ) 2>/dev/null; }
STOPL=$(s_eval 'wb_stop_line ticket/TK-3659-r2 3661 3662 main')
G=$(s_eval "defer_wait_key \"\$(wb_stop_line ticket/TK-3659-r2 3661 3662 main)\" TK-3660" | tr '\t' ',')
[ "$G" = "TK-3659,stack" ] && ok || bad "S1: defer_wait_key reads the stop line as 'TK-3659,stack', got '$G' (line: $STOPL)"
G=$(s_eval "_dfs_blocker TK-3660 \"\$(wb_stop_line ticket/TK-3659-r2 3661 3662 main)\"" | tr '\t' ',')
[ "$G" = "TK-3659,3661,stack" ] && ok || bad "S2: _dfs_blocker names the parent PR, not the draft: want 'TK-3659,3661,stack', got '$G'"
s_eval "wb_stop_record \"\$(wb_stop_line ticket/TK-3659 3661 3662 main)\"" && ok || bad "S3: wb_stop_record must accept the stop line"
G=$(s_eval 'wb_stop_line ticket/TK-3659 3661 - main')
case "$G" in *"— no PR opened;"*) ok ;; *) bad "S4: no draft URL gives 'no PR opened': $G" ;; esac
s_eval "wb_stop_record '$G'" && ok || bad "S4: the no-PR form is a stop record too"
case "$STOPL" in "BUILD_DEFERRED stack-wait: parent branch ticket/TK-3659-r2 (PR #3661 open)"*"draft PR #3662"*) ok ;;
  *) bad "S5: the -r2 parent ref is kept verbatim: $STOPL" ;; esac
s_eval "wb_stop_record 'BUILD_DEFERRED stack-wait: parent branch ticket/TK-3659 is still open and STACK_WAIT_PARENT_MERGE=all — the child builds after the parent merges'" \
  && bad "S6: the plain gates.sh stack-wait line is not a stop record" || ok
s_eval "wb_stop_record 'PR_CREATED https://github.com/x/y/pull/1 (foreign-commits)'" && bad "S6b: a PR_CREATED line is not a stop record" || ok
G=$(s_eval "wb_foreign_keys \$'foreign-commits: abc \"TK-3659.2: x\" is a commit of TK-3659.2 (#1), not of TK-3660\nforeign-commits: def \"TK-3001: y\" is a commit of TK-3001 (#2), not of TK-3660\nplan-files: is a commit of TK-9 nope\nforeign-commits: abd \"TK-3659: z\" is a commit of TK-3659 (#1), not of TK-3660'" | paste -sd, -)
[ "$G" = "TK-3659,TK-3001" ] && ok || bad "S7: wb_foreign_keys wants 'TK-3659,TK-3001' (roots, first-seen, foreign-commits lines only), got '$G'"

# ════ the pool rig (tests/pool-wait-gates.bh-9283-test.sh, with a reap) ═════
P=project-6
H="$T/h"
mkdir -p "$H/bin/lib/jobs" "$H/logs" "$H/flags" "$H/locks" "$H/env" "$H/fly" \
         "$H/state/fly" "$H/state/fly-pool/$P" \
         "$H/state/build-queue/$P" "$H/state/remote-results/$P" \
         "$H/state/pool/$P" "$H/builds" "$T/fakebin"
printf 'FLY_API_TOKEN_project-6=fixture-fly-token\n' > "$H/env/fly.env"
: > "$H/env/global.env"
printf '%s example-org/%s - - 0 local\n' "$P" "$P" > "$H/fleet.conf"
printf '3\n' > "$H/flags/fly-pool-$P"
printf 'pool-%s\n' "$P" > "$H/flags/fly-pool-app-$P"
printf '{"app":"pool-%s"}\n' "$P" > "$H/state/fly/$P.json"
printf 'registry.fly.io/pool-%s:deploy-01\n' "$P" > "$H/state/fly/$P.image"
for L in bin/result-prefix-ok.sh bin/fleet-conf.sh bin/alert-line.sh bin/lib/hold.sh bin/lib/deferral-after.sh \
         bin/lib/defer-after-stop.sh bin/lib/plan-blocked.sh bin/lib/tracker.sh bin/lib/gh-rest.sh \
         bin/lib/pool-hold-cache.sh bin/lib/stack-wait.sh bin/lib/wait-blocker.sh; do
  [ -f "$DIR/$L" ] || { bad "$L is missing"; continue; }
  ( cd "$DIR" && scratch_install_closure "$L" "$H" ) >/dev/null || { echo "setup: could not install $L"; exit 1; }
done
printf '#!/bin/bash\nexit 0\n' > "$H/bin/beat.sh"
printf '#!/bin/bash\nmkdir -p "$2"; : > "$2/global.env"; : > "$2/$1.env"; exit 0\n' > "$H/bin/fly-envbundle.sh"
printf '#!/bin/bash\nshift; exec "$@"\n' > "$T/fakebin/timeout"
printf '#!/bin/bash\nexit 0\n' > "$T/fakebin/flock"
printf '#!/bin/bash\nexit 0\n' > "$T/fakebin/sleep"
cat > "$H/bin/jobs-client.sh" <<JC
[ "\${BASH_SOURCE[0]}" = "\$0" ] && exit 1
queue_put()  { printf 'put %s\n' "\$*" >> "$T/q.log"; echo queued; }
queue_done() { printf 'done %s\n' "\$*" >> "$T/q.log"; return 0; }
JC
cat > "$T/fakebin/base64" <<'B64'
#!/bin/bash
REAL=/usr/bin/base64; [ -x "$REAL" ] || REAL=/bin/base64
DEC=0; W0=0; FILE=""
for a in "$@"; do
  case "$a" in
    -d|-D)  DEC=1 ;;
    -w0|-w) W0=1 ;;
    0)      ;;
    -*)     ;;
    *)      FILE="$a" ;;
  esac
done
GNU=0; printf 'eA==' | "$REAL" -d >/dev/null 2>&1 && GNU=1
FLAGS=()
if [ "$DEC" = 1 ]; then
  [ "$GNU" = 1 ] && FLAGS+=(-d) || FLAGS+=(-D)
elif [ "$W0" = 1 ]; then
  [ "$GNU" = 1 ] && FLAGS+=(-w0) || FLAGS+=(-b 0)
fi
if [ -n "$FILE" ]; then exec "$REAL" "${FLAGS[@]}" < "$FILE"; fi
exec "$REAL" "${FLAGS[@]}"
B64
# fly: the reaped machine's RESULT line 1 is $T/result-line.
cat > "$T/fakebin/fly" <<FLY
#!/bin/bash
echo "\$*" >> "$T/fly-calls"
case "\$*" in
  *"machine status"*) echo "State: started" ;;
  *"ssh console"*"head"*"RESULT"*) [ -s "$T/result-line" ] && cat "$T/result-line" ;;
  *"ssh console"*) : ;;
  *"ssh sftp put"*) : ;;
  *"machines list"*) echo '[]' ;;
  *"machine run"*) printf 'Machine ID: 1234567890abcd\\n' ;;
esac
exit 0
FLY
# gh: the open list is $T/open-prs.json; the per-head read for ticket/TK-3660
# answers $T/head-TK-3660.json (default: none).
cat > "$T/fakebin/gh" <<GH
#!/bin/bash
echo "\$*" >> "$T/gh-calls"
a="\$*"
if [[ "\$a" == *"--paginate"*"comments"* ]]; then echo '[]'; exit 0; fi
if [[ "\$a" != *"-i"* ]]; then
  if [[ "\$a" =~ issues/([0-9]+) ]]; then
    echo '{"state":"open","labels":[{"name":"ai-build"}],"title":"MK fixture","body":""}'; exit 0
  fi
  echo "\$a" >> "$T/realgh.log"; exit 1
fi
case "\$a" in
  *"pulls?state=open"*"head="*"ticket/TK-3660"*)
    printf 'HTTP/1.1 200 OK\\n\\n'; cat "$T/head-TK-3660.json" 2>/dev/null || echo '[]' ;;
  *"pulls?state=open"*"head="*) printf 'HTTP/1.1 200 OK\\n\\n[]\\n' ;;
  *"pulls?state=open"*) printf 'HTTP/1.1 200 OK\\n\\n'; cat "$T/open-prs.json" ;;
  *"issues?state=open"*"labels=ai-build"*)
    printf 'HTTP/1.1 200 OK\\n\\n'
    for n in 3659 3660; do
      jq -nc --argjson n "\$n" '{number:\$n,updated_at:"2026-10-20T00:00:00Z",comments:0,state:"open",title:"MK fixture",body:"",labels:[{name:"ai-build"}]}'
    done | jq -sc . ;;
  *"issues/"*"/comments?since="*) printf 'HTTP/1.1 200 OK\\n\\n[]\\n' ;;
  *"repos/example-org/project-6 "*|*"repos/example-org/project-6") printf 'HTTP/1.1 200 OK\\n\\n{"full_name":"example-org/project-6"}\\n' ;;
  *) echo "\$a" >> "$T/realgh.log"; printf 'HTTP/1.1 404 Not Found\\n\\n{}\\n' ;;
esac
exit 0
GH
chmod +x "$H/bin/"*.sh "$T/fakebin"/*

# BH-11972: a spawn needs an App token and a machine token.
. "$(dirname "$0")/lib/pool-creds.bh-11972.sh" || exit 1
pool_creds "$H"

run_pool() {
  : > "$H/logs/fly-pool.log"; : > "$T/fly-calls"; : > "$T/q.log"; : > "$T/gh-calls"
  ( export PATH="$T/fakebin:$PATH" HARNESS="$H" FLEET_CONF="$H/fleet.conf" \
           FLY_API_TOKEN_project-6=fixture-fly-token FLY_BIN_DIR="$T/fakebin" \
           DFS_NOW="$NOW" "$@"
    bash "$DIR/bin/fly-pool.sh" "$P" >/dev/null 2>&1 )
}
reset_state() {
  local p
  for p in "$H/state/build-queue/$P"/*.json \
           "$H/state/fly-pool/$P"/*.json \
           "$H/state/pool/$P"/* "$H/builds"/* "$T/head-TK-3660.json" "$T/result-line"; do
    [ -e "$p" ] && scratch_rm "$p"
  done
  : > "$H/logs/ALERTS.log"
  return 0
}
open_prs() {
  local b n=3700
  for b in "$@"; do
    n=$((n + 1))
    jq -nc --arg r "ticket/$b" --argjson n "$n" \
      '{number:$n,title:"fixture",html_url:"https://github.com/example-org/project-6/pull/\($n)",head:{ref:$r,repo:{owner:{login:"example-org"}}}}'
  done | jq -sc . > "$T/open-prs.json"
}
machine_json() { # <mid> <deferrals>
  jq -nc --arg m "$1" --argjson d "$2" \
    '{machine:$m,key:"TK-3660",ticket_id:"3660",attempt:1,deferrals:$d,deaths:0,spawned_at:"2026-11-06T22:10:00Z"}' \
    > "$H/state/fly-pool/$P/$1.json"
}
qrow() {
  jq -nc '{ticket_id:"3660",key:"TK-3660",attempt:1,deferrals:3,deaths:0,enqueued_at:"2026-11-06T13:00:00Z"}' \
    > "$H/state/build-queue/$P/TK-3660.json"
}
rec() { # rec <stamp> <age-s> <RESULT line 1>
  local d="$H/builds/pool-$P-TK-3660-$1"; mkdir -p "$d"
  printf '%s\n' "$3" > "$d/RESULT"
  touch -d "@$((NOW - $2))" "$d/RESULT"
}
QF="$H/state/build-queue/$P/TK-3660.json"
qf() { jq -r "$1" "$QF" 2>/dev/null || echo no-queue-file; }
spawned() { local c; c=$(grep -c 'machine run' "$T/fly-calls" 2>/dev/null); echo "${c:-0}"; }
# A requeue closes the row and puts it again (QROW requeue); a park closes it
# with the park reason and puts nothing.
parked() { grep -q "^done $P TK-3660 failed deferred [0-9]* times .*parked for the blocked-resolver" "$T/q.log"; }

W1L="BUILD_DEFERRED stack-wait: parent branch ticket/TK-3659 is still open and STACK_WAIT_PARENT_MERGE=all — the child builds after the parent merges"
W2L="BUILD_DEFERRED stack-wait: parent branch ticket/TK-3659-r3 is still open and TK-3660 has waited 2h of STACK_WAIT_CAP_H=24h — Blocked-by #3659; the child builds after the parent merges"
W3L="$(s_eval 'wb_stop_line ticket/TK-3659 3661 3662 main')"
W4L="BUILD_DEFERRED After: TK-3659 in flight — TK-3660 overlaps it on a non-splittable file and builds after it merges"
W5L="BUILD_DEFERRED all 3 slots busy"
W6L="BUILD_DEFERRED stack-wait: parent branch ticket/TK-3660 is still open"
W7L="BUILD_DEFERRED held at plan — the ticket says Blocked-by: see #3659"
W8L="BUILD_DEFERRED Blocked-by #3659x is a branch name"
W9L="BUILD_DEFERRED waits on the parent — Blocked-by #3659"

# ════ W1: 6 stack-wait reaps from deferrals 0 — THE BUG ═════════════════════
reset_state; open_prs TK-3659
printf '%s\n' "$W1L" > "$T/result-line"
: > "$T/w1-q.log"; : > "$T/w1-alerts"; : > "$T/w1-pool.log"
for i in 0 1 2 3 4 5; do
  [ -e "$QF" ] && scratch_rm "$QF"
  machine_json "m-w1-$i" "$i"
  run_pool
  cat "$T/q.log" >> "$T/w1-q.log"; cat "$H/logs/fly-pool.log" >> "$T/w1-pool.log"
done
cat "$H/logs/ALERTS.log" > "$T/w1-alerts"
grep -q "^done $P TK-3660 failed deferred [0-9]* times .*parked for the blocked-resolver" "$T/w1-q.log" \
  && bad "W1: THE BUG: a stack-wait row was parked FAILED: $(grep 'parked for' "$T/w1-q.log" | head -1)" || ok
[ "$(grep -c "^put $P TK-3660 3660 fly" "$T/w1-q.log")" = 6 ] && ok || bad "W1: each of the 6 reaps puts the row back (q.log: $(tr '\n' '|' < "$T/w1-q.log"))"
[ "$(qf '.deferrals')" = 6 ] && [ "$(qf '.after // "none"')" = none ] && ok \
  || bad "W1: the row stays queued with deferrals 6 and no after key (queue file: $(cat "$QF" 2>/dev/null || echo none))"
[ ! -e "$H/state/build-queue/$P/TK-3660.failed.json" ] && ok || bad "W1: no .failed.json for a wait row"
grep -q 'parked for the blocked-resolver' "$T/w1-alerts" && bad "W1: a parked ALERTS line for a wait row" || ok
grep -q 'DEFERRED TK-3660: waits for TK-3659 (stand-down 6) — row stays queued, the spawn gate holds it' "$T/w1-pool.log" && ok \
  || bad "W1: the requeue log names the wait: $(grep 'DEFERRED TK-3660' "$T/w1-pool.log" | tail -2 | tr '\n' '|')"

# ════ W2-W9: one reap from deferrals 5 ═══════════════════════════════════════
wcase() { # wcase <id> <line> <parks: yes|no>
  reset_state; open_prs TK-3659
  printf '%s\n' "$2" > "$T/result-line"
  machine_json "m-$1" 5
  run_pool
  if [ "$3" = yes ]; then
    parked && [ ! -e "$QF" ] && ok || bad "$1: '${2:0:60}' is not a wait and parks at the cap (q.log: $(tr '\n' '|' < "$T/q.log"))"
  else
    ! parked && [ "$(qf '.deferrals')" = 6 ] && ok \
      || bad "$1: '${2:0:60}' is a wait and stays queued at the cap (q.log: $(tr '\n' '|' < "$T/q.log"); queue file: $(cat "$QF" 2>/dev/null || echo none))"
  fi
}
wcase W2 "$W2L" no
wcase W3 "$W3L" no
wcase W4 "$W4L" no
[ "$(qf '.after')" = TK-3659 ] && ok || bad "W4: an After row keeps its after meta: $(cat "$QF" 2>/dev/null)"
wcase W5 "$W5L" yes
wcase W6 "$W6L" yes
wcase W7 "$W7L" yes
wcase W8 "$W8L" yes
wcase W9 "$W9L" no
[ "$(qf '.after // "none"')" = none ] && ok || bad "W9: a Blocked-by row gets no after meta: $(cat "$QF" 2>/dev/null)"

# ════ P1-P7: the self open-PR gate and the stop draft ═══════════════════════
# The gate decides on the open PR itself (lead review r7, BLOCK): a draft whose
# body carries `<!-- stack-foreign-stop: TK-3660 ` is the stop draft. The
# newest build record does not decide: a rebuild can write a newer record (all
# slots busy, an After deferral) before its PR opens.
STOP_BODY="$(printf '## Held\n\n<!-- stack-foreign-stop: TK-3660 parent=TK-3659 -->')"
DRAFT_HEAD=$(jq -nc --arg b "$STOP_BODY" '[{number:3662,html_url:"https://github.com/example-org/project-6/pull/3662",draft:true,body:$b}]')
BUILT_HEAD='[{"number":3662,"html_url":"https://github.com/example-org/project-6/pull/3662","draft":false,"body":"Refs #3660"}]'
NOMARK_HEAD='[{"number":3662,"html_url":"https://github.com/example-org/project-6/pull/3662","draft":true,"body":"Refs #3660"}]'
OTHERKEY_HEAD=$(jq -nc --arg b "<!-- stack-foreign-stop: TK-36601 parent=TK-3659 -->" '[{number:3662,html_url:"https://github.com/example-org/project-6/pull/3662",draft:true,body:$b}]')
pcase() { # pcase <id> <open list keys> <record line or -> <want spawns> <want failed: yes|no> [head json] [newer record line]
  reset_state; open_prs $2; qrow
  printf '%s\n' "${6:-$DRAFT_HEAD}" > "$T/head-TK-3660.json"
  [ "$3" = - ] || rec "$1" 600 "$3"
  [ -z "${7:-}" ] || rec "$1-newer" 60 "$7"
  run_pool
  local f=no; grep -q "^done $P TK-3660 failed.*an open PR already exists" "$T/q.log" && f=yes
  [ "$(spawned)" = "$4" ] && [ "$f" = "$5" ] && ok \
    || bad "$1: want $4 spawn(s) and failed=$5, got $(spawned) and failed=$f (q.log: $(tr '\n' '|' < "$T/q.log"); log: $(grep TK-3660 "$H/logs/fly-pool.log" | tail -3 | tr '\n' '|'))"
}
pcase P1 TK-9999 "$W3L" 1 no
grep -q 'TK-3660: the open PR is the stack-foreign stop draft — rebuilding on main' "$H/logs/fly-pool.log" && ok \
  || bad "P1: the log says why the open PR does not stop the spawn: $(grep TK-3660 "$H/logs/fly-pool.log" | tail -3 | tr '\n' '|')"
pcase P2 TK-9999 "PR_CREATED https://github.com/example-org/project-6/pull/3662" 0 yes "$BUILT_HEAD"
pcase P3 TK-3659 "$W3L" 0 no
pcase P4 TK-9999 - 0 yes "$BUILT_HEAD"
# P5: THE BLOCK. The stop record, then a newer `all 3 slots busy` record from
# the rebuild's own first try: the stop draft still lets the rebuild through.
pcase P5 TK-9999 "$W3L" 1 no "$DRAFT_HEAD" "$W5L"
# P6: a draft with no stop marker is a PR like any other, even when the newest
# record is the stop line. P7: a marker for another key does not count.
pcase P6 TK-9999 "$W3L" 0 yes "$NOMARK_HEAD"
pcase P7 TK-9999 "$W3L" 0 yes "$OTHERKEY_HEAD"
# P8: the per-tick bulk listing (2+ queued rows) fills the PR cache with no
# per-key read; it carries the stop marker too.
reset_state; qrow
jq -nc '{ticket_id:"9998",key:"TK-9998",attempt:1,deferrals:0,deaths:0,enqueued_at:"2026-11-06T13:00:00Z"}' > "$H/state/build-queue/$P/TK-9998.json"
jq -nc --arg b "$STOP_BODY" '[{number:3662,title:"TK-3660: fixture",draft:true,body:$b,html_url:"https://github.com/example-org/project-6/pull/3662",head:{ref:"ticket/TK-3660",repo:{owner:{login:"example-org"}}}}]' > "$T/open-prs.json"
rec P8 600 "$W3L"
run_pool
grep -q 'PR bulk read: 1 open PRs' "$H/logs/fly-pool.log" \
  && grep -q 'TK-3660: the open PR is the stack-foreign stop draft — rebuilding on main' "$H/logs/fly-pool.log" \
  && ! grep -q "^done $P TK-3660 failed.*an open PR already exists" "$T/q.log" && ok \
  || bad "P8: the bulk listing lets the stop draft through (q.log: $(tr '\n' '|' < "$T/q.log"); log: $(grep -E 'TK-3660|bulk' "$H/logs/fly-pool.log" | tail -4 | tr '\n' '|'))"
[ -e "$H/state/build-queue/$P/TK-9998.json" ] && scratch_rm "$H/state/build-queue/$P/TK-9998.json"

# ════ J1-J2: bin/jobs-watchdog.sh deferral sweep ════════════════════════════
J="$T/j"
mkdir -p "$J/logs" "$J/locks" "$J/state" "$J/flags" "$J/bin/lib/jobs" "$J/env" "$J/fakebin"
for L in bin/jobs-watchdog.sh bin/jobs-client.sh bin/lib/deferral-after.sh; do
  ( cd "$DIR" && scratch_install_closure "$L" "$J" ) >/dev/null || { echo "setup: could not install $L"; exit 1; }
done
printf '#!/bin/bash\nexit 0\n' > "$J/bin/lane-alert.sh"; chmod +x "$J/bin/lane-alert.sh"
cat > "$J/fakebin/curl" <<'EOF'
#!/bin/bash
URL="${!#}"; BODY=""; METHOD=GET
while [ $# -gt 0 ]; do
  case "$1" in -X) METHOD="$2"; shift 2;; --data-binary) BODY="$2"; shift 2;; *) shift;; esac
done
printf '%s %s %s\n' "$METHOD" "$URL" "$BODY" >> "$REQ_SINK"
case "$URL" in
  */api/jobs\?status=running*)  printf '{"jobs":[]}\n200\n' ;;
  */api/queue\?status=claimed*) printf '{"queue":[]}\n200\n' ;;
  */api/queue\?status=done*)    cat "$QUEUE_DONE_JSON"; printf '\n200\n' ;;
  */api/queue\?status=failed*)  printf '{"queue":[]}\n200\n' ;;
  */api/queue)                  printf '{"queued":{"status":"queued"}}\n201\n' ;;
  *)                            printf '{}\n404\n' ;;
esac
EOF
chmod +x "$J/fakebin/curl"
jcase() { # jcase <id> <reason> <want: requeue|park>
  jq -nc --arg r "$2" '{queue:[{project:"project-6",ticket_key:"TK-3660",ticket_id:"3660",status:"done",target:"fly",attempt:1,claimed_by:"pool-project-6",enqueued_at:"2026-11-06T22:00:00Z",reason:$r,meta:"{\"deferrals\":5}"}]}' > "$J/done.json"
  rm -f "$J/req.log" "$J/logs/ALERTS.log" "$J/logs/jobs-watchdog.log" "$J/state/jobs-watchdog-deferred.txt"
  ( export PATH="$J/fakebin:$PATH" HARNESS="$J" HARNESS_SECRET=test-secret JOBS_URL=https://jobs.invalid \
           REQ_SINK="$J/req.log" QUEUE_DONE_JSON="$J/done.json"
    bash "$J/bin/jobs-watchdog.sh" >/dev/null 2>&1 )
  grep -q "queue-defer-$3 project-6/TK-3660" "$J/logs/jobs-watchdog.log" 2>/dev/null && ok \
    || bad "$1: '${2:0:60}' wants queue-defer-$3 (log: $(grep queue-defer "$J/logs/jobs-watchdog.log" 2>/dev/null | tr '\n' '|'))"
}
jcase J1 "$W1L" requeue
grep -q 'POST .*/api/queue ' "$J/req.log" && ok || bad "J1: the wait row is re-queued: $(grep POST "$J/req.log" | head -2)"
jcase J2 "$W5L" park

# ════ R1-R9: br_from_queue ═══════════════════════════════════════════════════
RH="$T/rh"; mkdir -p "$RH/state/build-queue/project-6" "$RH/logs" "$RH/bin/lib"
for L in bin/lib/deferral-after.sh bin/lib/wait-blocker.sh; do
  ( cd "$DIR" && scratch_install_closure "$L" "$RH" ) >/dev/null || bad "setup: could not install $L"
done
printf '#!/bin/bash\n[ "$2" = repo ] && echo example-org/project-6\n' > "$RH/bin/fleet-conf.sh"; chmod +x "$RH/bin/fleet-conf.sh"
# shellcheck source=tests/lib/br-corpus.sh
. "$DIR/tests/lib/br-corpus.sh" || exit 1
br_corpus "$DIR" "$T/br-corpus.sh" || exit 1
fn() { awk -v f="$1" '$0 ~ "^"f"\\(\\) \\{" {p=1} p{print} p&&/^}$/{exit}' "$T/br-corpus.sh"; }
{ fn br_rkey; fn br_from_queue; } > "$T/q.sh"
grep -q '^br_from_queue() {' "$T/q.sh" && ok || bad "setup: could not extract br_from_queue"
RSTACK="deferred 6 times (BUILD_DEFERRED stack-wait: parent branch ticket/TK-3659 is still open and STACK_WAIT_PARENT_MERGE=all — the child builds after the parent merges) — parked for the blocked-resolver"
# rrun <rows.tsv> <pages dir> [VAR=value...] -> sets ROUT, RCALLS, RLOG
rrun() {
  local rows="$1" pages="$2"; shift 2
  : > "$T/r-calls"; : > "$RH/logs/blocked-resolver.log"
  ROUT=$(env H="$RH" ONLY="" ROWS="$rows" PAGES="$pages" CALLS="$T/r-calls" LOG="$RH/logs/blocked-resolver.log" "$@" bash -c '
    STAMP() { echo TS; }
    queue_list() { cat "$ROWS"; }
    gh_rest() {
      local p="${2##*page=}"; echo "$2" >> "$CALLS"
      if [ -f "$PAGES/$p.502" ]; then GH_REST_STATUS=502; return 75; fi
      if [ -f "$PAGES/$p.json" ]; then GH_REST_STATUS=200; cat "$PAGES/$p.json"; return 0; fi
      GH_REST_STATUS=200; echo "[]"; return 0
    }
    . "$0"; br_from_queue' "$T/q.sh" 2>/dev/null)
  RCALLS=$(grep -c . "$T/r-calls"); RLOG=$(cat "$RH/logs/blocked-resolver.log")
}
rrow() { printf 'project-6\tMK-3660\t3660\tfailed\tfly\t1\t-\t-\t%s\t%s\n' "$1" "${2:--}" > "$T/r-rows.tsv"; }
ROPEN=$(od r-open "$(pr_json 3661 ticket/TK-3659 'TK-3659: parent')")
RNONE=$(od r-none "$(pr_json 3999 ticket/TK-9999 'TK-9999: other')")
R502="$T/o-r502"; mkdir -p "$R502"; : > "$R502/1.502"
rcase() { # rcase <id> <want line kind: skip|pool-deferred-max|pool-died-twice> <want calls>
  local got=skip
  grep -q "pool-deferred-max	-	-	TK-3660" <<<"$ROUT" && got=pool-deferred-max
  grep -q "pool-died-twice	-	-	TK-3660" <<<"$ROUT" && got=pool-died-twice
  [ "$(grep -c . <<<"$ROUT")" -le 1 ] || got="$got+extra"
  [ "$got" = "$2" ] && [ "$RCALLS" = "$3" ] && ok \
    || bad "$1: want $2 with $3 gh_rest call(s), got $got with $RCALLS (out: $ROUT; log: $RLOG)"
}
rrow "$RSTACK"; rrun "$T/r-rows.tsv" "$ROPEN"; rcase R1 skip 1
[ "$(grep -c 'skip queue project-6/TK-3660: waits on TK-3659 (PR #3661 open) — the pool owns wait rows' <<<"$RLOG")" = 1 ] && ok \
  || bad "R1: one skip log line naming the blocker and its PR: $RLOG"
rrow "$RSTACK"; rrun "$T/r-rows.tsv" "$RNONE"; rcase R2 pool-deferred-max 1
rrow "$RSTACK"; rrun "$T/r-rows.tsv" "$R502"; rcase R3 skip 1
grep -q 'the open-PR list did not answer — skipped this tick' <<<"$RLOG" && ok || bad "R3: the unreadable log line: $RLOG"
R4P="$T/o-r4"; mkdir -p "$R4P"; cp "$T/o-o8d/1.json" "$R4P/1.json"
pr_json 3661 ticket/TK-3659-r2 'x' | jq -sc . > "$R4P/2.json"
rrow "deferred 6 times (BUILD_DEFERRED After: TK-3659 in flight — x) — parked for the blocked-resolver"; rrun "$T/r-rows.tsv" "$R4P"; rcase R4 skip 2
rrow "deferred 6 times (BUILD_DEFERRED overlap on bin/x.sh with a very long reason that the 120 c" '{"deferrals":6,"after":"TK-3659"}'
rrun "$T/r-rows.tsv" "$ROPEN"; rcase R5 skip 1
rrow "deferred 6 times (BUILD_DEFERRED all 3 slots busy) — parked for the blocked-resolver"; rrun "$T/r-rows.tsv" "$ROPEN"; rcase R6 pool-deferred-max 0
rrow "$RSTACK"; rrun "$T/r-rows.tsv" "$ROPEN" BR_SKIP_OPEN_BLOCKER=0; rcase R7 pool-deferred-max 0
rrow "pool machine died 2 times (BUILD_DEFERRED stack-wait: parent branch ticket/TK-3659 is still open)"; rrun "$T/r-rows.tsv" "$ROPEN"; rcase R8 pool-died-twice 0
echo '{"key":"TK-3660"}' > "$RH/state/build-queue/project-6/TK-3660.failed.json"
rrow "$RSTACK"; rrun "$T/r-rows.tsv" "$ROPEN"; rcase R9 skip 1
scratch_rm "$RH/state/build-queue/project-6/TK-3660.failed.json"
grep -q 'ALERTS' <<<"$RLOG" && bad "R9: the skip writes no ALERTS line" || ok

# ════ G1-G4: GPC_DRAFT ═══════════════════════════════════════════════════════
GH2="$T/g"; mkdir -p "$GH2/fakebin"
cat > "$GH2/fakebin/gh" <<GH
#!/bin/bash
printf '%s\n' "\$*" >> "$GH2/argv"
case "\$*" in
  "pr create"*) echo "https://github.com/example-org/project-6/pull/3662" ;;
  *"-X POST"*) printf 'HTTP/1.1 201 Created\\n\\n{"html_url":"https://github.com/example-org/project-6/pull/3662"}\\n' ;;
esac
exit 0
GH
chmod +x "$GH2/fakebin/gh"; echo body > "$GH2/body.md"
grun() { # grun <graphql|rest> [GPC_DRAFT value or -]
  : > "$GH2/argv"
  ( export PATH="$GH2/fakebin:$PATH" HARNESS="$GH2"; [ "${2:--}" = - ] || export GPC_DRAFT="$2"
    . "$DIR/bin/lib/gh-pr-create.sh" 2>/dev/null
    if [ "$1" = graphql ]; then _gpc_ladder example-org/project-6 ticket/TK-3660 main "TK-3660: x" "$GH2/body.md" "$GH2/err" "$GH2/plog" t
    else _gpc_rest_post example-org/project-6 ticket/TK-3660 main "TK-3660: x" "$GH2/body.md"; fi ) >/dev/null 2>&1
  head -1 "$GH2/argv"
}
G=$(grun graphql 1); case "$G" in "pr create"*"--draft"*) ok ;; *) bad "G1: GPC_DRAFT=1 adds --draft on rung graphql: $G" ;; esac
G=$(grun rest 1); case "$G" in *"-X POST"*"draft=true"*) ok ;; *) bad "G2: GPC_DRAFT=1 adds draft=true on the REST post: $G" ;; esac
G=$(grun graphql -); case "$G" in "pr create"*"--draft"*) bad "G3: no GPC_DRAFT, no --draft: $G" ;; "pr create"*) ok ;; *) bad "G3: rung graphql did not run: $G" ;; esac
G=$(grun rest 0); case "$G" in *"draft"*) bad "G4: GPC_DRAFT=0 sends no draft field: $G" ;; *"-X POST"*) ok ;; *) bad "G4: the REST post did not run: $G" ;; esac

# ════ F1-F9: bin/lib/rb/pr.sh on the #3662 fixture ══════════════════════════
FH="$T/fh"; mkdir -p "$FH/catalog"
scratch_install_closure bin/pr-self-check.sh "$FH" >/dev/null || { echo "FAIL: closure of bin/pr-self-check.sh"; exit 1; }
( cd "$DIR" && scratch_install_closure bin/lib/wait-blocker.sh "$FH" ) >/dev/null || bad "setup: could not install bin/lib/wait-blocker.sh"
awk -F'\t' '$1 == "foreign-commits" || /^#/' "$DIR/catalog/pr-self-check.tsv" > "$FH/catalog/pr-self-check.tsv"
grep -q '^foreign-commits' "$FH/catalog/pr-self-check.tsv" && ok || bad "setup: no foreign-commits row in catalog/pr-self-check.tsv"
SPAN="$T/pr-span.sh"
awk 'index($0, "# >>> pr create call") {f=1} f {print} index($0, "# <<< stack foreign supersede (BH-9598)") {exit}' "$DIR/bin/lib/rb/pr.sh" > "$SPAN"
grep -q '# <<< stack foreign supersede (BH-9598)' "$SPAN" && ok || bad "setup: bin/lib/rb/pr.sh has no '# <<< stack foreign supersede (BH-9598)' block after '# >>> pr create call'"
R="$T/repo"; mkdir -p "$R"
git -C "$R" init -q -b main
git -C "$R" remote add origin https://github.com/example-org/project-6.git
echo a > "$R/a.txt"; git -C "$R" add -A; git -C "$R" commit -qm M0
git -C "$R" checkout -qb ticket/TK-3659
echo p1 > "$R/p.txt"; git -C "$R" add -A; git -C "$R" commit -qm "TK-3659: parent one"
echo p2 >> "$R/p.txt"; git -C "$R" commit -qam "TK-3659: parent two"
git -C "$R" checkout -qb ticket/TK-3660
echo c > "$R/c.txt"; git -C "$R" add -A; git -C "$R" commit -qm "TK-3660: child"
git -C "$R" checkout -q main; git -C "$R" checkout -qb ticket/TK-3660-utf
echo u > "$R/u.txt"; git -C "$R" add -A; git -C "$R" commit -qm "UTF-8: decode"; git -C "$R" commit -q --allow-empty -m "TK-3660: child"
# ticket/TK-3660-two: the TK-3659 commits, then a copied TK-3001 commit. The
# first-parent log is newest first, so TK-3001 is the first foreign key seen.
git -C "$R" checkout -q ticket/TK-3659; git -C "$R" checkout -qb ticket/TK-3660-two
git -C "$R" commit -q --allow-empty -m "TK-3001: other, copied"
git -C "$R" commit -q --allow-empty -m "TK-3660: child"
FOOT=$'---\nPlan: harness build x.\n\n🤖 Generated with [Claude Code](https://claude.com/claude-code)'
# frun <case> <branch> <base> <open list keys (comma) or 502> <draft url, d (the default #3662) or - (none)> [VAR=value...]
#   Sources the pr.sh span on <branch> with the open phase as delivered; sets
#   FRC and FB (the build dir).
frun() {
  local id="$1" br="$2" base="$3" open="$4" url="$5"; shift 5
  [ "$url" = d ] && url=https://github.com/example-org/project-6/pull/3662
  FB="$T/fb-$id"; mkdir -p "$FB"; : > "$FB/gh-stderr.log"
  printf 'Refs #3660\n\n## Why\nx\n\n%s\n' "$FOOT" > "$FB/body-src.md"; cp "$FB/body-src.md" "$FB/pr-body.md"
  echo '{"title":"child","body":""}' > "$FB/ticket-meta.json"
  git -C "$R" checkout -q "$br"
  ( cd "$R" && env HARNESS="$FH" BUILD="$FB" BASE="$base" BASE_MAIN=main PROJECT=project-6 KEY=TK-3660 BRANCH="$br" \
      PR_SELF_CHECK_CATALOG="$FH/catalog/pr-self-check.tsv" OPEN="$open" URL="$url" ALERTS="$FB/ALERTS.log" \
      EVIDENCE_SECTION="" FIX_MODEL=fix-x PRSH="$PRSH" "$@" bash -c '
      set -uo pipefail
      STAMP() { echo TS; }
      RESULT() { printf "%s\n" "$1" > "$BUILD/RESULT"; }
      GH_LIVE() { :; }; HOLD_STAGE_CHECK() { :; }; RB_TOKEN_REDACT() { :; }; RB_HOLD_GATE() { return 0; }
      PR_BODY_FOR() { cat "$BUILD/body-src.md"; }
      CC() { echo "CC $*" >> "$BUILD/cc.log"; }
      gh_pr_create_ladder() { echo "ladder GPC_DRAFT=${GPC_DRAFT:-unset} head=$2 base=$3" >> "$BUILD/create.log"; cp "$5" "$BUILD/created-body.md"; [ "$URL" = - ] || echo "$URL"; }
      gh() { echo "gh $*" >> "$BUILD/gh.log"; }
      gh_rest() {
        echo "gh_rest $*" >> "$BUILD/rest.log"
        case "$2" in
          *"pulls?state=open&per_page=100"*)
            [ "$OPEN" = 502 ] && { GH_REST_STATUS=502; return 75; }
            GH_REST_STATUS=200
            local k n=3660 out="[]"
            for k in ${OPEN//,/ }; do n=$((n + 1))
              out=$(jq -c --arg r "ticket/$k" --argjson n "$n" ". + [{number:\$n,head:{ref:\$r},title:\"x\",draft:false}]" <<<"$out"); done
            printf "%s\n" "$out"; return 0 ;;
          *"pulls?state=open&head="*)
            GH_REST_STATUS=200; cat "$BUILD/head-prs.json" 2>/dev/null || echo "[]"; return 0 ;;
        esac
        GH_REST_STATUS=404; return 44
      }
      gh_rest_comment() { echo "comment $1 $2 $(cat "$3")" >> "$BUILD/closed.log"; }
      gh_rest_close() { echo "close $1 $2 $3" >> "$BUILD/closed.log"; }
      [ -s "$BUILD/head-prs.json.in" ] && cp "$BUILD/head-prs.json.in" "$BUILD/head-prs.json"
      # _pr_body_insert as delivered (defined above the span in pr.sh)
      eval "$(awk "/^_pr_body_insert\\(\\) \\{/{f=1} f{print} f && /^}\$/{exit}" "$PRSH")"
      if [ -n "${PHASE:-}" ]; then
        eval "$(awk "/^_pr_self_check_prepush\\(\\) \\{/{f=1} f{print} f && /^}\$/{exit}" "$PRSH")"
        _pr_self_check_prepush "$BUILD/pr-body.md" "$PHASE"
        echo "PSC_STACK_STOP=${PSC_STACK_STOP:-}" >> "$BUILD/phase.log"; exit 0
      fi
      . "$0"
      echo "inbuild-lead-review ran" >> "$BUILD/after.log"
      echo "merge-queue step ran" >> "$BUILD/after.log"
      exit 0' "$SPAN" ) > "$FB/out" 2>&1
  FRC=$?
}
export PRSH="$DIR/bin/lib/rb/pr.sh"
fstop() { # fstop <id> <want: stop|nostop> [<want parent PR in the line>]
  local rl; rl=$(head -1 "$FB/RESULT" 2>/dev/null)
  if [ "$2" = stop ]; then
    [ "$FRC" = 3 ] && ( . "$WB"; wb_stop_record "$rl" ) && [ ! -s "$FB/after.log" ] \
      && grep -q 'GPC_DRAFT=1' "$FB/create.log" 2>/dev/null && ok \
      || bad "$1: want the stop (rc 3, a stop RESULT, a draft create, no review or queue step): rc $FRC, RESULT '$rl', create '$(cat "$FB/create.log" 2>/dev/null)', after '$(cat "$FB/after.log" 2>/dev/null)', out $(tail -3 "$FB/out" | tr '\n' '|')"
    [ -z "${3:-}" ] || case "$rl" in *"(PR #$3 open)"*) ok ;; *) bad "$1: the stop line names parent PR #$3: $rl" ;; esac
  else
    [ "$FRC" = 0 ] && [ ! -e "$FB/RESULT" ] && grep -q 'GPC_DRAFT=unset' "$FB/create.log" 2>/dev/null \
      && grep -q 'merge-queue step ran' "$FB/after.log" 2>/dev/null && ok \
      || bad "$1: want no stop (rc 0, no RESULT, a plain create, the later steps run): rc $FRC, RESULT '$(cat "$FB/RESULT" 2>/dev/null)', create '$(cat "$FB/create.log" 2>/dev/null)', out $(tail -3 "$FB/out" | tr '\n' '|')"
  fi
}
# F1: the #3662 case — parent TK-3659 open as PR #3661.
frun F1 ticket/TK-3660 main TK-3659 d
fstop F1 stop 3661
G=$(head -1 "$FB/RESULT" 2>/dev/null)
case "$G" in *"draft PR #3662"*) ok ;; *) bad "F1: the stop line names the draft #3662: $G" ;; esac
[ "$( ( . "$DIR/bin/lib/deferral-after.sh"; defer_wait_key "$G" TK-3660 ) | tr '\t' ',')" = "TK-3659,stack" ] && ok \
  || bad "F1: the pool reads the stop RESULT as a stack wait on TK-3659: $G"
grep -q '<!-- stack-foreign-stop: TK-3660 parent=TK-3659 -->' "$FB/created-body.md" 2>/dev/null \
  && grep -q "^## Held: this branch carries an open parent's commits" "$FB/created-body.md" && ok \
  || bad "F1: the draft body carries the held section and the marker: $(cat "$FB/created-body.md" 2>/dev/null | tail -8 | tr '\n' '|')"
grep -q 'pr self-check: this branch carries commits of TK-3659, whose PR is open or unreadable (3661)' "$FB/pipeline.log" 2>/dev/null && ok || bad "F1: pipeline.log names the stop: $(cat "$FB/pipeline.log" 2>/dev/null)"
grep -qx 'open tries=2 verdict=refused rules=foreign-commits' "$FB/self-check-prepush.txt" 2>/dev/null && ok || bad "F1: the rec line keeps its BH-6393 shape: $(cat "$FB/self-check-prepush.txt" 2>/dev/null)"
grep -q 'gh pr ready --undo' "$FB/gh.log" 2>/dev/null && ok || bad "F1: a created or adopted PR is set back to draft: $(cat "$FB/gh.log" 2>/dev/null)"
grep -q 'ALERTS\|PR CREATE FAILED' "$FB/ALERTS.log" 2>/dev/null && bad "F1: the stop writes no ALERTS line" || ok
# F2: the create returns no URL — the line says no PR opened.
frun F2 ticket/TK-3660 main TK-3659 -
case "$(head -1 "$FB/RESULT" 2>/dev/null)" in *"no PR opened"*) ok ;; *) bad "F2: no url, the line says 'no PR opened': $(cat "$FB/RESULT" 2>/dev/null)" ;; esac
[ "$FRC" = 3 ] && ok || bad "F2: the stop still exits 3 with no PR (rc $FRC)"
# F3: parent merged (no open PR) — no stop.
frun F3 ticket/TK-3660 main TK-9999 d
fstop F3 nostop
# F4: the list is unreadable — fail closed, stop with PR #?.
frun F4 ticket/TK-3660 main 502 d
fstop F4 stop '?'
# F5: a UTF-8: subject is another prefix — no refusal, no stop.
frun F5 ticket/TK-3660-utf main TK-3659 d
fstop F5 nostop
# F6: base is the parent branch (a real stack) — no refusal, no stop.
frun F6 ticket/TK-3660 ticket/TK-3659 TK-3659 d
fstop F6 nostop
# F7: STACK_FOREIGN_DRAFT=0 — no stop.
frun F7 ticket/TK-3660 main TK-3659 d STACK_FOREIGN_DRAFT=0
fstop F7 nostop
# F8: the edit phase never stops; the open phase of the same fixture does.
frun F8e ticket/TK-3660 main TK-3659 d PHASE=edit
grep -qx 'PSC_STACK_STOP=' "$FB/phase.log" 2>/dev/null && ok || bad "F8: the edit phase sets no stop: $(cat "$FB/phase.log" 2>/dev/null; tail -3 "$FB/out")"
frun F8o ticket/TK-3660 main TK-3659 d PHASE=open
grep -q '^PSC_STACK_STOP=TK-3659' "$FB/phase.log" 2>/dev/null && ok || bad "F8: the open phase sets the stop: $(cat "$FB/phase.log" 2>/dev/null; tail -3 "$FB/out")"
# F9: two foreign keys, TK-3001 (seen first) has no open PR and TK-3659 is
# open as #3661 — the stop names TK-3659.
frun F9 ticket/TK-3660-two main TK-3659 d
fstop F9 stop 3661
case "$(head -1 "$FB/RESULT" 2>/dev/null)" in *"parent branch ticket/TK-3659 "*) ok ;; *) bad "F9: the stop names the open key TK-3659: $(cat "$FB/RESULT" 2>/dev/null)" ;; esac

# F10: the rebuild on ticket/TK-3660-r2 closes the stop draft, and only it.
git -C "$R" checkout -q main; git -C "$R" merge -q --no-ff --no-edit ticket/TK-3659 >/dev/null 2>&1
git -C "$R" checkout -qb ticket/TK-3660-r2
echo c > "$R/c.txt"; git -C "$R" add -A; git -C "$R" commit -qm "TK-3660: child"
FB="$T/fb-F10"; mkdir -p "$FB"
jq -nc '[{number:3662,draft:true,body:"x\n<!-- stack-foreign-stop: TK-3660 parent=TK-3659 -->\n"},
         {number:3663,draft:false,body:"<!-- stack-foreign-stop: TK-3660 parent=TK-3659 -->"},
         {number:3664,draft:true,body:"no marker"}]' > "$FB/head-prs.json.in"
frun F10 ticket/TK-3660-r2 main TK-9999 https://github.com/example-org/project-6/pull/3700
fstop F10 nostop
[ "$(grep -c '^close example-org/project-6 3662 pulls' "$FB/closed.log" 2>/dev/null)" = 1 ] \
  && ! grep -q '^close .* 366[34] ' "$FB/closed.log" && grep -q '^comment example-org/project-6 3662 Superseded by https://github.com/example-org/project-6/pull/3700' "$FB/closed.log" && ok \
  || bad "F10: the rebuild closes draft #3662 (with a comment) and nothing else: $(tr '\n' '|' < "$FB/closed.log" 2>/dev/null)"
# F11: after the parent merges, the rebuilt branch carries no parent commit
# outside main and passes foreign-commits.
N=$(git -C "$R" log main..ticket/TK-3660-r2 --format=%s | grep -c '^TK-3659')
[ "$N" = 0 ] && ok || bad "F11: the rebuilt child carries $N TK-3659 commit(s) outside main"
printf 'Refs #3660\n' > "$T/f11-body.md"
OUT=$(PR_SELF_CHECK_CATALOG="$FH/catalog/pr-self-check.tsv" bash "$FH/bin/pr-self-check.sh" check --repo "$R" --base main --head ticket/TK-3660-r2 --body "$T/f11-body.md" --key TK-3660 --only '^foreign-commits$' 2>&1); RC=$?
[ "$RC" = 0 ] && ! grep -q '^REFUSE' <<<"$OUT" && ok || bad "F11: foreign-commits refuses the rebuilt child (rc $RC): $OUT"

echo "pool-wait-gates.bh-9598: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
