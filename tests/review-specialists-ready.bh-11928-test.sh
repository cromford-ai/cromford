#!/bin/bash
# tests/review-specialists-ready.bh-11928-test.sh — BH-11928: the standing rule. In
# review.specialists_mode=enforce a head is merge-ready only when the lead verdict AND
# every planned specialist lens stand on it. The jobs worker behind /api/review-plan is
# the real one on node:sqlite; GitHub and the other worker routes are stubs.
#   Y1  enforce, lead MERGE, access planned: the real bin/lead-verdict.sh post sends
#       `pending`, and a real conductor tick holds the PR in WAIT_SPECIALIST
#   Y2  the same head after access MERGE: `success`, and the tick queues the PR
#   Y3  enforce, no router row: held, 1 request over 3 ticks; a request that ended on
#       the head is reset; a stored lens BLOCK under a lead MERGE asks once too
#   Y4  shadow with 20 owed heads: 0 pending, 0 alerts, 0 resets, no hold
#   Y5  readiness 500 twice, for vs_publish, the train and a real tick: enforce holds
#       (rc 1, no status); shadow, off and an unknown mode hold nothing and say so; the
#       box's settings copy is the mode when the worker is down. 500 once: retried; no
#       such route: `success` as before; prequeue-verdict, failure: no readiness read
#   Y6  the real `lead-verdict.sh show` prints the stored plan after the verdict rows
#   Y7  the real land lane stores the classes of a BLOCK report on the verdict row
#   Y8  a standing human MERGE clears the hold; no path asks a person
#   Y9  the tick hook: which heads are sent back, how many, and one alert per lens
#   Y10 the batch train keeps a head that owes a lens out
#   Y12 the Mr Red requeue (the real mru_requeue) asks for an owed lens before it queues
#   Y11 every reader of the conductor states knows WAIT_SPECIALIST
#   Y13 every other way onto main, an enforce case and a shadow control each: the tier-1
#       merge, review-prs, merge-queue, the Mergify ask and requeue, and the gates of
#       archie-merge and the queue doctor. Two more are in the suites that have their
#       fixture: the external-PR enqueue (tests/mc/external-pr-enqueue.bh-4572-test.sh)
#       and merge-sweep (tests/lead-fence-lanes.bh-1606-test.sh)
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/review-specialists-ready.bh-11928-test.sh
# With arguments it runs only those groups (P C C2 C3 K S V L M E). With none it runs them all at
# once, each in its own process with its own scratch tree and worker.
# hub-load: group C drives the real conductor tick, K the real lead review tick
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/lead-worklist-fixture.bh-4956.sh" || exit 1
. "$(dirname "$0")/lib/lead-gates-fixture.bh-5875.sh" || exit 1
. "$(dirname "$0")/lib/review-specialists-fixture.bh-11928.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: got '$2', want '$3'"; }
has() { grep -qF -- "$2" <<<"$3" && ok || bad "$1: '$2' is not in: $3"; }
hasnt() { grep -qF -- "$2" <<<"$3" && bad "$1: '$2' is in: $3" || ok; }
for c in jq flock node curl; do command -v "$c" >/dev/null || { echo "SKIP: $c missing"; exit 0; }; done
if [ $# -eq 0 ]; then
  mkdir -p "$T/groups"
  printf '%s\n' P C C2 C3 K S V L M E | xargs -P 6 -I{} bash -c 'bash "$1" "$2" > "$3/$2" 2>&1; echo "group $2: rc $?" >> "$3/$2"' _ "$0" {} "$T/groups"
  for g in "$T/groups"/*; do
    if grep -q '^SKIP: ' "$g"; then grep '^SKIP: ' "$g"; continue; fi
    read -r p f < <(sed -nE 's/^review-specialists-ready\.bh-11928: ([0-9]+) passed, ([0-9]+) failed$/\1 \2/p' "$g")
    PASS=$((PASS + ${p:-0})); FAIL=$((FAIL + ${f:-1})); p=""; f=""
    grep -q ': rc 0$' "$g" || cat "$g"
  done
  [ "$(find "$T/groups" -type f | wc -l | tr -d ' ')" = 10 ] || bad "not every group ran"
  echo "review-specialists-ready.bh-11928: $PASS passed, $FAIL failed"
  [ "$FAIL" -eq 0 ]; exit
fi
DIR=$(cd "$(dirname "$0")/.." && pwd)
RSF_CURL=$(command -v curl)
lwf_setup
lgf_setup
src=0; rsf_setup || src=$?
[ "$src" = 3 ] && { echo "SKIP: node:sqlite unavailable in this runtime"; exit 0; }
[ -n "${RSF_URL:-}" ] || { echo "setup: the worker did not start: $(cat "$T/rp.err")"; exit 1; }
trap 'rsf_stop; __scratch_exit_trap' EXIT
printf 'lead-token-fixture\n' > "$T/lead-token"; chmod 600 "$T/lead-token"; export LEAD_VERDICT_TOKEN_FILE="$T/lead-token"
for f in bin/lib/review-ready.sh bin/lib/verdict-status.sh; do [ -r "$H/$f" ] && ok || bad "setup: $f is not in the lead-review closure"; done
# lwf_setup's stub answers for bin/lead-verdict.sh; this is the real one, beside its libs.
cp "$DIR/bin/lead-verdict.sh" "$H/bin/lead-verdict-real.sh"

# row <repo> <pr> <head> <lens> <status> [verdict] [mode] [attempts] — one stored plan row
row() {
  rsf_sql "INSERT INTO review_plan (repo,pr,head_sha,lens,reason,requested_at,status,verdict,mode,attempts,runs,detail,updated_at)
    VALUES ('$1',$2,'$3','$4','fixture',strftime('%Y-%m-%dT%H:%M:%SZ','now'),'$5',$([ -n "${6:-}" ] && echo "'$6'" || echo NULL),'${7:-enforce}',${8:-0},${8:-0},'run 3: the answer is empty','2026-12-28T00:00:00Z')"
}
access() { rsf_sql "UPDATE review_plan SET status='$1', verdict=$([ -n "${2:-}" ] && echo "'$2'" || echo NULL) WHERE lens='access'"; }
# standing <source> <verdict> — that verdict stands on every head the stub is asked for
standing() { jq -nc --arg s "$1" --arg v "$2" '{standing:{id:7, source:$s, verdict:$v, reviewer:"r", created_at:"2026-12-28T00:00:00Z"}, rows:[], truncated:false}' > "$FX/verdicts.json"; }

# ── P: every publisher of the commit status ──
statuses() { grep -oE '/statuses/.*' "$T/log/gh" 2>/dev/null | sed -nE 's/.*state=([a-z]+).*context=([a-z-]+).*/\2=\1/p' | tr '\n' ' '; }
fresh() {
  rsf_reset; rsf_rule review.specialists_mode "${1:-enforce}"; rm -f "$T/log"/*; echo "$SHA" > "$FX/head.1"
  rm -f "$FX/settings"/review.specialists_mode* "$H/state/settings-cache.json"; echo "${1:-enforce}" > "$FX/settings/review.specialists_mode"
}
# lead_post [args] — the lead's own MERGE on example-org/demo-os#1, through the real CLI
lead_post() { RC=0; ( cd "$T" && HARNESS="$H" bash "$H/bin/lead-verdict-real.sh" post "$DEMO" 1 "$SHA" MERGE "$@" ) > "$T/post.out" 2>&1 || RC=$?; }
# pub <context> <state> <url> [head] — vs_publish as the lanes call it
pub() {
  RC=0
  ( cd "$T" && HARNESS="$H" FLEET_CONF="$H/fleet.conf" LEAD_VERDICT_CONTEXT="$1" bash -c '
      . "$HARNESS/bin/jobs-client.sh"; . "$HARNESS/bin/lib/verdict-status.sh" || exit 97
      vs_publish "$1" "$2" "$3" "a note" "$4"' _ "$DEMO" "${4:-$SHA}" "$2" "$3" ) > "$T/pub.out" 2>&1 || RC=$?
}
case_P() {
U="https://github.com/$DEMO/pull/1"
fresh; row "$DEMO" 1 "$SHA" router done; row "$DEMO" 1 "$SHA" access planned; standing lead MERGE; lead_post
eq "Y1 post: rc, status" "$RC $(statuses)" "0 lead-verdict=pending "
has "Y1 post: the row is recorded" "recorded verdict #901: MERGE (lead)" "$(cat "$T/post.out")"
has "Y1 post: the description says why" "description=specialist review owed: access planned" "$(cat "$T/log/gh")"
has "Y1 post: stderr says it is held" "vs_publish: lead-verdict is held pending" "$(cat "$T/post.out")"
for s in "running" "failed" "done BLOCK" "superseded"; do
  rm -f "$T/log"/*; access $s; pub harness-verdict success "$U"
  eq "Y1 access $s: harness-verdict" "$RC $(statuses)" "0 harness-verdict=pending "
done
rm -f "$T/log"/*; access done MERGE; lead_post
eq "Y2 post after access MERGE" "$RC $(statuses)" "0 lead-verdict=success "
rm -f "$T/log"/*; access done MERGE-WITH-NOTES; pub lead-verdict success "$U"
eq "Y2 access MERGE-WITH-NOTES" "$RC $(statuses)" "0 lead-verdict=success "
fresh; pub lead-verdict success "$U"
eq "Y3 no router row" "$RC $(statuses)" "0 lead-verdict=pending "
has "Y3 no router row: why" "plan missing" "$(cat "$T/pub.out")"
# The mode can be one project's: with no row to name it, fleet.conf does.
fresh shadow; rsf_rule review.specialists_mode.demo-os enforce; pub lead-verdict success "$U"
eq "Y3 no router row, project mode" "$(statuses)" "lead-verdict=pending "

fresh shadow; for i in $(seq 1 20); do row "$DEMO" "$i" "$(printf '%040x' "$i")" access planned "" shadow; done
( cd "$T" && HARNESS="$H" FLEET_CONF="$H/fleet.conf" bash -c '
    . "$HARNESS/bin/jobs-client.sh"; . "$HARNESS/bin/lib/verdict-status.sh" || exit 97
    for i in $(seq 1 20); do vs_publish "$1" "$(printf "%040x" "$i")" success n "https://github.com/$1/pull/$i"; done' _ "$DEMO" ) > "$T/pub.out" 2>&1
eq "Y4 shadow: 20 heads, 20 success" "$(statuses | tr ' ' '\n' | sort | uniq -c | xargs)" "20 lead-verdict=success"
eq "Y4 shadow: nothing said" "$(cat "$T/pub.out")" ""

fresh; row "$DEMO" 1 "$SHA" router done; : > "$FX/rp.fail"; pub lead-verdict success "$U"
eq "Y5 500 twice: rc, status, reads" "$RC $(statuses)$(lwf_cnt ready "$T/log/rp")" "1 2"
has "Y5 500 twice: said" "lead-verdict=success NOT published" "$(cat "$T/pub.out")"
for m in shadow off; do
  fresh "$m"; row "$DEMO" 1 "$SHA" access planned "" "$m"; : > "$FX/rp.fail"; pub lead-verdict success "$U"
  eq "Y5 $m, 500 twice: published" "$RC $(statuses)$(lwf_cnt ready "$T/log/rp")" "0 lead-verdict=success 2"
  has "Y5 $m, 500 twice: said" "no hold, review.specialists_mode is $m" "$(cat "$T/pub.out")"
done
# One project's row wins over the global one, both ways.
fresh shadow; echo enforce > "$FX/settings/review.specialists_mode.demo-os"; : > "$FX/rp.fail"; pub lead-verdict success "$U"
eq "Y5 the project enforces, 500 twice" "$RC $(statuses)" "1 "
fresh; echo shadow > "$FX/settings/review.specialists_mode.demo-os"; : > "$FX/rp.fail"; pub lead-verdict success "$U"
eq "Y5 the project is in shadow, 500 twice" "$RC $(statuses)" "0 lead-verdict=success "
# No mode row anywhere is the worker's own fallback, shadow.
fresh; rm -f "$FX/settings/review.specialists_mode"; : > "$FX/rp.fail"; pub lead-verdict success "$U"
eq "Y5 no mode row, 500 twice" "$RC $(statuses)" "0 lead-verdict=success "
# The whole worker is down: the box's copy, at any age, else unknown, which holds nothing.
down() { fresh "$1"; echo FAIL > "$FX/settings/review.specialists_mode"; echo FAIL > "$FX/settings/review.specialists_mode.demo-os"; : > "$FX/rp.fail"; mkdir -p "$H/state"; }
down enforce; echo '{"fetched_at":1,"values":{"review.specialists_mode":"enforce"}}' > "$H/state/settings-cache.json"; pub lead-verdict success "$U"
eq "Y5 worker down, the copy says enforce" "$RC $(statuses)" "1 "
down enforce; echo '{"fetched_at":1,"values":{"review.specialists_mode":"enforce","review.specialists_mode.demo-os":"shadow"}}' > "$H/state/settings-cache.json"; pub lead-verdict success "$U"
eq "Y5 worker down, the copy has the project in shadow" "$RC $(statuses)" "0 lead-verdict=success "
down enforce; pub lead-verdict success "$U"
eq "Y5 worker down, no copy" "$RC $(statuses)" "0 lead-verdict=success "
has "Y5 worker down, no copy: said" "review.specialists_mode is unknown" "$(cat "$T/pub.out")"
fresh; row "$DEMO" 1 "$SHA" router done; : > "$FX/rp.fail1"; pub lead-verdict success "$U"
eq "Y5 500 once: retried" "$RC $(statuses)$(lwf_cnt ready "$T/log/rp")" "0 lead-verdict=success 2"
fresh; : > "$FX/rp.none"; pub lead-verdict success "$U"
eq "Y5 no such route: as before" "$RC $(statuses)" "0 lead-verdict=success "
fresh; row "$DEMO" 1 "$SHA" access planned; pub prequeue-verdict success "$U"
eq "Y5 another context: not asked" "$RC $(statuses)$(lwf_cnt . "$T/log/rp")" "0 prequeue-verdict=success 0"
rm -f "$T/log"/*; pub lead-verdict failure "$U"
eq "Y5 a failure: not asked" "$RC $(statuses)$(lwf_cnt . "$T/log/rp")" "0 lead-verdict=failure 0"

# Y8: a human MERGE is an override. Its own post has any --report-url, so the PR comes from the CLI.
printf 'human-token-fixture\n' > "$T/human-token"; chmod 600 "$T/human-token"
fresh; row "$DEMO" 1 "$SHA" router done; row "$DEMO" 1 "$SHA" access planned; standing human MERGE
HUMAN_VERDICT_TOKEN_FILE="$T/human-token" lead_post --source human --report-url https://example.test/report
eq "Y8 a human MERGE is published" "$RC $(statuses)" "0 lead-verdict=success "
rm -f "$T/log"/*; pub harness-verdict success "$U"; eq "Y8 the conductor's publish under it" "$(statuses)" "harness-verdict=success "
standing human BLOCK; rm -f "$T/log"/*; pub harness-verdict success "$U"; eq "Y8 a human BLOCK clears nothing" "$(statuses)" "harness-verdict=pending "
standing human MERGE; : > "$FX/verdicts.fail"; rm -f "$T/log"/*; pub harness-verdict success "$U"
eq "Y8 the standing verdict unreadable: nothing published" "$RC $(statuses)" "1 "

# Y10: the two functions of the shipped bin/batch-resolve.sh over the real rs_ready.
BRF=$(sed -n '/^br_member_fenced() {/,/^}/p; /^br_specialists_fenced() {/,/^}/p' "$DIR/bin/batch-resolve.sh")
train() { # rc 0 = kept out
  TRC=0
  ( cd "$T" && HARNESS="$H" FLEET_CONF="$H/fleet.conf" H="$H" SLUG="$DEMO" PROJECT=demo-os BRF="$BRF" bash -c '
      . "$HARNESS/bin/jobs-client.sh"; eval "$BRF"
      say() { printf "%s\n" "$*"; }; br_lead_required_fenced() { return 1; }
      br_member_fenced 1 "$1" -' _ "$SHA" ) > "$T/train.out" 2>&1 || TRC=$?
}
fresh; row "$DEMO" 1 "$SHA" router done; row "$DEMO" 1 "$SHA" access planned; train
eq "Y10 an owed lens: kept out" "$TRC" 0
has "Y10 an owed lens: the line" "#1 MERGE_HELD specialist-review on ${SHA:0:12}: access planned" "$(cat "$T/train.out")"
access done MERGE; train; eq "Y10 every lens stands: admitted" "$TRC:$(cat "$T/train.out")" "1:"
: > "$FX/rp.fail"; train; eq "Y10 unreadable in enforce: kept out" "$TRC" 0
for m in shadow off; do
  fresh "$m"; : > "$FX/rp.fail"; train; eq "Y10 unreadable in $m: admitted" "$TRC" 1
  has "Y10 unreadable in $m: said" "no hold, review.specialists_mode is $m" "$(cat "$T/train.out")"
done
}

# ── C: real ticks of bin/merge-conductor.sh over one READY pull request ──
c_setup() {
  local s
  . "$DIR/tests/lib/fixture-harness.sh" || exit 1
  . "$DIR/tests/lib/gh-list-bridge.sh" || exit 1
  . "$DIR/tests/lib/verdict-fixture.sh" || exit 1
  vpf_export || exit 1
  MK=example-org/mk-test; H1=$(printf 'a%.0s' $(seq 40)); C="$T/w"; CH="$C/h"; CX="$C/fx"
  fx_mc_harness "$DIR" "$C" || exit 1
  fx_conductor_tick "$DIR" "$C" || exit 1
  ( cd "$DIR" && for s in bin/lib/autoenqueue.sh bin/lib/mc-hold-comment.sh bin/lib/gh-repo-token.sh bin/lib/verdict-status.sh bin/merge-conductor.d/bh-11928-specialists.sh; do
      scratch_install_closure "$s" "$CH" >/dev/null || exit 1; done ) || { bad "setup: a closure did not install"; exit 1; }
  mkdir -p "$C/fakebin" "$CX"
  cat > "$C/fakebin/curl" <<EOF
#!/bin/bash
out=""; w=""; M=GET; URL=""; args=()
for a in "\$@"; do case "\$a" in http://worker.test/*) args+=("$RSF_URL\${a#http://worker.test}") ;; *) args+=("\$a") ;; esac; done
while [ \$# -gt 0 ]; do case "\$1" in
  -o) out="\$2"; shift 2 ;; -w) w="\$2"; shift 2 ;; -X) M="\$2"; shift 2 ;;
  -m|-H|--connect-timeout|--data-binary|-d|--max-time) shift 2 ;;
  -*) shift ;; *) URL="\$1"; shift ;;
esac; done
emit() {
  if [ -n "\$out" ]; then printf '%s' "\$2" > "\$out"; else printf '%s' "\$2"; fi
  case "\$w" in '') ;; \$'\n'*) printf '\n%s' "\$1" ;; *) printf '%s' "\$1" ;; esac
}
case "\$M \$URL" in
  *"/api/review-plan"*) if [ -e "$CX/rp.fail" ]; then emit 500 '{"error":"fixture outage"}'; else exec "$RSF_CURL" "\${args[@]}"; fi ;;
  "GET "*/api/settings/review.specialists_mode*) exec "$RSF_CURL" "\${args[@]}" ;;
  "GET "*/api/verdicts\?*standing_only=1*) emit 200 "\$(cat "$CX/standing.json" 2>/dev/null || echo '{"standing":null}')" ;;
  "GET "*/api/verdicts\?*) emit 200 '{"rows":[],"truncated":false}' ;;
  "GET "*/api/lead-protected-paths*) emit 200 '{"rows":[]}' ;;
  "PUT "*|"POST "*) emit 200 '{"ok":true}' ;;
  *) emit 404 '{"error":"not found"}' ;;
