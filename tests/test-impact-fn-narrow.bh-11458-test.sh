#!/bin/bash
# tests/test-impact-fn-narrow.bh-11458-test.sh — BH-11458: A CHANGED FUNCTION
# SELECTS ITS CALLERS, NOT EVERY SUITE THAT CAN LOAD THE FILE.
#
# bin/lib/test-impact-fn-reach.sh (BH-7288) narrows a bin/lib/*.sh change by
# function. Under the knob TI_FN_NARROW (unset, empty or 1 = on; 0 = the
# BH-7288 rule exactly; any other value = off, with one log line) it also
# covers bin/*.sh (not bin/test-impact.sh), and a function added or removed
# between base and head (a rename too) falls back to the file-wide rows.
#
# Every case drives the real bin/test-impact.sh against a scratch git repo,
# except N5's direct fnr_eligible probe.
#   N1   a wide_beta_fn body: its namers only; the bin/lib directory scan
#        suite is dropped (no directory keep under the knob), kept at knob 0
#   N1b  the impact reason ends `; fn-reach left out <n>`, n = the file-wide
#        (TI_FN_REACH=0) count minus the narrowed count
#   N2   a top-level line: fallback, the knob-0 set, no left-out suffix
#   N3   a renamed function: fallback (function removed), the file-wide set
#   N3a  an added function: fallback (function added), the file-wide set
#   N3r  a removed function: fallback (function removed), the file-wide set
#   N3m  a moved function (same name both sides): narrows
#   N3s  a short-named changed function: fallback (short name), as before
#   N5   eligibility: bin/svc.sh yes; bin/test-impact.sh, bin/sub/x.sh no
#   N5a  a bin/svc.sh function body: only the sourcers that name it or a caller
#   N5b  a function the main guard calls: fallback (top-level call)
#   N5c  a "cmd_$1" dispatch: fallback (dynamic call)
#   N5d  "$x" as an argument is not a dynamic call
#   N6   a --changed batch replay with TI_NAMED_BASE: the N1 set
#   N7   --changed with no base: fallback (no base), the file-wide set
#   N8   nightly / schedule ci-select over the N1 diff: every suite, the
#        full reason, no fn-reach pass (pull_request control narrows)
#   N9   --why names the function: one fn row per kept suite and changed f
#   N10  an unknown knob value: one fn-narrow: off line, the knob-0 output
#   N11  a comment-only bin/svc.sh change: comment only, no fn rows
#   N12  a failing fn-reach lib: fallback (lib failed), the file-wide set
#
# Self-contained: no network, no secrets, no clock read.
set -uo pipefail
DIR=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1

TI="$DIR/bin/test-impact.sh"
LIB="$DIR/bin/lib/test-impact-fn-reach.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

command -v git >/dev/null || { echo "test-impact-fn-narrow-11458: git is required"; exit 2; }
# The default (knob on) is what this suite pins: start from a clean env.
unset TI_FN_NARROW TI_FN_REACH TI_NAMED_BASE

# ── the scratch repository ──────────────────────────────────────────────────
R="$T/repo"
mkdir -p "$R/bin/lib" "$R/bin/sub" "$R/tests"
cat > "$R/bin/lib/wide.sh" <<'SH'
#!/bin/bash
wide_alpha_fn() {
  echo alpha
}
wide_beta_fn() {
  echo beta
}
wide_gamma_fn() {
  wide_alpha_fn
  echo gamma
}
ok() { :; }
SH
cat > "$R/bin/svc.sh" <<'SH'
#!/bin/bash
svc_alpha_fn() {
  echo svc alpha
}
svc_beta_fn() {
  svc_alpha_fn
  echo "$SVC_X"
}
svc_main_fn() {
  echo svc main
}
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  svc_main_fn
fi
SH
cat > "$R/bin/tool.sh" <<'SH'
#!/bin/bash
. "$(dirname "$0")/lib/wide.sh"
wide_alpha_fn
SH
cat > "$R/bin/disp.sh" <<'SH'
#!/bin/bash
cmd_hello_fn() {
  echo hello
}
"cmd_$1"
SH
cat > "$R/bin/sub/x.sh" <<'SH'
#!/bin/bash
echo sub
SH
for i in $(seq -w 1 20); do
  case "$i" in
    01|02|03) call=wide_alpha_fn ;;
    04|05)    call=wide_beta_fn ;;
    06)       call=wide_gamma_fn ;;
    *)        call="echo src" ;;
  esac
  cat > "$R/tests/src-$i-test.sh" <<SH
