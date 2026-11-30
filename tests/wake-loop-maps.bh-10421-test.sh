#!/bin/bash
# tests/wake-loop-maps.bh-10421-test.sh — BH-10421: the two event-start maps of
# the wake class `event-starts` (bin/lib/wake-class-event-starts.sh).
#   a closed PR (pr row, pull_request.closed)            -> bin/fly-pool-tick.sh,
#                                                           once per drain
#   a submitted review (pr row, pull_request_review.submitted)
#                                                         -> BR_ONLY_PR=<repo>#<n>
#                                                            bin/blocked-resolver.sh <project>
#
# Drives the REAL bin/wake-loop.sh and the REAL jobs client on the
# tests/lib/wake-claim-stub.sh worker (the wake-loop-lead-chain.bh-4057 shape).
# Every lane is a recorder; blocked-resolver also records its BR_ONLY_PR.
#   S1  3 closed-PR rows of one project in one drain -> fly-pool-tick once
#   S2  a submitted review on example-org/project-3#77 -> blocked-resolver project-3
#       with BR_ONLY_PR=example-org/project-3#77
#   S3  dismissed, edited, opened, a closed checks row, key '-', key 12a, an
#       issue row and an unknown event -> neither lane
#   S4  the class flag off -> nothing starts (today's behaviour)
#   S5  5 review rows with WAKE_REVIEW_RESOLVER_MAX=3 -> 3 resolvers, one held line
#   S6  a non-hub box -> nothing starts
#   S7  the same review twice in one drain -> one resolver (deduped)
# M1-M2 are the D1 self-check on mutated copies of the class file.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/wake-loop-maps.bh-10421-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$(dirname "$0")/lib/wake-claim-stub.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

CLASS="$DIR/bin/lib/wake-class-event-starts.sh"
[ -f "$CLASS" ] && ok || bad "missing $CLASS"
[ -f "$DIR/catalog/lanes.d/wake-loop.knobs.d/WAKE_REVIEW_RESOLVER_MAX.json" ] && ok \
  || bad "missing the WAKE_REVIEW_RESOLVER_MAX knob file"

H="$T/h"
export HARNESS="$H" WAKE_LOOP_CYCLES=1 WAKE_LOOP_INTERVAL_S=0
unset WAKE_CLAIM_LIMIT HUB_BOX_NAME CLAIM_ALL COOL_MODE CLAIM_MODE CURSOR_PUT_MODE CURSOR_GET_MODE WAKE_REVIEW_RESOLVER_MAX
LOOP_SRC="$DIR/bin/wake-loop.sh"
CLASS_SRC="$CLASS"
LANES="merge-conductor deploy-train postmerge-qa run-triage review-prs rebase-train reconcile-prs
  check-migration-prs alerts-groom alerts-resolve-closed-prs alerts-merge-resolve pipeline-health fly-pool-tick fly-dispatch"

fresh() {
  scratch_rm "$H"
  mkdir -p "$H/bin/lib/jobs" "$H/env" "$H/logs" "$H/locks" "$H/state/wcs" "$H/flags" "$H/calls"
  printf 'HARNESS_SECRET=s\nJOBS_URL=https://jobs.test\n' > "$H/env/global.env"
  scratch_install_closure bin/wake-loop.sh "$H" >/dev/null \
    || { echo "FAIL: scratch_install_closure bin/wake-loop.sh"; exit 1; }
  scratch_install_closure bin/jobs-client.sh "$H" >/dev/null \
    || { echo "FAIL: scratch_install_closure bin/jobs-client.sh"; exit 1; }
  [ -f "$DIR/bin/lib/wake-class-event-starts.sh" ] \
    && { scratch_install_closure bin/lib/wake-class-event-starts.sh "$H" >/dev/null \
         || { echo "FAIL: scratch_install_closure the class"; exit 1; }; }
  cp "$LOOP_SRC" "$H/bin/wake-loop.sh"
  [ -f "$CLASS_SRC" ] && cp "$CLASS_SRC" "$H/bin/lib/wake-class-event-starts.sh"  # scratch-closure-allow: lays the M* mutant of the class over the copy scratch_install_closure made
  wcs_install "$H/bin"
  wcs_identity "$H/bin" || { echo "wcs_identity failed"; exit 1; }
  cat > "$H/bin/fleet-conf.sh" <<'SH'
#!/bin/bash
[ "$1" = "--projects" ] && { printf 'project-3\ncromford\n'; exit 0; }
case "$1/$2" in
  project-3/repo)       echo example-org/project-3 ;;
  cromford/repo) echo example-org/cromford ;;
  project-3/box)        echo box-project-3-1 ;;
  cromford/box)  echo box-small ;;
  */board_prefix)     echo /api/board ;;
  *) exit 1 ;;
