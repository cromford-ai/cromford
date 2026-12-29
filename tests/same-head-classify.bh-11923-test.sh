#!/bin/bash
# hub-load: drives the whole bin/merge-conductor.sh; the rule is its wiring
# tests/same-head-classify.bh-11923-test.sh — rule B of BH-11923: at its first
# ejection a head is the culprit, innocent or unclear. The culprit gets a fix
# round and never goes back on that head; an innocent head goes back at once; an
# unclear one is tested alone one time. The report reader, the guard and the
# requeue have their own suites (same-head-rule, same-head-requeue). The rig is
# tests/lib/bh-11923-rig.sh; the comments are the live ones of #11807 and #11850.
#
#   K1  the culprit: parked, one launch, marked; the lead tool refuses the head;
#       a new approved head is queued
#   K2  a sibling is the culprit: the same head goes back with the queue command
#   K3  nobody named: tested alone once; red alone = the culprit
#   K4  red alone, but another PR alone is red on that base: not the culprit
#   K5  Mergify tested the PR alone and named it, from the QUEUED row on
#   K6  two PRs alone red on one base: wait until main moves, then requeue
#   K7  the main-red freeze: wait, then requeue
#   K8  unreadable comments or draft, and a rule that is off: no word, no mark
#   K9  a CI shard left no verdict: innocent, and never marked
#   D   the decision table (the module with its proof readers as stubs)
#   B   the brief of the fix round: the check names and the lines of the log
# ONLY=K, D or B runs one group (the default is all of them).
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/same-head-classify.bh-11923-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/verdict-fixture.sh" || exit 1
. "$(dirname "$0")/lib/bh-11923-rig.sh" || exit 1
. "$(dirname "$0")/lib/bh-11152.sh" || exit 1
vpf_export || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: same-head-classify.bh-11923: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3], got [$2]"; fi; }
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null || { echo "jq missing"; exit 1; }
unset MC_REQUEUE_REASK_S MC_REQUEUE_CONFIRM_ALERT_MIN MC_MERGIFY_REASK_S MC_MERGIFY_REQUEUE_CMD LE_REASK_S MC_SAME_HEAD_RULE MC_QC_EXEMPT QC_OK P GH_TOKEN GH_ADMIN_TOKEN _GHAA_DEFAULT_TOK JOB_ID JOB_PHASE_ID MERGIFY_CI_KEY
unset MC_SHR_SOLO_WAIT_MIN MC_BATCH_VICTIM MC_FAILED_BATCH MC_EJECT_HANDOFF BR_EJECT_LOG_BYTES MC_BATCH_EJECT_SHARED_MIN MC_BATCH_IMPACT MAIN_RED
RIG_FRAGS="bh-8186-failed-batch.sh bh-9253-batch-victim.sh bh-9695-eject-unknown.sh bh-11152-eject-handoff.sh"
only() { case "${ONLY:-$1}" in "$1") return 0 ;; esac; return 1; }

