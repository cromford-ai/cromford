#!/bin/bash
# tests/fixtures/gh-fake.bh-11176/cat-or-printf.sh — BH-11176 codemod fixture: printf args of the form "$(cat F 2>/dev/null || echo D)". CONVERT.
# Not a suite: tests/gh-fake-codemod.bh-11176-test.sh copies it into a scratch
# tests/ dir (lib/ linked to the real tests/lib) and runs it there, before and
# after bin/gh-fake-codemod.py. probe <n> <argv…> writes one call's stdout,
# stderr and rc to $GHFX_OUT/<n>.{out,err,rc}, with the files absent, then
# present, then empty.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
O="${GHFX_OUT:-$T/probe}"; mkdir -p "$O" "$T/fakebin" "$T/fakebin2"
probe() { local g="$1" n="$2"; shift 2; "$g" "$@" > "$O/$n.out" 2> "$O/$n.err"; echo $? > "$O/$n.rc"; }
want() { [ "$(cat "$O/$1.$2")" = "$3" ] && ok || bad "$1.$2: want '$3', got '$(cat "$O/$1.$2")'"; }
export GHX_U="$T/u"; mkdir -p "$GHX_U"
cat > "$T/fakebin/gh" <<'EOF'
#!/bin/bash
case "$*" in
  *" -i -X POST "*)
    printf 'HTTP/1.1 %s Done\r\n\r\n%s' "$(cat "$GHX_U/write-status" 2>/dev/null || echo 201)" '{"written":true}'; exit 0 ;;
  *settings*) printf '{"settings":%s}\n' "$(cat "$GHX_U/rows.json" 2>/dev/null || echo '[]')" ;;
  *code*) printf 'code %s\n' "$(cat "$GHX_U/code" 2>/dev/null || echo 9)" >&2; exit 1 ;;
  *) echo '{}' ;;
esac
EOF
chmod +x "$T/fakebin/gh"
cat > "$T/fakebin2/gh" <<EOF
#!/bin/bash
printf '%s|%s\n' "\$(cat "$T/u/a" 2>/dev/null || echo none)" "\$(cat $T/u/b 2>/dev/null || echo 'b default')"
EOF
chmod +x "$T/fakebin2/gh"
G1="$T/fakebin/gh"; G2="$T/fakebin2/gh"
run() {
  probe "$G1" "$1-post" api -i -X POST repos/o/r/issues
  probe "$G1" "$1-settings" api settings
  probe "$G1" "$1-code" api code
  probe "$G1" "$1-other" api x
  probe "$G2" "$1-two" api x
}
run 0
printf '422\n\n' > "$GHX_U/write-status"; printf '[{"k":1}]\n' > "$GHX_U/rows.json"; echo 3 > "$GHX_U/code"
printf 'A\n' > "$T/u/a"; printf 'B1\nB2\n' > "$T/u/b"
run 1
: > "$GHX_U/write-status"; : > "$T/u/a"
run 2
want 0-post out $'HTTP/1.1 201 Done\r\n\r\n{"written":true}'
want 1-post out $'HTTP/1.1 422 Done\r\n\r\n{"written":true}'
want 0-settings out '{"settings":[]}'
want 1-settings out '{"settings":[{"k":1}]}'
want 0-code err 'code 9'
want 1-code rc 1
want 0-two out 'none|b default'
want 1-two out $'A|B1\nB2'
want 2-two out $'|B1\nB2'
echo "cat-or-printf: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
