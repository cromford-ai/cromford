#!/bin/bash
# tests/std-codemod-knob-int.bh-10699-test.sh — BH-10699 (#10664 wave 4):
# the rename mode of bin/std-codemod.sh for knob readers (`*_knob`) and integer
# checks (`*_int`). A map row with 3 columns `<pattern> <std-file> <std-name>`
# selects it: a local definition whose name matches the pattern and whose body
# is the std body goes, and its call sites call the std name.
#
#   M1   the real map: helper mode keeps the old summary; '*_int' is rename mode
#   M2   a 4-column row: rc 2 "bad row", no fixture byte changes
#   M3   one key, 2 std names: rc 2; a std name the std file lacks: rc 2
#   R1   one-line std body, 3 call sites, a lib with no source line: converted,
#        the default lib source line, same rc for 0 7 '' -1 x 1.5 (a sub dir
#        of lib gets ../std)
#   R2   the multi-line body with comments: identical, converted
#   R3   the ticket fixture: foo_knob with the std_knob body, 2 call sites:
#        2 std_knob calls, the file's own source form, prints 5 as before
#   R4   the ticket fixture: bar_knob with another fallback: differs + diff, no change
#   R5   baz_int that prints $((10#$1)): differs, no change
#   R6   nested and multiple: reported, no change
#   R7   the name in another tracked file: external, no change (docs/*.md do not count)
#   R8   the name on a heredoc body line: rename-unsafe; the file defines
#        std_is_int, or sources a lib that does: shadow; no change
#   R9   near misses x_nm_int, _nm_int_x, nm_integer stay; renamed= and written= are real
#   R10  a fallback definition: identical ... fallback, the guard is kept (its name renamed)
#   R11  a read-only identical file: rc 1 and `error <path>`, the other file is written
#   R12  a second --write changes no byte and reports identical=0
#   B1   real tree: the 3 pool libs call std_is_int and source std/int.sh once
#   B2   real tree: both keys, every bin/ dir: rc 0 and identical=0
#   B3   real tree: '*_knob' converts nothing, this PR adds no std/knob.sh source
#   N1   pr-scoped: this PR changes no tests/ file but its own
# Run from anywhere: tests/std-codemod-knob-int.bh-10699-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

CM="$DIR/bin/std-codemod.sh"
[ -x "$CM" ] || { echo "FAIL: no executable bin/std-codemod.sh"; exit 1; }

STDB="case \"\${1:-}\" in ''|*[!0-9]*) return 1 ;; esac; return 0;"
LIBSRC='. "$(dirname "${BASH_SOURCE[0]}")/std/int.sh" || return 1'
# root <name>: a fixture repo $T/<name> with bin/lib and the real std libs in it.
root() {
  mkdir -p "$T/$1/bin/lib"
  scratch_install_closure bin/lib/std/int.sh "$T/$1" >/dev/null || bad "fixture $1: scratch_install_closure rc=$?"
}
snap() { rm -rf "$T/pre-$1"; cp -a "$2" "$T/pre-$1"; }        # snap <tag> <dir>
same() { cmp -s "$T/pre-$1/$(basename "$2")" "$2"; }          # same <tag> <file>
words() { grep -oE "(^|[^A-Za-z0-9_.:-])$1([^A-Za-z0-9_.:-]|$)" "$2" | wc -l; }   # words <name> <file>
summary() { grep '^std-codemod: ' <<< "$1" | tail -1; }
field() { sed -nE "s/.* $1=([0-9]+)( .*|$)/\1/p" <<< "$(summary "$2")"; }        # field <key> <out>

# ---- fixtures: root r1 (lib, no source line) ------------------------------------
root r1; L1="$T/r1/bin/lib"
printf '%s\n' '#!/bin/bash' '# r1 fixture: a lib with no source line' \
  "foo_int() { $STDB }" \
  'r1_check() { foo_int "$1" && echo yes; }' \
  'r1_neg() { if ! foo_int "$1"; then echo no; fi; }' \
  'r1_sub() { local r; r="$(foo_int "$1"; echo $?)"; echo "sub=$r"; }' > "$L1/r1.sh"
printf '%s\n' '#!/bin/bash' 'foo2_int() {' '  # digits only' '  case "${1:-}" in' \
  "    ''|*[!0-9]*)   return 1 ;;   # not an int" '  esac' '' '  return 0' '}' \
  'use2() { foo2_int "$1"; }' > "$L1/r2.sh"
