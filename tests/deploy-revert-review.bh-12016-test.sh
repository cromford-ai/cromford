#!/bin/bash
# tests/deploy-revert-review.bh-12016-test.sh — the hub asks for the review of a
# revert PR that a project box opened (BH-12016).
#
# WHAT IS UNDER TEST. dr_opened_put in bin/lib/deploy-revert.sh, called by the real
# bin/deploy-watch.sh and bin/deploy-train.sh on a box with no lead token; then
# the real bin/deploy-revert-review.sh; then its call in the real
# bin/lead-review-land.sh. The world is bin/lib/deploy-drill-fixture.sh.
#   R*  writer to reader, the retries and the refusals
#   N*  the rows that get no request
#   L*  the land lane
# hub-load: writes a fake bin/jobs-client.sh into the scratch box; no real hub script runs
# Run from anywhere: bash tests/deploy-revert-review.bh-12016-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
. "$SRC/bin/lib/deploy-drill-fixture.sh" || { echo "FAIL: no fixture"; exit 1; }
PASS=0; FAIL=0
is() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1 (got '$2', want '$3')"; fi; }
has() { case "$2" in *"$3"*) PASS=$((PASS+1)) ;; *) FAIL=$((FAIL+1)); echo "FAIL: $1 ('$3' not in: ${2:0:400})" ;; esac; }
W="$T/w"; T0=$DDF_T0; T1=$((T0+3600)); N=0; export DDF_AT=$((T0+3000))
ddf_make "$W" "$SRC/bin" p0 || { echo "FAIL: the scratch world did not build"; exit 1; }
rdet() { ddf_row "$W" deploy_revert "$P@$C" | cut -f2- | jq -r "$1" 2>/dev/null; }
rst() { ddf_row "$W" deploy_revert "$P@$C" | cut -f1; }
head_now() { git -C "$W/origins/$P.git" rev-parse "$(jq -r .head.ref "$W/fake/prs.jsonl")"; }
lead() { cat "$W/calls/lead" 2>/dev/null; }
hub() { ddf_run "$W" "${1:-$T1}" deploy-revert-review.sh; }
# opened <watch|train>: that lane opens a revert PR on a box with no lead token
opened() {
  N=$((N+1)); P="r$N"; ddf_reset "$W"; ddf_project "$W" "$P" || { echo "FAIL: project $P"; exit 1; }
  local g; g=$(git -C "$W/origins/$P.git" rev-parse main); C=$(ddf_commit "$W" "$P" src/c.ts c 13)
  touch "$W/no-lead-token"; ddf_set "$W" deploy_watch.mode act
  if [ "$1" = watch ]; then
    ddf_good "$W" "$P" "$g"; ddf_drill_row "$W" green "$T0"; ddf_serve "$W" "$P" "$C"; echo 500 > "$W/fake/page-$P"; ddf_tick "$W" "$P" "$T1"
  else ddf_ready "$W" "$P" green "$T0"; ddf_queue "$W" "$P" "$C"; ddf_train "$W" "$P" "$T1"; fi
}

# ── R the round trip, for both writers ──────────────────────────────────────
for by in watch train; do
  opened "$by"; H=$(head_now)
  is "R $by: the row asks the hub" "$(rst) $(rdet '"\(.by) \(.pr) \(.head) \(.review)"')" "opened $by 901 $H hub"
  is "R $by: one ring of the land lane, no request from the box" "$(cat "$W/calls/wakes" 2>/dev/null)|$(lead)" "org/$P lead-land 901 lead-land:901@${H:0:12}|"
  rm -f "$W/no-lead-token"; hub
  is "R $by: the hub sends one request for the PR head" "$(lead)" "request org/$P 901 $H"
  is "R $by: the row says sent, and for which head" "$(rst) $(rdet '"\(.review) \(.review_head) \(.review_at) \(.pr) \(.rule)"')" "opened sent $H $T1 901 single"
  hub $((T1+900)); is "R $by: a second run sends nothing" "$(lead | grep -c .)" 1
done
is "R the message of the train says who sends it" "$(ddf_count "$W/calls/beats" 'the hub sends the review request')" 1
opened watch; rm -f "$W/no-lead-token"; ddf_git -C "$W/dev/$P" fetch -q; ddf_git -C "$W/dev/$P" checkout -q -B x "origin/$(jq -r .head.ref "$W/fake/prs.jsonl")"
echo more > "$W/dev/$P/m"; ddf_git -C "$W/dev/$P" add -A; ddf_git -C "$W/dev/$P" commit -qm more; ddf_git -C "$W/dev/$P" push -q origin "x:$(jq -r .head.ref "$W/fake/prs.jsonl")"; H0=$(rdet .head); hub
is "R a moved head is asked by its new sha" "$(lead) $([ "$(head_now)" != "$H0" ] && echo moved)" "request org/$P 901 $(head_now) moved"
opened watch; rm -f "$W/no-lead-token"; touch "$W/lead-exists"; hub; is "R a request that exists counts as sent" "$(rdet .review) $(ddf_count "$W/calls/alerts" revert-review)" "sent 0"
opened watch; rm -f "$W/no-lead-token"; touch "$W/lead-refused"; hub; hub $((T1+900))
is "R a refusal: the row stays, warn alerts with one id" "$(rdet .review) $(ddf_count "$W/calls/alerts" "^warn	revert-review-$P-901	")" "hub 2"
rm -f "$W/lead-refused"; hub $((T1+1800)); is "R a refusal is tried again, and its alert ends" "$(rdet .review) $(cut -d' ' -f1-3 "$W/calls/resolved")" "sent --resolve --id revert-review-$P-901"
opened watch; rm -f "$W/no-lead-token"; touch "$W/put-down"; hub; rm -f "$W/put-down"; is "R sent was not written: still hub" "$(rdet .review)" hub
hub $((T1+900)); is "R the next run asks for the same head and writes it" "$(lead | sort -u | grep -c .) $(rdet .review)" "1 sent"
# The row could not be written: the message carries the command, and nothing rings.
note() { # note <put rc> — dr_opened_put with a ledger that answers <put rc>
  env -i PATH="$W/fakebin:$PATH" HARNESS="$W" DEPLOY_ROLLBACK_NOW="$T1" LANE_GATE_DISABLE=1 bash -c '. "$1/bin/lib/deploy-revert.sh"; job_ledger_put() { return '"$1"'; }; wake_lane_put() { echo RING; }
    PROJECT=p SLUG=org/p TARGET=$2 SHAS=$2 LOG=/dev/null DR_PR=7 DR_URL=u DR_HEAD=$2 DR_REVERTED=$2 DR_REVIEW=hub DR_NOTE="; the hub sends the review request"; dr_opened_put single none why; echo "$DR_NOTE"' x "$SRC" "$C"
}
is "R no row: the message has the hand command and not a promise" "$(note 1)" "; review request failed, run on the hub: bin/harness-ctl.sh review org/p 7 $C"
is "R a row: the message keeps the promise" "$(note 0)" "; the hub sends the review request"

