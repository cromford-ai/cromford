#!/bin/bash
# bin/deploy-revert-drill.sh [--keep <dir>] — the monthly drill of the deploy
# revert (BH-12016, part of BH-11925). Hub lane, no model call, no vendor call.
#
# It plays one bad deploy in a scratch box (bin/lib/deploy-drill-fixture.sh) with
# the REAL lanes of this harness: three merges go live, the sign-in breaks, the QA
# file blames the middle one. bin/deploy-watch.sh must open one PR that reverts it.
# The scratch box has no lead token, so bin/deploy-revert-review.sh, as the hub,
# must then send one review request for that PR head.
#
# THE ROW. Ledger revert_drill/fleet = green | red, {v, at, steps, failed, vendor_calls}.
# No project can act on a deploy_watch.mode=act row without a green one that is
# younger than deploy_watch.drill_max_age_d (dr_act_ready, bin/lib/deploy-revert.sh).
# Red, or a row that was not written: one critical alert, id revert-drill, exit 1.
#
# WHAT IT DOES NOT PROVE. GitHub, the lead review service and the settings are
# fakes there. The first real revert proves those.
#
# --keep <dir> leaves the scratch box in <dir>, a new folder, to read.
# Clock seam: DEPLOY_ROLLBACK_NOW. Off: flags/lane-off-deploy-revert-drill.
# gh-rest: no-graphql
set -uo pipefail
H="${HARNESS:-/root/harness}"; export HARNESS="$H"
KEEP=""
case "$#:${1:-}" in 0:) ;; 2:--keep) KEEP="$2" ;; *) echo "usage: deploy-revert-drill.sh [--keep <dir>]" >&2; exit 2 ;; esac
[ -z "$KEEP" ] || [ ! -e "$KEEP" ] || { echo "deploy-revert-drill: $KEEP exists" >&2; exit 2; }
. "$H/bin/lib/env-path.sh" 2>/dev/null || harness_env_dir() { printf '%s\n' "$H/env"; }
# shellcheck disable=SC1091
set -a; . "$(harness_env_dir "$H")/global.env" 2>/dev/null; set +a
# shellcheck source=bin/lib/lane-gate.sh
. "$H/bin/lib/lane-gate.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit deploy-revert-drill
command -v lane_env_apply >/dev/null 2>&1 && lane_env_apply deploy-revert-drill
# shellcheck source=/dev/null
. "$H/bin/jobs-client.sh" 2>/dev/null
set -uo pipefail
case "${DEPLOY_ROLLBACK_NOW:-}" in ''|*[!0-9]*) AT=$(date -u +%s) ;; *) AT=$DEPLOY_ROLLBACK_NOW ;; esac
mkdir -p "$H/logs"
page() { "$H/bin/lane-alert.sh" --severity critical --id revert-drill deploy-revert-drill "$1" >/dev/null 2>&1 || true; }

STEPS=0; FAILED=()
step() { # step <what must be true> <got> <want>
  STEPS=$((STEPS+1))
  if [ "$2" = "$3" ]; then echo "ok    $1"; else FAILED+=("$1"); echo "FAIL  $1 (got '$2', want '$3')"; fi
}
T=$(mktemp -d "${TMPDIR:-/tmp}/revert-drill.XXXXXX") || { page "the revert drill could not make a scratch folder"; exit 1; }
trap 'rm -rf "$T"' EXIT
W="${KEEP:-$T/w}"; P=drill-fixture

