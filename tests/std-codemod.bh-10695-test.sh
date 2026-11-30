#!/bin/bash
# tests/std-codemod.bh-10695-test.sh — BH-10695 (#10664 wave 1): bin/std-codemod.sh
# <helper> <dir> [--write] on fixture files, and the config/std-codemod.d map.
#
#   C1-C4   identical: byte-equal, extra blanks + trailing comment, multi-line,
#           `function STAMP {`
#   C5-C8   differs (near misses): '+%F %TZ', -d "@$NOW", a printf fallback,
#           a # moved inside the quoted format; each prints a diff
#   C9      an indented definition: nested
#   C10     two column-0 definitions: multiple
#   C11     `say` defined differently above STAMP and never after: shadow say
#   C12     `say` redefined after STAMP: identical (the binding is unchanged)
#   C13     `. "$f"` above the definition: unresolved-source <path> <line>
#   C14     no lib source line: no-source-form
#   C15     the file sources std/log.sh above: --write deletes the definition only
#   C16     usage: unknown helper, missing dir, extra args, a helper mapped to
#           two files: rc 2, no file changed
#   C17     a read-only identical file under --write: rc 1, `error <path>`, the
#           other identical files are still written
#   C18     after --write, a dry run sees no definition (written=0), and
#           scratch_closure_list of a written file names bin/lib/std/log.sh
#   C19     a STAMP() line inside a heredoc is not a definition
#   C20     the only lib line has a fallback source: no-source-form
#   C21     the only lib line is below the definition: no-source-form
#   W1      `. "$H/bin/lib/other.sh" || exit 1` form: one std line at the old
#           position, no definition, bash -n passes, the script runs
#   W2      `$(dirname "$0")/lib/` form
#   W3      a second --write leaves every file byte-identical
#   W4      a file in bin/lib with `$(dirname "${BASH_SOURCE[0]}")/x.sh` lines
#   F1      the 5 config/std-codemod.d files; 4 empty markers; STAMP is mapped
#   F2      a 2nd fragment (STD_CODEMOD_MAP_DIR) maps a new helper, wave1 unedited;
#           a multi-line `case` body is identical to the one-line std body
#   N1      this PR changes no bin/ file but bin/lib/std/* and bin/std-codemod.sh
# Every non-identical fixture is compared with cmp against its pre-run copy.
# Run from anywhere: tests/std-codemod.bh-10695-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

CM="$DIR/bin/std-codemod.sh"
MAP="$DIR/config/std-codemod.d"
[ -x "$CM" ] && ok || { bad "no executable bin/std-codemod.sh"; echo "std-codemod.bh-10695: $PASS passed, $FAIL failed"; exit 1; }

# The fixture repo: bin/ holds the fixtures, bin/lib the libs they source.
# std/log.sh comes in with the closure helper (the real std libs).
R="$T/fx"; B="$R/bin"
mkdir -p "$B/lib"
scratch_install_closure bin/lib/std/log.sh "$R" >/dev/null || bad "fixture: scratch_install_closure rc=$?"
echo 'other_fn() { :; }' > "$B/lib/other.sh"
S="STAMP() { date -u '+%Y-%m-%d %H:%M:%SZ'; }"
HDR=$'#!/bin/bash\nH="${HARNESS:-${H:-}}"\n. "$H/bin/lib/other.sh" || exit 1'
fx() { printf '%s\n' "$2" > "$B/$1.sh"; }   # fx <name> <content>