#!/bin/bash
DIR=\$(cd "\$(dirname "\$0")/.." && pwd)
. "\$DIR/bin/lib/wide.sh"
$call
SH
done
for i in $(seq -w 1 10); do
  case "$i" in
    01|02) call=svc_alpha_fn ;;
    03)    call=svc_beta_fn ;;
    *)     call="echo svc" ;;
  esac
  cat > "$R/tests/svc-src-$i-test.sh" <<SH
#!/bin/bash
DIR=\$(cd "\$(dirname "\$0")/.." && pwd)
. "\$DIR/bin/svc.sh"
$call
SH
done
cat > "$R/tests/tool-test.sh" <<'SH'
#!/bin/bash
DIR=$(cd "$(dirname "$0")/.." && pwd)
bash "$DIR/bin/tool.sh" >/dev/null
SH
cat > "$R/tests/disp-test.sh" <<'SH'
#!/bin/bash
DIR=$(cd "$(dirname "$0")/.." && pwd)
bash "$DIR/bin/disp.sh" hello_fn >/dev/null
SH
cat > "$R/tests/scan-test.sh" <<'SH'
#!/bin/bash
DIR=$(cd "$(dirname "$0")/.." && pwd)
grep -rn x "$DIR/bin/lib" >/dev/null
SH
cat > "$R/tests/pin-text-test.sh" <<'SH'
#!/bin/bash
DIR=$(cd "$(dirname "$0")/.." && pwd)
grep -c wide "$DIR/bin/lib/wide.sh"
SH
gitc() { git -C "$R" -c user.email=t@example.com -c user.name=t "$@"; }
export GIT_AUTHOR_DATE='2026-12-05T00:00:00Z' GIT_COMMITTER_DATE='2026-12-05T00:00:00Z'
gitc init -q; gitc add -A; gitc commit -qm base
BASE=$(git -C "$R" rev-parse HEAD)

# sel <label> [env...] — plain select and --why over BASE..HEAD, both kept.
sel() {
  local label="$1"; shift
  env "$@" "$TI" --root "$R" select "$BASE..HEAD" > "$T/$label.sel" 2> "$T/$label.err"
  env "$@" "$TI" --root "$R" select "$BASE..HEAD" --why > "$T/$label.why" 2>> "$T/$label.err"
}
has()    { grep -qxF "$2" "$T/$1.sel"; }
srcn()   { grep -c '^tests/src-' "$T/$1.sel"; }
errhas() { grep -qF -- "$2" "$T/$1.err"; }
reset_base() { gitc reset -q --hard "$BASE"; }
commit() { gitc add -A; gitc commit -qm "$1"; }
show() { tr '\n' ' ' < "$T/$1.sel"; echo "| $(grep -E '^(fn-|impact:)' "$T/$1.err" | tr '\n' ' ')"; }
# same_sel <a> <b> <what> — two runs selected the same suites.
same_sel() { cmp -s "$T/$1.sel" "$T/$2.sel" && ok || bad "$3: the select must equal the $2 run ($(diff "$T/$1.sel" "$T/$2.sel" | head -4 | tr '\n' ' '))"; }

# ── N1: a function body change selects its namers, not the directory scan ──
# wide_beta_fn is named by src-04/05 only; nothing calls it. scan-test.sh
# only greps the bin/lib directory: the BH-7288 directory keep held it.
reset_base
sed -i 's/echo beta$/echo beta changed/' "$R/bin/lib/wide.sh"; commit N1
sel N1; sel N1off TI_FN_NARROW=0
errhas N1 'fn-reach: bin/lib/wide.sh: kept' && ok || bad "N1: a wide_beta_fn body change must narrow (got: $(show N1))"
[ "$(srcn N1)" -eq 2 ] && has N1 tests/src-04-test.sh && has N1 tests/src-05-test.sh && ok \
  || bad "N1: only the namers src-04/05 of the src- sourcers stay (got: $(show N1))"
