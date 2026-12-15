#!/bin/bash
# tests/lead-review-ticket-thread.bh-11452-test.sh — BH-11452 (slice C3 of
# #7923), T6: bin/lead-review.sh reads the PR's ticket thread through the
# lead-review module bin/lib/lead-review/ticket-thread.sh (lr_thread_read),
# which sources the github-issues adapter by a literal relative path. The
# round-3 regression: the adapter lived in a libs.d fragment that the scratch
# trees of the lead-review suites never carried, so the read failed with
# "(the ticket thread could not be read: HTTP 200)".
#   L1  the closure of bin/lib/lead-review/load.sh lists the adapter, and a
#       tree built from that closure defines lr_thread_read and the adapter
#   L2  lr_thread_read: 200 + JSON -> rc 0, both files parse; a 502 on either
#       read -> rc 1 and GH_REST_STATUS=502 in the CALLING shell; a non-object
#       issue -> rc 1
#   L3  the two requests are exactly the URLs bin/lead-review.sh sent on main
#   L4  the module with no adapter beside it: rc 1, no gh call
#   L5  review_one calls lr_thread_read and sends no ticket GET of its own
# A stubbed gh on PATH answers every call; no network.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/lead-review-ticket-thread.bh-11452-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $*"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: got [$2] want [$3]"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

mkdir -p "$T/fakebin" "$T/tmp"
export TMPDIR="$T/tmp" GH_ETAG=0
# The stub: one argv line per call to $T/gh.log; answers by path. A file
# $T/fail-issue or $T/fail-comments makes that read answer 502; $T/issue-array
# makes the issue read answer a JSON array.
cat > "$T/fakebin/gh" <<EOF
#!/bin/bash
echo "\$*" >> "$T/gh.log"
case "\$*" in
  *"/issues/42/comments"*)
    if [ -e "$T/fail-comments" ]; then printf 'HTTP/2 502\r\n\r\n{"message":"bad gateway"}\n'; exit 1; fi
    printf 'HTTP/2 200\r\n\r\n[{"id":7,"user":{"login":"a"},"created_at":"2026-12-01T00:00:00Z","body":"hi"}]\n' ;;
  *"/issues/42"*)
    if [ -e "$T/fail-issue" ]; then printf 'HTTP/2 502\r\n\r\n{"message":"bad gateway"}\n'; exit 1; fi
    if [ -e "$T/issue-array" ]; then printf 'HTTP/2 200\r\n\r\n[]\n'; exit 0; fi
    printf 'HTTP/2 200\r\n\r\n{"number":42,"title":"T","body":"B"}\n' ;;
  *) printf 'HTTP/2 404\r\n\r\n{}\n'; exit 1 ;;
esac
exit 0
EOF
chmod +x "$T/fakebin/gh"
export PATH="$T/fakebin:$PATH"

# --- L1: the closure carries the adapter -------------------------------------
list=$(scratch_closure_list bin/lib/lead-review/load.sh); rc=$?
eq "L1 closure rc" "$rc" 0
grep -qx 'bin/lib/tracker/github-issues.sh' <<<"$list" && ok || bad "L1 closure of load.sh does not list bin/lib/tracker/github-issues.sh"
grep -qx 'bin/lib/lead-review/ticket-thread.sh' <<<"$list" && ok || bad "L1 closure of load.sh does not list bin/lib/lead-review/ticket-thread.sh"

# A tree built the way tests/lead-review-rules-pack.bh-3546-test.sh builds one
# (gh-rest.sh, then the load.sh closure) defines the read and the adapter.
H="$T/h"; mkdir -p "$H/bin/lib"
scratch_install_closure bin/lib/gh-rest.sh "$H" >/dev/null || bad "L1 gh-rest closure install failed"
scratch_install_closure bin/lib/lead-review/load.sh "$H" >/dev/null || bad "L1 closure install failed"
defs=$( . "$H/bin/lib/gh-rest.sh"; . "$H/bin/lib/lead-review/load.sh" >/dev/null 2>&1
        for f in lr_thread_read trk_gh_issue_raw trk_gh_comments_first; do declare -F "$f" >/dev/null && echo "$f"; done )
