#!/bin/bash
# tests/test-impact-scan-cost.bh-12156-test.sh — BH-12156: A MAP BUILD DOES NOT
# READ A LINE CHARACTER BY CHARACTER WHEN THAT LINE CANNOT MATCH, AND IT DOES
# NOT REPEAT THE SAME DIRECTORY EXPANSION FOR EACH SUITE.
#
# One build of the real map cost about 70 s of CPU on 4,134 suites, and
# tests/test-impact-test.sh passed its 1200 s limit on plain main. Wall time
# depends on the box, so these cases count the work instead: `awk` and `grep`
# shims first on PATH count what bin/test-impact.sh does on a fixture tree.
#
#   C1  the always-run scan masks only a line that holds a literal it needs
#   C2  the whole-directory scan masks only a line that can hold its command
#   C3  one grep process finds the os.walk suites, whatever their number
#   C4  four suites with a row on one directory expand that directory once
#   R1  the always filter: which line shapes make a suite always-run
#   R2  the directory filter: which line shapes give a bin/ row
#   D1  a python walk of a joined directory still gives its row
#   D2  a directory row still pulls in what the files under it source
#   D3  a tree with no os.walk suite builds a map
#   D4  audit with its own map build prints nothing on stdout and stderr
#
# Self-contained: no network, no clock read, and never a map of the real tree.
set -uo pipefail
DIR=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1

TI="$DIR/bin/test-impact.sh"
PASS=0 FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL $1"; }

# The real tools, before the shims go on PATH.
REAL_AWK=$(command -v awk) && REAL_GREP=$(command -v grep) || { echo "scan-cost: awk and grep are required"; exit 2; }
export REAL_AWK REAL_GREP

# Fixture lines are single-quoted: quoted text is data to both scans. @D@ is
# the checkout variable and @B@ the word bin, because the path extractor and
# the python walk do not mask quotes, and this suite must not get a bin/ row.
line() { printf '%s\n' "$@" | "$REAL_AWK" '{ gsub(/@D@/, "$" "DIR"); gsub(/@B@/, "bin"); print }'; }
tree() { # <root> — bin/b.sh sources bin/lib/a.sh
  mkdir -p "$1/bin/lib" "$1/tests" "$1/catalog"
  : > "$1/catalog/test-impact-always.txt"
  echo 'a() { :; }' > "$1/bin/lib/a.sh"
  printf '%s\n' '#!/bin/bash' '. "$(dirname "$0")/lib/a.sh"' 'a' > "$1/bin/b.sh"
}
has() { grep -qxF -- "$1" "$2"; }

# ── the counting shims ──────────────────────────────────────────────────────
S="$T/shim"
mkdir -p "$S"
cat > "$S/awk" <<'SH'
#!/bin/bash
# Count mask() calls of the two scans and the file comparisons of the closure.
args=()
for a in "$@"; do
  what=""
  case "$a" in
    *'function mask('*CASEARM*) what=always ;;
    *'function mask('*DIRRE*)   what=treedir ;;
    *closedfile*'index(files[i], '*) what=expand ;;
  esac
  case "$what" in
    always|treedir) a=${a//s = mask(/s = cost_mask(}
      a+=$'\nfunction cost_mask(x) { cost_n++; return mask(x) }' ;;
    expand) a=${a//index(files\[i\], /cost_index(files[i], }
      a+=$'\nfunction cost_index(x, y) { cost_n++; return index(x, y) }' ;;
  esac
  [ -z "$what" ] || a+=$'\nEND { print cost_n + 0 > "'"$COST_DIR/$what"$'" }\n'
  args+=("$a")
done
exec "$REAL_AWK" "${args[@]}"
SH
cat > "$S/grep" <<'SH'
#!/bin/bash
case "$*" in *'os\.walk'*) echo x >> "$COST_DIR/walk" ;; esac
exec "$REAL_GREP" "$@"
SH
chmod +x "$S/awk" "$S/grep"
counted() { # <count dir> <verb> — the real CLI on the cost fixture, shimmed
  mkdir -p "$1"
  COST_DIR="$1" PATH="$S:$PATH" "$TI" --root "$C" "$2" > "$1.out" 2> "$1.err"
}
at_most() { # <file> <max> <label> — a count that is absent or 0 is a failure
  local n; n=$(cat "$1" 2>/dev/null)
  if [ -z "$n" ]; then bad "$3: the shim never saw this program, so nothing was counted"
  elif [ "$n" -ge 1 ] && [ "$n" -le "$2" ]; then ok "$3 ($n)"
  else bad "$3: counted $n, expected 1 to $2"; fi
}

# ── C. the cost fixture: 5 suites of 40 ordinary lines ──────────────────────
C="$T/cost"
tree "$C"
for n in 1 2 3 4 5; do
  for i in $(seq 1 40); do printf 'check "case %s" "$out" '\''want %s'\''\n' "$i" "$i"; done > "$C/tests/s$n-test.sh"
