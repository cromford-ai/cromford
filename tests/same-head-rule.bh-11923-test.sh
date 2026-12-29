#!/bin/bash
# hub-load: G5 drives the real bin/lead-enqueue.sh; the rule is its wiring
# tests/same-head-rule.bh-11923-test.sh — rule B of BH-11923: a PR that failed
# its merge batch goes back in the queue only with a new head.
#
# The report reader (bin/lib/mc-dequeue-report.sh), on live Mergify comments
# saved in tests/fixtures/bh-11923/ (#11807 and #11813 left batch draft #11919
# together and nobody was named; #11850 failed alone and was named):
#   R1  bej_parse_dequeue      draft, named, checks and run links, bound to the head
#   R2  bej_eject_runs_parse   one line per failing check, with the run link
#   R3  fbh_parse              code, left sha, draft, checks
#   R4  fr_dequeue_batch       draft, run ids, comment key; rc 2 when the report
#                              names fewer checks than it counts, or a check
#                              that is not an Actions run
#   R5  the text format of before the change parses as before, beside a report
#       that cannot be read too
#   R6  MC_SAME_HEAD_RULE=0, or no reader lib: the answers of before BH-11923
#   R7  bej_verdict end to end on the live comments and draft titles
# The guard (mc_same_head_hold, bin/lib/mc/queue.sh), with every write recorded:
#   G1  a head marked culprit: both queue writers answer rc 4 and write nothing
#   G2  another head of that PR, and the same head of another PR, are not held
#   G3  MC_QC_EXEMPT=train|console passes
#   G4  the knob: no row = on, row 0 = off, a non-number = on, env 0 = off;
#       the row turns the report reader off and on with the guard
#   G5  bin/lead-enqueue.sh holds the head at gate=culprit (rc 3, 0 writes),
#       and queues a new head
# W: the marks each answer of mc_requeue_mergify leaves (the writer alone).
# F: a failed requeue says if a later tick asks again (mc_rq_failed_next). The
# requeue through the whole conductor is tests/same-head-requeue.bh-11923-test.sh.
# No network: gh, curl and wget are stubs, and an unknown call is recorded.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/same-head-rule.bh-11923-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/verdict-fixture.sh" || exit 1
. "$(dirname "$0")/lib/bh-11923-rig.sh" || exit 1
vpf_export || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: same-head-rule.bh-11923: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3], got [$2]"; fi; }
command -v jq >/dev/null || { echo "jq missing"; exit 1; }
unset MC_REQUEUE_REASK_S MC_REQUEUE_CONFIRM_ALERT_MIN MC_MERGIFY_REASK_S MC_MERGIFY_REQUEUE_CMD LE_REASK_S MC_SAME_HEAD_RULE MC_QC_EXEMPT QC_OK P GH_TOKEN GH_ADMIN_TOKEN _GHAA_DEFAULT_TOK JOB_ID JOB_PHASE_ID MERGIFY_CI_KEY

SLUG=example-org/cromford
FX="$DIR/tests/fixtures/bh-11923"
H07=1e745434cdc553ff3a0c0d784f68614c0ffc5350
H13=ca3aaf19e12fab293097d7b479cc672c5f24a078
H50=660f30e957bf07facf4a490a2818fa083b450da1
NEWH=$(printf 'd%.0s' $(seq 40))
RUN=https://github.com/example-org/cromford/actions/runs
CK2='Pure-logic%20gate%20fixtures,Tests%2C%20traced%20(shard%2021/24)'
L2="$RUN/52178592225/job/161362650687,$RUN/52178592225/job/161352294821"
TAB=$'\t'
for n in 11807 11813 11850; do [ -s "$FX/dequeue-$n.json" ] || bad "fixture $n is missing"; done

