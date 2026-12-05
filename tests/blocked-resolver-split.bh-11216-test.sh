#!/bin/bash
# tests/blocked-resolver-split.bh-11216-test.sh — the BH-10227 suite must be
# green in the history-less snapshot that bin/test-impact-gate.sh
# `snapshot_tree` builds (git archive + git init, one commit, or two with a
# base). Before BH-11216 the suite pinned S3 to "the commit that last wrote
# config/blocked-resolver.d/", which in a snapshot is the snapshot's own root
# commit, so a later edit to the head of bin/blocked-resolver.sh turned it red
# on the test host only. The fix: config/blocked-resolver.d/README.md carries a
# `Cut digest:` line, and S3 checks only that digest when the history has no
# real cut commit.
#   A1  the one-commit snapshot: the 10227 suite is rc 0 and prints the
#       `NOTE S3: no cut history` line
#   A2  the two-commit snapshot (base, head; origin/main = base): rc 0
#   A3  one flipped byte in the last fragment: rc 1, the reason names Cut digest
#   A4  no `Cut digest:` line: rc 1, `no Cut digest line`
#   A5  the right hash with the wrong byte count: rc 1
#   A6  this suite leaves `git status --porcelain` of the checkout unchanged
# Since BH-10255 C1 registered the folder, the 10227 suite runs S6 (the
# renderer's golden) on a registered checkout and S3 there no more. A3-A5 pin
# S3's Cut digest arm, so they run on a head-only snapshot (headonly): the
# C0 shape, fragments below 5000, no registry row, the head's own digest.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
G() { git -c user.email=t@t -c user.name=t -c commit.gpgsign=false "$@"; }

SUITE=tests/blocked-resolver-split.bh-10227-test.sh
FDIR=config/blocked-resolver.d
# The paths the 10227 suite reads (scratch.sh and its composers, the folder,
# the script, the render-split closure, silence-scan and its catalog). The
# working-tree bytes are copied, so the suite tests the tree under review.
PATHS=(bin tests/lib catalog config "$SUITE")

STATUS0=$(git -C "$DIR" status --porcelain 2>/dev/null)

# files <dest>: the working-tree copy of the tracked (and new, not ignored)
# files under PATHS, into <dest>.
files() {
  mkdir -p "$1"
  git -C "$DIR" ls-files -z --cached --others --exclude-standard -- "${PATHS[@]}" \
    | (cd "$DIR" && tar --null --ignore-failed-read -T - -cf - 2>/dev/null) | tar -x -C "$1"
}

# snap <dest> [two]: snapshot_tree's shape. One commit `snapshot`; with `two`,
# `base` then `head` and refs/remotes/origin/main = base.
snap() {
  local d="$1"
  scratch_rm "$d"
  files "$d" || return 1
  G -C "$d" init -q && G -C "$d" add -A || return 1
  if [ "${2:-}" = two ]; then
    G -C "$d" commit -q --no-verify --allow-empty -m base \
      && G -C "$d" commit -q --no-verify --allow-empty -m head \
      && G -C "$d" update-ref refs/remotes/origin/main HEAD~1
  else
    G -C "$d" commit -qm snapshot
  fi
}

# headonly <dest>: turn a snapshot into the C0 (BH-10227) shape: drop the
# tail fragments (5000 and up), their README rows and the registry row, and set
# the README `Cut digest:` line to the head concatenation's digest. The script
# stays whole: the head is its byte prefix.
headonly() {
  local d="$1" h n
  rm -f -- "$d/$FDIR"/[5-9][0-9][0-9][0-9]-*.txt "$d/catalog/splits.d/bh-10255-blocked-resolver.tsv"
  sed -i -E '/^\| `[5-9][0-9]{3}-[^`]*\.txt` \|/d' "$d/$FDIR/README.md"
  h=$( (shopt -s nullglob; LC_ALL=C; cat "$d/$FDIR"/[0-9][0-9][0-9][0-9]-*.txt) | sha256sum); h=${h%% *}
  n=$( (shopt -s nullglob; LC_ALL=C; cat "$d/$FDIR"/[0-9][0-9][0-9][0-9]-*.txt) | wc -c)
  sed -i -E "s/^Cut digest: .*/Cut digest: sha256 ${h:0:16} ${h:16:16} ${h:32:16} ${h:48:16} $n bytes/" "$d/$FDIR/README.md"
}

# run <dest>: the 10227 suite inside <dest>; OUT and RC.
run() {
  OUT=$(cd "$1" && HARNESS_TEST_SANDBOX=1 bash "$SUITE" 2>&1); RC=$?
}

