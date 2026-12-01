#!/bin/bash
# tests/mc-classify-split.bh-10648-test.sh — the merge-conductor classifier
# lib bin/lib/mc/classify.sh is a declared split of config/mc-classify.d/
# under bin/render-split.sh (BH-10648, slice C1 #10663). The --at cut rule
# and the merge guard are pinned by tests/merge-conductor-split.bh-10226-test.sh.
#   P1  golden: the render-split print equals the committed file; the
#       merge-base copy on origin/main equals the render (SKIP if no ref)
#   P2  --check <it> rc 0; --check over every row rc 0; the registry has one
#       row, 3 tab fields, mode 644; bash -n on the render
#   P3  the fragment set: NNNN-<slug>.txt or README.md only, 20 or more
#       fragments, none over 200 lines; a re-cut with the registry's `# cut:`
#       line gives the same names and bytes
#   P4  --write in a scratch copy, after a chmod 755, keeps the bytes and gives
#       mode 644 (the lib is sourced, not executed)
#   M1  mutant: a registry row that says 755 makes the P4 mode check fail
#   P5  tests/split-overlap.bh-9704-test.sh with the mc-classify SO_*
#       values: two plans that each add one fragment are not deferred
# No network, no gh, no LLM. Every scratch tree is under this run's own $T.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

RS=bin/render-split.sh
PH=bin/lib/mc/classify.sh
PD=config/mc-classify.d
PREG=catalog/splits.d/bh-10648-mc-classify.tsv

TOOL="$T/tool"; mkdir -p "$TOOL"
scratch_install_closure "$RS" "$TOOL" >/dev/null || bad "closure install: $RS"
SCRIPT="$TOOL/$RS"
rs() { RC=0; OUT=$(bash "$SCRIPT" "$@" 2>"$T/err") || RC=$?; ERR=$(cat "$T/err"); }

# ============================== P1 golden ==============================
bash "$SCRIPT" --root "$DIR" "$PH" > "$T/print.sh" 2>"$T/err"; RC=$?
[ "$RC" = 0 ] && cmp -s "$T/print.sh" "$DIR/$PH" && ok \
  || bad "P1: the render-split print of $PH must equal the committed file, rc=$RC err=[$(cat "$T/err")] $(cmp "$T/print.sh" "$DIR/$PH" 2>&1)"
MB=$(git -C "$DIR" merge-base origin/main HEAD 2>/dev/null) || MB=
if [ -z "$MB" ]; then
  echo "SKIP P1b: no merge-base of origin/main and HEAD"
elif ! git -C "$DIR" cat-file -e "$MB:$PH" 2>/dev/null; then
  echo "SKIP P1b: $PH is not in $MB"
else
  git -C "$DIR" show "$MB:$PH" | cmp -s - "$T/print.sh" && ok \
    || bad "P1b: the render must equal $PH at the merge-base $MB"
fi

# ============================== P2 check + row ==============================
rs --root "$DIR" --check "$PH"
[ "$RC" = 0 ] && ok || bad "P2: --check $PH must be rc 0, rc=$RC out=[$OUT] err=[$ERR]"
rs --root "$DIR" --check
[ "$RC" = 0 ] && ok || bad "P2: --check over every row must be rc 0, rc=$RC out=[$OUT] err=[$ERR]"
rows=$(grep -v '^#' "$DIR/$PREG" 2>/dev/null | grep -c .)
[ "$rows" = 1 ] && ok || bad "P2: $PREG must hold exactly one row, got $rows"
grep -qxP 'bin/lib/mc/classify.sh\tconfig/mc-classify.d/\t644' "$DIR/$PREG" 2>/dev/null && ok \
  || bad "P2: $PREG must hold the 3-field row $PH TAB $PD/ TAB 644"
bash -n "$DIR/$PH" 2>"$T/err" && ok || bad "P2: $PH must pass bash -n, err=[$(cat "$T/err")]"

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

# ============================== P3 fragment set ==============================
n=0; big=; badname=
for f in "$DIR/$PD"/* "$DIR/$PD"/.[!.]*; do
  [ -e "$f" ] || continue
  b=${f##*/}
  [ "$b" = README.md ] && continue
  if [[ "$b" =~ ^[0-9]{4}-[a-z0-9-]+\.txt$ ]]; then
    n=$((n + 1))
    [ "$(wc -l < "$f")" -le 200 ] || big="$big $b"
  else
    badname="$badname $b"
  fi
done
[ -z "$badname" ] && ok || bad "P3: $PD/ may hold only NNNN-<slug>.txt and README.md, found [$badname]"
[ "$n" -ge 20 ] && ok || bad "P3: $PD/ must hold 20 or more fragments, got $n"
[ -z "$big" ] && ok || bad "P3: no fragment may be over 200 lines, found [$big]"
CUTCMD=$(grep -m1 '^# cut: ' "$DIR/$PREG" 2>/dev/null | sed 's/^# cut: //')
case "$CUTCMD" in
  "bin/render-split.sh --cut $PH "*) ok ;;
  *) bad "P3: $PREG must carry a '# cut: bin/render-split.sh --cut $PH ...' line, got [$CUTCMD]" ;;
esac
if [ -n "$CUTCMD" ]; then
  scratch "$G"; rm -f "$G/$PD"/[0-9]*.txt
  eval "set -- ${CUTCMD#bin/render-split.sh }"
  rs --root "$G" "$@"
  [ "$RC" = 0 ] && diff -r -x README.md "$G/$PD" "$DIR/$PD" >/dev/null && ok \
    || bad "P3: a re-cut from the '# cut:' line must give the committed fragments byte for byte, rc=$RC err=[$ERR] $(diff -rq -x README.md "$G/$PD" "$DIR/$PD" 2>&1 | head -5)"
fi

# ============================== P4 write keeps mode ==============================
# p4 <root>: --write the render after a chmod 755; echo why on failure.
p4() {
  local R="$1"
  chmod 755 "$R/$PH"
  rs --root "$R" --write "$PH"
  [ "$RC" = 0 ] || { echo "--write rc=$RC err=[$ERR]"; return 1; }
  cmp -s "$R/$PH" "$DIR/$PH" || { echo "--write changed the bytes"; return 1; }
  [ "$(stat -c %a "$R/$PH")" = 644 ] || { echo "mode is $(stat -c %a "$R/$PH"), want 644"; return 1; }
}
scratch "$G"
why=$(p4 "$G") && ok || bad "P4: --write must keep the bytes of $PH and give mode 644: $why"
# M1: the registry says 755, so --write gives 755 and p4 must say no.
scratch "$G"
sed -i 's/\t644$/\t755/' "$G/$PREG"
grep -qP '\t755$' "$G/$PREG" || bad "M1 fixture: the registry copy must say 755"
p4 "$G" >/dev/null && bad "M1: a 755 registry row must make the P4 mode check fail (else P4 proves nothing)" || ok

# ============================== P5 not deferred ==============================
RC=0
P5OUT=$(env SO_REG="$PREG" SO_FDIR="$PD" SO_RENDER="$PH" SO_MODE=644 SO_EXT=txt SO_OLD=0100-head \
          bash "$DIR/tests/split-overlap.bh-9704-test.sh" 2>&1) || RC=$?
[ "$RC" = 0 ] && ok || bad "P5: split-overlap for mc-classify must pass, rc=$RC out=[$P5OUT]"

echo "mc-classify-split.bh-10648: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
