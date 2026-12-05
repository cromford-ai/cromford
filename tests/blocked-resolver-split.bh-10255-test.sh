#!/bin/bash
# tests/blocked-resolver-split.bh-10255-test.sh — the blocked resolver
# bin/blocked-resolver.sh is a declared split of config/blocked-resolver.d/
# under bin/render-split.sh (BH-10255, slice C1 of #10227, target #4 of
# BH-9704). C0 (BH-10227) cut the head; C1 re-synced it, cut the tail from 5000
# and registered the folder.
#   B1  golden: the render-split print of the resolver equals the committed
#       file; --check <it> rc 0; --check over every row rc 0; exactly one
#       registry row names it, 3 fields, dir config/blocked-resolver.d/, mode 755
#   B2  the fragment set: NNNN-<slug>.txt or README.md only; the 16 C0 head
#       names all present; 8 or more tail fragments, all numbered 5000-9999;
#       each fragment passes bash -n alone
#   B3  --write in a scratch copy keeps the bytes and gives mode 755
#   B4  the merge guard on the real fragments: two branches that each add a
#       fragment (1650-x, 5050-y) merge and --write rc 0 with both lines; a
#       branch that hand-edited the render is refused rc 4, the edit kept
#   B5  the Generated files row (gen_table_paths has it, gen_nocommit_paths
#       does not, regen_cmd_for maps it to the renderer) and the list-files
#       rows: the list-file lint in a scratch repo with the shipped catalog
#       refuses a render-only grow and a grow with no new module, and passes a
#       grow with a fragment edit and a new module, and a shrink
#   B6  tests/split-overlap.bh-9704-test.sh with the resolver SO_* values: two
#       plans that each add one resolver fragment are not deferred
#   B7  the README: REGISTERED in Adoption state, one table row per fragment
#   B8  the suite leaves `git status --porcelain` unchanged
#   MB1 mutant: one changed byte in the last tail fragment of a scratch copy
#       turns --check red (B1 is real)
#   MB2 mutant: a renderer whose guard always says yes drops the hand edit
#       (B4 is real)
# No network, no gh, no LLM.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

RS=bin/render-split.sh
BR=bin/blocked-resolver.sh
BD=config/blocked-resolver.d
BREG=catalog/splits.d/bh-10255-blocked-resolver.tsv
NAME_RE='^[0-9]{4}-[a-z0-9][a-z0-9-]*\.txt$'
C0_NAMES="0100-head.txt 0200-br-queue-enq.txt 0300-stamp.txt 0400-br-note-conflict-lines.txt
0500-br-prov-promote.txt 0600-br-rank-rows.txt 0700-br-lead-review.txt 0800-br-finished.txt
0900-br-epoch-or-zero.txt 1000-br-pr-ref.txt 1100-br-board-status.txt 1200-br-resolve-merged.txt
1300-br-enqueue-fresh.txt 1400-br-is-sha.txt 1500-br-rebuild-fresh.txt 1600-br-rebuild-retry.txt"

STATUS0=$(git -C "$DIR" status --porcelain 2>/dev/null)

TOOL="$T/tool"; mkdir -p "$TOOL"
scratch_install_closure "$RS" "$TOOL" >/dev/null || bad "closure install: $RS"
SCRIPT="$TOOL/$RS"
MB2="$TOOL/bin/render-split-mb2.sh"
sed 's/^rs_guard() {$/rs_guard() { return 0/' "$SCRIPT" > "$MB2"
cmp -s "$MB2" "$SCRIPT" && bad "MB2: the mutant changed nothing"
rs() { RC=0; OUT=$(bash "${RSX:-$SCRIPT}" "$@" 2>"$T/err") || RC=$?; ERR=$(cat "$T/err"); }

# ============================== B1 golden ==============================
bash "$SCRIPT" --root "$DIR" "$BR" 2>"$T/err" > "$T/print.sh"; RC=$?
[ "$RC" = 0 ] && cmp -s "$T/print.sh" "$DIR/$BR" && ok \
  || bad "B1: the render-split print of $BR must equal the committed file, rc=$RC err=[$(cat "$T/err")] $(cmp "$T/print.sh" "$DIR/$BR" 2>&1)"