esac
exit 0
EOF
  printf 'to_lane_hold() { return 1; }\nto_lane_lead_fence() { TO_LEAD_CLEARED=0; return 1; }\n' > "$CH/bin/lib/ticket-ownership.sh"
  printf 'pdg_hold() { return 1; }\n' > "$CH/bin/lib/pr-dep-gate.sh"
  # The lead request CLI: $CX/lv.<verb> is what it prints (rc in the first line).
  cat > "$CH/bin/lead-verdict.sh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$CX/lv.log"
[ -r "$CX/lv.\$1" ] || { echo "requested lead review #r9 on \$2#\$3 @ \${4:0:12} (requested)"; exit 0; }
sed 1d "$CX/lv.\$1"; exit "\$(head -n 1 "$CX/lv.\$1")"
EOF
  printf 'mk %s - - 2 box-m\n' "$MK" > "$CH/fleet.conf"; : > "$CH/env/global.env"
  for s in agent-call beat deploy-request pre-arm-guards codegraph-ensure; do printf '#!/bin/bash\nexit 0\n' > "$CH/bin/$s.sh"; done
  printf '#!/bin/bash\nexit 0\n' > "$C/fakebin/flock"
  REC="$CH/builds/pool-mk-TK-41-202611010001"; mkdir -p "$REC"
  local yml; yml=$(printf 'queue_rules:\n  - name: default\n    merge_method: squash\n' | base64 | tr -d '\n')
  cat > "$C/fakebin/gh" <<EOF
