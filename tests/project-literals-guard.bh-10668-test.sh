#!/bin/bash
# tests/project-literals-guard.bh-10668-test.sh — BH-10668: a ratchet on the
# code lines under bin/ that name a fleet project. The names come from a
# registry list (bin/fleet-conf.sh --projects of a fleet.conf), never from a
# list in this file; the ceiling is catalog/project-literals-ceiling.conf.
#
#   G1  this tree: count <= the ceiling
#   G2  a fixture tree whose bin/a.sh names fixture-proj-zz in code, in a
#       comment line and after a `#`, with a fixture list naming it: 1
#   G3  the same tree with a list that does not name it: 0
#   G4  a comment line and an `x # name` line are not counted; `name.env` is
# Run from anywhere (exit 0 = pass).
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: got '$2' want '$3'"; fi; }

# literal_count <tree> <fleet.conf> — the code lines of the tree's tracked
# bin/ scripts that name a project of that list.
literal_count() {
  local tree="$1" list="$2" names files
  names=$(FLEET_CONF="$list" REGISTRY_SOURCE=file "$DIR/bin/fleet-conf.sh" --projects | paste -sd'|') || return 1
  [ -n "$names" ] || { echo 0; return 0; }
  files=$(git -C "$tree" ls-files 'bin/*.sh' 'bin/**/*.sh') || return 1
  [ -n "$files" ] || { echo 0; return 0; }
  ( cd "$tree" && xargs grep -hE "^[^#]*\\b($names)\\b" <<<"$files" ) | wc -l | tr -d ' '
}

# ── G1 ──────────────────────────────────────────────────────────────────────
CEIL=$(awk '$1 == "ceiling" {print $2; exit}' "$DIR/catalog/project-literals-ceiling.conf")
[[ "$CEIL" =~ ^[0-9]+$ ]] && ok || bad "G1 no ceiling line in catalog/project-literals-ceiling.conf"
N=$(literal_count "$DIR" "$DIR/fleet.conf")
[[ "$N" =~ ^[0-9]+$ ]] && ok || bad "G1 the count did not run: '$N'"
if [ "${N:-0}" -le "${CEIL:-0}" ]; then ok; else
  bad "G1 $N code lines under bin/ name a fleet project; the ceiling is $CEIL. Read the value from the registry (bin/fleet-conf.sh <project> <field>) instead of adding a literal."
fi
[ "${N:-0}" -lt "${CEIL:-0}" ] && echo "G1 note: the count is $N, below the ceiling $CEIL; lower catalog/project-literals-ceiling.conf to $N"

# ── G2-G4: a fixture tree and fixture lists ─────────────────────────────────
F="$T/tree"
mkdir -p "$F/bin/lib"
cat > "$F/bin/a.sh" <<'SH'
#!/bin/bash
echo fixture-proj-zz
# fixture-proj-zz in a comment line
x=1 # fixture-proj-zz after a hash
SH
printf 'fixture-proj-zz example-org/fixture-proj-zz - - 1 box-fixture\n' > "$T/with.conf"
printf 'fixture-proj-yy example-org/fixture-proj-yy - - 1 box-fixture\n' > "$T/without.conf"
git -C "$F" init -q . && git -C "$F" add -A >/dev/null
eq "G2 a list naming it" "$(literal_count "$F" "$T/with.conf")" "1"
eq "G3 a list without it" "$(literal_count "$F" "$T/without.conf")" "0"
cat > "$F/bin/lib/b.sh" <<'SH'
# fixture-proj-zz
  # fixture-proj-zz indented comment
y=2 # fixture-proj-zz
SH
git -C "$F" add -A >/dev/null
eq "G4 comment lines are not counted" "$(literal_count "$F" "$T/with.conf")" "1"
printf 'cat "$H/env/fixture-proj-zz.env"\n' >> "$F/bin/lib/b.sh"
git -C "$F" add -A >/dev/null
eq "G4 name.env is counted (word boundary), bin/lib too" "$(literal_count "$F" "$T/with.conf")" "2"
printf 'echo fixture-proj-zzz\n' >> "$F/bin/lib/b.sh"
git -C "$F" add -A >/dev/null
eq "G4 a longer word is not the name" "$(literal_count "$F" "$T/with.conf")" "2"

echo "project-literals-guard: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
