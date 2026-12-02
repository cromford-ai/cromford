#!/bin/bash
# bin/gh-fake-port-check.sh — prove that a hand port of a suite's inline `gh`
# fake to tests/lib/gh-rest-stub.bh-10688.sh changes no observable result.
#
#   bin/gh-fake-port-check.sh [--base <ref>] [--root <dir>] <suite>...
#
# For each suite (a path relative to --root) it prints ONE line:
#   EQUAL          <suite> rc=<n> lines=<n>
#   DIFF           <suite> <first differing verdict line, base | head>
#   RED-BASE       <suite> rc=<n>
#   DEPENDENT      <suite> <file that names it>
#   STILL-INLINE   <suite> <line of the gh heredoc>
#   ASSERT-TOUCHED <suite> <line number> <first 80 chars of the line>
#   MISSING-BASE   <suite>
# and then the summary `port-check: <E> equal of <N>`.
#
# --root  the working tree of the port (default: the git top level of $PWD).
# --base  the commit before the port (default: git merge-base HEAD origin/main).
#
# The checks, cheapest first; the first one that fails names the suite's line:
#   MISSING-BASE   the suite is not in the base tree.
#   STILL-INLINE   bin/gh-fake-codemod.py `list` still finds a gh heredoc in it.
#   DEPENDENT      another tracked file names the suite by its full path (a
#                  suite that copies it into a scratch repo, the BH-11206 round-6
#                  red). Registry and doc paths do not count.
#   ASSERT-TOUCHED the diff removes a line outside a base gh heredoc (a chmod of
#                  the fake excepted), or adds a line that is not blank, a
#                  comment, a ghfake_* call or its continuation, or the source
#                  line of the shared stub.
#   RED-BASE       the suite does not exit 0 on the base.
#   DIFF / EQUAL   the head run has the same rc and the same verdict lines as
#                  the base run. A verdict line matches ^(PASS|FAIL|ok|not ok)\b,
#                  or holds `RESULT:`, or matches `[0-9]+ passed`. The base
#                  worktree path in the base output reads as the root path.
#
# Each suite runs as `HARNESS_TEST_SANDBOX=1 timeout <T> bash <suite>`, stdin
# /dev/null, once in a private detached worktree of the base and once at
# --root. <T> is the knob GH_FAKE_PORT_CHECK_TIMEOUT_S. A run cut off by the
# timeout counts with its rc (124).
#
# Exit: 0 every suite EQUAL; 1 one or more not EQUAL; 2 a bad argument or no
# base (nothing is created). No network and no gh call: it reads git and runs
# local suites only. The base worktree is removed on exit.
set -uo pipefail
# -I ignores every PYTHON* variable, so this export alone does not stop the
# exec_module below from writing bin/__pycache__; each python3 call also
# passes -B (BH-1138).
export PYTHONDONTWRITEBYTECODE=1

HERE=$(cd "$(dirname "$0")" && pwd)
CODEMOD="$HERE/gh-fake-codemod.py"

usage() { echo "usage: gh-fake-port-check.sh [--base <ref>] [--root <dir>] <suite>..." >&2; exit 2; }

BASE_REF="" ROOT=""
SUITES=()
while [ $# -gt 0 ]; do
  case "$1" in
    --base) [ $# -ge 2 ] && [ -n "$2" ] || usage; BASE_REF=$2; shift 2 ;;
    --root) [ $# -ge 2 ] && [ -n "$2" ] || usage; ROOT=$2; shift 2 ;;
    -h|--help) sed -n '2,42p' "$0"; exit 0 ;;
    --) shift; SUITES+=("$@"); break ;;
    -*) echo "port-check: unknown option $1" >&2; usage ;;
    *) SUITES+=("$1"); shift ;;
  esac
done
[ "${#SUITES[@]}" -gt 0 ] || usage

# The per-suite timeout. Row: catalog/lanes.d/_lib.gh-fake-port-check.json,
# settings key lib.gh-fake-port-check.gh_fake_port_check_timeout_s; 600 is the
# code fallback for a box with no registry and no row.
if [ "${LANE_GATE_DISABLE:-0}" != 1 ] && [ -r "$HERE/lib/lane-gate.sh" ]; then
  # shellcheck source=lib/lane-gate.sh
  . "$HERE/lib/lane-gate.sh" 2>/dev/null && { lib_env_apply gh-fake-port-check || :; }
