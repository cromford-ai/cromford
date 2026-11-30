#!/bin/bash
# tests/std-lib.bh-10695-test.sh — BH-10695 (#10664 wave 1): the std shell libs
# in bin/lib/std/. Each lib is installed with scratch_install_closure and driven
# in a child bash, so a lib's exit or trap never touches this shell.
#
#   L1  STAMP at a pinned clock (date shim) prints 2025-11-28 03:20:00Z
#   L2  die: rc 2, `boom.sh: boom` on stderr, nothing on stdout
#   L3  say and log append one line each to $LOG
#   L4  log.sh sourced 2 times: L1-L3 still hold
#   I1  std_is_int at 0, 1, 007, -1, '', unset, abc, 1.5, ' 1'
#   K1  std_knob with a lane_knob stub that answers 7 prints 7
#   K2  no lane_knob, env unset: the default
#   K3  a malformed value (7x): the default
#   K4  no lane_knob, env NAME=5: 5
#   K5  no root and no std_is_int: the source returns 1, one stderr line
#   K6  knob.sh sourced 2 times: K1 still holds
#   M1  std_mktemp file: gone after exit 0
#   M2  gone after `exit 1`, rc 1
#   M3  a cleanup step that returns 9, script exits 3: rc 3, file gone, step ran
#   M4  std_mktemp -d: the directory is gone
#   M5  a foreign EXIT trap: rc 1, no file made, the trap is unchanged and runs
#   M6  tmp.sh sourced again between two std_mktemp calls: both paths gone
# Run from anywhere: tests/std-lib.bh-10695-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

for f in "$DIR/bin/lib/std/log.sh" "$DIR/bin/lib/std/int.sh" "$DIR/bin/lib/std/knob.sh" "$DIR/bin/lib/std/tmp.sh"; do
  [ -f "$f" ] && ok || bad "no ${f#"$DIR"/}"
done
H="$T/h"
for s in bin/lib/std/log.sh bin/lib/std/int.sh bin/lib/std/knob.sh bin/lib/std/tmp.sh; do
  scratch_install_closure "$s" "$H" >/dev/null || bad "scratch_install_closure $s rc=$?"
done

# A date shim pins the clock: every `date` call reads @NOW (anchor below).
NOW=1764300000
mkdir -p "$T/shim"
cat > "$T/shim/date" <<EOF
#!/bin/bash
exec /usr/bin/date -d @$NOW "\$@"
EOF
chmod +x "$T/shim/date"
PIN="2025-11-28 03:20:00Z"     # date -u -d @1764300000 '+%Y-%m-%d %H:%M:%SZ'
PIN_ISO="2025-11-28T03:20:00Z"

# --- L1-L4 log.sh -----------------------------------------------------------------
for n in 1 2; do
  src=". \"$H/bin/lib/std/log.sh\""
  [ "$n" = 2 ] && src="$src; $src"
  out=$(PATH="$T/shim:$PATH" bash -c "$src; STAMP"); rc=$?
  [ "$rc" = 0 ] && [ "$out" = "$PIN" ] && ok || bad "L1 (source x$n) STAMP rc=$rc out='$out' want '$PIN'"

  cat > "$T/boom.sh" <<EOF
#!/bin/bash
$src
die boom
echo after-die
EOF
  out=$(bash "$T/boom.sh" 2>"$T/err"); rc=$?
  [ "$rc" = 2 ] && ok || bad "L2 (source x$n) die rc=$rc want 2"
  [ -z "$out" ] && ok || bad "L2 (source x$n) stdout not empty: '$out'"
  [ "$(cat "$T/err")" = "boom.sh: boom" ] && ok || bad "L2 (source x$n) stderr '$(cat "$T/err")'"

  rm -f "$T/x.log"
  PATH="$T/shim:$PATH" LOG="$T/x.log" bash -c "$src; say hi there; log hi"; rc=$?
  [ "$rc" = 0 ] && ok || bad "L3 (source x$n) rc=$rc"
  [ "$(wc -l < "$T/x.log")" = 2 ] && ok || bad "L3 (source x$n) want 2 lines, got $(wc -l < "$T/x.log")"
  [ "$(sed -n 1p "$T/x.log")" = "$PIN hi there" ] && ok || bad "L3 (source x$n) say line '$(sed -n 1p "$T/x.log")'"
  [ "$(sed -n 2p "$T/x.log")" = "$PIN_ISO hi" ] && ok || bad "L3 (source x$n) log line '$(sed -n 2p "$T/x.log")'"
done

# --- I1 std_is_int ---------------------------------------------------------------
isint() { bash -c ". \"$H/bin/lib/std/int.sh\"; std_is_int \"\$@\"" _ "$@"; }
for v in 0 1 007 12345; do
  isint "$v" && ok || bad "I1 std_is_int '$v' want rc 0"
done
for v in -1 '' abc x1 1.5 ' 1' '1 '; do
  isint "$v" && bad "I1 std_is_int '$v' want rc 1" || ok
done
bash -c ". \"$H/bin/lib/std/int.sh\"; std_is_int" && bad "I1 std_is_int with no argument want rc 1" || ok

