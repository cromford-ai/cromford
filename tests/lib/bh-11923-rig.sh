# shellcheck shell=bash
# tests/lib/bh-11923-rig.sh — the whole bin/merge-conductor.sh in a scratch
# harness, with a fake GitHub and a fake Mergify that keep state (BH-11923).
# Sourced after tests/lib/scratch.sh by the BH-11923 suites: lead-auto-enqueue,
# lead-auto-gates, lead-tool-confirm, same-head-requeue, same-head-classify and
# same-head-rule (that one uses rig_go only). Not a suite. No network: gh, curl and wget are stubs,
# and a call they do not know is one line in $FX/unknown.
#
#   rig_build            the template harness and the stubs (once per suite). RIG_FRAGS
#                        names more conductor fragments to install, by file name
#   rig_case <name>      a fresh copy: one open, green, approved PR 31 at $RH1.
#                        Sets C, FX, A (attempts), CLOG. Files in $FX steer it:
#     head labels draft  the live PR
#     mergify            how Mergify takes the queue command:
#                          silent    no answer
#                          answers   the `queued` label goes on, `dequeued` off
#                          onlabel   the same, already at our label, when the PR
#                                    has no `dequeued` label
#     title              the queue check on the head: "<conclusion|->|<title>"
#     comments.json      the PR's comments
#     verdict            the standing lead verdict word, or `none` or `down`
#     lead               present: the lead fence says "cleared by the lead"
#     labelfail          present: the label add answers 422
#     livehead livedraft present: the single pull read says this, the open list
#                        does not know it yet
#     lblread            present: once our label is on, the pull read answers 502
#     title-<n>          the title of Mergify's batch draft PR <n> (else 404)
#     mainsha            the sha of the branch main in the branches read (else 404)
#     body login         the PR's body (empty) and author (operator)
#     diff files.json    the PR's diff and changed files
#     issue-77.json comments-77.json   the ticket #77 a body can name
#     settings.json      {"<key>": "<value>"} for the worker's settings read
#     vsource            who wrote the standing verdict (lead)
#     applied.json       the app's migration ledger at http://app.test
#     noverdict          present: the failed run of a batch failed only because a
#                        CI shard left no verdict (else a test failed in it)
#     commentsdown       present: the comments read answers 502
#     launch             the launches of the fake bin/blocked-resolver.sh
#   rig_tick [NAME=v]..  one conductor tick; $C/tick.err
#   rig_tool [NAME=v]..  bin/lead-enqueue.sh by hand on RH1, after the real
#                        ready-why writer; prints the rc, output in $C/tool.out
#   calls                the writes to GitHub and Mergify, in order:
#                        SCOPES <sha>, LABEL, UNDEQUEUE, CMD <text>, NOTE <body>
#   rig_go <cmd..>       one case in the background, at most RIG_JOBS at a time
#                        (the CPU count, held to 2..5; the env var wins)
#   tk <n> [NAME=v]..    one tick, then the state saved as $C/<n>.calls .launch .state
#                        .why .alerts .marks (all marks) .rqwait (the count)
#   use <name>           read a finished case back: sets C, FX, A, CLOG
#   rig_group <text>     one progress line; the suite keeps PASS and FAIL
RSLUG=example-org/mgfy-os
RH1=$(printf 'a%.0s' $(seq 32))aaaa1111
RH2=$(printf 'c%.0s' $(seq 32))cccc2222
RKEY="$RSLUG#31"
RURL="https://github.com/$RSLUG/pull/31"

