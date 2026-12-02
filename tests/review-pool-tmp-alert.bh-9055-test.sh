#!/bin/bash
# tests/review-pool-tmp-alert.bh-9055-test.sh — BH-9055: when review-prs
# refuses to start review workers because free /tmp is under REVIEW_TMP_MIN_MB,
# it writes ONE project alert (alert-line.sh --project <project> --id
# review-pool-tmp-low-review-prs-<project>-<box>) that names the lane, the
# project, the box and the PRs that wait. Later ticks of the same episode do
# not write it again, and the same id is resolved (--severity resolved) when
# free /tmp is back at or over the floor. lead-review sets no project: it
# keeps its old id, and gains only the resolve.
#
# The real bin/lib/review-pool.sh is installed with its closure into a scratch
# harness and sourced in a fresh bash per call. A fake df answers $T/free MB
# for the tmp path ($T/dfnone = unreadable); bin/alert-line.sh is a stub that
# records each call's argv as one line, fields split by " | ". Cases:
#   A1  low, project project-3, 4 waiting: one alert, --project, the id, text with
#       the lane, `project-3 on box-project-3-2` and `4 PRs wait`; rc 1;
#   A2  a second low call in a new shell: still 1 alert;
#   A3  no project (lead-review): id review-pool-tmp-low-lead-review, no --project;
#   A4  space back: one resolve with the same id, marker gone; a further ok
#       call sends nothing;
#   A5  rpool_init resolves an open episode when space is back, and sends
#       nothing and keeps the marker while space is still low;
#   A6  exactly 2 `_rpool_knob TMP_MIN_MB 1536` lines (BH-5289 S5);
#   A7  a whole review-prs tick with 3 PRs and low /tmp: one alert,
#       --project, `3 PRs wait`;
#   A8  an old per-lane marker + project + space back: one resolve of
#       review-pool-tmp-low-review-prs;
#   A9  free unreadable: rc 0, no alert, marker kept;
#   E1  free == floor is ok and resolves an open marker.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/review-pool-tmp-alert.bh-9055-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/model-route-stub.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
unset REVIEW_TMP_MIN_MB LEAD_REVIEW_TMP_MIN_MB REVIEW_BOX_MAX REVIEW_POOL_HOST RPOOL_PROJECT RPOOL_WAITING 2>/dev/null || true

BOX=box-project-3-2
P=project-3
ID="review-pool-tmp-low-review-prs-$P-$BOX"
UH="$T/u"
FT="$T/faketmp"
mkdir -p "$T/fakebin" "$FT"
# df: nothing while $T/dfnone exists; else $T/free MB.
cat > "$T/fakebin/df" <<EOF
#!/bin/bash
[ -e "$T/dfnone" ] && exit 1
mb=\$(cat "$T/free" 2>/dev/null || echo 102400)
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\nfake 999999999 1 %s 1%% /tmp\n' "\$((mb * 1024))"
EOF
chmod +x "$T/fakebin/df"
stub_alert() { # stub_alert <harness>
  cat > "$1/bin/alert-line.sh" <<EOF
#!/bin/bash
(IFS='|'; printf '%s\n' "\$*" | sed 's/|/ | /g') >> "$T/alerts"
exit 0
EOF
  chmod +x "$1/bin/alert-line.sh"
}
scratch_install_closure bin/lib/review-pool.sh "$UH" >/dev/null || { echo "FAIL: cannot install review-pool.sh's closure"; exit 1; }
mkdir -p "$UH/state" "$UH/logs"; stub_alert "$UH"

# rp <lane> <prefix> <project> <waiting> <script> — a fresh bash with the lib
# sourced; RC is the script's rc.
rp() {
  timeout 60 env PATH="$T/fakebin:$PATH" HARNESS="$UH" REVIEW_POOL_TMP_PATH="$FT" REVIEW_POOL_TMP_SWEEP= \
    REVIEW_POOL_HOST="$BOX" LANE="$1" PFX="$2" PJ="$3" WT="$4" TT="$T" bash -c '
    . "$HARNESS/bin/lib/review-pool.sh" || exit 9
    lg() { printf "%s\n" "$*" >> "$TT/log"; }
    RPOOL_LANE="$LANE"; RPOOL_PFX="$PFX"; RPOOL_PROJECT="$PJ"; RPOOL_WAITING="$WT"; RPOOL_LOGFN=lg
    '"$5" > "$T/out" 2>&1
  RC=$?
}
acount() { [ -f "$T/alerts" ] && grep -c . "$T/alerts" || echo 0; }
alerts() { cat "$T/alerts" 2>/dev/null; }
reset_u() { rm -f "$T/alerts" "$T/log" "$T/dfnone" "$UH"/state/review-pool-tmp-low.*; }
MK="$UH/state/review-pool-tmp-low.review-prs.$P"

