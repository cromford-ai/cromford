#!/bin/bash
# hub-load: K1 and K2 drive the real bin/wake-loop.sh end to end, which claims and acks wake rows through bin/jobs-client.sh; the claim, launch and ack are in the run, not in one library function (bin/fleet-conf.sh is a stub)
# tests/wake-class-board-intake.bh-8922-test.sh — BH-8922 T6: what starts the
# board-intake lane (bin/hosted-board-intake.sh).
#
# The worker writes one wake row per recorded write on a mirrored ticket: kind
# board-intake, key = the write id (worker/jobs/src/lib/hosted-board-intake.js).
# A tracker webhook writes an `issue` row. The box that owns the project claims
# both, and bin/lib/wake-class-board-intake.sh launches the lane.
#
#   K1  the REAL bin/wake-loop.sh on the tests/lib/wake-claim-stub.sh worker: a
#       board-intake row -> one launch with the project; two writes in a row ->
#       two launches; two in one drain -> one; the same write again -> none; no
#       `unknown kind` line and no triage; a bad key, or flags/wake-lanes-off ->
#       acked, no launch. The launched lane does not hold the loop's lock.
#   K2  an issue row launches it only when tracker_mirror.<project> is 1, and
#       once per cooldown, which does not hold a write back; a row of another
#       box's project launches nothing, on a box and on the hub.
#   K3  the poll: the owning box and the hub each get one `*/10` line with
#       --box, and the registry entry agrees with it.
#   M*  D1 self-check: mutants of the class and the loop turn their case red.
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/wake-class-board-intake.bh-8922-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$(dirname "$0")/lib/wake-claim-stub.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

CLASS="$DIR/bin/lib/wake-class-board-intake.sh"; CLASS_SRC="$CLASS"
LOOP="$DIR/bin/wake-loop.sh"; LOOP_SRC="$LOOP"
[ -f "$CLASS" ] && ok || bad "missing $CLASS"

mkdir -p "$T/tpl"
for s in bin/wake-loop.sh bin/jobs-client.sh; do
  scratch_install_closure "$s" "$T/tpl" >/dev/null || { echo "FAIL: scratch_install_closure $s"; exit 1; }
done

# Each case runs in its own tree, so the cases run at the same time (at most
# WCBI_JOBS). use_tree is called in the case's own subshell.
use_tree() {
  R="$T/r.$1"; H="$R/h"; mkdir -p "$R"
  export HARNESS="$H" WCS_WAKES="$R/wakes.json" PATH="$H/bin:$PATH"
}
export WAKE_LOOP_CYCLES=1 WAKE_LOOP_INTERVAL_S=0
unset WAKE_CLAIM_LIMIT HUB_BOX_NAME CLAIM_ALL COOL_MODE CLAIM_MODE CURSOR_PUT_MODE CURSOR_GET_MODE \
  WAKE_EVENT_STARTS WAKE_COOLDOWN_S
LANES="merge-conductor deploy-train postmerge-qa run-triage review-prs rebase-train reconcile-prs
  check-migration-prs alerts-groom alerts-resolve-closed-prs alerts-merge-resolve pipeline-health
  fly-pool-tick fly-dispatch blocked-resolver launch-fastpath client-approval-notify hosted-board-pr-link"

