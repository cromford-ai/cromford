#!/bin/bash
# tests/no-output-alert.bh-11585-test.sh — BH-11585: the `no-output` and
# `cost-per-pr` alerts per project (bin/lib/no-output.sh noo_check, called from
# bin/pipeline-health.sh), and the 7-day merged-PR cut of bin/cost-rollup.sh.
#
# The alert path is the real one: alert_emit() and alert() are cut out of
# bin/pipeline-health.sh, over a stub bin/alert-line.sh that appends the line
# to logs/ALERTS.log. The worker is a fake _jobs_req that answers from seeded
# row files and logs every call.
#
#   1. 25 builds, 0 PRs, no milestone source -> exactly 1 no-output line with
#      `builds=25 prs_opened=0` and the top RESULT class with its count.
#   2. 25 builds, 1 PR opened -> no alert.
#   3. 25 builds, 0 PRs, 4 milestones (the noo_milestones seam) -> no alert.
#   4. 19 builds, 0 PRs -> no alert; the settings row lowers the minimum.
#   5. the same state on the next 3 ticks of the day -> still 1 line; the next
#      day -> 1 more.
#   6. after a PR opens -> 1 RESOLVED … cleared line, and no second one.
#   7. 7-day cost $2,000 and 5 merged PRs -> 1 cost-per-pr line with
#      usd_per_pr=400; under 10 builds in 7 d, or $140 per PR -> none.
#   8. the check makes GET calls only, writes no flag file and calls no pause,
#      release or flag verb.
#   9. bin/cost-rollup.sh: a PR merged 7 days and 1 hour ago is not counted in
#      the 7-day merged count; one merged 6 days 23 hours ago is.
#  10. a failed read is "not judged": no alert and no clear.
#  11. the pipeline-health block sits in the `PH_MODE != project` group and
#      calls noo_check; the seed holds the 4 settings rows.
# Run from anywhere: bash tests/no-output-alert.bh-11585-test.sh  (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
LIB="$DIR/bin/lib/no-output.sh"
PH="$DIR/bin/pipeline-health.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v flock >/dev/null || { echo "flock missing — skipping"; exit 0; }
[ -r "$LIB" ] || { echo "FAIL: $LIB missing"; exit 1; }

NOW=1796700000   # 2026-12-08 03:20:00Z
iso() { jq -nr --argjson t "$1" '$t | todate'; }

# The alert path of the lane, cut from the render.
awk '/^alert_emit\(\) \{/{f=1} /^alert\(\) \{/{f=1} f{print} f&&/^\}/{f=0}' "$PH" > "$T/alertfns.sh"
grep -q '^alert_emit() {' "$T/alertfns.sh" && grep -q '^alert() {' "$T/alertfns.sh" && ok \
  || bad "setup: could not cut alert_emit() and alert() from bin/pipeline-health.sh"

# The fake worker and settings reader. Seed files (per harness dir $H):
#   fix/jobs.tsv       <project> TAB <created_at iso>          one build job a line
#   fix/artifacts.tsv  <kind> TAB <project> TAB <updated_at iso> TAB <job_id> TAB <ref>
#   fix/settings.tsv   <key> TAB <value>
#   fix/fail           a path fragment: a GET that holds it fails
cat > "$T/fakes.sh" <<'EOF'
_qp() { sed -n "s/.*[?&]$1=\([^&]*\).*/\1/p" <<<"$2"; }
_jobs_req() {
  printf '%s %s\n' "$1" "$2" >> "$H/calls.log"
  local f; f=$(cat "$H/fix/fail" 2>/dev/null)
  [ -n "$f" ] && case "$2" in *"$f"*) return 1 ;; esac
  case "$1 $2" in
    "GET /api/jobs?"*)
      awk -F'\t' -v p="$(_qp project "$2")" -v a="$(_qp from "$2")" -v b="$(_qp to "$2")" \
        '$1 == p && $2 >= a && $2 < b {n++} END{printf "{\"jobs\":[],\"totals\":{\"total\":%d}}\n", n}' "$H/fix/jobs.tsv" ;;
    "GET /api/artifacts?"*)
      awk -F'\t' -v k="$(_qp kind "$2")" -v p="$(_qp project "$2")" -v s="$(_qp since "$2")" \
        '$1 == k && $2 == p && $3 > s {print $4 "\t" $5}' "$H/fix/artifacts.tsv" \
        | jq -Rsc '{artifacts: [split("\n")[] | select(length > 0) | split("\t") | {job_id: .[0], artifact_ref: .[1]}]}' ;;
    *) return 1 ;;
  esac
}
setting_get() {
  local v; v=$(awk -F'\t' -v k="$1" '$1 == k {print $2}' "$H/fix/settings.tsv" 2>/dev/null)
  [ -n "$v" ] || return 2
  printf '%s' "$v"
}
EOF