# ════════════════════════════════════════════════════════════════════════════
# R — the report reader
# ════════════════════════════════════════════════════════════════════════════
# p <lib-dir> <function> [args] — one parser in a clean shell. $COMMENTS is the
# comments answer; the ledger, the log and the draft titles are in $T/r.
mkdir -p "$T/r"
p() {
  local libs="$1"; shift
  COMMENTS="${COMMENTS:-}" R="$T/r" bash -c '
    set -uo pipefail
    libs="$1"; shift
    MC_ATTEMPTS="$R/attempts"; MC_STATE_DIR="$R/state"; HARNESS="$R/none"; export HARNESS
    touch "$MC_ATTEMPTS"
    mc_log() { :; }
    mc_attempt_has() { grep -qxF "$1" "$MC_ATTEMPTS"; }
    mc_attempt_put() { echo "$1" >> "$MC_ATTEMPTS"; }
    mc_rest_var() { local __o="$1" __v="" __rc=0; shift; __v=$("$@") || __rc=$?; printf -v "$__o" "%s" "$__v"; return "$__rc"; }
    gh_rest_issue_comments() { cat "$COMMENTS"; }
    gh_rest() { [ -s "$R/title-${2##*/}" ] || return 44; jq -nc --arg t "$(cat "$R/title-${2##*/}")" "{title: \$t}"; }
    . "$libs/mc-foreign-red.sh" || exit 97
    . "$libs/mc-batch-eject.sh" || exit 97
    . "$libs/mc-failed-batch.sh" || exit 97
    verdict() { bej_verdict "$@"; printf "%s %s %s %s\n" "$BEJ_WORD" "${BEJ_DRAFT:--}" "${BEJ_BASE:--}" "${BEJ_CHECKS:--}"; }
    "$@"' _ "$libs" "$@"
}
L="$DIR/bin/lib"
C07=$(cat "$FX/dequeue-11807.json"); C13=$(cat "$FX/dequeue-11813.json"); C50=$(cat "$FX/dequeue-11850.json")

# R1
eq "R1 #11807" "$(p "$L" bej_parse_dequeue "$C07" "$H07"; echo "rc $?")" "11919${TAB}0${TAB}$CK2${TAB}$L2
rc 0"
eq "R1 #11813" "$(p "$L" bej_parse_dequeue "$C13" "$H13"; echo "rc $?")" "11919${TAB}0${TAB}$CK2${TAB}$L2
rc 0"
eq "R1 #11850 is named" "$(p "$L" bej_parse_dequeue "$C50" "$H50" | cut -f1,2)" "11888${TAB}1"
eq "R1 another head is rc 1" "$(p "$L" bej_parse_dequeue "$C07" "$NEWH"; echo "rc $?")" "rc 1"

# R2
eq "R2 #11807" "$(p "$L" bej_eject_runs_parse "$C07" "$SLUG"; echo "rc $?")" \
"$RUN/52178592225/job/161362650687 (Pure-logic gate fixtures on draft #11919, dequeued 2026-12-27T22:03:51Z)
$RUN/52178592225/job/161352294821 (Tests, traced (shard 21/24) on draft #11919, dequeued 2026-12-27T22:03:51Z)
rc 0"

# R3
eq "R3 #11807" "$(p "$L" fbh_parse "$C07"; echo "rc $?")" "BATCH_MAX_FAILURE_RESOLUTION_ATTEMPTS${TAB}1e74543${TAB}11919${TAB}$CK2
rc 0"
eq "R3 #11813" "$(p "$L" fbh_parse "$C13" | cut -f1-3)" "BATCH_MAX_FAILURE_RESOLUTION_ATTEMPTS${TAB}ca3aaf1${TAB}11919"
eq "R3 #11850" "$(p "$L" fbh_parse "$C50" | cut -f1-3)" "CHECKS_FAILED${TAB}660f30e${TAB}11888"

# rpt <comments> <jq filter> — the comments with their report object changed.
rpt() {
  jq --arg m '<!-- mergify:report ' "map(.body |= (split(\"\n\") | map(if startswith(\$m)
    then \$m + (ltrimstr(\$m) | rtrimstr(\" -->\") | fromjson | $2 | tojson) + \" -->\" else . end) | join(\"\n\")))" <<<"$1"
}
# R4
fr() { printf '%s' "$1" > "$T/r/comments"; COMMENTS="$T/r/comments" p "$L" fr_dequeue_batch "$SLUG" 1 "$2"; echo "rc $?"; }
eq "R4 #11807" "$(fr "$C07" "$H07")" "11919${TAB}52178592225${TAB}8131575016@$(jq -r '.[0].updated_at' <<<"$C07")
rc 0"
eq "R4 another head is rc 1" "$(fr "$C07" "$NEWH")" "rc 1"
eq "R4 a short check list is unreadable" "$(fr "$(rpt "$C07" '.failing_checks_count = 3')" "$H07")" "rc 2"
eq "R4 a check with no Actions run is unreadable" "$(fr "$(rpt "$C07" '.failing_checks[1].url = "https://vercel.com/x"')" "$H07")" "rc 2"
eq "R4 a check with no url is unreadable" "$(fr "$(rpt "$C07" 'del(.failing_checks[1].url)')" "$H07")" "rc 2"
eq "R4 a report with no failing checks has no run" "$(fr "$(rpt "$C07" 'del(.failing_checks, .failing_checks_count)')" "$H07" | cut -f1,2)" "11919${TAB}-
rc 0"
eq "R1 a check with no url keeps its place" "$(p "$L" bej_parse_dequeue "$(rpt "$C07" 'del(.failing_checks[0].url)')" "$H07" | cut -f4)" "-,$RUN/52178592225/job/161352294821"

# R5 — old <head> <named> [report line]: the comment format of before the change.
old() {
  local id="" b; [ "$2" = 1 ] && id=" · identified as the failing PR"
  b=$(printf -- '<!---\n-*- Mergify Payload -*-\n{"version": 1, "state": "dequeued", "dequeue_reason": {"code": "CHECKS_FAILED"}}\n-*- Mergify Payload End -*-\n-->\n%s\n- ❌ **Checks failed** · on draft #20%s\n- 🚫 **Left the queue** — `2026-10-13 01:00 UTC` · at `%s`\n## Reason\nFailing checks:\n- ❌ [`ci, one`](%s/9/job/1)\n## Hint\nfix it\n' "${3:-}" "$id" "$1" "$RUN")
  jq -nc --arg b "$b" '[{id: 5, created_at: "2026-10-13T01:00:00Z", updated_at: "2026-10-13T01:00:00Z", user: {login: "mergify[bot]"}, body: $b}]'
}
OLDW="20${TAB}1${TAB}ci%2C%20one${TAB}$RUN/9/job/1"
for x in "" '<!-- mergify:report {"broken -->' '<!-- mergify:report {"state":"dequeued","timeline":"x"} -->' '<!-- mergify:report [] -->'; do
  O=$(old "$H07" 1 "$x")
  eq "R5 bej_parse_dequeue [$x]" "$(p "$L" bej_parse_dequeue "$O" "$H07")" "$OLDW"
  eq "R5 bej_eject_runs_parse [$x]" "$(p "$L" bej_eject_runs_parse "$O" "$SLUG")" "$RUN/9/job/1 (ci, one on draft #20, dequeued 2026-10-13T01:00:00Z)"
  eq "R5 fbh_parse [$x]" "$(p "$L" fbh_parse "$O")" "CHECKS_FAILED${TAB}$H07${TAB}20${TAB}ci%2C%20one"
  eq "R5 fr_dequeue_batch [$x]" "$(fr "$O" "$H07")" "20${TAB}9${TAB}5@2026-10-13T01:00:00Z
rc 0"
done
# A person's text never counts as a report: only a line that starts with the marker does.
Q=$(jq '.[0].body |= sub("<!-- mergify:report "; "> <!-- mergify:report ")' <<<"$C07")
eq "R5 a quoted report is not a report" "$(p "$L" bej_parse_dequeue "$Q" "$H07"; echo "rc $?")" "rc 1"

# R6 — off: the live comments give today's answers (rc 1, and - for the sha and the draft).
mkdir -p "$T/nolib"; cp "$L"/mc-batch-eject.sh "$L"/mc-failed-batch.sh "$L"/mc-foreign-red.sh "$L"/deployment.sh "$T/nolib/" # scratch-closure: ok the reader lib is left out on purpose
r6() { # r6 <label> <lib-dir>
  eq "R6 $1: bej_parse_dequeue" "$(p "$2" bej_parse_dequeue "$C07" "$H07"; echo "rc $?")" "rc 1"
  eq "R6 $1: bej_eject_runs_parse" "$(p "$2" bej_eject_runs_parse "$C07" "$SLUG"; echo "rc $?")" "rc 1"
  eq "R6 $1: fbh_parse" "$(p "$2" fbh_parse "$C07" | cut -f1-3)" "BATCH_MAX_FAILURE_RESOLUTION_ATTEMPTS${TAB}-${TAB}-"
  eq "R6 $1: the text format still parses" "$(p "$2" bej_parse_dequeue "$(old "$H07" 1)" "$H07")" "$OLDW"
}
export MC_SAME_HEAD_RULE=0; r6 "rule off" "$L"; unset MC_SAME_HEAD_RULE
r6 "no lib" "$T/nolib"

# R7 — the live draft titles.
echo "merge queue: batch warm-basilic-b32054 checking #11807 + #11813 together on main (1087967)" > "$T/r/title-11919"
echo "merge queue: checking #11850 on main (1087967)" > "$T/r/title-11888"
v() { : > "$T/r/attempts"; COMMENTS="$FX/dequeue-$1.json" p "$L" verdict "$SLUG" "$1" "$SLUG#$1" "$2"; }
eq "R7 #11807: nobody named, a bystander word" "$(v 11807 "$H07")" "bystander 11919 1087967 $CK2"
eq "R7 #11813" "$(v 11813 "$H13")" "bystander 11919 1087967 $CK2"
eq "R7 #11850: tested alone" "$(v 11850 "$H50" | cut -d' ' -f1-3)" "solo 11888 1087967"
echo "merge queue: checking #11850 + #11851 together on main (1087967)" > "$T/r/title-11888"
eq "R7 #11850 named in a batch of 2: the culprit" "$(v 11850 "$H50" | cut -d' ' -f1-3)" "culprit 11888 1087967"

rig_group R

# ════════════════════════════════════════════════════════════════════════════
# G — the guard
# ════════════════════════════════════════════════════════════════════════════
TPL="$T/tpl"; mkdir -p "$TPL/env" "$TPL/logs" "$TPL/state/merge-conductor" "$TPL/config/mergify/repos" "$T/fakebin" "$T/reg/catalog"
for s in bin/lead-enqueue.sh bin/jobs-client.sh bin/lib/lane-gate.sh; do
  scratch_install_closure "$s" "$TPL" >/dev/null || bad "closure install: $s"
done
: > "$TPL/env/global.env"
printf 'slug=%s\nqueue_mode=parallel\n' "$SLUG" > "$TPL/config/mergify/repos/cromford.conf"
cp -r "$DIR/catalog/lanes.d" "$T/reg/catalog/"
bash "$DIR/bin/lanes-build.sh" --root "$T/reg" --write >/dev/null 2>"$T/reg.err" || bad "registry compose: $(cat "$T/reg.err")"
cp "$DIR/tests/lib/rest-emit.sh" "$T/fakebin/restpr"; chmod +x "$T/fakebin/restpr"
# The fake GitHub: PR 7 is open at $FXD/head. Every write is one line in $FXD/writes.
cat > "$T/fakebin/gh" <<'EOF2'
#!/bin/bash
a="$*"
case "$a" in
  *"-X POST"*|*"-X DELETE"*|*"-X PUT"*|*"-X PATCH"*) printf 'gh %s\n' "$a" >> "$FXD/writes" ;;
esac
case "$a" in
  "api -i -X GET repos/"*/pulls/*/files*) restpr --raw 200 '[]' ;;
  "api -i -X GET repos/"*/pulls/*) restpr OPEN "$(cat "$FXD/head")" ticket/fixture main "$(cat "$FXD/labels" 2>/dev/null)" ;;
  "api -i -X GET repos/"*/check-runs*) restpr --raw 200 '{"check_runs":[]}' ;;
  "api -i -X POST repos/"*/labels*) restpr --raw 200 '[{"name":"merge-queue"}]' ;;
  "api -i "*) restpr --raw 404 '{"message":"Not Found"}' ;;
  "api -X "*) echo '{}' ;;
  *) exit 1 ;;
