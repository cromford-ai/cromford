#!/bin/bash
# tests/pipeline-health-split.bh-10648-test.sh — the pipeline-health lane
# bin/pipeline-health.sh is a declared split of config/pipeline-health.d/
# under bin/render-split.sh (BH-10648, slice C0 #10662). The --at cut rule
# and the merge guard are pinned by tests/merge-conductor-split.bh-10226-test.sh.
#   P1  golden: the render-split print equals the committed file; P1b at the
#       merge-base with origin/main, that base's own fragments render to that
#       base's committed file (SKIP if no ref); F1-F3 pin P1b on a scratch repo
#   P2  --check <it> rc 0; --check over every row rc 0; the registry has one
#       row, 3 tab fields, mode 755; bash -n on the render
#   P3  the fragment set: NNNN-<slug>.txt or README.md only, 20 or more
#       fragments, none over 200 lines; a re-cut with the registry's `# cut:`
#       line gives the same names and bytes for the cut (NN00) fragments
#   P4  --write in a scratch copy keeps the bytes and gives mode 755
#   M1  mutant: a registry row that says 644 makes the P4 mode check fail
#   P5  tests/split-overlap.bh-9704-test.sh with the pipeline-health SO_*
#       values: two plans that each add one fragment are not deferred
# No network, no gh, no LLM. Every scratch tree is under this run's own $T.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

RS=bin/render-split.sh
PH=bin/pipeline-health.sh
PD=config/pipeline-health.d
PREG=catalog/splits.d/bh-10648-pipeline-health.tsv

TOOL="$T/tool"; mkdir -p "$TOOL"
scratch_install_closure "$RS" "$TOOL" >/dev/null || bad "closure install: $RS"
SCRIPT="$TOOL/$RS"
rs() { RC=0; OUT=$(bash "$SCRIPT" "$@" 2>"$T/err") || RC=$?; ERR=$(cat "$T/err"); }

# ============================== P1 golden ==============================
bash "$SCRIPT" --root "$DIR" "$PH" > "$T/print.sh" 2>"$T/err"; RC=$?
[ "$RC" = 0 ] && cmp -s "$T/print.sh" "$DIR/$PH" && ok \
  || bad "P1: the render-split print of $PH must equal the committed file, rc=$RC err=[$(cat "$T/err")] $(cmp "$T/print.sh" "$DIR/$PH" 2>&1)"
# P1b split fidelity at the base: the merge-base's OWN fragments render to the
# merge-base's committed $PH. (Until 2026-11-30 P1b compared HEAD's render with
# the base's $PH, which froze the script's content: every PR that changed a
# fragment and re-rendered failed it. HEAD's render == HEAD's $PH is P1 above.)
# p1b <repo> <rev>: echo why and rc 1 when <rev>'s fragments do not render to
# <rev>'s $PH; rc 2 (SKIP) when <rev> has no $PH or no fragment dir.
p1b() {
  local R="$1" REV="$2" B="$T/p1b-base" f
  git -C "$R" cat-file -e "$REV:$PH" 2>/dev/null || return 2
  git -C "$R" cat-file -e "$REV:$PD" 2>/dev/null || return 2
  scratch_rm "$B"; mkdir -p "$B/catalog/splits.d" "$B/$PD" "$B/$(dirname "$PH")"
  git -C "$R" show "$REV:$PREG" > "$B/$PREG" 2>/dev/null || { echo "no $PREG at $REV"; return 1; }
  git -C "$R" show "$REV:$PH" > "$B/$PH"
  for f in $(git -C "$R" ls-tree --name-only "$REV" "$PD/"); do
    git -C "$R" show "$REV:$f" > "$B/$f"
  done
  bash "$SCRIPT" --root "$B" "$PH" > "$T/p1b-print.sh" 2>"$T/err" \
    || { echo "render of the fragments at $REV failed: $(cat "$T/err")"; return 1; }
  cmp -s "$T/p1b-print.sh" "$B/$PH" || { echo "the fragments at $REV do not render to $PH at $REV"; return 1; }
}
MB=$(git -C "$DIR" merge-base origin/main HEAD 2>/dev/null) || MB=
if [ -z "$MB" ]; then
  echo "SKIP P1b: no merge-base of origin/main and HEAD"
else
  why=$(p1b "$DIR" "$MB"); RC=$?
  case $RC in
    0) ok ;;
    2) echo "SKIP P1b: $PH or $PD is not in $MB" ;;
    *) bad "P1b: split fidelity at the merge-base $MB: $why" ;;
  esac