fx c01 "$HDR"$'\n'"$S"$'\necho "$(STAMP) c01"'
fx c02 "$HDR"$'\n'"STAMP()  {   date -u '+%Y-%m-%d %H:%M:%SZ' ;  }   # stamp"
fx c03 "$HDR"$'\nSTAMP() {\n  # UTC stamp\n  date -u '"'+%Y-%m-%d %H:%M:%SZ'"$'\n}'
fx c04 "$HDR"$'\n'"function STAMP { date -u '+%Y-%m-%d %H:%M:%SZ'; }"
fx c05 "$HDR"$'\n'"STAMP() { date -u '+%F %TZ'; }"
fx c06 "$HDR"$'\n'"STAMP() { date -u -d \"@\$NOW\" '+%Y-%m-%d %H:%M:%SZ'; }"
fx c07 "$HDR"$'\n'"STAMP() { date -u '+%Y-%m-%d %H:%M:%SZ' 2>/dev/null || TZ=UTC printf '%(%Y-%m-%d %H:%M:%S)TZ' -1; }"
fx c08 "$HDR"$'\n'"STAMP() { date -u '+%Y-%m-%d #%H:%M:%SZ'; }"
fx c09 "$HDR"$'\nif true; then\n  '"$S"$'\nfi'
fx c10 "$HDR"$'\n'"$S"$'\n'"$S"
fx c11 "$HDR"$'\nsay() { echo "own $*"; }\n'"$S"$'\nsay hi'
fx c12 "$HDR"$'\n'"$S"$'\nsay() { echo "own $*"; }\nsay hi'
fx c13 $'#!/bin/bash\nH="${HARNESS:-${H:-}}"\n. "$H/bin/lib/other.sh" || exit 1\nf="$H/x.env"\n. "$f"\n'"$S"
fx c14 $'#!/bin/bash\n'"$S"$'\necho "$(STAMP)"'
fx c15 "$HDR"$'\n. "$H/bin/lib/std/log.sh" || exit 1\n'"$S"$'\necho "$(STAMP) c15"'
fx c19 "$HDR"$'\ncat > "$T/gen.sh" <<\'EOF\'\n'"$S"$'\nEOF'
fx c20 $'#!/bin/bash\nH="${HARNESS:-${H:-}}"\n. "$H/bin/lib/other.sh" 2>/dev/null || . "$(dirname "$0")/lib/other.sh"\n'"$S"
fx c21 $'#!/bin/bash\nH="${HARNESS:-${H:-}}"\n'"$S"$'\n. "$H/bin/lib/other.sh" || exit 1'
fx w2 $'#!/bin/bash\n. "$(dirname "$0")/lib/other.sh" || exit 1\n'"$S"$'\necho "$(STAMP) w2"'
fx ro "$HDR"$'\n'"$S"
fx none $'#!/bin/bash\necho "no helper here"'

