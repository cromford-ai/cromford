#!/bin/bash
# tests/test-impact-source-ops.bh-11715-test.sh — BH-11715 (slice C0): ONLY THE
# SOURCE COMMANDS OF A SOURCE LINE GIVE EDGES, AND THE DYNAMIC LOADERS NAME
# THEIR FILES.
#
# bin/test-impact.sh made a map edge from every path token on a `.`/`source`
# line, the error text of an `|| { echo ...; }` branch too. `bin/lib/` in such
# an echo was an edge to the whole of bin/lib/, so a change to any bin/lib/
# file selected ~940 suites. bin/lib/test-impact-source-ops.sh keeps only the
# source commands of the line; three loaders now name their files in a literal
# list (bin/lib/pool-push-rejected.sh ppr_lib, bin/lib/file-children.sh,
# bin/board-conformance.sh).
#
# Every E/K/V case drives the real `bin/test-impact.sh edges` verb against a
# scratch tree of its own (bin/x.sh holds the line under test).
#   E1-E13 the decision table (E6b/E6c: a quoted `; . path`; E12b: a loop
#          line whose echo names the dir)
#   K1     TI_SOURCE_OPS=0: the edges of before this change (pinned per case)
#   K2     an odd knob value: off, one log line
#   K3     the lib missing: one fallback line, the K1 edges
#   V1     the verb: rc 0, sorted tab rows, no suite needed
#   V2     the verb equals what `map` closes over (one code path)
#   P1-P4  the three loaders
#   R1-R3  pins on this checkout
#
# Self-contained: no network, no secrets, no clock read.
set -uo pipefail
DIR=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1

TI="$DIR/bin/test-impact.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

[ -r "$DIR/bin/lib/test-impact-source-ops.sh" ] && ok || bad "the lib bin/lib/test-impact-source-ops.sh must exist"

# mk <case> — a scratch tree $T/<case> with bin/x.sh = a header + stdin,
# bin/lib/a.sh, bin/lib/b.sh and one suite that runs x.sh.
mk() {
  local r="$T/$1"
  mkdir -p "$r/bin/lib" "$r/tests"
  printf '#!/bin/bash\necho a\n' > "$r/bin/lib/a.sh"
  printf '#!/bin/bash\necho b\n' > "$r/bin/lib/b.sh"
  { printf '#!/bin/bash\nH="$(cd "$(dirname "$0")/.." && pwd)"\n'; cat; } > "$r/bin/x.sh"
  printf '#!/bin/bash\nDIR=$(cd "$(dirname "$0")/.." && pwd)\nbash "$DIR/bin/x.sh"\n' > "$r/tests/one-test.sh"
}
# tg <case> [env...] — the targets of bin/x.sh in the edges verb, one line.
tg() {
  local c="$1"; shift
  env "$@" "$TI" --root "$T/$c" edges 2> "$T/$c.err" | awk -F'\t' '$1 == "bin/x.sh" { printf "%s ", $2 }' | sed 's/ $//'
}
# chk <case> <want on> <want off>
chk() {
  local got
  got=$(tg "$1"); [ "$got" = "$2" ] && ok || bad "$1: rule on: want '$2', got '$got'"
  got=$(tg "$1" TI_SOURCE_OPS=0); [ "$got" = "$3" ] && ok || bad "K1 $1: rule off (today): want '$3', got '$got'"
}