CK='Pure-logic%20gate%20fixtures'
NAMES07='Pure-logic gate fixtures, Tests, traced (shard 21/24)'
st()   { cat "$C/$1.state"; }
n()    { grep -c "$3" "$C/$1.$2"; }
cm()   { n "$1" calls '^CMD @mergifyio queue$'; }
mk_n() { n "$1" marks "^$2 $RKEY $RH1"; }
lau()  { n "$1" launch "^$RKEY mgfy$"; }
qlog() { printf '(row %s %s; calls %s; log %s)' "$(row_state)" "$(row_why)" "$(tr '\n' ',' < "$FX/calls")" "$(grep -E 'SAME_HEAD|REQUEUE|EJECT|VICTIM|FAILED_BATCH|BLOCKED' "$CLOG" | tail -5 | cut -c22-240 | tr '\n' '|')"; }
qeq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3], got [$2] $(qlog)"; fi; }
# say <pr> <draft> <title> [seconds from now] — Mergify's live comment of that PR as
# PR 31's own newest comment: this head, this draft, this leave time.
say() {
  local at; at=$(( $(date +%s) + ${4:--600} ))
  jq -c --arg h "$RH1" --arg d "$2" --arg t "$(date -u -d "@$at" +%Y-%m-%dT%H:%M:%S.470594+00:00)" --arg c "$(date -u -d "@$at" +%Y-%m-%dT%H:%M:%SZ)" \
    'map(.created_at = $c | .body |= (gsub("1e74543[0-9a-f]*|660f30e[0-9a-f]*"; $h) | gsub("draft #[0-9]+"; "draft #" + $d) | gsub("\"left_at\": \"[^\"]*\""; "\"left_at\": \"" + $t + "\"")))' \
    "$DIR/tests/fixtures/bh-11923/dequeue-$1.json" > "$FX/comments.json"
  echo "merge queue: $3" > "$FX/title-$2"
}
PAIR='batch warm-basilic-b32054 checking #31 + #32 together on main (1087967)'
ALONE='checking #31 on main (1087967)'
# out <case> — PR 31 is out of the queue, dequeued by Mergify.
out()  { rig_case "$1"; echo dequeued > "$FX/labels"; echo "ejected $RKEY $RH1" >> "$A"; }
# inq <case> — the row says QUEUED, and Mergify has just dequeued the PR.
inq()  { rig_case "$1"; echo dequeued > "$FX/labels"
  printf '%s\tQUEUED\t%s\t%s\t%s\t-\tin the merge queue\t%s\n' "$RKEY" "$(( $(date +%s) - 900 ))" "$RH1" "$RH1" "$RURL" > "$C/h/state/merge-conductor/pr-state.tsv"; }
sib()  { echo "bejsolo $RSLUG 1087967 $CK $RSLUG#77" >> "$A"; }

k1() { out k1; say 11850 11888 "checking #31 + #32 together on main (1087967)"; tk 1; tk 2
  rig_tool > "$C/tool.rc"
  echo "$RH2" > "$FX/head"; echo "$RH2" > "$C/h/builds/pool-mgfy-MG-31-202612270001/reviewed-sha"; : > "$FX/labels"; echo '[]' > "$FX/comments.json"; tk 3; }
k2() { out k2; say 11807 11919 "$PAIR"
  echo "bejv $RSLUG#32 $RH2 culprit 1087967 main 11919 $CK -" >> "$A"; tk 1; tk 2; }
k3() { out k3; say 11807 11919 "$PAIR"; tk 1
  # Mergify tests it alone, and it is red: out again, on the draft of one PR.
  echo dequeued > "$FX/labels"; say 11807 11930 "$ALONE" 60; tk 2; tk 3; }
k4() { out k4; say 11807 11919 "$PAIR"; tk 1; sib
  echo dequeued > "$FX/labels"; say 11807 11930 "$ALONE" 60; tk 2; tk 3; }
k5() { inq "k5$1"; say 11850 11888 "$ALONE"; [ "$1" = s ] && sib; tk 1; tk 2; }
k6() { out k6; say 11850 11888 "$ALONE"; sib; echo 1087967aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa > "$FX/mainsha"; tk 1
  echo 2222222aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa > "$FX/mainsha"; tk 2; }
k7() { out k7; say 11807 11919 "$PAIR"; touch "$C/h/flags/main-red-mgfy"; tk 1; rm "$C/h/flags/main-red-mgfy"; tk 2; }
k9() { inq "k9$1"; say "$2" 11919 "$PAIR"; touch "$FX/noverdict"; tk 1; tk 2; }
k8() { out "k8$1"; say 11807 11919 "$PAIR"
  case "$1" in c) touch "$FX/commentsdown" ;; d) rm "$FX/title-11919" ;; o) rig_rows '{"lane.merge-conductor.mc_same_head_rule":"0"}' ;; esac; tk 1; }