has N1 tests/scan-test.sh && bad "N1: the bin/lib directory scan suite must be dropped with the knob on (got: $(show N1))" || ok
has N1off tests/scan-test.sh && ok || bad "N1: with TI_FN_NARROW=0 the directory keep holds the scan suite (got: $(show N1off))"
grep -q . <<<"$(awk -F'\t' '$1 == "tests/scan-test.sh"' "$T/N1.why")" && bad "N1: --why must have no row for the scan suite" || ok

# ── N1b: the safety count on the impact line ────────────────────────────────
# The reason (read with ci-plan's own sed) ends `; fn-reach left out <n>`,
# and n is the file-wide count (TI_FN_REACH=0, the why rows before fnr_apply)
# minus the narrowed count. The knob-0 run prints no suffix.
sel N1wide TI_FN_REACH=0
reason() { sed -n 's/^impact: [0-9]* of [0-9]* suites (\(.*\))$/\1/p' "$T/$1.err" | head -1; }
r1=$(reason N1)
nl=$(printf '%s\n' "$r1" | sed -n 's/.*; fn-reach left out \([0-9][0-9]*\)$/\1/p')
want=$(( $(grep -c . "$T/N1wide.sel") - $(grep -c . "$T/N1.sel") ))
case "$r1" in selected:*) ok ;; *) bad "N1b: the reason must start with 'selected:' (got: $r1)" ;; esac
[ -n "$nl" ] && [ "$nl" -eq "$want" ] && [ "$want" -gt 0 ] && ok \
  || bad "N1b: the reason must end '; fn-reach left out $want' (got: $r1)"
[ "$(grep -c '; fn-reach left out ' "$T/N1.err")" -eq 2 ] && ok || bad "N1b: both select runs (plain and --why) carry the suffix"
grep -q 'fn-reach left out' "$T/N1off.err" && bad "N1b: TI_FN_NARROW=0 prints no suffix (got: $(reason N1off))" || ok
grep -q 'fn-reach left out' "$T/N1wide.err" && bad "N1b: TI_FN_REACH=0 prints no suffix (got: $(reason N1wide))" || ok

# ── N2: one top-level line falls back, the knob-0 set, no suffix ────────────
reset_base
printf 'WIDE_TOP=1\n' >> "$R/bin/lib/wide.sh"; commit N2
sel N2; sel N2off TI_FN_NARROW=0
same_sel N2 N2off N2
errhas N2 'fn-reach: fallback (top-level change' && ok || bad "N2: a top-level line must fall back (got: $(show N2))"
grep -q 'fn-reach left out' "$T/N2.err" && bad "N2: a fallback prints no left-out suffix (got: $(reason N2))" || ok

# ── N3: a renamed function falls back to the file-wide set ──────────────────
reset_base
sed -i 's/wide_beta_fn/wide_beta_new/' "$R/bin/lib/wide.sh" "$R/tests/src-04-test.sh" "$R/tests/src-05-test.sh"; commit N3
sel N3; sel N3wide TI_FN_REACH=0; sel N3off TI_FN_NARROW=0
errhas N3 'fn-reach: fallback (function removed wide_beta_fn: bin/lib/wide.sh)' && ok \
  || bad "N3: a rename must fall back as 'function removed wide_beta_fn' (got: $(show N3))"
same_sel N3 N3wide N3
[ "$(srcn N3)" -eq 20 ] && ok || bad "N3: the file-wide set keeps all 20 sourcers (got $(srcn N3))"
# Not vacuous: the BH-7288 rule (knob 0) narrows the same rename.
[ "$(srcn N3off)" -lt 20 ] && ok || bad "N3: with TI_FN_NARROW=0 a rename still narrows by name (got $(srcn N3off))"

# ── N3a: an added function falls back ───────────────────────────────────────
reset_base
printf 'wide_delta_fn() {\n  echo delta\n}\n' >> "$R/bin/lib/wide.sh"; commit N3a
sel N3a; sel N3awide TI_FN_REACH=0; sel N3aoff TI_FN_NARROW=0
errhas N3a 'fn-reach: fallback (function added wide_delta_fn: bin/lib/wide.sh)' && ok \
  || bad "N3a: a new function must fall back as 'function added wide_delta_fn' (got: $(show N3a))"
