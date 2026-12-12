#!/bin/bash
# tests/orphans-callers-c2.bh-11692-test.sh — BH-11692 (C2 of #10666): the
# one-time scripts that `bin/test-impact.sh orphans --callers` reported are
# decided. Two cost backfills moved to bin/oneoff/ with an EXPIRES date;
# three kept tools carry an OPERATOR-TOOL line.
#
#   Z1  the real repo: no caller row for any of the 5 scripts (old or oneoff path)
#   Z2  the 2 backfills: absent (the expiry lane deleted them) or executable
#       with one EXPIRES line in the first 30 lines; the old paths are gone
#   Z3  the 3 kept tools: an OPERATOR-TOOL line of 20+ characters of text
#   Z4  a scratch copy of the 2 oneoff files: the day of expiry is not
#       reported, the day after lists both under --expired
#   Z5  the REAL expiry step (bin/lib/oneoff-expire.sh, dry run, fake gh_rest)
#       on that scratch tree: it would delete exactly the 2 scripts and their
#       2 stem suites; no other suite names `oneoff/cost-`
#   Z6  bin/fast-lints.sh --callers-check --base origin/main on the repo: rc 0
#
# The clock is pinned with TI_TODAY; no case reads the wall clock except Z6,
# whose span check is against the commit date. No network.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/orphans-callers-c2.bh-11692-test.sh
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
TI="$DIR/bin/test-impact.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
command -v python3 >/dev/null 2>&1 || { echo "SKIP: python3 missing"; exit 0; }

ONEOFF="bin/oneoff/cost-reprice-backfill.sh bin/oneoff/cost-rows-acct-backfill.sh"
OLD="bin/cost-reprice-backfill.sh bin/cost-rows-acct-backfill.sh"
KEPT="bin/pool-never-wait-seed.sh bin/machine-enroll.sh bin/lifecycle-stale-close.sh"
EXP=2027-01-08
SELF=$(basename "$0")

# ── Z1 ───────────────────────────────────────────────────────────────────────
OUT=$(TI_TODAY=2026-12-11 bash "$TI" --root "$DIR" orphans --callers 2>"$T/z1.err"); RC=$?
if [ "$RC" != 0 ]; then
  bad "Z1 orphans --callers rc=$RC: $(head -3 "$T/z1.err")"
else
  hit=""
  for f in $ONEOFF $OLD $KEPT; do grep -q "^$f	" <<<"$OUT" && hit="$hit $f"; done
  [ -z "$hit" ] && ok "Z1 orphans --callers (TI_TODAY=2026-12-11) reports none of the 5 scripts" || bad "Z1 still reported:$hit"
fi

# ── Z2 ───────────────────────────────────────────────────────────────────────
for f in $OLD; do
  [ -e "$DIR/$f" ] && bad "Z2 $f still exists at the old path" || ok "Z2 $f is gone from bin/"
done
PRESENT=""
for f in $ONEOFF; do
  if [ ! -e "$DIR/$f" ]; then ok "Z2 $f absent (the expiry lane deleted it)"; continue; fi
  PRESENT="$PRESENT $f"
  n=$(head -30 "$DIR/$f" | grep -cE '^# EXPIRES: [0-9]{4}-[0-9]{2}-[0-9]{2}$')
  [ -x "$DIR/$f" ] && [ "$n" = 1 ] && ok "Z2 $f is executable with one EXPIRES line" \
    || bad "Z2 $f: exec=$([ -x "$DIR/$f" ] && echo y || echo n) EXPIRES lines=$n"
done

# ── Z3 ───────────────────────────────────────────────────────────────────────
for f in $KEPT; do
  txt=$(head -30 "$DIR/$f" | sed -n 's/^# OPERATOR-TOOL:[[:space:]]*//p' | head -1)
  [ "${#txt}" -ge 20 ] && ok "Z3 $f carries OPERATOR-TOOL (${#txt} chars)" || bad "Z3 $f OPERATOR-TOOL text '$txt'"
done

# ── Z4 ───────────────────────────────────────────────────────────────────────
S="$T/s"
mkdir -p "$S/bin/oneoff" "$S/tests"
if [ -z "$PRESENT" ]; then
  ok "Z4/Z5 skipped: both oneoff scripts are already deleted"