esac
exit 0
EOF2
cat > "$T/fakebin/curl" <<'EOF2'
#!/bin/bash
M=GET; URL=""
for a in "$@"; do case "$a" in http*://*) URL="$a" ;; esac; done
while [ $# -gt 0 ]; do case "$1" in -X) M="$2"; shift 2 ;; *) shift ;; esac; done
case "$M $URL" in
  "PUT https://mergify.test/"*"/scopes") cat >/dev/null; echo "scopes $URL" >> "$FXD/writes"; printf 200 ;;
  "GET https://jobs.invalid/api/verdicts?"*) printf '{"standing":{"verdict":"MERGE","source":"lead","id":1,"created_at":"2026-12-27T00:00:00Z","report_url":null,"reviewer":"fixture-lead"}}\n200\n' ;;
  "GET https://jobs.invalid/api/settings/queue_partition.lanes") printf '{"setting":{"value":"on"}}\n200\n' ;;
  "GET https://jobs.invalid/api/settings/queue_partition.mode") printf '{"setting":{"value":"enforce"}}\n200\n' ;;
  "PUT https://jobs.invalid/api/settings"*) printf '{"ok":true}\n200\n' ;;   # the provider memo (BH-2275)
  "GET https://jobs.invalid/"*) printf '{"error":"not found"}\n404\n' ;;
  *) echo "$M $URL" >> "$FXD/unknown"; exit 7 ;;
