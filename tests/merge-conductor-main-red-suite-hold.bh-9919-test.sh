#!/bin/bash
# tests/merge-conductor-main-red-suite-hold.bh-9919-test.sh — BH-9919 (cause
# `main-red` of #9410): the conductor does not enqueue a READY cromford
# PR while a suite its batch would select is red on the main tip. It holds and
# says so once per (PR, head, main), and once per (repo, main).
#
# The hold is bin/merge-conductor.d/bh-9919-main-red-suite-hold.sh. It wraps
# pq_gate (bin/lib/mc-prequeue.sh): a `proceed` becomes a `hold` when the hold
# applies, so pr_worker's READY arm and ec_requeue_gate both see it. The driver
# itself has no call (comment 7122644808: no shared edit with BH-9438). "Red on main" is the
# hub prime's evidence (bin/selection-gate-prime.sh): baseline/<sha>/<suite,
# / as _> = red, and prime.tsv rows `<sha> TAB <suite> TAB red`.
#
# Part A (unit) sources the fragment with its seams stubbed; the reach is the
# real bin/test-impact.sh select (batch mode, through bim_reach) on a pinned map:
#   M1  tests/a.sh red on PQ_MAIN, the PR reaches it -> HELD, 1 PR line, 1 repo line
#   M2  a second call, same (PR, head, main)          -> HELD, 0 new lines
#   M3  a second PR reaching it, same main             -> HELD, 1 PR line, 0 new repo line
#   M4  the PR's reach is `*` (a full row)             -> HELD
#   M5  the PR reaches only tests/b.sh                 -> go on
#   M6  baseline green; tests_a.sh.bak; prime.tsv red of another sha -> go on;
#       a prime.tsv red row of PQ_MAIN                 -> HELD
#   M7  no dir for PQ_MAIN: the newest .primed sha in the window -> HELD (a);
#       older than the window -> go on (b); window 0 -> go on (c)
#   M8  green verdict for (PR, head, PQ_MAIN) lists tests/a.sh -> go on (a);
#       the green is for an older main -> HELD (b), PQ_PATH naming it too (c)
#   M9  fix-main-red label, or a test-only diff        -> go on, 1 exempt line
#   M11 knob 0; slug not HARNESS_REPO; PQ_MAIN empty   -> go on, no file list read
#   M12 the file list fails, or the map is empty       -> go on, 1 UNREAD line
# The gate's after hook: the REAL pq_gate of bin/lib/mc-prequeue.sh over a stub
# _pq_gate_verdict that answers from a fixture file:
#   W1  proceed + tests/a.sh red and in reach  -> echoes hold, PQ_VERDICT=hold,
#       PQ_WHY `main-red-suite: held: tests/a.sh ...`
#   W2  hold, rebase, defer, red               -> unchanged, mc_mrs_hold not called
#   W3  proceed, HEAD global not arg 4; SLUG unset; SLUG not arg 1 -> proceed
#   W4  the fragment sourced twice             -> one call of the verdict a call
#   W5  ec_requeue_gate (the real lib)         -> EC_PQ_WORD=wait, why names main-red-suite
#   W6  the verdict's rc is the gate's rc
# Part B drives the WHOLE bin/merge-conductor.sh in a scratch tree (the
# fixture of tests/conductor-queue-on-prequeue.bh-6924-test.sh, copied):
#   M10 a green verdict on the current head, tests/a.sh red on main, the PR
#       reaches it: no enqueue argv, ready-why prequeue-pending with a why
#       `main-red-suite: held: tests/a.sh ...`, one hold line and
#       one queue line over two ticks
#   RED the M10 tick with the fragment absent: enqueued (the fragment holds)
#   M10b the same tick with no red on main: enqueued
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/merge-conductor-main-red-suite-hold.bh-9919-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "ok: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: main-red-suite-hold: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v git >/dev/null || { echo "git missing — skipping"; exit 0; }
FRAG="$DIR/bin/merge-conductor.d/bh-9919-main-red-suite-hold.sh"
[ -r "$FRAG" ] && ok "the fragment exists" || bad "missing $FRAG"
! grep -q mc_mrs_hold "$DIR/bin/merge-conductor.sh" \
  && ok "the driver has no mc_mrs_hold call (the fragment is pq_gate's after hook)" || bad "the driver still calls mc_mrs_hold"
# The gate asks the hook: the real pq_gate names pq_gate_after.
PQG=$(awk '/^pq_gate\(\) \{/{f=1} f{print} f&&/^}/{exit}' "$DIR/bin/lib/mc-prequeue.sh")
grep -q 'pq_gate_after "\$@"' <<<"$PQG" && grep -q '_pq_gate_verdict "\$@"' <<<"$PQG" \
  && ok "bin/lib/mc-prequeue.sh pq_gate asks pq_gate_after after _pq_gate_verdict" || bad "pq_gate has no after hook: $PQG"

HSLUG=example-org/cromford
MAIN=$(printf '1%.0s' $(seq 40))
MOLD=$(printf '2%.0s' $(seq 40))
HD=$(printf 'a%.0s' $(seq 40))
HD2=$(printf 'b%.0s' $(seq 40))

