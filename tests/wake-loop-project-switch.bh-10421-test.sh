#!/bin/bash
# tests/wake-loop-project-switch.bh-10421-test.sh — BH-10421: event starts can
# be turned off per project. bin/wake-loop.sh reads the knob WAKE_EVENT_STARTS
# through `lane_knob wake-loop WAKE_EVENT_STARTS <project>`, which reads the
# settings row lane.wake-loop.<project>.wake_event_starts first. Exactly `0`
# holds that project's wake rows: they are acked, and no lane starts from them.
# The timer path (cron, through lane_gate_or_exit) does not read the switch.
#
# Drives the REAL bin/wake-loop.sh, the REAL jobs client and the REAL
# bin/lib/lane-gate.sh on the tests/lib/wake-claim-stub.sh worker. This suite's
# own curl answers GET /api/settings from $T/settings.json ($T/settings.status
# 500 = the settings read fails).
#   P1  switch 0 for project-3: a push, an issue and a closed-PR row start no lane,
#       all three are acked, and the log has one `held 3 wake(s)` line
#   P2  the same drain: project-1's push row still starts deploy-train
#   P3  no row -> project-3's push starts deploy-train; a settings read that
#       fails -> it starts too (fail open); the value `off` is not 0 -> on
#   P4  the timer path: a cron lane for project-3, switch 0, still runs
# M1 is the D1 self-check on a mutated copy of the loop.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/wake-loop-project-switch.bh-10421-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$(dirname "$0")/lib/wake-claim-stub.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

[ -f "$DIR/catalog/lanes.d/wake-loop.knobs.d/WAKE_EVENT_STARTS.json" ] && ok \
  || bad "missing catalog/lanes.d/wake-loop.knobs.d/WAKE_EVENT_STARTS.json"

H="$T/h"
export HARNESS="$H" WAKE_LOOP_CYCLES=1 WAKE_LOOP_INTERVAL_S=0
unset WAKE_CLAIM_LIMIT HUB_BOX_NAME CLAIM_ALL COOL_MODE CLAIM_MODE CURSOR_PUT_MODE CURSOR_GET_MODE WAKE_EVENT_STARTS
LOOP_SRC="$DIR/bin/wake-loop.sh"
LANES="merge-conductor deploy-train postmerge-qa run-triage review-prs rebase-train reconcile-prs
  check-migration-prs alerts-groom alerts-resolve-closed-prs alerts-merge-resolve pipeline-health"
BOX=box-project-3-1

fresh() {
  scratch_rm "$H"; rm -f "$T/settings.json" "$T/settings.status"
  mkdir -p "$H/bin/lib/jobs" "$H/env" "$H/logs" "$H/locks" "$H/state/wcs" "$H/flags" "$H/calls"
  printf 'HARNESS_SECRET=s\nJOBS_URL=https://jobs.test\n' > "$H/env/global.env"
  scratch_install_closure bin/wake-loop.sh "$H" >/dev/null \
    || { echo "FAIL: scratch_install_closure bin/wake-loop.sh"; exit 1; }
  scratch_install_closure bin/jobs-client.sh "$H" >/dev/null \
    || { echo "FAIL: scratch_install_closure bin/jobs-client.sh"; exit 1; }
  cp "$LOOP_SRC" "$H/bin/wake-loop.sh"
  wcs_install "$H/bin"
  # This suite's curl: the wake routes, then GET /api/settings, then `{}`.
  cat > "$H/bin/curl" <<SH
#!/bin/bash
"\$(dirname "\$0")/wcs-routes" "\$@" && exit 0
for a in "\$@"; do case "\$a" in http*://*/api/settings)
  if [ -f "$T/settings.status" ]; then printf '{"error":"fixture"}\n%s' "\$(cat "$T/settings.status")"; exit 0; fi
  if [ -f "$T/settings.json" ]; then cat "$T/settings.json"; else printf '{"settings":[]}'; fi
  printf '\n200'; exit 0 ;; esac; done
printf '{}\n200'
SH
  chmod +x "$H/bin/curl"
  wcs_identity "$H/bin" || { echo "wcs_identity failed"; exit 1; }
  cat > "$H/bin/fleet-conf.sh" <<'SH'
#!/bin/bash
[ "$1" = "--projects" ] && { printf 'project-3\nproject-1\n'; exit 0; }
case "$1/$2" in
  project-3/repo)     echo example-org/project-3 ;;
  project-1/repo) echo example-org/project-1 ;;
  project-3/box)      echo box-project-3-1 ;;
  project-1/box)  echo box-project-3-1 ;;
  */board_prefix)   echo /api/board ;;
  *) exit 1 ;;
esac
SH
  for s in $LANES; do
    printf '#!/bin/bash\necho "$*" >> "$HARNESS/calls/%s"\n' "$s" > "$H/bin/$s.sh"
  done
  printf '#!/bin/bash\nexit 1\n' > "$H/bin/unblocked-children.sh"
  printf '#!/bin/bash\necho "[]"\n' > "$H/bin/gh"
  printf '#!/bin/bash\nexec "$@"\n' > "$H/bin/setsid"
  chmod +x "$H/bin/"*.sh "$H/bin/gh" "$H/bin/setsid"
  for c in push pr-ci deploy pr-closed; do touch "$H/flags/wake-lanes-$c"; done
  : > "$T/wakes.json"
}
export WCS_WAKES="$T/wakes.json"
export PATH="$H/bin:$PATH"