# ══ A1 one project alert ════════════════════════════════════════════════════
reset_u; echo 39 > "$T/free"
rp review-prs REVIEW "$P" 4 'rpool_tmp_ok'
[ "$RC" = 1 ] && ok || bad "A1 rc=$RC (want 1): $(cat "$T/out")"
[ "$(acount)" = 1 ] && ok || bad "A1 alerts=$(acount) (want 1): $(alerts)"
a=$(alerts)
[[ $a == *"--project | $P"* ]] && ok || bad "A1 --project $P ($a)"
[[ $a == *"--id | $ID |"* ]] && ok || bad "A1 --id $ID ($a)"
[[ $a == *"[review-prs] $P on $BOX: "* ]] && ok || bad "A1 text names lane, project and box ($a)"
[[ $a == *"39MB free, below REVIEW_TMP_MIN_MB=1536MB"* ]] && ok || bad "A1 text has free and floor ($a)"
[[ $a == *"4 PRs wait"* ]] && ok || bad "A1 text has 4 PRs wait ($a)"
[ -e "$MK" ] && ok || bad "A1 the episode marker $MK exists"
grep -q 'no new worker: .* has 39MB free, below REVIEW_TMP_MIN_MB=1536' "$T/log" && ok || bad "A1 the refusal log line ($(cat "$T/log" 2>/dev/null))"

# ══ A2 a second low tick does not duplicate ═════════════════════════════════
rp review-prs REVIEW "$P" 3 'rpool_tmp_ok'
[ "$RC" = 1 ] && ok || bad "A2 rc=$RC (want 1)"
[ "$(acount)" = 1 ] && ok || bad "A2 alerts=$(acount) after a second low tick (want 1): $(alerts)"

# ══ A4 space back resolves the same id ══════════════════════════════════════
open_id=$(alerts | grep -oE -- '--id \| [^ ]+' | head -1)
echo 4000 > "$T/free"
rp review-prs REVIEW "$P" 4 'rpool_tmp_ok'
[ "$RC" = 0 ] && ok || bad "A4 rc=$RC (want 0)"
[ "$(acount)" = 2 ] && ok || bad "A4 alerts=$(acount) (want 2: open + resolve): $(alerts)"
r=$(alerts | sed -n 2p)
[[ $r == *"--severity | resolved"* ]] && ok || bad "A4 the resolve has --severity resolved ($r)"
res_id=$(grep -oE -- '--id \| [^ ]+' <<<"$r")
[ -n "$open_id" ] && [ "$open_id" = "$res_id" ] && ok || bad "A4 open id '$open_id' == resolve id '$res_id'"
[[ $r == *"--project | $P"* ]] && ok || bad "A4 the resolve carries --project ($r)"
[ ! -e "$MK" ] && ok || bad "A4 the marker is gone"
rp review-prs REVIEW "$P" 4 'rpool_tmp_ok'
[ "$(acount)" = 2 ] && ok || bad "A4 a further ok call sends nothing: alerts=$(acount)"

# ══ E1 free == floor is ok ══════════════════════════════════════════════════
reset_u; : > "$MK"; echo 1536 > "$T/free"
rp review-prs REVIEW "$P" 4 'rpool_tmp_ok'
[ "$RC" = 0 ] && ok || bad "E1 free == floor rc=$RC (want 0)"
[[ $(alerts) == *"--severity | resolved | --id | $ID |"* ]] && ok || bad "E1 free == floor resolves ($(alerts))"
reset_u; echo 1535 > "$T/free"
rp review-prs REVIEW "$P" 4 'rpool_tmp_ok'
[ "$RC" = 1 ] && ok || bad "E1 free == floor - 1 rc=$RC (want 1)"