if only K; then
rig_build || exit 1
rig_go k1; rig_go k2; rig_go k3; rig_go k4; wait
use k1
qeq "K1 parked for the fix round" "$(st 1)|$(cat "$C/1.why")" "BLOCKED_HUMAN|queue-dequeued: checks (Pure-logic gate fixtures, Tests, traced (shard 5/18))"
qeq "K1 one launch over two ticks, no queue write" "$(lau 1) $(lau 2) $(n 2 calls '^\(LABEL\|CMD\|UNDEQUEUE\)')" "1 1 0"
qeq "K1 the marks: culprit, and one strike that only this head counts" "$(mk_n 1 dqwculprit) $(mk_n 1 reejected) $(mk_n 1 culpritreejected)" "1 1 1"
qeq "K1 the row stays parked" "$(st 2)|$(cut -c1-15 "$C/2.why")" "BLOCKED_HUMAN|queue-dequeued:"
qeq "K1 the PR is told once which checks failed" "$(n 2 calls 'NOTE .*Mergify named this PR as the one that broke it.*actions/runs/51752859924')" 1
grep -q "BLOCKED_AGENT queue-dequeued: .*$RURL" "$CLOG" && ok || bad "K1 the hand-off line $(qlog)"
eq "K1 the lead tool refuses this head" "$(cat "$C/tool.rc") $(grep -c 'gate=culprit' "$C/tool.out")" "3 1"
qeq "K1 a new approved head is queued" "$(st 3) $(n 3 calls '^LABEL$') $(lau 3)" "QUEUED 1 1"
use k2
qeq "K2 the same head is back, confirmed" "$(st 1) $(cm 1) $(mk_n 1 requeued) $(mk_n 1 dqwculprit)" "QUEUED 1 1 0"
qeq "K2 the PR is told why, and no launch" "$(n 1 calls 'NOTE .*draft #11919 failed .*#32') $(lau 2)" "1 0"
qeq "K2 at once: no pre-queue run first" "$(grep -c REQUEUE_PREQUEUE "$CLOG")" 0
use k3
qeq "K3 unclear: back in, alone" "$(st 1) $(n 1 calls '^OTHERLABEL queue-solo$') $(cm 1) $(mk_n 1 batchvictim)" "QUEUED 1 1 1"
qeq "K3 it was not called a culprit yet" "$(mk_n 1 dqwculprit) $(lau 1)" "0 0"
qeq "K3 red alone: the culprit, with a fix round" "$(st 2) $(mk_n 2 dqwculprit) $(lau 2)" "BLOCKED_HUMAN 1 1"
qeq "K3 no second solo test, no second launch" "$(st 3) $(cm 3) $(lau 3)" "BLOCKED_HUMAN 1 1"
use k4
qeq "K4 red alone on a red main: no culprit mark" "$(st 3) $(mk_n 3 batchvictim) $(mk_n 3 dqwculprit)" "BLOCKED_HUMAN 1 0"
rig_group "K1 to K4"

rig_go k9 b 11807; rig_go k9 n 11850; rig_go k5 a; rig_go k5 s; rig_go k6; rig_go k7; rig_go k8 c; rig_go k8 d; rig_go k8 o; wait
use k5a
qeq "K5 named and tested alone: parked in the settle pass, marked in the same tick" "$(st 1) $(lau 2) $(mk_n 1 dqwculprit)" "BLOCKED_HUMAN 1 1"
use k5s
qeq "K5 the same, main red for two PRs: no culprit mark" "$(st 2) $(mk_n 2 dqwculprit)" "BLOCKED_HUMAN 0"
use k6
qeq "K6 two PRs alone red on one base: the row waits" "$(st 1) $(mk_n 1 dqwculprit) $(lau 1) $(cm 1)" "WAIT_CI 0 0 0"
grep -q 're-queued once main moves' "$C/1.why" && ok || bad "K6 the row says what it waits for $(qlog)"
qeq "K6 main moved: back in" "$(st 2) $(mk_n 2 dqwculprit) $(cm 2)" "QUEUED 0 1"
use k7
qeq "K7 main is red: the row waits, no solo test" "$(st 1) $(mk_n 1 dqwculprit) $(mk_n 1 batchvictim) $(cm 1)" "WAIT_CI 0 0 0"
qeq "K7 the freeze is off: back in" "$(st 2) $(mk_n 2 dqwculprit) $(cm 2)" "QUEUED 0 1"
use k8o; qeq "K8 the rule is off: the path before BH-11923, and none of its marks" "$(mk_n 1 dqwculprit) $(mk_n 1 batchvictim) $(grep -c "^shr" "$A") $(grep -c SAME_HEAD_ "$CLOG")" "0 0 0 0"
for x in c d; do use "k8$x"
  qeq "K8 $x: no word, nothing written" "$(mk_n 1 dqwculprit) $(mk_n 1 batchvictim) $(cm 1) $(lau 1) $(grep -c SAME_HEAD_ "$CLOG")" "0 0 0 0 0"; done