done
line 'git ls-files | wc -l'          >> "$C/tests/s1-test.sh"
line 'grep -rn "x" bin/'             >> "$C/tests/s2-test.sh"
for n in 3 4 5; do line 'for r, d, f in os.walk(root):' 'p = os.path.join(root, "@B@")' >> "$C/tests/s$n-test.sh"; done
LINES_ALL=$(cat "$C"/tests/*.sh | wc -l)

echo "C: the work of one build on 5 suites, $LINES_ALL lines"
counted "$T/n-always" always; rc=$?
[ "$rc" = 0 ] && has tests/s1-test.sh "$T/n-always.out" && ok "C always answers under the shims" \
  || bad "C always rc=$rc out=$(tr '\n' ' ' < "$T/n-always.out") err=$(head -3 "$T/n-always.err")"
counted "$T/n-map" map; rc=$?
[ "$rc" = 0 ] && has 'tests/s2-test.sh	bin/' "$T/n-map.out" && ok "C map answers under the shims" \
  || bad "C map rc=$rc err=$(head -3 "$T/n-map.err")"
at_most "$T/n-always/always" 1 "C1 the always scan masks only the ls-files line"
at_most "$T/n-map/treedir" 1 "C2 the directory scan masks only the recursive grep line"
WALKS=$(cat "$T/n-map/walk" 2>/dev/null | wc -l)
[ "$WALKS" -eq 1 ] && ok "C3 one grep process looks for os.walk" || bad "C3: $WALKS grep processes looked for os.walk, expected 1"
# s2, s3, s4 and s5 all have the row bin/. One expansion compares each file once.
NFILES=$(find "$C" -type f | wc -l)
at_most "$T/n-map/expand" "$NFILES" "C4 four suites on bin/ expand it once"

# ── R1. the always filter, one suite per line shape ─────────────────────────
echo "R1: which lines make a suite always-run"
A="$T/r1"
tree "$A"
always_row() { line "$3" > "$A/tests/$1-test.sh"; R1_ROWS+=("$1 $2 $3"); } # <name> <in|out> <line>
R1_ROWS=()
always_row lsfiles   in  'git ls-files | wc -l'
always_row gitc      in  'git -C "@D@" ls-files'
always_row tree      in  'bash x --tree .'
always_row find      in  'find "@D@" -name x'
always_row glob      in  'for t in "@D@"/tests/*.sh; do echo "$t"; done'
always_row pathspec  out 'git ls-files catalog'
always_row quoted    out "echo 'git ls-files'"
always_row comment   out '# git ls-files'
always_row split     out 'git ls""-files'
always_row noliteral out 'git status'
"$TI" --root "$A" always > "$A.out" 2> "$A.err"; rc=$?
[ "$rc" = 0 ] && ok "R1 always rc 0" || bad "R1 always rc=$rc err=$(head -3 "$A.err")"
for r in "${R1_ROWS[@]}"; do
  read -r name want text <<<"$r"
  got=out; has "tests/$name-test.sh" "$A.out" && got=in
  [ "$got" = "$want" ] && ok "R1 $name is $want" || bad "R1 $name is $got, expected $want: $text"
done

# ── R2. the directory filter, one suite per line shape ──────────────────────
echo "R2: which lines give a bin/ row"
B="$T/r2"
tree "$B"
dir_row() { line "$3" > "$B/tests/$1-test.sh"; R2_ROWS+=("$1 $2 $3"); } # <name> <in|out> <line>
R2_ROWS=()
dir_row rn        in  'grep -rn "x" bin/'
dir_row upper     in  'grep -n -R x bin'
dir_row recursive in  'grep --recursive x bin/'
dir_row rg        in  'rg x bin'
dir_row flat      out 'grep -n x bin/'
dir_row quoted    out "echo 'grep -rn x bin/'"
dir_row comment   out '# grep -rn x bin/'
dir_row lsr       out 'ls -r bin/'
"$TI" --root "$B" map > "$B.out" 2> "$B.err"; rc=$?
# No suite of this tree holds os.walk.
[ "$rc" = 0 ] && has 'tests/flat-test.sh	tests/flat-test.sh' "$B.out" && ok "D3 a tree with no os.walk suite builds a map" \
  || bad "D3 map rc=$rc err=$(head -3 "$B.err")"
for r in "${R2_ROWS[@]}"; do
  read -r name want text <<<"$r"
  got=out; has "tests/$name-test.sh	bin/" "$B.out" && got=in
  [ "$got" = "$want" ] && ok "R2 $name is $want" || bad "R2 $name is $got, expected $want: $text"
done

# ── D. the rows the cuts must keep ──────────────────────────────────────────
echo "D: the rows stay"
"$TI" --root "$C" map > "$C.map" 2> "$C.err"; rc=$?
[ "$rc" = 0 ] && has 'tests/s3-test.sh	bin/' "$C.map" && has 'tests/s5-test.sh	bin/' "$C.map" \
  && ok "D1 each os.walk suite has its joined directory row" || bad "D1 rc=$rc rows: $(grep -F 'bin' "$C.map" | tr '\n' '|')"
for n in 2 3 4 5; do
  has "tests/s$n-test.sh	bin/lib/a.sh" "$C.map" && ok "D2 s$n reaches bin/lib/a.sh through bin/b.sh" \
    || bad "D2 s$n has no bin/lib/a.sh row: $(grep -F "tests/s$n-test.sh" "$C.map" | tr '\n' '|')"
done
has "tests/s1-test.sh	bin/lib/a.sh" "$C.map" && bad "D2 s1 has no directory row and got bin/lib/a.sh" \
  || ok "D2 a suite with no directory row gets none of its targets"
"$TI" --root "$C" audit > "$C.audit" 2> "$C.auerr"; rc=$?
[ "$rc" = 0 ] && [ ! -s "$C.audit" ] && [ ! -s "$C.auerr" ] && ok "D4 audit with its own build is silent" \
  || bad "D4 audit rc=$rc rows=$(head -3 "$C.audit") err=$(head -3 "$C.auerr")"

echo "test-impact-scan-cost: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