#!/bin/bash
case "\$*" in
  *"api rate_limit"*) echo '{"resources":{"core":{"remaining":5000,"limit":5000,"reset":2000000000},"graphql":{"remaining":5000,"limit":5000,"reset":2000000000}}}' ;;
  *"api -i -X GET repos/$MK/rulesets"*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/$MK/contents/.mergify.yml"*) restpr --raw 200 '{"content":"$yml"}' ;;
  *"actions/runs?head_sha="*) restpr --raw 200 '{"workflow_runs":[{"id":1,"name":"CI","status":"completed","conclusion":"success","run_started_at":"2026-09-29T10:00:00Z"}]}' ;;
  *"/check-runs"*) restpr --raw 200 '{"total_count":1,"check_runs":[{"name":"Build + Unit tests","status":"completed","conclusion":"success","started_at":"2026-09-23T10:00:00Z"}]}' ;;
  *"api -i -X GET repos/"*"/commits/"*"/status"*) restpr --raw 200 '{"state":"pending","statuses":[]}' ;;
  *"api -i -X POST repos/$MK/statuses/"*) printf '%s\n' "\$*" >> "$CX/status"; restpr --raw 201 '{"id":1}' ;;
  *"api -i -X POST repos/$MK/issues/41/comments -f body=@mergifyio queue"*) printf '%s\n' "\$*" >> "$CX/queue"; restpr --raw 201 '{"id":901}' ;;
  *"issues/41/labels"*) printf '%s\n' "\$*" >> "$CX/labels"; restpr --raw 200 '[]' ;;
  *"/merge"|*"/merge "*|*"pr merge"*) printf '%s\n' "\$*" >> "$CX/merges"; restpr --raw 200 '{"merged":true}' ;;
  *"api -i -X POST repos/"*"/issues/"*"/comments"*) printf '%s\n' "\$*" >> "$CX/comments"; restpr --raw 201 '{"id":1}' ;;
  *"api -i -X GET repos/$MK/issues/41/comments"*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/"*"/issues/"*) restpr --raw 200 '{"state":"open"}' ;;
  *"api -i -X GET repos/$MK/pulls/41"*"v3.diff"*) restpr --diff ;;
  *"api -i -X GET repos/"*"/pulls/"*"/files"*) restpr --raw 200 '[{"filename":"src/a.ts","status":"modified"}]' ;;
  *"api -i -X GET repos/$MK/pulls/41"*) restpr OPEN "$H1" ticket/TK-41 main "" MERGEABLE CLEAN operator "" "" ;;
  *"api -i -X GET repos/"*"/pulls -f state="*) restpr --raw 200 '[]' ;;
  *"api repos/$MK -q .id"*) echo 1 ;;
  *"pr list -R $MK --state open"*) cat "$C/list.json" ;;
