#!/bin/bash
# tests/blocked-resolver-split.bh-10227-test.sh — config/blocked-resolver.d/
# holds the HEAD of bin/blocked-resolver.sh as verbatim fragments (BH-10227 C0,
# target #4 of BH-9704). C1 (BH-10255) added the tail and the registry row; on
# the real checkout this suite now runs the renderer's full golden (S6). The
# mutants build a head-only scratch (mk), so S3 and M1-M6 stay live.
#   S1  names: NNNN-<slug>.txt or README.md, no dotfile/subdir/symlink, >= 2 fragments
#   S2  each fragment: non-empty, final newline, no CR, no merge marker, bash -n alone
#   S3  prefix golden: the LC_ALL=C concatenation is a byte prefix of the script
#       at the last commit that wrote a fragment, a tail remains, and the prefix ends
#       on a line boundary; then the concatenation matches the README
#       `Cut digest:` line (sha256 and byte count). BH-11216: the test host runs
#       suites in a history-less snapshot (bin/test-impact-gate.sh
#       snapshot_tree), where the last writer is the snapshot's root commit and
#       holds a script edited after the cut. A last writer with no parent, or no
#       git, is "no cut history": S3 then checks the line boundary and the
#       digest only, and prints one NOTE S3 line
#   S4  README: an "Adoption state" section and one table row per fragment
#   S5  size: the head is at most 285,000 bytes
#   S6  forward arm: a split-registry row names the script -> the renderer's
#       --check of the script is rc 0 (S3 and S5 are skipped then)
#   S7  the suite leaves `git status --porcelain` unchanged
#   S8  the gh-guard marker rule (catalog/silence-markers.tsv) skips a split
#       fragment, whose bytes are a copy of the render, and still hits the
#       same line in bin/ (0100-head.txt copies main's line 212, a comment
#       that names the marker with no reason after it)
#   M1-M5 mutants in scratch git repos: one changed byte (S3 red), a fragment
#       cut mid-line (S3 red), a stray 0150-X.txt (S1 red), a later commit that
#       edits line 2 of the script (S3 green; with no git, digest only), a
#       registry row with no tail (S6 red), a wrong Cut digest line (M6, S3 red)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

FDIR=config/blocked-resolver.d
SCRIPT=bin/blocked-resolver.sh
HEAD_CAP=285000
RS=bin/render-split.sh
NAME_RE='^[0-9]{4}-[a-z0-9][a-z0-9-]*\.txt$'
G() { git -c user.email=t@t -c user.name=t -c commit.gpgsign=false "$@"; }

# frags <root>: the fragment paths in LC_ALL=C name order.
frags() { (cd "$1" && LC_ALL=C ls -1 "$FDIR" 2>/dev/null | LC_ALL=C grep -E "$NAME_RE" | sed "s#^#$1/$FDIR/#"); }

# reg_row <root>: the split-registry line that names the script, if any.
reg_row() {
  local f
  for f in "$1"/catalog/splits.d/*.tsv; do
    [ -f "$f" ] || continue
    LC_ALL=C grep -m1 -P "^\Q$SCRIPT\E\t" "$f" && return 0
  done
  return 1
}

# Each check sets MSG and returns 0 (green) or 1 (red).
s1() { # names
  local R="$1" e name n=0
  MSG=
  [ -d "$R/$FDIR" ] || { MSG="no dir $FDIR/"; return 1; }
  while IFS= read -r -d '' e; do
    name=${e##*/}
    [ -L "$e" ] && { MSG="$name: a symlink"; return 1; }
    [ -f "$e" ] || { MSG="$name: not a regular file"; return 1; }
    [ "$name" = README.md ] && continue
    [[ "$name" =~ $NAME_RE ]] || { MSG="$name: bad name"; return 1; }
    n=$((n + 1))
  done < <(find "$R/$FDIR" -mindepth 1 -maxdepth 1 -print0)
  [ "$n" -ge 2 ] || { MSG="only $n fragment(s)"; return 1; }
  # A fragment name that sorts the same in C order and in name order is all
  # the renderer reads; a duplicate number would make the order ambiguous.
  local dup
  dup=$(frags "$R" | sed 's#.*/##' | cut -c1-4 | sort | uniq -d | head -1)
  [ -z "$dup" ] || { MSG="number $dup used twice"; return 1; }
  return 0
}