mkdir -p "$T/pre"; cp -p "$B"/*.sh "$T/pre/"
st() { grep -E "^[a-z-]+ $B/$2\.sh( |$)" <<< "$1" | head -1 | cut -d' ' -f1; }   # st <out> <name>
line_of() { grep -E "^[a-z-]+ $B/$2\.sh( |$)" <<< "$1" | head -1; }

# --- dry run: statuses -------------------------------------------------------------
chmod 444 "$B/ro.sh"
out=$("$CM" STAMP "$B" 2>"$T/err"); rc=$?
[ "$rc" = 0 ] && ok || bad "dry run rc=$rc: $(cat "$T/err")"
for c in c01 c02 c03 c04 c12 c15 w2 ro; do
  [ "$(st "$out" "$c")" = identical ] && ok || bad "$c want identical, got '$(line_of "$out" "$c")'"
done
for c in c05 c06 c07 c08; do
  [ "$(st "$out" "$c")" = differs ] && ok || bad "$c want differs, got '$(line_of "$out" "$c")'"
done
grep -qF -- "-date -u '+%Y-%m-%d %H:%M:%SZ'" <<< "$out" && grep -qF -- "+date -u '+%F %TZ'" <<< "$out" \
  && ok || bad "C5 the diff of the bodies is not printed"
[ "$(st "$out" c09)" = nested ] && ok || bad "C9 want nested, got '$(line_of "$out" c09)'"
[ "$(st "$out" c10)" = multiple ] && ok || bad "C10 want multiple, got '$(line_of "$out" c10)'"
[ "$(line_of "$out" c11)" = "shadow $B/c11.sh say" ] && ok || bad "C11 want 'shadow ... say', got '$(line_of "$out" c11)'"
[ "$(line_of "$out" c13)" = "unresolved-source $B/c13.sh 5" ] && ok || bad "C13 want 'unresolved-source ... 5', got '$(line_of "$out" c13)'"
[ "$(st "$out" c14)" = no-source-form ] && ok || bad "C14 want no-source-form, got '$(line_of "$out" c14)'"
[ -z "$(line_of "$out" c19)" ] && ok || bad "C19 a heredoc line read as a definition: '$(line_of "$out" c19)'"
[ "$(st "$out" c20)" = no-source-form ] && ok || bad "C20 want no-source-form, got '$(line_of "$out" c20)'"
[ "$(st "$out" c21)" = no-source-form ] && ok || bad "C21 want no-source-form, got '$(line_of "$out" c21)'"
[ -z "$(line_of "$out" none)" ] && ok || bad "a file with no helper is printed"
want="std-codemod: STAMP $B identical=8 differs=4 nested=1 multiple=1 shadow=1 unresolved=1 no-form=3 written=0"
[ "$(tail -1 <<< "$out")" = "$want" ] && ok || bad "summary want [$want] got [$(tail -1 <<< "$out")]"
for f in "$T"/pre/*.sh; do
  cmp -s "$f" "$B/${f##*/}" && ok || bad "a dry run changed ${f##*/}"
done

# --- C16 usage refusals ------------------------------------------------------------
for args in "NOPE $B" "STAMP $T/no-such-dir" "STAMP $B --write extra" "STAMP $B --force" "STAMP"; do
  # shellcheck disable=SC2086 # the args are split on purpose
  "$CM" $args >/dev/null 2>&1; rc=$?
  [ "$rc" = 2 ] && ok || bad "C16 '$args' rc=$rc want 2"
done
mkdir -p "$T/map2"; cp "$MAP/wave1-std-library.tsv" "$T/map2/"
printf 'STAMP\tint.sh\n' > "$T/map2/wave9-clash.tsv"
STD_CODEMOD_MAP_DIR="$T/map2" "$CM" STAMP "$B" --write >/dev/null 2>&1; rc=$?
[ "$rc" = 2 ] && ok || bad "C16 a helper mapped to two files rc=$rc want 2"
for f in "$T"/pre/*.sh; do
  cmp -s "$f" "$B/${f##*/}" && ok || bad "C16 a refused run changed ${f##*/}"
done

# --- --write -----------------------------------------------------------------------
out=$("$CM" STAMP "$B" --write 2>"$T/err"); rc=$?
[ "$rc" = 1 ] && ok || bad "C17 --write with a read-only identical file rc=$rc want 1"
grep -qx "error $B/ro.sh" <<< "$out" && ok || bad "C17 no 'error <path>' line for ro.sh"
cmp -s "$T/pre/ro.sh" "$B/ro.sh" && ok || bad "C17 the read-only file changed"
grep -q 'written=7$' <<< "$(tail -1 <<< "$out")" && ok || bad "C17 want written=7 (the other identical files): $(tail -1 <<< "$out")"
for c in c05 c06 c07 c08 c09 c10 c11 c13 c14 c19 c20 c21 none; do
  cmp -s "$T/pre/$c.sh" "$B/$c.sh" && ok || bad "$c is not byte-identical after --write"
done
for c in c01 c02 c03 c04 c12 c15 w2; do
  n=$(grep -cE '^(function )?STAMP' "$B/$c.sh")
  [ "$n" = 0 ] && ok || bad "$c still defines STAMP after --write"
  [ "$(grep -c 'lib/std/log.sh' "$B/$c.sh")" = 1 ] && ok || bad "$c want exactly 1 std source line, got $(grep -c 'lib/std/log.sh' "$B/$c.sh")"
  bash -n "$B/$c.sh" && ok || bad "$c fails bash -n after --write"
done
# W1: the line in the file's form, at the old position (line 4, after the header).
[ "$(sed -n 4p "$B/c01.sh")" = '. "$H/bin/lib/std/log.sh" || exit 1' ] && ok || bad "W1 line 4 is '$(sed -n 4p "$B/c01.sh")'"
[ "$(wc -l < "$B/c01.sh")" = "$(wc -l < "$T/pre/c01.sh")" ] && ok || bad "W1 line count changed"
o=$(PATH="$PATH" H="$R" bash "$B/c01.sh" 2>&1); rc=$?
[ "$rc" = 0 ] && [[ $o =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9:]{8}Z\ c01$ ]] && ok || bad "W1 the written script rc=$rc out=[$o]"
# W2
[ "$(sed -n 3p "$B/w2.sh")" = '. "$(dirname "$0")/lib/std/log.sh" || exit 1' ] && ok || bad "W2 line 3 is '$(sed -n 3p "$B/w2.sh")'"
o=$(bash "$B/w2.sh" 2>&1); rc=$?
[ "$rc" = 0 ] && [[ $o == *Z\ w2 ]] && ok || bad "W2 the written script rc=$rc out=[$o]"
# C15: only the definition goes; the existing std line stays the only one.
[ "$(wc -l < "$B/c15.sh")" = $(( $(wc -l < "$T/pre/c15.sh") - 1 )) ] && ok || bad "C15 want one line fewer"
o=$(H="$R" bash "$B/c15.sh" 2>&1); rc=$?
[ "$rc" = 0 ] && [[ $o == *Z\ c15 ]] && ok || bad "C15 the written script rc=$rc out=[$o]"
# C12: the later say is still the file's own.
[ "$(H="$R" bash "$B/c12.sh" 2>&1)" = "own hi" ] && ok || bad "C12 say no longer binds to the file's own body"
# C3 multi-line: all 4 definition lines became 1.
[ "$(wc -l < "$B/c03.sh")" = $(( $(wc -l < "$T/pre/c03.sh") - 3 )) ] && ok || bad "C3 the multi-line body was not removed whole"