fresh() {
  scratch_rm "$H"; echo '{"settings":[]}' > "$R/settings.json"
  mkdir -p "$H/bin/lib/jobs" "$H/env" "$H/logs" "$H/locks" "$H/state/wcs" "$H/flags" "$H/calls"
  printf 'HARNESS_SECRET=s\nJOBS_URL=https://jobs.test\n' > "$H/env/global.env"
  cp -a "$T/tpl/." "$H/" || { echo "FAIL: copy of the wake-loop closure"; exit 1; }
  cp "$LOOP_SRC" "$H/bin/wake-loop.sh"  # scratch-closure-allow: lays the M* mutant over the closure copy
  # scratch-closure-allow: this suite unit-tests the wake class lib directly and lays its M* mutant over the closure copy
  if [ -f "$CLASS_SRC" ]; then cp "$CLASS_SRC" "$H/bin/lib/wake-class-board-intake.sh"; fi
  wcs_install "$H/bin"
  cat > "$H/bin/curl" <<SH
#!/bin/bash
"\$(dirname "\$0")/wcs-routes" "\$@" && exit 0
for a in "\$@"; do case "\$a" in
  http*://*/api/settings)
    [ -f "$R/settings.json" ] || { printf '{"error":"stub"}\n500'; exit 0; }
    cat "$R/settings.json"; printf '\n200'; exit 0 ;;
  http*://*/api/settings/*)
    [ -f "$R/settings.json" ] || { printf '{"error":"stub"}\n500'; exit 0; }
    r=\$(jq -c --arg k "\${a##*/}" '[.settings[] | select(.key == \$k)][0] // empty' "$R/settings.json")
    [ -n "\$r" ] && printf '{"setting":%s}\n200' "\$r" || printf '{"error":"not found"}\n404'; exit 0 ;;
esac; done
printf '{}\n200'
SH
  chmod +x "$H/bin/curl"
  wcs_identity "$H/bin" || { echo "wcs_identity failed"; exit 1; }
  cat > "$H/bin/fleet-conf.sh" <<'SH'
#!/bin/bash
[ "$1" = "--projects" ] && { printf 'p\nq\nhubp\n'; exit 0; }
case "$1/$2" in
  p/repo)    echo example-org/acme ;;
  q/repo)    echo example-org/other ;;
  hubp/repo) echo example-org/hubp ;;
  p/box)     echo box-acme ;;
  q/box)     echo box-small ;;
  hubp/box)  echo local ;;
  */board_prefix) echo /api/board ;;
  *) exit 1 ;;
esac
SH
  for s in $LANES; do
    printf '#!/bin/bash\necho "$*" >> "$HARNESS/calls/%s"\n' "$s" > "$H/bin/$s.sh"
  done
  # The lane stub also records whether the loop's lock came with it (fd 9).
  cat > "$H/bin/hosted-board-intake.sh" <<'SH'
#!/bin/bash
echo "$*" >> "$HARNESS/calls/hosted-board-intake"
if { true >&9; } 2>/dev/null; then echo held >> "$HARNESS/calls/fd9"; fi
SH
  printf '#!/bin/bash\nexit 1\n' > "$H/bin/unblocked-children.sh"
  printf '#!/bin/bash\necho "[]"\n' > "$H/bin/gh"
  printf '#!/bin/bash\nexec "$@"\n' > "$H/bin/setsid"
  chmod +x "$H/bin/"*.sh "$H/bin/gh" "$H/bin/setsid"
}

wakes() { printf '{"wakes":[%s]}' "$(printf '%s,' "$@" | sed 's/,$//')" > "$R/wakes.json"; }
W() { # W <id> <repo> <kind> <key> <event>
  jq -nc --argjson i "$1" --arg r "$2" --arg k "$3" --arg key "$4" --arg e "$5" \
    '{id:$i,repo:$r,kind:$k,key:$key,event:$e,at:"2026-12-28T12:00:00Z"}'
}
ACME=example-org/acme OTHER=example-org/other
W1=00000000-0000-0000-0000-d00000000001 W2=00000000-0000-0000-0000-d00000000002
BI() { W "$1" "${3:-$ACME}" board-intake "$2" hosted-board.write; } # BI <id> <write id> [repo]: the row writeStmts makes
IS() { W "$1" "${2:-$ACME}" issue ACME-7 jira.issue_updated; }       # IS <id> [repo]
row() { jq -nc --arg k "$1" --arg v "$2" '{settings:[{key:$k,value:$v}]}' > "$R/settings.json"; }
NL=hosted-board-intake
BOX=box-acme HUB=box-hub
calls() { if [ -f "$H/calls/$1" ]; then wc -l < "$H/calls/$1" | tr -d " "; else echo 0; fi; }
LOG() { cat "$H/logs/wake-loop.log" 2>/dev/null; }
launched() { LOG | grep -c "launched $NL.sh"; }
# run_as <box> — one drain. The launch is detached: wait until each launch the
# log names has run (20 s at most).
run_as() {
  local i=0
  BOX_NAME="$1" bash "$H/bin/wake-loop.sh"
  while [ "$(calls $NL)" -lt "$(launched)" ] && [ "$i" -lt 200 ]; do sleep 0.1; i=$((i+1)); done  # soak-ok: the step of a bounded wait that ends when each launch ran
}
acked() { local a; a=$(wcs_log | awk '$1=="POST" && $2=="/api/wakes/ack"' | sed 's#^POST /api/wakes/ack ##'); jq -se --argjson i "$1" 'any(.[].ids[]?; . == $i)' <<<"$a" >/dev/null 2>&1; }
# want <case> <launches> — the count, by the log and by the stub's own record.
want() { [ "$(calls $NL)" = "$2" ] && [ "$(launched)" = "$2" ] || { echo "$1 launches=$(calls $NL)/$(launched), want $2: $(LOG)"; return 1; }; }
quiet() { ! grep -q "unknown kind" <<<"$(LOG)" || { echo "$1 unknown kind line: $(LOG)"; return 1; }; }