esac
EOF2
printf '#!/bin/bash\necho "wget $*" >> "$FXD/unknown"; exit 1\n' > "$T/fakebin/wget"
chmod +x "$T/fakebin/"*

KEY="$SLUG#7"; URL="https://github.com/$SLUG/pull/7"
NOW=1798416000
# mk <case> <live head> [marked head] — a fresh harness, PR 7 at <live head>.
mk() {
  C="$T/$1"; mkdir -p "$C/fx"; cp -R "$TPL" "$C/h"
  echo "$2" > "$C/fx/head"; : > "$C/fx/writes"; : > "$C/fx/unknown"
  : > "$C/h/state/merge-conductor/attempts.txt"
  [ -z "${3:-}" ] || echo "dqwculprit $KEY $3" >> "$C/h/state/merge-conductor/attempts.txt"
}
# rows <values-json> — the settings cache the real lane_knob reads.
rows() { jq -nc --argjson fa "$NOW" --argjson v "$1" '{fetched_at:$fa, values:$v, seeded:{}}' > "$C/h/state/settings-cache.json"; }
envs() {
  printf '%s\n' PATH="$T/fakebin:$PATH" HARNESS="$C/h" HARNESS_ENV_DIR="$C/h/env" MC_H="$C/h" FXD="$C/fx" \
    MC_ATTEMPTS="$C/h/state/merge-conductor/attempts.txt" MC_STATE_DIR="$C/h/state/merge-conductor" \
    LANE_REGISTRY="$T/reg/catalog/lanes.json" LANE_GATE_NOW="$NOW" \
    HARNESS_SECRET=fixture-secret JOBS_URL=https://jobs.invalid JOBS_RETRIES=0 JOBS_SETTINGS_CACHE_S=0 \
    MERGIFY_CI_KEY=fixture-key-11923 MERGIFY_API_URL=https://mergify.test/v1 GH_TOKEN=tok-fixture-11923 \
    MC_MERGIFY_WAIT_S=0 MC_MERGIFY_SETTLE=0 TMPDIR="$C" HARNESS_TEST_SANDBOX=1
}
# w <function> <head> [NAME=value]... — one queue writer from the real module.
# Prints "rc <n> writes <n>"; the refusal text is in $C/out.
w() {
  local fn="$1" h="$2" e=(); shift 2
  mapfile -t e < <(envs)
  env "${e[@]}" "$@" bash -c '
    . "$HARNESS/bin/lib/lane-gate.sh" >/dev/null 2>&1 || exit 97
    . "$HARNESS/bin/lib/gh-rest.sh" >/dev/null 2>&1 || exit 97
    . "$HARNESS/bin/lib/merge-conductor-lib.sh" >/dev/null 2>&1 || exit 97
    la_decide() { return 0; }   # the lead-authority read is not under test
    "$@"' _ "$fn" "$SLUG" "$URL" "$h" > "$C/out" 2> "$C/err"
  echo "rc $? writes $(grep -c . "$C/fx/writes")"
}
passed() { # passed <label> <result> — the guard let it through: not rc 4, and it wrote
  case "$2" in ""|"rc 4 "*|"rc 97 "*|*" writes 0") bad "$1: the guard must pass, got [$2] out=[$(cat "$C/out")] err=[$(head -c 300 "$C/err")]" ;; *) ok ;; esac
}
# go <runner> [args] — one case in the background; its answer lands in $C/res.
# Each case has its own harness copy, so the cases share nothing. use <case>
# reads one back after the wait.
_res() { "$@" > "$C/res"; }
go()  { rig_go _res "$@"; }
use() { C="$T/$1"; RES=$(cat "$C/res" 2>/dev/null); }
for fn in mc_requeue_mergify mc_enqueue_mergify; do
  mk "g1-$fn" "$H07" "$H07"; go w "$fn" "$H07"
  mk "g2-$fn" "$NEWH" "$H07"; go w "$fn" "$NEWH"
  mk "g2b-$fn" "$H07"; echo "dqwculprit $SLUG#77 $H07" >> "$C/h/state/merge-conductor/attempts.txt"; go w "$fn" "$H07"
  for x in train console; do mk "g3-$fn-$x" "$H07" "$H07"; go w "$fn" "$H07" MC_QC_EXEMPT="$x"; done
  wait