# --- C18 / W3 a second --write -----------------------------------------------------
chmod 644 "$B/ro.sh"; rm -f "$B/ro.sh"
mkdir -p "$T/post"; cp -p "$B"/*.sh "$T/post/"
out=$("$CM" STAMP "$B" --write 2>&1); rc=$?
[ "$rc" = 0 ] && ok || bad "W3 second --write rc=$rc"
grep -q ' identical=0 .* written=0$' <<< "$(tail -1 <<< "$out")" && ok || bad "C18 second run: $(tail -1 <<< "$out")"
grep -q "^identical " <<< "$out" && bad "C18 a written file is still identical" || ok
for f in "$T"/post/*.sh; do
  cmp -s "$f" "$B/${f##*/}" && ok || bad "W3 second --write changed ${f##*/}"
done
L=$(SCRATCH_CLOSURE_REPO="$R" scratch_closure_list bin/c01.sh); rc=$?
[ "$rc" = 0 ] && grep -qx bin/lib/std/log.sh <<< "$L" && ok || bad "C18 scratch_closure_list of the written file lacks std/log.sh: rc=$rc [$L]"

# --- W4 a file in bin/lib -------------------------------------------------------------
LB="$T/fx2/bin/lib"; mkdir -p "$LB"
echo 'peer_fn() { :; }' > "$LB/peer.sh"
printf '%s\n' '#!/bin/bash' '. "$(dirname "${BASH_SOURCE[0]}")/peer.sh"' "$S" > "$LB/w4.sh"
out=$("$CM" STAMP "$LB" --write 2>&1); rc=$?
[ "$rc" = 0 ] && grep -qx "identical $LB/w4.sh" <<< "$out" && ok || bad "W4 rc=$rc out=[$out]"
[ "$(sed -n 3p "$LB/w4.sh")" = '. "$(dirname "${BASH_SOURCE[0]}")/std/log.sh"' ] && ok || bad "W4 line 3 is '$(sed -n 3p "$LB/w4.sh")'"

# --- F1 the fragment dir ---------------------------------------------------------------
for f in "$DIR/config/std-codemod.d/wave1-std-library.tsv" "$MAP/wave2-log-bin-top.tsv" "$MAP/wave3-log-bin-lib.tsv" \
         "$MAP/wave4-knob-int.tsv" "$MAP/wave5-tmp-shellcheck.tsv"; do
  [ -f "$f" ] && ok || bad "F1 no ${f#"$DIR"/}"
done
for w in wave2-log-bin-top wave3-log-bin-lib wave4-knob-int wave5-tmp-shellcheck; do
  [ -f "$MAP/$w.tsv" ] && [ ! -s "$MAP/$w.tsv" ] && ok || bad "F1 $w.tsv is not an empty marker"
done
for h in STAMP log say die; do
  grep -qxP "$h\tlog.sh" "$MAP/wave1-std-library.tsv" && ok || bad "F1 wave1 has no '$h<TAB>log.sh' row"
done

# --- F2 a later wave adds its own fragment -----------------------------------------------
mkdir -p "$T/map3" "$T/fx3/lib"; cp -p "$MAP"/*.tsv "$T/map3/"; echo 'other_fn() { :; }' > "$T/fx3/lib/other.sh"
printf 'std_is_int\tint.sh\n' > "$T/map3/wave4-knob-int.tsv"
printf '%s\n' '#!/bin/bash' '. "$(dirname "$0")/lib/other.sh"' \
  "std_is_int() { case \"\${1:-}\" in ''|*[!0-9]*) return 1 ;; esac; return 0; }" > "$T/fx3/f2.sh"
# The same body over 5 lines: a newline after `in` and `;;` is a blank, after
# `esac` it is a `;`, so this is identical too.
printf '%s\n' '#!/bin/bash' '. "$(dirname "$0")/lib/other.sh"' 'std_is_int() {' '  case "${1:-}" in' \
  "    ''|*[!0-9]*) return 1 ;;" '  esac' '  return 0' '}' > "$T/fx3/f2b.sh"
out=$(STD_CODEMOD_MAP_DIR="$T/map3" "$CM" std_is_int "$T/fx3" 2>&1); rc=$?
[ "$rc" = 0 ] && grep -qx "identical $T/fx3/f2.sh" <<< "$out" && ok || bad "F2 rc=$rc out=[$out]"
grep -qx "identical $T/fx3/f2b.sh" <<< "$out" && ok || bad "F2 the multi-line case body is not identical: [$out]"
cmp -s "$T/map3/wave1-std-library.tsv" "$MAP/wave1-std-library.tsv" && ok || bad "F2 wave1 was edited"
"$CM" std_is_int "$T/fx3" >/dev/null 2>&1; rc=$?
[ "$rc" = 2 ] && ok || bad "F2 the real map has no std_is_int row in wave 1: rc=$rc want 2"

# --- N1 the PR adds std, it converts nothing in bin/ ------------------------------------
# pr-scoped: ok N1 reads this PR's own range and skips below when it holds no BH-10695 commit
own=$(git -C "$DIR" log --format=%s origin/main..HEAD 2>/dev/null | grep 'BH-10695')
if [ -n "$own" ]; then
  other=$(git -C "$DIR" log --format= --name-only --grep 'BH-10695' origin/main..HEAD -- bin/ | sort -u | grep -vE '^bin/(lib/std/[^/]+\.sh|std-codemod\.sh)$')   # own-slice: bin/lib/std/ bin/std-codemod.sh
  [ -z "$other" ] && ok || bad "N1 this PR changes other bin/ files: $(tr '\n' ' ' <<< "$other")"
else
  echo "N1 skip: origin/main..HEAD holds no BH-10695 commit"
fi

echo "std-codemod.bh-10695: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
