#!/bin/bash
# tests/fixtures/gh-fake.bh-10956/prelude-guard.sh — BH-10956 codemod fixture: a quoted heredoc with a call log, a file guard before the case and exit 0 after esac. CONVERT.
# Not a suite: tests/gh-fake-codemod.bh-10956-test.sh copies it into a scratch
# tests/ dir (lib/ linked to the real tests/lib) and runs it there, before and
# after bin/gh-fake-codemod.py. probe <n> <argv…> writes one call's stdout,
# stderr and rc to $GHFX_OUT/<n>.{out,err,rc}.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
O="${GHFX_OUT:-$T/probe}"; mkdir -p "$O" "$T/fakebin"
probe() { local n="$1"; shift; "$T/fakebin/gh" "$@" > "$O/$n.out" 2> "$O/$n.err"; echo $? > "$O/$n.rc"; }
want() { [ "$(cat "$O/$1.$2")" = "$3" ] && ok || bad "$1.$2: want '$3', got '$(cat "$O/$1.$2")'"; }
export GHX_T="$T"
cat > "$T/fakebin/gh" <<'GH'
#!/bin/bash
echo "$*" >> "$GHX_T/calls"
[ -e "$GHX_T/down" ] && { echo "API rate limit exceeded (fixture)" >&2; exit 1; }
case "$*" in
  *"pr view"*) cat "$GHX_T/pr.json" 2>/dev/null || echo '{}' ;;
  *"pr merge"*) [ -f "$GHX_T/refuse" ] && exit 4 ;;
esac
exit 0
GH
chmod +x "$T/fakebin/gh"
# a second fake: no exit after esac, so a call no arm takes has the case's rc 0
mkdir -p "$T/fb2"
cat > "$T/fb2/gh" <<'GH'
#!/bin/bash
[ -f "$GHX_T/fb2-down" ] && exit 6
case "$*" in
  *"pr view"*) echo '{}' ;;
esac
GH
chmod +x "$T/fb2/gh"
probe2() { local n="$1"; shift; "$T/fb2/gh" "$@" > "$O/$n.out" 2> "$O/$n.err"; echo $? > "$O/$n.rc"; }
probe2 7 issue list
: > "$GHX_T/fb2-down"
probe2 8 issue list
probe 1 pr view 7
probe 2 pr merge 7
probe 3 issue list
: > "$GHX_T/refuse"; echo '{"number":7}' > "$GHX_T/pr.json"
probe 4 pr view 7
probe 5 pr merge 7
: > "$GHX_T/down"
probe 6 pr view 7
want 1 out '{}'
want 2 rc 0
want 3 rc 0
want 4 out '{"number":7}'
want 5 rc 4
want 6 rc 1
want 7 rc 0
want 8 rc 6
[ "$(wc -l < "$GHX_T/calls")" = 6 ] && ok || bad "calls: want 6 logged calls, got $(wc -l < "$GHX_T/calls")"
echo "prelude-guard: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
