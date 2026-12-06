#!/bin/bash
# tests/br-replay-drained-dirs.bh-11438-test.sh — BH-11438: pins the DIRS
# fixture helper of tests/br-replay-drained.bh-9467-test.sh.
#
# WHY. The old DIRS touched a mark file, wrote the RESULT files, and aged only
# the files that `find -newer mark` returned. The kernel stamps mtimes from a
# coarse clock, so a RESULT written in the same tick as the mark is not newer.
# That file kept its fresh mtime, and the replay suite's setup counted 389 old
# RESULTs instead of 390. The suite went red by chance and was quarantined.
#
# WHAT IS DRIVEN. The real DIRS, extracted from the replay suite and eval'd.
#   D0  DIRS exists in the suite (absent-symbol guard)
#   D1  50 calls of `DIRS 1 3 <20 d>`: every RESULT of every call is aged
#   D2  `DIRS 1 3 <20 d>` then `DIRS 4 5 <2 d>`: 3 old and 2 young RESULTs;
#       the second call does not re-age the files of the first call
#
# BRD_SUITE is a test path override (default: the replay suite in this repo),
# so a red-first check can point at an old copy of the suite. It is not a knob.
# Run from anywhere: tests/br-replay-drained-dirs.bh-11438-test.sh (exit 0 = pass)
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

# ONE clock read for the file (bin/test-determinism-lint.sh).
NOW=$(date -u +%s)
DAY=86400
H="$T/h"

SUITE="${BRD_SUITE:-$DIR/tests/br-replay-drained.bh-9467-test.sh}"
SRC=$(sed -n '/^DIRS() {/,/^}/p' "$SUITE" 2>/dev/null)
if [ -z "$SRC" ]; then
  bad "D0: DIRS not found in $SUITE"
  echo "br-replay-drained-dirs.bh-11438: $PASS passed, $FAIL failed"; exit 1
fi
ok
eval "$SRC"

# FRESH — an empty builds/ dir for one call set.
FRESH() { scratch_rm "$H/builds" || exit 1; mkdir -p "$H/builds"; }
# OLDN <minutes> — RESULTs under builds/ older than <minutes>.
OLDN() { find "$H/builds" -mindepth 2 -maxdepth 2 -name RESULT -mmin +"$1" | wc -l; }
# YOUNGN <minutes> — RESULTs under builds/ younger than <minutes>.
YOUNGN() { find "$H/builds" -mindepth 2 -maxdepth 2 -name RESULT -mmin -"$1" | wc -l; }

# D1: 50 calls; 20 d = 28800 min, so each RESULT must be older than 14 d (20160 min).
miss=0
for i in $(seq 1 50); do
  FRESH
  DIRS 1 3 $((20 * DAY))
  n=$(OLDN 20160)
  [ "$n" -eq 3 ] || { miss=$((miss + 1)); echo "  D1 call $i: $n of 3 RESULTs aged"; }
done
[ "$miss" -eq 0 ] && ok || bad "D1: DIRS left RESULTs un-aged in $miss of 50 calls"

# D2: two calls with different ages keep their own ages.
FRESH
DIRS 1 3 $((20 * DAY))
DIRS 4 5 $((2 * DAY))
old=$(OLDN 20160); young=$(YOUNGN 4320)
[ "$old" -eq 3 ] && [ "$young" -eq 2 ] && ok \
  || bad "D2: want 3 RESULTs older than 14 d and 2 younger than 3 d, got $old and $young"

echo "br-replay-drained-dirs.bh-11438: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
