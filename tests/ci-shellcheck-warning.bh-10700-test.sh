#!/bin/bash
# tests/ci-shellcheck-warning.bh-10700-test.sh — BH-10700: the ShellCheck
# warning tier runs only on the files that config/shellcheck-warning.d/*.list
# names. Every other file stays at the error tier (bin/ci-shellcheck.sh).
#
# Cases A-K are the plan's acceptance tests. Each case builds its own tree
# under $T/<case>/ and passes it as --root and --list-dir, so no two cases
# share data. It uses the real ShellCheck binary (SHELLCHECK_BIN, else PATH),
# as tests/ci-shellcheck-cross-file.bh-1246-test.sh does. No network.
set -uo pipefail
DIR=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); printf 'FAIL: %b\n' "$1"; }

SCW="$DIR/bin/ci-shellcheck-warning.sh"

REAL="${SHELLCHECK_BIN:-$(command -v shellcheck 2>/dev/null || true)}"
if [ -z "$REAL" ] || [ ! -x "$REAL" ]; then
  echo "FAIL: no ShellCheck binary (SHELLCHECK_BIN or PATH) — cannot test the warning tier"
  exit 1
fi

# mk_tree <case>: a root with a clean file, a list dir, and nothing else.
mk_tree() {
  local c="$T/$1"
  mkdir -p "$c/root/lib" "$c/lists"
  printf '#!/bin/bash\necho "hello"\n' > "$c/root/clean.sh"
  printf '#!/bin/bash\nx="a b"\necho $x\n' > "$c/root/named.sh"
  printf '#!/bin/bash\nx="a b"\necho $x\n' > "$c/root/unnamed.sh"
  printf '#!/bin/bash\necho "two"\n' > "$c/root/lib/two.sh"
  echo "$c"
}

# run_scw <case-dir> [env...]: runs the tier, sets OUT and RC.
run_scw() {
  local c="$1"; shift
  OUT=$(env SHELLCHECK_BIN="$REAL" "$@" "$SCW" --root "$c/root" --list-dir "$c/lists" 2>&1); RC=$?
}

# ── A: 2 lists, comments, blanks, trimmed spaces, one duplicate ─────────────
C=$(mk_tree A)
printf '# wave one\n\n  clean.sh  \nlib/two.sh\n' > "$C/lists/a.list"
printf '\t# wave two\nlib/two.sh\n   \nclean.sh\n' > "$C/lists/b.list"
run_scw "$C"
if [ "$RC" = 0 ]; then ok; else bad "A: rc $RC, want 0:\n$OUT"; fi
if grep -q '^ci-shellcheck-warning: 2 files from 2 lists, rc 0$' <<<"$OUT"; then ok
else bad "A: summary should name 2 files from 2 lists:\n$OUT"; fi

# A2: the duplicate is linted once. A finding in the duplicated file appears once.
printf '#!/bin/bash\ny="a b"\necho $y\n' > "$C/root/lib/two.sh"
run_scw "$C"
N=$(grep -c 'lib/two.sh:.*SC2086' <<<"$OUT")
if [ "$RC" = 1 ] && [ "$N" = 1 ]; then ok
else bad "A2: want rc 1 and one SC2086 line for lib/two.sh, got rc $RC, $N lines:\n$OUT"; fi

# ── B: acceptance fixture 1, a named file with SC2086 is red ────────────────
C=$(mk_tree B)
printf 'named.sh\n' > "$C/lists/b.list"
run_scw "$C"
if [ "$RC" = 1 ]; then ok; else bad "B: rc $RC, want 1:\n$OUT"; fi
if grep -q '^named.sh:.*SC2086' <<<"$OUT"; then ok
else bad "B: output should hold a named.sh SC2086 line:\n$OUT"; fi
if grep -q '^ci-shellcheck-warning: 1 files from 1 lists, rc 1$' <<<"$OUT"; then ok
else bad "B: summary line wrong:\n$OUT"; fi

