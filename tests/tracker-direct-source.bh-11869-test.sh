#!/bin/bash
# tests/tracker-direct-source.bh-11869-test.sh — BH-11869: the GitHub tracker
# adapter works when a script sources it ALONE, as bin/lead-enqueue.sh does.
#
# `_trk_logw` and `_trk_dry` lived in bin/lib/tracker.sh only. Sourced alone,
# the adapter printed "command not found" on every write, and `_trk_dry`
# answered 127, so a dry run (TRK_DRY=1) still wrote the label.
#
#   K1  adapter alone: trk_gh_label_add writes once, rc 0, nothing on stderr
#   K2  the write is logged to TRK_LOG
#   K3  TRK_DRY=1: no write, rc 0, one DRYRUN line
#   K4  a caller's own _trk_logw/_trk_dry, defined first, is kept
#   K5  tracker.sh sourced after the adapter still owns both names, and both
#       copies answer the same
# No network: gh_rest is a recorder.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/tracker-direct-source.bh-11869-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
ADAPTER="$DIR/bin/lib/tracker/github-issues.sh"
[ -f "$ADAPTER" ] || { echo "FAIL: no adapter at $ADAPTER"; exit 1; }

# drive <pre-source snippet> <post-source snippet> [ENV=V...] — a clean shell
# that sources the adapter alone. Writes $T/calls, $T/out, $T/err; rc is the add's.
drive() {
  local pre="$1" post="$2"; shift 2
  rm -f "$T/calls" "$T/out" "$T/err" "$T/trk.log"
  env -u TRK_DRY -u TRK_LOG "$@" T="$T" ADAPTER="$ADAPTER" TRACKER="$DIR/bin/lib/tracker.sh" PRE="$pre" POST="$post" bash -c '
    gh_rest() { printf "%s\n" "$*" >> "$T/calls"; }
    gh_rest_issue_list() { echo "unexpected list" >> "$T/calls"; }
    eval "$PRE"
    . "$ADAPTER" || exit 90
    eval "$POST"
    TRK_SLUG=acme/widgets
    trk_gh_label_add 12 merge-queue
  ' > "$T/out" 2> "$T/err"
}
writes() { if [ -f "$T/calls" ]; then grep -c . "$T/calls"; else echo 0; fi; }

drive "" "" TRK_LOG="$T/trk.log"; rc=$?
[ "$rc" = 0 ] && ok || bad "K1: rc 0, got $rc"
[ "$(writes)" = 1 ] && ok || bad "K1: one write, got $(writes)"
[ "$(cat "$T/calls" 2>/dev/null)" = "POST repos/acme/widgets/issues/12/labels -f labels[]=merge-queue" ] && ok || bad "K1: the label write (got: $(cat "$T/calls" 2>/dev/null))"
[ ! -s "$T/err" ] && ok || bad "K1: nothing on stderr, got: $(cat "$T/err")"
grep -qF 'gh api -X POST repos/acme/widgets/issues/12/labels' "$T/trk.log" 2>/dev/null && ok || bad "K2: the write is logged to TRK_LOG"
[ ! -s "$T/out" ] && ok || bad "K2: a live write prints nothing (got: $(cat "$T/out"))"

drive "" "" TRK_DRY=1; rc=$?
[ "$rc" = 0 ] && ok || bad "K3: rc 0, got $rc"
[ "$(writes)" = 0 ] && ok || bad "K3: a dry run writes nothing, got: $(cat "$T/calls" 2>/dev/null)"
[ "$(grep -c '^DRYRUN gh api -X POST' "$T/out")" = 1 ] && ok || bad "K3: one DRYRUN line (got: $(cat "$T/out"))"
[ ! -s "$T/err" ] && ok || bad "K3: nothing on stderr, got: $(cat "$T/err")"

drive '_trk_logw() { echo "own $1"; }; _trk_dry() { return 0; }' ""
grep -q '^own gh api' "$T/out" && [ "$(writes)" = 0 ] && ok || bad "K4: a definition already there is kept (out: $(cat "$T/out"))"

drive "" '. "$TRACKER" || exit 91' TRK_DRY=1 HARNESS="$DIR"; rc=$?
[ "$rc" = 0 ] && [ "$(writes)" = 0 ] && [ "$(grep -c '^DRYRUN ' "$T/out")" = 1 ] && ok || bad "K5: tracker.sh after the adapter (rc $rc, writes $(writes), out: $(cat "$T/out"), err: $(cat "$T/err"))"

echo "tracker-direct-source.bh-11869-test: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