play() {
  local g a b c m0 now br head det
  # shellcheck source=bin/lib/deploy-drill-fixture.sh
  . "$H/bin/lib/deploy-drill-fixture.sh" 2>/dev/null && mkdir -p "$W" && ddf_make "$W" "$H/bin" "$P" >/dev/null 2>&1
  step "the scratch box is there" "$?" 0; [ "${#FAILED[@]}" = 0 ] || return
  now=$((DDF_T0+3600)); export DDF_AT=$((DDF_T0+3000))
  g=$(git -C "$W/origins/$P.git" rev-parse main)
  a=$(ddf_commit "$W" "$P" src/a.ts a 11); b=$(ddf_commit "$W" "$P" src/b.ts b 12 merge); c=$(ddf_commit "$W" "$P" src/c.ts c 13)
  ddf_good "$W" "$P" "$g"; ddf_drill_row "$W" green "$DDF_T0"; ddf_set "$W" deploy_watch.mode act; ddf_serve "$W" "$P" "$c"; touch "$W/no-lead-token"
  m0=$(git -C "$W/origins/$P.git" rev-parse main)

  ddf_tick "$W" "$P" "$now" >/dev/null 2>&1
  step "a good deploy opens no PR" "$(ddf_row "$W" deploy_watch "$P" | cut -f1) $(ddf_count "$W/calls/gh" '^pr create')" "watching 0"
  echo bounce > "$W/fake/signin-$P"
  printf '2026-12-22 05:00:00Z %s-X-1 %s PASS\n2026-12-22 05:00:00Z %s-X-2 %s FAIL\n' "$P" "${a:0:8}" "$P" "${b:0:8}" > "$W/fake/qa-done.txt"; export DR_QA_DONE="$W/fake/qa-done.txt"
  ddf_tick "$W" "$P" $((now+300)) >/dev/null 2>&1
  step "one revert PR" "$(ddf_count "$W/calls/gh" '^pr create')" 1
  br=$(git -C "$W/origins/$P.git" for-each-ref --format='%(refname)' refs/heads/rollback); head=$(git -C "$W/origins/$P.git" rev-parse -q --verify "${br:-none}")
  step "it takes back the merge that broke the sign-in, and only that one" "$(git -C "$W/origins/$P.git" ls-tree -r --name-only "${head:-none}" src 2>/dev/null | paste -sd,)" "src/a.ts,src/base.ts,src/c.ts"
  step "main did not move" "$(git -C "$W/origins/$P.git" rev-parse main)" "$m0"
  det=$(ddf_row "$W" deploy_revert "$P@$c")
  step "the row says opened, by the watch, rule qa-fail" "${det%%	*} $(jq -r '"\(.by) \(.rule)"' <<<"${det#*	}" 2>/dev/null)" "opened watch qa-fail"
  step "the PR is in the hotfix lane" "$(ddf_count "$W/calls/labels" hotfix)" 1
  step "one ticket is open again, with its comment" "$(paste -sd, "$W/calls/ticket" 2>/dev/null)" "comment org/$P 12,reopen org/$P 12"
  step "one critical alert" "$(ddf_count "$W/calls/alerts" '^critical')" 1
  step "the box asks the hub for the review, and rings it" "$(jq -r .review <<<"${det#*	}" 2>/dev/null) $(ddf_count "$W/calls/wakes" 'lead-land')" "hub 1"

  rm -f "$W/no-lead-token"; ddf_run "$W" $((now+360)) deploy-revert-review.sh >/dev/null 2>&1
  step "the hub sends one review request for the PR head" "$(cat "$W/calls/lead" 2>/dev/null)" "request org/$P 901 $head"
  step "the row says sent" "$(ddf_row "$W" deploy_revert "$P@$c" | cut -f2- | jq -r .review 2>/dev/null)" sent

  ddf_tick "$W" "$P" $((now+600)) >/dev/null 2>&1; ddf_run "$W" $((now+660)) deploy-revert-review.sh >/dev/null 2>&1
  step "a second run opens and asks nothing" "$(ddf_count "$W/calls/gh" '^pr create') $(ddf_count "$W/calls/lead")" "1 1"
  step "no vendor was called" "$(cat "$W/calls/vendor")" ""
}
play

V=0; [ ! -s "$W/calls/vendor" ] || V=$(grep -c . "$W/calls/vendor")
ST=green; [ "${#FAILED[@]}" = 0 ] || ST=red
DET=$(jq -nc --argjson at "$AT" --argjson n "$STEPS" --argjson v "$V" '{v:1, at:$at, steps:$n, failed:$ARGS.positional, vendor_calls:$v}' --args ${FAILED[@]+"${FAILED[@]}"})
echo "revert drill: $ST, $STEPS steps, ${#FAILED[@]} failed"
echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') revert drill: $ST $DET" >> "$H/logs/deploy-revert-drill.log"
if ! job_ledger_put revert_drill fleet "$ST" "$DET" >/dev/null 2>&1; then
  page "The revert drill is $ST, but its row was not written. Run bin/deploy-revert-drill.sh again on the hub."; exit 1
fi
if [ "$ST" = red ]; then
  page "The revert drill is red: $(printf '%s; ' "${FAILED[@]}")No project acts on a bad deploy until it is green. Run bin/deploy-revert-drill.sh --keep <dir> on the hub."; exit 1
fi
"$H/bin/lane-alert.sh" --resolve --id revert-drill deploy-revert-drill "the revert drill is green" >/dev/null 2>&1 || true
exit 0