fi
# P1b fixtures in a scratch repo. base: two fragments and their render.
FX="$T/p1b-fx"; scratch_rm "$FX"; mkdir -p "$FX/catalog/splits.d" "$FX/$PD" "$FX/bin"
cp "$DIR/$PREG" "$FX/$PREG"
printf '#!/bin/bash\n# head\necho a\n' > "$FX/$PD/0100-head.txt"
printf '# tail\necho b\n' > "$FX/$PD/0200-tail.txt"
cat "$FX/$PD"/0100-head.txt "$FX/$PD"/0200-tail.txt > "$FX/$PH"
fxgit() { git -C "$FX" -c user.email=t@t -c user.name=t "$@" >/dev/null 2>&1; }
fxgit init -q; fxgit add -A; fxgit commit -q -m base; FXB=$(git -C "$FX" rev-parse HEAD)
# PR: a fragment's content changes and the render is re-rendered from it.
printf '# tail\necho b\necho c\n' > "$FX/$PD/0200-tail.txt"
cat "$FX/$PD"/0100-head.txt "$FX/$PD"/0200-tail.txt > "$FX/$PH"
fxgit commit -q -am pr
# F1: the old P1b (HEAD's render vs the base's $PH) fails a correct PR ...
git -C "$FX" show "$FXB:$PH" | cmp -s - "$FX/$PH" && bad "F1: the old P1b form must fail a content-changing PR (fixture proves nothing)" || ok
# F2: ... and the new P1b passes it.
why=$(p1b "$FX" "$FXB") && ok || bad "F2: new P1b must pass a PR that changes a fragment and re-renders: $why"
# F3: a base whose fragments do NOT render to its $PH fails the new P1b.
printf 'echo hand-edit\n' >> "$FX/$PH"; fxgit commit -q -am drift
p1b "$FX" "$(git -C "$FX" rev-parse HEAD)" >/dev/null; RC=$?
[ "$RC" = 1 ] && ok || bad "F3: new P1b must fail a base whose fragments do not render to its $PH, rc=$RC"

# ============================== P2 check + row ==============================
rs --root "$DIR" --check "$PH"
[ "$RC" = 0 ] && ok || bad "P2: --check $PH must be rc 0, rc=$RC out=[$OUT] err=[$ERR]"
rs --root "$DIR" --check
[ "$RC" = 0 ] && ok || bad "P2: --check over every row must be rc 0, rc=$RC out=[$OUT] err=[$ERR]"
rows=$(grep -v '^#' "$DIR/$PREG" 2>/dev/null | grep -c .)
[ "$rows" = 1 ] && ok || bad "P2: $PREG must hold exactly one row, got $rows"
grep -qxP 'bin/pipeline-health.sh\tconfig/pipeline-health.d/\t755' "$DIR/$PREG" 2>/dev/null && ok \
  || bad "P2: $PREG must hold the 3-field row $PH TAB $PD/ TAB 755"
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
  # The re-cut judges the CUT fragments (NN00-<slug>.txt) only. A block added
  # after the cut is a new fragment numbered between its neighbours
  # (config/pipeline-health.d/README.md: `2950-<slug>.txt`), and a re-cut
  # never makes such a name, so the re-cut runs on the render of the NN00
  # fragments alone. P1 and --check still pin the render to every fragment.
  # (BH-11803 added the first such fragment, 4850; before, P3 was red for any
  # add, against its own P5 case.)
  scratch "$G"; rm -f "$G/$PD"/[0-9]*.txt
  ( LC_ALL=C; set +f; for f in "$DIR/$PD"/[0-9][0-9]00-*.txt; do cat "$f"; done ) > "$G/$PH"
  eval "set -- ${CUTCMD#bin/render-split.sh }"
  rs --root "$G" "$@"
  P3X=(-x README.md -x '[0-9][0-9][1-9][0-9]-*' -x '[0-9][0-9][0-9][1-9]-*')
  [ "$RC" = 0 ] && diff -r "${P3X[@]}" "$G/$PD" "$DIR/$PD" >/dev/null && ok \
    || bad "P3: a re-cut from the '# cut:' line must give the committed NN00 fragments byte for byte, rc=$RC err=[$ERR] $(diff -rq "${P3X[@]}" "$G/$PD" "$DIR/$PD" 2>&1 | head -5)"
fi

# ============================== P4 write keeps mode ==============================
# p4 <root>: --write the render after a chmod 644; echo why on failure.
p4() {
  local R="$1"
  chmod 644 "$R/$PH"
  rs --root "$R" --write "$PH"
  [ "$RC" = 0 ] || { echo "--write rc=$RC err=[$ERR]"; return 1; }
  cmp -s "$R/$PH" "$DIR/$PH" || { echo "--write changed the bytes"; return 1; }
  [ "$(stat -c %a "$R/$PH")" = 755 ] || { echo "mode is $(stat -c %a "$R/$PH"), want 755"; return 1; }
}
scratch "$G"
why=$(p4 "$G") && ok || bad "P4: --write must keep the bytes of $PH and give mode 755: $why"
# M1: the registry says 644, so --write gives 644 and p4 must say no.
scratch "$G"
sed -i 's/\t755$/\t644/' "$G/$PREG"
grep -qP '\t644$' "$G/$PREG" || bad "M1 fixture: the registry copy must say 644"
p4 "$G" >/dev/null && bad "M1: a 644 registry row must make the P4 mode check fail (else P4 proves nothing)" || ok

# ============================== P5 not deferred ==============================
RC=0
P5OUT=$(env SO_REG="$PREG" SO_FDIR="$PD" SO_RENDER="$PH" SO_MODE=755 SO_EXT=txt SO_OLD=0100-head \
          bash "$DIR/tests/split-overlap.bh-9704-test.sh" 2>&1) || RC=$?
[ "$RC" = 0 ] && ok || bad "P5: split-overlap for pipeline-health must pass, rc=$RC out=[$P5OUT]"

echo "pipeline-health-split.bh-10648: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