# ══ A3 no project: the lead-review shape ════════════════════════════════════
reset_u; echo 39 > "$T/free"
rp lead-review LEAD_REVIEW "" "" 'rpool_tmp_ok'
a=$(alerts)
[ "$RC" = 1 ] && [ "$(acount)" = 1 ] && ok || bad "A3 rc=$RC alerts=$(acount): $a"
[[ $a == *"--id | review-pool-tmp-low-lead-review |"* ]] && ok || bad "A3 the old lead-review id ($a)"
[[ $a != *"--project"* ]] && ok || bad "A3 no --project ($a)"
[[ $a == *"[lead-review] on $BOX: "* ]] && ok || bad "A3 the text names the box ($a)"
[[ $a != *"PRs wait"* ]] && ok || bad "A3 no PR count with RPOOL_WAITING empty ($a)"
[ -e "$UH/state/review-pool-tmp-low.lead-review" ] && ok || bad "A3 the old lead-review marker"
echo 4000 > "$T/free"
rp lead-review LEAD_REVIEW "" "" 'rpool_tmp_ok'
[[ $(alerts | sed -n 2p) == *"--severity | resolved | --id | review-pool-tmp-low-lead-review |"* ]] && ok \
  || bad "A3 lead-review resolves its id on recovery ($(alerts))"

# ══ A5 rpool_init resolves; never alerts ════════════════════════════════════
reset_u; echo 39 > "$T/free"; : > "$MK"
rp review-prs REVIEW "$P" 4 'rpool_init review-prs REVIEW 3 "$TT/pool" lg'
[ "$(acount)" = 0 ] && ok || bad "A5 rpool_init with /tmp low sends nothing ($(alerts))"
[ -e "$MK" ] && ok || bad "A5 rpool_init with /tmp low keeps the marker"
echo 4000 > "$T/free"
rp review-prs REVIEW "$P" 4 'rpool_init review-prs REVIEW 3 "$TT/pool" lg'
[ "$(acount)" = 1 ] && [[ $(alerts) == *"--severity | resolved | --id | $ID |"* ]] && ok \
  || bad "A5 rpool_init with space back resolves the episode ($(alerts))"
[ ! -e "$MK" ] && ok || bad "A5 rpool_init removed the marker"

# ══ A6 the knob fallback sites ══════════════════════════════════════════════
[ "$(grep -cF '_rpool_knob TMP_MIN_MB 1536' "$SRC/bin/lib/review-pool.sh")" = 2 ] && ok \
  || bad "A6 _rpool_knob TMP_MIN_MB 1536 sites: $(grep -cF '_rpool_knob TMP_MIN_MB 1536' "$SRC/bin/lib/review-pool.sh") (want 2)"

# ══ A8 an old per-lane marker ═══════════════════════════════════════════════
reset_u; echo 4000 > "$T/free"; : > "$UH/state/review-pool-tmp-low.review-prs"
rp review-prs REVIEW "$P" 4 'rpool_tmp_ok'
[ "$(acount)" = 1 ] && ok || bad "A8 one resolve for the old marker: $(alerts)"
[[ $(alerts) == *"--severity | resolved | --id | review-pool-tmp-low-review-prs |"* ]] && ok || bad "A8 the old id is resolved ($(alerts))"
[ ! -e "$UH/state/review-pool-tmp-low.review-prs" ] && ok || bad "A8 the old marker is gone"

# ══ A9 free unreadable ══════════════════════════════════════════════════════
reset_u; : > "$T/dfnone"; : > "$MK"
rp review-prs REVIEW "$P" 4 'rpool_tmp_ok'
[ "$RC" = 0 ] && ok || bad "A9 unreadable free rc=$RC (want 0, fail open)"
[ "$(acount)" = 0 ] && ok || bad "A9 no alert call ($(alerts))"
[ -e "$MK" ] && ok || bad "A9 the marker is kept"

# ══ A7 a whole review-prs tick ══════════════════════════════════════════════
PROJECT=project-1
HEAD=ab12cd34ef56ab12cd34ef56ab12cd34ef56ab12
H="$T/h"
cp "$SRC/tests/lib/rest-emit.sh" "$T/fakebin/restpr"; chmod +x "$T/fakebin/restpr"
cat > "$T/fakebin/gh" <<'STUB'
#!/bin/bash
case "$*" in
  *"/pulls -f state=open"*) case "$*" in *"page=1"|*"page=1 "*) restpr --raw 200 "$(cat "$TEST_ROOT/prs.json")" ;;
      *) restpr --raw 200 '[]' ;; esac ;;
  *"pr diff"*"name-only"*) printf 'f.txt\n' ;;
  *"pr diff"*) printf 'diff --git a/f.txt b/f.txt\n+line 10 CHANGED BY PR\n' ;;
  *"pr view"*"state,mergeStateStatus"*) printf '{"state":"OPEN","mergeStateStatus":"BLOCKED"}\n' ;;
  *"pr view"*) printf '{"body":"test body","comments":[],"reviews":[]}\n' ;;
  *) : ;;
