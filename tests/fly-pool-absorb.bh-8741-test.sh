#!/bin/bash
# tests/fly-pool-absorb.bh-8741-test.sh — BH-8741 (BH-7454.3): bin/fly-pool-build.sh
# --absorb moves a hand edit of the render bin/fly-pool.sh back into the
# fragment of config/fly-pool.d/ that holds it.
#
# WHAT THIS PINS. Every case runs the REAL bin/fly-pool-build.sh --absorb as a
# process in its own scratch tree under $T (scratch_install_closure of the
# generator and both seams). Each case runs on two fragment sets: the REAL
# fragments of this repo (any count; today 24) and a scratch set of 3.
#   B1  insertion inside a fragment
#   B2  insertion at a fragment boundary -> the EARLIER fragment
#   B3  insertion before line 1 -> the first fragment
#   B4  a change inside one fragment
#   B5  deletion of a fragment's last lines
#       B1-B5: rc 0, --check rc 0, the edit is in the expected fragment, every
#       other fragment's sha unchanged, no temp file left
#   B6  a change hunk across two fragments; B6b a delete across two: rc 1,
#       every fragment sha unchanged, no temp file in bin/
#   B7  refusals, rc 1 and nothing written: a conflict marker, no final
#       newline, an edit that fails bash -n, an edit that empties a fragment
#   B8  in sync: rc 0, nothing written; B9 no bin/fly-pool.sh: rc 2
#   B10 the ticket's observable outcome, verbatim: a line appended inside a
#       function, `bin/fly-pool-build.sh --absorb; echo rc=$?` prints rc=0
#   M4  an owner map that gives an insertion after line L to the fragment of
#       line L+1: B2 is red
#
# Run from anywhere: tests/fly-pool-absorb.bh-8741-test.sh (exit 0 = pass)
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
FRAG="$REPO/config/fly-pool.d"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
R=""; OUT=""; RC=""; WHY=""

