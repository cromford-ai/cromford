#!/bin/bash
# tests/fixtures/gh-fake.bh-10688/status-file.sh — BH-10688 codemod fixture: (4) the rc read from a status file the test writes, exit "$(cat <file> 2>/dev/null || echo 0)". CONVERT.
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
cat > "$T/fakebin/gh" <<EOF2
#!/bin/bash
case "\$*" in
  *"/protection"*) cat "$T/prot" 2>/dev/null; exit "\$(cat "$T/prot.rc" 2>/dev/null || echo 0)" ;;
  *) : > "$T/touched"; echo '{}' ;;
esac
EOF2
chmod +x "$T/fakebin/gh"
echo '{"required":true}' > "$T/prot"
probe 1 api repos/o/r/branches/main/protection
echo 3 > "$T/prot.rc"
probe 2 api repos/o/r/branches/main/protection
probe 3 api repos/o/r
want 1 rc 0
want 1 out '{"required":true}'
want 2 rc 3
want 3 out '{}'
[ -e "$T/touched" ] && ok || bad "3: want the : > touched marker"
echo "status-file: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
