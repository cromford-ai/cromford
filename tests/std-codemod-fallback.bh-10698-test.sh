#!/bin/bash
# tests/std-codemod-fallback.bh-10698-test.sh — BH-10698 (#10664 wave 3):
# bin/std-codemod.sh on a fallback definition
# `<guard> <helper> ... || <helper>() { ... }` (guard = command -v, declare -F
# or type, and it names the same helper).
#
#   FB1   one-line `command -v STAMP >/dev/null || STAMP() {...}`, identical:
#         `identical <path> fallback`; --write gives the guard plus the file's
#         own source form at the old line; bash -n passes
#   FB2   `declare -F say >/dev/null 2>&1 || say() {...}` (say run): identical,
#         the guard text is kept byte for byte
#   FB3   an indented fallback in a function: the new line keeps the indent;
#         f then STAMP at a pinned clock prints the pinned stamp
#   FB4   a multi-line fallback closed by `}`: one line after --write
#   FB5   after --write: a caller with its own STAMP keeps it; a caller with
#         none gets the std STAMP
#   FB6   stale-build-pr's `declare -F say >/dev/null || say() { :; }`:
#         `differs <path> fallback`, the diff is printed, never written
#   FB7   near misses, each `nested` and never written: `&&`, a guard that
#         names another helper, `if ! command -v ...; then`, no closing `}`
#   FB8   the file sources std/log.sh above: --write deletes the fallback only
#   FB9   a fallback plus a column-0 definition: multiple
#   FB10  a second --write writes 0 files and changes no byte
#   FB11  a fallback line inside a heredoc body is not a definition
#   FB12  the summary line counts fallbacks under identical/differs, wave 1 format
# Run from anywhere: tests/std-codemod-fallback.bh-10698-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

CM="$DIR/bin/std-codemod.sh"
[ -x "$CM" ] || { echo "FAIL: no executable bin/std-codemod.sh"; exit 1; }

# The fixture repo: the fixtures are libs in bin/lib, next to the real std libs.
R="$T/fx"; LB="$R/bin/lib"
mkdir -p "$LB"
scratch_install_closure bin/lib/std/log.sh "$R" >/dev/null || bad "fixture: scratch_install_closure rc=$?"
echo 'other_fn() { :; }' > "$LB/other.sh"
FORM='. "$(dirname "${BASH_SOURCE[0]}")/other.sh" || return 1'
STDLINE='. "$(dirname "${BASH_SOURCE[0]}")/std/log.sh" || return 1'
SB="date -u '+%Y-%m-%d %H:%M:%SZ'"
HDR=$'#!/bin/bash\n'"$FORM"
fx() { printf '%s\n' "$2" > "$LB/$1.sh"; }   # fx <name> <content>

fx fb1  "$HDR"$'\n'"command -v STAMP >/dev/null || STAMP() { $SB; }"
fx fb2  "$HDR"$'\n'"declare -F say  >/dev/null 2>&1 ||  say() { echo \"\$(STAMP) \$*\" >> \"\$LOG\"; }"
fx fb3  "$HDR"$'\nf() {\n'"  command -v STAMP >/dev/null || STAMP() { $SB; }"$'\n}'
fx fb4  "$HDR"$'\n'"type STAMP >/dev/null 2>&1 || STAMP() {"$'\n'"  $SB"$'\n}'
fx fb6  "$HDR"$'\ndeclare -F say >/dev/null || say() { :; }'
fx fb7a "$HDR"$'\n'"command -v STAMP >/dev/null && STAMP() { $SB; }"
fx fb7b "$HDR"$'\n'"command -v other >/dev/null || STAMP() { $SB; }"
fx fb7c "$HDR"$'\n'"if ! command -v STAMP >/dev/null; then STAMP() { $SB; }; fi"
fx fb7d "$HDR"$'\n'"command -v STAMP >/dev/null || STAMP() {"$'\n'"  $SB"$'\n  }'
fx fb8  "$HDR"$'\n'"$STDLINE"$'\n'"command -v STAMP >/dev/null || STAMP() { $SB; }"
fx fb9  "$HDR"$'\n'"STAMP() { $SB; }"$'\n'"command -v STAMP >/dev/null || STAMP() { $SB; }"
fx fb11 "$HDR"$'\ncat > "$T/gen.sh" <<\'EOF\'\n'"command -v STAMP >/dev/null || STAMP() { $SB; }"$'\nEOF'
fx fb12 "$HDR"$'\n'"command -v STAMP >/dev/null || STAMP() { date -u '+%F %TZ'; }"