else
  for f in $PRESENT; do cp -p "$DIR/$f" "$S/$f"; done
  OUT=$(TI_TODAY=$EXP bash "$TI" --root "$S" orphans --callers 2>"$T/z4.err"); RC=$?
  [ "$RC" = 0 ] && ! grep -q '^bin/oneoff/' <<<"$OUT" && ok "Z4 TI_TODAY=$EXP (the day of expiry): no oneoff row" \
    || bad "Z4 day-of rc=$RC out=$OUT err=$(head -3 "$T/z4.err")"
  OUT=$(TI_TODAY=2027-01-09 bash "$TI" --root "$S" orphans --callers --expired 2>"$T/z4.err"); RC=$?
  want=$(for f in $PRESENT; do printf '%s\texpired:%s\n' "$f" "$EXP"; done | LC_ALL=C sort)
  [ "$RC" = 0 ] && [ "$OUT" = "$want" ] && ok "Z4 TI_TODAY=2027-01-09: --expired lists exactly the oneoff scripts" \
    || bad "Z4 day-after rc=$RC out=[$OUT] want=[$want]"

  # ── Z5 ─────────────────────────────────────────────────────────────────────
  ( cd "$DIR" && scratch_install_closure bin/test-impact.sh "$S" ) >/dev/null || bad "Z5 setup: test-impact closure"
  cp "$DIR/bin/lib/orphans-callers.py" "$S/bin/lib/" || bad "Z5 setup: module"
  # The step's suite search looks at tests/<stem>.* and tests/<stem>-*; copy
  # exactly that candidate set from the repo.
  for f in $PRESENT; do
    stem=$(basename "$f" .sh)
    ( cd "$DIR" && find tests -type f \( -name "$stem.*" -o -name "$stem-*" \) ) | while IFS= read -r s; do cp -p "$DIR/$s" "$S/$s"; done
  done
  gh_rest() { printf 'GH %s\n' "$*" >> "$T/gh.log"; echo '[]'; }
  : > "$T/gh.log"
  ( . "$DIR/bin/lib/oneoff-expire.sh" && TI_TODAY=2027-01-09 oneoff_expire_run example-org/cromford "$S" 1 ) 2>"$T/z5.err"
  got=$(sed -n 's/^would: open .* deleting: //p' "$T/z5.err" | tr ' ' '\n' | grep . | LC_ALL=C sort)
  want=$(for f in $PRESENT; do
    printf '%s\n' "$f"
    case "$f" in
      */cost-reprice-backfill.sh) echo tests/cost-reprice-backfill.bh-3984-test.sh ;;
      */cost-rows-acct-backfill.sh) echo tests/cost-rows-acct-backfill.bh-11692-test.sh ;;
    esac
  done | LC_ALL=C sort)
  [ "$got" = "$want" ] && ok "Z5 the expiry step would delete the oneoff scripts and their stem suites, nothing else" \
    || bad "Z5 got=[$got] want=[$want] err=$(cat "$T/z5.err")"
  [ "$(grep -c '^GH POST' "$T/gh.log")" = 0 ] && ok "Z5 dry run: no POST" || bad "Z5 POST in dry run: $(cat "$T/gh.log")"
fi
others=$(cd "$DIR" && grep -rlF 'oneoff/cost-' tests 2>/dev/null | grep -vxF "tests/$SELF" \
  | grep -vxF tests/cost-reprice-backfill.bh-3984-test.sh | grep -vxF tests/cost-rows-acct-backfill.bh-11692-test.sh)
[ -z "$others" ] && ok "Z5 no other suite names oneoff/cost- (none goes red after the expiry PR)" || bad "Z5 shared suites name it: $others"
case "$SELF" in cost-reprice-backfill*|cost-rows-acct-backfill*) bad "Z5 this suite starts with a oneoff stem" ;;
  *) ok "Z5 this suite does not start with a oneoff stem" ;; esac

# ── Z6 ───────────────────────────────────────────────────────────────────────
if ! git -C "$DIR" rev-parse --verify -q origin/main >/dev/null 2>&1; then
  echo "  skip Z6: origin/main does not resolve in $DIR (not a git checkout or no remote ref)"
else
  OUT=$(HARNESS="$T/z6h" bash "$DIR/bin/fast-lints.sh" --callers-check --base origin/main 2>"$T/z6.err"); RC=$?
  [ "$RC" = 0 ] && ok "Z6 fast-lints --callers-check --base origin/main: rc 0" \
    || bad "Z6 rc=$RC out=$OUT err=$(head -12 "$T/z6.err")"
fi

echo "orphans-callers-c2.bh-11692: $PASS pass, $FAIL fail"; [ "$FAIL" -eq 0 ]