done
fn=mc_requeue_mergify
mk g4a "$H07" "$H07"; rows '{"lane.merge-conductor.mc_same_head_rule":"0"}'; go w $fn "$H07"
mk g4b "$H07" "$H07"; rows '{"lane.merge-conductor.mc_same_head_rule":"abc"}'; go w $fn "$H07"
mk g4c "$H07" "$H07"; rows '{}'; go w $fn "$H07"
mk g4d "$H07" "$H07"; go w $fn "$H07" MC_SAME_HEAD_RULE=0
wait
# rd <head> — the report reader with the conductor's libs loaded: the settings
# row decides through mc_shr_on, not the env var alone.
rd() {
  local e=(); mapfile -t e < <(envs)
  env "${e[@]}" bash -c '
    . "$HARNESS/bin/lib/lane-gate.sh" >/dev/null 2>&1 || exit 97
    . "$HARNESS/bin/lib/merge-conductor-lib.sh" >/dev/null 2>&1 || exit 97
    . "$3/mc-batch-eject.sh" || exit 97
    declare -F mc_shr_on >/dev/null || exit 98
    bej_parse_dequeue "$1" "$2"' _ "$C07" "$1" "$L" 2> "$C/err" | cut -f1; echo "rc ${PIPESTATUS[0]}"
}
mk g4e "$H07"; rows '{"lane.merge-conductor.mc_same_head_rule":"0"}'; go rd "$H07"
mk g4f "$H07"; rows '{}'; go rd "$H07"
wait
use g4e; eq "G4 row 0: the report reader is off too" "$RES" "rc 1"
use g4f; eq "G4 no row: the report reader is on" "$RES" "11919
rc 0"
for fn in mc_requeue_mergify mc_enqueue_mergify; do
  use "g1-$fn"; eq "G1 $fn refuses a culprit head" "$RES" "rc 4 writes 0"
  eq "G1 $fn says why" "$(cat "$C/out")" "refused: culprit head: only a new head clears it (${H07:0:12})"
  eq "G1 $fn: one conductor log line" "$(grep -c SAME_HEAD_REFUSED "$C/h/logs/merge-conductor.log" 2>/dev/null)" 1
  use "g2-$fn"; passed "G2 $fn a new head of the PR" "$RES"
  use "g2b-$fn"; passed "G2 $fn the same head on another PR" "$RES"
  for x in train console; do use "g3-$fn-$x"; passed "G3 $fn MC_QC_EXEMPT=$x" "$RES"; done