esac
SH
  for s in $LANES; do
    printf '#!/bin/bash\necho "$*" >> "$HARNESS/calls/%s"\n' "$s" > "$H/bin/$s.sh"
  done
  printf '#!/bin/bash\necho "$* BR_ONLY_PR=${BR_ONLY_PR:-} WAKE_LAUNCH=${WAKE_LAUNCH:-}" >> "$HARNESS/calls/blocked-resolver"\n' \
    > "$H/bin/blocked-resolver.sh"
  printf '#!/bin/bash\nexit 1\n' > "$H/bin/unblocked-children.sh"
  printf '#!/bin/bash\necho "[]"\n' > "$H/bin/gh"
  printf '#!/bin/bash\nexec "$@"\n' > "$H/bin/setsid"
  chmod +x "$H/bin/"*.sh "$H/bin/gh" "$H/bin/setsid"
  touch "$H/flags/wake-lanes-event-starts"
  : > "$T/wakes.json"
}
export WCS_WAKES="$T/wakes.json"
export PATH="$H/bin:$PATH"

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
HUB=box-hub
run_as() { BOX_NAME="$1" "$H/bin/wake-loop.sh"; RC=$?; settle; return "$RC"; }
calls() { if [ -f "$H/calls/$1" ]; then wc -l < "$H/calls/$1" | tr -d " "; else echo 0; fi; }
LOG() { cat "$H/logs/wake-loop.log" 2>/dev/null; }
REQ() { wcs_log; }
acked() { local a; a=$(REQ | awk '$1=="POST" && $2=="/api/wakes/ack"'); jq -e --argjson i "$1" 'any(.ids[]?; . == $i)' <<<"${a#POST /api/wakes/ack }" >/dev/null 2>&1; }

project-3=example-org/project-3 BH=example-org/cromford