same_sel N3a N3awide N3a
[ "$(srcn N3aoff)" -lt 20 ] && ok || bad "N3a: with TI_FN_NARROW=0 an added function still narrows (got $(srcn N3aoff))"

# ── N3r: a removed function falls back ──────────────────────────────────────
reset_base
sed -i '/^wide_beta_fn() {$/,/^}$/d' "$R/bin/lib/wide.sh"; commit N3r
sel N3r; sel N3rwide TI_FN_REACH=0; sel N3roff TI_FN_NARROW=0
errhas N3r 'fn-reach: fallback (function removed wide_beta_fn: bin/lib/wide.sh)' && ok \
  || bad "N3r: a removed function must fall back as 'function removed wide_beta_fn' (got: $(show N3r))"
same_sel N3r N3rwide N3r
[ "$(srcn N3roff)" -eq 2 ] && ok || bad "N3r: with TI_FN_NARROW=0 a removed function selects its 2 namers (got $(srcn N3roff))"

# ── N3m: a moved function (same name on both sides) narrows ─────────────────
reset_base
cat > "$R/bin/lib/wide.sh" <<'SH'
#!/bin/bash
wide_alpha_fn() {
  echo alpha
}
wide_gamma_fn() {
  wide_alpha_fn
  echo gamma
}
wide_beta_fn() {
  echo beta
}
ok() { :; }
SH
commit N3m
sel N3m
errhas N3m 'fn-reach: bin/lib/wide.sh: kept' && ok || bad "N3m: a moved function is not added or removed and must narrow (got: $(show N3m))"
errhas N3m 'function added' && bad "N3m: a move must not read as an added function" || ok

# ── N3s: a short-named changed function stays a fallback ────────────────────
reset_base
sed -i 's/^ok() { :; }$/ok() { : changed; }/' "$R/bin/lib/wide.sh"; commit N3s
sel N3s
errhas N3s 'fn-reach: fallback (short name ok: bin/lib/wide.sh)' && [ "$(srcn N3s)" -eq 20 ] && ok \
  || bad "N3s: a changed short-named function must fall back (got $(srcn N3s): $(show N3s))"

# ── N5: eligibility ─────────────────────────────────────────────────────────
elig() ( # <path> [env...] — rc of fnr_eligible in a clean shell
  p="$1"; shift
  env -u TI_FN_NARROW "$@" bash -c '. "$1" || exit 9; fnr_eligible "$2"' _ "$LIB" "$p"
)
elig bin/svc.sh TI_NAMED_BASE=x;        [ $? -eq 0 ] && ok || bad "N5: bin/svc.sh is eligible with the knob unset (default on)"
elig bin/svc.sh TI_NAMED_BASE=x TI_FN_NARROW=1; [ $? -eq 0 ] && ok || bad "N5: bin/svc.sh is eligible with TI_FN_NARROW=1"
elig bin/svc.sh TI_NAMED_BASE=x TI_FN_NARROW=; [ $? -eq 0 ] && ok || bad "N5: an empty TI_FN_NARROW is on"
elig bin/svc.sh TI_NAMED_BASE=x TI_FN_NARROW=0; [ $? -eq 1 ] && ok || bad "N5: with TI_FN_NARROW=0 bin/svc.sh is not eligible (the BH-7288 rule)"
elig bin/svc.sh TI_NAMED_BASE=x TI_FN_NARROW=maybe; [ $? -eq 1 ] && ok || bad "N5: an unknown TI_FN_NARROW value is off"
elig bin/svc.sh;                        [ $? -eq 1 ] && ok || bad "N5: no base, not eligible"
elig bin/svc.sh TI_NAMED_BASE=x TI_FN_REACH=0; [ $? -eq 1 ] && ok || bad "N5: TI_FN_REACH=0 turns all of fn-reach off"
elig bin/test-impact.sh TI_NAMED_BASE=x; [ $? -eq 1 ] && ok || bad "N5: the selector's own script must not be eligible"
elig bin/sub/x.sh TI_NAMED_BASE=x;      [ $? -eq 1 ] && ok || bad "N5: bin/sub/x.sh is not eligible"
elig bin/svc.md TI_NAMED_BASE=x;        [ $? -eq 1 ] && ok || bad "N5: a non-.sh bin path is not eligible"
elig bin/lib/wide.sh TI_NAMED_BASE=x;   [ $? -eq 0 ] && ok || bad "N5: a lib path stays eligible"
elig bin/lib/test-impact-fn-reach.sh TI_NAMED_BASE=x; [ $? -eq 1 ] && ok || bad "N5: the fn-reach lib itself stays not eligible"
# Through the real selector: a bin/svc.sh body change reaches fn-reach with
# the knob on, and prints no fn-reach: line with the knob at 0.
reset_base
sed -i 's/echo svc main/echo svc main changed/' "$R/bin/svc.sh"; commit N5
sel N5; sel N5off TI_FN_NARROW=0
errhas N5 'bin/svc.sh' && grep -q '^fn-reach: .*bin/svc.sh' "$T/N5.err" && ok \
  || bad "N5: a bin/svc.sh change must reach fn-reach with the knob on (got: $(show N5))"