done
use g4a; passed "G4 row 0" "$RES"
use g4b; eq "G4 row abc" "$RES" "rc 4 writes 0"
use g4c; eq "G4 no row" "$RES" "rc 4 writes 0"
use g4d; passed "G4 env 0" "$RES"

# G5 — the lead's tool, with the ready-why note from the real writer.
le() { # le <head> — one run; prints the rc
  local e=(); mapfile -t e < <(envs)
  env "${e[@]}" bash -c '. "$HARNESS/bin/lib/merge-conductor-lib.sh" >/dev/null 2>&1
    mc_ready_why "$1" "$2" lead-unpinned "lead PR cleared but NOT enqueued (fixture)" logged' _ "$KEY" "$1" >/dev/null 2>&1
  env "${e[@]}" bash "$C/h/bin/lead-enqueue.sh" "$SLUG" 7 "$1" > "$C/out" 2> "$C/err"
  echo "rc $? writes $(grep -c . "$C/fx/writes")"
}
mk g5a "$H07" "$H07"; go le "$H07"
mk g5b "$NEWH" "$H07"; echo queued > "$C/fx/labels"; go le "$NEWH"
mk g5c "$H07" "$H07"; echo queued > "$C/fx/labels"; rows '{"lane.merge-conductor.mc_same_head_rule":"0"}'; go le "$H07"
wait
use g5a; eq "G5 a culprit head is held" "$RES" "rc 3 writes 0"
grep -q "^LEAD-ENQUEUE HOLD $KEY ${H07:0:12} gate=culprit .*only a new head clears it" "$C/out" && ok || bad "G5 names the gate (out $(cat "$C/out"); err $(head -c 300 "$C/err"))"
use g5b; eq "G5 a new head is queued: scopes, then the label" "$RES" "rc 0 writes 2"
use g5c; eq "G5 the settings row turns the gate off" "$RES" "rc 0 writes 2"

