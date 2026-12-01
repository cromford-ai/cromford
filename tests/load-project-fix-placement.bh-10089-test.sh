#!/bin/bash
# tests/load-project-fix-placement.bh-10089-test.sh — BH-10089 (T4):
# bin/load-project.sh --fly writes lane_placement.blocked-resolver-fix.<p>=fly
# through bin/jobs-client.sh when the row is absent, so a new pool project's
# fix rounds run on the Fly pool. It never overwrites an operator value, and
# without --fly it reads and writes nothing.
#
#   L1  --fly, row absent: ONE setting-set of the row to fly
#   L2  --fly, row box: no setting-set, the `kept` line
#   L3  no --fly: no setting-get and no setting-set of the row
#   L4  --fly, the setting-set fails: rc 0, ONE WARN line, the queue line still
#       committed; a setting-get outage: the same WARN, no write
#
# gh, git's network verbs and bin/jobs-client.sh are stubs; the checkout is a
# scratch git repo. Nothing leaves the machine.
#   HARNESS_TEST_SANDBOX=1 bash tests/load-project-fix-placement.bh-10089-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/gh-rest-stub.bh-10688.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: got '$2' want '$3'"; fi; }

REAL_GIT=$(command -v git); export REAL_GIT
mkdir -p "$T/stub"
ghfake_install "$T/stub/gh" --then-rc 0
ghfake_route "$T/stub/gh" '*defaultBranchRef.name*' --out main
ghfake_route "$T/stub/gh" '"repo view"*' --out '{}'
ghfake_route "$T/stub/gh" '*' --out '[]'
cat > "$T/stub/git" <<'STUB'
#!/bin/bash
case "$1" in
  pull|push|fetch) exit 0 ;;
  rev-parse) case "$*" in *origin/*) exec "$REAL_GIT" rev-parse HEAD ;; esac ;;
esac
exec "$REAL_GIT" "$@"
STUB
chmod +x "$T/stub/gh" "$T/stub/git"

# The jobs-client stub: records every verb call (LP_CALLS). setting-get answers
# from LP_ROWVAL (absent file = rc 2, LP_GETFAIL = rc 1); setting-set fails
# when LP_SETFAIL exists. Sourced, it answers setting_get rc 2.
JC_STUB='#!/bin/bash
setting_get() { return 2; }
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  printf "%s\t%s\t%s\n" "${1:-}" "${2:-}" "${3:-}" >> "$LP_CALLS"
  case "${1:-}" in
    setting-get)
      [ -e "$LP_GETFAIL" ] && exit 1
      [ -e "$LP_ROWVAL" ] || { echo; exit 2; }
      cat "$LP_ROWVAL"; echo; exit 0 ;;
    setting-set)
      [ -e "$LP_SETFAIL" ] && exit 1
      exit 0 ;;
  esac
  exit 1
fi'

mkrepo() { # mkrepo <dir> — a scratch cromford checkout
  local R="$1" s
  mkdir -p "$R/prompts" "$R/fly"
  for s in bin/load-project.sh bin/fleet-conf.sh bin/box-for.sh; do
    ( cd "$DIR" && scratch_install_closure "$s" "$R" ) >/dev/null || return 1
  done
  printf '%s\n' "$JC_STUB" > "$R/bin/jobs-client.sh"; chmod +x "$R/bin/jobs-client.sh"
  cp "$DIR/prompts/TEMPLATE-GH.md" "$R/prompts/TEMPLATE-GH.md"
  grep -E '^[[:space:]]*(#|$)' "$DIR/fly/onboard-queue.conf" > "$R/fly/onboard-queue.conf"
  printf 'alpha  Acme/alpha  -  -  2  box-small\n' > "$R/fleet.conf"
  (
    cd "$R" || exit 1
    "$REAL_GIT" init -q .
    "$REAL_GIT" config user.email t@t
    "$REAL_GIT" config user.name t
    "$REAL_GIT" add -A
    "$REAL_GIT" commit -qm base
  ) >/dev/null 2>&1
}
# load <repo> <name> <args...> — the real loader; rc in RC, calls in $T/<name>.calls
load() {
  local R="$1" n="$2"; shift 2
  : > "$T/$n.calls"
  RC=0
  ( cd "$R" && env -u REGISTRY_SOURCE PATH="$T/stub:$PATH" HARNESS="$R" LP_CALLS="$T/$n.calls" \
      LP_ROWVAL="$T/$n.rowval" LP_GETFAIL="$T/$n.getfail" LP_SETFAIL="$T/$n.setfail" \
      bash bin/load-project.sh "$@" ) > "$T/$n.out" 2>&1 || RC=$?
}
ROW=lane_placement.blocked-resolver-fix.newp
calls() { grep -c "^$2	$ROW" "$T/$1.calls" 2>/dev/null || true; }

# ---- L1 --fly, no row: the row is written ------------------------------------------
mkrepo "$T/l1" || { echo "FAIL: scratch checkout"; exit 1; }
load "$T/l1" l1 Acme/newp --box box-small --no-bootstrap --fly
eq "L1 rc" "$RC" 0
[ "$RC" = 0 ] || cat "$T/l1.out"
eq "L1 THE POINT: one write of the row to fly" "$(grep -c "^setting-set	$ROW	fly$" "$T/l1.calls")" 1
grep -q "^settings: $ROW=fly$" "$T/l1.out" && ok || bad "L1 the settings line: $(cat "$T/l1.out")"

# ---- L2 --fly, an operator row: kept ----------------------------------------------
mkrepo "$T/l2" || { echo "FAIL: scratch checkout"; exit 1; }
printf 'box' > "$T/l2.rowval"
load "$T/l2" l2 Acme/newp --box box-small --no-bootstrap --fly
eq "L2 rc" "$RC" 0
eq "L2 one read" "$(calls l2 setting-get)" 1
eq "L2 no write over an operator value" "$(calls l2 setting-set)" 0
grep -q "^settings: $ROW kept ('box')$" "$T/l2.out" && ok || bad "L2 the kept line: $(cat "$T/l2.out")"

# ---- L3 no --fly: nothing ----------------------------------------------------------
mkrepo "$T/l3" || { echo "FAIL: scratch checkout"; exit 1; }
load "$T/l3" l3 Acme/newp --box box-small --no-bootstrap
eq "L3 rc" "$RC" 0
eq "L3 no read" "$(calls l3 setting-get)" 0
eq "L3 no write" "$(calls l3 setting-set)" 0

# ---- L4 a failed write, a failed read: a WARN, the onboarding goes on --------------
mkrepo "$T/l4" || { echo "FAIL: scratch checkout"; exit 1; }
touch "$T/l4.setfail"
load "$T/l4" l4 Acme/newp --box box-small --no-bootstrap --fly
eq "L4 rc 0 after a failed write" "$RC" 0
eq "L4 one WARN line" "$(grep -c "^WARN: could not write $ROW" "$T/l4.out")" 1
"$REAL_GIT" -C "$T/l4" show HEAD:fly/onboard-queue.conf 2>/dev/null | grep -q '^newp ' && ok || bad "L4 the queue line is still committed"
mkrepo "$T/l4b" || { echo "FAIL: scratch checkout"; exit 1; }
touch "$T/l4b.getfail"
load "$T/l4b" l4b Acme/newp --box box-small --no-bootstrap --fly
eq "L4b rc 0 after a read outage" "$RC" 0
eq "L4b a read outage writes nothing (never read as no row)" "$(calls l4b setting-set)" 0
eq "L4b one WARN line" "$(grep -c "^WARN: could not write $ROW" "$T/l4b.out")" 1

echo "load-project-fix-placement.bh-10089: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