rig_build() {
  local s f repo; repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
  RIG="$T/rig"; RBIN="$T/rigbin"
  mkdir -p "$RIG/env" "$RIG/logs" "$RIG/state/merge-conductor" "$RIG/flags" "$RIG/locks" "$RIG/builds" "$RIG/tmp" \
    "$RIG/config/mergify/repos" "$RBIN" "$T/rigreg/catalog"
  for s in bin/merge-conductor.sh bin/merge-sweep.sh bin/fleet-conf.sh bin/jobs-client.sh bin/lead-enqueue.sh bin/lib/lane-gate.sh; do
    scratch_install_closure "$s" "$RIG" >/dev/null || { echo "FAIL: closure of $s"; return 1; }
  done
  # The driver sources its fragments by a glob, which the closure does not follow.
  for f in "$repo"/bin/merge-conductor.d/bh-11923-*.sh ${RIG_FRAGS:+$(printf "$repo/bin/merge-conductor.d/%s\n" $RIG_FRAGS)}; do
    [ -r "$f" ] || continue
    scratch_install_closure "bin/merge-conductor.d/${f##*/}" "$RIG" >/dev/null || { echo "FAIL: closure of $f"; return 1; }
  done
  cp -r "$repo/catalog/lanes.d" "$T/rigreg/catalog/"
  bash "$repo/bin/lanes-build.sh" --root "$T/rigreg" --write >/dev/null 2>"$T/rigreg.err" || { echo "FAIL: registry: $(cat "$T/rigreg.err")"; return 1; }
  : > "$RIG/env/global.env"
  printf 'mgfy %s - - 2 box-m\n' "$RSLUG" > "$RIG/fleet.conf"
  printf 'slug=%s\nqueue_mode=parallel\n' "$RSLUG" > "$RIG/config/mergify/repos/mgfy-os.conf"
  for s in beat deploy-request pre-arm-guards codegraph-ensure; do printf '#!/bin/bash\nexit 0\n' > "$RIG/bin/$s.sh"; done
  printf '#!/bin/bash\necho "" > "$4"; exit 0\n' > "$RIG/bin/agent-call.sh"
  printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$FX/alerts"\n' > "$RIG/bin/lane-alert.sh"
  printf '#!/bin/bash\nprintf "%%s\\n" "${BR_ONLY_PR:-} $*" >> "$FX/launch"\n' > "$RIG/bin/blocked-resolver.sh"
  chmod +x "$RIG"/bin/*.sh
  cat > "$RIG/bin/lib/ticket-ownership.sh" <<'EOS'
to_lane_hold() { return 1; }
to_lane_lead_fence() { TO_LEAD_CLEARED=0; [ -f "$FX/lead" ] && TO_LEAD_CLEARED=1; return 1; }
EOS
  printf 'pdg_hold() { return 1; }\n' > "$RIG/bin/lib/pr-dep-gate.sh"
  touch "$RIG/flags/merge-conductor-actions" "$RIG/flags/merge-conductor-merge"
  cp "$repo/tests/lib/rest-emit.sh" "$RBIN/restpr"
  printf '#!/bin/bash\necho "wget $*" >> "$FX/unknown"; exit 1\n' > "$RBIN/wget"
  RYML=$(printf 'queue_rules:\n  - name: default\n    queue_conditions:\n      - check-success=ci\n    merge_method: squash\n' | base64 | tr -d '\n')
  { printf '#!/bin/bash\nS=%s\nYML=%s\n' "$RSLUG" "$RYML"; cat <<'EOS'; } > "$RBIN/gh"
a="$*"
lbls() { tr '\n' ',' < "$FX/labels" | sed 's/,$//'; }
lbl()  { local t; t=$(grep -vxF "$2" "$FX/labels"); printf '%s\n' "$t" | sed '/^$/d' > "$FX/labels"; [ "$1" = - ] || echo "$2" >> "$FX/labels"; }
pull() { # pull [live]
  local hf="$FX/head" df="$FX/draft"
  [ "${1:-}" = live ] && { [ -e "$FX/livehead" ] && hf="$FX/livehead"; [ -e "$FX/livedraft" ] && df="$FX/livedraft"; }
  jq -nc --arg h "$(cat "$hf")" --arg l "$(lbls)" --argjson d "$(cat "$df")" --arg s "$S" --arg b "$(cat "$FX/body" 2>/dev/null)" --arg u "$(cat "$FX/login" 2>/dev/null || echo operator)" '{number:31, state:"open", merged_at:null, draft:$d, title:"t", body:$b,
    html_url:"https://github.com/\($s)/pull/31", mergeable:true, mergeable_state:"clean", merge_commit_sha:null, user:{login:$u, type:"User"},
    head:{sha:$h, ref:"ticket/mg-31", repo:{full_name:$s}}, base:{ref:"main", repo:{full_name:$s}},
    labels:($l | split(",") | map(select(. != "") | {name:.})), created_at:"2026-12-27T00:00:00Z", updated_at:"2026-12-27T00:00:00Z", closed_at:null}'
}
Q=""; pv=""; for x in "$@"; do [ "$pv" = -q ] && Q="$x"; pv="$x"; done
# list <json> — a list read: a full answer with -i, else page 1 (through -q).
list() { case "$a" in *" -i "*) restpr --raw 200 "$1"; return ;; *page=[2-9]*) set -- '[]' ;; esac
  if [ -n "$Q" ]; then jq -r "$Q" <<<"$1"; else printf '%s\n' "$1"; fi; }
case "$a" in *"-X POST"*|*"-X DELETE"*|*"-X PUT"*|*"-X PATCH"*) W=1 ;; *) W=0 ;; esac
if [ "$W" = 1 ]; then
  body=""; for x in "$@"; do case "$x" in body=@/*) body=$(cat "${x#body=@}") ;; body=*) body="${x#body=}" ;; esac; done
  out='{}'
  case "$a" in
    *"/issues/31/labels/dequeued"*) echo UNDEQUEUE >> "$FX/calls"; lbl - dequeued ;;
    *"/issues/31/labels/merge-queue"*) echo UNLABEL >> "$FX/calls"; lbl - merge-queue ;;
    *"POST repos/$S/issues/31/labels"*)
      [ -e "$FX/labelfail" ] && { echo LABELFAIL >> "$FX/calls"; case "$a" in *" -i "*) restpr --raw 422 '{"message":"fixture refusal"}'; exit 0 ;; *) echo "gh: HTTP 422" >&2; exit 1 ;; esac; }
      case "$a" in
        *"labels[]=merge-queue"*) echo LABEL >> "$FX/calls"; lbl + merge-queue
          [ "$(cat "$FX/mergify")" = onlabel ] && ! grep -qx dequeued "$FX/labels" && lbl + queued ;;
        *) echo "OTHERLABEL ${a##*labels\[\]=}" >> "$FX/calls" ;;
      esac; out='[]' ;;
    *"POST repos/$S/issues/31/comments"*)
      case "$body" in
        @mergifyio*) echo "CMD ${body%%$'\n'*}" >> "$FX/calls"
          case "$body $(cat "$FX/mergify")" in "@mergifyio queue answers"|"@mergifyio queue onlabel") lbl - dequeued; lbl + queued ;; esac ;;
        *) echo "NOTE $(printf '%s' "$body" | tr '\n' ' ')" >> "$FX/calls" ;;
      esac ;;
    *"/statuses/"*) echo "STATUS" >> "$FX/other" ;;
    *) echo "gh $a" >> "$FX/other" ;;
  esac
  case "$a" in *" -i "*) restpr --raw 201 "$out" ;; *) echo "$out" ;; esac
  exit 0
fi
case "$a" in
  *"api rate_limit"*) echo '{"resources":{"core":{"remaining":5000,"limit":5000,"reset":2000000000},"graphql":{"remaining":5000,"limit":5000,"reset":2000000000}}}' ;;
  *"repos/$S/pulls?state=open"*|*"repos/$S/pulls -f state=open"*) restpr --raw 200 "[$(pull)]" ;;
  *"repos/$S/issues/31/comments"*)
    [ -e "$FX/commentsdown" ] && { case "$a" in *" -i "*) restpr --raw 502 '{"message":"fixture outage"}'; exit 0 ;; *) exit 1 ;; esac; }
    list "$(cat "$FX/comments.json")" ;;
  *"/pulls/31/files"*) list "$(cat "$FX/files.json" 2>/dev/null || echo '[]')" ;;
  *"/pulls/31/commits"*|*"/pulls/31/reviews"*|*"/pulls/31/comments"*) list '[]' ;;
  *"v3.diff"*) if [ -e "$FX/diff" ]; then restpr --diff "$(cat "$FX/diff")"; else restpr --diff $'+++ b/src/x.ts\n+const a = 1;\n'; fi ;;
  *"repos/$S/issues/77/comments"*) list "$(cat "$FX/comments-77.json" 2>/dev/null || echo '[]')" ;;
  *"repos/$S/issues/77"*) i=$(cat "$FX/issue-77.json" 2>/dev/null || echo '{"number":77,"state":"open","title":"t","body":"","labels":[]}')
    case "$a" in *" -i "*) restpr --raw 200 "$i" ;; *) printf '%s\n' "$i" ;; esac ;;
  *"/check-runs"*)
    q=""; IFS='|' read -r qc qt < "$FX/title" 2>/dev/null
    [ -z "${qt:-}" ] || q=$(jq -nc --arg c "$qc" --arg t "$qt" '[{name:"Mergify Merge Queue", status:(if $c == "-" then "in_progress" else "completed" end), conclusion:(if $c == "-" then null else $c end), output:{title:$t}}]')
    restpr --raw 200 "$(jq -nc --argjson q "${q:-[]}" '{check_runs:([{name:"ci",status:"completed",conclusion:"success",started_at:"2026-12-27T09:00:00Z",completed_at:"2026-12-27T09:10:00Z"}] + $q)}')" ;;
  *"api -i -X GET repos/$S/commits/main"*) restpr --raw 200 '{"sha":"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"}' ;;
  *"api -i -X GET repos/$S/commits/"*) restpr --raw 200 '{"commit":{"committer":{"date":"2026-12-27T09:00:00Z"}}}' ;;
  *"/rulesets"*) restpr --raw 200 '[]' ;;
  *"/contents/.mergify.yml"*) restpr --raw 200 "{\"content\":\"$YML\"}" ;;
  *"/actions/runs/"*"/jobs"*) j='{"total_count":2,"jobs":[{"name":"Pure-logic gate fixtures","conclusion":"failure"},{"name":"Syntax","conclusion":"success"}]}'
    case "$a" in *" -i "*) restpr --raw 200 "$j" ;; *) printf '%s\n' "$j" ;; esac ;;
  "run view "*"--log-failed"*) e="tests/x-test.sh failed"; [ -e "$FX/noverdict" ] && e="shard 5/24 left no verdict"
    printf 'Pure-logic gate fixtures\tgate\t2026-12-27T22:30:00Z ##[error]%s\n' "$e" ;;
  *"actions/runs?head_sha="*) restpr --runs 'completed|success' ;;
  *"/pulls/31"*)
    [ -e "$FX/lblread" ] && grep -qx merge-queue "$FX/labels" && { case "$a" in *"-i "*) restpr --raw 502 '{"message":"fixture outage"}'; exit 0 ;; *) exit 1 ;; esac; }
    case "$a" in *"-i "*) restpr --raw 200 "$(pull live)" ;; *) pull live ;; esac ;;
  *"api -i -X GET repos/$S/pulls/"*)
    n="${a##*repos/$S/pulls/}"; n="${n%%[!0-9]*}"
    if [ -n "$n" ] && [ -e "$FX/title-$n" ]; then restpr --raw 200 "$(jq -nc --arg t "$(cat "$FX/title-$n")" --argjson n "$n" '{number:$n, state:"closed", title:$t, head:{sha:"dddddddddddddddddddddddddddddddddddddddd"}}')"
    else restpr --raw 404 '{"message":"Not Found"}'; fi ;;
  *"api -i -X GET repos/$S/branches/main"*)
    if [ -e "$FX/mainsha" ]; then restpr --raw 200 "{\"commit\":{\"sha\":\"$(cat "$FX/mainsha")\"}}"; else restpr --raw 404 '{"message":"Not Found"}'; fi ;;
  *"api -i -X GET repos/$S/issues/"*) restpr --raw 200 '{"state":"open","body":"","labels":[]}' ;;
  *"api -i "*) echo "gh $a" >> "$FX/unread"; restpr --raw 404 '{"message":"Not Found"}' ;;
  *"api repos/$S -q .id"*) echo 1 ;;
  *) echo "gh $a" >> "$FX/unread"; exit 1 ;;
esac
exit 0
EOS
  cat > "$RBIN/curl" <<'EOS'
#!/bin/bash
out=""; w=""; M=GET; URL=""; B=""
while [ $# -gt 0 ]; do case "$1" in
  -o) out="$2"; shift 2 ;; -w) w="$2"; shift 2 ;; -X) M="$2"; shift 2 ;;
  --data-binary) B="$2"; case "$B" in @-) B=$(cat) ;; @*) B=$(cat "${B#@}") ;; esac; shift 2 ;;
  -m|-H|--connect-timeout|-d|--max-time|-D|--retry|-K|--config) shift 2 ;;
  -*) shift ;; *) URL="$1"; shift ;;
esac; done
emit() { if [ -n "$out" ]; then printf '%s' "$2" > "$out"; else printf '%s' "$2"; fi
  case "$w" in '') ;; '\n'*|$'\n'*) printf '\n%s' "$1" ;; *) printf '%s' "$1" ;; esac; }
case "$M $URL" in
  "PUT https://mergify.test/"*"/scopes") sha=${URL%/scopes}; echo "SCOPES ${sha##*/}" >> "$FX/calls"; printf 200 ;;
  "GET http://worker.test/api/verdicts?"*) v=$(cat "$FX/verdict")
    case "$v" in down) emit 500 '{"error":"fixture outage"}' ;; none) emit 200 '{"standing":null}' ;;
      *) emit 200 "{\"standing\":{\"verdict\":\"$v\",\"source\":\"$(cat "$FX/vsource" 2>/dev/null || echo lead)\",\"id\":7,\"created_at\":\"2026-12-27T09:20:00Z\",\"report_url\":\"-\",\"reviewer\":\"fixture-lead\"}}" ;; esac ;;
  "GET http://worker.test/api/settings/queue_partition.lanes") emit 200 '{"setting":{"value":"on"}}' ;;
  "GET http://worker.test/api/settings/queue_partition.mode") emit 200 '{"setting":{"value":"enforce"}}' ;;
  "GET http://worker.test/api/lead-protected-paths?"*) emit 200 '{"rows":[]}' ;;
  "GET http://worker.test/api/settings/"*)
    v=$(jq -r --arg k "${URL##*/}" '.[$k] // empty' "$FX/settings.json" 2>/dev/null)
    if [ -n "$v" ]; then emit 200 "$(jq -nc --arg v "$v" '{setting:{value:$v}}')"; else emit 404 '{"error":"not found"}'; fi ;;
  "POST http://worker.test/api/ledger/claim") # one row per kind, the first claim wins
    l="$FX/ledger-$(jq -r .kind <<<"$B")"; c=false; [ -e "$l" ] || { c=true; printf '%s' "$B" > "$l"; }
    emit 200 "$(jq -c --argjson c "$c" '{claimed:$c, ledger:{kind,key,status,detail}}' "$l")" ;;
  "GET http://worker.test/api/ledger?"*) k=${URL#*kind=}; l="$FX/ledger-${k%%&*}"
    if [ -e "$l" ] && [ "$(jq -r '.key | @uri' "$l")" = "${URL##*key=}" ]; then emit 200 "$(jq -c '{ledger:{kind,key,status,detail}}' "$l")"
    else emit 404 '{"error":"not found"}'; fi ;;
  "GET http://app.test/api/internal/migrations/status") emit 200 "$(cat "$FX/applied.json")" ;;
  "PUT http://worker.test/"*|"POST http://worker.test/"*) emit 200 '{"ok":true}' ;;
  *" http://worker.test/"*) emit 404 '{"error":"not found"}' ;;
  *) echo "curl $M $URL" >> "$FX/unknown"; exit 7 ;;