s2() { # each fragment alone
  local f
  MSG=
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    [ -s "$f" ] || { MSG="${f##*/}: empty"; return 1; }
    [ -z "$(tail -c1 -- "$f")" ] || { MSG="${f##*/}: no final newline"; return 1; }
    ! LC_ALL=C grep -q $'\r' -- "$f" || { MSG="${f##*/}: a CR byte"; return 1; }
    ! LC_ALL=C grep -a -q -E '^(<<<<<<<|>>>>>>>) ' -- "$f" || { MSG="${f##*/}: a merge marker"; return 1; }
    bash -n "$f" 2>/dev/null || { MSG="${f##*/}: fails bash -n alone"; return 1; }
  done < <(frags "$1")
  return 0
}

# pinned <root> <out>: write the script the prefix is pinned to; PIN names it.
# PIN_REAL=1 only when the last commit that wrote a fragment holds the script and has
# a parent in this history. A root commit (a git archive snapshot), a shallow
# boundary or no git is no cut history: PIN_REAL=0 and PIN_WHY says why, and
# <out> is the working-tree script (mk still reads its tail bytes).
pinned() {
  local R="$1" out="$2" c=
  PIN_REAL=0; PIN_WHY="no git"
  if git -C "$R" rev-parse --git-dir >/dev/null 2>&1; then
    # Fragments only: a README edit (the Cut digest line, the table) is not a cut.
    c=$(git -C "$R" log -1 --format=%H -- ":(glob)$FDIR/[0-9][0-9][0-9][0-9]-*.txt" 2>/dev/null) || c=
    PIN_WHY="no commit wrote a $FDIR/ fragment"
  fi
  if [ -n "$c" ] && git -C "$R" cat-file -e "$c:$SCRIPT" 2>/dev/null; then
    if git -C "$R" rev-parse -q --verify "$c^" >/dev/null 2>&1; then
      PIN_REAL=1; PIN_WHY=
      PIN="commit ${c:0:12}"
      git -C "$R" show "$c:$SCRIPT" > "$out"
      return
    fi
    PIN_WHY="the last writer ${c:0:12} has no parent in this history"
  elif [ -n "$c" ]; then
    PIN_WHY="the last writer ${c:0:12} holds no $SCRIPT"
  fi
  PIN="working tree"
  cp -- "$R/$SCRIPT" "$out"
}

# digest <root> <head>: <head> (the concatenation) must match the README
# `Cut digest: sha256 <hex16> <hex16> <hex16> <hex16> <n> bytes` line (the
# sha256 in four groups: the share-mirror leakcheck refuses a 32-hex and a
# 64-hex token).
digest() {
  local rd="$1/$FDIR/README.md" line want_h want_n h n
  line=$(grep -m1 -E '^Cut digest: ' "$rd" 2>/dev/null)
  [[ "$line" =~ ^Cut\ digest:\ sha256\ ([0-9a-f]{16})\ ([0-9a-f]{16})\ ([0-9a-f]{16})\ ([0-9a-f]{16})\ ([0-9]+)\ bytes$ ]] \
    || { MSG="no Cut digest line in README.md"; return 1; }
  want_h=${BASH_REMATCH[1]}${BASH_REMATCH[2]}${BASH_REMATCH[3]}${BASH_REMATCH[4]}; want_n=${BASH_REMATCH[5]}
  h=$(sha256sum < "$2"); h=${h%% *}; n=$(wc -c < "$2")
  [ "$h" = "$want_h" ] && [ "$n" = "$want_n" ] \
    || { MSG="fragments do not match the README Cut digest ($n B sha256 ${h:0:12}, line says $want_n B ${want_h:0:12}; re-cut? update the line)"; return 1; }
  return 0
}