grep -q '^fn-' "$T/N5off.err" && bad "N5: with TI_FN_NARROW=0 a bin/svc.sh change prints no fn- line (got: $(show N5off))" || ok
reset_base
sed -i 's/^echo sub$/echo sub changed/' "$R/bin/sub/x.sh"; commit N5s
"$TI" --root "$R" select "$BASE..HEAD" > "$T/N5s.sel" 2> "$T/N5s.err"
grep -q '^fn-reach: .*bin/sub/x.sh' "$T/N5s.err" && bad "N5: bin/sub/x.sh must print no fn-reach: line (got: $(show N5s))" || ok

# ── N5a: a bin/svc.sh function body: only the sourcers that reach it ──────
# svc_alpha_fn is named by svc-src-01/02 and called by svc_beta_fn (same file),
# which svc-src-03 names. svc-src-04..10 only source the script.
reset_base
sed -i 's/echo svc alpha/echo svc alpha changed/' "$R/bin/svc.sh"; commit N5a
sel N5a; sel N5aoff TI_FN_NARROW=0
errhas N5a 'fn-reach: bin/svc.sh: kept 3 of 10 sourcer suite(s)' && ok \
  || bad "N5a: a bin/svc.sh function body must narrow to 3 of 10 sourcers (got: $(show N5a))"
for i in 01 02 03; do has N5a "tests/svc-src-$i-test.sh" && ok || bad "N5a: svc-src-$i names svc_alpha_fn or its caller svc_beta_fn and must stay"; done
for i in 04 05 06 07 08 09 10; do has N5a "tests/svc-src-$i-test.sh" && bad "N5a: svc-src-$i only sources bin/svc.sh and must be dropped" || ok; done
[ "$(grep -c '^tests/svc-src-' "$T/N5aoff.sel")" -eq 10 ] && ok || bad "N5a: with TI_FN_NARROW=0 every sourcer stays (got $(grep -c '^tests/svc-src-' "$T/N5aoff.sel"))"

# ── N5b: a function the main guard calls falls back ─────────────────────────
reset_base
sed -i 's/echo svc main$/echo svc main changed/' "$R/bin/svc.sh"; commit N5b
sel N5b; sel N5bwide TI_FN_REACH=0
errhas N5b 'fn-reach: fallback (top-level call of svc_main_fn: bin/svc.sh)' && ok \
  || bad "N5b: a main-guard call must fall back as 'top-level call of svc_main_fn' (got: $(show N5b))"
same_sel N5b N5bwide N5b

# ── N5c: a "cmd_$1" dispatch in the script falls back ───────────────────────
reset_base
sed -i 's/echo hello$/echo hello changed/' "$R/bin/disp.sh"; commit N5c
sel N5c; sel N5cwide TI_FN_REACH=0
errhas N5c 'fn-reach: fallback (dynamic call at line 5: bin/disp.sh)' && ok \
  || bad "N5c: a \"cmd_\$1\" dispatch must fall back as 'dynamic call at line 5' (got: $(show N5c))"