rs --root "$DIR" --check "$BR"
[ "$RC" = 0 ] && ok || bad "B1: --check $BR must be rc 0, rc=$RC out=[$OUT] err=[$ERR]"
rs --root "$DIR" --check
[ "$RC" = 0 ] && ok || bad "B1: --check over every row must be rc 0, rc=$RC out=[$OUT] err=[$ERR]"
n=$(cat "$DIR"/catalog/splits.d/*.tsv | LC_ALL=C grep -c -P "^\Q$BR\E\t")
[ "$n" = 1 ] && ok || bad "B1: exactly one registry row must name $BR, got $n"
grep -qxP 'bin/blocked-resolver.sh\tconfig/blocked-resolver.d/\t755' "$DIR/$BREG" 2>/dev/null && ok \
  || bad "B1: $BREG must hold the 3-field row $BR TAB $BD/ TAB 755"

# ============================== B2 fragment set ==============================
badname=; tails=0; heads=; badtail=; badsyn=
for f in "$DIR/$BD"/* "$DIR/$BD"/.[!.]*; do
  [ -e "$f" ] || continue
  b=${f##*/}
  [ "$b" = README.md ] && continue
  if [[ "$b" =~ $NAME_RE ]] && [ -f "$f" ] && [ ! -L "$f" ]; then
    num=$((10#${b:0:4}))
    if [ "$num" -ge 5000 ]; then tails=$((tails + 1)); else heads="$heads $b"; fi
    [ "$num" -lt 5000 ] || [ "$num" -le 9999 ] || badtail="$badtail $b"
    bash -n "$f" 2>/dev/null || badsyn="$badsyn $b"
  else
    badname="$badname $b"
  fi
done
[ -z "$badname" ] && ok || bad "B2: $BD/ may hold only NNNN-<slug>.txt and README.md, found [$badname]"
missing=
for b in $C0_NAMES; do [ -f "$DIR/$BD/$b" ] || missing="$missing $b"; done
[ -z "$missing" ] && ok || bad "B2: the C0 head fragments must all stay, missing [$missing]"
[ "$(echo $heads | wc -w)" = 16 ] && ok || bad "B2: the head must be the 16 C0 fragments, got [$heads]"
[ "$tails" -ge 8 ] && ok || bad "B2: 8 or more tail fragments numbered 5000-9999, got $tails"
[ -z "$badtail" ] && ok || bad "B2: tail fragments numbered over 9999: [$badtail]"
[ -z "$badsyn" ] && ok || bad "B2: each fragment must pass bash -n alone, failed [$badsyn]"

# scratch <root>: the registry, every fragment dir and every render.
scratch() {
  local G="$1" r d
  scratch_rm "$G"; mkdir -p "$G/catalog"
  cp -r "$DIR/catalog/splits.d" "$G/catalog/"
  while IFS=$'\t' read -r r d _; do
    case "$r" in ''|'#'*) continue ;; esac
    mkdir -p "$G/$(dirname "$r")" "$G/$(dirname "${d%/}")"
    cp -p "$DIR/$r" "$G/$r"; cp -r "$DIR/${d%/}" "$G/${d%/}"
  done < <(cat "$DIR"/catalog/splits.d/*.tsv)
}
G="$T/g"

# ============================== B3 write ==============================
scratch "$G"; chmod 644 "$G/$BR"
rs --root "$G" --write "$BR"
[ "$RC" = 0 ] && cmp -s "$G/$BR" "$DIR/$BR" && ok || bad "B3: --write must keep the bytes of $BR, rc=$RC err=[$ERR]"
[ "$(stat -c %a "$G/$BR")" = 755 ] && ok || bad "B3: --write must give $BR mode 755, got $(stat -c %a "$G/$BR")"

# ============================== MB1 one changed byte ==============================
scratch "$G"
LASTT=$(LC_ALL=C ls -1 "$G/$BD" | LC_ALL=C grep -E "$NAME_RE" | tail -1)
python3 -I -c 'import sys; p=sys.argv[1]; b=bytearray(open(p,"rb").read()); b[len(b)//2]^=1; open(p,"wb").write(b)' "$G/$BD/$LASTT"
rs --root "$G" --check "$BR"
[ "$RC" = 1 ] && ok || bad "MB1: one changed byte in $LASTT must make --check $BR rc 1 (else B1 proves nothing), rc=$RC out=[$OUT]"

# ============================== B4 the merge guard ==============================
g() { git -C "$R" -c user.email=t@fixture.test -c user.name=t -c commit.gpgsign=false "$@"; }
# b4 <root> <hand 0|1> -> a: adds 1650 + --write; b: adds 5050 + --write, or
# (hand=1) appends `: HAND` to the render with no fragment. Then a merges b
# and takes b's render on a conflict; the merge is left in progress.
b4() {
  R="$1"; scratch "$R"; git -C "$R" init -q -b main; g add -A; g commit -qm base
  g checkout -q -b a
  printf ': bh1_x\n' > "$R/$BD/1650-x.txt"
  bash "$SCRIPT" --root "$R" --write "$BR" || bad "B4 fixture: --write on branch a"
  g add -A; g commit -qm a
  g checkout -q -b b main
  if [ "$2" = 1 ]; then
    printf ': HAND\n' >> "$R/$BR"
  else
    printf ': bh2_y\n' > "$R/$BD/5050-y.txt"
    bash "$SCRIPT" --root "$R" --write "$BR" || bad "B4 fixture: --write on branch b"
  fi
  g add -A; g commit -qm b
  g checkout -q a
  g merge -q --no-edit --no-commit b >/dev/null 2>&1 || :
  g checkout -q --theirs -- "$BR" 2>/dev/null || :
  g add -- "$BR"
  git -C "$R" rev-parse -q --verify MERGE_HEAD >/dev/null || bad "B4 fixture: the merge must be in progress"
}
R4="$T/b4"
b4 "$R4" 0
rs --root "$R4" --write "$BR"
[ "$RC" = 0 ] && grep -qxF ': bh1_x' "$R4/$BR" && grep -qxF ': bh2_y' "$R4/$BR" && ok \
  || bad "B4: two fragment-adding branches merged: --write must be rc 0 and keep both lines, rc=$RC err=[$ERR]"
rs --root "$R4" --check "$BR"
[ "$RC" = 0 ] && ok || bad "B4: --check after the merge write must be rc 0, rc=$RC out=[$OUT] err=[$ERR]"
bash -n "$R4/$BR" 2>"$T/err" && ok || bad "B4: the merged render must pass bash -n, err=[$(cat "$T/err")]"
b4 "$R4" 1
rs --root "$R4" --write "$BR"
[ "$RC" = 4 ] && grep -qxF ': HAND' "$R4/$BR" && grep -qF 'edited by hand' <<<"$ERR" && ok \
  || bad "B4: a hand-edited render side must be refused rc 4 and keep ': HAND', rc=$RC err=[$ERR]"
b4 "$R4" 1
RSX="$MB2" rs --root "$R4" --write "$BR"
grep -qxF ': HAND' "$R4/$BR" && bad "MB2: a guard that always says yes must drop ': HAND' (else B4 proves nothing), rc=$RC" || ok

# ============================== B5 Generated files + list-files ==============================
# shellcheck source=/dev/null
. "$DIR/bin/lib/generated-table.sh" || bad "B5: cannot load bin/lib/generated-table.sh"
# The table at a scratch commit of this checkout's tail.md (the working tree,
# so the suite proves the row before and after it is committed).
GR="$T/gt"; mkdir -p "$GR/docs/verification-map/index"
cp "$DIR/docs/verification-map/index/tail.md" "$GR/docs/verification-map/index/"
R="$GR"; git -C "$R" init -q -b main; g add -A; g commit -qm t
GTP=$(gen_table_paths "$GR" HEAD); GNC=$(gen_nocommit_paths "$GR" HEAD)
grep -qx "$BR" <<<"$GTP" && ok || bad "B5: gen_table_paths must hold $BR"
grep -qx "$BR" <<<"$GNC" && bad "B5: gen_nocommit_paths must not hold $BR (the render is committed)" || ok
blk() { sed -n "/^$1()/,/^}/p" "$DIR/bin/batch-resolve.sh"; }
SRC="$(blk regen_table)"$'\n'"$(blk regen_cmd_for)"
[ -n "$(blk regen_table)" ] && [ -n "$(blk regen_cmd_for)" ] && ok || bad "B5: cannot extract regen_table/regen_cmd_for from bin/batch-resolve.sh"
got=$(cd "$GR" && bash -c "show_base() { git show \"HEAD:\$1\" 2>/dev/null; }
$SRC
REGEN_TABLE=\$(regen_table)
regen_cmd_for '$BR'")
[ "$got" = "bin/render-split.sh --write" ] && ok || bad "B5: regen_cmd_for $BR must print 'bin/render-split.sh --write', got [$got]"
grep -qxP 'bin/blocked-resolver.sh\trendered config/blocked-resolver.d/\t.+' "$DIR/catalog/list-files.tsv" && ok \
  || bad "B5: catalog/list-files.tsv must hold the 'rendered $BD/' row for $BR"
# lint <label> <want rc 0|nz> <setup...>: a scratch repo with the shipped
# catalog, the resolver, its fragments and its module folder on main; the
# setup runs on branch pr, then the lint diffs pr against main.
LR="$T/lint"
lint() {
  local label="$1" want="$2" rc; shift 2
  R="$LR"; scratch_rm "$R"; mkdir -p "$R/bin" "$R/catalog" "$R/config"
  cp "$DIR/bin/list-file-lint.sh" "$R/bin/"
  cp "$DIR/catalog/list-files.tsv" "$R/catalog/"
  cp -p "$DIR/$BR" "$R/$BR"; cp -r "$DIR/$BD" "$R/config/"
  mkdir -p "$R/bin/blocked-resolver.d"; printf ': m0\n' > "$R/bin/blocked-resolver.d/bh-1-m0.sh"
  git -C "$R" init -q -b main; g add -A; g commit -qm base
  g checkout -q -b pr
  "$@"
  g add -A; g commit -qm pr
  (cd "$R" && bash bin/list-file-lint.sh --base main) > "$T/lint.out" 2>&1; rc=$?
  if [ "$want" = 0 ]; then
    [ "$rc" = 0 ] && ok || bad "B5: list-file lint, $label: want rc 0, got rc $rc [$(head -3 "$T/lint.out" | tr '\n' ' ')]"
  else
    [ "$rc" != 0 ] && ok || bad "B5: list-file lint, $label: want rc != 0, got rc 0"
  fi
}
grow_render() { printf ': grow\n' >> "$R/$BR"; }
grow_frag()   { printf ': grow\n' >> "$R/$BD/5700-one-pr-run.txt"; grow_render; }
new_module()  { printf ': m1\n' > "$R/bin/blocked-resolver.d/bh-2-m1.sh"; }
shrink()      { sed -i '$d' "$R/$BD/5700-one-pr-run.txt"; sed -i '$d' "$R/$BR"; }
lint "render-only grow" nz grow_render
lint "grow + fragment edit + new module" 0 eval 'grow_frag; new_module'
lint "grow + fragment edit, no module" nz grow_frag
lint "shrink with a fragment edit" 0 shrink

# ============================== B6 not deferred ==============================
RC=0
B6OUT=$(env SO_REG="$BREG" SO_FDIR="$BD" SO_RENDER="$BR" SO_MODE=755 SO_EXT=txt SO_OLD=0100-head \
          bash "$DIR/tests/split-overlap.bh-9704-test.sh" 2>&1) || RC=$?
[ "$RC" = 0 ] && ok || bad "B6: split-overlap for the blocked resolver must pass, rc=$RC out=[$B6OUT]"

# ============================== B7 README ==============================
RD="$DIR/$BD/README.md"
ADOPT=$(sed -n '/^## Adoption state/,/^## /p' "$RD")
grep -q 'REGISTERED' <<<"$ADOPT" && ok || bad "B7: the README Adoption state must say REGISTERED"
nf=$(LC_ALL=C ls -1 "$DIR/$BD" | LC_ALL=C grep -cE "$NAME_RE"); nr=$(grep -c '^| `[0-9]\{4\}-' "$RD")
[ "$nf" = "$nr" ] && ok || bad "B7: $nf fragments, $nr README table rows"
for f in "$DIR/$BD"/[0-9]*.txt; do
  grep -qF "| \`${f##*/}\` |" "$RD" || bad "B7: README has no row for ${f##*/}"
done

# ============================== B8 ==============================
[ "$(git -C "$DIR" status --porcelain 2>/dev/null)" = "$STATUS0" ] && ok || bad "B8: the suite changed git status of $DIR"

echo "blocked-resolver-split.bh-10255: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