# --- K1-K6 std_knob --------------------------------------------------------------
stub='lane_knob() { [ "$1/$2/${3:-}" = "pool/MY_CAP/p1" ] && printf 7 || printf 99; }'
out=$(HARNESS="$H" bash -c "$stub; . \"$H/bin/lib/std/knob.sh\"; std_knob pool MY_CAP 3 p1"); rc=$?
[ "$rc" = 0 ] && [ "$out" = 7 ] && ok || bad "K1 set value rc=$rc out='$out' want 7"
out=$(env -u MY_CAP HARNESS="$H" bash -c ". \"$H/bin/lib/std/knob.sh\"; std_knob pool MY_CAP 3")
[ "$out" = 3 ] && ok || bad "K2 unset value out='$out' want the default 3"
out=$(MY_CAP=7x HARNESS="$H" bash -c ". \"$H/bin/lib/std/knob.sh\"; std_knob pool MY_CAP 3")
[ "$out" = 3 ] && ok || bad "K3 malformed env value out='$out' want 3"
out=$(HARNESS="$H" bash -c 'lane_knob() { printf 7x; }; . "$HARNESS/bin/lib/std/knob.sh"; std_knob pool MY_CAP 3')
[ "$out" = 3 ] && ok || bad "K3 malformed lane_knob value out='$out' want 3"
out=$(MY_CAP=5 HARNESS="$H" bash -c ". \"$H/bin/lib/std/knob.sh\"; std_knob pool MY_CAP 3")
[ "$out" = 5 ] && ok || bad "K4 env fallback out='$out' want 5"
out=$(env -u HARNESS -u H bash -c ". \"$H/bin/lib/std/knob.sh\"; echo rc=\$?; declare -F std_knob >/dev/null && echo defined" 2>"$T/err")
[ "$out" = "rc=1" ] && ok || bad "K5 no root: want 'rc=1' and std_knob undefined, got '$out'"
[ "$(wc -l < "$T/err")" = 1 ] && ok || bad "K5 want one stderr line, got: $(cat "$T/err")"
out=$(H="$H" bash -c "$stub; . \"$H/bin/lib/std/knob.sh\"; . \"$H/bin/lib/std/knob.sh\"; std_knob pool MY_CAP 3 p1")
[ "$out" = 7 ] && ok || bad "K6 source x2 (root from H) out='$out' want 7"

# --- M1-M6 std_mktemp ------------------------------------------------------------
# Each child prints the path it made on fd 3, then ends as the case says.
child() { # child <name> <body...>
  local n="$1"; shift
  { printf '#!/bin/bash\n. "%s/bin/lib/std/tmp.sh"\n' "$H"; printf '%s\n' "$@"; } > "$T/$n.sh"
  bash "$T/$n.sh" 3>"$T/$n.paths" 2>"$T/$n.err"
}
child m1 'std_mktemp f || exit 7' 'echo "$f" >&3' '[ -f "$f" ] || exit 8' 'exit 0'; rc=$?
p=$(cat "$T/m1.paths")
[ "$rc" = 0 ] && [ -n "$p" ] && ok || bad "M1 rc=$rc path='$p' err=$(cat "$T/m1.err")"
[ -n "$p" ] && [ ! -e "$p" ] && ok || bad "M1 file '$p' still there after exit 0"

child m2 'std_mktemp f || exit 7' 'echo "$f" >&3' 'exit 1'; rc=$?
p=$(cat "$T/m2.paths")
[ "$rc" = 1 ] && ok || bad "M2 rc=$rc want 1"
[ -n "$p" ] && [ ! -e "$p" ] && ok || bad "M2 file '$p' still there after exit 1"

child m3 'step() { echo step-ran >&3; return 9; }' 'std_cleanup_add step || exit 7' \
  'std_mktemp f || exit 7' 'echo "$f" >&3' 'exit 3'; rc=$?
p=$(sed -n 1p "$T/m3.paths")
[ "$rc" = 3 ] && ok || bad "M3 rc=$rc want 3 (the first error), not the cleanup's 9"
[ -n "$p" ] && [ ! -e "$p" ] && ok || bad "M3 file '$p' still there"
grep -qx step-ran "$T/m3.paths" && ok || bad "M3 the cleanup step did not run"

child m4 'std_mktemp d -d || exit 7' 'echo "$d" >&3' 'touch "$d/inner"' 'exit 0'; rc=$?
p=$(cat "$T/m4.paths")
[ "$rc" = 0 ] && [ -n "$p" ] && [ ! -e "$p" ] && ok || bad "M4 rc=$rc dir '$p' still there"

child m5 "trap 'echo own-trap >&3' EXIT" 'std_mktemp f; echo "rc=$? f=${f:-}" >&3' 'trap -p EXIT >&3' 'exit 0'; rc=$?
[ "$rc" = 0 ] && ok || bad "M5 rc=$rc"
grep -qx 'rc=1 f=' "$T/m5.paths" && ok || bad "M5 want 'rc=1 f=' (refused, no file): $(cat "$T/m5.paths")"
grep -qx "trap -- 'echo own-trap >&3' EXIT" "$T/m5.paths" && ok || bad "M5 the caller's trap changed: $(cat "$T/m5.paths")"
grep -qx own-trap "$T/m5.paths" && ok || bad "M5 the caller's trap did not run"
[ "$(wc -l < "$T/m5.err")" = 1 ] && ok || bad "M5 want one stderr line: $(cat "$T/m5.err")"

child m6 'std_mktemp a || exit 7' 'echo "$a" >&3' ". \"$H/bin/lib/std/tmp.sh\"" \
  'std_mktemp b || exit 7' 'echo "$b" >&3' 'exit 0'; rc=$?
[ "$rc" = 0 ] && [ "$(wc -l < "$T/m6.paths")" = 2 ] && ok || bad "M6 rc=$rc paths: $(cat "$T/m6.paths")"
while IFS= read -r p; do
  [ ! -e "$p" ] && ok || bad "M6 '$p' still there after a second source"
done < "$T/m6.paths"

echo "std-lib.bh-10695: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