# ============================================================================
# Part A — the fragment, sourced, seams stubbed. Own subshell; exits its fail count.
# ============================================================================
(
  A="$T/a"; R="$A/h"; FXD="$A/fx"; mkdir -p "$R/tests/mc" "$FXD"
  ( cd "$DIR" && scratch_install_closure bin/merge-conductor.d/bh-9919-main-red-suite-hold.sh "$R" >/dev/null \
      && scratch_install_closure bin/test-impact.sh "$R" >/dev/null \
      && scratch_install_closure bin/lib/mc-eject-cause.sh "$R" >/dev/null ) || exit 91
  [ -r "$R/bin/lib/mc-batch-impact.sh" ] || exit 92
  MAP="$A/map"
  printf 'tests/a.sh\tbin/lib/a.sh\ntests/b.sh\tbin/lib/b.sh\ntests/mc/c.sh\tbin/lib/c.sh\n' > "$MAP"
  for s in tests/a.sh tests/b.sh tests/mc/c.sh; do printf '#!/bin/bash\n:\n' > "$R/$s"; done
  export HARNESS="$R" H="$R" HARNESS_REPO="$HSLUG" HARNESS_TEST_SANDBOX=1 MC_MAIN_RED_SUITE_MAP="$MAP"
  unset MC_MAIN_RED_SUITE_HOLD MC_MAIN_RED_SUITE_WINDOW_S MC_TICK_ID MC_TICK_DIR
  BD="$R/state/selection-gate/baseline"; TSV="$R/state/selection-gate/prime.tsv"
  lane_knob() { [ -f "$FXD/knob.$2" ] && cat "$FXD/knob.$2"; return 0; }
  mc_log() { printf '%s\n' "$*" >> "$FXD/log"; }
  mc_attempt_has() { grep -qxF "$1" "$FXD/attempts" 2>/dev/null; }
  mc_attempt_put() { echo "$1" >> "$FXD/attempts"; }
  mc_ready_why() { printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "${5:-}" >> "$FXD/why"; }
  # mc_pr_files <slug> <num> <url> <head> — $FXD/files.<num>, or rc 1 when $FXD/files-fail.
  mc_pr_files() { echo "$2 $4" >> "$FXD/files-reads"; [ -e "$FXD/files-fail" ] && return 1; cat "$FXD/files.$2" 2>/dev/null; }
  # The freeze's way out, as bin/lib/main-red-gate.sh answers it: the label, or tests-only files.
  main_red_exempt() {
    case ",$5," in *",fix-main-red,"*) return 0 ;; esac
    local f; f=$(mc_pr_files "$1" "$2" "$3" "$4") || return 1; [ -n "$f" ] || return 1
    ! grep -qv '^tests/' <<<"$f"
  }
  pq_gate() { :; }
  # shellcheck source=bin/merge-conductor.d/bh-9919-main-red-suite-hold.sh
  . "$R/bin/merge-conductor.d/bh-9919-main-red-suite-hold.sh" || exit 90
  # TEST-CHANGE BH-9919: the fragment defines the hook and never redefines pq_gate (BH-7453).
  declare -F pq_gate_after >/dev/null && [ "$(declare -f pq_gate | sed -n 3p | tr -d ' ;')" = ":" ] \
    && ! grep -qE '^[[:space:]]*(function[[:space:]]+)?pq_gate[[:space:]]*\(\)' "$R/bin/merge-conductor.d/bh-9919-main-red-suite-hold.sh" \
    && echo "ok: the fragment defines pq_gate_after and leaves pq_gate alone" \
    || { echo "FAIL: main-red-suite-hold: the fragment has no pq_gate_after, or it redefines pq_gate"; WF=1; }
  F=${WF:-0}; no() { F=$((F+1)); echo "FAIL: main-red-suite-hold: $1"; }
  yes() { echo "ok: $1"; }
  n() { if [ -f "$1" ]; then grep -c "${2:-.}" "$1"; else echo 0; fi; }
  reset() {
    scratch_rm "$FXD"; scratch_rm "$R/state"; mkdir -p "$FXD" "$BD"
    printf 'bin/lib/a.sh\n' > "$FXD/files.41"; printf 'bin/lib/a.sh\n' > "$FXD/files.42"
  }
  # red <sha> <suite> [green] — a baseline file as the prime writes it, plus .primed.
  red() { mkdir -p "$BD/$1"; printf '%s\n' "${3:-red}" > "$BD/$1/${2//\//_}"; printf 'primed x suites=1\n' > "$BD/$1/.primed"; }
  # run [num] [head] [labels] — one hold call; rc is the hold's.
  run() {
    P=bh; NUM="${1:-41}"; HEAD="${2:-$HD}"; RAWLBL="${3:-}"; SLUG="${SLUG_OVR:-$HSLUG}"; KEY="$SLUG#$NUM"
    URL="https://github.com/$SLUG/pull/$NUM"; PQ_MAIN="${PQ_MAIN_OVR-$MAIN}"
    PQ_PATH="${PQ_PATH_OVR:-$A/pq/${SLUG//\//_}_${NUM}_${HEAD}_$PQ_MAIN}"
    mc_mrs_hold
  }

  # M1 — red on PQ_MAIN, the PR reaches it.
  reset; red "$MAIN" tests/a.sh
  run; RC=$?
  [ "$RC" = 0 ] && yes "M1 held" || no "M1 held (rc $RC; log $(cat "$FXD/log" 2>/dev/null))"
  [ "$(n "$FXD/log" "^MAIN_RED_SUITE_HOLD $HSLUG#41 ${HD:0:12} main=${MAIN:0:12} suites=tests/a.sh$")" = 1 ] && yes "M1 one PR hold line" \
    || no "M1 one PR hold line (log: $(cat "$FXD/log" 2>/dev/null))"
  [ "$(n "$FXD/log" "^MAIN_RED_SUITE_QUEUE_HELD $HSLUG main=${MAIN:0:12} red=tests/a.sh: PRs that select these suites are not enqueued$")" = 1 ] \
    && yes "M1 one repo line" || no "M1 one repo line (log: $(cat "$FXD/log" 2>/dev/null))"
  [ "$(n "$FXD/why")" = 0 ] && [[ "${MC_MRS_WHY:-}" == "held: tests/a.sh red on main ${MAIN:0:12};"* ]] \
    && yes "M1 MC_MRS_WHY set, no ready-why write of its own" || no "M1 why (MC_MRS_WHY '${MC_MRS_WHY:-}'; ready-why '$(cat "$FXD/why" 2>/dev/null)')"
  # M2 — the same (PR, head, main) again: held, no new line.
  run; RC=$?
  [ "$RC" = 0 ] && [ "$(n "$FXD/log")" = 2 ] && yes "M2 second call: held, no new line" || no "M2 second call (rc $RC, log $(n "$FXD/log"))"
  # M3 — a second PR on the same main: one PR line, no new repo line.
  run 42 "$HD2"; RC=$?
  [ "$RC" = 0 ] && [ "$(n "$FXD/log" '^MAIN_RED_SUITE_HOLD')" = 2 ] && [ "$(n "$FXD/log" '^MAIN_RED_SUITE_QUEUE_HELD')" = 1 ] \
    && yes "M3 second PR: one PR line, the repo line once" || no "M3 second PR (rc $RC; log: $(cat "$FXD/log"))"

  # M4 — the PR's reach is `*`: an unmapped file is a full row.
  reset; red "$MAIN" tests/mc/c.sh; printf 'docs/new-thing.md\n' > "$FXD/files.41"
  run; RC=$?
  [ "$RC" = 0 ] && grep -q "suites=tests/mc/c.sh$" "$FXD/log" && yes "M4 a full reach holds on tests/mc/c.sh (name mapped back)" \
    || no "M4 full reach (rc $RC; log: $(cat "$FXD/log" 2>/dev/null))"

  # M5 — the PR reaches only tests/b.sh.
  reset; red "$MAIN" tests/a.sh; printf 'bin/lib/b.sh\n' > "$FXD/files.41"
  run; RC=$?
  [ "$RC" = 1 ] && [ "$(n "$FXD/log")" = 0 ] && [ "$(n "$FXD/why")" = 0 ] && yes "M5 a PR that cannot reach the red suite goes on, silent" \
    || no "M5 (rc $RC; log: $(cat "$FXD/log" 2>/dev/null))"

  # M6 — near misses: a green file, a lookalike name, a red row of another sha.
  reset; red "$MAIN" tests/a.sh green; printf 'red\n' > "$BD/$MAIN/tests_a.sh.bak"
  printf '%s\ttests/a.sh\tred\n' "$MOLD" > "$TSV"
  run; RC=$?
  [ "$RC" = 1 ] && [ "$(n "$FXD/log")" = 0 ] && yes "M6 green file, .bak, another sha's row: go on" || no "M6 near misses (rc $RC; log: $(cat "$FXD/log" 2>/dev/null))"
  printf '%s\ttests/a.sh\tred\n' "$MAIN" >> "$TSV"
  run; RC=$?
  [ "$RC" = 0 ] && yes "M6 a prime.tsv red row of PQ_MAIN holds" || no "M6 prime.tsv red row of PQ_MAIN (rc $RC)"

  # M7 — no dir for PQ_MAIN: the newest primed sha inside the window.
  reset; red "$MOLD" tests/a.sh
  run; RC=$?
  [ "$RC" = 0 ] && grep -q "main=${MAIN:0:12} suites=tests/a.sh" "$FXD/log" && yes "M7a the newest primed sha in the window holds" \
    || no "M7a (rc $RC; log: $(cat "$FXD/log" 2>/dev/null))"
  reset; red "$MOLD" tests/a.sh; touch -d "@$(( $(date +%s) - 7300 ))" "$BD/$MOLD/.primed"
  run; RC=$?
  [ "$RC" = 1 ] && yes "M7b a primed sha older than 7200 s: go on" || no "M7b (rc $RC)"
  reset; red "$MOLD" tests/a.sh; echo 0 > "$FXD/knob.MC_MAIN_RED_SUITE_WINDOW_S"
  run; RC=$?
  [ "$RC" = 1 ] && yes "M7c window 0: only the exact main counts" || no "M7c (rc $RC)"

  # M8 — proven green for this head on PQ_MAIN clears it; on an older main it does not.
  reset; red "$MAIN" tests/a.sh; mkdir -p "$A/pq"
  printf 'green 1 555 tests/b.sh,tests/a.sh\n' > "$A/pq/${HSLUG//\//_}_41_${HD}_$MAIN"
  run; RC=$?
  [ "$RC" = 1 ] && [ "$(n "$FXD/log")" = 0 ] && yes "M8a a green verdict on (head, PQ_MAIN) naming the suite clears it" || no "M8a (rc $RC; log: $(cat "$FXD/log" 2>/dev/null))"
  scratch_rm "$A/pq"; mkdir -p "$A/pq"; printf 'green 1 555 tests/a.sh\n' > "$A/pq/${HSLUG//\//_}_41_${HD}_$MOLD"
  run; RC=$?
  [ "$RC" = 0 ] && yes "M8b a green on an older main does not clear it" || no "M8b (rc $RC)"
  # M8c — PQ_PATH itself names the older main's entry (a reused verdict): still held.
  ( PQ_PATH_OVR="$A/pq/${HSLUG//\//_}_41_${HD}_$MOLD"; run ); RC=$?
  [ "$RC" = 0 ] && yes "M8c PQ_PATH on an older main's green does not clear it" || no "M8c (rc $RC)"
  scratch_rm "$A/pq"

  # M9 — the freeze's way out: the label, or a tests-only diff.
  reset; red "$MAIN" tests/a.sh
  run 41 "$HD" "x,fix-main-red"; RC=$?; run 41 "$HD" "x,fix-main-red"
  [ "$RC" = 1 ] && [ "$(n "$FXD/log" '^MAIN_RED_SUITE_EXEMPT')" = 1 ] && [ "$(n "$FXD/log" '^MAIN_RED_SUITE_HOLD')" = 0 ] \
    && yes "M9 fix-main-red: go on, one exempt line" || no "M9 label (rc $RC; log: $(cat "$FXD/log" 2>/dev/null))"
  reset; red "$MAIN" tests/a.sh; printf 'tests/a.sh\n' > "$FXD/files.41"
  run; RC=$?
  [ "$RC" = 1 ] && [ "$(n "$FXD/log" '^MAIN_RED_SUITE_EXEMPT')" = 1 ] && yes "M9 a tests-only diff: go on, one exempt line" || no "M9 tests-only (rc $RC; log: $(cat "$FXD/log" 2>/dev/null))"

  # M11 — out of scope: go on, nothing read.
  reset; red "$MAIN" tests/a.sh; echo 0 > "$FXD/knob.MC_MAIN_RED_SUITE_HOLD"
  run; RC=$?
  [ "$RC" = 1 ] && [ "$(n "$FXD/files-reads")" = 0 ] && [ "$(n "$FXD/log")" = 0 ] && yes "M11 knob 0: go on, no read" || no "M11 knob 0 (rc $RC)"
  reset; red "$MAIN" tests/a.sh
  ( SLUG_OVR=example-org/demo-os; run ); RC=$?
  [ "$RC" = 1 ] && [ "$(n "$FXD/files-reads")" = 0 ] && yes "M11 a client repo: go on, no read" || no "M11 client slug (rc $RC)"
  ( PQ_MAIN_OVR=""; run ); RC=$?
  [ "$RC" = 1 ] && [ "$(n "$FXD/files-reads")" = 0 ] && yes "M11 PQ_MAIN empty: go on, no read" || no "M11 empty PQ_MAIN (rc $RC)"
  ( unset -f pq_gate; run ); RC=$?
  [ "$RC" = 1 ] && [ "$(n "$FXD/files-reads")" = 0 ] && yes "M11 no pre-queue gate in this shell: go on" || no "M11 no gate (rc $RC)"

  # M12 — evidence missing: go on, one UNREAD line per (PR, head, main).
  reset; red "$MAIN" tests/a.sh; touch "$FXD/files-fail"
  run; RC=$?; run
  [ "$RC" = 1 ] && [ "$(n "$FXD/log" "^MAIN_RED_SUITE_UNREAD $HSLUG#41 ${HD:0:12}")" = 1 ] && [ "$(n "$FXD/log" '^MAIN_RED_SUITE_HOLD')" = 0 ] \
    && yes "M12 a failed file list: go on, one UNREAD line" || no "M12 files fail (rc $RC; log: $(cat "$FXD/log" 2>/dev/null))"
  reset; red "$MAIN" tests/a.sh; : > "$A/empty-map"
  ( MC_MAIN_RED_SUITE_MAP="$A/empty-map"; run ); RC=$?
  [ "$RC" = 1 ] && [ "$(n "$FXD/log" '^MAIN_RED_SUITE_UNREAD')" = 1 ] && yes "M12 an empty map: go on, one UNREAD line" || no "M12 empty map (rc $RC; log: $(cat "$FXD/log" 2>/dev/null))"

  # ---- W: the gate's after hook. Each case a fresh shell: the real pq_gate, a
  # stub verdict, the fragment sourced. $FXD/verdict is the stub's answer.
  wsetup() {
    unset -f pq_gate_after
    eval "$PQG"
    _pq_gate_verdict() {
      echo "$*" >> "$FXD/orig-calls"
      PQ_VERDICT=$(cat "$FXD/verdict"); PQ_WHY="orig-why"; PQ_MAIN="$MAIN"
      PQ_PATH="$A/pq/${1//\//_}_${2}_${4}_$MAIN"; echo "$PQ_VERDICT"
      return "$(cat "$FXD/orig-rc" 2>/dev/null || echo 0)"
    }
    . "$R/bin/merge-conductor.d/bh-9919-main-red-suite-hold.sh" || return 1
    eval "$(declare -f mc_mrs_hold | sed '1s/^mc_mrs_hold /_w_mrs_real /')"
    mc_mrs_hold() { echo x >> "$FXD/mrs-calls"; _w_mrs_real; }
    P=bh; NUM=41; HEAD="$HD"; RAWLBL=""; SLUG="$HSLUG"; KEY="$SLUG#$NUM"; URL="https://github.com/$SLUG/pull/$NUM"
  }
  gate() { OUT=$(pq_gate "$SLUG" "$NUM" "$URL" "${1:-$HD}" base); }
  # W1 — proceed, red in reach: hold.
  ( reset; red "$MAIN" tests/a.sh; echo proceed > "$FXD/verdict"; wsetup || exit 1
    pq_gate "$SLUG" "$NUM" "$URL" "$HD" base > "$FXD/out"; RC=$?
    [ "$(cat "$FXD/out")" = hold ] && [ "$PQ_VERDICT" = hold ] && [ "$RC" = 0 ] \
      && [[ "$PQ_WHY" == "main-red-suite: held: tests/a.sh red on main ${MAIN:0:12};"* ]] \
      && [ "$(n "$FXD/log" '^MAIN_RED_SUITE_HOLD')" = 1 ] \
      || { echo "FAIL: main-red-suite-hold: W1 (out '$(cat "$FXD/out")' verdict $PQ_VERDICT rc $RC why '$PQ_WHY')"; exit 1; }
    echo "ok: W1 proceed + red suite in reach: the wrapper answers hold, why main-red-suite" ); F=$((F + $?))
  # W2 — every other answer passes through, mc_mrs_hold never asked.
  for v in hold rebase defer red; do
    ( reset; red "$MAIN" tests/a.sh; echo "$v" > "$FXD/verdict"; wsetup || exit 1
      pq_gate "$SLUG" "$NUM" "$URL" "$HD" base > "$FXD/out"
      [ "$(cat "$FXD/out")" = "$v" ] && [ "$PQ_VERDICT" = "$v" ] && [ "$PQ_WHY" = orig-why ] && [ "$(n "$FXD/mrs-calls")" = 0 ] \
        && [ "$(n "$FXD/orig-calls")" = 1 ] \
        || { echo "FAIL: main-red-suite-hold: W2 $v (out '$(cat "$FXD/out")' why '$PQ_WHY' mrs $(n "$FXD/mrs-calls"))"; exit 1; }
      echo "ok: W2 $v passes through, mc_mrs_hold not called" ); F=$((F + $?))
  done
  # W3 — near misses: the HEAD global is another head; SLUG unset.
  ( reset; red "$MAIN" tests/a.sh; echo proceed > "$FXD/verdict"; wsetup || exit 1
    HEAD="$HD2"; pq_gate "$SLUG" "$NUM" "$URL" "$HD" base > "$FXD/out"
    [ "$(cat "$FXD/out")" = proceed ] && [ "$PQ_VERDICT" = proceed ] && [ "$(n "$FXD/log")" = 0 ] \
      || { echo "FAIL: main-red-suite-hold: W3 HEAD global differs (out '$(cat "$FXD/out")')"; exit 1; }
    HEAD="$HD"; S0="$SLUG"; unset SLUG; pq_gate "$S0" "$NUM" "$URL" "$HD" base > "$FXD/out"
    [ "$(cat "$FXD/out")" = proceed ] && [ "$PQ_VERDICT" = proceed ] && [ "$(n "$FXD/log")" = 0 ] \
      || { echo "FAIL: main-red-suite-hold: W3 SLUG unset (out '$(cat "$FXD/out")')"; exit 1; }
    # SLUG global is the harness repo, but the gate was asked for another repo.
    SLUG="$HSLUG"; pq_gate example-org/demo-os "$NUM" "$URL" "$HD" base > "$FXD/out"
    [ "$(cat "$FXD/out")" = proceed ] && [ "$PQ_VERDICT" = proceed ] && [ "$(n "$FXD/mrs-calls")" = 0 ] \
      || { echo "FAIL: main-red-suite-hold: W3 SLUG global not arg 1 (out '$(cat "$FXD/out")')"; exit 1; }
    echo "ok: W3 a HEAD global of another head, no SLUG, or a SLUG global of another repo: proceed passes through" ); F=$((F + $?))
  # W4 — sourced twice: no double wrap.
  ( reset; echo proceed > "$FXD/verdict"; wsetup || exit 1
    . "$R/bin/merge-conductor.d/bh-9919-main-red-suite-hold.sh" || exit 1
    # A double wrap makes the original call itself: FUNCNEST turns that into a FAIL line, not a hang.
    ( FUNCNEST=50; pq_gate "$SLUG" "$NUM" "$URL" "$HD" base && pq_gate "$SLUG" "$NUM" "$URL" "$HD" base ) >/dev/null 2>&1; GRC=$?
    [ "$GRC" = 0 ] && [ "$(n "$FXD/orig-calls")" = 2 ] \
      || { echo "FAIL: main-red-suite-hold: W4 sourced twice: gate rc $GRC, orig calls $(n "$FXD/orig-calls") for 2 gate calls"; exit 1; }
    echo "ok: W4 sourced twice: one call of the original a gate call" ); F=$((F + $?))
  # W5 — the requeue path: ec_requeue_gate (the real lib) asks the wrapper.
  ( reset; red "$MAIN" tests/a.sh; echo proceed > "$FXD/verdict"; wsetup || exit 1
    # shellcheck source=bin/lib/mc-eject-cause.sh
    . "$R/bin/lib/mc-eject-cause.sh" || exit 1
    pq_cache_get() { :; }
    ec_requeue_gate "$SLUG" "$NUM" "$URL" "$HD" base 1; RC=$?
    [ "$RC" = 1 ] && [ "$EC_PQ_WORD" = wait ] && [[ "$EC_PQ_WHY" == *"main-red-suite: held: tests/a.sh"* ]] \
      || { echo "FAIL: main-red-suite-hold: W5 (rc $RC word $EC_PQ_WORD why '$EC_PQ_WHY')"; exit 1; }
    echo "ok: W5 an ejected-head requeue waits on a suite red on main" ); F=$((F + $?))
  # W6 — the original's rc is kept, on a hold and on a pass-through.
  ( reset; red "$MAIN" tests/a.sh; echo proceed > "$FXD/verdict"; echo 3 > "$FXD/orig-rc"; wsetup || exit 1
    pq_gate "$SLUG" "$NUM" "$URL" "$HD" base >/dev/null; RC=$?
    [ "$RC" = 3 ] && [ "$PQ_VERDICT" = hold ] || { echo "FAIL: main-red-suite-hold: W6 hold rc $RC verdict $PQ_VERDICT"; exit 1; }
    echo 0 > "$FXD/orig-rc"; pq_gate "$SLUG" "$NUM" "$URL" "$HD" base >/dev/null; RC=$?
    [ "$RC" = 0 ] || { echo "FAIL: main-red-suite-hold: W6 rc $RC"; exit 1; }
    echo "ok: W6 the wrapper returns the original's rc" ); F=$((F + $?))

  echo "part A: $F failed"
  exit "$F"
)
PA=$?; FAIL=$((FAIL + PA))

# ============================================================================
# Part B — the WHOLE bin/merge-conductor.sh, the BH-6924 fixture, the slug is
# HARNESS_REPO. A green pre-queue verdict on the current head lets the gate
# proceed; the main-red suite hold is what stops the enqueue.
# ============================================================================
# shellcheck source=tests/lib/gh-list-bridge.sh
. "$DIR/tests/lib/gh-list-bridge.sh" || exit 1
# shellcheck source=tests/lib/verdict-fixture.sh
. "$DIR/tests/lib/verdict-fixture.sh" || exit 1
vpf_export || exit 1
NOW=$(date +%s)
SLUG=example-org/demo-harness
U="https://github.com/$SLUG/pull"
NUM=41
export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.email t@example.com
git config --global user.name  t
git config --global init.defaultBranch main
git config --global commit.gpgsign false
S="$T/seed"; git init -q "$S"
printf 'one\n' > "$S/x.txt"; git -C "$S" add -A; git -C "$S" commit -qm A; MA=$(git -C "$S" rev-parse HEAD)
echo y > "$S/y.txt"; git -C "$S" add -A; git -C "$S" commit -qm head; HNEW=$(git -C "$S" rev-parse HEAD)

export HARNESS="$T/h"
mkdir -p "$T/h/bin/lib" "$T/h/logs" "$T/h/state" "$T/h/flags" "$T/h/locks" "$T/h/builds" \
         "$T/h/env" "$T/h/tmp" "$T/fakebin" "$T/repos" "$T/h/tests"
cat > "$T/h/bin/lib/ticket-ownership.sh" <<EOF
to_lane_hold() { return 1; }
to_lane_lead_fence() { TO_LEAD_CLEARED=0; return 1; }
to_lead_merge_hold() { return 1; }
EOF
cat > "$T/h/bin/lib/block-gate.sh" <<EOF
bg_enforce() { return 0; }
bg_scan_read() { return 0; }
bg_scan() { return 0; }
bg_why() { echo "BLOCK by operator"; }
bg_reason() { echo "BLOCK by operator"; }
bg_refuse() { return 0; }
EOF
: > "$T/h/bin/lib/pr-snapshot.sh"
scratch_install_closure bin/merge-conductor.sh "$T/h" >/dev/null || exit 1
scratch_install_closure bin/jobs-client.sh "$T/h" >/dev/null || exit 1
scratch_install_closure bin/test-impact.sh "$T/h" >/dev/null || exit 1
install_frag() { ( cd "$DIR" && scratch_install_closure bin/merge-conductor.d/bh-9919-main-red-suite-hold.sh "$T/h" >/dev/null ); }
install_frag || bad "setup: cannot install the fragment"
scratch_rm "$T/h/bin/lib/gh-limit-logger.sh"
cp "$DIR/bin/fleet-conf.sh" "$T/h/bin/" || exit 1
cp "$DIR/tests/lib/rest-emit.sh" "$T/fakebin/restpr" && chmod +x "$T/fakebin/restpr" || exit 1
for s in agent-call beat deploy-request pre-arm-guards codegraph-ensure; do printf '#!/bin/bash\nexit 0\n' > "$T/h/bin/$s.sh"; chmod +x "$T/h/bin/$s.sh"; done
printf '#!/bin/bash\necho "[lane-alert] $*" >> "%s/h/logs/ALERTS.log"\n' "$T" > "$T/h/bin/lane-alert.sh"; chmod +x "$T/h/bin/lane-alert.sh"
printf 'harness %s - - 2 box-h\n' "$SLUG" > "$T/h/fleet.conf"; export FLEET_CONF="$T/h/fleet.conf"
: > "$T/h/env/global.env"
for s in a other; do printf '#!/bin/bash\nexit 0\n' > "$T/h/tests/$s.sh"; done
printf 'tests/a.sh\tbin/\ntests/other.sh\tdocs/\n' > "$T/map"
REC="$T/h/builds/pool-harness-BH-20-202610050001"; mkdir -p "$REC"
MGFY_YML=$(printf 'queue_rules:\n  - name: default\n    merge_method: squash\n' | base64 | tr -d '\n')
MCD="$T/h/state/merge-conductor"
BDB="$T/h/state/selection-gate/baseline"

cat > "$T/fakebin/gh" <<EOF
#!/bin/bash
N=$NUM; HD=\$(cat "$T/head"); MN=\$(cat "$T/main")
printf '%s\n' "\$*" >> "$T/gh-all.log"
case "\$*" in
  *"auth token"*) echo faketoken-fixture ;;
  *"api rate_limit"*) echo '{"resources":{"core":{"remaining":5000,"limit":5000,"reset":2000000000},"graphql":{"remaining":5000,"limit":5000,"reset":2000000000}}}' ;;
  "workflow run prequeue-gate.yml"*) printf '%s\n' "\$*" >> "$T/dispatch.txt"; exit 0 ;;
  *"api -i -X GET repos/$SLUG/actions/workflows/prequeue-gate.yml/runs?"*) restpr --raw 200 '{"workflow_runs":[]}' ;;
  *"api -i -X GET repos/$SLUG/actions/workflows/prequeue-gate.yml"|*"api -i -X GET repos/$SLUG/actions/workflows/prequeue-gate.yml "*)
    restpr --raw 200 '{"id":5,"path":".github/workflows/prequeue-gate.yml"}' ;;
  *"api -i -X GET repos/$SLUG/commits/main"|*"api -i -X GET repos/$SLUG/commits/main "*) restpr --raw 200 "{\"sha\":\"\$MN\"}" ;;
  *"api -i -X GET repos/$SLUG/compare/"*) restpr --raw 200 '{"status":"ahead","ahead_by":1}' ;;
  *"api -i -X GET repos/$SLUG/rulesets"*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/$SLUG/contents/.mergify.yml"*) restpr --raw 200 '{"content":"$MGFY_YML"}' ;;
  *"actions/runs?head_sha="*) restpr --raw 200 '{"workflow_runs":[{"id":1,"name":"CI","status":"completed","conclusion":"success","run_started_at":"2026-10-05T01:00:00Z"}]}' ;;
  *"check-runs?check_name="*) restpr --raw 200 '{"check_runs":[{"name":"Build + Unit tests","status":"completed","conclusion":"success","started_at":"2026-10-05T01:00:00Z"}]}' ;;
  *"api -i -X GET repos/"*"/commits/"*"/check-runs"*) restpr --raw 200 '{"total_count":1,"check_runs":[{"name":"Build + Unit tests","status":"completed","conclusion":"success","started_at":"2026-10-05T01:00:00Z"}]}' ;;
  *"api -i -X POST repos/$SLUG/issues/\$N/comments -f body=@mergifyio"*) printf '%s\n' "\$*" >> "$T/c-enq.txt"; restpr --raw 201 '{"id":901}' ;;
  *"/issues/"*"/labels"*) printf '%s\n' "\$*" >> "$T/c-enq.txt" ;;
  *"api -X POST repos/"*"/issues/"*"/comments"*) case "\$*" in *mergifyio*) printf '%s\n' "\$*" >> "$T/c-enq.txt" ;; esac ;;
  *"pr merge"*) printf '%s\n' "\$*" >> "$T/c-enq.txt"; exit 0 ;;
  *"/pulls/"*"/merge"|*"/pulls/"*"/merge "*) printf '%s\n' "\$*" >> "$T/c-enq.txt"; restpr --raw 200 '{"merged":true}' ;;
  *"api -i -X POST repos/"*"/issues/"*"/comments"*) restpr --raw 201 '{"id":1}' ;;
  *"api -i -X GET repos/"*"/issues/"*"/comments"*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/"*"/pulls -f state="*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/$SLUG/pulls/\$N"*"v3.diff"*) restpr --diff ;;
  *"api -i -X GET repos/"*"/pulls/"*"/files"*) restpr --raw 200 '[{"filename":"bin/x.sh","status":"modified"}]' ;;
  *"api -i -X GET repos/$SLUG/pulls/\$N"*) restpr OPEN "\$HD" ticket/bh-20 main "" MERGEABLE CLEAN operator "" "Closes #20" ;;
  *"api repos/$SLUG -q .id"*) echo 1 ;;
  *"pr list -R $SLUG --state open"*)
    printf '[{"number":%s,"url":"$U/%s","headRefOid":"%s","headRefName":"ticket/bh-20","baseRefName":"main","isDraft":false,"mergeStateStatus":"CLEAN","mergeable":"MERGEABLE","state":"OPEN","isInMergeQueue":false,"labels":[]}]\n' "\$N" "\$N" "\$HD" ;;
  *"pr list"*"--state closed"*) : ;;