fi
TIMEOUT_S=${GH_FAKE_PORT_CHECK_TIMEOUT_S:-600}
case "$TIMEOUT_S" in ''|*[!0-9]*) echo "port-check: GH_FAKE_PORT_CHECK_TIMEOUT_S=$TIMEOUT_S is not a whole number of seconds" >&2; exit 2 ;; esac
if [ "$TIMEOUT_S" -lt 10 ] || [ "$TIMEOUT_S" -gt 3600 ]; then
  echo "port-check: GH_FAKE_PORT_CHECK_TIMEOUT_S=$TIMEOUT_S is outside 10..3600" >&2; exit 2
fi

if [ -z "$ROOT" ]; then
  ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "port-check: $PWD is not in a git repo; pass --root" >&2; exit 2; }
fi
ROOT=$(cd "$ROOT" 2>/dev/null && git rev-parse --show-toplevel 2>/dev/null) \
  || { echo "port-check: --root is not a git work tree" >&2; exit 2; }

if [ -z "$BASE_REF" ]; then
  BASE=$(git -C "$ROOT" merge-base HEAD origin/main 2>/dev/null) || BASE=""
else
  BASE=$(git -C "$ROOT" rev-parse --verify -q "$BASE_REF^{commit}" 2>/dev/null) || BASE=""
fi
[ -n "$BASE" ] || { echo "port-check: no base" >&2; exit 2; }

