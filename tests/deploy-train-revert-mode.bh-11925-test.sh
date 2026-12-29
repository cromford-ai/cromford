#!/bin/bash
# tests/deploy-train-revert-mode.bh-11925-test.sh — the settings row that says
# whether the deploy train reverts a failed deploy (BH-11925).
#
# WHAT IS UNDER TEST. The real bin/deploy-train.sh and bin/lib/deploy-revert.sh
# with DEPLOY_ROLLBACK=on and a target that production never serves, in the
# scratch world of bin/lib/deploy-drill-fixture.sh.
#   T5  observe, off, a bad value, an outage and an act row that is not ready
#       change nothing; observe leaves one row and one alert
#   A*  what acts: no row, and act with its coverage row and a green drill
#   X*  the exit paths, one named state each
#   K*  the seed rows have the values of the code fallbacks
# Run from anywhere: bash tests/deploy-train-revert-mode.bh-11925-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
. "$SRC/bin/lib/deploy-drill-fixture.sh" || { echo "FAIL: no fixture"; exit 1; }
PASS=0; FAIL=0
is() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1 (got '$2', want '$3')"; fi; }
has() { case "$2" in *"$3"*) PASS=$((PASS+1)) ;; *) FAIL=$((FAIL+1)); echo "FAIL: $1 ('$3' not in: ${2:0:400})" ;; esac; }
W="$T/w"; T0=$DDF_T0; T1=$((T0+3600)); DAY=86400; N=0; export DDF_AT=$((T0+3000))
ddf_make "$W" "$SRC/bin" p0 || { echo "FAIL: the scratch world did not build"; exit 1; }
prs() { ddf_count "$W/calls/gh" '^pr create'; }
rrow() { ddf_row "$W" deploy_revert "$P@$C"; }
tlog() { cat "$W/logs/deploy-train.log" 2>/dev/null; }
branches() { git -C "$W/origins/$P.git" for-each-ref --format='%(refname)' refs/heads/rollback; }
# PRs, rollback branches, labels, ticket calls, pauses, stops, review requests.
quiet() { echo "$(prs) $(branches | grep -c .) $(ddf_count "$W/calls/labels") $(ddf_count "$W/calls/ticket") $(ddf_count "$W/calls/pauses") $(awk -F'\t' '$1=="deploy_stop"' "$W/fake/ledger.tsv" 2>/dev/null | grep -c .) $(ddf_count "$W/calls/lead")"; }
NOTHING="0 0 0 0 0 0 0"
# batch [mode]: two merges, the second a true merge commit, queued and not served.
batch() {
  N=$((N+1)); P="t$N"; ddf_reset "$W"; ddf_project "$W" "$P" || { echo "FAIL: project $P"; exit 1; }
  A=$(ddf_commit "$W" "$P" src/a.ts a 11); C=$(ddf_commit "$W" "$P" src/c.ts c 12 merge)
  ddf_queue "$W" "$P" "$A" "$C"
  [ -z "${1:-}" ] || ddf_set "$W" deploy_watch.mode "$1"
}
train() { ddf_train "$W" "$P" "$T1"; }

# ── T5 observe, for the fleet row and for the project row ───────────────────
for k in deploy_watch.mode deploy_watch.mode.PROJECT; do
  batch; ddf_set "$W" "${k/PROJECT/$P}" observe; M0=$(git -C "$W/origins/$P.git" rev-parse main); train; train
  is "T5 $k observe: nothing changed" "$(quiet)" "$NOTHING"
  is "T5 $k observe: main does not move" "$(git -C "$W/origins/$P.git" rev-parse main)" "$M0"
  is "T5 $k observe: one observed row with the shas and the rule" "$(rrow | cut -f1) $(rrow | cut -f2- | jq -r '"\(.rule) \(.shas|join(","))"')" "observed batch $A,$C"
  is "T5 $k observe: the row is written once" "$(awk -F'\t' '$1=="deploy_revert"' "$W/fake/ledger.tsv" | grep -c .)" 1
  is "T5 $k observe: one warn alert after two departures" "$(ddf_count "$W/calls/alerts" "^warn	deploy-revert-$P-${C:0:8}	deploy-train ") $(ddf_count "$W/calls/alerts")" "1 1"
  is "T5 $k observe: one WOULD REVERT log line" "$(grep -c 'WOULD REVERT (observe)' <<<"$(tlog)")" 1
  is "T5 $k observe: the batch stays queued" "$(ls "$W/state/deploy-queue/$P" | grep -c .)" 2
done
batch act; ddf_ready "$W" "$P" green "$T0"; ddf_set "$W" "deploy_watch.mode.$P" off; train
is "T5 a project row off wins over a ready act row: a log line only" "$(quiet)|$(ddf_count "$W/calls/alerts")|$(rrow | cut -f1)" "$NOTHING|0|"
has "T5 off: the log says so" "$(tlog)" "revert mode off"
batch ACT; ddf_ready "$W" "$P" green "$T0"; train
is "T5 a bad value is observe" "$(quiet) $(rrow | cut -f1)" "$NOTHING observed"
has "T5 the log names the bad value" "$(tlog)" "bad value 'ACT'"
batch act; ddf_ready "$W" "$P" green "$T0"; touch "$W/settings-down"; train; rm -f "$W/settings-down"
is "T5 a mode that does not answer is observe" "$(quiet) $(rrow | cut -f1)" "$NOTHING observed"

