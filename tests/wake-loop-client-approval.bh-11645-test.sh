#!/bin/bash
# tests/wake-loop-client-approval.bh-11645-test.sh — BH-11645: the wake class
# `client-approval` (bin/lib/wake-class-client-approval.sh). The board's notify
# (POST /webhooks/board, change approval.decided) writes a wake row of kind
# `client-approval`, key = the board ticket key, event board.approval.decided.
# The hub claims that kind for every repo and launches
# bin/client-approval-notify.sh <project> <ticket_key>. Every box acks the row
# and starts no triage from it.
#
# Drives the REAL bin/wake-loop.sh and the REAL jobs client on the
# tests/lib/wake-claim-stub.sh worker (the wake-loop-maps.bh-10421 shape).
# Every lane is a recorder.
#   S1  hub, one client-approval row (project-3, TK-77) -> one notify launch
#       `project-3 TK-77`; no triage launch
#   S2  an issue row with event board.approval.decided, a client-approval row
#       with event board.comment -> no notify launch
#   S3  keys `FR 77`, `#77`, 49 chars, empty -> no launch
#   S4  a non-hub box gets the row -> acked, no launch, no `unknown kind` line,
#       no triage launch
#   S5  7 tickets with WAKE_CLIENT_APPROVAL_MAX=5 -> 5 launches, one `held 2`
#       line; =0 -> none
#   S6  flags/wake-lanes-off -> no launch and no client-approval kind in the
#       claim; lane.wake-loop.project-3.wake_event_starts=0 -> no launch
#   S7  the same ticket twice in one drain -> one launch
#   S8  the armed hub's claim body has client-approval in kinds_all_repos
# M1-M3 are the D1 self-check on mutated copies of the class and the loop.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/wake-loop-client-approval.bh-11645-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$(dirname "$0")/lib/wake-claim-stub.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

CLASS="$DIR/bin/lib/wake-class-client-approval.sh"
[ -f "$CLASS" ] && ok || bad "missing $CLASS"
[ -f "$DIR/catalog/lanes.d/wake-loop.knobs.d/WAKE_CLIENT_APPROVAL_MAX.json" ] && ok \
  || bad "missing the WAKE_CLIENT_APPROVAL_MAX knob file"

H="$T/h"
export HARNESS="$H" WAKE_LOOP_CYCLES=1 WAKE_LOOP_INTERVAL_S=0
unset WAKE_CLAIM_LIMIT HUB_BOX_NAME CLAIM_ALL COOL_MODE CLAIM_MODE CURSOR_PUT_MODE CURSOR_GET_MODE \
  WAKE_CLIENT_APPROVAL_MAX WAKE_EVENT_STARTS
LOOP="$DIR/bin/wake-loop.sh"
LOOP_SRC="$LOOP"
CLASS_SRC="$CLASS"
LANES="merge-conductor deploy-train postmerge-qa run-triage review-prs rebase-train reconcile-prs
  check-migration-prs alerts-groom alerts-resolve-closed-prs alerts-merge-resolve pipeline-health
  fly-pool-tick fly-dispatch blocked-resolver launch-fastpath client-approval-notify"

fresh() {
  scratch_rm "$H"; rm -f "$T/settings.json"
  mkdir -p "$H/bin/lib/jobs" "$H/env" "$H/logs" "$H/locks" "$H/state/wcs" "$H/flags" "$H/calls"
  printf 'HARNESS_SECRET=s\nJOBS_URL=https://jobs.test\n' > "$H/env/global.env"
  scratch_install_closure bin/wake-loop.sh "$H" >/dev/null \
    || { echo "FAIL: scratch_install_closure bin/wake-loop.sh"; exit 1; }
  scratch_install_closure bin/jobs-client.sh "$H" >/dev/null \
    || { echo "FAIL: scratch_install_closure bin/jobs-client.sh"; exit 1; }
  [ -f "$CLASS" ] && { scratch_install_closure bin/lib/wake-class-client-approval.sh "$H" >/dev/null \
    || { echo "FAIL: scratch_install_closure the class"; exit 1; }; }
  cp "$LOOP_SRC" "$H/bin/wake-loop.sh"
  [ -f "$CLASS_SRC" ] && cp "$CLASS_SRC" "$H/bin/lib/wake-class-client-approval.sh"  # scratch-closure-allow: lays the M* mutant of the class over the copy scratch_install_closure made
  wcs_install "$H/bin"
  # This suite's curl: the wake routes, then GET /api/settings, then `{}`.
  cat > "$H/bin/curl" <<SH
#!/bin/bash
"\$(dirname "\$0")/wcs-routes" "\$@" && exit 0
for a in "\$@"; do case "\$a" in http*://*/api/settings)
  if [ -f "$T/settings.json" ]; then cat "$T/settings.json"; else printf '{"settings":[]}'; fi
  printf '\n200'; exit 0 ;; esac; done
printf '{}\n200'
SH
  chmod +x "$H/bin/curl"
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
  printf '#!/bin/bash\nexit 1\n' > "$H/bin/unblocked-children.sh"
  printf '#!/bin/bash\necho "[]"\n' > "$H/bin/gh"
  printf '#!/bin/bash\nexec "$@"\n' > "$H/bin/setsid"
  chmod +x "$H/bin/"*.sh "$H/bin/gh" "$H/bin/setsid"
  : > "$T/wakes.json"
}
export WCS_WAKES="$T/wakes.json"
export PATH="$H/bin:$PATH"