esac
exit 0
EOF
  chmod +x "$C/fakebin/"* "$CH/bin/"*.sh
  jq -nc --arg r "$MK" --arg h "$H1" '[{number:41, url:"https://github.com/\($r)/pull/41", headRefOid:$h, headRefName:"ticket/TK-41", baseRefName:"main",
    isDraft:false, mergeStateStatus:"CLEAN", mergeable:"MERGEABLE", state:"OPEN", isInMergeQueue:false, labels:[]}]' > "$C/list.json"
  touch "$CH/flags/merge-conductor-actions" "$CH/flags/merge-conductor-merge"
}
# c_fresh <mode> [verdict source, lead by default; - for none] — a builder APPROVE bound to H1
c_fresh() {
  rsf_reset; rsf_rule review.specialists_mode "$1"
  scratch_rm "$CH/state"; scratch_rm "$CX"; mkdir -p "$CH/state" "$CX"; touch "$CH/flags/merge-conductor-actions"
  : > "$CH/logs/merge-conductor.log"; : > "$CH/logs/ALERTS.log"
  echo "PR_CREATED https://github.com/$MK/pull/41" > "$REC/RESULT"; printf 'findings\nTIER: 2\nVERDICT: APPROVE\n' > "$REC/review.md"
  echo "$H1" > "$REC/reviewed-sha"; : > "$REC/pipeline.log"
  [ "${2:-lead}" = - ] || jq -nc --arg h "$H1" --arg s "${2:-lead}" '{standing:{verdict:"MERGE",source:$s,id:31,created_at:"2026-11-01T08:00:00Z",head_sha:$h}}' > "$CX/standing.json"
}
c_tick() {
  ( cd "$C" && env PATH="$C/fakebin:$PATH" HARNESS="$CH" FLEET_CONF="$CH/fleet.conf" HARNESS_ENV_DIR= HARNESS_SECRET=test-secret-fixture JOBS_URL=http://worker.test JOBS_RETRIES=0 GH_TOKEN=pat-fixture \
    JOBS_SETTINGS_CACHE_S=0 MC_MERGE_BUDGET=5 MC_ENQUEUE_SETTLE=0 MC_MERGE_SETTLE=0 MC_MERGIFY_SETTLE=0 MC_MERGIFY_WAIT_S=0 MC_QUEUE_TTL=0 MC_MAIN_RED_DETECT=0 \
    bash "$CH/bin/merge-conductor.sh" >/dev/null 2>"$C/tick.err" ) || { echo "tick rc=$? stderr:"; tail -5 "$C/tick.err"; }
}
c_n() { if [ -f "$CX/$1" ]; then grep -c . "$CX/$1"; else echo 0; fi; }
c_row() { awk -F'\t' -v k="$MK#41" '$1==k' "$CH/state/merge-conductor/pr-state.tsv" 2>/dev/null; }
c_state() { c_row | cut -f2; }
c_log() { grep '#41' "$CH/logs/merge-conductor.log" | tail -8; }
c_sent() { echo "queue $(c_n queue) labels $(c_n labels) merges $(c_n merges) status $(c_n status)"; }
case_C() {
c_setup
c_fresh enforce; row "$MK" 41 "$H1" router done; row "$MK" 41 "$H1" access planned; c_tick
eq "Y1 tick: the row" "$(c_state)" WAIT_SPECIALIST
has "Y1 tick: why" "WAIT_SPECIALIST ${H1:0:8}: access planned" "$(c_row)"
eq "Y1 tick: nothing sent to the queue" "$(c_sent)" "queue 0 labels 0 merges 0 status 0"
eq "Y1 tick: the lane retries the lens, no request" "$(c_n lv.log)" 0
access done MERGE; c_tick
eq "Y2 tick: queued, lead-verdict=success" "$(c_n queue) $(grep -c 'state=success.*context=lead-verdict' "$CX/status" 2>/dev/null)" "1 1"
hasnt "Y2 tick: not held" "WAIT_SPECIALIST" "$(c_row)"
}
case_C2() {
c_setup
c_fresh enforce; c_tick; eq "Y3 tick 1: the row" "$(c_state)" WAIT_SPECIALIST; c_tick; c_tick
eq "Y3 three ticks: held, 1 request" "$(c_state) $(c_n lv.log)" "WAIT_SPECIALIST 1"
has "Y3 the request" "request $MK 41 $H1 --notes auto: specialist-lenses on ${H1:0:12}" "$(cat "$CX/lv.log")"
has "Y3 the log" "SPECIALISTS_REQUESTED on ${H1:0:8}: requested lead review #r9" "$(c_log)"
eq "Y3 nothing sent to the queue" "$(c_sent)" "queue 0 labels 0 merges 0 status 0"
eq "Y8 no comment, no alert, no human hold" "$(c_n comments) $(grep -c . "$CH/logs/ALERTS.log") $(grep -ciE 'needs.human' <<<"$(c_log)")" "0 0 0"
# The head's own review ended before: a new request changes nothing, so it is reset.
c_fresh enforce; printf '0\nrequested lead review #r7 on %s#41 @ %s (done)\n' "$MK" "${H1:0:12}" > "$CX/lv.request"; c_tick
has "Y3 an ended request, same notes: reset" "reset r7 --notes auto: specialist-lenses" "$(cat "$CX/lv.log")"
c_fresh enforce; printf '1\nHTTP 409\nlead-verdict: request refused: {"error":"exists","request":{"id":"r8","status":"superseded"}}\n' > "$CX/lv.request"; c_tick
has "Y3 an ended request, other notes: reset" "reset r8 --notes auto: specialist-lenses" "$(cat "$CX/lv.log")"
c_fresh enforce; printf '1\nHTTP 409\nlead-verdict: request refused: {"error":"exists","request":{"id":"r8","status":"running"}}\n' > "$CX/lv.request"; c_tick
eq "Y3 a request in flight: not reset" "$(grep -c '^reset' "$CX/lv.log")" 0
}
case_C3() {
c_setup
# A BLOCK that shadow stored, then enforce: one request, so the lane posts the BLOCK.
c_fresh enforce; row "$MK" 41 "$H1" router done; row "$MK" 41 "$H1" access done BLOCK; c_tick; c_tick
eq "Y3 a stored BLOCK: held, 1 request" "$(c_state) $(c_n lv.log)" "WAIT_SPECIALIST 1"
c_fresh enforce; rm -f "$CH/flags/merge-conductor-actions"; c_tick
eq "Y3 observe mode: held, 0 requests" "$(c_state) $(c_n lv.log)" "WAIT_SPECIALIST 0"
has "Y3 observe mode: said" "WOULD request the specialist lenses" "$(c_log)"
c_fresh shadow; row "$MK" 41 "$H1" access planned "" shadow; c_tick
eq "Y4 tick, shadow: queued, 0 requests" "$(c_n queue) $(c_n lv.log)" "1 0"
hasnt "Y4 tick, shadow: not in the log" "SPECIALIST" "$(c_log)"
c_fresh enforce; touch "$CX/rp.fail"; c_tick
eq "Y5 tick, unreadable: held, 0 requests" "$(c_state) $(c_n lv.log)" "WAIT_SPECIALIST 0"
for m in shadow off; do
  c_fresh "$m"; row "$MK" 41 "$H1" access planned "" "$m"; touch "$CX/rp.fail"; c_tick
  eq "Y5 tick, $m, unreadable: queued, 0 requests" "$(c_n queue) $(c_n lv.log)" "1 0"
  hasnt "Y5 tick, $m, unreadable: not held" "WAIT_SPECIALIST" "$(c_row)"
  has "Y5 tick, $m, unreadable: said" "no hold, review.specialists_mode is $m" "$(c_log)"
done
c_fresh enforce human; row "$MK" 41 "$H1" router done; row "$MK" 41 "$H1" access planned; c_tick
eq "Y8 tick, a human MERGE stands: queued" "$(c_n queue) $(c_n lv.log)" "1 0"
}