same_sel N5c N5cwide N5c
has N5c tests/disp-test.sh && ok || bad "N5c: the dispatch suite must stay (got: $(show N5c))"

# ── N5d: "$x" as an argument is not a dynamic call ──────────────────────────
# svc_beta_fn holds `echo "$SVC_X"`; its body change narrows.
reset_base
sed -i 's/^  echo "\$SVC_X"$/  echo "$SVC_X" changed/' "$R/bin/svc.sh"; commit N5d
sel N5d
errhas N5d 'fn-reach: bin/svc.sh: kept 1 of 10 sourcer suite(s)' && ok \
  || bad "N5d: echo \"\$x\" is not a command word; svc_beta_fn must narrow to svc-src-03 (got: $(show N5d))"
errhas N5d 'dynamic call' && bad "N5d: no dynamic-call fallback for an argument" || ok

# ── N9: the --why rows name the function ────────────────────────────────────
# For each kept (L, S) and each f in the changed set of L: one `S\tfn\tL#f`
# row. Every row keeps 3 tab fields, and the plain select is `cut -f1` of
# --why. A two-function diff gives two fn rows per kept suite.
reset_base
sed -i 's/echo beta$/echo beta changed/' "$R/bin/lib/wide.sh"; commit N9
sel N9; sel N9off TI_FN_NARROW=0
awk -F'\t' 'NF != 3 { bad = 1 } END { exit bad }' "$T/N9.why" && ok \
  || bad "N9: every --why row has 3 tab fields (got: $(awk -F'\t' 'NF != 3' "$T/N9.why" | head -3 | tr '\n' ' '))"
cut -f1 "$T/N9.why" | LC_ALL=C sort -u > "$T/N9.whysel"
LC_ALL=C sort -u "$T/N9.sel" | cmp -s - "$T/N9.whysel" && ok \
  || bad "N9: the plain select must equal cut -f1 of --why ($(LC_ALL=C sort -u "$T/N9.sel" | diff - "$T/N9.whysel" | head -4 | tr '\n' ' '))"
# The kept suites of L: the source/closure rows for L that survived.
awk -F'\t' '($2 == "source" || $2 == "closure") && $3 == "bin/lib/wide.sh" { print $1 "\tfn\tbin/lib/wide.sh#wide_beta_fn" }' "$T/N9.why" \
  | LC_ALL=C sort -u > "$T/N9.fnwant"
awk -F'\t' '$2 == "fn"' "$T/N9.why" | LC_ALL=C sort -u > "$T/N9.fngot"
[ -s "$T/N9.fnwant" ] && cmp -s "$T/N9.fnwant" "$T/N9.fngot" && ok \
  || bad "N9: fn rows must be exactly the kept suites x wide_beta_fn (want: $(tr '\n' ' ' < "$T/N9.fnwant") got: $(tr '\n' ' ' < "$T/N9.fngot"))"
grep -qxF "tests/src-04-test.sh	fn	bin/lib/wide.sh#wide_beta_fn" "$T/N9.why" && ok \
  || bad "N9: src-04 (a namer of wide_beta_fn) must carry the fn row"
grep -q . <<<"$(awk -F'\t' '$2 == "fn"' "$T/N9off.why")" && bad "N9: TI_FN_NARROW=0 adds no fn row" || ok
# Two changed functions: two fn rows for each kept suite.
reset_base
sed -i -e 's/echo beta$/echo beta changed/' -e 's/echo alpha$/echo alpha changed/' "$R/bin/lib/wide.sh"; commit N9b
sel N9b
k=$(awk -F'\t' '($2 == "source" || $2 == "closure") && $3 == "bin/lib/wide.sh" { print $1 }' "$T/N9b.why" | LC_ALL=C sort -u | grep -c .)
nfa=$(grep -c '	fn	bin/lib/wide.sh#wide_alpha_fn$' "$T/N9b.why")
nfb=$(grep -c '	fn	bin/lib/wide.sh#wide_beta_fn$' "$T/N9b.why")
[ "$k" -gt 0 ] && [ "$nfa" -eq "$k" ] && [ "$nfb" -eq "$k" ] && ok \
  || bad "N9: two changed functions give one fn row each per kept suite (kept $k, alpha $nfa, beta $nfb)"
