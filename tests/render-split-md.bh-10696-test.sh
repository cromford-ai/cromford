#!/bin/bash
# tests/render-split-md.bh-10696-test.sh — bin/render-split.sh renders an `md` split: line 1 of
# each fragment is an `applies:` header the render drops, so prompts/build-discipline.md and
# prompts/plan-contract.md stay byte-identical to their pre-split files (BH-10696).
#   M1  the real checkout: --check on both prompts rc 0; each render keeps every line of the
#       merge base's file, in order; a branch may only add lines (BH-11460: a new rule
#       fragment). Skipped with a note when the merge base lacks the file
#   M2  a fixture md row renders without the header lines; a txt row in the same registry renders
#       as before; print and --write agree
#   M3  every refused header: rc 3, the file named, the render untouched by --write
#   M4  the render holds every **D<n> id of the merge base (none renumbered, none removed; a
#       new id is allowed, BH-11460); every real
#       fragment has a valid header
#   M5  merge guard: two branches each add an md fragment, conflicted merge, --theirs: --write
#       rc 0 with both bodies; a side that hand-edited the render: rc 4
#   M6  --cut on an md row: rc 2, nothing written
#   X1  mutant: a render that keeps the header line turns M1 and M2 red
#   X2  mutant: a guard that hashes md blobs with their header turns M5 red
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

RS=bin/render-split.sh
REG=catalog/splits.d/bh-10696-prompts.tsv
TOOL="$T/tool"; mkdir -p "$TOOL"
scratch_install_closure "$RS" "$TOOL" >/dev/null || bad "closure install: $RS"
SCRIPT="$TOOL/$RS"
rs() { RC=0; OUT=$(bash "${RSX:-$SCRIPT}" "$@" 2>"$T/err") || RC=$?; ERR=$(cat "$T/err"); }

# Mutants.
X1="$TOOL/bin/render-split-x1.sh"
sed 's/for f in "\$@"; do tail -n +2 -- "\$f" || return 1; done/cat -- "$@"/' "$SCRIPT" > "$X1"
cmp -s "$X1" "$SCRIPT" && bad "X1: the mutant changed nothing"
X2="$TOOL/bin/render-split-x2.sh"
sed 's/if \[ "\$x" = md \]; then git cat-file blob "\$c:\$d\/\$n" | tail -n +2; else/if false; then :; else/' "$SCRIPT" > "$X2"
cmp -s "$X2" "$SCRIPT" && bad "X2: the mutant changed nothing"

# ============================== M1 ==============================
[ -f "$DIR/$REG" ] && ok || bad "M1: $REG must ship"
rs --root "$DIR" --check prompts/build-discipline.md prompts/plan-contract.md
[ "$RC" = 0 ] && ok || bad "M1: --check on both prompts must be rc 0, rc=$RC err=[$ERR] out=[$OUT]"
RSX="$X1" rs --root "$DIR" --check prompts/build-discipline.md
[ "$RC" = 1 ] && ok || bad "X1: a render that keeps the header must drift (rc 1), rc=$RC"
MB=$(git -C "$DIR" merge-base HEAD origin/main 2>/dev/null) || MB=
for p in prompts/build-discipline.md prompts/plan-contract.md; do
  bash "$SCRIPT" --root "$DIR" "$p" > "$T/render.out" 2>"$T/err" || bad "M1: print $p rc!=0 [$(cat "$T/err")]"
  if [ -n "$MB" ] && git -C "$DIR" cat-file -e "$MB:$p" 2>/dev/null; then
    git -C "$DIR" show "$MB:$p" > "$T/base.out"
    # BH-11460: a branch may ADD lines (a new rule fragment). It may not drop or
    # change a line the merge base has: `diff` then prints no `<` line.
    # The count is read from the output, not from the pipe's exit code (diff is rc 1 on any difference).
    lost=$(diff "$T/base.out" "$T/render.out" 2>/dev/null | grep -c '^<')
    [ "${lost:-0}" = 0 ] && ok \
      || bad "M1: the render of $p must keep every line of the merge base's file (lines may only be added); $lost line(s) dropped or changed"
  else
    echo "M1: note: no merge base copy of $p; the cmp is skipped"
  fi
done

# ============================== M4 ==============================
ids() { grep -oE '^- \*\*D[0-9]+' "$1" | sed 's/.*D//' | sort -n | tr '\n' ' '; }
bash "$SCRIPT" --root "$DIR" prompts/build-discipline.md > "$T/bd.out" 2>/dev/null
N=$(ids "$T/bd.out" | wc -w | tr -d ' ')
[ "$N" -ge 70 ] && ok || bad "M4: the render must hold at least 70 D ids, got $N"
if [ -n "$MB" ] && git -C "$DIR" cat-file -e "$MB:prompts/build-discipline.md" 2>/dev/null; then
  git -C "$DIR" show "$MB:prompts/build-discipline.md" > "$T/bd.base"
  # BH-11460: every D id of the merge base must still be in the render (none
  # renumbered, none removed). A new id on top is a new rule, not a renumber.
  gone=$(comm -23 <(ids "$T/bd.base" | tr ' ' '\n' | sed '/^$/d' | sort) <(ids "$T/bd.out" | tr ' ' '\n' | sed '/^$/d' | sort) | tr '\n' ' ')
  [ -z "$gone" ] && ok || bad "M4: the render lost D ids the merge base has: $gone"