rig_group G

# ════════════════════════════════════════════════════════════════════════════
# W — the writer's marks
# ════════════════════════════════════════════════════════════════════════════
aw() { local v; v=$(grep -c "^rqwait $KEY $H07\$" "$C/h/state/merge-conductor/attempts.txt"); echo "rqwait $v"; }
ASKED() { echo "$C/h/state/merge-conductor/mergify-asked/${SLUG//\//_}_7"; }
preask() { mkdir -p "$(dirname "$(ASKED)")"; printf '%s\t@mergifyio queue\n' "$H07" > "$(ASKED)"; }
rq=mc_requeue_mergify
mk w1 "$H07"; preask; go w $rq "$H07"                              # an old ask of the first enqueue
mk w2 "$H07"; echo queued > "$C/fx/labels"; go w $rq "$H07"        # confirmed
mk w3 "$H07"; echo "rqwait $KEY $H07" >> "$C/h/state/merge-conductor/attempts.txt"; preask; go w $rq "$H07"
mk w4 "$H07" "$H07"; echo "rqwait $KEY $H07" >> "$C/h/state/merge-conductor/attempts.txt"; go w $rq "$H07"
mk w5 "$H07"; echo merge-queue > "$C/fx/labels"; go w $rq "$H07"   # our own label only
wait
cmds() { grep -c 'body=@mergifyio queue' "$C/fx/writes"; }
use w1; eq "W1 silent: rc 3, asked, the mark stays" "${RES%% writes*} $(cmds) $(aw)" "rc 3 1 rqwait 1"
use w2; eq "W2 confirmed: rc 0, the mark goes, the ask ledger goes" "${RES%% writes*} $(aw) $([ -e "$(ASKED)" ] && echo ledger)" "rc 0 rqwait 0 "
use w3; eq "W3 asked a moment ago: no second command" "${RES%% writes*} $(cmds) $(aw)" "rc 3 0 rqwait 1"
use w4; eq "W4 a culprit head: refused, and the mark goes" "$RES $(aw)" "rc 4 writes 0 rqwait 0"
use w5; eq "W5 our own label is not a confirmation" "${RES%% writes*} $(aw)" "rc 3 rqwait 1"
rig_group W

