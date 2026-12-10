#!/bin/bash
# tests/overlap-hold-deadline.bh-9723-test.sh — a build that cannot stack is
# held with a deadline and re-checked (BH-9723, Part B of BH-9582, item 4).
#
# The deferral itself is today's (`After: <KEY>`); bin/lib/build-stack.sh adds
# a build_stacks row `held` with hold_deadline_at = now + STACK_WAIT_CAP_H and
# recheck_at on the BH-9283 delays (_dfs_gap, POOL_WAIT_RECHECK_MIN). The
# pre-plan gate bin/plan-after.sh re-checks a due row in its "PR open" arm:
# stackable now -> rc 0 and `choice=stacked`; still not -> rc 3 and recheck_at
# moves out. Past the deadline nothing is re-checked: the BH-9283 cap decides.
# No second hold knob and no second WAIT LIMIT alert.
#
# The clock is BS_NOW (bin/lib/build-stack.sh's seam). plan-after.sh is the
# REAL script; GitHub and the build_stacks routes are the fakes of
# tests/lib/build-stack-fixture.sh; 0 network calls.
#
#   H1  a held row: hold_deadline_at = now + 7h (STACK_WAIT_CAP_H=7),
#       recheck_at = now + 3m (POOL_WAIT_RECHECK_MIN=3), rechecks 1
#   H2  plan-after check before recheck_at: `AFTER … PR #n open` rc 3, and no
#       GitHub read of the blocker PR for the stack
#   H3  after recheck_at, stackable: rc 0, `choice=stacked`, row stacked
#   H4  after recheck_at, not stackable (depth at max): rc 3, rechecks 1 -> 2,
#       recheck_at = now + _dfs_gap 2 (20 min at the default 10)
#   H5  past hold_deadline_at: rc 3, no re-check, no new ALERTS line; the
#       adopt gate then moves the row to replanned and builds on main
#   H6  the wake-class sweep re-checks at most build_stack.recheck_per_drain rows
#   M*  D1 mutants
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/overlap-hold-deadline.bh-9723-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/rb-all.sh" || exit 1
. "$DIR/tests/lib/build-stack-fixture.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
[ -r "$DIR/bin/lib/build-stack.sh" ] || { bad "bin/lib/build-stack.sh does not exist"; echo "overlap-hold-deadline (BH-9723): $PASS passed, $FAIL failed"; exit 1; }

# The pipeline's own variables never come from the box running the suite
# (this repo's builds export HOTFIX, JOB_ID, PROJECT, STACK_BASE …).
unset HOTFIX STACK_BASE STACK_ON STACK_PARENT_PR STACK_PARENT_N STACK_ADOPTED JOB_ID PROJECT KEY TICKET \
  BUILD BRANCH REPO REPO_SLUG GH_AUTH_SLUG SCHED_ADMITTED STACKED_BUILDS BS_NOW BUILDER_EXEC POOL_MODE \
  OVERLAP_SCHED OVERLAP_DEFER_NOTBEFORE_SECS PLAN_AFTER_MAX_MIN POOL_WAIT_RECHECK_MIN POOL_WAIT_RECHECK_MAX_MIN \
  STACK_WAIT_CAP_H STACK_WAIT_PARENT_MERGE BASE_BRANCH IS_HUB
export GH_ETAG=0 LANE_GATE_DISABLE=1   # no settings refresh: a switch reads its file
N=$$
SLUG=o/r
NOW=1794700800   # 2026-11-15T00:00:00Z — the BS_NOW seam, never the wall clock
iso() { date -u -d "@$1" '+%Y-%m-%dT%H:%M:%SZ'; }
bsf_install
mkdir -p "$T/fakebin"; cp "$BSF_BIN/gh" "$T/fakebin/gh"
export PATH="$T/fakebin:$PATH"

H="$T/h"
LIB_SED=""; PA_SED=""; CLASS_SED=""   # a D1 mutant edits the installed copy in place
build_tree() {
  scratch_rm "$H"
  mkdir -p "$H/bin/lib" "$H/flags" "$H/logs" "$H/state"
  scratch_install_closure bin/lib/build-stack.sh "$H" >/dev/null || { echo "closure build-stack.sh"; exit 1; }
  scratch_install_closure bin/lib/stack-wait.sh "$H" >/dev/null || { echo "closure stack-wait.sh"; exit 1; }
  scratch_install_closure bin/plan-after.sh "$H" >/dev/null || { echo "closure plan-after.sh"; exit 1; }
  scratch_install_closure bin/lib/wake-class-stack.sh "$H" >/dev/null || { echo "closure wake-class-stack.sh"; exit 1; }
  [ -z "$LIB_SED" ] || sed -i -e "$LIB_SED" "$H/bin/lib/build-stack.sh"
  [ -z "$PA_SED" ] || sed -i -e "$PA_SED" "$H/bin/plan-after.sh"
  [ -z "$CLASS_SED" ] || sed -i -e "$CLASS_SED" "$H/bin/lib/wake-class-stack.sh"
  bsf_jobs_client "$H"
  printf '#!/bin/bash\nprintf "%%s\\n" "$PO_LINE"; exit 1\n' > "$H/bin/plan-overlap.sh"
  printf '#!/bin/bash\nexit 0\n' > "$H/bin/plan-sibling.sh"
  cat > "$H/bin/fleet-conf.sh" <<'SH'
#!/bin/bash
case "$2" in repo) echo o/r ;; board_prefix) echo /api/board ;; *) exit 1 ;; esac
SH
  chmod +x "$H/bin/"*.sh
}
fresh() { build_tree; bsf_reset; }