mkh() { # mkh <name> — a fresh harness dir; prints its path
  local h="$T/$1"
  mkdir -p "$h/bin" "$h/logs" "$h/state/cost" "$h/locks" "$h/flags" "$h/fix"
  echo '{}' > "$h/state/health-alerted.json"
  echo '{"projects":{}}' > "$h/state/cost/summary.json"
  : > "$h/fix/jobs.tsv"; : > "$h/fix/artifacts.tsv"; : > "$h/fix/settings.tsv"; : > "$h/calls.log"
  : > "$h/logs/ALERTS.log"
  cat > "$h/bin/alert-line.sh" <<'EOF'
#!/bin/bash
while [ $# -gt 0 ]; do case "$1" in --severity|--id|--project) shift 2 ;; *) break ;; esac; done
printf '%s\n' "$*" >> "$HARNESS/logs/ALERTS.log"
EOF
  printf '#!/bin/bash\nprintf "%%s\\n" "$1" >> "%s/beats.log"\n' "$h" > "$h/bin/beat.sh"
  chmod +x "$h/bin/alert-line.sh" "$h/bin/beat.sh"
  scratch_install_closure bin/lib/no-output.sh "$h" >/dev/null 2>&1 || echo "FAIL: closure install of bin/lib/no-output.sh" >&2
  printf '%s\n' "$h"
}
builds() { # builds <h> <project> <n> <epoch>
  local i; for ((i = 0; i < $3; i++)); do printf '%s\t%s\n' "$2" "$(iso "$4")"; done >> "$1/fix/jobs.tsv"
}
art() { # art <h> <kind> <project> <epoch> <job> <ref>
  printf '%s\t%s\t%s\t%s\t%s\n' "$2" "$3" "$(iso "$4")" "$5" "$6" >> "$1/fix/artifacts.tsv"
}
RN=0
results() { # results <h> <project> <n> <ref> <epoch>
  local i; for ((i = 0; i < $3; i++)); do RN=$((RN + 1)); art "$1" result "$2" "$5" "r-$RN" "$4"; done
}
tick() { # tick <h> <now> [extra shell run before the check] — one noo_check for project p1
  H="$1" NOW="$2" EXTRA="${3:-}" bash -c '
    STAMP() { date -u "+%Y-%m-%d %H:%M:%SZ"; }
    DEDUP="$H/state/health-alerted.json"; DEDUP_LOCK="$DEDUP.lock"
    FIRED="$H/state/health-fired.test"; ALQ_MAX=20; ALQ_N=0
    . "$1"; . "$2"; eval "$EXTRA"; . "$3"
    HARNESS="$H" noo_check "$NOW" p1' _ "$T/alertfns.sh" "$T/fakes.sh" "$LIB" >/dev/null 2>&1
}
nlines() { grep -c -- "$2" "$1/logs/ALERTS.log" 2>/dev/null || true; }
seed25() { # seed25 <h> — 25 builds in the last 24 h with 21 + 3 + 1 results
  builds "$1" p1 25 $((NOW - 3600))
  results "$1" p1 21 'BUILD_DEFERRED prepr-verify could-not-run: builder gate on box-a (timeout 124) after 2 run(s) — no PR opened' $((NOW - 3000))
  results "$1" p1 3 'CAPPED execute at the soft cap' $((NOW - 3000))
  results "$1" p1 1 'PLANNED plan handed off' $((NOW - 3000))
  jq '.projects.p1 = {cost_24h: 712.4, cash_cost_24h: 31.25, merged_prs_24h: 0, cost_7d: 900, merged_prs_7d: 0}' \
    "$1/state/cost/summary.json" > "$1/s.tmp" && mv "$1/s.tmp" "$1/state/cost/summary.json"
}

# ---- 1. 25 builds, 0 PRs -------------------------------------------------------------
H1=$(mkh h1); seed25 "$H1"
tick "$H1" "$NOW"
[ "$(nlines "$H1" 'p1 no-output:')" = 1 ] && ok || bad "1: want exactly 1 no-output line: $(cat "$H1/logs/ALERTS.log")"
L=$(grep 'p1 no-output:' "$H1/logs/ALERTS.log" | head -1)
[[ "$L" == *"builds=25 prs_opened=0 "* ]] && ok || bad "1: the line holds builds=25 prs_opened=0: $L"
[[ "$L" == *"prs_merged=0 milestones=n/a cost_list_usd=712.4 cost_cash_usd=31.25"* ]] && ok || bad "1: the line holds the 5 numbers: $L"
[[ "$L" == *"BUILD_DEFERRED prepr-verify could-not-run x21, CAPPED x3, PLANNED x1"* ]] && ok || bad "1: the top 3 RESULT classes with counts: $L"
[[ "$L" == *"/p/p1"* ]] && ok || bad "1: the console link of the project: $L"
[[ "$L" == "[pipeline-health] "* ]] && ok || bad "1: the line goes out as a pipeline-health alert: $L"
grep -q '"alertid":"ph-nooutput_p1"' "$H1/beats.log" 2>/dev/null && ok || bad "1: alert() beats the row ph-nooutput_p1: $(cat "$H1/beats.log" 2>/dev/null)"
grep -q 'output 24h: p1 builds=25 prs_opened=0' "$H1/logs/pipeline-health.log" && ok || bad "1: one numbers line in logs/pipeline-health.log"

# ---- 5. the same state: 3 more ticks, then the next day ----------------------------------
for d in 3600 7200 10800; do tick "$H1" $((NOW + d)); done
[ "$(nlines "$H1" 'p1 no-output:')" = 1 ] && ok || bad "5: 3 more ticks of the same day keep 1 line, got $(nlines "$H1" 'p1 no-output:')"
[ "$(grep -c 'GET /api/jobs?' "$H1/calls.log")" = 4 ] && ok || bad "5: each due tick reads the builds once: $(grep -c 'GET /api/jobs?' "$H1/calls.log")"
tick "$H1" $((NOW + 10800 + 60))
[ "$(grep -c 'GET /api/jobs?' "$H1/calls.log")" = 4 ] && ok || bad "5: a tick inside every_s makes no call"
: > "$H1/fix/jobs.tsv"; : > "$H1/fix/artifacts.tsv"
builds "$H1" p1 25 $((NOW + 86400 - 3600))
results "$H1" p1 25 'BUILD_DEFERRED prepr-verify could-not-run: x' $((NOW + 86400 - 3000))
tick "$H1" $((NOW + 86400))
[ "$(nlines "$H1" 'p1 no-output:')" = 2 ] && ok || bad "5: the next day gives 1 more line, got $(nlines "$H1" 'p1 no-output:')"

# ---- 6. a PR opens: one cleared line ----------------------------------------------------
art "$H1" pr_url p1 $((NOW + 86400 + 600)) job-pr-1 'https://github.com/Acme/p1/pull/7'
tick "$H1" $((NOW + 86400 + 3600))
[ "$(nlines "$H1" 'RESOLVED nooutput:p1 — cleared:')" = 1 ] && ok || bad "6: 1 cleared line after a PR opens: $(cat "$H1/logs/ALERTS.log")"
grep -q 'RESOLVED nooutput:p1 — cleared: p1 builds=25 prs_opened=1 ' "$H1/logs/ALERTS.log" && ok || bad "6: the cleared line holds the numbers"
grep -q '"alertid":"ph-nooutput_p1","resolved":true' "$H1/beats.log" && ok || bad "6: the resolve beat closes ph-nooutput_p1"
[ "$(jq -r '.["nooutput:p1"] // "gone"' "$H1/state/health-alerted.json")" = gone ] && ok || bad "6: the TTL stamp is removed"
tick "$H1" $((NOW + 86400 + 7200))
[ "$(nlines "$H1" 'RESOLVED nooutput:p1')" = 1 ] && [ "$(nlines "$H1" 'p1 no-output:')" = 2 ] && ok || bad "6: the next tick writes no second cleared line and no alert"

# ---- 2. 25 builds, 1 PR opened ----------------------------------------------------------
H2=$(mkh h2); seed25 "$H2"
art "$H2" pr_url p1 $((NOW - 600)) job-pr-1 'https://github.com/Acme/p1/pull/7'
tick "$H2" "$NOW"
[ ! -s "$H2/logs/ALERTS.log" ] && ok || bad "2: 1 PR opened means no alert: $(cat "$H2/logs/ALERTS.log")"
grep -q 'output 24h: p1 builds=25 prs_opened=1' "$H2/logs/pipeline-health.log" && ok || bad "2: the numbers line says prs_opened=1"
# A PR artifact older than 24 h is not a PR opened in the window.
H2b=$(mkh h2b); seed25 "$H2b"
art "$H2b" pr_url p1 $((NOW - 90000)) job-old 'https://github.com/Acme/p1/pull/3'
tick "$H2b" "$NOW"
[ "$(nlines "$H2b" 'p1 no-output:')" = 1 ] && ok || bad "2: a PR from before the window does not stop the alert"

# ---- 3. 25 builds, 0 PRs, 4 milestones ---------------------------------------------------
H3=$(mkh h3); seed25 "$H3"
tick "$H3" "$NOW" 'noo_milestones() { echo 4; }'
[ ! -s "$H3/logs/ALERTS.log" ] && ok || bad "3: 4 milestones mean no alert: $(cat "$H3/logs/ALERTS.log")"
grep -q 'output 24h: p1 builds=25 prs_opened=0 prs_merged=0 milestones=4' "$H3/logs/pipeline-health.log" && ok || bad "3: the numbers line says milestones=4"
H3b=$(mkh h3b); seed25 "$H3b"
tick "$H3b" "$NOW" 'noo_milestones() { echo 0; }'
[ "$(nlines "$H3b" 'milestones=0 ')" = 1 ] && ok || bad "3: 0 milestones from a source still alerts"

# ---- 4. 19 builds -----------------------------------------------------------------------
H4=$(mkh h4); builds "$H4" p1 19 $((NOW - 3600)); builds "$H4" p1 30 $((NOW - 90000))
tick "$H4" "$NOW"
[ ! -s "$H4/logs/ALERTS.log" ] && ok || bad "4: 19 builds are under the fallback minimum of 20: $(cat "$H4/logs/ALERTS.log")"
[ "$(grep -c '/api/artifacts' "$H4/calls.log")" = 0 ] && ok || bad "4: under the minimum no artifact read is made"
H4b=$(mkh h4b); builds "$H4b" p1 19 $((NOW - 3600))
printf 'health.no_output.min_builds\t19\n' > "$H4b/fix/settings.tsv"
tick "$H4b" "$NOW"
[ "$(nlines "$H4b" 'builds=19 prs_opened=0')" = 1 ] && ok || bad "4: the settings row health.no_output.min_builds=19 is the minimum"
H4c=$(mkh h4c); seed25 "$H4c"
printf 'health.no_output.every_s\t0\n' > "$H4c/fix/settings.tsv"
tick "$H4c" "$NOW"
[ ! -s "$H4c/logs/ALERTS.log" ] && [ ! -s "$H4c/calls.log" ] && ok || bad "4: health.no_output.every_s=0 is off"

# ---- 7. cost per merged PR ----------------------------------------------------------------
cost7() { # cost7 <h> <cost_7d> <merged_7d>
  jq --argjson c "$2" --argjson m "$3" '.projects.p1 = {cost_24h: 10, cash_cost_24h: 1, merged_prs_24h: 0, cost_7d: $c, merged_prs_7d: $m}' \
    "$1/state/cost/summary.json" > "$1/s.tmp" && mv "$1/s.tmp" "$1/state/cost/summary.json"
}
H7=$(mkh h7); builds "$H7" p1 12 $((NOW - 3 * 86400)); cost7 "$H7" 2000 5
tick "$H7" "$NOW"
[ "$(nlines "$H7" 'p1 cost-per-pr:')" = 1 ] && ok || bad "7: want 1 cost-per-pr line: $(cat "$H7/logs/ALERTS.log")"
grep -q 'p1 cost-per-pr: usd_per_pr=400 ' "$H7/logs/ALERTS.log" && ok || bad "7: the line holds usd_per_pr=400: $(cat "$H7/logs/ALERTS.log")"
[ "$(nlines "$H7" 'no-output')" = 0 ] && ok || bad "7: no no-output line for 0 builds in 24 h"
tick "$H7" $((NOW + 3600))
[ "$(nlines "$H7" 'p1 cost-per-pr:')" = 1 ] && ok || bad "7: the next tick of the day keeps 1 line"
cost7 "$H7" 700 5
tick "$H7" $((NOW + 7200))
[ "$(nlines "$H7" 'RESOLVED costperpr:p1 — cleared: p1 usd_per_pr=140 ')" = 1 ] && ok || bad "7: \$140 per PR clears it: $(cat "$H7/logs/ALERTS.log")"
H7b=$(mkh h7b); builds "$H7b" p1 9 $((NOW - 3 * 86400)); cost7 "$H7b" 2000 5
tick "$H7b" "$NOW"
[ ! -s "$H7b/logs/ALERTS.log" ] && ok || bad "7: 9 builds in 7 d are under the minimum of 10: $(cat "$H7b/logs/ALERTS.log")"
H7c=$(mkh h7c); builds "$H7c" p1 12 $((NOW - 3 * 86400)); cost7 "$H7c" 2000 5
printf 'health.cost_per_pr.max_usd\t400\n' > "$H7c/fix/settings.tsv"
tick "$H7c" "$NOW"
[ ! -s "$H7c/logs/ALERTS.log" ] && ok || bad "7: the settings row health.cost_per_pr.max_usd=400 is the limit (400 is not above 400)"
H7d=$(mkh h7d); builds "$H7d" p1 12 $((NOW - 3 * 86400)); cost7 "$H7d" 2000 null
tick "$H7d" "$NOW"
[ ! -s "$H7d/logs/ALERTS.log" ] && ok || bad "7: an unknown merged count is not judged"

# ---- 8. alerts only: no pause, no release, no flag --------------------------------------
for h in "$H1" "$H7"; do
  [ -s "$h/calls.log" ] && [ "$(grep -cv '^GET ' "$h/calls.log")" = 0 ] && ok || bad "8: every worker call is a GET: $(grep -v '^GET ' "$h/calls.log" | head -3)"
  [ "$(grep -ciE 'pause|release|flag|queue|routing|lifecycle' "$h/calls.log")" = 0 ] && ok || bad "8: no pause, release, flag or queue call: $(grep -iE 'pause|release|flag|queue' "$h/calls.log" | head -3)"
  [ -z "$(find "$h/flags" -mindepth 1 2>/dev/null)" ] && ok || bad "8: no flag file is written: $(find "$h/flags" -mindepth 1)"
  [ "$(grep -ciE 'pause_board|queue-release|"kind":"(pause|halt)' "$h/beats.log" 2>/dev/null)" = 0 ] && ok || bad "8: no pause or release beat"
done
[ "$(grep -cE 'flag_set|pause_board|queue-release|queue_release|routing_set|harness-ctl|pause_set' "$LIB")" = 0 ] && ok \
  || bad "8: bin/lib/no-output.sh names no pause, flag or release verb"
[ "$(grep -cE '_jobs_req (POST|PUT|PATCH|DELETE)' "$LIB")" = 0 ] && ok || bad "8: bin/lib/no-output.sh makes no write call"

# ---- 10. a failed read is not judged -----------------------------------------------------
H10=$(mkh h10); seed25 "$H10"
tick "$H10" "$NOW"
printf '/api/jobs' > "$H10/fix/fail"
tick "$H10" $((NOW + 3600))
[ "$(nlines "$H10" 'RESOLVED')" = 0 ] && grep -q 'no-output: p1 not judged: the builds read failed' "$H10/logs/pipeline-health.log" && ok \
  || bad "10: a failed builds read writes no cleared line and 1 log line"
printf 'kind=pr_url' > "$H10/fix/fail"
tick "$H10" $((NOW + 7200))
[ "$(nlines "$H10" 'RESOLVED')" = 0 ] && grep -q 'not judged: builds=25 but the PR read failed' "$H10/logs/pipeline-health.log" && ok \
  || bad "10: a failed PR read is not judged"
H10b=$(mkh h10b); seed25 "$H10b"; printf 'kind=result' > "$H10b/fix/fail"
tick "$H10b" "$NOW"
grep -q 'p1 no-output: builds=25 .*Top RESULT classes: not read' "$H10b/logs/ALERTS.log" && ok || bad "10: a failed RESULT read still alerts: $(cat "$H10b/logs/ALERTS.log")"

# ---- 9. cost-rollup: the 7-day merged count is by merge time ----------------------------
awk '/^# >>> merged pr counts/{f=1;next} /^# <<< merged pr counts/{exit} f' "$DIR/bin/cost-rollup.sh" > "$T/merged.sh"
[ -s "$T/merged.sh" ] && ok || bad "9: could not cut the merged pr counts block"
if date -u -d "@$NOW" +%s >/dev/null 2>&1; then
  mkdir -p "$T/h9/cd" "$T/fake9"
  printf 'p1 Acme/p1 - - 1\n' > "$T/h9/fleet.conf"
  REAL_DATE=$(command -v date)
  # A clock for the block: its two relative dates are read from FAKE_NOW.
  cat > "$T/fake9/date" <<EOF
#!/bin/bash
a=()
for x in "\$@"; do
  case "\$x" in
    '7 days ago') x="@\$((FAKE_NOW - 604800))" ;;
    '24 hours ago') x="@\$((FAKE_NOW - 86400))" ;;
  esac
  a+=("\$x")