eq "L1 functions in the scratch tree" "$(tr '\n' ' ' <<<"$defs")" "lr_thread_read trk_gh_issue_raw trk_gh_comments_first "

# --- L2/L3: the read, in THIS shell (never a subshell) ------------------------
. "$H/bin/lib/gh-rest.sh"
. "$H/bin/lib/lead-review/load.sh" >/dev/null 2>&1
: > "$T/gh.log"
lr_thread_read o/r 42 "$T/issue" "$T/comments"; rc=$?
eq "L2 200 rc" "$rc" 0
eq "L2 issue parses" "$(jq -r '.number' "$T/issue" 2>/dev/null)" 42
eq "L2 comments parse" "$(jq -r '.[0].id' "$T/comments" 2>/dev/null)" 7
eq "L2 status after 200" "${GH_REST_STATUS:-}" 200
eq "L3 calls" "$(wc -l < "$T/gh.log" | tr -d ' ')" 2
eq "L3 issue request" "$(sed -n 1p "$T/gh.log")" "api -i -X GET repos/o/r/issues/42"
eq "L3 comments request" "$(sed -n 2p "$T/gh.log")" "api -i -X GET repos/o/r/issues/42/comments?per_page=100"

touch "$T/fail-issue"; : > "$T/gh.log"; GH_REST_STATUS=200
lr_thread_read o/r 42 "$T/issue" "$T/comments"; rc=$?
eq "L2 issue 502 rc" "$rc" 1
eq "L2 issue 502 status in caller" "${GH_REST_STATUS:-}" 502
eq "L2 issue 502 stops before the comments read" "$(wc -l < "$T/gh.log" | tr -d ' ')" 1
rm -f "$T/fail-issue"

touch "$T/fail-comments"; GH_REST_STATUS=200
lr_thread_read o/r 42 "$T/issue" "$T/comments"; rc=$?
eq "L2 comments 502 rc" "$rc" 1
eq "L2 comments 502 status in caller" "${GH_REST_STATUS:-}" 502
rm -f "$T/fail-comments"

touch "$T/issue-array"
lr_thread_read o/r 42 "$T/issue" "$T/comments"; rc=$?
eq "L2 non-object issue rc" "$rc" 1
rm -f "$T/issue-array"

# --- L4: no adapter beside the module ----------------------------------------
# The module's own closure, then the adapter removed from that tree.
M="$T/m"; mkdir -p "$M"
scratch_install_closure bin/lib/lead-review/ticket-thread.sh "$M" >/dev/null || bad "L4 closure install failed"
[ -f "$M/bin/lib/tracker/github-issues.sh" ] && ok || bad "L4 the module closure does not carry the adapter"
rm -f "$M/bin/lib/tracker/github-issues.sh"
: > "$T/gh.log"
# A fresh bash, not a subshell: this shell already holds the adapter from L2.
out=$(bash -c '. "$1"; . "$2" 2>/dev/null; lr_thread_read o/r 42 "$3" "$4"; echo "rc=$?"' _ \
       "$DIR/bin/lib/gh-rest.sh" "$M/bin/lib/lead-review/ticket-thread.sh" "$T/i4" "$T/c4")
eq "L4 no adapter rc" "$out" "rc=1"
eq "L4 no adapter calls" "$(wc -l < "$T/gh.log" | tr -d ' ')" 0

# --- L5: review_one reads through the module ---------------------------------
body=$(awk '/^review_one\(\)/{on=1} on{print} on&&/^}/{exit}' "$DIR/bin/lead-review.sh")
grep -q 'lr_thread_read "\$repo" "\$tn" "\$WT.issue" "\$WT.comments"' <<<"$body" && ok || bad "L5 review_one does not call lr_thread_read"
if grep -q 'gh_rest GET "repos/\$repo/issues/\$tn' <<<"$body"; then bad "L5 review_one still sends its own ticket GET"; else ok; fi
grep -qF '(the ticket thread could not be read: HTTP ${GH_REST_STATUS:-000})' <<<"$body" && ok || bad "L5 the unreadable-thread note text changed"

echo "lead-review-ticket-thread: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