# ── K: the tick hook of the lead review lane ──
req() { rsf_sql "INSERT INTO lead_review_requests (id,repo,pr,head_sha,status,created_at,updated_at) VALUES ('$1','$BH',$2,'$3','$4','2026-12-28T00:00:00Z',$([ "${5:-}" = now ] && echo "strftime('%Y-%m-%dT%H:%M:%SZ','now')" || echo "'2026-12-28T00:00:00Z'"))"; }
k_fresh() { rsf_reset; rsf_sql "DELETE FROM lead_review_requests"; rsf_rule review.specialists_mode "$1"; standing "${2:-lead}" "${3:-MERGE}"; }
sent() { sed -nE 's#^POST /api/lead-reviews(/([^/ ]+)/reset)? (.*)$#\2|\3#p' "$T/log/worker"; }
h() { printf '%040x' "$1"; }
case_K() {
k_fresh enforce; for i in 1 2 3 4 5; do row "$BH" "$i" "$(h "$i")" access planned; done
req q1 1 "$(h 1)" done; req q3 3 "$(h 3)" running; req q4 4 "$(h 4)" superseded now; lwf_tick
eq "Y9 sent back: the ended request and the head with none" "$(sent | cut -d'|' -f1 | tr '\n' ' ')" "q1   "
has "Y9 a reset carries the note" '{"append_notes":"auto: specialist-lenses owed on ' "$(sent | head -n 1)"
eq "Y9 a new request" "$(sent | sed -n 2p | cut -d'|' -f2 | jq -r '"\(.repo) \(.pr) \(.head_sha) \(.scope_notes)"')" "$BH 2 $(h 2) auto: specialist-lenses owed on $(h 2 | cut -c1-12)"
eq "Y9 no agent call" "$(lwf_cnt . "$T/log/agent-prs")" 0
k_fresh enforce; for i in 1 2 3 4 5; do row "$BH" "$i" "$(h "$i")" access failed "" enforce 1; done; lwf_tick
eq "Y9 at most owed_per_tick heads" "$(sent | wc -l | tr -d ' ')" 3
rm -f "$T/log"/*; echo 1 > "$FX/settings/review.specialists.owed_per_tick"; lwf_tick
eq "Y9 the settings row is read" "$(sent | wc -l | tr -d ' ')" 1
for k in "enforce lead BLOCK" "enforce human MERGE" "shadow lead MERGE"; do
  k_fresh $k; for i in $(seq 1 20); do row "$BH" "$i" "$(h "$i")" access planned; done; row "$BH" 21 "$(h 21)" access failed "" shadow 3
  [ "$k" = "shadow lead MERGE" ] || rsf_sql "DELETE FROM review_plan WHERE pr=21"
  lwf_tick; eq "Y4 $k, 20 owed heads: sent, alerts" "$(sent | wc -l | tr -d ' ') $(lwf_cnt . "$T/log/lane-alert")" "0 0"
done
k_fresh enforce; row "$BH" 6 "$(h 6)" access failed "" enforce 3; lwf_tick; A=$(cat "$T/log/lane-alert"); lwf_tick
eq "Y9 no attempt left: 1 alert over 2 ticks, 0 sent" "$(lwf_cnt . "$T/log/lane-alert") $(sent | wc -l | tr -d ' ')" "1 0"
has "Y9 the alert" "$BH#6 @$(h 6 | cut -c1-12): the access review did not finish in 3 runs (run 3: the answer is empty)" "$A"
eq "Y8 the alert asks no person for a review" "$(grep -ciE 'human|person|by hand|needs-human' <<<"$A")" 0
k_fresh enforce; row "$BH" 1 "$(h 1)" access planned; : > "$FX/rp.fail"; lwf_tick
eq "Y9 the worker down: nothing sent" "$(sent | wc -l | tr -d ' ')" 0
}

# ── M: the Mr Red requeue ──
# The real mru_requeue and mru_conductor_hold over the real rs_ready and jobs client.
# The conductor lib is a stub: it holds nothing and logs each requeue.
case_M() {
scratch_install_closure bin/lib/mr-red-unblock.sh "$H" >/dev/null || bad "setup: no closure of bin/lib/mr-red-unblock.sh"
[ -r "$H/bin/lib/review-ready.sh" ] && ok || bad "setup: the mr-red-unblock closure has no bin/lib/review-ready.sh"
cat > "$H/bin/lib/merge-conductor-lib.sh" <<EOF
main_red_flag() { return 1; }
pdg_hold() { return 1; }
mc_ready_why_kind() { :; }
mc_row_get() { :; }
mc_handoff_id() { echo x; }
mc_requeue_mergify() { echo "\$*" >> "$T/log/requeue"; }
EOF
mru() { # mru — OUT and RC of the requeue of demo-os#1 at $SHA
  RC=0; rm -f "$T/log/requeue"
  OUT=$( cd "$T" && HARNESS="$H" FLEET_CONF="$H/fleet.conf" bash -c '
      . "$HARNESS/bin/jobs-client.sh"; . "$HARNESS/bin/lib/gh-rest.sh"; . "$HARNESS/bin/lib/mr-red-unblock.sh" || exit 97
      mru_dw_owned() { return 1; }; mru_verdict() { echo merge; }
      mru_requeue "$1" 1 "$2" demo-os' _ "$DEMO" "$SHA" 2> "$T/mru.err" ) || RC=$?
}
q() { grep -c . "$T/log/requeue" 2>/dev/null || true; }
fresh; standing lead MERGE; row "$DEMO" 1 "$SHA" router done; row "$DEMO" 1 "$SHA" access planned; mru
eq "Y12 enforce, an owed lens: rc, outcome, requeues" "$RC $OUT $(q)" "0 conductor-hold specialist "
access done MERGE; mru
eq "Y12 enforce, access MERGE: rc, outcome, requeues" "$RC $OUT $(q)" "0 requeued 1"
fresh; standing lead MERGE; mru
eq "Y12 enforce, no router row" "$RC $OUT" "0 conductor-hold specialist"
fresh shadow; standing lead MERGE; row "$DEMO" 1 "$SHA" access planned "" shadow; mru
eq "Y12 shadow, an owed lens: requeued" "$RC $OUT $(q)" "0 requeued 1"
fresh; standing lead MERGE; row "$DEMO" 1 "$SHA" access planned; : > "$FX/rp.fail"; mru
eq "Y12 enforce, an unreadable plan: fails closed" "$RC $OUT $(q)" "1 hold-unread specialist-unread "
fresh shadow; standing lead MERGE; : > "$FX/rp.fail"; mru
eq "Y12 shadow, an unreadable plan: requeued" "$RC $OUT $(q)" "0 requeued 1"
fresh; standing human MERGE; row "$DEMO" 1 "$SHA" access planned; mru
eq "Y12 a human MERGE clears it" "$RC $OUT $(q)" "0 requeued 1"
rm -f "$FX/rp.fail"; mv "$H/bin/lib/review-ready.sh" "$T/rr.off"; fresh; mru; mv "$T/rr.off" "$H/bin/lib/review-ready.sh"
eq "Y12 a box without the lib: not configured" "$RC $OUT $(q)" "1 hold-unread not-configured "
}

# ── E: the ways onto main that are not the conductor's own tick ──
# Each driver runs the shipped block over the real rs_ready and jobs client. A merge, a
# label or a queue ask is one line of $T/log/sink; lead-verdict.sh logs to $T/log/lv.
case_E() {
local p x
for x in bin/lib/mc/queue.sh bin/lib/archie-fm-queue/enqueue.sh; do scratch_install_closure "$x" "$H" >/dev/null || bad "setup: no closure of $x"; done
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/log/lv"\n' "$T" > "$H/bin/lead-verdict.sh"
cut_block() { awk -v b="# >>> $2" -v e="# <<< $2" 'index($0,b)==1{f=1;next} index($0,e)==1{exit} f' "$DIR/$1"; }
cut_block bin/lib/rb/result.sh "tier-1 merge gate" > "$T/e.tier1"
cut_block bin/review-prs.sh "review-prs merge" > "$T/e.review"
{ cut_block bin/merge-queue.sh "conductor verdict gate"; cut_block bin/merge-queue.sh mq_land; } > "$T/e.mq"
for x in tier1 review mq; do [ -s "$T/e.$x" ] && ok || bad "setup: the block of $x was not found"; done
cat > "$T/e.sh" <<'EOF'
set -uo pipefail
. "$HARNESS/bin/jobs-client.sh"
STAMP() { echo TS; }
sink() { printf '%s\n' "$*" >> "$SINK"; }
gh() { case "$*" in *"pr merge"*) sink "$*" ;; esac; }
gh_pr_merge_rest() { sink "merge $*"; printf mergesha; }
mc_queue_conductor_only() { return 1; }
mc_pr_queued() { return 1; }
mc_rest_status() { printf 403; }
flag_active() { return 1; } # no switch is on
SLUG=example-org/demo-os; PROJECT=demo-os; URL="https://github.com/$SLUG/pull/1"; LOG="$E/e.log"
case "$1" in
  tier1)
    BUILD="$E/build"; ALERTS="$E/alerts"; KEY=D-1; TIER=1; PR_URL="$URL"; HEADBOUND_SHA="$HEAD"; BUILDER_NO_MERGE=""
    QA_NOTE=""; MIG_NOTE=""; REBASE_NOTE=""; CLOSES_LINE="Closes #1"
    RESULT() { echo "RESULT $*"; }; BB() { :; }; CLOSE_ISSUE_AFTER_MERGE() { :; }
    . "$E/e.tier1" ;;
  review)
    rp_prov_is_claude() { [ "${1:-}" = claude ]; }
    mc_pr_view() { case "$2" in *base*) echo main ;; *) echo MERGED ;; esac; }
    . "$E/e.review"
    # The gates before this one, which have their own suites.
    rp_ticket_fence() { return 1; }; bg_review_hold() { return 1; }; hold_main_red() { return 1; }
    merge_step 1 "$HEAD" claude ;;
  mq)
    hb_sha() { :; }; mq_pr() { echo "$HEAD"; }
    . "$E/e.mq"; mq_land 1 "$HEAD" ;;
  ask|train|requeue)
    [ "$1" != train ] || export MC_QC_EXEMPT=train
    . "$HARNESS/bin/lib/mc/queue.sh"
    mc_num_of_url() { echo "${1##*/}"; }; _mc_qc_affirm() { :; }
    mc_log() { printf '%s\n' "$*" >> "$LOG"; }
    # The first write is refused, so the run ends there.
    prr_write() { sink "$*"; return 1; }
    if [ "$1" = requeue ]; then mc_requeue_mergify "$SLUG" "$URL" "$HEAD"; else mc_enqueue_mergify "$SLUG" "$URL" "$HEAD"; fi ;;
  afq)
    AFM_LOG="$LOG"; . "$HARNESS/bin/lib/archie-fm-queue/enqueue.sh"
    to_lane_hold() { return 1; }; to_lane_lead_fence() { return 1; }; pdg_hold() { return 1; }; bg_scan() { return 0; }; afq_root() { :; }
    if afq_conductor_gates demo-os "$SLUG" 1 "$URL" "$HEAD" bot ticket/d-1; then sink ask; else echo "$AFQ_GATE"; fi ;;