esac
exit 0
EOS
  chmod +x "$RBIN"/*
}

rig_case() {
  local rec
  C="$T/case-$1"; FX="$C/fx"; mkdir -p "$FX"; cp -R "$RIG" "$C/h"
  A="$C/h/state/merge-conductor/attempts.txt"; CLOG="$C/h/logs/merge-conductor.log"
  : > "$A"; : > "$CLOG"; : > "$FX/labels"; : > "$FX/calls"; : > "$FX/title"; : > "$FX/unknown"; : > "$FX/unread"; : > "$FX/other"; : > "$FX/alerts"; : > "$FX/launch"
  echo false > "$FX/draft"; echo "$RH1" > "$FX/head"; echo '[]' > "$FX/comments.json"; echo answers > "$FX/mergify"; echo MERGE > "$FX/verdict"
  rec="$C/h/builds/pool-mgfy-MG-31-202612270001"; mkdir -p "$rec"
  echo "PR_CREATED $RURL" > "$rec/RESULT"; printf 'findings\nTIER: 2\nVERDICT: APPROVE\n' > "$rec/review.md"
  echo "$RH1" > "$rec/reviewed-sha"; : > "$rec/pipeline.log"
}
# rig_rows <values-json> — the settings rows lane_knob reads.
rig_rows() { jq -nc --argjson fa "$(date +%s)" --argjson v "$1" '{fetched_at:$fa, values:$v, seeded:{}}' > "$C/h/state/settings-cache.json"; }
# PR_SNAPSHOT=0: the ticks of a case are seconds apart, and the snapshot would
# serve the labels of the tick before.
_rig_run() { # _rig_run [NAME=v].. -- <cmd..>
  local e=(); while [ "$1" != -- ]; do e+=("$1"); shift; done; shift
  ( cd "$C" && env PATH="$RBIN:$PATH" HARNESS="$C/h" HARNESS_ENV_DIR="$C/h/env" FLEET_CONF="$C/h/fleet.conf" FX="$FX" TMPDIR="$C/h/tmp" \
    LANE_REGISTRY="$T/rigreg/catalog/lanes.json" HARNESS_SECRET=fixture-secret JOBS_URL=http://worker.test JOBS_RETRIES=0 JOBS_SETTINGS_CACHE_S=0 \
    GH_TOKEN=pat-fixture MERGIFY_CI_KEY=fixture-key-11923 MERGIFY_API_URL=https://mergify.test/v1 HARNESS_TEST_SANDBOX=1 \
    MC_MERGE_BUDGET=1 MC_MAIN_RED_DETECT=0 MC_ENQUEUE_SETTLE=0 MC_MERGE_SETTLE=0 MC_MERGIFY_SETTLE=0 MC_MERGIFY_WAIT_S=0 MC_QUEUE_TTL=0 \
    MC_MERGE_TREE=0 MC_DETACHED_REBASE=0 PR_SNAPSHOT=0 ${e[@]+"${e[@]}"} "$@" )
}
rig_tick() { _rig_run "$@" -- bash "$C/h/bin/merge-conductor.sh" > "$C/tick.out" 2> "$C/tick.err"; }
rig_tool() {
  _rig_run -- bash -c '. "$HARNESS/bin/lib/merge-conductor-lib.sh" >/dev/null 2>&1; mc_ready_why "$1" "$2" lead-unpinned fixture logged' _ "$RKEY" "$RH1" >/dev/null 2>&1
  _rig_run "$@" -- bash "$C/h/bin/lead-enqueue.sh" "$RSLUG" 31 "$RH1" > "$C/tool.out" 2> "$C/tool.err"; echo $?
}
calls()     { cat "$FX/calls"; }
row_state() { awk -F'\t' -v k="$RKEY" '$1==k {print $2}' "$C/h/state/merge-conductor/pr-state.tsv" 2>/dev/null; }
row_why()   { awk -F'\t' -v k="$RKEY" '$1==k {print $7}' "$C/h/state/merge-conductor/pr-state.tsv" 2>/dev/null; }
marks()     { grep -c "^$1 $RKEY " "$A"; }

RIG_JOBS="${RIG_JOBS:-$(nproc 2>/dev/null || echo 2)}"
[[ "$RIG_JOBS" =~ ^[0-9]+$ ]] && [ "$RIG_JOBS" -ge 2 ] || RIG_JOBS=2
[ "$RIG_JOBS" -le 5 ] || RIG_JOBS=5
rig_go() { while [ "$(jobs -rp | wc -l)" -ge "$RIG_JOBS" ]; do wait -n; done; "$@" & }
snap() {
  cp "$FX/calls" "$C/$1.calls"; cp "$FX/launch" "$C/$1.launch"; cp "$FX/alerts" "$C/$1.alerts"; cp "$A" "$C/$1.marks"
  printf '%s' "$(row_state)" > "$C/$1.state"; printf '%s' "$(row_why)" > "$C/$1.why"; marks rqwait > "$C/$1.rqwait"
}
tk()   { local n="$1"; shift; rig_tick "$@"; snap "$n"; }
use()  { C="$T/case-$1"; FX="$C/fx"; A="$C/h/state/merge-conductor/attempts.txt"; CLOG="$C/h/logs/merge-conductor.log"; }
rig_group() { echo "done $1: $PASS passed, $FAIL failed so far"; }
