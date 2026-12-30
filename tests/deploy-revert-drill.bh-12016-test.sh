#!/bin/bash
# tests/deploy-revert-drill.bh-12016-test.sh — the monthly drill of the deploy
# revert (BH-12016).
#
# WHAT IS UNDER TEST. The real bin/deploy-revert-drill.sh. It plays the live check
# watch, the revert PR and the hub's review request in a scratch box. The outer
# harness here is a stub that records the drill row and the alerts.
#   T7  green with 0 vendor calls and no secret; red when the revert step or the
#       hub request step is broken
#   X*  the row that act mode reads, a row that was not written
# hub-load: removes two scripts from a scratch copy to break the drill; the suite runs neither
# Run from anywhere: bash tests/deploy-revert-drill.bh-12016-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
is() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1 (got '$2', want '$3')"; fi; }
has() { case "$2" in *"$3"*) PASS=$((PASS+1)) ;; *) FAIL=$((FAIL+1)); echo "FAIL: $1 ('$3' not in: ${2:0:400})" ;; esac; }
NOW=1798000000

# world <name>: a harness whose scripts are the real ones, by link; its ledger and
# its alerts are stubs. lib/ is a real folder, so one lib can be replaced.
world() {
  H="$T/$1"; mkdir -p "$H/bin/lib" "$H/logs" "$H/state" "$H/locks" "$H/env" "$H/tmp"; ln -s "$SRC/catalog" "$H/catalog"
  local f; for f in "$SRC"/bin/*; do [ "${f##*/}" = lib ] || ln -s "$f" "$H/bin/${f##*/}"; done
  for f in "$SRC"/bin/lib/*; do ln -s "$f" "$H/bin/lib/${f##*/}"; done
  rm -f "$H/bin/jobs-client.sh" "$H/bin/lane-alert.sh"
  cat > "$H/bin/jobs-client.sh" <<'JC'
job_ledger_put() { [ -f "$HARNESS/put-down" ] && return 1; printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" >> "$HARNESS/rows"; }
job_ledger_row() { local r; r=$(awk -F'\t' -v k="$1" -v key="$2" '$1==k && $2==key {r=$3"\t"$4} END{print r}' "$HARNESS/rows" 2>/dev/null); [ -n "$r" ] || return 2; jq -nc --arg s "${r%%	*}" --arg d "${r#*	}" '{status:$s, detail:$d}'; }
setting_get() { return 2; }
JC
  printf '#!/bin/bash\necho "$*" >> "$HARNESS/alerts"\n' > "$H/bin/lane-alert.sh"; chmod +x "$H/bin/lane-alert.sh"
}
drill() { # the box's own secrets are in the environment, as cron would have them
  scratch_rm "$H/keep"; env HARNESS="$H" TMPDIR="$H/tmp" LANE_GATE_DISABLE=1 DEPLOY_ROLLBACK_NOW="$NOW" GH_TOKEN=tok-fixture-outer OUTER_SECRET_TOKEN=tok-fixture-2 HARNESS_SECRET=tok-fixture-3 \
    bash "$H/bin/deploy-revert-drill.sh" --keep "$H/keep" > "$H/out" 2>&1
}
row() { awk -F'\t' '$1=="revert_drill" && $2=="fleet" {r=$3"\t"$4} END{print r}' "$H/rows" 2>/dev/null; }