mkdir -p "$T/pre"; cp -p "$LB"/*.sh "$T/pre/"
line_of() { grep -E "^[a-z-]+ $LB/$2\.sh( |$)" <<< "$1" | head -1; }   # line_of <out> <name>

# A date shim pins the clock (D60).
NOW=1764300000
PIN="2025-11-28 03:20:00Z"
mkdir -p "$T/shim"
printf '#!/bin/bash\nexec /usr/bin/date -d @%s "$@"\n' "$NOW" > "$T/shim/date"
chmod +x "$T/shim/date"

# --- dry runs: statuses ------------------------------------------------------------
out=$("$CM" STAMP "$LB" 2>"$T/err"); rc=$?
[ "$rc" = 0 ] && ok || bad "STAMP dry run rc=$rc: $(cat "$T/err")"
for c in fb1 fb3 fb4 fb8; do
  [ "$(line_of "$out" "$c")" = "identical $LB/$c.sh fallback" ] && ok || bad "$c want 'identical <path> fallback', got '$(line_of "$out" "$c")'"
done
[ "$(line_of "$out" fb12)" = "differs $LB/fb12.sh fallback" ] && ok || bad "FB12 want 'differs <path> fallback', got '$(line_of "$out" fb12)'"
grep -qF -- "+date -u '+%F %TZ'" <<< "$out" && ok || bad "FB12 the diff of the differing fallback is not printed"
for c in fb7a fb7b fb7c fb7d; do
  [ "$(line_of "$out" "$c")" = "nested $LB/$c.sh" ] && ok || bad "FB7 $c want nested, got '$(line_of "$out" "$c")'"
done
[ "$(line_of "$out" fb9)" = "multiple $LB/fb9.sh" ] && ok || bad "FB9 want multiple, got '$(line_of "$out" fb9)'"
[ -z "$(line_of "$out" fb11)" ] && ok || bad "FB11 a heredoc line read as a definition: '$(line_of "$out" fb11)'"
want="std-codemod: STAMP $LB identical=4 differs=1 nested=4 multiple=1 shadow=0 unresolved=0 no-form=0 written=0"
[ "$(tail -1 <<< "$out")" = "$want" ] && ok || bad "FB12 summary want [$want] got [$(tail -1 <<< "$out")]"

sout=$("$CM" say "$LB" 2>"$T/err"); rc=$?
[ "$rc" = 0 ] && ok || bad "say dry run rc=$rc: $(cat "$T/err")"
[ "$(line_of "$sout" fb2)" = "identical $LB/fb2.sh fallback" ] && ok || bad "FB2 want 'identical <path> fallback', got '$(line_of "$sout" fb2)'"
[ "$(line_of "$sout" fb6)" = "differs $LB/fb6.sh fallback" ] && ok || bad "FB6 want 'differs <path> fallback', got '$(line_of "$sout" fb6)'"
grep -qxF -- '+:' <<< "$sout" && grep -qF -- '-echo "$(STAMP) $*" >> "$LOG"' <<< "$sout" && ok || bad "FB6 the diff is not printed: [$sout]"
want="std-codemod: say $LB identical=1 differs=1 nested=0 multiple=0 shadow=0 unresolved=0 no-form=0 written=0"
[ "$(tail -1 <<< "$sout")" = "$want" ] && ok || bad "FB12 say summary want [$want] got [$(tail -1 <<< "$sout")]"

for f in "$T"/pre/*.sh; do
  cmp -s "$f" "$LB/${f##*/}" && ok || bad "a dry run changed ${f##*/}"
done

# --- --write -----------------------------------------------------------------------
out=$("$CM" STAMP "$LB" --write 2>"$T/err"); rc=$?
[ "$rc" = 0 ] && ok || bad "STAMP --write rc=$rc: $(cat "$T/err")"
grep -q ' written=4$' <<< "$(tail -1 <<< "$out")" && ok || bad "STAMP --write want written=4: $(tail -1 <<< "$out")"
sout=$("$CM" say "$LB" --write 2>"$T/err"); rc=$?
[ "$rc" = 0 ] && ok || bad "say --write rc=$rc: $(cat "$T/err")"
grep -q ' written=1$' <<< "$(tail -1 <<< "$sout")" && ok || bad "say --write want written=1: $(tail -1 <<< "$sout")"

# FB1
[ "$(sed -n 3p "$LB/fb1.sh")" = "command -v STAMP >/dev/null || $STDLINE" ] && ok || bad "FB1 line 3 is '$(sed -n 3p "$LB/fb1.sh")'"
[ "$(wc -l < "$LB/fb1.sh")" = "$(wc -l < "$T/pre/fb1.sh")" ] && ok || bad "FB1 line count changed"
# FB2: the guard and the blanks after it are byte for byte the file's own.
[ "$(sed -n 3p "$LB/fb2.sh")" = "declare -F say  >/dev/null 2>&1 ||  $STDLINE" ] && ok || bad "FB2 line 3 is '$(sed -n 3p "$LB/fb2.sh")'"
# FB3
[ "$(sed -n 4p "$LB/fb3.sh")" = "  command -v STAMP >/dev/null || $STDLINE" ] && ok || bad "FB3 line 4 is '$(sed -n 4p "$LB/fb3.sh")'"
o=$(env -u LOG PATH="$T/shim:$PATH" bash --noprofile --norc -c '. "$1" || exit 9; f; STAMP' _ "$LB/fb3.sh" 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$o" = "$PIN" ] && ok || bad "FB3 f; STAMP rc=$rc out=[$o] want [$PIN]"
# FB4: three lines became one.
[ "$(wc -l < "$LB/fb4.sh")" = $(( $(wc -l < "$T/pre/fb4.sh") - 2 )) ] && ok || bad "FB4 want two lines fewer"
[ "$(sed -n 3p "$LB/fb4.sh")" = "type STAMP >/dev/null 2>&1 || $STDLINE" ] && ok || bad "FB4 line 3 is '$(sed -n 3p "$LB/fb4.sh")'"
# FB1/FB2/FB3/FB4/FB8 syntax
for c in fb1 fb2 fb3 fb4 fb8; do
  bash -n "$LB/$c.sh" && ok || bad "$c fails bash -n after --write"
  n=$(grep -cE '(STAMP|say) *\(\) *\{' "$LB/$c.sh")
  [ "$n" = 0 ] && ok || bad "$c still defines the helper after --write ($n)"
done
# FB5: the guard keeps a caller's own STAMP; a caller with none gets std.
o=$(env -u LOG PATH="$T/shim:$PATH" bash --noprofile --norc -c 'STAMP() { echo own; }; . "$1" || exit 9; STAMP' _ "$LB/fb1.sh" 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$o" = own ] && ok || bad "FB5 a caller's own STAMP: rc=$rc out=[$o] want [own]"
o=$(env -u LOG PATH="$T/shim:$PATH" bash --noprofile --norc -c '. "$1" || exit 9; STAMP' _ "$LB/fb1.sh" 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$o" = "$PIN" ] && ok || bad "FB5 a caller with no STAMP: rc=$rc out=[$o] want [$PIN]"
o=$(env -u LOG PATH="$T/shim:$PATH" bash --noprofile --norc -c 'say() { echo own-say; }; . "$1" || exit 9; say x' _ "$LB/fb2.sh" 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$o" = own-say ] && ok || bad "FB5 a caller's own say: rc=$rc out=[$o] want [own-say]"
# FB8: only the fallback line goes; the std line stays the only one.
[ "$(wc -l < "$LB/fb8.sh")" = $(( $(wc -l < "$T/pre/fb8.sh") - 1 )) ] && ok || bad "FB8 want one line fewer"
[ "$(grep -c 'lib/std/log.sh\|/std/log.sh' "$LB/fb8.sh")" = 1 ] && ok || bad "FB8 want exactly 1 std source line"
# FB6, FB7, FB9, FB11, FB12: never written.
for c in fb6 fb7a fb7b fb7c fb7d fb9 fb11 fb12; do
  cmp -s "$T/pre/$c.sh" "$LB/$c.sh" && ok || bad "$c is not byte-identical after --write"
done

# --- FB10 a second --write -----------------------------------------------------------
mkdir -p "$T/post"; cp -p "$LB"/*.sh "$T/post/"
for h in STAMP say log die; do
  o=$("$CM" "$h" "$LB" --write 2>&1); rc=$?
  [ "$rc" = 0 ] && ok || bad "FB10 second --write $h rc=$rc"
  grep -q ' identical=0 .* written=0$' <<< "$(tail -1 <<< "$o")" && ok || bad "FB10 second $h run: $(tail -1 <<< "$o")"
done
for f in "$T"/post/*.sh; do
  cmp -s "$f" "$LB/${f##*/}" && ok || bad "FB10 second --write changed ${f##*/}"
done

echo "std-codemod-fallback.bh-10698: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
