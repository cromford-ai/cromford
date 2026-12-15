#!/bin/bash
# tests/test-impact-dir-scope.bh-11743-test.sh — BH-11743 (slice C0): A
# LITERAL LOOP BINDS ITS OWN BODY.
#
# BH-8050 narrowed a loop-bound directory row (`for f in a.sh b.sh; do cp
# "$DIR/bin/$f" …`) only when the file bound f nowhere else: an `f=$1` at the
# top, a `read -r f` 200 lines later or a second `for f in "$@"` kept the whole
# `bin/` row. bin/lib/test-impact-dir-rows.sh now applies a scope rule: a use
# of $v inside a literal loop of v takes that loop's words when nothing can
# rebind v between the loop header and the use line (no binding line in that
# range, no other loop header of v, v is no array name, no function that binds
# v, directly or through another function, is named there).
#
# Every case drives the real bin/test-impact.sh against a scratch git repo.
#   SN1-SN9 rows the default map narrows (the row is gone, file rows are there)
#   SK1-SK17 rows the default map keeps (the near misses; SK15-SK17: a call
#           through a variable, a sourced helper, an eval in the body)
#   (SN8, SN9: a commented call or assignment in the body binds nothing)
#   SQ1-SQ3 the knob TI_DIR_SCOPE (0, odd, empty, 1) and TI_DIR_ROWS=0
#   SS1     a plain select over a range
#   SC1     the count line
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

command -v git >/dev/null || { echo "test-impact-dir-scope-11743: git is required"; exit 2; }

# ── the scratch repository ──────────────────────────────────────────────────
R="$T/repo"
mkdir -p "$R/bin/lib" "$R/tests"
for f in foo a b other; do printf '#!/bin/bash\necho %s\n' "$f" > "$R/bin/$f.sh"; done
for f in p q l1; do printf '#!/bin/bash\necho %s\n' "$f" > "$R/bin/lib/$f.sh"; done

# SN5: the source tail is bound by a literal loop and assigned before it.
cat > "$R/bin/lane-asg.sh" <<'SH'
#!/bin/bash
H="$(cd "$(dirname "$0")/.." && pwd)"
_l=${1:-l1.sh}
for _l in p.sh q.sh; do
  . "$H/bin/lib/$_l"
done
SH
# SK12: the same tail, assigned inside the loop body before the source line.
cat > "$R/bin/lane-in.sh" <<'SH'
#!/bin/bash
H="$(cd "$(dirname "$0")/.." && pwd)"
for _l in p.sh q.sh; do
  _l=l1.sh
  . "$H/bin/lib/$_l"
done
SH

hdr() { printf '#!/bin/bash\nDIR=$(cd "$(dirname "$0")/.." && pwd)\nT=$(mktemp -d)\n'; }
suite() { { hdr; cat; } > "$R/tests/$1-test.sh"; }

# ── narrowed by default ─────────────────────────────────────────────────────
suite sn1 <<'SH'
f=$1
for f in a.sh b.sh; do cp "$DIR/bin/$f" "$T/bin/"; done
SH
suite sn2 <<'SH'
for f in a.sh b.sh; do cp "$DIR/bin/$f" "$T/bin/"; done
read -r f < /dev/null
SH
suite sn3 <<'SH'
for f in a.sh b.sh; do cp "$DIR/bin/$f" "$T/bin/"; done
for f in "$@"; do echo "$f"; done
SH
suite sn4 <<'SH'
setf() { f=zz; }
for f in a.sh b.sh; do
  mkdir -p "$T/bin"
  cp "$DIR/bin/$f" "$T/bin/"
