#!/bin/bash
# tests/fixtures/gh-fake.bh-10688/canned-case.sh — BH-10688 codemod fixture: (2) a quoted heredoc with an HTTP envelope in a printf format. CONVERT.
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
  *"/pulls/"*) printf 'HTTP/2.0 200 OK\r\n\r\n{"state":"open","merged_at":null}\n' ;;
  *"auth token"*) echo tok-fixture-1 ;;
  *) printf 'HTTP/2.0 200 OK\r\n\r\n{}\n' ;;
esac
exit 0
GH
chmod +x "$T/fakebin/gh"
probe 1 api -i -X GET repos/o/r/pulls/9
probe 2 auth token
probe 3 api -i repos/o/r/commits/abc
grep -q '"state":"open"' "$O/1.out" && ok || bad "1.out: want the open PR, got '$(cat "$O/1.out")'"
want 2 out tok-fixture-1
grep -q '^{}$' "$O/3.out" && ok || bad "3.out: want {}, got '$(cat "$O/3.out")'"
want 1 rc 0
echo "canned-case: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