RB_ALL=$(rb_all "$DIR" "$T/run-build.all.sh") || { bad "rb_all failed"; exit 1; }
awk '/^# >>> plan overlap$/{f=1} f{print} /^# <<< plan overlap$/{exit}' "$RB_ALL" > "$T/po.sh"
awk '/^# >>> build stack adopt$/{f=1} f{print} /^# <<< build stack adopt$/{exit}' "$RB_ALL" > "$T/adopt.sh"
B="$T/build"
run_po() { # run_po <KEY> [VAR=value...]
  local key="$1"; shift
  mkdir -p "$B"; : > "$B/pipeline.log"; rm -f "$T/RESULT"
  ( export HARNESS="$H" PROJECT=p KEY="$key" TICKET="${key#BH-}" BUILD="$B" GH_AUTH_SLUG="$SLUG" \
           SCHED_ADMITTED=0 STACK_WAIT_CAP_H=7 POOL_WAIT_RECHECK_MIN=3 BS_NOW="$NOW"
    for a in "$@"; do export "${a?}"; done
    bash -c 'set -uo pipefail
      STAMP() { echo TS; }
      RESULT() { printf "%s\n" "$*" > "'"$T"'/RESULT"; }
      . "$HARNESS/bin/jobs-client.sh"
      . "$0"' "$T/po.sh" >/dev/null 2>&1 ); PO_RC=$?
  RES=$(cat "$T/RESULT" 2>/dev/null)
}
run_adopt() { # run_adopt <KEY> — the adopt fragment alone; prints STACK_BASE
  ( export HARNESS="$H" PROJECT=p KEY="$1" BUILD="$B" GH_AUTH_SLUG="$SLUG" BS_NOW="$NOW"
    bash -c 'set -uo pipefail
      STAMP() { echo TS; }
      . "$HARNESS/bin/jobs-client.sh"
      . "$0"
      printf "%s\n" "${STACK_BASE:-}"' "$T/adopt.sh" 2>/dev/null )
}
# plan_after <KEY> <now> [VAR=value...] — the REAL pre-plan gate.
plan_after() {
  local key="$1" now="$2"; shift 2
  PA_OUT=$( export HARNESS="$H" BS_NOW="$now"
            for a in "$@"; do export "${a?}"; done
            "$H/bin/plan-after.sh" check p "$key" 2>"$T/pa.err" ); PA_RC=$?
}
marker() { # marker <KEY> <OTHER> — plan-after's own After: marker, stamped now
  mkdir -p "$H/state/overlap-after/p"
  printf '%s\t%s\n' "$2" "$(date -u +%s)" > "$H/state/overlap-after/p/$1"   # determinism: ok plan-after judges the marker age by its own clock, so the stamp is relative to it
}
blocker() { # blocker <KEY> <PR> — an open same-repo PR on ticket/<key>
  local br="ticket/${1,,}"
  bsf_pr "$2" open "$br"
  bsf_head "$br" "[{\"number\":$2,\"state\":\"open\",\"html_url\":\"https://github.com/o/r/pull/$2\",\"head\":{\"ref\":\"$br\"}}]"
}
held() { # held <KEY> <BLOCKER> <recheck_at epoch> <deadline epoch> <rechecks>
  bsf_seed "{\"repo\":\"$SLUG\",\"key\":\"$1\",\"blocker_key\":\"$2\",\"depth\":0,\"status\":\"held\",\"recheck_at\":\"$(iso "$3")\",\"hold_deadline_at\":\"$(iso "$4")\",\"rechecks\":$5}"
}
alerts_n() { grep -c . "$H/logs/ALERTS.log" 2>/dev/null || true; }

case_H1() {
  local k="BH-${N}1" b="BH-${N}2"
  fresh
  run_po "$k" PO_LINE="OVERLAP_DEFER $k vs $b files=[bin/x.sh]"
  [ "$PO_RC" = 3 ] && [[ "$RES" == *"; After: $b — held until it merges"* ]] || { echo "H1 RESULT: $RES"; return 1; }
  [ "$(bsf_field $SLUG "$k" status)" = held ] || { echo "H1 row: $(cat "$BS_STORE")"; return 1; }
  [ "$(bsf_field $SLUG "$k" hold_deadline_at)" = "$(iso $((NOW + 7 * 3600)))" ] || { echo "H1 deadline: $(bsf_field $SLUG "$k" hold_deadline_at)"; return 1; }
  [ "$(bsf_field $SLUG "$k" recheck_at)" = "$(iso $((NOW + 3 * 60)))" ] || { echo "H1 recheck_at: $(bsf_field $SLUG "$k" recheck_at)"; return 1; }
  [ "$(bsf_field $SLUG "$k" rechecks)" = 1 ] || { echo "H1 rechecks: $(bsf_field $SLUG "$k" rechecks)"; return 1; }
  # A second defer against the same blocker keeps the deadline: the clock is the first hold.
  run_po "$k" PO_LINE="OVERLAP_DEFER $k vs $b files=[bin/x.sh]" BS_NOW=$((NOW + 600))
  [ "$(bsf_field $SLUG "$k" hold_deadline_at)" = "$(iso $((NOW + 7 * 3600)))" ] || { echo "H1 the deadline moved on a re-defer: $(bsf_field $SLUG "$k" hold_deadline_at)"; return 1; }
}
case_H2() {
  local k="BH-${N}21" b="BH-${N}22" pr="9${N}22"
  fresh; blocker "$b" "$pr"; marker "$k" "$b"
  held "$k" "$b" $((NOW + 180)) $((NOW + 7 * 3600)) 1
  : > "$BSF/gh.log"
  plan_after "$k" $((NOW + 60))
  [ "$PA_RC" = 3 ] && [ "$PA_OUT" = "AFTER $b PR #$pr open" ] || { echo "H2 rc $PA_RC out '$PA_OUT' err: $(cat "$T/pa.err")"; return 1; }
  [ "$(bsf_gh_n "pulls/$pr")" = 0 ] || { echo "H2 the stack read GitHub early: $(cat "$BSF/gh.log")"; return 1; }
  [ "$(bsf_field $SLUG "$k" status)" = held ] && [ "$(bsf_field $SLUG "$k" rechecks)" = 1 ] || { echo "H2 the row moved: $(cat "$BS_STORE")"; return 1; }
}
case_H3() {
  local k="BH-${N}31" b="BH-${N}32" pr="9${N}32"
  fresh; blocker "$b" "$pr"; marker "$k" "$b"
  held "$k" "$b" $((NOW + 180)) $((NOW + 7 * 3600)) 1
  plan_after "$k" $((NOW + 240))
  [ "$PA_RC" = 0 ] || { echo "H3 rc $PA_RC out '$PA_OUT' err: $(cat "$T/pa.err")"; return 1; }
  grep -q "PLAN_HOTSPOT $k choice=stacked after=$b" "$H/logs/plan-hotspot.log" || { echo "H3 hotspot: $(cat "$H/logs/plan-hotspot.log" 2>/dev/null)"; return 1; }
  [ "$(bsf_field $SLUG "$k" status)" = stacked ] && [ "$(bsf_field $SLUG "$k" blocker_pr)" = "$pr" ] || { echo "H3 row: $(cat "$BS_STORE")"; return 1; }
  [ ! -e "$H/state/overlap-after/p/$k" ] || { echo "H3 the After: marker must be dropped"; return 1; }
}
case_H4() {
  local k="BH-${N}41" b="BH-${N}42" pr="9${N}42" now=$((NOW + 240))
  fresh; blocker "$b" "$pr"; marker "$k" "$b"
  bsf_seed "{\"repo\":\"$SLUG\",\"key\":\"$b\",\"blocker_key\":\"BH-${N}43\",\"blocker_pr\":5,\"blocker_branch\":\"ticket/bh-${N}43\",\"depth\":2,\"status\":\"stacked\"}"
  held "$k" "$b" $((NOW + 180)) $((NOW + 7 * 3600)) 1
  plan_after "$k" "$now"
  [ "$PA_RC" = 3 ] && [ "$PA_OUT" = "AFTER $b PR #$pr open" ] || { echo "H4 rc $PA_RC out '$PA_OUT' err: $(cat "$T/pa.err")"; return 1; }
  [ "$(bsf_field $SLUG "$k" status)" = held ] && [ "$(bsf_field $SLUG "$k" rechecks)" = 2 ] || { echo "H4 row: $(cat "$BS_STORE")"; return 1; }
  [ "$(bsf_field $SLUG "$k" recheck_at)" = "$(iso $((now + 20 * 60)))" ] || { echo "H4 recheck_at $(bsf_field $SLUG "$k" recheck_at), want $(iso $((now + 20 * 60)))"; return 1; }
  [ "$(bsf_field $SLUG "$k" hold_deadline_at)" = "$(iso $((NOW + 7 * 3600)))" ] || { echo "H4 the deadline moved"; return 1; }
}
case_H5() {
  local k="BH-${N}51" b="BH-${N}52" pr="9${N}52" before
  fresh; blocker "$b" "$pr"; marker "$k" "$b"
  held "$k" "$b" $((NOW - 600)) $((NOW - 60)) 4
  before=$(alerts_n); : > "$BSF/gh.log"
  plan_after "$k" "$NOW"
  [ "$PA_RC" = 3 ] || { echo "H5 rc $PA_RC out '$PA_OUT'"; return 1; }
  [ "$(bsf_gh_n "pulls/$pr")" = 0 ] || { echo "H5 re-checked past the deadline: $(cat "$BSF/gh.log")"; return 1; }
  [ "$(bsf_field $SLUG "$k" status)" = held ] && [ "$(bsf_field $SLUG "$k" rechecks)" = 4 ] || { echo "H5 row: $(cat "$BS_STORE")"; return 1; }
  [ "$(alerts_n)" = "$before" ] || { echo "H5 a new ALERTS line: $(cat "$H/logs/ALERTS.log")"; return 1; }
  [ -z "$(run_adopt "$k")" ] || { echo "H5 adopt set STACK_BASE on a held row"; return 1; }
  [ "$(bsf_field $SLUG "$k" status)" = replanned ] || { echo "H5 adopt left the held row: $(cat "$BS_STORE")"; return 1; }
}
case_H6() {
  local i out
  fresh; bsf_setting build_stack.recheck_per_drain 2
  for i in 1 2 3; do held "BH-${N}6$i" "BH-${N}70$i" $((NOW - 600 + i)) $((NOW + 3600)) 1; done
  out=$( export HARNESS="$H" BS_NOW="$NOW" IS_HUB=1
         bash -c 'set -uo pipefail
           . "$HARNESS/bin/jobs-client.sh"
           . "$0"
           say() { printf "%s\n" "$*"; }
           wc_stack_row cromford pr 1 pull_request.opened o/r 1
           wc_stack_dispatch' "$H/bin/lib/wake-class-stack.sh" 2>&1 )
  [ "$(jq '[.[] | select(.rechecks == 2)] | length' "$BS_STORE")" = 2 ] || { echo "H6 rows re-checked: $(cat "$BS_STORE") out: $out"; return 1; }
  [ "$(bsf_field $SLUG "BH-${N}63" rechecks)" = 1 ] || { echo "H6 the newest due row must wait for the next drain"; return 1; }
}

check() { local out; if out=$("$1" 2>&1); then ok; else bad "$1 — $out"; fi; }
for c in H1 H2 H3 H4 H5 H6; do check "case_$c"; done

# ── D1 mutants ───────────────────────────────────────────────────────────────
mutant() { # mutant <name> <case> <lib|plan-after|class> <sed-expr>
  local src
  case "$3" in lib) src="$DIR/bin/lib/build-stack.sh" ;; plan-after) src="$DIR/bin/plan-after.sh" ;; class) src="$DIR/bin/lib/wake-class-stack.sh" ;; esac
  sed -e "$4" "$src" | cmp -s - "$src" && { bad "$1: the sed did not change $src"; return; }
  case "$3" in lib) LIB_SED="$4" ;; plan-after) PA_SED="$4" ;; class) CLASS_SED="$4" ;; esac
  if "$2" >/dev/null 2>&1; then bad "$1: $2 stayed GREEN on the mutant"; else ok; fi
  LIB_SED=""; PA_SED=""; CLASS_SED=""
}
# M1: the deadline ignores STACK_WAIT_CAP_H.
mutant M1 case_H1 lib 's/dl=\$(( now + \$(sw_cap "\$1") \* 3600 ))/dl=$(( now + 24 * 3600 ))/'
# M2: plan-after no longer asks the stack.
mutant M2 case_H3 plan-after 's/bs_recheck "\$PROJECT" "\$SLUG" "\$KEY"/false/'
# M3: the deadline is not checked.
mutant M3 case_H5 lib 's/\[ "\$now" -ge "\$dl" \] \&\& return 1 # past the deadline/:/'
# M4: recheck_at is not read.
mutant M4 case_H2 lib 's/\[ "\$now" -lt "\$due" \] \&\& return 1 # not due/:/'
# M5: the sweep cap is ignored.
mutant M5 case_H6 class 's/\[ "\$done_n" -ge "\$cap" \] \&\& break/:/'

echo "overlap-hold-deadline (BH-9723): $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