# ── N no request ────────────────────────────────────────────────────────────
no() { rm -f "$W/no-lead-token"; hub; is "N $1: no request" "$(lead)" ""; [ -z "${2:-}" ] || is "N $1: the row" "$(rdet .review)" "$2"; }
edit() { local s d; s=$(rst); d=$(rdet "$1 | tojson"); printf 'deploy_revert\t%s@%s\t%s\t%s\n' "$P" "$C" "${2:-$s}" "$d" >> "$W/fake/ledger.tsv"; }
pr() { jq -c "$1" "$W/fake/prs.jsonl" > "$W/j" && cp "$W/j" "$W/fake/prs.jsonl"; }
opened watch; edit '.review="sent"'; no "already sent" sent
edit '.review="closed"'; no "already closed" closed
edit 'del(.review)'; no "a row from before this change" null
edit '.review="hub"' observed; no "a row that is not opened" hub
opened watch; pr '.state="closed"'; no "a closed PR" closed
opened watch; pr '.head.repo.full_name="someone/fork"'; no "a head from a fork" hub
opened watch; pr '.head.repo=null'; no "a head repo that is gone" hub
opened watch; pr '.head.ref="feature/x"'; no "another branch name" hub
opened watch; edit '.url="https://github.com/other/repo/pull/901"'; no "the address of another repo" hub
opened watch; edit '.pr=902'; no "a number that is not the one in the address" hub
opened watch; sed -i "/^$P /d" "$W/fleet.conf"; no "an unknown project" hub
opened watch; touch "$W/pull-down"; no "the PR read failed" hub; rm -f "$W/pull-down"; hub; is "N the PR read works again: sent" "$(rdet .review)" sent
opened watch; touch "$W/list-rows-down"; rm -f "$W/no-lead-token"; hub; is "N the row list did not answer: rc 1, no request" "$? $(lead)" "1 "
is "0 vendor calls" "$(cat "$W/calls/vendor")" ""

# ── L the land lane calls it ────────────────────────────────────────────────
LH="$T/lh"; mkdir -p "$LH/bin" "$LH/state" "$LH/logs" "$LH/env" "$LH/catalog"; ln -s "$SRC/bin/lib" "$LH/bin/lib"
cp "$SRC/bin/lead-review-land.sh" "$LH/bin/"
printf '_jobs_req() { echo "$1 $2" >> "$HARNESS/order"; echo "{\\"requests\\":[],\\"truncated\\":false}"; }\nJOBS_URL=http://jobs.example.test\n' > "$LH/bin/jobs-client.sh"
printf '#!/bin/bash\necho lead\n' > "$LH/bin/lead-verdict.sh"; chmod +x "$LH/bin/"*.sh
land() { : > "$LH/order"; env -i PATH="$PATH" HOME="$T" HARNESS="$LH" LANE_GATE_DISABLE=1 HUB_BOX_NAME=box-hub BOX_NAME=box-hub LEAD_VERDICT_TOKEN_FILE="$T/tok" bash "$LH/bin/lead-review-land.sh"; }
echo tok-fixture-1 > "$T/tok"; chmod 600 "$T/tok"
land; is "L with no script the lane still runs" "$? $(grep -c 'GET /api/lead-reviews' "$LH/order")" "0 1"
printf '#!/bin/bash\n{ true >&9; } 2>/dev/null && echo "fd9 open" >> "$HARNESS/order"; echo hub-request >> "$HARNESS/order"; exit 1\n' > "$LH/bin/deploy-revert-review.sh"; chmod +x "$LH/bin/deploy-revert-review.sh"
land; is "L the script runs before the lane's own list, without the lock, and its failure stops nothing" "$? $(cut -c1-22 "$LH/order" | paste -sd,)" "0 hub-request,GET /api/lead-reviews?"

# The scratch world must run the shipped script, not a copy or a stub.
is "the world runs the real deploy-revert-review.sh" "$(readlink -f "$W/bin/deploy-revert-review.sh")" "$(readlink -f "$SRC/bin/deploy-revert-review.sh")"
is "the world runs the real deploy-watch.sh" "$(readlink -f "$W/bin/deploy-watch.sh")" "$(readlink -f "$SRC/bin/deploy-watch.sh")"
echo "deploy-revert-review: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