done
exec "$REAL_DATE" "\${a[@]}"
EOF
  # GitHub search: counts the fixture merge times at or after the query's cut.
  # A bare date cut means that day's 00:00:00Z, as on GitHub.
  cat > "$T/fake9/gh" <<'EOF'
#!/bin/bash
q="$*"
cut=$(sed -n 's/.*merged:>=\([0-9TZ:-]*\).*/\1/p' <<<"$q")
case "$cut" in *T*) ;; *) cut="${cut}T00:00:00Z" ;; esac
printf '%s\n' "$cut" >> "$FIX9/cuts.txt"
awk -v c="$cut" '$1 >= c {n++} END{printf "{\"total_count\": %d}\n", n}' "$FIX9/merged.txt"
EOF
  chmod +x "$T/fake9/date" "$T/fake9/gh"
  { iso $((NOW - 604800 - 3600)); iso $((NOW - 604800 + 3600)); } > "$T/merged.txt"
  ( export FAKE_NOW="$NOW" FIX9="$T" PATH="$T/fake9:$PATH" H="$T/h9" CD="$T/h9/cd" HARNESS_PR_AUTHORS_RESOLVED=operator
    bash -c '. "$0"' "$T/merged.sh" ) >/dev/null 2>&1
  ROW=$(cat "$T/h9/cd/merged-prs.tsv" 2>/dev/null)
  [ "$ROW" = $'p1\t1\t0\tdefault' ] && ok || bad "9: a PR merged 7 d 1 h ago is not in the 7-day count, one merged 6 d 23 h ago is (want p1 1 0 default, got: $ROW)"
  grep -qx "$(iso $((NOW - 604800)))" "$T/cuts.txt" 2>/dev/null && ok || bad "9: the 7-day cut is a full time, 7 x 24 h back: $(cat "$T/cuts.txt" 2>/dev/null)"