# shellcheck disable=SC2016  # every fixture line is literal shell text
{
mk E1 <<'SH'
. "$H/bin/lib/a.sh" || { echo "cannot load bin/lib/$_l" >&2; exit 2; }
SH
mk E2 <<'SH'
. "$H/bin/lib/a.sh" 2>/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/lib/b.sh"
SH
mk E3 <<'SH'
. "$H/bin/lib/a.sh" 2>/dev/null || f_x() { [ -f "$H/bin/lib/" ]; }
SH
mk E4 <<'SH'
source "$H/bin/lib/a.sh" && . "$H/bin/lib/b.sh"
SH
mk E5 <<'SH'
. "$H/bin/lib/a.sh"; y=$(cat "$H/bin/lib/b.sh")
SH
mk E6 <<'SH'
. "$H/bin/lib/a.sh" || echo "x; see bin/lib/"
SH
# A source after `{` is kept. (A line that STARTS with `{` is not scanned,
# before or after this change: the grep wants `.` or `source` first.)
# A `;` and a `. path` inside quotes are text, not a second command.
mk E6b <<'SH'
. "$H/bin/lib/a.sh" || echo "fallback; . $H/bin/lib/b.sh"
SH
mk E6c <<'SH'
. "$H/bin/lib/a.sh" || echo 'fallback; . bin/lib/b.sh'
SH
mk E7 <<'SH'
. "$H/bin/lib/a.sh" 2>/dev/null || { . "$H/bin/lib/b.sh"; }
SH
mk E8 <<'SH'
. "$(cd "$(dirname "$0")" && pwd)/lib/a.sh"
SH
# shellcheck disable=SC2046  # the fixture line is unquoted on purpose
mk E8b <<'SH'
. $(cd "$(dirname "$0")" && pwd)/lib/a.sh
SH
mk E9 <<'SH'
. "$H/bin/lib/a.sh"  # also bin/lib/b.sh
SH
mk E10 <<'SH'
. "$h/bin/lib/$1"
SH
mk E11 <<'SH'
v="$H/bin/lib/b.sh"
# shellcheck source=bin/lib/b.sh
. "$v"
SH
mk E12 <<'SH'
for _l in a.sh b.sh; do
  . "$H/bin/lib/$_l" || { echo "cannot load bin/lib/$_l"; exit 2; }
done
SH
mk E12b <<'SH'
for _l in a.sh b.sh; do
  . "$H/bin/lib/$_l" || { echo "no lib under $H/bin/lib" >&2; exit 2; }
done
SH
mk E13 <<'SH'
for _l in a.sh \
  b.sh; do
  . "$H/bin/lib/$_l" || { echo "cannot load bin/lib/$_l"; exit 2; }
done
SH
}

# ── E1-E13 and K1 ───────────────────────────────────────────────────────────
#         case  rule on                        rule off (the edges before BH-11715)
chk E1   "bin/lib/a.sh"                 "bin/lib/ bin/lib/a.sh"
chk E2   "bin/lib/a.sh bin/lib/b.sh"    "bin/lib/a.sh bin/lib/b.sh"
chk E3   "bin/lib/a.sh"                 "bin/lib/ bin/lib/a.sh"
chk E4   "bin/lib/a.sh bin/lib/b.sh"    "bin/lib/a.sh bin/lib/b.sh"
chk E5   "bin/lib/a.sh"                 "bin/lib/a.sh bin/lib/b.sh"
chk E6   "bin/lib/a.sh"                 "bin/lib/ bin/lib/a.sh"
chk E6b  "bin/lib/a.sh"                 "bin/lib/a.sh bin/lib/b.sh"
chk E6c  "bin/lib/a.sh"                 "bin/lib/a.sh bin/lib/b.sh"
chk E7   "bin/lib/a.sh bin/lib/b.sh"    "bin/lib/a.sh bin/lib/b.sh"
chk E8   "bin/lib/a.sh"                 "bin/lib/a.sh"
chk E8b  "bin/lib/a.sh"                 "bin/lib/a.sh"
chk E9   "bin/lib/a.sh"                 "bin/lib/a.sh bin/lib/b.sh"
chk E10  "bin/lib/"                     "bin/lib/"
chk E11  "bin/lib/b.sh"                 "bin/lib/b.sh"
chk E12  "bin/lib/a.sh bin/lib/b.sh"    "bin/lib/a.sh bin/lib/b.sh"
chk E12b "bin/lib/a.sh bin/lib/b.sh"    "bin/lib/"
chk E13  "bin/lib/"                     "bin/lib/"
# The rule is on with the knob unset, and logs nothing.
tg E1 > /dev/null
grep -q 'source-ops' "$T/E1.err" && bad "E1: a quiet run logs no source-ops line" || ok

# ── K2: an odd knob value is off, with one line ─────────────────────────────
got=$(tg E1 TI_SOURCE_OPS=x)
[ "$got" = "bin/lib/ bin/lib/a.sh" ] && ok || bad "K2: TI_SOURCE_OPS=x is off (got '$got')"
[ "$(grep -c '^source-ops: off (TI_SOURCE_OPS=x)$' "$T/E1.err")" = 1 ] && ok \
  || bad "K2: exactly one off line (got: $(cat "$T/E1.err"))"

# ── K3: the lib missing is today's edges and one fallback line ──────────────
G="$T/k3"; mkdir -p "$G"
scratch_install_closure bin/test-impact.sh "$G" > /dev/null || bad "K3: the selector closure must install"
[ -f "$G/bin/lib/test-impact-source-ops.sh" ] && ok || bad "K3: the closure of bin/test-impact.sh carries the source-ops lib"
rm -f "$G/bin/lib/test-impact-source-ops.sh"
for c in E1 E12b; do
  want=$(TI_SOURCE_OPS=0 "$TI" --root "$T/$c" edges 2>/dev/null)
  got=$("$G/bin/test-impact.sh" --root "$T/$c" edges 2> "$T/k3.err"); RC=$?
  [ "$RC" = 0 ] && [ "$got" = "$want" ] && ok || bad "K3 $c: a missing lib gives today's edges (rc $RC)"
  [ "$(grep -c '^source-ops: fallback (lib failed)$' "$T/k3.err")" = 1 ] && ok \
    || bad "K3 $c: one fallback line (got: $(cat "$T/k3.err"))"