wakes() { printf '{"wakes":[%s]}' "$(printf '%s,' "$@" | sed 's/,$//')" > "$T/wakes.json"; }
W() { # W <id> <repo> <kind> <key> <event>
  jq -nc --argjson i "$1" --arg r "$2" --arg k "$3" --arg key "$4" --arg e "$5" \
    '{id:$i,repo:$r,kind:$k,key:$key,event:$e,at:"2026-12-10T12:00:00Z"}'
}
CA() { W "$1" "${3:-$project-3}" client-approval "$2" board.approval.decided; } # CA <id> <key> [repo]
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
claim_kinds() { REQ | awk '$1=="POST" && $2=="/api/wakes/claim"' | head -1 | sed 's#^POST /api/wakes/claim ##' | jq -c '.kinds_all_repos'; }

project-3=example-org/project-3 BH=example-org/cromford

case_S1() { # one approval -> one notify launch with the project and the key
  fresh; wakes "$(CA 1 TK-77)"
  run_as $HUB
  [ "$(calls client-approval-notify)" = 1 ] || { echo "S1 notify=$(calls client-approval-notify): $(LOG)"; return 1; }
  grep -qx 'project-3 TK-77' "$H/calls/client-approval-notify" || { echo "S1 argv: $(cat "$H/calls/client-approval-notify")"; return 1; }
  [ "$(calls run-triage)" = 0 ] || { echo "S1 a triage started"; return 1; }
  grep -q 'client-approval notify (project-3 TK-77): launched client-approval-notify.sh' <<<"$(LOG)" \
    || { echo "S1 no launch line: $(LOG)"; return 1; }
  grep -q "unknown kind" <<<"$(LOG)" && { echo "S1 unknown kind line"; return 1; }
  acked 1 || { echo "S1 not acked"; return 1; }
}
case_S2() { # wrong kind or wrong event -> nothing
  fresh; wakes "$(W 2 $project-3 issue TK-77 board.approval.decided)" "$(W 3 $project-3 client-approval TK-78 board.comment)"
  run_as $HUB
  [ "$(calls client-approval-notify)" = 0 ] || { echo "S2 notify=$(cat "$H/calls/client-approval-notify")"; return 1; }
}
case_S3() { # bad keys -> nothing
  fresh; wakes "$(CA 4 'FR 77')" "$(CA 5 '#77')" "$(CA 6 "$(printf 'x%.0s' $(seq 1 49))")" "$(CA 7 '')"
  run_as $HUB
  [ "$(calls client-approval-notify)" = 0 ] || { echo "S3 notify=$(cat "$H/calls/client-approval-notify")"; return 1; }
  acked 4 && acked 7 || { echo "S3 not acked"; return 1; }
}
case_S4() { # a non-hub box acks and starts nothing
  fresh; wakes "$(CA 8 TK-77)"
  run_as box-project-3-1
  [ "$(calls client-approval-notify)" = 0 ] || { echo "S4 a box launched the notify"; return 1; }
  [ "$(calls run-triage)" = 0 ] || { echo "S4 a triage started: $(LOG)"; return 1; }
  grep -q "unknown kind" <<<"$(LOG)" && { echo "S4 unknown kind line: $(LOG)"; return 1; }
  acked 8 || { echo "S4 not acked: $(REQ)"; return 1; }
}
case_S5() { # per-drain cap
  fresh; wakes "$(CA 11 TK-1)" "$(CA 12 TK-2)" "$(CA 13 TK-3)" "$(CA 14 TK-4)" "$(CA 15 TK-5)" "$(CA 16 TK-6)" "$(CA 17 BH-7 $BH)"
  WAKE_CLIENT_APPROVAL_MAX=5 run_as $HUB
  [ "$(calls client-approval-notify)" = 5 ] || { echo "S5 notify=$(calls client-approval-notify): $(LOG)"; return 1; }
  [ "$(LOG | grep -c 'client-approval: held 2 notify launch(es)')" = 1 ] || { echo "S5 held lines: $(LOG)"; return 1; }
  fresh; wakes "$(CA 11 TK-1)" "$(CA 12 TK-2)"
  WAKE_CLIENT_APPROVAL_MAX=0 run_as $HUB
  [ "$(calls client-approval-notify)" = 0 ] || { echo "S5 cap 0 launched: $(LOG)"; return 1; }
  fresh; wakes "$(CA 11 TK-1)"
  WAKE_CLIENT_APPROVAL_MAX=five run_as $HUB
  [ "$(calls client-approval-notify)" = 1 ] || { echo "S5 a bad cap launched nothing: $(LOG)"; return 1; }
  grep -q "WAKE_CLIENT_APPROVAL_MAX='five' is not a number — using 5" <<<"$(LOG)" || { echo "S5 no bad-cap line: $(LOG)"; return 1; }
}
case_S6() { # the kill switch and the per-project switch
  fresh; touch "$H/flags/wake-lanes-off"; wakes "$(CA 21 TK-77)"
  run_as $HUB
  [ "$(calls client-approval-notify)" = 0 ] || { echo "S6 wake-lanes-off launched"; return 1; }
  claim_kinds | grep -q client-approval && { echo "S6 the claim asked for client-approval: $(claim_kinds)"; return 1; }
  fresh; wakes "$(CA 22 TK-77)"
  printf '{"settings":[{"key":"lane.wake-loop.project-3.wake_event_starts","value":"0","actor":"op-fixture"}]}' > "$T/settings.json"
  run_as $HUB
  [ "$(calls client-approval-notify)" = 0 ] || { echo "S6 event starts off launched: $(LOG)"; return 1; }
  acked 22 || { echo "S6 not acked"; return 1; }
}
case_S7() { # one ticket twice -> one launch
  fresh; wakes "$(CA 31 TK-77)" "$(CA 32 TK-77)"
  run_as $HUB
  [ "$(calls client-approval-notify)" = 1 ] || { echo "S7 notify=$(calls client-approval-notify)"; return 1; }
}
case_S8() { # the armed hub claims the kind for every repo
  fresh; wakes "$(CA 41 TK-77)"
  run_as $HUB
  claim_kinds | jq -e 'index("client-approval")' >/dev/null || { echo "S8 kinds_all_repos: $(claim_kinds)"; return 1; }
}