else
  echo "no-output-alert: skipped check 9 (cost-rollup needs GNU date -d)"
fi

# ---- 11. the pipeline-health block and the seed -------------------------------------------
A=$(grep -c '^# >>> no-output alerts (BH-11585)' "$PH"); B=$(grep -c '^# <<< no-output alerts' "$PH")
[ "$A" = 1 ] && [ "$B" = 1 ] && ok || bad "11: pipeline-health.sh must carry one block (open=$A close=$B)"
GRP=$(awk '/^if \[ "\$PH_MODE" != project \]; then$/{g=$0} /^fi # /{g=""} /^# >>> no-output alerts \(BH-11585\)/{print g; exit}' "$PH")
[ "$GRP" = 'if [ "$PH_MODE" != project ]; then' ] && ok || bad "11: the block must sit in the PH_MODE != project group (group: [$GRP])"
awk '/^# >>> no-output alerts \(BH-11585\)/{f=1;next} /^# <<< no-output alerts/{exit} f' "$PH" > "$T/phblock.sh"
H11=$(mkh h11); seed25 "$H11"
H="$H11" NOW="$NOW" bash -c '
  STAMP() { date -u "+%Y-%m-%d %H:%M:%SZ"; }
  DEDUP="$H/state/health-alerted.json"; DEDUP_LOCK="$DEDUP.lock"
  FIRED="$H/state/health-fired.test"; ALQ_MAX=20; ALQ_N=0; PROJECTS="p1"
  . "$1"; . "$2"; . "$3"' _ "$T/alertfns.sh" "$T/fakes.sh" "$T/phblock.sh" >/dev/null 2>&1
[ "$(nlines "$H11" 'p1 no-output: builds=25 prs_opened=0')" = 1 ] && ok || bad "11: the block runs noo_check over \$PROJECTS: $(cat "$H11/logs/ALERTS.log")"
SEED=$(ls "$DIR"/worker/jobs/schema.d/*-bh-11585-no-output-alert.sql 2>/dev/null | head -1)
for row in "'health.no_output.min_builds','20'" "'health.no_output.every_s','3600'" \
           "'health.cost_per_pr.max_usd','150'" "'health.cost_per_pr.min_builds','10'"; do
  grep -qF "$row" "${SEED:-/dev/null}" && ok || bad "11: the seed holds the settings row $row"
done

echo "no-output-alert.bh-11585: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