# Suite paths are relative to the root. An absolute path inside the root is
# made relative; a suite missing at the root is a bad argument.
REL=()
for s in "${SUITES[@]}"; do
  case "$s" in "$ROOT"/*) s=${s#"$ROOT"/} ;; /*) echo "port-check: $s is outside $ROOT" >&2; exit 2 ;; esac
  s=${s#./}
  [ -f "$ROOT/$s" ] || { echo "port-check: no such suite $s" >&2; exit 2; }
  REL+=("$s")
done

echo "port-check: base ${BASE:0:12} root $ROOT timeout ${TIMEOUT_S}s" >&2

TMP=$(mktemp -d "${TMPDIR:-/tmp}/gh-fake-port-check.XXXXXX") || { echo "port-check: cannot make a temp dir" >&2; exit 2; }
BWT="$TMP/base"
cleanup() {
  if [ -d "$BWT" ]; then git -C "$ROOT" worktree remove --force "$BWT" >/dev/null 2>&1 || :; fi
  git -C "$ROOT" worktree prune >/dev/null 2>&1 || :
  rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT TERM
WT_READY=0

# verdicts <file> — the verdict lines of a run's output, in order.
verdicts() { grep -aE '^(PASS|FAIL|ok|not ok)\b|RESULT:|[0-9]+ passed' "$1" || :; }

# run_suite <dir> <suite> <out> — run one suite, print its rc.
run_suite() {
  local rc
  ( cd "$1" && HARNESS_TEST_SANDBOX=1 timeout "$TIMEOUT_S" bash "$2" </dev/null >"$3" 2>&1 )
  rc=$?
  printf '%s' "$rc"
}

# assert_touched <suite> — print "<line> <text>" of the first diff line that is
# not a pure fake port, or nothing. rc 2 = could not read.
assert_touched() {
  git -C "$ROOT" show "$BASE:$1" > "$TMP/base-suite" 2>/dev/null || return 2
  git -C "$ROOT" diff -U0 --no-color --no-ext-diff "$BASE" -- "$1" > "$TMP/diff" 2>/dev/null || return 2
  python3 -I -B - "$CODEMOD" "$TMP/base-suite" "$TMP/diff" <<'PY'
import importlib.util, re, shlex, sys
spec = importlib.util.spec_from_file_location('ghfake_codemod', sys.argv[1])
cm = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cm)
text, docs = cm.scan_file(sys.argv[2], None)
spans, fakes = [], set()
for d in docs:
    spans.append((d.line + 1, d.end + 1))      # 1-based, terminator included
    if d.m is not None:
        fakes.add(d.m.group('pathtxt').strip('"'))

def in_span(n):
    return any(a <= n <= b for a, b in spans)

def fake_chmod(line):
    try:
        toks = shlex.split(line, comments=True)
    except ValueError:
        return False
    if not toks or toks[0] != 'chmod':
        return False
    args = [t for t in toks[1:] if not t.startswith(('-', '+')) and not re.fullmatch(r'[0-7]{3,4}', t)]
    return bool(args) and all(a in fakes for a in args)

SRC = re.compile(r'''^[ \t]*(\.|source)[ \t]+"\$\(dirname "\$0"\)/(\.\./)?lib/gh-rest-stub\.bh-10688\.sh"[ \t]*\|\|[ \t]*exit 1[ \t]*$''')
HUNK = re.compile(r'^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@')
old = new = quotes = 0
cont = False
with open(sys.argv[3], encoding='utf-8', errors='replace') as fh:
    for raw in fh:
        line = raw.rstrip('\n')
        h = HUNK.match(line)
        if h:
            old, new = int(h.group(1)), int(h.group(3))
            cont = False
            continue
        if line.startswith(('---', '+++', 'diff ', 'index ', '\\')):
            continue
        if line.startswith('-'):
            body = line[1:]
            if not in_span(old) and not fake_chmod(body):
                print('%d %s' % (old, body[:80]))
                sys.exit(0)
            old += 1
        elif line.startswith('+'):
            body = line[1:]
            call = bool(re.match(r'^[ \t]*ghfake_\w+', body))
            if not (cont or call or not body.strip() or body.lstrip().startswith('#') or SRC.match(body)):
                print('%d %s' % (new, body[:80]))
                sys.exit(0)
            # A ghfake_* call goes on while a line ends in a backslash or
            # leaves a single-quoted argument open.
            if cont or call:
                quotes = (quotes if cont else 0) + body.count("'")
                cont = body.endswith('\\') or quotes % 2 == 1
            new += 1
PY
}

E=0 N=0
for s in "${REL[@]}"; do
  N=$((N+1))
  if ! git -C "$ROOT" cat-file -e "$BASE:$s" 2>/dev/null; then
    printf 'MISSING-BASE   %s\n' "$s"; continue
  fi
  row=$(python3 -I -B "$CODEMOD" list --root "$ROOT" "$ROOT/$s" 2>/dev/null | head -n 1)
  if [ -n "$row" ]; then
    printf 'STILL-INLINE   %s %s\n' "$s" "$(printf '%s' "$row" | cut -f2)"; continue
  fi
  dep=""
  while IFS= read -r f; do
    case "$f" in
      "$s"|catalog/test-impact*|catalog/suite-quarantine*|config/gh-fake.d/*|.harness/specs/*|docs/*) continue ;;
    esac
    dep=$f; break
  done < <(git -C "$ROOT" grep -l -F -e "$s" 2>/dev/null)
  if [ -n "$dep" ]; then
    printf 'DEPENDENT      %s %s\n' "$s" "$dep"; continue
  fi
  touched=$(assert_touched "$s"); trc=$?
  if [ "$trc" -ne 0 ]; then
    printf 'ASSERT-TOUCHED %s 0 cannot read the diff (rc %s)\n' "$s" "$trc"; continue
  fi
  if [ -n "$touched" ]; then
    printf 'ASSERT-TOUCHED %s %s\n' "$s" "$touched"; continue
  fi
  if [ "$WT_READY" = 0 ]; then
    git -C "$ROOT" worktree add --detach "$BWT" "$BASE" >/dev/null 2>&1 \
      || { echo "port-check: cannot add a base worktree at ${BASE:0:12}" >&2; exit 2; }
    WT_READY=1
  fi
  brc=$(run_suite "$BWT" "$s" "$TMP/base.out")
  if [ "$brc" != 0 ]; then
    printf 'RED-BASE       %s rc=%s\n' "$s" "$brc"; continue
  fi
  hrc=$(run_suite "$ROOT" "$s" "$TMP/head.out")
  verdicts "$TMP/base.out" | while IFS= read -r l; do printf '%s\n' "${l//"$BWT"/"$ROOT"}"; done > "$TMP/base.v"
  verdicts "$TMP/head.out" > "$TMP/head.v"
  if [ "$brc" != "$hrc" ]; then
    printf 'DIFF           %s rc=%s | rc=%s\n' "$s" "$brc" "$hrc"; continue
  fi
  if cmp -s "$TMP/base.v" "$TMP/head.v"; then
    E=$((E+1))
    printf 'EQUAL          %s rc=%s lines=%s\n' "$s" "$hrc" "$(wc -l < "$TMP/head.v" | tr -d ' ')"
  else
    first=$(awk 'NR==FNR { b[FNR]=$0; nb=FNR; next }
      { h[FNR]=$0; nh=FNR }
      END { n = (nb > nh) ? nb : nh
            for (i = 1; i <= n; i++) {
              bl = (i in b) ? b[i] : "<none>"; hl = (i in h) ? h[i] : "<none>"
              if (!(i in b) || !(i in h) || b[i] != h[i]) { print bl " | " hl; exit } } }' \
      "$TMP/base.v" "$TMP/head.v")
    printf 'DIFF           %s %s\n' "$s" "$first"
  fi
done

echo "port-check: $E equal of $N"
[ "$E" = "$N" ]