# ════════════════════════════════════════════════════════════════════════════
# F — the two other callers say the truth about a requeue that failed
# ════════════════════════════════════════════════════════════════════════════
# fl <arm> <1|4> — the real arm and the real mc_requeue_mergify. 1: the label
# DELETE is refused (the mark stays, so mc_rqc_retry asks again). 4: refused
# before any write (no mark, so no retry). Prints the text after the reason.
fl() {
  local e=(); mapfile -t e < <(envs)
  env "${e[@]}" bash -c '
    . "$HARNESS/bin/lib/lane-gate.sh" >/dev/null 2>&1 || exit 97
    . "$HARNESS/bin/lib/gh-rest.sh" >/dev/null 2>&1 || exit 97
    . "$HARNESS/bin/lib/merge-conductor-lib.sh" >/dev/null 2>&1 || exit 97
    . "$3/bin/lib/mc-stale-dequeue.sh" && . "$3/bin/merge-conductor.d/bh-8417-repo-truth.sh" || exit 97
    la_decide() { return 0; }; mc_tick_budget_take() { return 0; }; mc_alert() { echo "$3" >> "$FXD/page"; }
    sdq_payload_last() { printf "dequeued\t1798410000\t5\n"; }; sdq_decide() { echo requeue; }
    mc_eject_culprit_mark() { :; }; ec_requeue_gate() { return 0; }
    mc_queue_presence() { MC_QUEUE_PRESENCE=absent; }; mc_queue_absent_after_s() { echo 0; }
    case "$2" in 1) prr_write() { echo "HTTP 500 fixture" >&2; return 1; } ;; 4) _mc_qc_affirm() { printf "refused: fixture"; return 4; } ;; esac
    P=cromford SLUG=${4%#*} NUM=7 KEY=$4 HEAD=$5 URL=$6 QUEUE=1 PROVIDER=mergify STATE=QUEUED PREV=QUEUED WHY=q MERGES=1
    MGABLE=MERGEABLE MSTATE=CLEAN CI=green RAWLBL=merge-queue VERDICT=APPROVE REVIEWED=$5
    "$1" >/dev/null
    echo "$STATE"' _ "$1" "$2" "$DIR" "$KEY" "$H07" "$URL" 2> "$C/err"
}
for a in sdq_arm mc_queue_absent_check; do
  for x in 1 4; do mk "f$x-$a" "$H07"; go fl "$a" "$x"; done
  mk "f0-$a" "$H07"; echo queued > "$C/fx/labels"; go fl "$a" 0
done
wait
said() { grep -cF "$1" "$C/h/logs/merge-conductor.log"; }
for a in sdq_arm mc_queue_absent_check; do
  use "f1-$a"; eq "F $a, the write failed: a later tick asks again" "$RES $(aw) $(said 'a later tick asks again') $(said 'not tried again on this head')" "WAIT_CI rqwait 1 1 0"
  use "f4-$a"; eq "F $a, refused: no retry" "$RES $(aw) $(said 'a later tick asks again') $(said 'not tried again on this head')" "WAIT_CI rqwait 0 0 1"
  use "f0-$a"; eq "F $a, confirmed: names the command it posted" "$RES $(said '@mergifyio queue posted and acknowledged') $(said '@mergifyio requeue')" "QUEUED 1 0"
done
use f1-mc_queue_absent_check; grep -q 'a later tick asks again' "$C/fx/page" && ok || bad "F the page says so too ($(cat "$C/fx/page"))"
rig_group F

U=$(cat "$T"/[gwf]*/fx/unknown); [ -z "$U" ] && ok || bad "an unstubbed call was made: $U ($(grep -l . "$T"/[gwf]*/fx/unknown))"

echo "same-head-rule.bh-11923: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