done
SH
suite sn5 <<'SH'
bash "$DIR/bin/lane-asg.sh"
SH
suite sn6 <<'SH'
H="$T/h"
reset_it() {
  local x=1
  s=x
}
for s in a.sh b.sh; do ln -sf "$DIR/bin/$s" "$H/bin/$s"; done
SH
suite sn7 <<'SH'
LIBS=(a.sh b.sh)
l=$1
for l in "${LIBS[@]}"; do cp "$DIR/bin/$l" "$T/bin/$l"; done
SH
suite sn8 <<'SH'
setf() { f=zz; }
for f in a.sh b.sh; do
  # setf
  cp "$DIR/bin/$f" "$T/bin/"
done
SH
suite sn9 <<'SH'
f=$1
for f in a.sh b.sh; do
  # f=other.sh
  cp "$DIR/bin/$f" "$T/bin/"
done
SH

# ── kept by default ─────────────────────────────────────────────────────────
suite sk1 <<'SH'
for f in a.sh b.sh; do f=other.sh; cp "$DIR/bin/$f" "$T/bin/"; done
SH
suite sk2 <<'SH'
for f in a.sh b.sh; do
  read -r f < /dev/null
  cp "$DIR/bin/$f" "$T/bin/"
done
SH
suite sk3 <<'SH'
setf() {
  f=zz
}
for f in a.sh b.sh; do
  setf
  cp "$DIR/bin/$f" "$T/bin/"
done
SH
suite sk4 <<'SH'
setf() {
  local f=zz
}
for f in a.sh b.sh; do
  setf
  cp "$DIR/bin/$f" "$T/bin/"
done
SH
suite sk5 <<'SH'
for f in a.sh b.sh; do
  for f in $(ls); do :; done
  cp "$DIR/bin/$f" "$T/bin/"
done
SH
suite sk6 <<'SH'
for f in a.sh b.sh; do
  setf
  cp "$DIR/bin/$f" "$T/bin/"
