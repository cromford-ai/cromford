#!/bin/bash
# tests/scratch-closure-std.bh-10695-test.sh — BH-10695 (#10664 wave 1):
# scratch_install_closure (tests/lib/scratch.sh) installs bin/lib/std/*.sh into
# every closure, so a suite needs no hand-written lib list for the std libs.
#
#   S1  a synthetic lane that sources "${HARNESS:-${H:-}}/bin/lib/std/log.sh":
#       one helper call, then the lane runs and prints its STAMP line
#   S2  a lane that sources no std file still gets every bin/lib/std/*.sh
#   S3  a stub std/log.sh written to dest first is kept and not printed; a repo
#       with no bin/lib/std installs nothing extra
#   S4  the real repo: any closure carries every bin/lib/std/*.sh of the tree
# Run from anywhere: tests/scratch-closure-std.bh-10695-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
has() { grep -qxF "$2" <<< "$1"; }   # <list> <line>

# A synthetic repo whose std dir is the real one, copied by the helper itself:
# installing the real std closure into the repo is the same call the suites use.
mkrepo() { # mkrepo <name> [with-std]
  scratch_rm "$T/$1" || return 1
  mkdir -p "$T/$1/bin/lib"
  [ "${2:-}" = with-std ] || return 0
  scratch_install_closure bin/lib/std/log.sh "$T/$1" >/dev/null
}

# --- S1 a lane that sources std/log.sh --------------------------------------------
mkrepo r1 with-std || bad "S1 mkrepo"
cat > "$T/r1/bin/lane.sh" <<'EOF'
#!/bin/bash
H="${HARNESS:-${H:-}}"
. "$H/bin/lib/std/log.sh" || exit 1
echo "lane $(STAMP | cut -c1-4)"
EOF
out=$(SCRATCH_CLOSURE_REPO="$T/r1" scratch_install_closure bin/lane.sh "$T/d1"); rc=$?
[ "$rc" = 0 ] && ok || bad "S1 install rc=$rc"
for f in "$DIR"/bin/lib/std/*.sh; do
  r="bin/lib/std/${f##*/}"
  [ -f "$T/d1/$r" ] && ok || bad "S1 dest lacks $r"
  has "$out" "$r" && ok || bad "S1 stdout does not name $r"
done
o=$(env -i H="$T/d1" /bin/bash "$T/d1/bin/lane.sh" 2>&1); rc=$?
[ "$rc" = 0 ] && [[ $o =~ ^lane\ [0-9]{4}$ ]] && ok || bad "S1 lane rc=$rc out=[$o]"

# --- S2 a lane with no std source still gets std --------------------------------------
mkrepo r2 with-std || bad "S2 mkrepo"
printf '#!/bin/bash\necho plain\n' > "$T/r2/bin/plain.sh"
L=$(SCRATCH_CLOSURE_REPO="$T/r2" scratch_closure_list bin/plain.sh)
[ "$L" = bin/plain.sh ] && ok || bad "S2 scratch_closure_list changed: [$L]"
out=$(SCRATCH_CLOSURE_REPO="$T/r2" scratch_install_closure bin/plain.sh "$T/d2"); rc=$?
[ "$rc" = 0 ] && ok || bad "S2 install rc=$rc"
for f in log int knob tmp; do
  [ -f "$T/d2/bin/lib/std/$f.sh" ] && ok || bad "S2 dest lacks bin/lib/std/$f.sh"
done

# --- S3 a stub is kept; no std dir installs nothing extra ------------------------------
mkdir -p "$T/d3/bin/lib/std"
echo 'STAMP() { echo STUB; }' > "$T/d3/bin/lib/std/log.sh"
out=$(SCRATCH_CLOSURE_REPO="$T/r2" scratch_install_closure bin/plain.sh "$T/d3"); rc=$?
[ "$rc" = 0 ] && ok || bad "S3 install rc=$rc"
[ "$(cat "$T/d3/bin/lib/std/log.sh")" = 'STAMP() { echo STUB; }' ] && ok || bad "S3 the stub was overwritten"
has "$out" bin/lib/std/log.sh && bad "S3 the kept stub is printed as copied" || ok
has "$out" bin/lib/std/int.sh && ok || bad "S3 bin/lib/std/int.sh not copied next to the stub"
mkrepo r3 || bad "S3 mkrepo"
printf '#!/bin/bash\necho plain\n' > "$T/r3/bin/plain.sh"
out=$(SCRATCH_CLOSURE_REPO="$T/r3" scratch_install_closure bin/plain.sh "$T/d3b"); rc=$?
[ "$rc" = 0 ] && [ "$out" = bin/plain.sh ] && ok || bad "S3 no std dir: rc=$rc out=[$out]"
[ ! -e "$T/d3b/bin/lib/std" ] && ok || bad "S3 no std dir: dest has bin/lib/std"

# --- S4 the real tree ------------------------------------------------------------------
out=$(scratch_install_closure bin/std-codemod.sh "$T/d4"); rc=$?
[ "$rc" = 0 ] && ok || bad "S4 install rc=$rc"
n=0
for f in "$DIR"/bin/lib/std/*.sh; do
  n=$((n+1)); [ -f "$T/d4/bin/lib/std/${f##*/}" ] && ok || bad "S4 dest lacks bin/lib/std/${f##*/}"
done
[ "$n" -ge 4 ] && ok || bad "S4 only $n std libs in the tree (want log, int, knob, tmp)"

echo "scratch-closure-std.bh-10695: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