row_off() { # row_off <project> <value>
  printf '{"settings":[{"key":"lane.wake-loop.%s.wake_event_starts","value":"%s","actor":"op-fixture"}]}' "$1" "$2" > "$T/settings.json"
}
wakes() { printf '{"wakes":[%s]}' "$(printf '%s,' "$@" | sed 's/,$//')" > "$T/wakes.json"; }
W() { # W <id> <repo> <kind> <key> <event>
  printf '{"id":%s,"repo":"%s","kind":"%s","key":"%s","event":"%s","at":"2026-11-27T03:00:00Z"}' "$1" "$2" "$3" "$4" "$5"
}
settle() {
  local prev="" cur i
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
    sleep 0.25
    cur=$(cat "$H/calls/"* 2>/dev/null | wc -c | tr -d ' ')
    [ "$cur" = "$prev" ] && [ "$i" -ge 3 ] && return 0
    prev="$cur"
  done
}
run_as() { BOX_NAME="$1" "$H/bin/wake-loop.sh"; RC=$?; settle; return "$RC"; }
calls() { if [ -f "$H/calls/$1" ]; then wc -l < "$H/calls/$1" | tr -d " "; else echo 0; fi; }
callsx() { cat "$H/calls/$1" 2>/dev/null; }
LOG() { cat "$H/logs/wake-loop.log" 2>/dev/null; }
REQ() { wcs_log; }
acked() { local a; a=$(REQ | awk '$1=="POST" && $2=="/api/wakes/ack"'); jq -e --argjson i "$1" 'any(.ids[]?; . == $i)' <<<"${a#POST /api/wakes/ack }" >/dev/null 2>&1; }

SHA=$(printf 'e%.0s' $(seq 40))
project-3=example-org/project-3 MOM=example-org/project-1

case_P1() { # switch 0 holds project-3's rows
  fresh; row_off project-3 0
  wakes "$(W 1 $project-3 push "$SHA" push)" "$(W 2 $project-3 issue 12 issues.opened)" "$(W 3 $project-3 pr 13 pull_request.closed)"
  run_as $BOX
  for s in $LANES; do [ "$(calls "$s")" = 0 ] || { echo "P1 $s ran: $(callsx "$s") — $(LOG)"; return 1; }; done
  [ ! -e "$H/state/wake-project-3" ] || { echo "P1 the triage wake file was touched"; return 1; }
  acked 1 && acked 2 && acked 3 || { echo "P1 not acked: $(REQ | grep ack)"; return 1; }
  [ "$(LOG | grep -c 'held 3 wake(s): event starts off')" = 1 ] || { echo "P1 held line: $(LOG)"; return 1; }
  grep 'held 3 wake' <<<"$(LOG)" | grep -q 'project-3' || { echo "P1 held line names no project: $(LOG)"; return 1; }
}
case_P2() { # another project in the same drain is not held
  fresh; row_off project-3 0
  wakes "$(W 1 $project-3 push "$SHA" push)" "$(W 4 $MOM push "$SHA" push)"
  run_as $BOX
  [ "$(calls deploy-train)" = 1 ] && [ "$(callsx deploy-train)" = project-1 ] \
    || { echo "P2 deploy-train: $(callsx deploy-train) — $(LOG)"; return 1; }
  [ "$(LOG | grep -c 'held 1 wake(s)')" = 1 ] || { echo "P2 held line: $(LOG)"; return 1; }
}
case_P3() { # absent, unreadable, or not exactly 0 -> on
  local why
  for why in absent unreadable off one; do
    fresh
    case "$why" in
      unreadable) echo 500 > "$T/settings.status" ;;
      off) row_off project-3 off ;;
      one) row_off project-3 1 ;;
    esac
    wakes "$(W 1 $project-3 push "$SHA" push)"
    run_as $BOX
    [ "$(callsx deploy-train)" = project-3 ] || { echo "P3 ($why) deploy-train: $(callsx deploy-train) — $(LOG)"; return 1; }
    ! grep -q 'held ' <<<"$(LOG)" || { echo "P3 ($why) a held line: $(LOG)"; return 1; }
  done
}
case_P4() { # the timer path runs with the switch at 0
  local out
  fresh; row_off project-3 0
  cat > "$H/bin/fake-cron-lane.sh" <<'SH'
#!/bin/bash
set -uo pipefail
. "$HARNESS/bin/lib/lane-gate.sh"
lane_gate_or_exit deploy-train project-3
echo WORKED
SH
  chmod +x "$H/bin/fake-cron-lane.sh"
  out=$(env -u LANE_GATE_RUN -u WAKE_LAUNCH LANE_SINGLE_RUN=1 "$H/bin/fake-cron-lane.sh" 2>/dev/null)
  [ "$out" = WORKED ] || { echo "P4 the cron lane did not run: '$out'"; return 1; }
}

check() { local out; if out=$("$1" 2>&1); then ok; else bad "$1 — $out"; fi; }
for c in P1 P2 P3 P4; do check "case_$c"; done

# M1 — D1: a loop whose es_on always answers on must turn P1 red.
if grep -q '^es_on()' "$DIR/bin/wake-loop.sh"; then
  sed -e 's/^es_on() {/es_on() { return 0;/' "$DIR/bin/wake-loop.sh" > "$T/mut-es.sh"
  LOOP_SRC="$T/mut-es.sh"
  if case_P1 >/dev/null 2>&1; then bad "M1: P1 stayed GREEN with the switch read removed"; else ok; fi
  LOOP_SRC="$DIR/bin/wake-loop.sh"
else
  bad "M1: no es_on() in bin/wake-loop.sh"
fi

echo "wake-loop-project-switch (BH-10421): $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