# A1 the one-commit snapshot
R="$T/a1"
if snap "$R"; then
  run "$R"
  [ "$RC" = 0 ] && ok || bad "A1: the one-commit snapshot must be rc 0, got rc $RC: $(grep -E '^FAIL|passed' <<< "$OUT" | head -6 | tr '\n' ' ')"
  grep -q '^NOTE S3: no cut history' <<< "$OUT" && ok || bad "A1: S3 must print its NOTE S3: no cut history line in a snapshot"
else
  bad "A1 setup: cannot build the snapshot"
fi

# A2 the two-commit snapshot (base, head)
R="$T/a2"
if snap "$R" two; then
  run "$R"
  [ "$RC" = 0 ] && ok || bad "A2: the two-commit snapshot must be rc 0, got rc $RC: $(grep -E '^FAIL|passed' <<< "$OUT" | head -6 | tr '\n' ' ')"
else
  bad "A2 setup: cannot build the snapshot"
fi

# the last HEAD fragment (headonly drops the tail)
LAST=$(cd "$DIR/$FDIR" && LC_ALL=C ls -1 | LC_ALL=C grep -E '^[0-4][0-9]{3}-.*\.txt$' | tail -1)

# A3 one flipped byte in the last fragment
R="$T/a3"
if snap "$R" && headonly "$R"; then
  python3 -I -c 'import sys; p=sys.argv[1]; b=bytearray(open(p,"rb").read()); b[len(b)//2]^=1; open(p,"wb").write(b)' "$R/$FDIR/$LAST"
  G -C "$R" commit -q --amend --no-edit -a  # still one root commit: the snapshot shape
  run "$R"
  [ "$RC" = 1 ] && ok || bad "A3: a flipped byte in $LAST must be rc 1, got rc $RC"
  grep -q '^FAIL: S3: fragments do not match the README Cut digest' <<< "$OUT" && ok || bad "A3: the S3 reason must name Cut digest, got [$(grep '^FAIL' <<< "$OUT" | head -2 | tr '\n' ' ')]"
else
  bad "A3 setup: cannot build the snapshot"
fi

# A4 no Cut digest line
R="$T/a4"
if snap "$R" && headonly "$R"; then
  sed -i '/^Cut digest:/d' "$R/$FDIR/README.md"
  G -C "$R" commit -q --amend --no-edit -a  # still one root commit: the snapshot shape
  run "$R"
  [ "$RC" = 1 ] && ok || bad "A4: a README with no Cut digest line must be rc 1, got rc $RC"
  grep -q '^FAIL: S3: no Cut digest line' <<< "$OUT" && ok || bad "A4: the S3 reason must say no Cut digest line, got [$(grep '^FAIL' <<< "$OUT" | head -2 | tr '\n' ' ')]"
else
  bad "A4 setup: cannot build the snapshot"
fi

# A5 the right hash with the wrong byte count
R="$T/a5"
if snap "$R" && headonly "$R"; then
  cp -- "$R/$FDIR/README.md" "$T/a5.readme"
  python3 -I -c '
import re, sys; p = sys.argv[1]; s = open(p).read()
s = re.sub(r"^(Cut digest: sha256 [0-9a-f]{16} [0-9a-f]{16} [0-9a-f]{16} [0-9a-f]{16} )([0-9]+)( bytes)$", lambda m: m.group(1) + str(int(m.group(2)) + 1) + m.group(3), s, flags=re.M)
open(p, "w").write(s)' "$R/$FDIR/README.md"
  if grep -q '^Cut digest:' "$R/$FDIR/README.md" && ! grep -qF "$(grep -m1 '^Cut digest:' "$R/$FDIR/README.md")" "$T/a5.readme"; then ok
  else bad "A5 setup: the byte count on the Cut digest line must change"; fi
  G -C "$R" commit -q --amend --no-edit -a  # still one root commit: the snapshot shape
  run "$R"
  [ "$RC" = 1 ] && ok || bad "A5: a wrong byte count on the Cut digest line must be rc 1, got rc $RC"
  grep -q '^FAIL: S3: fragments do not match the README Cut digest' <<< "$OUT" && ok || bad "A5: S3 must be red on the Cut digest, got [$(grep '^FAIL' <<< "$OUT" | head -2 | tr '\n' ' ')]"
else
  bad "A5 setup: cannot build the snapshot"
fi

# A6 the checkout is unchanged
[ "$(git -C "$DIR" status --porcelain 2>/dev/null)" = "$STATUS0" ] && ok || bad "A6: the suite changed git status of $DIR"

echo "blocked-resolver-split.bh-11216: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