s3() { # prefix golden
  local R="$1" t n total last
  MSG=
  t=$(mktemp -d "$T/s3.XXXXXX")
  # shellcheck disable=SC2046
  frags "$R" | tr '\n' '\0' | xargs -0 cat -- > "$t/head" 2>/dev/null
  n=$(wc -c < "$t/head")
  [ "$n" -gt 0 ] || { MSG="empty head"; return 1; }
  pinned "$R" "$t/script" || { MSG="cannot read $SCRIPT"; return 1; }
  if [ "$PIN_REAL" != 1 ]; then
    # No cut history: the working-tree script may carry edits made after the
    # cut, so compare with nothing but the folder's own record of the cut.
    echo "NOTE S3: no cut history ($PIN_WHY): digest only"
    last=$(tail -c1 "$t/head" | od -An -c | tr -d ' ')
    [ "$last" = '\n' ] || { MSG="the prefix ends mid-line at byte $n"; return 1; }
    digest "$R" "$t/head"
    return
  fi
  total=$(wc -c < "$t/script")
  [ "$n" -lt "$total" ] || { MSG="the head ($n B) is not shorter than $SCRIPT ($total B): no tail remains"; return 1; }
  head -c "$n" "$t/script" | cmp -s - "$t/head" \
    || { MSG="the fragments are not a byte prefix of $SCRIPT at the $PIN ($(head -c "$n" "$t/script" | cmp - "$t/head" 2>&1 | head -1))"; return 1; }
  last=$(head -c "$n" "$t/script" | tail -c1 | od -An -c | tr -d ' ')
  [ "$last" = '\n' ] || { MSG="the prefix ends mid-line at byte $n"; return 1; }
  digest "$R" "$t/head"
}

s4() { # README
  local R="$1" rd="$1/$FDIR/README.md" nf nr f
  MSG=
  [ -f "$rd" ] || { MSG="no README.md"; return 1; }
  [ "$(grep -c 'Adoption state' "$rd")" -ge 1 ] || { MSG="no Adoption state section"; return 1; }
  nf=$(frags "$R" | grep -c .); nr=$(grep -c '^| `[0-9]\{4\}-' "$rd")
  [ "$nf" = "$nr" ] || { MSG="$nf fragments, $nr README table rows"; return 1; }
  while IFS= read -r f; do
    grep -qF "| \`${f##*/}\` |" "$rd" || { MSG="README has no row for ${f##*/}"; return 1; }
  done < <(frags "$R")
  return 0
}

s5() { # size
  local n
  MSG=
  n=$(frags "$1" | tr '\n' '\0' | xargs -0 cat -- 2>/dev/null | wc -c)
  [ "$n" -le "$HEAD_CAP" ] || { MSG="head is $n B, cap $HEAD_CAP"; return 1; }
  return 0
}

s6() { # forward arm: the renderer's full golden
  local R="$1" rs="${2:-$DIR/$RS}" rc
  MSG=
  bash "$rs" --root "$R" --check "$SCRIPT" > "$T/s6.out" 2>&1; rc=$?
  [ "$rc" = 0 ] || { MSG="render-split --check $SCRIPT rc $rc: $(head -3 "$T/s6.out" | tr '\n' ' ')"; return 1; }
  return 0
}

STATUS0=$(git -C "$DIR" status --porcelain 2>/dev/null)

# ============================== the real checkout ==============================
s1 "$DIR" && ok || bad "S1: $MSG"
s2 "$DIR" && ok || bad "S2: $MSG"
if ROW=$(reg_row "$DIR"); then
  echo "SKIP S3 S5: registered ($ROW)"
  s6 "$DIR" && ok || bad "S6: $MSG"
else
  echo "SKIP S6 not registered"
  s3 "$DIR" && ok || bad "S3: $MSG"
  s5 "$DIR" && ok || bad "S5: $MSG"
fi
s4 "$DIR" && ok || bad "S4: $MSG"