# mk <case> <set> — a scratch tree with the generator closure, the fragment set
# (real | three) and its render. Sets R. MUT_ABSORB=1 applies the M4 mutation.
mk() {
  R="$T/$1-$2"
  mkdir -p "$R/bin" "$R/tmp" "$R/config/fly-pool.d" || return 1
  scratch_install_closure bin/fly-pool-build.sh "$R" >/dev/null || return 1
  if [ "$2" = real ]; then
    cp -p "$FRAG"/[0-9][0-9][0-9][0-9]-*.sh "$FRAG/README.md" "$R/config/fly-pool.d/" || return 1
  else
    for p in 0100-a 0200-b 0300-c; do
      x=${p#*-}
      printf 'fn_%s() {\n  echo %s\n}\n# end %s\n' "$x" "$x" "$x" > "$R/config/fly-pool.d/$p.sh" || return 1
    done
  fi
  if [ "${MUT_ABSORB:-0}" = 1 ]; then
    sed -i 's/o = (L1 == 0) ? 1 : own(L1)$/o = (L1 == 0) ? 1 : own(L1 + 1)/' "$R/bin/lib/fly-pool-build-absorb.sh"
    grep -q 'own(L1 + 1)' "$R/bin/lib/fly-pool-build-absorb.sh" || { echo "M4: the mutation did not apply" >&2; return 1; }
  fi
  render > "$R/bin/fly-pool.sh" && chmod 755 "$R/bin/fly-pool.sh"
}
render() { (cd "$R/config/fly-pool.d" && LC_ALL=C cat [0-9][0-9][0-9][0-9]-*.sh); }
names() { (cd "$R/config/fly-pool.d" && printf '%s\n' [0-9][0-9][0-9][0-9]-*.sh | LC_ALL=C sort); }
# target <set> — the fragment a case edits: one in the middle of the set.
target() { if [ "$1" = real ]; then echo 2600-reroute-relay.sh; else echo 0200-b.sh; fi; }
start_of() { local n; n=$(names | awk -v t="$1" '$0 < t' | (cd "$R/config/fly-pool.d" && xargs -r cat) | wc -l); echo $((n + 1)); }
end_of() { echo $(( $(start_of "$1") + $(wc -l < "$R/config/fly-pool.d/$1") - 1 )); }
next_of() { names | awk -v t="$1" 'f { print; exit } $0 == t { f = 1 }'; }
shas() { (cd "$R/config/fly-pool.d" && sha256sum [0-9][0-9][0-9][0-9]-*.sh); }
absorb() { OUT=$(cd "$R" && TMPDIR="$R/tmp" bin/fly-pool-build.sh --absorb 2>&1); RC=$?; }
check() { (cd "$R" && bin/fly-pool-build.sh --check) >/dev/null 2>&1; }
notmp() { ! compgen -G "$R/bin/.fly-pool.sh*" >/dev/null && [ -z "$(ls -A "$R/tmp" 2>/dev/null)" ]; }
# absorbed <before-shas> <fragment> <fixed line> <line no in fragment|-> —
# rc 0, --check rc 0, the line in <fragment> (at that line), others unchanged.
absorbed() {
  local f="$2" got
  [ "$RC" = 0 ] || { WHY="rc=$RC out: $OUT"; return 1; }
  check || { WHY="--check rc != 0 after the absorb"; return 1; }
  notmp || { WHY="a temp file was left"; return 1; }
  if [ "$4" != - ]; then
    got=$(sed -n "${4}p" "$R/config/fly-pool.d/$f")
    [ "$got" = "$3" ] || { WHY="$f line $4 is '$got', want '$3'"; return 1; }
  fi
  [ "$(diff <(grep -v " $f\$" <<<"$1") <(shas | grep -v " $f\$"))" = "" ] || { WHY="another fragment changed"; return 1; }
  [ "$(grep " $f\$" <<<"$1")" != "$(shas | grep " $f\$")" ] || { WHY="$f did not change"; return 1; }
}
# refused <before-shas> <render-sha> — rc 1, nothing written, no temp left.
refused() {
  [ "$RC" = 1 ] || { WHY="rc=$RC out: $OUT"; return 1; }
  [ "$1" = "$(shas)" ] || { WHY="a fragment changed"; return 1; }
  [ "$2" = "$(sha256sum < "$R/bin/fly-pool.sh")" ] || { WHY="bin/fly-pool.sh changed"; return 1; }
  notmp || { WHY="a temp file was left"; return 1; }
}

case_b2() {
  local s t e
  mk "b2$2" "$1" || { WHY="setup"; return 1; }
  t=$(target "$1"); e=$(end_of "$t"); s=$(shas)
  sed -i "${e}a\\# fpb b2 boundary" "$R/bin/fly-pool.sh"; absorb
  absorbed "$s" "$t" '# fpb b2 boundary' $(( $(wc -l < "$R/config/fly-pool.d/$t") ))
}

for set in real three; do
  # B1 insertion inside
  if mk b1 "$set"; then
    t=$(target "$set"); st=$(start_of "$t"); s=$(shas)
    sed -i "$((st + 1))a\\# fpb b1 inside" "$R/bin/fly-pool.sh"; absorb
    absorbed "$s" "$t" '# fpb b1 inside' 3 && ok "B1 [$set] insertion inside $t: absorbed at its line 3" || bad "B1 [$set] $WHY"
  else bad "B1 [$set] setup"; fi

  case_b2 "$set" "" && ok "B2 [$set] insertion at the end of $(target "$set"): goes to that (earlier) fragment" || bad "B2 [$set] $WHY"

  # B3 before line 1
  if mk b3 "$set"; then
    f=$(names | head -1); s=$(shas)
    sed -i '1i\# fpb b3 first' "$R/bin/fly-pool.sh"; absorb
    absorbed "$s" "$f" '# fpb b3 first' 1 && ok "B3 [$set] insertion before line 1: first fragment $f, line 1" || bad "B3 [$set] $WHY"
  else bad "B3 [$set] setup"; fi

  # B4 change inside one fragment (a whole comment line, so bash -n holds)
  if mk b4 "$set"; then
    t=$(target "$set"); st=$(start_of "$t"); s=$(shas)
    n=$(grep -n '^ *#' "$R/config/fly-pool.d/$t" | head -1 | cut -d: -f1)
    sed -i "$((st + n - 1))s/.*/# fpb b4 changed/" "$R/bin/fly-pool.sh"; absorb
    absorbed "$s" "$t" '# fpb b4 changed' "$n" && ok "B4 [$set] change inside $t (its line $n): absorbed" || bad "B4 [$set] $WHY"
  else bad "B4 [$set] setup"; fi

  # B5 deletion of a fragment's last lines (two lines the fixture appended)
  if mk b5 "$set"; then
    t=$(target "$set")
    printf '# fpb b5 one\n# fpb b5 two\n' >> "$R/config/fly-pool.d/$t"; render > "$R/bin/fly-pool.sh"
    e=$(end_of "$t"); s=$(shas)
    sed -i "$((e - 1)),${e}d" "$R/bin/fly-pool.sh"; absorb
    if absorbed "$s" "$t" '' - && ! grep -q 'fpb b5' "$R/config/fly-pool.d/$t"; then
      ok "B5 [$set] deletion of the last 2 lines of $t: absorbed"
    else bad "B5 [$set] ${WHY:-the deleted lines are still in $t}"; fi
  else bad "B5 [$set] setup"; fi

  # B6 a change across two fragments; B6b a delete across two
  for kind in c d; do
    WHY=""
    if mk "b6$kind" "$set"; then
      t=$(target "$set"); e=$(end_of "$t"); s=$(shas)
      if [ "$kind" = c ]; then sed -i "${e}s/.*/# fpb b6 x/; $((e + 1))s/.*/# fpb b6 y/" "$R/bin/fly-pool.sh"
      else sed -i "${e},$((e + 1))d" "$R/bin/fly-pool.sh"; fi
      rs=$(sha256sum < "$R/bin/fly-pool.sh"); absorb
      if refused "$s" "$rs" && case "$OUT" in *spans*"$t"*"$(next_of "$t")"*) true ;; *) WHY="out: $OUT"; false ;; esac; then
        ok "B6$kind [$set] a $kind hunk over $t and $(next_of "$t"): rc 1, names both, nothing written"
      else bad "B6$kind [$set] $WHY"; fi
    else bad "B6$kind [$set] setup"; fi
  done

  # B7 refusals
  for r in markers nonl bashn empty; do
    WHY=""
    mk "b7$r" "$set" || { bad "B7 $r [$set] setup"; continue; }
    t=$(target "$set"); st=$(start_of "$t"); e=$(end_of "$t"); s=$(shas)
    case "$r" in
      markers) sed -i "$((st + 1))a\\<<<<<<< HEAD" "$R/bin/fly-pool.sh"; want='conflict markers' ;;
      nonl)    printf '# fpb b7 tail' >> "$R/bin/fly-pool.sh"; want='end in a newline' ;;
      bashn)   sed -i "${e}a\\if true; then" "$R/bin/fly-pool.sh"; want='bash -n' ;;
      empty)   sed -i "${st},${e}d" "$R/bin/fly-pool.sh"; want='' ;;
    esac
    rs=$(sha256sum < "$R/bin/fly-pool.sh"); absorb
    if refused "$s" "$rs" && case "$OUT" in *"$want"*) true ;; *) WHY="out: $OUT"; false ;; esac; then
      ok "B7 [$set] $r: rc 1, nothing written${want:+ ($want)}"
    else bad "B7 $r [$set] $WHY"; fi
  done
  # the empty case names the reason when diff keeps the hunk inside one fragment
  if [ "$set" = three ]; then
    mk b7e2 three && st=$(start_of 0200-b.sh) && sed -i "${st},$((st + 3))d" "$R/bin/fly-pool.sh" && absorb
    case "$OUT" in *'would empty 0200-b.sh'*) [ "$RC" = 1 ] && ok "B7 [three] emptying 0200-b.sh: refused, named" || bad "B7 empty rc=$RC";;
      *) bad "B7 [three] empty: out $OUT" ;; esac
  fi

  # B8 in sync; B9 no render
  if mk b8 "$set"; then
    s=$(shas); rs=$(sha256sum < "$R/bin/fly-pool.sh"); absorb
    [ "$RC" = 0 ] && [ "$s" = "$(shas)" ] && [ "$rs" = "$(sha256sum < "$R/bin/fly-pool.sh")" ] && notmp \
      && ok "B8 [$set] in sync: rc 0, nothing written" || bad "B8 [$set] rc=$RC out: $OUT"
  else bad "B8 [$set] setup"; fi
  if mk b9 "$set"; then
    rm -f "$R/bin/fly-pool.sh"; absorb
    [ "$RC" = 2 ] && ok "B9 [$set] no bin/fly-pool.sh: rc 2" || bad "B9 [$set] rc=$RC out: $OUT"
  else bad "B9 [$set] setup"; fi

  # M4 mutation: owner of an insertion after L = the fragment of L+1 -> B2 red
  WHY=""
  if MUT_ABSORB=1 case_b2 "$set" m4; then bad "M4 [$set] the mutant owner map still passes B2"
  else
    case "$WHY" in setup) bad "M4 [$set] the mutant tree did not build" ;;
      *) ok "M4 [$set] owner = fragment of L+1: B2 is red ($WHY)" ;; esac
  fi
done

# B10 the observable outcome, verbatim, on the real fragments
if mk b10 real; then
  t=2100-mput-error-note.sh; st=$(start_of "$t")
  fl=$(grep -nE '^[A-Za-z_][A-Za-z0-9_]*\(\) *\{ *$' "$R/config/fly-pool.d/$t" | head -1 | cut -d: -f1)
  if [ -z "$fl" ]; then bad "B10 no function line in $t"
  else
    sed -i "$((st + fl - 1))a\\  : fpb_b10_marker" "$R/bin/fly-pool.sh"
    OUT=$(cd "$R" && TMPDIR="$R/tmp" bash -c 'bin/fly-pool-build.sh --absorb; echo rc=$?' 2>/dev/null)
    got=$(sed -n "$((fl + 1))p" "$R/config/fly-pool.d/$t")
    [ "$OUT" = rc=0 ] && [ "$got" = '  : fpb_b10_marker' ] && check \
      && ok "B10 a line inside a function of $t: prints rc=0, the line is in $t, --check rc 0" \
      || bad "B10 out='$OUT' $t line $((fl + 1))='$got'"
  fi
else bad "B10 setup"; fi

echo "fly-pool-absorb: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