# ── C: acceptance fixture 2, the same content unnamed is not at the tier ────
C=$(mk_tree C)
printf 'clean.sh\n' > "$C/lists/c.list"
run_scw "$C"
if [ "$RC" = 0 ]; then ok; else bad "C: rc $RC, want 0:\n$OUT"; fi
if grep -q 'unnamed.sh' <<<"$OUT"; then bad "C: unnamed.sh must not be linted:\n$OUT"; else ok; fi
# The error tier passes the same unnamed file.
EOUT=$(cd "$C/root" && SHELLCHECK_BIN="$REAL" "$DIR/bin/ci-shellcheck.sh" --cache-dir "$C/cache" unnamed.sh 2>&1); ERC=$?
if [ "$ERC" = 0 ]; then ok; else bad "C: error tier rc $ERC on unnamed.sh, want 0:\n$EOUT"; fi

# ── D: a disable line with a reason passes ──────────────────────────────────
C=$(mk_tree D)
printf '#!/bin/bash\nx="a b"\n# shellcheck disable=SC2086  # one word per item, on purpose\necho $x\n' > "$C/root/named.sh"
printf 'named.sh\n' > "$C/lists/d.list"
run_scw "$C"
if [ "$RC" = 0 ]; then ok; else bad "D: rc $RC, want 0:\n$OUT"; fi

# ── E: an absolute path and a ../ path are refused ──────────────────────────
C=$(mk_tree E)
printf '%s\n' "$C/root/clean.sh" > "$C/lists/e.list"
run_scw "$C"
if [ "$RC" = 2 ]; then ok; else bad "E: absolute path rc $RC, want 2:\n$OUT"; fi
if grep -q 'e.list:1: absolute path' <<<"$OUT"; then ok; else bad "E: message should name e.list:1 and absolute path:\n$OUT"; fi
printf 'lib/../../x.sh\n' > "$C/lists/e.list"
printf '#!/bin/bash\necho "x"\n' > "$C/x.sh"
run_scw "$C"
if [ "$RC" = 2 ]; then ok; else bad "E: ../ path rc $RC, want 2:\n$OUT"; fi

# ── F: a missing file is a list defect, never a pass ────────────────────────
C=$(mk_tree F)
printf 'clean.sh\n# note\ngone.sh\n' > "$C/lists/f.list"
run_scw "$C"
if [ "$RC" = 2 ]; then ok; else bad "F: rc $RC, want 2:\n$OUT"; fi
if grep -q 'f.list:3: .*gone.sh' <<<"$OUT"; then ok
else bad "F: message should name f.list:3 and gone.sh:\n$OUT"; fi

# ── G: an empty dir, and a comment-only list, are a valid empty tier ────────
C=$(mk_tree G)
run_scw "$C"
if [ "$RC" = 0 ] && grep -q '^ci-shellcheck-warning: 0 files named$' <<<"$OUT"; then ok
else bad "G: empty dir: rc $RC, want 0 and '0 files named':\n$OUT"; fi
printf '# nothing yet\n\n' > "$C/lists/g.list"
run_scw "$C"
if [ "$RC" = 0 ] && grep -q '^ci-shellcheck-warning: 0 files named$' <<<"$OUT"; then ok
else bad "G: comment-only list: rc $RC, want 0 and '0 files named':\n$OUT"; fi

# ── H: no binary is rc 2, never a pass ──────────────────────────────────────
C=$(mk_tree H)
printf 'clean.sh\n' > "$C/lists/h.list"
OUT=$(SHELLCHECK_BIN=/nonexistent "$SCW" --root "$C/root" --list-dir "$C/lists" 2>&1); RC=$?
if [ "$RC" = 2 ]; then ok; else bad "H: rc $RC, want 2:\n$OUT"; fi
# H2: no SHELLCHECK_BIN, no shellcheck on PATH, an empty cache dir → rc 2.
mkdir -p "$C/emptybin"
for t in bash env sed sort grep cat dirname basename tr printf; do
  p=$(command -v "$t" 2>/dev/null) && ln -sf "$p" "$C/emptybin/$t"
done
OUT=$(env -u SHELLCHECK_BIN PATH="$C/emptybin" BH_SHELLCHECK_CACHE="$C/nocache" \
  "$C/emptybin/bash" "$SCW" --root "$C/root" --list-dir "$C/lists" 2>&1); RC=$?
