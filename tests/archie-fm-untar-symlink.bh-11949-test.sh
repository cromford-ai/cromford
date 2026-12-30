#!/bin/bash
# tests/archie-fm-untar-symlink.bh-11949-test.sh — BH-11949 (F24). Root copies a
# regenerate's output back with `bin/lib/archie-fm-union.py untar`. The tree it
# writes into is a PR's, so any path on the way can be a symlink the PR
# committed: `docs/gen -> ../.git` stays inside the tree and still lets the
# archive write .git/hooks. This suite drives the shipped CLI.
#
#   U1 the finding's archive: a declared path that is a symlink to .git
#   U2 a symlink parent that points inside the tree
#   U3 a member path with a .git component, any case
#   U4 allowed near misses: .github/x and a.git/x
#   U5 a normal nested archive: content, modes, an overwrite, no temp file left
#   U6 the destination file itself is a symlink inside the tree
#   U7 a refusal is decided before the first write; a cut archive writes nothing
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/archie-fm-untar-symlink.bh-11949-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
PY="$REPO/bin/lib/archie-fm-union.py"
export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.invalid \
       GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.invalid \
       GIT_CONFIG_NOSYSTEM=1 HOME="$T/home"
mkdir -p "$HOME"

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }

# mktar <out> <name=content>... — an archive with exactly these member names.
mktar() {
  python3 -I - "$@" <<'PY'
import io, sys, tarfile
with tarfile.open(sys.argv[1], "w") as t:
    for spec in sys.argv[2:]:
        name, body = spec.split("=", 1)
        m = tarfile.TarInfo(name)
        m.size = len(body)
        m.mode = 0o755 if name.endswith(".sh") else 0o644
        t.addfile(m, io.BytesIO(body.encode()))
PY
}
untar() { python3 -I "$PY" untar "$@" >"$T/out" 2>"$T/err"; RC=$?; }
# state <dir> — every path with its type, mode, link target and content hash.
state() {
  ( cd "$1" && find . -printf '%p %y %m %l\n' | LC_ALL=C sort
    find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum )
}
mktree() { mkdir -p "$1/docs/real"; git init -q -b main "$1"; echo keep > "$1/docs/real/keep.md"; }

# ── U1: the finding ─────────────────────────────────────────────────────────
mktree "$T/u1"; ln -s ../.git "$T/u1/docs/gen"
mktar "$T/u1.tar" 'docs/ok.md=fine' 'docs/gen/hooks/post-commit=evil'
state "$T/u1" > "$T/before"; untar "$T/u1.tar" "$T/u1" docs/ok.md docs/gen; state "$T/u1" > "$T/after"
check "U1 a declared path that is a symlink to .git: rc 1 (rc $RC: $(cat "$T/err"))" '[ "$RC" = 1 ]'
check "U1 the reason is one 'refused:' line" '[ "$(wc -l < "$T/err")" = 1 ] && grep -q "^refused: " "$T/err"'
check "U1 .git and the tree are unchanged, the innocent member included" 'cmp -s "$T/before" "$T/after"'

# ── U2: a symlink parent inside the tree ────────────────────────────────────
mktree "$T/u2"; ln -s real "$T/u2/docs/link"
mktar "$T/u2.tar" 'docs/link/keep.md=changed'
untar "$T/u2.tar" "$T/u2" docs/link
check "U2 a symlink parent inside the tree: rc 1 (rc $RC)" '[ "$RC" = 1 ]'
check "U2 the file behind the link is unchanged" '[ "$(cat "$T/u2/docs/real/keep.md")" = keep ]'

# ── U3: a .git component ────────────────────────────────────────────────────
for name in .GIT/config .git/config docs/.git/config docs/.Git; do
  scratch_rm "$T/u3"; mktree "$T/u3"
  mktar "$T/u3.tar" "$name=evil"
  state "$T/u3" > "$T/before"; untar "$T/u3.tar" "$T/u3" "$name" docs; state "$T/u3" > "$T/after"
  check "U3 member $name: rc 1 (rc $RC)" '[ "$RC" = 1 ]'
  check "U3 member $name: nothing written" 'cmp -s "$T/before" "$T/after"'