use k9b
qeq "K9 no verdict in the batch, from the QUEUED row on: back in on the next tick" "$(st 2) $(cm 2) $(mk_n 2 dqwculprit) $(mk_n 2 batchvictim) $(lau 2)" "QUEUED 1 0 0 0"
use k9n; qeq "K9 the same with the code CHECKS_FAILED: never marked" "$(mk_n 2 dqwculprit)" 0
rig_group "K5 to K9"
U=$(cat "$T"/case-*/fx/unknown); [ -z "$U" ] && ok || bad "a call no stub knows: $U"
fi

# D — the table. dt <name> <want> [NAME=value].. — the decision, with the real
# module and bin/lib/mc-batch-eject.sh; the proof readers are stubs:
# WORD the batch word, BS the solo re-run word, BIM the impact answer, ATT extra marks
# ("+" is a space), AGE minutes since the solo re-run was first seen pending.
# <want>: "<word>|<rc>|<STATE>|<solo requeues>", then rqwait when that mark is set
dt() {
  local name="$1" want="$2" got; shift 2
  got=$( cd "$T" && env "$@" bash -c '
    M=$(mktemp -d "$PWD/m.XXXXXX"); MC_ATTEMPTS="$M/a"; MC_STATE_DIR="$M"; : > "$M/a"; : > "$M/solo"
    for x in ${ATT:-}; do echo "${x//+/ }" >> "$M/a"; done
    [ -z "${AGE:-}" ] || echo "shrsolowait k#31 h2h2h2h2 $((1000000 - AGE * 60))" >> "$M/a"
    mc_now() { echo 1000000; }; mc_log() { :; }
    mc_attempt_has() { grep -qxF "$1" "$M/a"; }; mc_attempt_put() { echo "$1" >> "$M/a"; }
    mc_attempt_tail() { sed -n "s/^$1 $2 $3 //p" "$M/a" | head -1; }
    mc_attempt_count() { grep -c "^$1 $2 $3" "$M/a"; }
    mc_shr_on() { return 0; }
    . "$1/bin/lib/mc-batch-eject.sh"; . "$1/bin/lib/mc-failed-batch.sh"
    . "$1/bin/merge-conductor.d/bh-11923-same-head.sh"
    mc_rest_var() { return 75; }
    _mc_shr_facts() { BEJ_WORD=${WORD:-bystander}; BEJ_BASE=1087967; BEJ_BRANCH=main; BEJ_DRAFT=9; BEJ_CHECKS=ci; BEJ_LINKS=-; SHR_NV=0; SHR_CODE=${CODE:-BATCH_MAX_FAILURE_RESOLUTION_ATTEMPTS}; return "${FACTS:-0}"; }
    bs_batch() { BS_SUITES=tests/a.sh; BS_BASE=108796700000; [ -z "${BS:-}" ] || echo "31 h2h2h2h2 $BS"; }
    bim_mode() { echo "${BMODE:-2}"; }; bim_verdict() { BIM_DECISION="${BIM:-bisect+unknown+-+-}"; BIM_DECISION="${BIM_DECISION//+/ }"; BIM_MEMBERS="31 32 33"; }
    mc_ejh_on() { return 0; }; mc_ejh_checks() { echo ci; }; mc_ejh_why() { echo "queue-dequeued: checks ($1)"; }; mc_ejh_line() { :; }; mc_ejh_fix_now() { :; }
    mc_transition() { :; }; bej_culprit_note() { :; }; mc_fbh_clear() { :; }; _bej_head_green() { [ "${GREEN:-1}" = 1 ]; }
    mc_bv_decide() { [ "$1" = CHECKS_FAILED ] && echo park:code || echo victim; }; _mc_bv_knob() { echo "$2"; }
    mc_bv_solo() { echo x >> "$M/solo"; [ "${SOLORC:-0}" != 1 ] || return 1; mc_attempt_put "batchvictim $3 $4"; [ "${SOLORC:-0}" = 0 ]; }
    mc_rqwait_on() { mc_attempt_has "rqwait $1 $2"; }
    mc_row_field() { [ "$2" = 2 ] && echo QUEUED || echo why; }
    PROVIDER=mergify P=p SLUG=k NUM=31 KEY=k#31 HEAD=h2h2h2h2 URL=u STATE=READY WHY="" MERGES=${MERGES:-1} VERDICT=APPROVE REVIEWED=h2h2h2h2 MSTATE=CLEAN MAIN_RED=${MR:-} MC_H=/nonexistent
    mc_shr_apply; rc=$?
    echo "$SHR_WORD|$rc|$STATE|$(grep -c . "$M/solo")$(grep -o "^rqwait" "$M/a")"' _ "$DIR" 2>&1 )
  eq "D $name" "$got" "$want"
}
if only D; then
SOLOSEEN=bejsolo+k+1087967+ci+k#31
dt "Mergify named this PR"                      "culprit|0|BLOCKED_HUMAN|0" WORD=culprit
dt "alone in the draft, seen before"            "culprit|0|BLOCKED_HUMAN|0" WORD=solo ATT=$SOLOSEEN
dt "alone, first seen: one tick for a sibling"  "wait|0|WAIT_CI|0" WORD=solo
dt "alone, and a second PR alone on that base"  "main|0|WAIT_CI|0" WORD=solo ATT="$SOLOSEEN bejsolo+k+1087967+ci+k#77"
dt "the freeze wins over Mergify's name"        "main|0|WAIT_CI|0" WORD=culprit MR=main-red
dt "the freeze was on, and is off"              "innocent|1|READY|0" WORD=culprit ATT=shrmain+k#31+h2h2h2h2
dt "the solo re-run reproduces it"              "culprit|0|BLOCKED_HUMAN|0" BS=reproduces
dt "the solo re-run is clean"                   "innocent|1|READY|0" BS=clean
dt "clean, but the head is not green"           "|1|READY|0" BS=clean GREEN=0
dt "only this PR reaches the test"              "culprit|0|BLOCKED_HUMAN|0" BIM=eject+31+ci
dt "only another PR reaches it"                 "innocent|1|READY|0" BIM=eject+32+ci
dt "several reach it, not this one"             "innocent|1|READY|0" BIM=bisect+several+32,33+ci
dt "several reach it, this one too"             "unclear|0|QUEUED|1" BIM=bisect+several+31,32+ci
dt "the map only logs (mode 1)"                 "unclear|0|QUEUED|1" BIM=eject+32+ci BMODE=1
dt "a sibling is the culprit"                   "innocent|1|READY|0" ATT=bejv+k#32+x+culprit+1087967+main+9+ci+-
dt "a culprit of another draft proves nothing"  "unclear|0|QUEUED|1" ATT=bejv+k#32+x+culprit+1087967+main+8+ci+-
dt "a culprit of another repo proves nothing"   "unclear|0|QUEUED|1" ATT=bejv+kk#32+x+culprit+1087967+main+9+ci+-
dt "the solo re-run is pending"                 "wait|0|WAIT_CI|0" BS=pending
dt "pending for 59 minutes"                     "wait|0|WAIT_CI|0" BS=pending AGE=59
dt "pending for 60 minutes"                     "unclear|0|QUEUED|1" BS=pending AGE=60
dt "pending past the settings value"            "unclear|0|QUEUED|1" BS=pending AGE=5 MC_SHR_SOLO_WAIT_MIN=5
dt "a wait that is not a number"                "wait|0|WAIT_CI|0" BS=pending AGE=5 MC_SHR_SOLO_WAIT_MIN=abc
dt "no proof at all"                            "unclear|0|QUEUED|1"
dt "unclear, the requeue is put off"            "unclear|0|WAIT_CI|1" SOLORC=1
dt "unclear, the solo requeue was refused"      "unclear|0|WAIT_CI|1rqwait" SOLORC=2
dt "unclear, merge mode off"                    "unclear|0|WAIT_CI|0" MERGES=0
dt "unclear, a code with no solo test"          "unclear|1|READY|0" CODE=CHECKS_FAILED
dt "unreadable"                                 "|1|READY|0" FACTS=2
dt "not a failed batch"                         "|1|READY|0" FACTS=1
rig_group D
fi

# B — brqd_note with the real br_ci_log: the park, the runs file and the eject
# cause are what the conductor writes; `gh` has one red batch that names PR 9.
if only B; then
b11_br_drv "$DIR" "$T" || exit 1
b11_lift "$DIR/bin/blocked-resolver.sh" "$T/ci-fns.sh" br_failed_runs br_queue_red_batch br_ci_log || exit 1
BH=f2dc9499aaaabbbbccccddddeeeeffff00001111; BU=https://github.com/o/r/pull/9
mkdir -p "$T/bb"; cat > "$T/bb/gh" <<'EOS'
#!/bin/bash
case "$*" in
  *"actions/runs?event=pull_request"*) echo '{"workflow_runs":[{"id":777,"head_branch":"mergify/merge-queue/x","status":"completed","conclusion":"failure","created_at":"2026-12-27T22:00:00Z","display_title":"merge queue: checking #8 + #9 together on main (1087967)"}]}' ;;
  "run view 777"*) [ -e "$LOGDOWN" ] && exit 1; printf 'EARLY-LINE\n%s\nFAIL: tests/x-test.sh: want 1, got 2\n' "$(head -c 7000 /dev/zero | tr '\0' .)" ;;
  *) : ;;   # no failed run on the head itself: it is green alone