done
setf() {
  f=zz
SH
suite sk7 <<'SH'
f=$1
for f in a.sh missing.sh; do cp "$DIR/bin/$f" "$T/bin/"; done
SH
suite sk8 <<'SH'
f=$1
for f in a.sh b.sh; do echo "$f"; done
cp "$DIR/bin/$f" "$T/bin/"
SH
suite sk10 <<'SH'
setf() { f=zz; }
outer() {
  setf
}
for f in a.sh b.sh; do
  outer
  cp "$DIR/bin/$f" "$T/bin/"
done
SH
suite sk11 <<'SH'
f=$1
for f in a.sh $(ls); do cp "$DIR/bin/$f" "$T/bin/"; done
SH
suite sk12 <<'SH'
bash "$DIR/bin/lane-in.sh"
SH
suite sk13 <<'SH'
f=$1
for f in a.sh b.sh; do
  unset f
  cp "$DIR/bin/$f" "$T/bin/"
done
SH
suite sk14 <<'SH'
f=$1
for f in a.sh b.sh; do
  for f in other.sh; do :; done
  cp "$DIR/bin/$f" "$T/bin/"
done
SH
suite sk15 <<'SH'
setf() { f=zz; }
cb=setf
for f in a.sh b.sh; do
  $cb
  cp "$DIR/bin/$f" "$T/bin/"
done
SH
suite sk16 <<'SH'
f=$1
for f in a.sh b.sh; do
  . "$DIR/bin/lib/p.sh"
  cp "$DIR/bin/$f" "$T/bin/"
done
SH
suite sk17 <<'SH'
f=$1
for f in a.sh b.sh; do
  eval "$1"
  cp "$DIR/bin/$f" "$T/bin/"
done
SH
# SS1: copies only a.sh; the rebind sits outside the loop.
suite ssa <<'SH'
f=$1
for f in a.sh; do cp "$DIR/bin/$f" "$T/bin/"; done
SH

gitc() { git -C "$R" -c user.email=t@example.com -c user.name=t "$@"; }
gitc init -q; gitc add -A; gitc commit -qm base
BASE=$(git -C "$R" rev-parse HEAD)

# map <label> [env...] — the real map, stderr kept.
map() { local l="$1"; shift; env "$@" "$TI" --root "$R" map > "$T/$l.map" 2> "$T/$l.err"; echo $? > "$T/$l.rc"; }
row()   { grep -qxF "tests/$2-test.sh	$3" "$T/$1.map"; }
yes_row() { row "$1" "$2" "$3" && ok || bad "$4: tests/$2-test.sh must have the row '$3' ($(grep "^tests/$2-test.sh" "$T/$1.map" | cut -f2 | tr '\n' ' '))"; }
no_row()  { row "$1" "$2" "$3" && bad "$4: tests/$2-test.sh must NOT have the row '$3' ($(grep "^tests/$2-test.sh" "$T/$1.map" | cut -f2 | tr '\n' ' '))" || ok; }

map on
map off TI_DIR_SCOPE=0
[ "$(cat "$T/on.rc")" = 0 ] && [ -s "$T/on.map" ] && ok || bad "the map must build (rc $(cat "$T/on.rc"): $(cat "$T/on.err"))"
[ "$(cat "$T/off.rc")" = 0 ] && [ -s "$T/off.map" ] && ok || bad "the off map must build (rc $(cat "$T/off.rc"): $(cat "$T/off.err"))"

# ── SN: narrowed by default ─────────────────────────────────────────────────
for s in sn1 sn2 sn3 sn4 sn8 sn9; do
  no_row on "$s" bin/ "$s (a literal loop binds its body)"
  yes_row on "$s" bin/a.sh "$s"; yes_row on "$s" bin/b.sh "$s"; no_row on "$s" bin/foo.sh "$s"
done
no_row on sn5 bin/lib/ "SN5 (an assigned source tail, rebound by the loop)"
yes_row on sn5 bin/lib/p.sh SN5; yes_row on sn5 bin/lib/q.sh SN5; no_row on sn5 bin/lib/l1.sh SN5
no_row on sn6 bin/ "SN6 (an uncalled function assigns the name)"
yes_row on sn6 bin/a.sh SN6; yes_row on sn6 bin/b.sh SN6
no_row on sn7 bin/ "SN7 (an array loop, the name assigned outside it)"
yes_row on sn7 bin/a.sh SN7; yes_row on sn7 bin/b.sh SN7

# ── SK: kept by default ─────────────────────────────────────────────────────
yes_row on sk1 bin/ "SK1 (an assignment on the header line before the use)"
yes_row on sk2 bin/ "SK2 (a read in the body before the use)"
yes_row on sk3 bin/ "SK3 (a called function assigns the name)"
yes_row on sk4 bin/ "SK4 (a called function assigns the name with local)"
yes_row on sk5 bin/ "SK5 (a nested dynamic loop over the name)"
yes_row on sk6 bin/ "SK6 (a called function with no closing line)"
yes_row on sk7 bin/ "SK7 (a word that is not a file)"; yes_row on sk7 bin/a.sh "SK7 (the scoped file word is added)"
yes_row on sk8 bin/ "SK8 (a use outside every literal loop)"
yes_row on sk10 bin/ "SK10 (a called function calls a function that assigns the name)"
yes_row on sk11 bin/ "SK11 (a loop list with a command substitution)"
yes_row on sk12 bin/lib/ "SK12 (a source tail assigned in the body keeps the edge)"
yes_row on sk13 bin/ "SK13 (unset in the body before the use)"
yes_row on sk14 bin/ "SK14 (a nested literal loop over the name before the use)"
yes_row on sk15 bin/ "SK15 (a function that assigns the name, called through a variable)"
yes_row on sk16 bin/ "SK16 (a helper sourced in the body before the use)"
yes_row on sk17 bin/ "SK17 (an eval in the body before the use)"

# The off map (TI_DIR_SCOPE=0) is the file-wide rule: every SN row is kept.
for s in sn1 sn2 sn3 sn4 sn6 sn7 sn8 sn9; do yes_row off "$s" bin/ "SQ1 (TI_DIR_SCOPE=0 keeps $s)"; done
yes_row off sn5 bin/lib/ "SQ1 (TI_DIR_SCOPE=0 keeps sn5)"
grep -q 'scope off' "$T/off.err" && bad "SQ1: TI_DIR_SCOPE=0 logs no scope off line (got: $(cat "$T/off.err"))" || ok

# Only a narrowed (SN) suite or ssa loses rows between the off and the on map.
comm -23 "$T/off.map" "$T/on.map" > "$T/lost"
grep -v '^tests/\(sn[0-9]\|ssa\)-test\.sh	' "$T/lost" > "$T/lost.other"
[ ! -s "$T/lost.other" ] && ok || bad "only an SN suite may lose rows (lost: $(tr '\n' ' ' < "$T/lost.other"))"
[ -s "$T/lost" ] && ok || bad "the on map must differ from the off map"

# ── SC1: the count line (SN1-SN4, SN6-SN9, ssa rows; the SN5 edge) ────
grep -qx 'dir-rows: narrowed 9 directory row(s) of 9 suite(s), 1 edge(s)' "$T/on.err" && ok \
  || bad "SC1: the on map logs 'dir-rows: narrowed 9 directory row(s) of 9 suite(s), 1 edge(s)' (got: $(cat "$T/on.err"))"
grep -q 'dir-rows: narrowed' "$T/off.err" && bad "SC1: the off map narrows nothing here (got: $(cat "$T/off.err"))" || ok

# ── SQ2: an odd value is off and logs one line; empty and 1 are on ──────────
map odd TI_DIR_SCOPE=yes
cmp -s "$T/odd.map" "$T/off.map" && ok || bad "SQ2: an unknown knob value is the file-wide map ($(diff "$T/odd.map" "$T/off.map" | head -3 | tr '\n' ' '))"
[ "$(grep -c 'dir-rows: scope off (TI_DIR_SCOPE=yes)' "$T/odd.err")" = 1 ] && ok || bad "SQ2: an unknown value logs one scope off line (got: $(cat "$T/odd.err"))"
map empty TI_DIR_SCOPE=
cmp -s "$T/empty.map" "$T/on.map" && ok || bad "SQ2: an empty knob is on"
map one TI_DIR_SCOPE=1
cmp -s "$T/one.map" "$T/on.map" && ok || bad "SQ2: TI_DIR_SCOPE=1 is on"

# ── SQ3: TI_DIR_ROWS=0 narrows nothing, whatever TI_DIR_SCOPE says ──────────
map rows0 TI_DIR_ROWS=0 TI_DIR_SCOPE=1
yes_row rows0 sn1 bin/ "SQ3 (TI_DIR_ROWS=0)"; yes_row rows0 sk1 bin/ "SQ3"
grep -q 'dir-rows' "$T/rows0.err" && bad "SQ3: TI_DIR_ROWS=0 logs nothing (got: $(cat "$T/rows0.err"))" || ok

# ── SS1: a plain select over a range ────────────────────────────────────────
echo 'echo b2' >> "$R/bin/b.sh"; gitc add -A; gitc commit -qm SS1
"$TI" --root "$R" select "$BASE..HEAD" > "$T/ss1.sel" 2> "$T/ss1.err"
TI_DIR_SCOPE=0 "$TI" --root "$R" select "$BASE..HEAD" > "$T/ss1off.sel" 2> "$T/ss1off.err"
grep -qxF tests/sn1-test.sh "$T/ss1.sel" && ok || bad "SS1: a bin/b.sh change selects sn1 (it copies b.sh) (got: $(tr '\n' ' ' < "$T/ss1.sel"))"
grep -qxF tests/ssa-test.sh "$T/ss1.sel" && bad "SS1: a bin/b.sh change must not select ssa (it copies only a.sh)" || ok
grep -qxF tests/ssa-test.sh "$T/ss1off.sel" && ok || bad "SS1: with TI_DIR_SCOPE=0, ssa is selected (the file-wide rule)"

echo "test-impact-dir-scope-11743: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