fi
for d in prompts/build-discipline.d prompts/plan-contract.d; do
  badh=0
  for f in "$DIR/$d"/[0-9][0-9][0-9][0-9]-*.md; do
    h=$(head -n1 "$f")
    [[ "$h" =~ ^applies:\ (always|[^\ ]+(\ [^\ ]+)*)$ ]] || { badh=1; bad "M4: $f has a bad header [$h]"; }
  done
  [ "$badh" = 0 ] && ok
done
for f in "$DIR"/prompts/plan-contract.d/[0-9]*.md; do
  [ "$(head -n1 "$f")" = 'applies: always' ] || bad "M4: plan-contract fragment $f must be applies: always (PLAN reads all)"
done; ok

# ============================== M2 ==============================
fixture() {
  local R="$1"; scratch_rm "$R"; mkdir -p "$R/catalog/splits.d" "$R/m.d" "$R/t.d" "$R/out"
  printf 'out/doc.md\tm.d/\t644\tmd\n' > "$R/catalog/splits.d/a.tsv"
  printf 'out/r.sh\tt.d/\t644\n' > "$R/catalog/splits.d/b.tsv"
  printf 'applies: always\n# Doc\n\n' > "$R/m.d/0100-head.md"
  printf 'applies: tests/** **/*.sql\n- rule one\n' > "$R/m.d/0200-one.md"
  printf 'applies: always\n- rule two\n' > "$R/m.d/0300-two.md"
  printf 'the readme is never rendered\n' > "$R/m.d/README.md"
  printf 'echo a\n' > "$R/t.d/0100-a.txt"; printf 'echo b\n' > "$R/t.d/0200-b.txt"
  printf '# Doc\n\n- rule one\n- rule two\n' > "$R/out/doc.md"
  printf 'echo a\necho b\n' > "$R/out/r.sh"
}
R="$T/m2"; fixture "$R"
rs --root "$R" --check
[ "$RC" = 0 ] && ok || bad "M2: --check on the md+txt fixture must be rc 0, rc=$RC err=[$ERR] out=[$OUT]"
rs --root "$R" out/doc.md
[ "$OUT" = $'# Doc\n\n- rule one\n- rule two' ] && ok || bad "M2: print must drop each header line, got [$OUT]"
grep -q applies: <<<"$OUT" && bad "M2: a header line reached the render" || ok
RSX="$X1" rs --root "$R" --check out/doc.md
[ "$RC" = 1 ] && ok || bad "X1: the mutant must drift on the fixture, rc=$RC"
rm -f "$R/out/doc.md"; rs --root "$R" --write
[ "$RC" = 0 ] && cmp -s "$R/out/doc.md" <(printf '# Doc\n\n- rule one\n- rule two\n') && ok || bad "M2: --write must give the headerless render, rc=$RC"
[ "$(cat "$R/out/r.sh")" = $'echo a\necho b' ] && ok || bad "M2: the txt row must render as before"
printf 'applies: always\n- rule one\n' > "$R/m.d/0200-one.txt"
rs --root "$R" --check out/doc.md
[ "$RC" = 3 ] && ok || bad "M2: a .txt in an md dir must refuse the set (rc 3), rc=$RC"
rm -f "$R/m.d/0200-one.txt"
printf 'out/x\tm.d/\t644\tmdx\n' > "$R/catalog/splits.d/c.tsv"
rs --root "$R" --check
[ "$RC" = 2 ] && grep -q 'bad fragment extension' <<<"$ERR" && ok || bad "M2: an unknown extension must be rc 2, rc=$RC err=[$ERR]"
rm -f "$R/catalog/splits.d/c.tsv"

# ============================== M3 ==============================
n=0
while IFS= read -r -d '' hdr; do
  n=$((n + 1))
  R="$T/m3-$n"; fixture "$R"
  printf '%s- rule one\n' "$hdr" > "$R/m.d/0200-one.md"
  cp "$R/out/doc.md" "$T/doc.before"
  rs --root "$R" --check out/doc.md
  [ "$RC" = 3 ] && grep -qF '0200-one.md' <<<"$ERR" && ok || bad "M3 #$n: header [$hdr] must be rc 3 naming the file, rc=$RC err=[$ERR]"
  rs --root "$R" --write
  [ "$RC" = 3 ] && cmp -s "$R/out/doc.md" "$T/doc.before" && ok || bad "M3 #$n: --write must refuse and leave the render, rc=$RC"
