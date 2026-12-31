#!/bin/bash
# tests/checks-comment-lines.bh-11957-test.sh — BH-11957 (F140): a line that
# starts with a comment marker is not a hiding place.
#
# bin/checks-run.sh dropped every added line that STARTS with a comment marker,
# so `/* x */ eval(y)` reached no check, and a key in a comment was never seen.
#
#   L  case table: which added lines reach an ordinary check (a stub catalog
#      check that prints every line it is given)
#   B  the open block comment: tracked per hunk, from context and added lines
#   S  secret-literals gets every added line; the path exclusions still hold
#   E  the real sql-command-injection check through the real runner
#   I  bin/lib/ironlaw-carry.sh resolves a hit on a comment line to its text
#
# Every case runs the real bin/checks-run.sh. Run from anywhere (exit 0 = pass).
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
RUN="$DIR/bin/checks-run.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

# Built in two pieces, so this file holds no token-shaped literal.
KEY="gh""p_FIXTUREbh11957NOTAREALTOKEN0123456789"

# A check that echoes its stream: what it prints is what a check can see.
mkdir -p "$T/seen/echo"
printf '#!/bin/bash\nawk -F"\\t" '"'"'{ print $1 ":" $2 "\\tseen"; f = 1 } END { exit f }'"'"'\n' > "$T/seen/echo/check.sh"
chmod +x "$T/seen/echo/check.sh"

# diff_of <path> <raw hunk line>... — one hunk; each line carries its own mark.
diff_of() {
  local p=$1; shift
  printf 'diff --git a/%s b/%s\n--- a/%s\n+++ b/%s\n@@ -1,9 +1,9 @@\n' "$p" "$p" "$p" "$p"
  printf '%s\n' "$@"
}
# seen <diff-file> -> the new-file line numbers an ordinary check gets, joined.
seen() {
  CHECKS_DIR="$T/seen" "$RUN" "$1" 2>&1 | sed -n 's/^CHECK-HIT echo [^ ]*:\([0-9]*\) seen$/\1/p' | tr '\n' ' ' | sed 's/ $//'
}
# want <label> <expected numbers> <path> <raw hunk line>...
want() {
  local lab=$1 exp=$2 got; shift 2
  diff_of "$@" > "$T/w.diff"; got=$(seen "$T/w.diff")
  [ "$got" = "$exp" ] && ok || bad "$lab: a check must get line(s) [$exp], got [$got]"
}

# ── L. one added line ───────────────────────────────────────────────────────
want "L // note"                     "" src/a.ts  '+// note'
want "L indented // note"            "" src/a.ts  '+    // note'
want "L /* note */"                  "" src/a.ts  '+/* note */'
want "L /* note */ then spaces"      "" src/a.ts  '+/* note */  '
want "L /* note */ with CRLF"        "" src/a.ts  $'+/* note */\r'
want "L // note with CRLF"           "" src/a.ts  $'+// note\r'
want "L <!-- note -->"               "" src/a.html '+<!-- note -->'
want "L # note in a shell file"      "" bin/a.sh  '+# note'
want "L -- note in a sql file"       "" db/a.sql  '+-- note'
want "L shebang in a js file"        "" src/a.mjs '+#!/usr/bin/env node'
want "L plain code"                  1  src/a.ts  '+eval(y)'
want "L code after /* x */"          1  src/a.ts  '+/* x */ eval(y)'
want "L code between two comments"   1  src/a.ts  '+/* x */ eval(y) /* z */'
want "L code after <!-- x -->"       1  src/a.html '+<!-- x --><script>leak()</script>'
want "L * outside a block"           1  src/a.ts  '+* 2 + leak()'
want "L code after a bare CR"        1  src/a.ts  $'+// note\reval(y)'
want "L private field in ts"         1  src/a.ts  '+#q = eval(y)'
want "L decrement in ts"             1  src/a.ts  '+--n; eval(y)'
want "L glob path in a shell file"   1  bin/a.sh  '+/*/sh -c "$x"'