# A fallback path gets no fn row (N2 shape: a top-level line).
reset_base
printf 'WIDE_TOP=1\n' >> "$R/bin/lib/wide.sh"; commit N9f
sel N9f
grep -q . <<<"$(awk -F'\t' '$2 == "fn"' "$T/N9f.why")" && bad "N9: a fallback path gets no fn row" || ok

# ── N10: an unknown knob value is off, with one log line ────────────────────
reset_base
sed -i 's/wide_beta_fn/wide_beta_new/' "$R/bin/lib/wide.sh"; commit N10
sel N10 TI_FN_NARROW=maybe; sel N10off TI_FN_NARROW=0
[ "$(grep -c '^fn-narrow: off (TI_FN_NARROW=maybe)$' "$T/N10.err")" -eq 2 ] && ok \
  || bad "N10: one 'fn-narrow: off (TI_FN_NARROW=maybe)' line per select run (got: $(grep -c '^fn-narrow' "$T/N10.err"))"
same_sel N10 N10off N10
grep -v '^fn-narrow: ' "$T/N10.err" > "$T/N10.err2"
cmp -s "$T/N10.err2" "$T/N10off.err" && ok || bad "N10: apart from the off line, stderr must equal the TI_FN_NARROW=0 run ($(diff "$T/N10.err2" "$T/N10off.err" | head -4 | tr '\n' ' '))"
cmp -s "$T/N10.why" "$T/N10off.why" && ok || bad "N10: --why must equal the TI_FN_NARROW=0 run"
# A bin/svc.sh-only diff: eligible only under the knob, so the off line is the
# only output.
reset_base
sed -i 's/echo svc main/echo svc main changed/' "$R/bin/svc.sh"; commit N10s
sel N10s TI_FN_NARROW=maybe
[ "$(grep -c '^fn-narrow: off (TI_FN_NARROW=maybe)$' "$T/N10s.err")" -eq 2 ] && ! grep -q '^fn-reach:' "$T/N10s.err" && ok \
  || bad "N10: a bin/svc.sh diff with an unknown value logs the off line and no fn-reach: line (got: $(show N10s))"
sel N10z TI_FN_NARROW=0
grep -q '^fn-narrow' "$T/N10z.err" && bad "N10: TI_FN_NARROW=0 is silent (got: $(show N10z))" || ok

# ── N6: a --changed batch replay with a named base narrows like N1 ─────────
# The merge queue's shape: the diff as a --changed list, TI_NAMED_BASE set by
# the caller, TI_BATCH_SELECT=1. The select equals the N1 select.
reset_base
sed -i 's/echo beta$/echo beta changed/' "$R/bin/lib/wide.sh"; commit N6
printf 'bin/lib/wide.sh\n' > "$T/N6.list"
TI_NAMED_BASE="$BASE" TI_BATCH_SELECT=1 "$TI" --root "$R" select --changed "$T/N6.list" > "$T/N6.sel" 2> "$T/N6.err"
errhas N6 'fn-reach: bin/lib/wide.sh: kept' && ok || bad "N6: a --changed batch replay with a base must narrow (got: $(show N6))"
same_sel N6 N1 N6

# ── N7: --changed with no base falls back to the file-wide set ─────────────
"$TI" --root "$R" select --changed "$T/N6.list" > "$T/N7.sel" 2> "$T/N7.err"
TI_FN_REACH=0 "$TI" --root "$R" select --changed "$T/N6.list" > "$T/N7wide.sel" 2> "$T/N7wide.err"
errhas N7 'fn-reach: fallback (no base: bin/lib/wide.sh)' && ok \
  || bad "N7: --changed with no base must fall back as 'no base' (got: $(show N7))"
same_sel N7 N7wide N7
grep -q 'fn-reach left out' "$T/N7.err" && bad "N7: a fallback prints no left-out suffix (got: $(show N7))" || ok