done

# ── V1: the verb ────────────────────────────────────────────────────────────
mk V1 <<'SH'
. "$H/bin/lib/a.sh"
SH
rm -f "$T/V1/tests/one-test.sh"
"$TI" --root "$T/V1" edges > "$T/v1.out" 2> "$T/v1.err"; RC=$?
[ "$RC" = 0 ] && ok || bad "V1: edges on a tree with no suite exits 0 (rc $RC: $(cat "$T/v1.err"))"
grep -qxP 'bin/x.sh\tbin/lib/a.sh' "$T/v1.out" && ok || bad "V1: the x.sh -> a.sh row (got: $(cat "$T/v1.out"))"
LC_ALL=C sort -c "$T/v1.out" 2>/dev/null && ok || bad "V1: the rows are sorted"
awk -F'\t' 'NF != 2 { exit 1 }' "$T/v1.out" && ok || bad "V1: every row is <script>\\t<target>"
"$TI" --root "$T/V1" edges --out "$T/v1.file" 2>/dev/null && cmp -s "$T/v1.file" "$T/v1.out" && ok || bad "V1: --out writes the same rows"
mkdir -p "$T/empty"
"$TI" --root "$T/empty" edges > /dev/null 2> "$T/empty.err"; RC=$?
[ "$RC" = 2 ] && ok || bad "V1: a tree with no files is rc 2 (rc $RC)"

# ── V2: the verb and the map read one closure ───────────────────────────────
# One suite runs x.sh, so its map rows past itself and x.sh are the closed
# targets of x.sh, which is what the verb prints.
for c in E2 E3 E12b E13; do
  for k in "" 0; do
    v=$(TI_SOURCE_OPS=$k "$TI" --root "$T/$c" edges 2>/dev/null | awk -F'\t' '$1 == "bin/x.sh" { print $2 }')
    m=$(TI_SOURCE_OPS=$k "$TI" --root "$T/$c" map 2>/dev/null | awk -F'\t' '$1 == "tests/one-test.sh" && $2 != "tests/one-test.sh" && $2 != "bin/x.sh" { print $2 }')
    [ -n "$v" ] && [ "$v" = "$m" ] && ok || bad "V2 $c (TI_SOURCE_OPS=$k): verb '$(echo $v)' != map '$(echo $m)'"
  done
done

# ── P1: ppr_lib loads a listed name only ────────────────────────────────────
P="$T/p1"; mkdir -p "$P/bin/lib"
printf 'p1_listed() { :; }\n' > "$P/bin/lib/hold-push.sh"
printf 'p1_unlisted() { :; }\n' > "$P/bin/lib/not-listed.sh"
out=$(H="$P" HARNESS="" bash -c '. "$1"
  ppr_lib hold-push.sh; echo "listed=$? $(declare -F p1_listed >/dev/null && echo def)"
  ppr_lib not-listed.sh; echo "unlisted=$? $(declare -F p1_unlisted >/dev/null && echo def)"
  ppr_lib ""; echo "empty=$?"
  ppr_lib gh-pr-create.sh; echo "absent=$?"' _ "$DIR/bin/lib/pool-push-rejected.sh" 2>&1)
grep -qx 'listed=0 def' <<<"$out" && ok || bad "P1: ppr_lib hold-push.sh loads it, rc 0 (got: $out)"
grep -qx 'unlisted=1 ' <<<"$out" && ok || bad "P1: ppr_lib not-listed.sh is rc 1 and defines nothing (got: $out)"
grep -qx 'empty=1' <<<"$out" && ok || bad "P1: ppr_lib \"\" is rc 1 (got: $out)"
grep -qx 'absent=1' <<<"$out" && ok || bad "P1: a listed name with no file is rc 1 (got: $out)"

# ── P2: every ppr_lib call under bin/ names a listed name ───────────────────
list=$(grep -E '^[[:space:]]*for _ppr_f in ' "$DIR/bin/lib/pool-push-rejected.sh" | sed -E 's/^[[:space:]]*for _ppr_f in //; s/; do.*$//')
[ -n "$list" ] && ok || bad "P2: ppr_lib carries a literal list (for _ppr_f in ...)"
calls=$(grep -rhoE 'ppr_lib [A-Za-z0-9._-]+\.sh' "$DIR/bin" | awk '{print $2}' | LC_ALL=C sort -u)
[ -n "$calls" ] && ok || bad "P2: the scan finds the ppr_lib calls"
for n in $calls; do
  case " $list " in *" $n "*) ok ;; *) bad "P2: ppr_lib $n is called but not in the ppr_lib list" ;; esac