# ── act and not ready ───────────────────────────────────────────────────────
notready() { # notready <name> <what the log names>
  train; is "T5 act with $1 is observe" "$(quiet) $(rrow | cut -f1)" "$NOTHING observed"
  has "T5 act with $1: the log names it" "$(tlog)" "$2"
}
batch act; notready "no coverage row" "has no coverage row"
batch act; ddf_ready "$W" "$P" green "$T0"; sed -i 's/"signin":{"state":"ok"/"signin":{"state":"missing"/' "$W/fake/ledger.tsv"; notready "no signed-in check" "signin missing"
batch act; ddf_ready "$W" "$P" red "$T0"; notready "a red drill" "last revert drill is red"
batch act; ddf_ready "$W" "$P" green $((T1-41*DAY)); notready "a drill 41 days old" "older than 40 days"
batch act; ddf_ready "$W" "$P" green $((T1-41*DAY)); ddf_set "$W" deploy_watch.drill_max_age_d 42; train
is "A the drill age is a settings row" "$(prs)" 1

# ── A act ───────────────────────────────────────────────────────────────────
batch act; ddf_ready "$W" "$P" green $((T1-39*DAY)); train
is "A1 act, complete coverage and a drill 39 days old: one PR" "$(prs)" 1
is "A1 the revert takes back both, the true merge commit too" "$(git -C "$W/origins/$P.git" ls-tree -r --name-only "$(branches)" | paste -sd,)" "src/base.ts"
is "A1 the opened row has the PR" "$(rrow | cut -f1) $(rrow | cut -f2- | jq -r '"\(.pr) \(.rule)"')" "opened 901 batch"
batch; train; is "A2 no mode row: the train reverts as before" "$(prs) $(rrow | cut -f1)" "1 opened"

# ── X the exit paths ────────────────────────────────────────────────────────
batch observe; touch "$W/put-down"; train; rm -f "$W/put-down"
is "X1 observe, the row was not written: nothing sent" "$(quiet) $(ddf_count "$W/calls/alerts")" "$NOTHING 0"
train; is "X1 the next departure writes it" "$(rrow | cut -f1) $(ddf_count "$W/calls/alerts")" "observed 1"
batch; touch "$W/pr-create-down"; train; rm -f "$W/pr-create-down"
is "X2 no PR number: no opened row, no ticket call" "$(rrow | cut -f1)|$(ddf_count "$W/calls/ticket")" "|0"
has "X2 the log says so" "$(tlog)" "GitHub returned no PR number"
for r in $(branches); do git -C "$W/origins/$P.git" update-ref -d "$r"; done
train; is "X2 the next departure opens it" "$(rrow | cut -f1)" opened
batch; echo later >> "$W/dev/$P/src/c.ts"; ddf_git -C "$W/dev/$P" commit -q -am later; ddf_git -C "$W/dev/$P" push -q origin main; train
is "X3 a conflict: today's escalation, no PR" "$(prs) $(ddf_count "$W/calls/beats" 'could not be prepared cleanly (partial)')" "0 1"
batch; touch "$W/label-down"; train; rm -f "$W/label-down"
is "X4 a failed label does not hide the PR" "$(rrow | cut -f1) $(ddf_count "$W/calls/beats" 'label failed')" "opened 1"
batch observe; sed -i 's/DEPLOY_ROLLBACK=on/DEPLOY_ROLLBACK=off/' "$W/env/$P.env"; train
is "X5 DEPLOY_ROLLBACK=off keeps its path: its alert, no observed row" "$(ddf_count "$W/calls/alertlines" 'NOT serving') $(rrow | cut -f1)" "1 "

# ── K the seed rows ─────────────────────────────────────────────────────────
knob() { env -i PATH="$PATH" bash -c '. "$0/bin/lib/deploy-revert.sh"; LOG=/dev/null; dr_knob "$1"' "$SRC" "$1"; }
seed() { sed -n "s/^ *('deploy_watch\.$1', *'\([^']*\)'.*/\1/p" "$SRC"/worker/jobs/schema.d/*bh-11925-deploy-revert-knobs.sql; }
is "K the seeded mode" "$(seed mode)" observe
is "K drill_max_age_d: seed and fallback" "$(seed drill_max_age_d) $(knob drill_max_age_d)" "40 40"
is "K stop_ttl_s: seed and fallback" "$(seed stop_ttl_s) $(knob stop_ttl_s)" "604800 604800"
is "K verified_rows: seed and fallback" "$(seed verified_rows) $(knob verified_rows)" "1000 1000"
is "0 vendor calls" "$(cat "$W/calls/vendor")" ""

echo "deploy-train-revert-mode: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