# ── N11: a comment-only bin/svc.sh change is left to the comment-only rule ──
reset_base
sed -i 's/^  echo svc alpha$/  # a note\n  echo svc alpha/' "$R/bin/svc.sh"; commit N11
sel N11
errhas N11 'fn-reach: comment only (bin/svc.sh)' && ok \
  || bad "N11: a comment-only bin/svc.sh change must log 'comment only' (got: $(show N11))"
grep -q . <<<"$(awk -F'\t' '$2 == "fn"' "$T/N11.why")" && bad "N11: a comment-only change gets no fn row" || ok

# ── N12: a failing fn-reach lib leaves the file-wide rows, no suffix ────────
# A copy of the selector whose fn-reach lib fails: the hook line logs the
# fallback, the rows stay as ti_why_rows made them, and no suffix is printed.
reset_base
sed -i 's/echo beta$/echo beta changed/' "$R/bin/lib/wide.sh"; commit N12
mkdir -p "$T/ti12/bin"
cp "$TI" "$T/ti12/bin/test-impact.sh" && cp -r "$DIR/bin/lib" "$T/ti12/bin/lib" \
  || { echo "test-impact-fn-narrow-11458: cannot copy the selector"; exit 2; }
printf 'fnr_apply() { return 1; }\n' > "$T/ti12/bin/lib/test-impact-fn-reach.sh"
"$T/ti12/bin/test-impact.sh" --root "$R" select "$BASE..HEAD" > "$T/N12.sel" 2> "$T/N12.err"
sel N12wide TI_FN_REACH=0
errhas N12 'fn-reach: fallback (lib failed)' && ok || bad "N12: a failing lib must log 'fn-reach: fallback (lib failed)' (got: $(show N12))"
same_sel N12 N12wide N12
grep -q 'fn-reach left out' "$T/N12.err" && bad "N12: a failed lib prints no left-out suffix (got: $(show N12))" || ok

# ── N8: the nightly corpus is unchanged ─────────────────────────────────────
# ci-select over the N1 diff (a wide_beta_fn body). The pull_request control
# narrows with the knob on; schedule and nightly still select every suite of
# the tree, with the full reason, and run no fn-reach pass at all.
reset_base
sed -i 's/echo beta$/echo beta changed/' "$R/bin/lib/wide.sh"; commit N8
ALL=$(cd "$R" && ls tests/*.sh | LC_ALL=C sort); NALL=$(printf '%s\n' "$ALL" | grep -c .)
# cis <label> [env...] — ci-select over BASE..HEAD; list in $T/<label>.sel.
cis() {
  local label="$1"; shift
  env -u GITHUB_ACTIONS -u TI_PR_TITLE -u TI_PR_LABELS -u TI_PR_HEAD_REF TI_BASE="$BASE" "$@" \
    "$TI" --root "$R" ci-select --out "$T/$label.sel" 2> "$T/$label.err"
}
cis N8pr TI_EVENT=pull_request
npr=$(grep -c . "$T/N8pr.sel")
{ [ "$npr" -gt 0 ] && [ "$npr" -lt "$NALL" ] && errhas N8pr 'fn-reach: bin/lib/wide.sh: kept' \
    && ! has N8pr tests/scan-test.sh; } && ok \
  || bad "N8: control: pull_request ci-select must narrow the N1 diff ($npr of $NALL; $(show N8pr))"
for ev in schedule nightly; do
  cis "N8$ev" TI_EVENT="$ev"; rc=$?
  { [ "$rc" -eq 0 ] && LC_ALL=C sort -u "$T/N8$ev.sel" | cmp -s - <(printf '%s\n' "$ALL"); } && ok \
    || bad "N8: $ev ci-select must select all $NALL suites (rc $rc, got $(grep -c . "$T/N8$ev.sel"))"
  grep -qxF "impact: $NALL of $NALL suites (full: event '$ev' is not a pull request)" "$T/N8$ev.err" && ok \
    || bad "N8: $ev names the full reason (got: $(tr '\n' ' ' < "$T/N8$ev.err"))"
  grep -q '^fn-reach\|fn-reach left out' "$T/N8$ev.err" && bad "N8: $ev runs no fn-reach pass (got: $(show "N8$ev"))" || ok
done

echo "test-impact-fn-narrow-11458: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