printf '%s\n' '#!/bin/bash' "baz_int() { case \"\${1:-}\" in ''|*[!0-9]*) return 1 ;; esac; echo \$((10#\$1)); }" \
  'use5() { baz_int "$1"; }' > "$L1/r5.sh"
printf '%s\n' '#!/bin/bash' "if true; then nest_int() { $STDB }; fi" 'use6() { nest_int "$1"; }' > "$L1/r6a.sh"
printf '%s\n' '#!/bin/bash' "mult_int() { $STDB }" "mult_int() { $STDB }" 'use6() { mult_int "$1"; }' > "$L1/r6b.sh"
printf '%s\n' '#!/bin/bash' "hd_int() { $STDB }" 'use8() { hd_int "$1"; }' 'cat <<EOF' 'hd_int is in a heredoc' 'EOF' > "$L1/r8a.sh"
# std_is_int is defined BELOW the candidate: only the rename-mode "defines <std-name>" rule sees it.
printf '%s\n' '#!/bin/bash' "sh_int() { $STDB }" 'use8() { sh_int "$1"; }' 'std_is_int() { return 0; }' > "$L1/r8b.sh"
mkdir -p "$L1/sub2"; echo 'std_is_int() { return 0; }' > "$L1/sub2/weird.sh"
printf '%s\n' '#!/bin/bash' '. "$(dirname "${BASH_SOURCE[0]}")/sub2/weird.sh"' "sw_int() { $STDB }" 'use8() { sw_int "$1"; }' > "$L1/r8c.sh"
mkdir -p "$L1/deep"
printf '%s\n' '#!/bin/bash' "dp_int() { $STDB }" 'dp_use() { dp_int "$1" && echo deep; }' > "$L1/deep/r1d.sh"
snap r1 "$L1"; snap r1d "$L1/deep"

# rc of the r1 functions for each value, sourced from <file>
r1_behaviour() {
  bash -c '. "$1" || exit 9; for v in 0 7 "" -1 x 1.5; do r1_check "$v"; echo "c=$?"; r1_neg "$v"; echo "n=$?"; r1_sub "$v"; done' _ "$1" 2>&1
}
BEFORE_R1=$(r1_behaviour "$L1/r1.sh")

# ---- M1 the real map --------------------------------------------------------------
out=$("$CM" STAMP "$L1" 2>&1); rc=$?
[ "$rc" = 0 ] && grep -qxE "std-codemod: STAMP $L1 identical=[0-9]+ differs=[0-9]+ nested=[0-9]+ multiple=[0-9]+ shadow=[0-9]+ unresolved=[0-9]+ no-form=[0-9]+ written=[0-9]+" <<< "$out" \
  && ok || bad "M1 helper mode on the real map: rc=$rc out=[$out]"
out=$("$CM" '*_int' "$L1" 2>&1); rc=$?
[ "$rc" = 0 ] && grep -qxE "std-codemod: \*_int $L1 identical=[0-9]+ differs=[0-9]+ nested=[0-9]+ multiple=[0-9]+ shadow=[0-9]+ unresolved=[0-9]+ no-form=[0-9]+ external=[0-9]+ unsafe=[0-9]+ written=0 renamed=0" <<< "$out" \
  && ok || bad "M1 rename mode '*_int' on the real map: rc=$rc out=[$out]"