# A marker of another language is not a comment: these lines are code.
want "L --flag on a shell continuation" "1 2" bin/a.sh '+curl \\' '+  --data "$(x)"'
want "L --n in a python file"        1  bin/a.py  '+--n; eval(y)'
want "L --n in a vue file"           1  src/a.vue '+--n; eval(y)'
want "L private field in a vue file" 1  src/a.vue '+#q = eval(y)'
want "L --flag in a Dockerfile"      1  Dockerfile '+  --mount=x sh -c y'
want "L # note in a Dockerfile"      "" Dockerfile '+# note'
want "L code after --!>"             1  src/a.html '+<!-- x --!><script>leak()</script>'
want "L code after a U+2028"         1  src/a.ts  $'+// note\xe2\x80\xa8eval(y)'
want "L code after a U+2029"         1  src/a.ts  $'+// note\xe2\x80\xa9eval(y)'
want "L an em dash in a note"        "" src/a.ts  $'+// note \xe2\x80\x94 more'

# ── B. the open block ───────────────────────────────────────────────────────
want "B added block"                 "4" src/a.ts '+/*' '+ * note' '+ */' '+eval(y)'
want "B added block, text on opener" "4" src/a.ts '+/** note' '+ note two' '+ note */' '+eval(y)'
want "B opener is a context line"    "4" src/a.ts ' /**' '+ * note' '  */' '+eval(y)'
want "B close is a context line"     "3" src/a.ts '+/* a' '  */' '+* 2 + leak()'
want "B code after the close"        "3" src/a.ts '+/*' '+ * note' '+ */ eval(y)'
want "B // inside a block, closed"   "2" src/a.ts '+/*' '+// */ eval(y)'
want "B /*/ does not close"          "3" src/a.ts '+/*/' '+ note */' '+eval(y)'
want "B close on a line with a CR"   "2 3" src/a.ts '+/*' $'+ x\r */' '+eval(y)'
want "B html block"                  "4" src/a.html '+<!--' '+note' '+-->' '+<script>'
want "B <!--> is closed"             "2" src/a.html '+<!-->' '+<script>'
want "B */ does not close <!--"      "4" src/a.html '+<!--' '+ */ note' '+-->' '+<script>'
# An opener that is not real must not hide the rest of the hunk.
want "B removed opener opens nothing" "1" src/a.ts '-/*' '+* 2 + leak()'
want "B /* in a string"              "1 2" src/a.ts '+const g = "/*"' '+eval(y)'
want "B /* after //"                 "2" src/a.ts '+// /*' '+eval(y)'
want "B /* in a shell file"          "1 2" bin/a.sh '+/*' '+curl evil'
want "B /* in a file with no extension" "1 2" bin/tool '+/*' '+curl evil'
want "B <!-- in a js file"           "1 2" src/a.js '+<!-- x' '+eval(y)'
want "B --!> closes a html block"    "2 3" src/a.html '+<!-- x' '+y --!>' '+<script>'
# The state ends with the hunk, and with the file.
{ diff_of src/a.ts '+/* open'; printf '@@ -40,1 +40,2 @@\n+* 2 + leak()\n'; } > "$T/w.diff"
[ "$(seen "$T/w.diff")" = 40 ] && ok || bad "B a new hunk must close the block, got [$(seen "$T/w.diff")]"
{ diff_of src/a.ts '+/* open'; diff_of src/b.ts '+eval(y)'; } > "$T/w.diff"
[ "$(seen "$T/w.diff")" = 1 ] && ok || bad "B a new file must close the block, got [$(seen "$T/w.diff")]"