done

# ── U4: near misses that must pass ──────────────────────────────────────────
mktree "$T/u4"
mktar "$T/u4.tar" '.github/x=wf' 'a.git/x=dir' 'docs/.gitignore=ig'
untar "$T/u4.tar" "$T/u4" .github a.git docs/.gitignore
check "U4 .github/x, a.git/x and .gitignore are allowed (rc $RC: $(cat "$T/err"))" \
  '[ "$RC" = 0 ] && [ "$(cat "$T/u4/.github/x" "$T/u4/a.git/x" "$T/u4/docs/.gitignore")" = wfdirig ]'

# ── U5: a normal archive, built by tar as the runner builds it ──────────────
mkdir -p "$T/src/docs/a/b" "$T/u5/docs/a"
printf 'new' > "$T/src/docs/a/b/file one.md"; printf 'over' > "$T/src/docs/a/old.md"
printf '#!/bin/sh\n' > "$T/src/docs/a/run.sh"; chmod 777 "$T/src/docs/a/run.sh"; chmod 600 "$T/src/docs/a/old.md"
printf 'a much longer old body\n' > "$T/u5/docs/a/old.md"; printf 'mine' > "$T/u5/docs/a/other.md"
tar -cf "$T/u5.tar" -C "$T/src" docs/a
untar "$T/u5.tar" "$T/u5" docs/a
check "U5 a normal nested archive: rc 0 (rc $RC: $(cat "$T/err"))" '[ "$RC" = 0 ]'
check "U5 new and overwritten content" '[ "$(cat "$T/u5/docs/a/b/file one.md")" = new ] && [ "$(cat "$T/u5/docs/a/old.md")" = over ]'
check "U5 modes: 777 comes back 755, 600 stays 600" '[ "$(stat -c %a "$T/u5/docs/a/run.sh" "$T/u5/docs/a/old.md" | tr "\n" " ")" = "755 600 " ]'
check "U5 a file the archive does not hold is kept, and no temp file is left" \
  '[ "$(cd "$T/u5" && find . -type f | LC_ALL=C sort | tr "\n" "|")" = "./docs/a/b/file one.md|./docs/a/old.md|./docs/a/other.md|./docs/a/run.sh|" ]'

# ── U6: the destination file is a symlink inside the tree ───────────────────
mktree "$T/u6"; ln -s real/keep.md "$T/u6/docs/out.md"
mktar "$T/u6.tar" 'docs/out.md=changed'
untar "$T/u6.tar" "$T/u6" docs/out.md
check "U6 a symlink destination: rc 1, target and link unchanged (rc $RC)" \
  '[ "$RC" = 1 ] && [ "$(cat "$T/u6/docs/real/keep.md")" = keep ] && [ -L "$T/u6/docs/out.md" ]'

# ── U7: all or nothing ──────────────────────────────────────────────────────
mktree "$T/u7"; mkdir "$T/u7/docs/isdir"
mktar "$T/u7.tar" 'docs/first.md=1' 'docs/isdir=2'
untar "$T/u7.tar" "$T/u7" docs/first.md docs/isdir
check "U7 a file over a directory: rc 1 and the first member is not written (rc $RC)" '[ "$RC" = 1 ] && [ ! -e "$T/u7/docs/first.md" ]'
mktar "$T/u7b.tar" 'docs/first.md=1' 'docs/first.md/x=2'
untar "$T/u7b.tar" "$T/u7" docs/first.md
check "U7 a member under a member that is a file: rc 1, nothing written (rc $RC)" '[ "$RC" = 1 ] && [ ! -e "$T/u7/docs/first.md" ]'
mktar "$T/u7c.tar" 'docs/first.md=1' "docs/second.md=$(printf '%05000d' 7)"
head -c 3000 "$T/u7c.tar" > "$T/cut.tar"
untar "$T/cut.tar" "$T/u7" docs
check "U7 a cut archive: not rc 0, nothing written, no temp file (rc $RC)" \
  '[ "$RC" != 0 ] && [ "$(cd "$T/u7" && find docs -type f)" = docs/real/keep.md ]'

echo "archie-fm-untar-symlink: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