case_S1() { # three closures, one drain -> one pool tick
  fresh; wakes "$(W 1 $project-3 pr 11 pull_request.closed)" "$(W 2 $project-3 pr 12 pull_request.closed)" \
               "$(W 3 $project-3 pr 13 pull_request.closed)"
  run_as $HUB
  [ "$(calls fly-pool-tick)" = 1 ] || { echo "S1 fly-pool-tick=$(calls fly-pool-tick): $(LOG)"; return 1; }
  [ "$(calls blocked-resolver)" = 0 ] || { echo "S1 a closure started the resolver"; return 1; }
  grep -q 'event-starts: fly-pool-tick for 3 closed PR(s)' <<<"$(LOG)" || { echo "S1 no launch line: $(LOG)"; return 1; }
  acked 1 && acked 2 && acked 3 || { echo "S1 not acked"; return 1; }
}
case_S2() { # a submitted review -> the one-PR resolver for that PR
  fresh; wakes "$(W 5 $project-3 pr 77 pull_request_review.submitted)"
  run_as $HUB
  [ "$(calls blocked-resolver)" = 1 ] || { echo "S2 blocked-resolver=$(calls blocked-resolver): $(LOG)"; return 1; }
  grep -qx 'project-3 BR_ONLY_PR=example-org/project-3#77 WAKE_LAUNCH=1' "$H/calls/blocked-resolver" \
    || { echo "S2 argv/env: $(cat "$H/calls/blocked-resolver")"; return 1; }
  [ "$(calls fly-pool-tick)" = 0 ] || { echo "S2 a review started the pool tick"; return 1; }
}
case_S3() { # near misses start nothing
  fresh; wakes "$(W 21 $project-3 pr 77 pull_request_review.dismissed)" "$(W 22 $project-3 pr 78 pull_request_review.edited)" \
               "$(W 23 $project-3 pr 79 pull_request.opened)" "$(W 24 $project-3 checks 80 pull_request.closed)" \
               "$(W 25 $project-3 pr - pull_request_review.submitted)" "$(W 26 $project-3 pr 12a pull_request_review.submitted)" \
               "$(W 27 $project-3 issue 81 issues.closed)" "$(W 28 $project-3 pr 82 pull_request.labeled)" \
               "$(W 29 $project-3 pr 83 pull_request)"
  run_as $HUB
  [ "$(calls fly-pool-tick)" = 0 ] && [ "$(calls blocked-resolver)" = 0 ] \
    || { echo "S3 pool=$(calls fly-pool-tick) br=$(calls blocked-resolver): $(cat "$H/calls/blocked-resolver" 2>/dev/null) $(LOG)"; return 1; }
}
case_S4() { # unarmed -> nothing
  fresh; rm -f "$H/flags/wake-lanes-event-starts"
  wakes "$(W 1 $project-3 pr 11 pull_request.closed)" "$(W 5 $project-3 pr 77 pull_request_review.submitted)"
  run_as $HUB
  [ "$(calls fly-pool-tick)" = 0 ] && [ "$(calls blocked-resolver)" = 0 ] || { echo "S4 an unarmed class launched: $(LOG)"; return 1; }
  acked 1 && acked 5 || { echo "S4 not acked"; return 1; }
}
case_S5() { # per-drain cap
  fresh; wakes "$(W 31 $project-3 pr 71 pull_request_review.submitted)" "$(W 32 $project-3 pr 72 pull_request_review.submitted)" \
               "$(W 33 $project-3 pr 73 pull_request_review.submitted)" "$(W 34 $project-3 pr 74 pull_request_review.submitted)" \
               "$(W 35 $BH pr 75 pull_request_review.submitted)"
  WAKE_REVIEW_RESOLVER_MAX=3 run_as $HUB
  [ "$(calls blocked-resolver)" = 3 ] || { echo "S5 resolvers=$(calls blocked-resolver): $(LOG)"; return 1; }
  [ "$(LOG | grep -c 'held, per-drain cap')" = 1 ] || { echo "S5 held lines: $(LOG)"; return 1; }
  grep -q 'cromford BR_ONLY_PR=example-org/cromford#75' "$H/calls/blocked-resolver" \
    && { echo "S5 the 5th review ran past the cap"; return 1; }
  return 0
}
case_S6() { # off the hub -> nothing
  fresh; wakes "$(W 1 $project-3 pr 11 pull_request.closed)" "$(W 5 $project-3 pr 77 pull_request_review.submitted)"
  run_as box-project-3-1
  [ "$(calls fly-pool-tick)" = 0 ] && [ "$(calls blocked-resolver)" = 0 ] || { echo "S6 a box launched: $(LOG)"; return 1; }
  acked 1 && acked 5 || { echo "S6 not acked"; return 1; }
}
case_S7() { # the same PR reviewed twice -> one resolver
  fresh; wakes "$(W 41 $project-3 pr 77 pull_request_review.submitted)" "$(W 42 $project-3 pr 77 pull_request_review.submitted)"
  run_as $HUB
  [ "$(calls blocked-resolver)" = 1 ] || { echo "S7 resolvers=$(calls blocked-resolver)"; return 1; }
}

check() { local out; if out=$("$1" 2>&1); then ok; else bad "$1 — $out"; fi; }
for c in S1 S2 S3 S4 S5 S6 S7; do check "case_$c"; done

# M — D1: each mutant must turn its case red.
mutant() { # mutant <name> <sed> <case>
  local m="$T/mut-$1.sh"
  sed -e "$2" "$CLASS" > "$m"
  if cmp -s "$m" "$CLASS"; then bad "$1: the sed changed nothing"; return; fi
  CLASS_SRC="$m"
  if "$3" >/dev/null 2>&1; then bad "$1: $3 stayed GREEN on the mutant"; else ok; fi
  CLASS_SRC="$CLASS"
}
if [ -f "$CLASS" ]; then
  mutant M1-closed-map-broken 's/pull_request\.closed)/pull_request.closedX)/' case_S1
  mutant M2-any-review 's/pull_request_review\.submitted)/pull_request_review.*)/' case_S3
fi

echo "wake-loop-maps (BH-10421): $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