DRY=$out
for f in "$L1"/*.sh; do same r1 "$f" && ok || bad "M1 the dry run changed $f"; done

# ---- M2 / M3 map errors ---------------------------------------------------------------
mkdir -p "$T/mapA" "$T/mapB" "$T/mapC"
printf '*_int\tint.sh\tstd_is_int\textra\n' > "$T/mapA/w.tsv"
out=$(STD_CODEMOD_MAP_DIR="$T/mapA" "$CM" '*_int' "$L1" --write 2>&1); rc=$?
[ "$rc" = 2 ] && grep -q 'bad row' <<< "$out" && ok || bad "M2 a 4-column row: rc=$rc out=[$out]"
printf '*_int\tint.sh\tstd_is_int\n' > "$T/mapB/a.tsv"; printf '*_int\tknob.sh\tstd_knob\n' > "$T/mapB/b.tsv"
out=$(STD_CODEMOD_MAP_DIR="$T/mapB" "$CM" '*_int' "$L1" --write 2>&1); rc=$?
[ "$rc" = 2 ] && ok || bad "M3 one key with 2 std names: rc=$rc want 2 out=[$out]"
printf '*_int\tint.sh\tstd_no_such\n' > "$T/mapC/a.tsv"
out=$(STD_CODEMOD_MAP_DIR="$T/mapC" "$CM" '*_int' "$L1" --write 2>&1); rc=$?
[ "$rc" = 2 ] && grep -q 'std_no_such' <<< "$out" && ok || bad "M3 a std name int.sh lacks: rc=$rc out=[$out]"
for f in "$L1"/*.sh; do same r1 "$f" && ok || bad "M2/M3 an rc 2 run changed $f"; done

# ---- dry-run statuses (from M1's dry run) -------------------------------------------------
st() { grep -E "^[a-z-]+ $L1/$1\.sh( |$)" <<< "$DRY" | head -1; }
[ "$(st r1)" = "identical $L1/r1.sh foo_int" ] && ok || bad "R1 dry status '$(st r1)'"
[ "$(st r2)" = "identical $L1/r2.sh foo2_int" ] && ok || bad "R2 dry status '$(st r2)'"
[ "$(st r5)" = "differs $L1/r5.sh baz_int" ] && ok || bad "R5 status '$(st r5)'"
grep -qF '+echo $((10#$1))' <<< "$DRY" && ok || bad "R5 the diff is not printed"
[ "$(st r6a)" = "nested $L1/r6a.sh nest_int" ] && ok || bad "R6 nested status '$(st r6a)'"
[ "$(st r6b)" = "multiple $L1/r6b.sh mult_int" ] && ok || bad "R6 multiple status '$(st r6b)'"
[ "$(st r8a)" = "rename-unsafe $L1/r8a.sh hd_int 5" ] && ok || bad "R8 heredoc status '$(st r8a)'"
[ "$(st r8b)" = "shadow $L1/r8b.sh std_is_int" ] && ok || bad "R8 shadow (own def) status '$(st r8b)'"
[ "$(st r8c)" = "shadow $L1/r8c.sh std_is_int" ] && ok || bad "R8 shadow (sourced lib) status '$(st r8c)'"

# ---- R1 R2 R5 R6 R8 --write on r1 -----------------------------------------------------
out=$("$CM" '*_int' "$L1" --write 2>&1); rc=$?
[ "$rc" = 0 ] && ok || bad "R1 --write rc=$rc out=[$out]"
[ "$(field written "$out")" = 2 ] && ok || bad "R1 written=$(field written "$out") want 2 (r1, r2)"
[ "$(field renamed "$out")" = 4 ] && ok || bad "R1 renamed=$(field renamed "$out") want 4 (3 in r1, 1 in r2)"
[ "$(words foo_int "$L1/r1.sh")" = 0 ] && ok || bad "R1 a foo_int word is left: $(cat "$L1/r1.sh")"
[ "$(words std_is_int "$L1/r1.sh")" = 3 ] && ok || bad "R1 want 3 std_is_int calls: $(cat "$L1/r1.sh")"
[ "$(grep -cxF "$LIBSRC" "$L1/r1.sh")" = 1 ] && [ "$(sed -n 3p "$L1/r1.sh")" = "$LIBSRC" ] \
  && ok || bad "R1 line 3 is not the one lib source line: $(cat "$L1/r1.sh")"
bash -n "$L1/r1.sh" && ok || bad "R1 bash -n"
[ "$(r1_behaviour "$L1/r1.sh")" = "$BEFORE_R1" ] && ok || bad "R1 behaviour changed: before [$BEFORE_R1] after [$(r1_behaviour "$L1/r1.sh")]"
[ "$(words foo2_int "$L1/r2.sh")" = 0 ] && [ "$(grep -cxF "$LIBSRC" "$L1/r2.sh")" = 1 ] && [ "$(words std_is_int "$L1/r2.sh")" = 1 ] \
  && bash -n "$L1/r2.sh" && ok || bad "R2 not converted: $(cat "$L1/r2.sh")"
for c in r5 r6a r6b r8a r8b r8c; do same r1 "$L1/$c.sh" && ok || bad "$c was changed"; done
# R1 a sub dir of lib: ../std
out=$("$CM" '*_int' "$L1/deep" --write 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$(sed -n 2p "$L1/deep/r1d.sh")" = '. "$(dirname "${BASH_SOURCE[0]}")/../std/int.sh" || return 1' ] \
  && ok || bad "R1 sub dir: rc=$rc out=[$out] file=[$(cat "$L1/deep/r1d.sh")]"
[ "$(bash -c '. "$1" && dp_use 12' _ "$L1/deep/r1d.sh" 2>&1)" = deep ] && ok || bad "R1 sub dir: the converted file does not run"

# ---- R12 a second --write --------------------------------------------------------------
snap r12 "$L1"
out=$("$CM" '*_int' "$L1" --write 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$(field identical "$out")" = 0 ] && [ "$(field written "$out")" = 0 ] \
  && ok || bad "R12 second --write: rc=$rc out=[$(summary "$out")]"
for f in "$L1"/*.sh; do same r12 "$f" && ok || bad "R12 the second --write changed $f"; done

# ---- R3 R4 the ticket fixtures (a script that sources $H/bin/lib/other.sh) -------------------
root r3; R3="$T/r3"
echo '. "$(dirname "${BASH_SOURCE[0]}")/std/int.sh"' > "$R3/bin/lib/other.sh"
KB=$(sed -n '/^std_knob() {$/,/^}$/p' "$DIR/bin/lib/std/knob.sh" | sed '1s/^std_knob/foo_knob/')
[ "$(printf '%s\n' "$KB" | wc -l)" -gt 5 ] && ok || bad "R3 fixture: the std_knob body was not found"
printf '%s\n' '#!/bin/bash' 'H="${HARNESS:?}"' '. "$H/bin/lib/other.sh" || exit 1' "$KB" \
  'a=$(foo_knob lane-a MY_CAP 3)' 'b=$(foo_knob lane-b MY_CAP 4)' 'echo "$a $b"' > "$R3/bin/r3.sh"
printf '%s\n' '#!/bin/bash' 'bar_knob() { local v; v=$(lane_knob my-lane "$1" 2>/dev/null); [ -n "$v" ] || v="$2"; printf "%s" "$v"; }' \
  'echo "$(bar_knob MY_CAP 3)"' > "$R3/bin/r4.sh"
snap r3 "$R3/bin"
[ "$(HARNESS=$R3 MY_CAP=5 bash "$R3/bin/r3.sh")" = "5 5" ] && ok || bad "R3 fixture does not print '5 5' before the run"
out=$("$CM" '*_knob' "$R3/bin" --write 2>&1); rc=$?
[ "$rc" = 0 ] && grep -qx "identical $R3/bin/r3.sh foo_knob" <<< "$out" && ok || bad "R3 rc=$rc out=[$out]"
[ "$(words foo_knob "$R3/bin/r3.sh")" = 0 ] && ok || bad "R3 a foo_knob word is left: $(cat "$R3/bin/r3.sh")"
[ "$(words std_knob "$R3/bin/r3.sh")" = 2 ] && ok || bad "R3 want 2 std_knob calls: $(cat "$R3/bin/r3.sh")"
[ "$(grep -cxF '. "$H/bin/lib/std/knob.sh" || exit 1' "$R3/bin/r3.sh")" = 1 ] && ok || bad "R3 want 1 std/knob.sh line in the file's form: $(cat "$R3/bin/r3.sh")"
bash -n "$R3/bin/r3.sh" && ok || bad "R3 bash -n"
[ "$(HARNESS=$R3 MY_CAP=5 bash "$R3/bin/r3.sh" 2>&1)" = "5 5" ] && ok || bad "R3 the converted script does not print '5 5': $(HARNESS=$R3 MY_CAP=5 bash "$R3/bin/r3.sh" 2>&1)"
[ "$(HARNESS=$R3 MY_CAP=x bash "$R3/bin/r3.sh" 2>&1)" = "3 4" ] && ok || bad "R3 a bad MY_CAP does not give the defaults"
grep -qx "differs $R3/bin/r4.sh bar_knob" <<< "$out" && ok || bad "R4 status: out=[$out]"
grep -qE '^-.*std_is_int' <<< "$out" && ok || bad "R4 the diff does not show the std_is_int line"
same r3 "$R3/bin/r4.sh" && ok || bad "R4 bar_knob was changed"
[ "$(field renamed "$out")" = 2 ] && [ "$(field written "$out")" = 1 ] && ok || bad "R3 summary: $(summary "$out")"

# ---- R7 external (a git scratch repo) -----------------------------------------------------
root g; G="$T/g"
git -C "$G" init -q 2>/dev/null || bad "R7 git init"
printf '%s\n' '#!/bin/bash' "ext_int() { $STDB }" 'u() { ext_int "$1"; }' > "$G/bin/lib/ext.sh"
printf '%s\n' '#!/bin/bash' "lone_int() { $STDB }" 'u() { lone_int "$1"; }' > "$G/bin/lib/lone.sh"
mkdir -p "$G/tests" "$G/docs"
echo 'ext_int 5' > "$G/tests/use.sh"; echo 'lone_int in docs' > "$G/docs/x.txt"; echo 'lone_int' > "$G/notes.md"
git -C "$G" add -A 2>/dev/null || bad "R7 git add"
snap g "$G/bin/lib"
out=$("$CM" '*_int' "$G/bin/lib" --write 2>&1); rc=$?
[ "$rc" = 0 ] && grep -qx "external $G/bin/lib/ext.sh ext_int tests/use.sh" <<< "$out" && ok || bad "R7 external: rc=$rc out=[$out]"
same g "$G/bin/lib/ext.sh" && ok || bad "R7 ext.sh was changed"
grep -qx "identical $G/bin/lib/lone.sh lone_int" <<< "$out" && [ "$(words lone_int "$G/bin/lib/lone.sh")" = 0 ] \
  && ok || bad "R7 a name used only in docs/ and *.md is not converted: out=[$out]"

# ---- R9 near misses -------------------------------------------------------------------------
root r9; L9="$T/r9/bin/lib"
printf '%s\n' '#!/bin/bash' "nm_int() { $STDB }" 'x_nm_int() { echo a; }' '_nm_int_x() { echo b; }' \
  'nm_integer() { echo c; }' 'use9() { nm_int "$1" && x_nm_int && _nm_int_x && nm_integer; }' 'echo nm_int.sh nm_int:x' > "$L9/r9.sh"
out=$("$CM" '*_int' "$L9" --write 2>&1); rc=$?
[ "$rc" = 0 ] && ok || bad "R9 rc=$rc out=[$out]"
[ "$(words nm_int "$L9/r9.sh")" = 0 ] && ok || bad "R9 an nm_int call is left: $(cat "$L9/r9.sh")"
[ "$(grep -c 'x_nm_int' "$L9/r9.sh")" = 2 ] && [ "$(grep -c '_nm_int_x' "$L9/r9.sh")" = 2 ] && [ "$(grep -c 'nm_integer' "$L9/r9.sh")" = 2 ] \
  && grep -qxF 'echo nm_int.sh nm_int:x' "$L9/r9.sh" && ok || bad "R9 a near miss was renamed: $(cat "$L9/r9.sh")"
grep -q 'nm_integer\|_nm_int_x' <<< "$(grep -v '^[-+@ ]' <<< "$out")" && bad "R9 a name that does not match the pattern got a line: [$out]" || ok
[ "$(field renamed "$out")" = 1 ] && [ "$(field written "$out")" = 1 ] && ok || bad "R9 summary: $(summary "$out")"

# ---- R10 a fallback definition --------------------------------------------------------------
root r10; L10="$T/r10/bin/lib"
printf '%s\n' '#!/bin/bash' "declare -F fb_int >/dev/null || fb_int() { $STDB }" 'u10() { fb_int "$1" && echo int; }' > "$L10/r10.sh"
out=$("$CM" '*_int' "$L10" --write 2>&1); rc=$?
[ "$rc" = 0 ] && grep -qx "identical $L10/r10.sh fb_int fallback" <<< "$out" && ok || bad "R10 rc=$rc out=[$out]"
[ "$(sed -n 2p "$L10/r10.sh")" = "declare -F std_is_int >/dev/null || $LIBSRC" ] && ok || bad "R10 line 2: $(sed -n 2p "$L10/r10.sh")"
[ "$(bash -c '. "$1" && u10 42' _ "$L10/r10.sh" 2>&1)" = int ] && ok || bad "R10 the converted file does not run"

# ---- R11 a read-only file -------------------------------------------------------------------
root r11; L11="$T/r11/bin/lib"
printf '%s\n' '#!/bin/bash' "ro_int() { $STDB }" 'u() { ro_int "$1"; }' > "$L11/a-ro.sh"
printf '%s\n' '#!/bin/bash' "rw_int() { $STDB }" 'u() { rw_int "$1"; }' > "$L11/b-rw.sh"
chmod a-w "$L11/a-ro.sh"; snap r11 "$L11"
out=$("$CM" '*_int' "$L11" --write 2>&1); rc=$?
[ "$rc" = 1 ] && grep -qx "error $L11/a-ro.sh" <<< "$out" && ok || bad "R11 rc=$rc out=[$out]"
same r11 "$L11/a-ro.sh" && ok || bad "R11 the read-only file was changed"
[ "$(words rw_int "$L11/b-rw.sh")" = 0 ] && ok || bad "R11 the other identical file was not written"
chmod u+w "$L11/a-ro.sh"

# ---- B1 the real tree: the 3 pool libs ---------------------------------------------------------
for p in pool-orphan-rows:_por_int pool-stall:_ps_int pool-underuse:_pu_int; do
  f="$DIR/bin/lib/${p%%:*}.sh"; n=${p#*:}
  [ "$(words "$n" "$f")" = 0 ] && ok || bad "B1 $f still has the word $n"
  [ "$(grep -cxF "$LIBSRC" "$f")" = 1 ] && ok || bad "B1 $f has no single std/int.sh source line"
  [ "$(words std_is_int "$f")" -gt 0 ] && ok || bad "B1 $f does not call std_is_int"
  bash -n "$f" && ok || bad "B1 bash -n $f"
done
# pool_orphan_row_verdict reaches the integer check first: a bad age is bad-input rc 2, threshold 0 is off.
v=$(bash -c '. "$1" && pool_orphan_row_verdict claimed fly b b K x 50; echo "rc=$?"; pool_orphan_row_verdict claimed fly b b K 100 0; echo "rc=$?"' _ "$DIR/bin/lib/pool-orphan-rows.sh" 2>&1)
[ "$v" = $'keep\tbad-input\nrc=2\nkeep\toff\nrc=0' ] && ok || bad "B1 pool_orphan_row_verdict sourced from the repo: [$v]"

# ---- B2 / B3 the real tree: dry runs over every bin/ dir -----------------------------------------
cd "$DIR" || exit 1
dirs=$(find bin -type d ! -path 'bin/lib/std' ! -path 'bin/lib/std/*' | sort)
for key in '*_int' '*_knob'; do
  bad_dirs=""; knob_out=""
  while IFS= read -r d; do
    out=$("$CM" "$key" "$d" 2>&1); rc=$?
    s=$(summary "$out")
    { [ "$rc" = 0 ] && [ "$(field identical "$out")" = 0 ] && [ -n "$s" ]; } || bad_dirs="$bad_dirs $d(rc=$rc ${s:-no summary})"
    [ "$key" = '*_knob' ] && knob_out="$knob_out$out"$'\n'
  done <<< "$dirs"
  [ -z "$bad_dirs" ] && ok || bad "B2 $key: a dir is not clean:$(cut -c1-600 <<< "$bad_dirs")"
done
grep -q '^identical ' <<< "$knob_out" && bad "B3 a knob reader has the std body" || ok

# ---- B3 / N1 pr-scoped ------------------------------------------------------------------------
# pr-scoped: B3 and N1 read this PR's own range and skip below when it holds no BH-10699 commit
own=$(git -C "$DIR" log --format=%s origin/main..HEAD 2>/dev/null | grep 'BH-10699')
if [ -n "$own" ]; then
  added=$(git -C "$DIR" diff origin/main...HEAD -- bin/ ':(exclude)bin/std-codemod.sh' | grep '^+.*std/knob\.sh')
  [ -z "$added" ] && ok || bad "B3 this PR adds a std/knob.sh source: $added"
  other=$(git -C "$DIR" diff --name-only origin/main...HEAD -- tests/ | grep -v 'bh-10699')   # own-slice: tests/*.bh-10699-test.sh
  [ -z "$other" ] && ok || bad "N1 this PR changes other tests/ files: $(tr '\n' ' ' <<< "$other")"
else
  echo "B3/N1 skip: origin/main..HEAD holds no BH-10699 commit"
fi

echo "std-codemod-knob-int.bh-10699: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