case_K1a() { # one write -> one launch, with the project
  fresh; wakes "$(BI 1 $W1)"; run_as $BOX
  want K1a 1 && quiet K1a || return 1
  [ "$(cat "$H/calls/$NL")" = p ] || { echo "K1a argv: $(cat "$H/calls/$NL")"; return 1; }
  [ "$(calls run-triage)" = 0 ] && [ ! -e "$H/state/wake-p" ] || { echo "K1a a triage started"; return 1; }
  [ ! -e "$H/calls/fd9" ] || { echo "K1a the lane holds the wake loop's lock"; return 1; }
  acked 1 || { echo "K1a not acked"; return 1; }
}
case_K1b() { # two writes in a row both launch; the same write again does not
  fresh; wakes "$(BI 1 $W1)"; run_as $BOX
  wakes "$(BI 1 $W1)" "$(BI 2 $W2)"; run_as $BOX
  want K1b 2 || return 1
  wakes "$(BI 3 $W2)"; run_as $BOX
  want K1b-again 2 && quiet K1b
}
case_K1c() { # two writes and an issue row in one drain: one launch
  fresh; row tracker_mirror.p 1; wakes "$(BI 1 $W1)" "$(BI 2 $W2)" "$(IS 3)"; run_as $BOX
  want K1c 1 && acked 1 && acked 2 && acked 3
}
case_K1d() { # a bad key, and the kill switch: acked, no launch, not unknown
  fresh; wakes "$(BI 1 '../x y')" "$(BI 2 -)"; run_as $BOX
  want K1d-key 0 && quiet K1d-key && acked 1 && acked 2 || return 1
  fresh; touch "$H/flags/wake-lanes-off"; wakes "$(BI 1 $W1)"; run_as $BOX
  want K1d-off 0 && quiet K1d-off && acked 1
}
case_K1e() { # the hub launches it for a project of its own
  fresh; wakes "$(BI 1 $W1 example-org/hubp)"; run_as $HUB
  want K1e 1 || return 1
  [ "$(cat "$H/calls/$NL")" = hubp ] || { echo "K1e argv: $(cat "$H/calls/$NL")"; return 1; }
}
case_K2a() { # an issue row: only with the switch row at 1
  local v
  fresh; wakes "$(IS 1)"; run_as $BOX; want K2a-norow 0 || return 1
  for v in 0 adopted; do
    fresh; row tracker_mirror.p $v; wakes "$(IS 1)"; run_as $BOX; want "K2a-$v" 0 || return 1
  done
  fresh; row tracker_mirror.q 1; wakes "$(IS 1)"; run_as $BOX; want K2a-otherrow 0 || return 1
  fresh; rm -f "$R/settings.json"; wakes "$(IS 1)"; run_as $BOX; want K2a-outage 0 || return 1
  fresh; row tracker_mirror.p 1; wakes "$(IS 1)"; run_as $BOX; want K2a-on 1 || return 1
  [ "$(cat "$H/calls/$NL")" = p ] || { echo "K2a argv: $(cat "$H/calls/$NL")"; return 1; }
}
case_K2b() { # the project cooldown holds the next issue row, not the next write
  fresh; row tracker_mirror.p 1; wakes "$(IS 1)"; run_as $BOX
  wakes "$(IS 2)"; run_as $BOX; want K2b-issue 1 || return 1
  wakes "$(BI 3 $W1)"; run_as $BOX; want K2b-write 2
}
case_K2c() { # another box's project, also from a worker that does not filter
  local b
  for b in $BOX $HUB; do
    fresh; row tracker_mirror.q 1; wakes "$(BI 1 $W1 $OTHER)" "$(IS 2 $OTHER)"
    run_as $b; want "K2c-$b" 0 || return 1
    fresh; row tracker_mirror.q 1; wakes "$(BI 1 $W1 $OTHER)" "$(IS 2 $OTHER)"
    CLAIM_ALL=1 run_as $b; want "K2c-all-$b" 0 || return 1
    grep -q "another box owns the repo" <<<"$(LOG)" || { echo "K2c-all-$b the rows did not reach the loop"; return 1; }
  done
}