esac
EOF
# way <name> — that path one time: SENT = lines in the sink, WRC = its rc, SAID = what it said
way() {
  rm -f "$T/log/sink" "$T/log/lv" "$T/e.log"; mkdir -p "$T/build"; echo start > "$T/build/pipeline.log"; WRC=0
  ( cd "$T" && HARNESS="$H" H="$H" MC_H="$H" FLEET_CONF="$H/fleet.conf" SINK="$T/log/sink" E="$T" HEAD="$SHA" bash "$T/e.sh" "$1" ) > "$T/way.out" 2>&1 || WRC=$?
  SENT=0; [ ! -s "$T/log/sink" ] || SENT=$(grep -c . "$T/log/sink")
  SAID=$(cat "$T/way.out" "$T/build/pipeline.log" "$T/e.log" 2>/dev/null)
}
for p in tier1 review mq ask requeue afq; do
  fresh; standing lead MERGE; row "$DEMO" 1 "$SHA" router done; row "$DEMO" 1 "$SHA" access planned; way "$p"
  eq "Y13 $p, enforce, an owed lens: writes" "$SENT" 0
  has "Y13 $p, enforce: the reason" "access planned" "$SAID"
  [ ! -e "$T/log/lv" ] && ok || bad "Y13 $p: a head with a plan asks for none: $(cat "$T/log/lv")"
  case "$p" in ask|requeue) eq "Y13 $p, enforce: rc" "$WRC" 99 ;; tier1) has "Y13 tier1: the PR stays open" "RESULT PR_CREATED" "$SAID" ;; esac
  access done MERGE; way "$p"; eq "Y13 $p, enforce, every lens stands: writes ($SAID)" "$SENT" 1
  touch "$FX/rp.fail"; way "$p"; eq "Y13 $p, enforce, an unreadable plan: writes" "$SENT" 0
  fresh shadow; standing lead MERGE; row "$DEMO" 1 "$SHA" access planned "" shadow; way "$p"
  eq "Y13 $p, shadow control: writes" "$SENT" 1
  touch "$FX/rp.fail"; way "$p"; eq "Y13 $p, shadow, an unreadable plan: writes" "$SENT" 1