esac
exit 0
EOF
chmod +x "$T/fakebin/gh"
cat > "$T/fakebin/curl" <<EOF
#!/bin/bash
URL="\${!#}"; M=GET
while [ \$# -gt 0 ]; do case "\$1" in -X) M="\$2"; shift 2 ;; *) shift ;; esac; done
printf '%s %s\n' "\$M" "\$URL" >> "$T/curl-all.log"
case "\$M \$URL" in
  "PUT "*) printf '{"ok":true}\n200\n' ;;
  "GET "*/api/verdicts\?*) printf '{"standing":null}\n200\n' ;;
  *) printf '{"error":"not found"}\n404\n' ;;
esac
EOF
chmod +x "$T/fakebin/curl"
MCLOG="$T/h/logs/merge-conductor.log"
reset() {
  rm -f "$T/tick.err"; : > "$T/c-enq.txt"; : > "$T/dispatch.txt"
  scratch_rm "$MCD"; scratch_rm "$T/h/state/tier2-autoenqueue.txt"; scratch_rm "$T/h/tmp/conductor"; scratch_rm "$T/h/state/selection-gate"
  rm -f "$T/h/logs/"*.log; mkdir -p "$MCD"; : > "$MCD/pr-state.tsv"
  echo "$HNEW" > "$T/head"; echo "$MA" > "$T/main"
  echo "PR_CREATED $U/$NUM" > "$REC/RESULT"; printf 'findings\nTIER: 2\nVERDICT: APPROVE\n' > "$REC/review.md"
  echo "$HNEW" > "$REC/reviewed-sha"; : > "$REC/pipeline.log"
  touch "$T/h/flags/merge-conductor-actions" "$T/h/flags/merge-conductor-merge"
  # A green pre-queue verdict for (#41, HNEW, main A) that ran tests/other.sh only.
  ( MC_STATE_DIR="$MCD"; . "$T/h/bin/lib/mc-prequeue.sh" >/dev/null 2>&1 || exit 1
    pq_cache_put "$(pq_key "$SLUG" "$NUM" "$HNEW" "$MA")" green "$((NOW - 300))" 555 tests/other.sh ) || bad "fixture: the green verdict"
}
tick() {
  ( cd "$T" && env PATH="$T/fakebin:$PATH" HARNESS="$T/h" HARNESS_SECRET=x JOBS_URL=http://worker.test GH_TOKEN=pat-fixture \
    HARNESS_REPO="$SLUG" HARNESS_TEST_SANDBOX=1 MC_MAIN_RED_SUITE_MAP="$T/map" \
    MC_REPOS="$T/repos" MC_MERGE_BUDGET=5 MC_ENQUEUE_SETTLE=0 MC_MERGE_SETTLE=0 MC_MERGIFY_SETTLE=0 MC_MERGIFY_WAIT_S=0 MC_QUEUE_TTL=0 \
    MC_MAIN_RED_DETECT=0 MC_DETACHED_REBASE=0 PR_DEP_GATE_TICKET=0 "$@" bash "$T/h/bin/merge-conductor.sh" >/dev/null 2>"$T/tick.err" ) \
    || { echo "tick rc=$? stderr:"; tail -5 "$T/tick.err"; }
}
enq()  { grep -c "issues/$NUM/comments\|issues/$NUM/labels\|pulls/$NUM/merge\|pr merge $U/$NUM" "$T/c-enq.txt" 2>/dev/null || true; }
whykind() { awk -F'\t' -v h="$HNEW" '$2==h {print $3}' "$MCD/ready-why/"* 2>/dev/null | tail -1; }
whytext() { awk -F'\t' -v h="$HNEW" '$2==h {print $4}' "$MCD/ready-why/"* 2>/dev/null | tail -1; }
lines() { grep -c "$1" "$MCLOG" 2>/dev/null || true; }
redmain() { mkdir -p "$BDB/$MA"; echo red > "$BDB/$MA/tests_a.sh"; printf 'primed x suites=1\n' > "$BDB/$MA/.primed"; }