# The registry is composed once, before the parallel cases read it.
mkdir -p "$T/id" && wcs_identity "$T/id" || { echo "FAIL: wcs_identity"; exit 1; }
WCBI_JOBS=4
gate() { while [ "$(jobs -rp | wc -l)" -ge "$WCBI_JOBS" ]; do wait -n; done; }
# start <name> <case> — the case in the background; `ok` or its reason to a file.
start() {
  gate
  ( use_tree "$1"; if out=$("$2" 2>&1); then echo ok; else printf 'red %s\n' "$out"; fi > "$T/res.$1" ) &
}
for c in K1a K1b K1c K1d K1e K2a K2b K2c; do start $c case_$c; done

# ══ M — D1: each mutant turns its case red ═══════════════════════════════════
mutant() { # mutant <name> <class|loop> <sed expression> <case>
  local src="$CLASS"; [ "$2" = loop ] && src="$LOOP"
  sed -E "$3" "$src" > "$T/$1.sh"
  if cmp -s "$src" "$T/$1.sh"; then echo "the mutation changed nothing" > "$T/res.$1"; return; fi
  if [ "$2" = loop ]; then LOOP_SRC="$T/$1.sh"; else CLASS_SRC="$T/$1.sh"; fi
  start "$1" "$4"
  CLASS_SRC="$CLASS"; LOOP_SRC="$LOOP"
}
MUTANTS="M1:K1b M2:K2a-norow M3:lock M4:unknown M5:K2b-issue"
mutant M1 class 's/cooled "board-intake-\$id"/cooled board-intake/' case_K1b
mutant M2 class 's/_wc_bi_mirror_on "\$p" \|\| continue/:/' case_K2a
mutant M3 class 's/exec 9>&-; //' case_K1a
mutant M4 loop '/^ *board-intake\) ;;/d' case_K1a
mutant M5 class 's/cooled board-intake "\$p" \|\| continue/:/' case_K2b
wait
for c in K1a K1b K1c K1d K1e K2a K2b K2c; do
  [ "$(cat "$T/res.$c" 2>/dev/null)" = ok ] && ok || bad "case_$c — $(cat "$T/res.$c" 2>&1)"
done
# A mutant must be red for its own reason, not because the tree broke.
for m in $MUTANTS; do
  grep -q "^red .*${m#*:}" "$T/res.${m%%:*}" 2>/dev/null && ok || bad "${m%%:*} did not turn its case red at '${m#*:}': $(cat "$T/res.${m%%:*}" 2>&1)"
done

# ══ K3 — the poll ═══════════════════════════════════════════════════════════
LJ="$T/board-intake.json"  # the composed entry: the lane file plus its knob files
jq '.lanes[] | select(.id == "board-intake")' "$(rendered_registry)" > "$LJ"
for b in project-1 hub; do
  L=$(grep 'hosted-board-intake\.sh' "$(rendered_cron "$b")")
  [ "$L" = '*/10 * * * * /root/harness/bin/hosted-board-intake.sh --box >/dev/null 2>&1' ] && ok || bad "K3 the crontab of $b: [$L]"
done
[ "$(jq -r '.scope + "|" + .cadence' "$LJ")" = 'box|*/10 * * * *' ] && ok || bad "K3 registry: $(jq -c '[.scope,.cadence]' "$LJ")"
# Each knob the lane reads is registered with the same fallback.
while read -r env def; do
  [ "$(jq -r --arg e "$env" '.knobs[] | select(.env == $e) | .default' "$LJ")" = "$def" ] && ok || bad "K3 knob $env, fallback $def, is not in the registry"
done < <(sed -nE 's/.*hbi_knob "\$\{(BOARD_INTAKE_[A-Z_]+):-\}" ([0-9]+)\).*/\1 \2/p' "$DIR/bin/lib/hosted-board-intake.sh")
[ "$(jq '.knobs | length' "$LJ")" = 5 ] && ok || bad "K3 knobs: $(jq '.knobs | length' "$LJ"), want 5"

echo "wake-class-board-intake.bh-8922: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ] && { echo PASS; exit 0; }
echo FAIL; exit 1