esac
exit 0
STUB
cat > "$T/fakebin/curl" <<'EOF'
#!/bin/bash
cat > /dev/null
out=""
while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift ;; esac; shift; done
[ -n "$out" ] && : > "$out"
printf 200
EOF
chmod +x "$T/fakebin/gh" "$T/fakebin/curl"
printf 'MemTotal: 67108864 kB\nMemAvailable: 67108864 kB\n' > "$T/meminfo"
cat > "$T/stub.sh" <<'EOF'
job_lane_open() { JOB_ID="job-$2"; export JOB_ID; return 0; }
job_lane_close() { JOB_ID=""; export JOB_ID; return 0; }
job_artifact_put() { return 0; }
job_event() { return 0; }
job_heartbeat() { return 0; }
job_update() { return 0; }
job_phase_open() { return 0; }
job_verdict_rebind() { return 0; }
EOF
mkdir -p "$H/bin" "$H/state" "$H/logs" "$H/locks" "$H/env" "$H/builds" "$H/tmp"
mkdir -p "$H/catalog/lanes.d"; cp "$SRC/catalog/lanes.d/_lib.json" "$H/catalog/lanes.d/"
cp "$SRC/bin/review-prs.sh" "$SRC/bin/fleet-conf.sh" "$H/bin/"
scratch_install_closure bin/review-prs.sh "$H" >/dev/null || { echo "FAIL: closure install for review-prs failed"; exit 1; }
mrs_fixture "$H" "$PROJECT" project-2
cp "$T/stub.sh" "$H/bin/stub.sh"
for b in beat.sh deploy-request.sh merge-queue.sh agent-call.sh; do printf '#!/bin/bash\nexit 0\n' > "$H/bin/$b"; chmod +x "$H/bin/$b"; done
stub_alert "$H"
jq -nc --arg h "$HEAD" '[7,8,9] | map({number:., head:{sha:$h,ref:"feature-\(.)"}, base:{ref:"main"},
     user:{login:"externaldev",type:"User"}, title:"Test PR \(.)", draft:false, state:"open", labels:[]})' > "$T/prs.json"
rm -f "$T/alerts" "$T/dfnone"; echo 39 > "$T/free"
( export PATH="$T/fakebin:$PATH" HARNESS="$H" FLEET_CONF="$SRC/fleet.conf" TEST_ROOT="$T" \
    REPOS_ROOT="$T/no-repos" BASH_ENV="$H/bin/stub.sh" REVIEW_LIVE_CI=0 REVIEW_DEDUPE=0 \
    REVIEW_POOL_MEMINFO="$T/meminfo" REVIEW_POOL_POLL_S=0.05 TMPDIR="$T/tmp-a7" \
    REVIEW_POOL_TMP_PATH="$FT" REVIEW_POOL_TMP_SWEEP= REVIEW_POOL_HOST="$BOX" \
    HARNESS_SENTRY_DSN=https://k-fixture@sentry.invalid/1 HARNESS_SENTRY_CURL="$T/fakebin/curl" \
    LANE_GATE_CACHE_S=0 REVIEW_CONCURRENCY=3
  mkdir -p "$TMPDIR"
  unset JOB_ID JOB_BEAT JOB_INFLIGHT JOB_REFUSED
  timeout 120 bash "$H/bin/review-prs.sh" "$PROJECT" > "$T/out.a7" 2>&1 )
a=$(grep -- "review-pool-tmp-low" "$T/alerts" 2>/dev/null)
[ "$(grep -c . <<<"$a")" = 1 ] && [ -n "$a" ] && ok || bad "A7 one tmp-low alert from a whole tick: '$(cat "$T/alerts" 2>/dev/null)' $(tail -5 "$H/logs/pr-reviews.log" 2>/dev/null)"
[[ $a == *"--project | $PROJECT | --id | review-pool-tmp-low-review-prs-$PROJECT-$BOX |"* ]] && ok || bad "A7 --project and the id ($a)"
[[ $a == *"3 PRs wait"* ]] && ok || bad "A7 3 PRs wait ($a)"

echo "review-pool-tmp-alert.bh-9055: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