# M10 — tests/a.sh red on main A, the PR's bin/x.sh reaches it.
reset; redmain; tick
[ "$(enq)" = 0 ] && ok "M10 held: no enqueue argv" || bad "M10 no enqueue (argv $(cat "$T/c-enq.txt"); log $(tail -5 "$MCLOG"))"
[ "$(whykind)" = prequeue-pending ] && [[ "$(whytext)" == "main-red-suite: held: tests/a.sh red on main ${MA:0:12};"* ]] \
  && ok "M10 ready-why prequeue-pending, why main-red-suite: held: tests/a.sh" || bad "M10 ready-why kind '$(whykind)' why '$(whytext)' (err $(tail -3 "$T/tick.err"))"
[ "$(lines "MAIN_RED_SUITE_HOLD $SLUG#$NUM ${HNEW:0:12} main=${MA:0:12} suites=tests/a.sh")" = 1 ] && ok "M10 one hold line" \
  || bad "M10 one hold line (log: $(grep MAIN_RED "$MCLOG"))"
[ "$(lines "MAIN_RED_SUITE_QUEUE_HELD $SLUG main=${MA:0:12} red=tests/a.sh")" = 1 ] && ok "M10 one queue line" || bad "M10 one queue line"
[ "$(cat "$T/dispatch.txt" | grep -c .)" = 0 ] && ok "M10 no prequeue dispatch" || bad "M10 no dispatch: $(cat "$T/dispatch.txt")"
tick
[ "$(enq)" = 0 ] && [ "$(lines MAIN_RED_SUITE_HOLD)" = 1 ] && [ "$(lines MAIN_RED_SUITE_QUEUE_HELD)" = 1 ] && ok "M10 second tick: still held, no new line" \
  || bad "M10 second tick (enq $(enq); log: $(grep MAIN_RED "$MCLOG"))"

# M10b — the same PR, no red on main: enqueued.
reset; tick
[ "$(enq)" -ge 1 ] && [ "$(lines MAIN_RED_SUITE)" = 0 ] && ok "M10b no red on main: enqueued" || bad "M10b (enq $(enq); why '$(whykind)'; log $(tail -5 "$MCLOG"))"

# RED — the M10 tick with the fragment absent: enqueued.
scratch_rm "$T/h/bin/merge-conductor.d/bh-9919-main-red-suite-hold.sh"
reset; redmain; tick
[ "$(enq)" -ge 1 ] && ok "RED without the fragment the M10 PR is enqueued" || bad "RED without the fragment: enq $(enq)"
install_frag || bad "setup: cannot reinstall the fragment"

# B0 — every conductor curl went to a .test host.
OUT=$(awk '{print $2}' "$T/curl-all.log" 2>/dev/null | grep -vE '^https?://[a-z0-9.-]+\.test(/|$)' || true)
[ -z "$OUT" ] && ok "B0 no curl left the fixture hosts" || bad "B0 a curl left the fixture hosts: $OUT"

echo "merge-conductor-main-red-suite-hold.bh-9919: part B $PASS passed; $FAIL failed in all (part A counted above)"
[ "$FAIL" -eq 0 ]