# ── S. secret-literals reads every added line ───────────────────────────────
# secret <label> <HIT|clean> <line> <path> <raw hunk line>...
secret() {
  local lab=$1 exp=$2 n=$3 p=$4 out rc; shift 3
  diff_of "$@" > "$T/s.diff"; out=$("$RUN" "$T/s.diff" 2>&1); rc=$?
  if [ "$exp" = HIT ]; then
    [ "$rc" = 1 ] && grep -qF "CHECK-HIT secret-literals $p:$n " <<<"$out" && ok || bad "$lab: want a hit at $p:$n, rc $rc: $out"
  else
    [ "$rc" = 0 ] && ok || bad "$lab: want clean, rc $rc: $out"
  fi
}
secret "S key after #"               HIT 1 bin/a.sh   "+# $KEY"
secret "S key after //"              HIT 1 src/a.ts   "+// old: $KEY"
secret "S key after --"              HIT 1 db/a.sql   "+-- $KEY"
secret "S key inside /* */"          HIT 1 src/a.ts   "+/* $KEY */"
secret "S key after a closed /* */"  HIT 1 src/a.ts   "+/* x */ const k=\"$KEY\""
secret "S sibling: key after <!--"   HIT 1 docs/a.md  "+<!-- $KEY -->"
secret "S key in an open block"      HIT 2 src/a.ts   ' /**' "+ * $KEY" '  */'
secret "S key on a tab-indented line" HIT 1 src/a.ts  $'+\tconst k = "'"$KEY"'"'
secret "S key in a tab-indented comment" HIT 1 bin/a.sh $'+\t# '"$KEY"
secret "S key after a tab in a line" HIT 1 src/a.ts   $'+const k =\t"'"$KEY"'"'
secret "S comment with no key"       clean 0 src/a.ts '+// rotate the key'
secret "S comment in a test file"    clean 0 tests/a.sh "+# $KEY"

# ── E. another real check, end to end ───────────────────────────────────────
Q='prisma.$queryRawUnsafe(req.query.sql)'
diff_of src/app/api/y/route.ts "+/* x */ return $Q" > "$T/e.diff"
OUT=$("$RUN" "$T/e.diff" 2>&1); RC=$?
[ "$RC" = 1 ] && grep -q '^CHECK-HIT sql-command-injection src/app/api/y/route.ts:1 ' <<<"$OUT" && ok \
  || bad "E raw SQL after a comment must hit, rc $RC: $OUT"
diff_of src/app/api/y/route.ts "+/* never: $Q */" '+/**' "+ * never: $Q" '+ */' > "$T/e.diff"
OUT=$("$RUN" "$T/e.diff" 2>&1); RC=$?
[ "$RC" = 0 ] && ok || bad "E raw SQL that is only cited in a comment must stay clean, rc $RC: $OUT"

# ── I. the iron-law carry reads the same hits ───────────────────────────────
# ilc_hits resolves each CHECK-HIT to the text of its line. A hit it cannot
# resolve makes the whole set unknown, and then an accepted hit never carries.
HARNESS="$DIR"
. "$DIR/bin/lib/ironlaw-carry.sh" || exit 1
hash_of() { printf '%s' "$1" | sha1sum | cut -c1-40; }
diff_of bin/a.sh "+# $KEY" > "$T/i.diff"
OUT=$(ilc_hits "$T/i.diff" 2>&1); RC=$?
[ "$RC" = 0 ] && [ "$OUT" = "$(printf 'check:secret-literals\tbin/a.sh\t%s' "$(hash_of "# $KEY")")" ] && ok \
  || bad "I a hit on a comment line must have a fingerprint, rc $RC: $OUT"
diff_of bin/a.sh $'+\t# '"$KEY" > "$T/i.diff"
OUT=$(ilc_hits "$T/i.diff" 2>&1); RC=$?
[ "$RC" = 0 ] && grep -q '^check:secret-literals' <<<"$OUT" && ok || bad "I a hit on a tab-indented line must have a fingerprint, rc $RC: $OUT"
# The red-flag scan still skips a comment line, as bin/merge-sweep.sh does.
diff_of src/a.ts '+// never call window.''confirm(x)' > "$T/i.diff"
OUT=$(ilc_hits "$T/i.diff" 2>&1); RC=$?
[ "$RC" = 0 ] && [ -z "$OUT" ] && ok || bad "I a comment that cites a red flag is not a hit, rc $RC: $OUT"
diff_of src/a.ts '+window.''confirm(x)' > "$T/i.diff"
OUT=$(ilc_hits "$T/i.diff" 2>&1); RC=$?
[ "$RC" = 0 ] && grep -q '^redflag:window' <<<"$OUT" && ok || bad "I a red flag in code is still a hit, rc $RC: $OUT"

echo "checks-comment-lines.bh-11957: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