done

# ── P3: file-children loads fc-<lane>.sh, the one beside the lib first ──────
F="$T/p3"; FB="$F/h/bin"; mkdir -p "$F/own/lib" "$F/plain/lib" "$FB/lib" "$F/b"
printf '[]\n' > "$F/b/children.json"
for d in "$F/own" "$F/plain"; do
  # scratch-closure-allow: the closure brings bin/lib/tracker.sh beside the lib, and then the lane comes from the tracker, not from the fleet-conf.sh stub P3 drives
  cp "$DIR/bin/lib/file-children.sh" "$d/lib/file-children.sh"
  # The board prefix, as fleet-conf.sh <project> board_prefix answers it.
  printf '#!/bin/bash\ncase "$1" in iss) echo - ;; *) echo /api/board ;; esac\n' > "$d/fleet-conf.sh"
  chmod +x "$d/fleet-conf.sh"
done
for l in board issues; do
  printf 'fc_file_%s() { echo "beside %s" > "$FC_BUILD/who"; }\n' "$l" "$l" > "$F/own/lib/fc-$l.sh"
  printf 'fc_file_%s() { echo "harness %s" > "$FC_BUILD/who"; }\n' "$l" "$l" > "$FB/lib/fc-$l.sh"
done
p3() { rm -f "$F/b/who"; HARNESS="$F/h" bash -c '. "$1"; file_children "$2" 1 K-1 "$3" "$3/children.json"' _ "$F/$1/lib/file-children.sh" "$2" "$F/b" >/dev/null 2>&1; cat "$F/b/who" 2>/dev/null; }
[ "$(p3 own brd)" = "beside board" ] && ok || bad "P3: lane board loads fc-board.sh beside the lib (got '$(p3 own brd)')"
[ "$(p3 own iss)" = "beside issues" ] && ok || bad "P3: lane issues loads fc-issues.sh beside the lib (got '$(p3 own iss)')"
[ "$(p3 plain brd)" = "harness board" ] && ok || bad "P3: no module beside: the \$HARNESS/bin/lib one (got '$(p3 plain brd)')"
[ "$(p3 plain iss)" = "harness issues" ] && ok || bad "P3: issues from \$HARNESS/bin/lib (got '$(p3 plain iss)')"

# ── P4: the board-conformance lib list is on one line ───────────────────────
ln=$(grep -nE '^for _l in ' "$DIR/bin/board-conformance.sh")
[ -n "$ln" ] && ok || bad "P4: bin/board-conformance.sh has its 'for _l in' loop"
grep -q '; do$' <<<"$ln" && ok || bad "P4: the loop list is one line ending '; do', no \\ (got: $ln)"

# ── R1-R3: this checkout ────────────────────────────────────────────────────
HARNESS_TEST_SANDBOX=1 "$TI" edges > "$T/r.on" 2> "$T/r.on.err"; RC=$?
[ "$RC" = 0 ] && [ -s "$T/r.on" ] && ok || bad "R1: edges on this checkout (rc $RC: $(head -3 "$T/r.on.err"))"
n=$(awk -F'\t' '$2 == "bin/lib/" || $2 == "bin/"' "$T/r.on" | wc -l)
[ "$n" = 0 ] && ok || bad "R1: no script reaches the whole bin/lib/ or bin/ ($n rows: $(awk -F'\t' '$2 == "bin/lib/" { printf "%s ", $1 }' "$T/r.on" | cut -c1-400))"
AO="bin/lib/additive-overlap.sh"; FP="bin/fly-pool"; PL="bin/lib/rb/plan"
for s in "$FP.sh" "$PL.sh"; do
  grep -qF "$s	" "$T/r.on" && ok || bad "R2: $s has edges in the map"
  grep -qxF "$s	$AO" "$T/r.on" && bad "R2: $s must not reach $AO" || ok
done
HARNESS_TEST_SANDBOX=1 TI_SOURCE_OPS=0 "$TI" edges > "$T/r.off" 2>/dev/null
n=$(LC_ALL=C comm -23 "$T/r.on" "$T/r.off" | wc -l)
[ -s "$T/r.off" ] && [ "$n" = 0 ] && ok || bad "R3: every edge with the rule on is an edge with it off ($n extra)"

echo "test-impact-source-ops-11715: pass=$PASS fail=$FAIL"
[ "$FAIL" -eq 0 ]