# ── T7 green ────────────────────────────────────────────────────────────────
world good; drill; RC=$?
is "T7 the drill passes" "$RC $(row | cut -f1)" "0 green"
[ "$RC" = 0 ] || cat "$H/out"
is "T7 the row has a time, all steps and no failed one" "$(row | cut -f2- | jq -r '"\(.at) \(.steps > 10) \(.failed | length) \(.vendor_calls)"')" "$NOW true 0 0"
is "T7 the vendor-call log is there and empty" "$([ -f "$H/keep/calls/vendor" ] && wc -c < "$H/keep/calls/vendor" | tr -d ' ')" 0
is "T7 one request for the PR head, sent by the hub step" "$(grep -c '^request org/' "$H/keep/calls/lead")" 1
is "T7 no secret of the outer world reaches a lane" "$(grep -cE '^(OUTER_SECRET_TOKEN|HARNESS_SECRET)$' "$H/keep/calls/envnames") $(grep -rl 'tok-fixture-outer\|tok-fixture-2\|tok-fixture-3' "$H/keep" 2>/dev/null | grep -c .)" "0 0"
has "T7 the fakes recorded the environment" "$(cat "$H/keep/calls/envnames")" "DEPLOY_ROLLBACK_NOW"
is "T7 no critical alert; an old one ends" "$(cat "$H/alerts")" "--resolve --id revert-drill deploy-revert-drill the revert drill is green"
is "T7 the outer ledger got the drill row only" "$(cut -f1 "$H/rows" | sort -u)" revert_drill

# ── X act mode reads this row ───────────────────────────────────────────────
printf 'deploy_watch\tp\tgood\t{"checks":{"smoke":{"state":"ok","ok_at":1},"signin":{"state":"ok","ok_at":1}}}\n' >> "$H/rows"
ready() { env HARNESS="$H" DEPLOY_ROLLBACK_NOW="$1" bash -c '. "$HARNESS/bin/jobs-client.sh"; . "$HARNESS/bin/lib/deploy-revert.sh"; LOG=/dev/null; if dr_act_ready p; then echo ready; else echo "$DR_NOT_READY"; fi'; }
is "X the green row makes act ready for 40 days" "$(ready $((NOW+40*86400)))|$(ready $((NOW+41*86400)))" "ready|the last green revert drill is older than 40 days"
rm -f "$H/alerts"; touch "$H/put-down"; drill; is "X the row was not written: exit 1 and one critical alert" "$? $(grep -c 'severity critical' "$H/alerts")" "1 1"
bash "$SRC/bin/deploy-revert-drill.sh" --nope >/dev/null 2>&1; is "X bad usage" "$?" 2
is "X no scratch folder of the drill is left" "$(find "$H/tmp" -maxdepth 1 \( -name "revert-drill.*" -o -name "deploy-*" -o -name "dt-*" -o -name "drg.*" \) | grep -c .)" 0  # the lane gate keeps its own cache there

# ── T7 red ──────────────────────────────────────────────────────────────────
red() { # red <name> <the step the row must name>
  drill; is "T7 $1: exit 1, a red row, one critical alert" "$? $(row | cut -f1) $(grep -c 'severity critical --id revert-drill ' "$H/alerts")" "1 red 1"
  has "T7 $1: the row names the step" "$(row | cut -f2- | jq -r '.failed | join("; ")')" "$2"
  is "T7 $1: act is not ready" "$(ready "$NOW")" "the last revert drill is red"
}
world norevert; printf 'deploy_watch\tp\tgood\t{"checks":{"smoke":{"state":"ok","ok_at":1},"signin":{"state":"ok","ok_at":1}}}\n' > "$H/rows"
rm "$H/bin/lib/deploy-revert.sh"; { cat "$SRC/bin/lib/deploy-revert.sh"; echo 'dr_open_pr() { DR_NOTE=partial; return 1; }'; } > "$H/bin/lib/deploy-revert.sh"; red "a broken revert step" "one revert PR"
world nohub; printf 'deploy_watch\tp\tgood\t{"checks":{"smoke":{"state":"ok","ok_at":1},"signin":{"state":"ok","ok_at":1}}}\n' > "$H/rows"
rm "$H/bin/deploy-revert-review.sh"; printf '#!/bin/bash\nexit 0\n' > "$H/bin/deploy-revert-review.sh"; chmod +x "$H/bin/deploy-revert-review.sh"; red "a broken hub request" "the hub sends one review request"

echo "deploy-revert-drill: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