done
# A train PR has no plan: its members were asked.
fresh; way train; eq "Y13 the train PR: writes" "$SENT" 1
fresh; way ask; eq "Y13 the same PR without the exemption: writes, rc" "$SENT $WRC" "0 99"
# A lane that merges directly can be the only reader of the head: it asks for the plan.
for p in tier1 review mq; do
  fresh; standing lead MERGE; way "$p"
  eq "Y13 $p, enforce, no plan at all: writes, the request" "$SENT $(cat "$T/log/lv" 2>/dev/null)" "0 request $DEMO 1 $SHA --notes auto: specialist-lenses on ${SHA:0:12}"
done
}

# ── S: the readers of the conductor states ──
case_S() {
( . "$DIR/bin/lib/mc/log.sh" >/dev/null 2>&1; [[ " $MC_STATES " == *" WAIT_SPECIALIST "* ]] ) && ok || bad "Y11 MC_STATES"
( HARNESS_DEPLOYMENT_FILE=/dev/null; . "$DIR/bin/lib/stuck-work/classify.sh" >/dev/null 2>&1; [[ $SW_CONDUCTOR_STATES == *" WAIT_SPECIALIST "* ]] ) && ok || bad "Y11 stuck-work"
( . "$DIR/bin/lib/utilization/section-prs.sh" >/dev/null 2>&1; [[ " $UTIL_PR_REVIEW_STATES " == *" WAIT_SPECIALIST "* ]] ) && ok || bad "Y11 utilization"
grep -q '"WAIT_SPECIALIST"' "$DIR/worker/jobs/src/routes/conductor-held.js" && ok || bad "Y11 the worker's CONDUCTOR_STATES"
eq "Y11 ttl and budget" "$(export HARNESS="$H" MC_H="$H" MC_STATE_DIR="$H/state"; . "$DIR/bin/lib/mc/classify.sh" >/dev/null 2>&1; . "$DIR/bin/lib/mc/locks.sh" >/dev/null 2>&1
  echo "$(mc_ttl WAIT_SPECIALIST) $(MC_TTL_WAIT_SPECIALIST=60 mc_ttl WAIT_SPECIALIST) $(mc_budget WAIT_SPECIALIST) $(MC_BUDGET_WAIT_SPECIALIST=5 mc_budget WAIT_SPECIALIST)")" "21600 60 7200 5"
eq "Y11 what a stuck row waits on" "$( . "$DIR/bin/lib/mc/classify.sh" >/dev/null 2>&1; mc_stuck_waiting_on WAIT_SPECIALIST "x y")" "the planned specialist reviews of this head (x y)"
eq "Y11 drain-doctor" "$( . "$DIR/bin/lib/drain-doctor.sh" >/dev/null 2>&1; dd_classify WAIT_SPECIALIST "x" - | cut -f1; dd_advice wait-specialist | wc -l | tr -d ' ')" "wait-specialist
1"
}

# ── V: `show` prints the plan ──
show() { RC=0; ( cd "$T" && HARNESS="$H" bash "$H/bin/lead-verdict-real.sh" show "$DEMO" 1 "$@" ) > "$T/show.out" 2> "$T/show.err" || RC=$?; }
case_V() {
fresh shadow
jq -nc --arg h "$SHA" '{head:$h, standing:{id:7, source:"lead", verdict:"MERGE"}, truncated:false,
  rows:[{id:7, created_at:"2026-12-28T00:00:00Z", head_sha:$h, verdict:"MERGE", source:"lead"}]}' > "$FX/verdicts.json"
