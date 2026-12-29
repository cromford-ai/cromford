#!/bin/bash
# tests/typed-value.bh-11948-test.sh — BH-11961: bin/lib/typed-value.sh.
#
#   V1 tv_is: the accept and refuse table of every type, plus a newline and a
#      tab case per type and an unknown type.
#   V2 tv_or: the value, or the default.
#   V3 tv_env: keeps a good value, replaces a bad one, keeps the export flag,
#      writes one stderr line with the name and the type and never the value,
#      and refuses a NAME that is not a shell name with rc 2.
#   V4 the refused payloads never ran.
#
# Run: bash tests/typed-value.bh-11948-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want '$3', got '$2'"; fi; }
[ -r "$DIR/bin/lib/typed-value.sh" ] || { echo "FAIL: bin/lib/typed-value.sh is missing"; exit 1; }
# shellcheck disable=SC1091
. "$DIR/bin/lib/typed-value.sh"

M="$T/marker"
NL=$'\n'; TAB=$'\t'
yes_() { local t="$1" v; shift; for v in "$@"; do if tv_is "$t" "$v"; then ok; else bad "V1 $t must accept '$v'"; fi; done; }
no_()  { local t="$1" v; shift; for v in "$@"; do if tv_is "$t" "$v"; then bad "V1 $t must refuse '$v'"; else ok; fi; done; }
rep() { local s; printf -v s '%*s' "$2" ''; printf '%s' "${s// /$1}"; }

# --- V1
yes_ int 0 5 -1 3600 123456789012345
no_  int '' 08 1.5 ' 5' '5 ' 5s 1e3 1e21 0x10 -0x1 -- - +5 "a[\$(touch $M)]" "1${NL}\$(touch $M)" "5$NL" "5$TAB" 1234567890123456
yes_ float 0.5 300 -1.25 0 0.123456789
no_  float '' .5 1. nan inf 1e3 01.5 0.1234567890 "1 or __import__('os')" "0.5${NL}1" "0.5$TAB"
yes_ slug cromford BH-11961 a.b_c 7 "$(rep a 128)"
no_  slug '' ../x .hidden -rf 'a b' a/b a..b "$(rep a 129)" "a${NL}b" "a$TAB" $'\xc3\xa9'
yes_ path /data/x a/b.c node_modules a..b/c a/-x @scope/pkg+1
no_  path '' ../x a/../b a/.. .. -x 'a b' 'a;b' "a\$(id)" "a${NL}b" "a$TAB"
S40=$(rep a 40)
yes_ sha40 "$S40" 0123456789abcdef0123456789abcdef01234567
no_  sha40 '' 0123456789ab "${S40}a" "$(rep A 40)" --output=/x "$(rep g 40)" "$S40$NL" "$S40$TAB"
U300="https://x.co/$(rep a 287)"
eq "V1 fixture length" "${#U300}" 300
yes_ url https://x.co https://x.co/ 'https://x.co:8443/a~b' "$U300"
no_  url '' http://x.co https://u:p@x.co https://u@x.co 'https://x.co/?q=1' 'https://x.co/#f' "https://x.co/\$(id)" \
     "https://x.co/'a'" 'https://x.co/"a"' 'https://x.co/a b' https:// https://x.co:123456/ "${U300}a" "https://x.co$NL" "https://x.co$TAB"
if tv_is enum warn off warn on; then ok; else bad "V1 enum must accept an allowed word"; fi
if tv_is enum war off warn on; then bad "V1 enum accepted a prefix"; else ok; fi
if tv_is enum WARN off warn on; then bad "V1 enum accepted another case"; else ok; fi
if tv_is enum warn; then bad "V1 enum accepted a word with no list"; else ok; fi
if tv_is enum "off warn" off warn; then bad "V1 enum accepted two words"; else ok; fi
if tv_is enum '*' off warn; then bad "V1 enum accepted a glob"; else ok; fi
if tv_is enum "warn$NL" off warn "warn$NL"; then bad "V1 enum accepted a newline"; else ok; fi
if tv_is enum "warn$TAB" "warn$TAB"; then bad "V1 enum accepted a tab"; else ok; fi
no_ nosuchtype 5
no_ '' 5
( tv_is ) && bad "V1 no arguments must be rc 1" || ok

# --- V2
eq "V2 good value"  "$(tv_or int 7 3)" 7
eq "V2 bad value"   "$(tv_or int "a[\$(touch $M)]" 3)" 3
eq "V2 empty value" "$(tv_or int '' 3)" 3
eq "V2 enum good"   "$(tv_or enum on off on off)" on
eq "V2 enum bad"    "$(tv_or enum maybe off on off)" off

# --- V3
TVX=12; tv_env int TVX 5 2>"$T/e"; rc=$?
eq "V3 good value kept" "$TVX/$rc/$(cat "$T/e")" "12/0/"
TVX="BASH_VERSINFO[\$(touch $M)]"; tv_env int TVX 5 2>"$T/e"; rc=$?
eq "V3 bad value replaced" "$TVX/$rc" "5/0"
eq "V3 one stderr line" "$(grep -c . "$T/e")" 1
E=$(cat "$T/e")
case "$E" in *TVX*int*) ok ;; *) bad "V3 the line must name the variable and the type: '$E'" ;; esac
case "$E" in *BASH_VERSINFO*|*touch*) bad "V3 the line holds the value: '$E'" ;; *) ok ;; esac
unset TVX; tv_env int TVX 5 2>"$T/e"; eq "V3 unset takes the default, no line" "$TVX/$(cat "$T/e")" "5/"
TVX=""; tv_env int TVX 5 2>"$T/e"; eq "V3 empty takes the default, no line" "$TVX/$(cat "$T/e")" "5/"
TVX=nope; tv_env enum TVX off on off 2>/dev/null; eq "V3 enum list" "$TVX" off
export TVE=bad; tv_env int TVE 9 2>/dev/null; eq "V3 the export flag stays" "$(bash -c 'printf %s "${TVE-}"')" 9
for n in "a[\$(touch $M)]" '' 1a 'a b' a-b "a${NL}b"; do
  tv_env int "$n" 5 2>/dev/null; eq "V3 NAME '$n'" "$?" 2
done

# --- V4
if [ -e "$M" ]; then bad "V4 a payload ran"; else ok; fi

echo "typed-value.bh-11948: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