if [ "$RC" = 2 ] && grep -q 'ci-shellcheck-warning: no ShellCheck ' <<<"$OUT"; then ok
else bad "H2: no binary anywhere: rc $RC, want 2 and 'no ShellCheck':\n$OUT"; fi
# H3: the cache copy at the pin is found when PATH has none.
PIN=$(sed -n 's/^SHELLCHECK_PIN=//p' "$DIR/bin/ci-shellcheck.sh" | head -1)
mkdir -p "$C/cache/bin/shellcheck-$PIN"
ln -sf "$REAL" "$C/cache/bin/shellcheck-$PIN/shellcheck"
OUT=$(env -u SHELLCHECK_BIN PATH="$C/emptybin" BH_SHELLCHECK_CACHE="$C/cache" \
  "$C/emptybin/bash" "$SCW" --root "$C/root" --list-dir "$C/lists" 2>&1); RC=$?
if [ "$RC" = 0 ] && grep -q '^ci-shellcheck-warning: 1 files from 1 lists, rc 0$' <<<"$OUT"; then ok
else bad "H3: cache binary at pin $PIN: rc $RC, want 0:\n$OUT"; fi

# H4: ShellCheck that fails to run (rc >= 2) is rc 2, not a finding.
printf '#!/bin/bash\necho "boom: fixture failure" >&2\nexit 3\n' > "$C/sc-broken"
chmod +x "$C/sc-broken"
OUT=$(SHELLCHECK_BIN="$C/sc-broken" "$SCW" --root "$C/root" --list-dir "$C/lists" 2>&1); RC=$?
if [ "$RC" = 2 ] && grep -q 'ShellCheck failed to run (rc 3)' <<<"$OUT"; then ok
else bad "H4: ShellCheck rc 3: rc $RC, want 2 and 'failed to run':\n$OUT"; fi

# ── I: only *.list files are read ───────────────────────────────────────────
C=$(mk_tree I)
printf 'named.sh\n' > "$C/lists/i.txt"
printf 'named.sh\n' > "$C/lists/README.md"
printf 'clean.sh\n' > "$C/lists/i.list"
run_scw "$C"
if [ "$RC" = 0 ]; then ok; else bad "I: rc $RC, want 0 (.txt and README.md not read):\n$OUT"; fi
if grep -q 'named.sh' <<<"$OUT"; then bad "I: named.sh came from a non-.list file:\n$OUT"; else ok; fi

# ── J: SC1091 is excluded ───────────────────────────────────────────────────
C=$(mk_tree J)
printf '#!/bin/bash\nH=/nowhere\n. "$H/bin/lib/x.sh"\necho "ok"\n' > "$C/root/src.sh"
printf 'src.sh\n' > "$C/lists/j.list"
run_scw "$C"
if grep -q 'SC1091' <<<"$OUT"; then bad "J: SC1091 should be excluded:\n$OUT"; else ok; fi
if [ "$RC" = 0 ]; then ok; else bad "J: rc $RC, want 0:\n$OUT"; fi

# ── K: the real repo lists pass with the defaults ───────────────────────────
OUT=$(cd "$T" && SHELLCHECK_BIN="$REAL" "$SCW" 2>&1); RC=$?
if [ "$RC" = 0 ]; then ok; else bad "K: the real lists: rc $RC, want 0:\n$OUT"; fi
if grep -q '^ci-shellcheck-warning: [1-9][0-9]* files from [1-9][0-9]* lists, rc 0$' <<<"$OUT"; then ok
else bad "K: summary should name at least 1 file:\n$OUT"; fi
if grep -qx 'bin/ci-shellcheck-warning.sh' "$DIR/config/shellcheck-warning.d/bh-10700.list"; then ok
else bad "K: bh-10700.list should name bin/ci-shellcheck-warning.sh"; fi

# The CI step runs the tier after the error-only step.
WF="$DIR/.github/workflows/harness-ci.yml"
E=$(grep -n 'name: shellcheck (errors only)' "$WF" | head -1 | cut -d: -f1)
W=$(grep -n '^ *bin/ci-shellcheck-warning.sh$' "$WF" | head -1 | cut -d: -f1)
if [ -n "$E" ] && [ -n "$W" ] && [ "$W" -gt "$E" ]; then ok
else bad "workflow: the warning tier step must run after 'shellcheck (errors only)' (errors line '$E', tier line '$W')"; fi

echo "ci-shellcheck-warning.bh-10700: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