show "$SHA"
eq "Y6 no row: rc" "$RC" 0
eq "Y6 no row: the last line" "$(tail -n 1 "$T/show.out")" "plan: none stored"
row "$DEMO" 1 "$SHA" router done; row "$DEMO" 1 "$SHA" access done BLOCK
rsf_sql "UPDATE review_plan SET reason='the diff changes a role file: src/roles.ts', trigger_rule='perm-path', block_class='auth-bypass,tenant-leak', reviewer_model='m-fixture', reviewer_vendor='openai', cost_usd=0.42 WHERE lens='access'"
row "$DEMO" 2 "$SHA" access planned; row "$DEMO" 1 "$(printf '%040x' 9)" access planned
show "$SHA"
eq "Y6 rc" "$RC" 0
eq "Y6 one line for each stored row of the head" "$(grep -c '^plan' "$T/show.out")" 2
eq "Y6 the lens line" "$(grep -P '^plan\t[^\t]*\taccess\t' "$T/show.out")" \
  "$(printf 'plan\t%s\taccess\tdone\tBLOCK\tauth-bypass,tenant-leak\tperm-path\tthe diff changes a role file: src/roles.ts\tm-fixture\topenai\t0.42' "${SHA:0:12}")"
has "Y6 an unknown cost is said" "$(printf 'router\tdone\t-\t-\t-\tfixture\t-\t-\tunknown')" "$(cat "$T/show.out")"
eq "Y6 the verdict rows come first" "$(cut -f1 "$T/show.out" | sed -n '2p;3p')" "#7
plan"
show; eq "Y6 no head: every head of the PR" "$RC $(grep -c '^plan' "$T/show.out")" "0 3"
for k in fail none; do
  : > "$FX/rp.$k"; show "$SHA"; rm -f "$FX/rp.$k"
  eq "Y6 plan read $k: rc and last line" "$RC $(tail -n 1 "$T/show.out")" "0 review plan: unreadable"
  has "Y6 plan read $k: the verdict row is still printed" "#7" "$(cat "$T/show.out")"
done
# The verdict read decides the exit code, as before.
: > "$FX/verdicts.fail"; show "$SHA"; eq "Y6 the verdict read fails: rc" "$RC" 1
}

# ── L: the land lane stores the classes ──
# rep <job> <pr> <truncated> <finding line>... — the report artifact of one lead review
rep() {
  local j="$1" n="$2" t="$3"; shift 3
  { printf '# Lead review x (%s#%s at %s)\n\n- verdict: BLOCK\n\n' "$DEMO" "$n" "$SHA"; printf '%s\n' "$@"; printf '\nVERDICT: BLOCK\n'; } > "$T/rep.body"
  jq -nc --rawfile b "$T/rep.body" --argjson t "$t" '{artifact_kind:"lead_review_report", artifact_ref:"x", phase_id:null, detail:({body:$b, truncated:$t, path:"p"} | tojson)}' > "$T/art/$j.lead_review_report"
}
# lreq <id> <pr> <job> <verdict> — one finished request
lreq() { jq -nc --arg i "$1" --argjson n "$2" --arg j "$3" --arg v "$4" --arg r "$DEMO" --arg h "$SHA" '{id:$i, repo:$r, pr:$n, head_sha:$h, status:"done", verdict:$v, reviewer_model:"m-fixture",
  report_ref:"x.md", promoted_verdict_at:null, detail:null, job_id:$j, created_at:"2026-12-28T00:00:00Z", updated_at:"2026-12-28T00:00:00Z"}'; }
# posted <pr> — the block_class of each verdict row that the lane sent for that PR
posted() { sed -nE 's#^POST /api/verdicts (\{.*\}).*$#\1#p' "$T/log/worker" | jq -r --argjson n "$1" 'select(.pr == $n) | "\(.verdict) \(.block_class // "none")"'; }
case_L() {
scratch_install_closure bin/lead-review-land.sh "$H" >/dev/null || bad "setup: no closure of bin/lead-review-land.sh"
cp "$DIR/bin/lead-verdict.sh" "$H/bin/lead-verdict.sh"
fresh shadow; echo box-hub > "$H/state/box-name"; : > "$FX/art.report"
for n in 1 2 3 4 5 6; do echo "$SHA" > "$FX/head.$n"; done
rep j1 1 false '- [BLOCK auth-bypass] src/a.ts:1: a' '- [NOTE] src/b.ts:1: b' '- [BLOCK Tenant-Leak] src/c.ts:1: c' '- [BLOCK auth-bypass] src/d.ts:1: d'
rep j2 2 true  '- [BLOCK money] src/a.ts:1: a'
rep j4 4 false '- [BLOCK] src/a.ts:1: a'
rep j5 5 false 'A quote: - [BLOCK secret] is not a finding' '- [BLOCK data-loss] src/a.ts:1: a'
{ lreq r1 1 j1 BLOCK; lreq r2 2 j2 BLOCK; lreq r3 3 j3 BLOCK; lreq r4 4 j4 BLOCK; lreq r5 5 j5 BLOCK; lreq r6 6 j6 MERGE; } | jq -sc . > "$FX/rows.json"
( cd "$T" && HARNESS="$H" FLEET_CONF="$H/fleet.conf" HUB_BOX_NAME=box-hub LANE_GATE_DISABLE=1 LEAD_VERDICT_TOKEN_FILE="$LEAD_VERDICT_TOKEN_FILE" bash "$H/bin/lead-review-land.sh" ) > "$T/land.out" 2>&1
eq "Y7 two classes, each once" "$(posted 1)" "BLOCK auth-bypass,tenant-leak"
eq "Y7 a truncated report sends none, and not the one before" "$(posted 2)" "BLOCK none"
eq "Y7 no report sends none" "$(posted 3)" "BLOCK none"
eq "Y7 a finding with no class word" "$(posted 4)" "BLOCK untagged"
eq "Y7 only finding lines count" "$(posted 5)" "BLOCK data-loss"
eq "Y7 a MERGE after a BLOCK sends none" "$(posted 6)" "MERGE none"
[ "$FAIL" = 0 ] || { cat "$T/land.out"; tail -20 "$H/logs/lead-review-land.log"; }
# The CLI: only with BLOCK, and only what the worker takes.
post() { : > "$T/log/worker"; RC=0; ( cd "$T" && HARNESS="$H" bash "$H/bin/lead-verdict.sh" post "$DEMO" 1 "$SHA" "$@" ) > "$T/post.out" 2>&1 || RC=$?; }
post MERGE --block-class auth-bypass
eq "Y7 --block-class on MERGE: rc, posts" "$RC $(posted 1 | wc -l | tr -d ' ')" "2 0"
has "Y7 --block-class on MERGE: said" "block-class is only for BLOCK" "$(cat "$T/post.out")"
for v in "Auth-Bypass" "a,,b" "a b" ",a" "$(printf 'a%.0s' $(seq 201))"; do
  post BLOCK --block-class "$v"; eq "Y7 a bad class list '${v:0:12}': rc, posts" "$RC $(posted 1 | wc -l | tr -d ' ')" "2 0"
done
post BLOCK --block-class money,wrong-data; eq "Y7 a good class list" "$RC $(posted 1)" "0 BLOCK money,wrong-data"
}

DEMO=example-org/demo-os
for c in "$@"; do "case_$c"; done
echo "review-specialists-ready.bh-11928: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