check() { local out; if out=$("$1" 2>&1); then ok; else bad "$1 — $out"; fi; }
for c in S1 S2 S3 S4 S5 S6 S7 S8; do check "case_$c"; done

# M — D1: each mutant must turn its case red.
mutant() { # mutant <name> <file: class|loop> <sed> <case>
  local src m
  if [ "$2" = class ]; then src="$CLASS"; else src="$LOOP"; fi
  m="$T/mut-$1.sh"
  sed -e "$3" "$src" > "$m"
  if cmp -s "$m" "$src"; then bad "$1: the sed changed nothing"; return; fi
  if [ "$2" = class ]; then CLASS_SRC="$m"; else LOOP_SRC="$m"; fi
  if "$4" >/dev/null 2>&1; then bad "$1: $4 stayed GREEN on the mutant"; else ok; fi
  CLASS_SRC="$CLASS"; LOOP_SRC="$LOOP"
}
if [ -f "$CLASS" ]; then
  mutant M1-any-event class 's/\[ "\$ev" = board\.approval\.decided \]/true/' case_S2
  mutant M2-no-hub-claim loop 's/ALL_KINDS="\${ALL_KINDS:+\$ALL_KINDS,}client-approval"/:/' case_S1
  mutant M3-no-cap class 's/\[ "\$n" -ge "\$cap" \]/false/' case_S5
fi

echo "wake-loop-client-approval (BH-11645): $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