# ============================== mutants ==============================
# mk <root>: a scratch git repo with the HEAD fragments only (numbers below
# 5000: since BH-10255 C1 the real folder is the whole script, so the C0
# prefix check runs on the head the C0 cut made) and a clean script (the head
# concatenation, then the pinned script's bytes after the head), an empty init
# commit and then the base commit. The scratch README's `Cut digest:` line is
# set to the head's digest, the line the C0 README carried. The base has a
# parent, so S3 in the scratch repo takes the real-pin path even when $DIR is
# a snapshot.
mk() {
  local R="$1" n h
  scratch_rm "$R"; mkdir -p "$R/bin" "$R/config"
  cp -r "$DIR/$FDIR" "$R/config/"
  rm -f -- "$R/$FDIR"/[5-9][0-9][0-9][0-9]-*.txt
  pinned "$DIR" "$R/$SCRIPT.pin"
  frags "$R" | tr '\n' '\0' | xargs -0 cat -- > "$R/$SCRIPT"
  n=$(wc -c < "$R/$SCRIPT")
  h=$(sha256sum < "$R/$SCRIPT"); h=${h%% *}
  sed -i -E "s/^Cut digest: .*/Cut digest: sha256 ${h:0:16} ${h:16:16} ${h:32:16} ${h:48:16} $n bytes/" "$R/$FDIR/README.md"
  tail -c +"$((n + 1))" "$R/$SCRIPT.pin" >> "$R/$SCRIPT"
  rm -f -- "$R/$SCRIPT.pin"
  G -C "$R" init -q && G -C "$R" commit -q --allow-empty -m init \
    && G -C "$R" add -A && G -C "$R" commit -q -m base
}
# the last HEAD fragment: the mutants flip a byte in the head the scratch holds
LAST=$(frags "$DIR" | sed 's#.*/##' | LC_ALL=C grep -E '^[0-4]' | tail -1)

# M1 one byte changed in the last fragment -> S3 red
R="$T/m1"; mk "$R"
s3 "$R" && ok || bad "M1 setup: the clean scratch copy must pass S3: $MSG"
python3 -I -c 'import sys; p=sys.argv[1]; b=bytearray(open(p,"rb").read()); b[len(b)//2]^=1; open(p,"wb").write(b)' "$R/$FDIR/$LAST"
s3 "$R" && bad "M1: one changed byte in $LAST must turn S3 red" || ok

