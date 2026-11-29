#!/bin/bash
# tests/fixtures/gh-fake.bh-10688/fallthrough.sh — BH-10688 codemod fixture: (3) no catch-all arm (the fall-through answers empty), exit 0 after esac, and a second heredoc on the same path later (a reinstall). CONVERT.
# Not a suite: tests/gh-fake-codemod.bh-10688-test.sh copies it into a scratch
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
cat > "$T/fakebin/gh" <<'GH'
#!/bin/bash
case "$*" in
  *"pr list"*) echo '[]' ;;
  *"pr close"*) echo closed >&2; exit 4 ;;
esac
exit 0
GH
chmod +x "$T/fakebin/gh"
probe 1 pr list --state open
probe 2 pr close 7
probe 3 issue view 7
want 1 out '[]'
want 2 rc 4
want 2 err closed
want 3 out ''
want 3 rc 0
cat > "$T/fakebin/gh" <<'GH'
#!/bin/bash
case "$*" in
  *"pr close"*) exit 0 ;;
esac
exit 1
GH
probe 4 pr list --state open
probe 5 pr close 7
want 4 rc 1
want 4 out ''
want 5 rc 0
echo "fallthrough: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