done < <(printf '%s\0' $'applies:\n' $'applies: \n' $'applies: always tests/**\n' $'Applies: always\n' \
  $'applies:  tests/**\n' '' $'applies: always\r\n' $'applies: tests/** \n')
[ "$n" = 8 ] && ok || bad "M3: expected 8 header cases, ran $n"
R="$T/m3-body"; fixture "$R"; printf 'applies: always\n' > "$R/m.d/0200-one.md"
rs --root "$R" --check out/doc.md
[ "$RC" = 3 ] && ok || bad "M3: a header with no body must be rc 3, rc=$RC"

# ============================== M5 ==============================
g() { git -C "$R" -c user.email=t@fixture.test -c user.name=t -c commit.gpgsign=false "$@"; }
mbase() {
  R="$1"; fixture "$R"; rm -f "$R/catalog/splits.d/b.tsv"; scratch_rm "$R/t.d"; scratch_rm "$R/out/r.sh"
  git -C "$R" init -q -b main; g add -A; g commit -qm base
}
R="$T/m5"; mbase "$R"
g checkout -q -b side
printf 'applies: worker/**\n- rule side\n' > "$R/m.d/0250-side.md"
bash "$SCRIPT" --root "$R" --write; g add -A; g commit -qm side
g checkout -q main
printf 'applies: always\n- rule main\n' > "$R/m.d/0260-main.md"
bash "$SCRIPT" --root "$R" --write; g add -A; g commit -qm main
g merge -q side >/dev/null 2>&1
g checkout -q --theirs out/doc.md 2>/dev/null; g add -A; g commit -qm merge >/dev/null 2>&1
rs --root "$R" --write
[ "$RC" = 0 ] && ok || bad "M5: --write after a two-fragment merge must be rc 0, rc=$RC err=[$ERR]"
[ "$(cat "$R/out/doc.md")" = $'# Doc\n\n- rule one\n- rule side\n- rule main\n- rule two' ] && ok || bad "M5: the render must hold both new bodies, got [$(cat "$R/out/doc.md")]"
R="$T/m5x"; mbase "$R"
g checkout -q -b side
printf 'applies: worker/**\n- rule side\n' > "$R/m.d/0250-side.md"
bash "$SCRIPT" --root "$R" --write; g add -A; g commit -qm side
g checkout -q main
printf 'applies: always\n- rule main\n' > "$R/m.d/0260-main.md"
bash "$SCRIPT" --root "$R" --write; g add -A; g commit -qm main
g merge -q side >/dev/null 2>&1
g checkout -q --theirs out/doc.md 2>/dev/null; g add -A; g commit -qm merge >/dev/null 2>&1
RSX="$X2" rs --root "$R" --write
[ "$RC" = 4 ] && ok || bad "X2: a guard that hashes md headers must refuse the clean merge (rc 4), rc=$RC"
R="$T/m5h"; mbase "$R"
g checkout -q -b side
printf -- '- a hand edit\n' >> "$R/out/doc.md"; g commit -qam hand
g checkout -q main
printf 'applies: always\n- rule main\n' > "$R/m.d/0260-main.md"
bash "$SCRIPT" --root "$R" --write; g add -A; g commit -qm main
g merge -q side >/dev/null 2>&1
g checkout -q --theirs out/doc.md 2>/dev/null; g add -A; g commit -qm merge >/dev/null 2>&1
cp "$R/out/doc.md" "$T/m5h.before"
rs --root "$R" --write
[ "$RC" = 4 ] && cmp -s "$R/out/doc.md" "$T/m5h.before" && ok || bad "M5: a hand-edited side must be refused (rc 4), rc=$RC err=[$ERR]"

# ============================== M6 ==============================
R="$T/m6"; scratch_rm "$R"; mkdir -p "$R/catalog/splits.d" "$R/out"
printf 'out/doc.md\tm.d/\t644\tmd\n' > "$R/catalog/splits.d/a.tsv"
printf '# Doc\n# >>> a\nx\n' > "$R/out/doc.md"
rs --root "$R" --cut out/doc.md --min-lines 1
[ "$RC" = 2 ] && grep -q 'does not write md fragments' <<<"$ERR" && ok || bad "M6: --cut on an md row must be rc 2, rc=$RC err=[$ERR]"
[ ! -e "$R/m.d" ] && ok || bad "M6: --cut must write nothing"
rs --root "$R" --cut out/doc.md --min-lines 1 --at '^#'
[ "$RC" = 2 ] && [ ! -e "$R/m.d" ] && ok || bad "M6: --cut --at on an md row must be rc 2 too, rc=$RC"

echo "render-split-md.bh-10696: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
