#!/bin/bash
# tests/fixtures/gh-fake.bh-11176/restpr.sh — BH-11176 codemod fixture: case arms that call the restpr helper with literal and write-time args. CONVERT.
# Not a suite: tests/gh-fake-codemod.bh-11176-test.sh copies it into a scratch
# tests/ dir (lib/ linked to the real tests/lib) and runs it there, before and
# after bin/gh-fake-codemod.py. probe <n> <argv…> writes one call's stdout,
# stderr and rc to $GHFX_OUT/<n>.{out,err,rc}.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
O="${GHFX_OUT:-$T/probe}"; mkdir -p "$O" "$T/fakebin" "$T/fakebin2"
cp "$(dirname "$0")/lib/rest-emit.sh" "$T/fakebin/restpr"; chmod +x "$T/fakebin/restpr"
probe() { local g="$1" n="$2"; shift 2; PATH="$T/fakebin:$PATH" "$g" "$@" > "$O/$n.out" 2> "$O/$n.err"; echo $? > "$O/$n.rc"; }
want() { [ "$(cat "$O/$1.$2")" = "$3" ] && ok || bad "$1.$2: want '$3', got '$(cat "$O/$1.$2")'"; }
SHA=cafe0001
cat > "$T/fakebin/gh" <<'EOF'
#!/bin/bash
case "$*" in
  *"v3.diff"*) restpr --diff '--- a/x.ts
+++ b/x.ts
+const a = 1;
' ;;
  *"api -i -X GET repos/o/r/pulls/1"*)
    restpr OPEN deadbeef ticket/x main "" MERGEABLE CLEAN operator "" 'a PR body' ;;
  *"pulls/9"*) restpr --raw 404 '{"message":"Not Found"}' ;;
  *"issues/2"*) restpr --raw 200; cat "$GHX_ISSUE" ;;
  *) restpr ;;
esac
exit 0
EOF
chmod +x "$T/fakebin/gh"
cat > "$T/fakebin2/gh" <<EOF
#!/bin/bash
case "\$*" in
  *"pulls/2"*) restpr MERGED "$SHA" ticket/y main ;;
  *) echo '{}' ;;
esac
EOF
chmod +x "$T/fakebin2/gh"
export GHX_ISSUE="$T/issue.json"
echo '{"number":2}' > "$GHX_ISSUE"
G1="$T/fakebin/gh"; G2="$T/fakebin2/gh"
probe "$G1" diff api -i -H 'Accept: application/vnd.github.v3.diff' repos/o/r/pulls/1
probe "$G1" pr api -i -X GET repos/o/r/pulls/1
probe "$G1" missing api -i -X GET repos/o/r/pulls/9
probe "$G1" issue api -i -X GET repos/o/r/issues/2
probe "$G1" other api -i -X GET repos/o/r/commits
probe "$G2" merged api -i -X GET repos/o/r/pulls/2
probe "$G2" other2 api repos/o/r/x
grep -q '^+const a = 1;' "$O/diff.out" && ok || bad "diff: no diff body"
grep -q '"head":{"sha":"deadbeef"' "$O/pr.out" && ok || bad "pr: no head sha deadbeef"
grep -q '^HTTP/1.1 404 ' "$O/missing.out" && ok || bad "missing: no 404 status line"
grep -q '"number":2' "$O/issue.out" && ok || bad "issue: no issue body"
grep -q 'cafe0001' "$O/merged.out" && ok || bad "merged: no write-time sha"
want other2 out '{}'
echo "restpr: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