esac
EOS
chmod +x "$T/bb/gh"
printf '%s\tBLOCKED_HUMAN\t1\t%s\t%s\t-\tqueue-dequeued: checks (%s)\t%s\n' 'o/r#9' "$BH" "$BH" "$NAMES07" "$BU" > "$T/rows.tsv"
brief() { # brief [NAME=value].. — prints brqd_note's rc, then the brief
  b11_br_rec "$T" '{"project":"tproj","rkey":"tproj-TP-9","fixrounds":0,"attempts":[]}'
  ( [ $# = 0 ] || export "$@"; . "$T/br-drv.sh"; . "$T/ci-fns.sh"; PATH="$T/bb:$PATH"; export LOGDOWN="$T/logdown"; MC_STATE_DIR="$T/state"
    mc_eject_runs_file() { echo /nonexistent; }; brqd_note tproj tproj-TP-9 9 "$BU"; echo "rc $?" )
  jq -r '.dequeue.brief // empty' "$T/bh/state/blocked-resolver/tproj/tproj-TP-9.json"
}
has() { case "$2" in *"$3"*) ok ;; *) bad "$1: [$3] is not in the brief: $(tail -c 400 <<<"$2")" ;; esac; }
hasnt() { case "$2" in *"$3"*) bad "$1: [$3] is in the brief" ;; *) ok ;; esac; }
B=$(brief); has "B1" "$B" "rc 0"; has "B1 the failed checks" "$B" "$NAMES07"; has "B1 the failure line of the log" "$B" "FAIL: tests/x-test.sh: want 1, got 2"
hasnt "B1 only the tail" "$B" "EARLY-LINE"
B=$(brief BR_EJECT_LOG_BYTES=20); has "B2 the settings value cuts the log" "$B" "sh: want 1, got 2"; hasnt "B2" "$B" "FAIL: tests/x-test.sh"
B=$(brief BR_EJECT_LOG_BYTES=0); has "B3 0 is off" "$B" "$NAMES07"; hasnt "B3" "$B" "FAIL: tests"; hasnt "B3" "$B" "log lines"
touch "$T/logdown"; B=$(brief); has "B4 a log that cannot be read" "$B" "log lines: not read"; has "B4 the round still starts" "$B" "rc 0"
[ "$(grep -c . "$T/vendor.txt")" = 0 ] && ok || bad "B a call no stub knows: $(cat "$T/vendor.txt")"
rig_group B
fi

echo "same-head-classify.bh-11923: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