# M2 the last fragment's final line cut in half -> S3 red
R="$T/m2"; mk "$R"
python3 -I -c '
import sys; p=sys.argv[1]; b=open(p,"rb").read()
i=b.rstrip(b"\n").rfind(b"\n")+1; line=b[i:]
open(p,"wb").write(b[:i]+line[:max(1,len(line)//2)])' "$R/$FDIR/$LAST"
G -C "$R" add -A && G -C "$R" commit -q -m cut
s3 "$R" && bad "M2: a fragment set that ends mid-line must turn S3 red" || ok
[[ "$MSG" == *mid-line* ]] && ok || bad "M2: the S3 reason must name mid-line, got [$MSG]"

# M3 a stray 0150-X.txt -> S1 red
R="$T/m3"; mk "$R"
printf 'echo x\n' > "$R/$FDIR/0150-X.txt"
s1 "$R" && bad "M3: a stray 0150-X.txt must turn S1 red" || ok

# M4 a sibling commit after the folder's commit edits line 2 of the script -> S3 green
R="$T/m4"; mk "$R"
sed -i '2s/$/ # sibling edit/' "$R/$SCRIPT"
G -C "$R" commit -q -am sibling
head -2 "$R/$SCRIPT" | grep -q 'sibling edit' && ok || bad "M4 setup: line 2 must carry the sibling edit"
s3 "$R" && ok || bad "M4: a later commit that edits the head of $SCRIPT must leave S3 green: $MSG"
[ "$PIN_REAL" = 1 ] && ok || bad "M4: the scratch base has a parent, so S3 must take the real pin, got no cut history ($PIN_WHY)"
# a README-only commit after the sibling edit is not a cut: the pin stays on base
printf '\nA README-only note.\n' >> "$R/$FDIR/README.md"
G -C "$R" commit -q -am readme
s3 "$R" && ok || bad "M4: a README-only commit must not move the pin off the fragment commit: $MSG"
# with no git S3 has no cut history: the digest alone decides. The working-tree
# edit to the script is green, and one flipped fragment byte is red.
scratch_rm "$R/.git"
s3 "$R" && ok || bad "M4: with no git and untouched fragments S3 must be green (digest only): $MSG"
python3 -I -c 'import sys; p=sys.argv[1]; b=bytearray(open(p,"rb").read()); b[len(b)//2]^=1; open(p,"wb").write(b)' "$R/$FDIR/$LAST"
s3 "$R" && bad "M4: with no git one changed byte in $LAST must turn S3 red" || ok
[[ "$MSG" == *"Cut digest"* ]] && ok || bad "M4: the no-git S3 reason must name the Cut digest, got [$MSG]"

# M6 a real pin and a Cut digest line that names another hash -> S3 red
R="$T/m6"; mk "$R"
python3 -I -c '
import re, sys; p = sys.argv[1]; s = open(p).read()
s = re.sub(r"^(Cut digest: sha256 )([0-9a-f])", lambda m: m.group(1) + ("1" if m.group(2) == "0" else "0"), s, flags=re.M)
open(p, "w").write(s)' "$R/$FDIR/README.md"
G -C "$R" commit -q -am digest
s3 "$R" && bad "M6: a wrong Cut digest must turn S3 red with a real pin" || ok
[[ "$MSG" == *"Cut digest"* ]] && ok || bad "M6: the S3 reason must name the Cut digest, got [$MSG]"

# M5 a registry row while the tail is absent -> S6 red (rc 1 drift)
R="$T/m5"; mk "$R"
TOOL="$T/tool"; mkdir -p "$TOOL"
scratch_install_closure "$RS" "$TOOL" >/dev/null || bad "M5 setup: closure install of $RS"
# the head alone as the committed script = the renderer reads a clean drift-free tree
mkdir -p "$R/catalog/splits.d"
printf '%s\t%s/\t755\ttxt\n' "$SCRIPT" "$FDIR" > "$R/catalog/splits.d/bh-10227-blocked-resolver.tsv"
s6 "$R" "$TOOL/$RS" && bad "M5: a registry row with the tail absent must turn S6 red" || ok
grep -q '^DRIFT ' "$T/s6.out" && ok || bad "M5: the renderer must report DRIFT, got [$(head -2 "$T/s6.out" | tr '\n' ' ')]"
# the arm is not vacuous the other way: a script that IS the head renders clean
frags "$R" | tr '\n' '\0' | xargs -0 cat -- > "$R/$SCRIPT"
s6 "$R" "$TOOL/$RS" && ok || bad "M5: a script equal to the fragments must pass S6: $MSG"

# ============================== S8 ==============================
. "$DIR/bin/lib/silence-scan.sh" || { bad "S8: cannot load bin/lib/silence-scan.sh"; }
MLINE='# call may survive here except a line that carries its own `# gh-guard-allo'w':`'  # the marker is split so this file is no hit for its own rule
out=$(printf '%s\t-\t%s\n' "$FDIR/0100-head.txt" "$MLINE" | ss_match "$DIR/catalog/silence-markers.tsv" reasonless)
[ -z "$out" ] && ok || bad "S8: the gh-guard rule must skip $FDIR/0100-head.txt, got [$out]"
out=$(printf '%s\t-\t%s\n' "$SCRIPT" "$MLINE" | ss_match "$DIR/catalog/silence-markers.tsv" reasonless)
[[ "$out" == *"gh guard marker"* ]] && ok || bad "S8: the gh-guard rule must still hit $SCRIPT, got [$out]"
out=$(printf '%s\t-\t%s\n' "config/x.d/notes.txt" "$MLINE" | ss_match "$DIR/catalog/silence-markers.tsv" reasonless)
[[ "$out" == *"gh guard marker"* ]] && ok || bad "S8: the skip must cover NNNN- fragments only, got [$out]"

# ============================== S7 ==============================
[ "$(git -C "$DIR" status --porcelain 2>/dev/null)" = "$STATUS0" ] && ok || bad "S7: the suite changed git status of $DIR"

echo "blocked-resolver-split.bh-10227: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
