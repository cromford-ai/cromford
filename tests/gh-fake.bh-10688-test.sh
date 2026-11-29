#!/bin/bash
# tests/gh-fake.bh-10688-test.sh — BH-10688: the shared route-table `gh` fake in
# tests/lib/gh-rest-stub.bh-10688.sh (ghfake_install / ghfake_route /
# ghfake_api / ghfake_check). Every case installs its own fake in its own
# $T/<case>/ dir and calls the INSTALLED executable, the way a lane under test
# calls `gh` from PATH. No case reads another case's files.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/gh-rest-stub.bh-10688.sh" || exit 1
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }

# call <gh> <argv…> — sets OUT, ERR, RC from one call of the installed fake.
OUT=""; ERR=""; RC=0
call() {
  local g="$1"; shift
  "$g" "$@" > "$T/.out" 2> "$T/.err"; RC=$?
  OUT=$(cat "$T/.out"); ERR=$(cat "$T/.err")
}
fresh() { mkdir -p "$T/$1/fakebin"; G="$T/$1/fakebin/gh"; ghfake_install "$G" "${@:2}"; }

# ── method and path ─────────────────────────────────────────────────────────
fresh method-get-default
ghfake_api "$G" GET 'repos/o/r/pulls/1' --out get
ghfake_api "$G" PATCH 'repos/o/r/pulls/1' --out patch
ghfake_api "$G" POST 'repos/o/r/issues/1/comments' --out post
ghfake_api "$G" GET 'repos/o/r/issues' --out issues
ghfake_api "$G" GET 'repos/o/r/pulls' --out pulls
call "$G" api repos/o/r/pulls/1
[ "$RC" = 0 ] && [ "$OUT" = get ] && ok || bad "method-get-default: want get rc 0, got '$OUT' rc $RC"
call "$G" api -X PATCH repos/o/r/pulls/1
[ "$OUT" = patch ] && ok || bad "method-explicit: -X PATCH want patch, got '$OUT' ($ERR)"
call "$G" api repos/o/r/issues/1/comments -f body=x
[ "$OUT" = post ] && ok || bad "method-post-by-field: -f want post, got '$OUT' ($ERR)"
call "$G" api --method GET repos/o/r/issues -f state=open
[ "$OUT" = issues ] && ok || bad "method-explicit: --method GET with -f want issues, got '$OUT' ($ERR)"
call "$G" api '/repos/o/r/pulls?per_page=100'
[ "$OUT" = pulls ] && ok || bad "method-query-stripped: want pulls, got '$OUT' ($ERR)"

# ── canned JSON per route ───────────────────────────────────────────────────
fresh json-route
ghfake_api "$G" GET 'repos/o/r/pulls/*' --json '{"n":1}'
call "$G" api repos/o/r/pulls/7
[ "$RC" = 0 ] && [ "$OUT" = '{"n":1}' ] && ok || bad "json-route: want {\"n\":1} rc 0, got '$OUT' rc $RC"

# ── a status the test sets ──────────────────────────────────────────────────
fresh status-i-envelope
ghfake_api "$G" GET 'repos/o/r/pulls/*' --status 404 --json '{"message":"Not Found"}'
"$G" api -i -X GET repos/o/r/pulls/2 > "$T/status-i-envelope/out"; RC=$?
first=$(head -1 "$T/status-i-envelope/out" | tr -d '\r')
[ "$RC" = 0 ] && [ "$first" = "HTTP/2 404" ] && ok || bad "status-i-envelope: want 'HTTP/2 404' rc 0, got '$first' rc $RC"
# The envelope: status line, header(s), a blank line, then the body.
blank=$(awk '{sub(/\r$/,"")} $0=="" {print NR; exit}' "$T/status-i-envelope/out")
body=$(awk -v b="$blank" 'NR>b' "$T/status-i-envelope/out")
[ -n "$blank" ] && [ "$body" = '{"message":"Not Found"}' ] && ok || bad "status-i-envelope: want blank line then body, got blank=$blank body='$body'"
call "$G" api -X GET repos/o/r/pulls/2
[ "$RC" = 1 ] && grep -q 'HTTP 404' <<<"$ERR" && ok || bad "status-no-i-404: want rc 1 and 'HTTP 404' on stderr, got rc $RC err '$ERR'"

fresh status-file
ghfake_api "$G" GET 'repos/o/r/pulls/*' --status-file "$T/status-file/st" 200 --json '{}'
call "$G" api -i repos/o/r/pulls/3
[ "$(head -1 <<<"$OUT" | tr -d '\r')" = "HTTP/2 200" ] && ok || bad "status-file: no file want HTTP/2 200, got '$OUT'"
echo 502 > "$T/status-file/st"
call "$G" api -i repos/o/r/pulls/3
[ "$(head -1 <<<"$OUT" | tr -d '\r')" = "HTTP/2 502" ] && ok || bad "status-file: after the write want HTTP/2 502, got '$OUT'"

fresh rc-file
ghfake_route "$G" '*"pr view"*' --out viewed --rc-file "$T/rc-file/rc" 0
call "$G" pr view 9
[ "$RC" = 0 ] && [ "$OUT" = viewed ] && ok || bad "rc-file: no file want rc 0, got rc $RC"
echo 4 > "$T/rc-file/rc"
call "$G" pr view 9
[ "$RC" = 4 ] && ok || bad "rc-file: after the write want rc 4, got rc $RC"

# ── the call log ────────────────────────────────────────────────────────────
fresh call-log --log "$T/call-log/gh.log" --log-format 'gh %s\n'
ghfake_route "$G" '"auth token"' --out tok-fixture
ghfake_api "$G" GET 'repos/o/r' --out 1
call "$G" auth token
call "$G" api repos/o/r
call "$G" pr list -R o/r
want=$'gh auth token\ngh api repos/o/r\ngh pr list -R o/r'
[ "$(cat "$T/call-log/gh.log")" = "$want" ] && ok || bad "call-log: want 3 lines in order (the unrouted one too), got: $(cat "$T/call-log/gh.log")"
fresh call-log-route
ghfake_route "$G" '*"pr close"*' --log "$T/call-log-route/closed.txt" '%s\n' --rc 0
call "$G" pr close 4
[ "$(cat "$T/call-log-route/closed.txt")" = "pr close 4" ] && ok || bad "call-log: a per-route --log want 'pr close 4', got '$(cat "$T/call-log-route/closed.txt" 2>&1)'"

# ── the unknown route ───────────────────────────────────────────────────────
fresh unknown-route-api
ghfake_api "$G" GET 'repos/o/r/pulls/1' --out one
"$G" api repos/o/r/pulls/9 > "$T/unknown-route-api/out" 2> "$T/unknown-route-api/err"; RC=$?
[ "$RC" = 97 ] && ok || bad "unknown-route-api: want rc 97, got $RC"
[ "$(wc -c < "$T/unknown-route-api/out")" -eq 0 ] && ok || bad "unknown-route-api: want 0 stdout bytes, got $(wc -c < "$T/unknown-route-api/out")"
grep -qF 'no route for: GET repos/o/r/pulls/9' "$T/unknown-route-api/err" && ok || bad "unknown-route-api: stderr does not name the route: $(cat "$T/unknown-route-api/err")"
CHK=$(ghfake_check "$G"); CRC=$?
[ "$CRC" = 1 ] && grep -qF 'FAIL: gh-fake: unrouted call: gh-fake: no route for: GET repos/o/r/pulls/9' <<<"$CHK" && ok || bad "unknown-route-api: ghfake_check want rc 1 and the route, got rc $CRC '$CHK'"

fresh unknown-route-cli
ghfake_route "$G" '*"pr view"*' --out viewed
"$G" pr merge 5 --squash > "$T/unknown-route-cli/out" 2> "$T/unknown-route-cli/err"; RC=$?
[ "$RC" = 97 ] && [ "$(wc -c < "$T/unknown-route-cli/out")" -eq 0 ] && ok || bad "unknown-route-cli: want rc 97 and 0 stdout bytes, got rc $RC"
grep -qF 'gh-fake: no route for: pr merge 5 --squash' "$T/unknown-route-cli/err" && ok || bad "unknown-route-cli: stderr does not name the argv: $(cat "$T/unknown-route-cli/err")"
CHK=$(ghfake_check "$G"); CRC=$?
[ "$CRC" = 1 ] && grep -qF 'pr merge 5 --squash' <<<"$CHK" && ok || bad "unknown-route-cli: ghfake_check want rc 1, got $CRC"

fresh unrouted-roundtrip
ghfake_route "$G" '"auth status"' --true
ghfake_check "$G" >/dev/null && ok || bad "unrouted-roundtrip: a fake with no unrouted call must pass ghfake_check"
call "$G" a; call "$G" b
CHK=$(ghfake_check "$G")
[ "$(grep -c 'unrouted call' <<<"$CHK")" = 2 ] && ok || bad "unrouted-roundtrip: want each unrouted line once (2), got: $CHK"

# ── matching ────────────────────────────────────────────────────────────────
fresh first-match-wins
ghfake_route "$G" '*pulls*' --out first
ghfake_route "$G" '*pulls/1*' --out second
call "$G" api repos/o/r/pulls/1
[ "$OUT" = first ] && ok || bad "first-match-wins: want first, got '$OUT'"

fresh case-alternatives
ghfake_route "$G" '*"pr close"*|*"pr edit"*' --out write
ghfake_route "$G" '*' --out other
call "$G" pr edit 3 --add-label x
[ "$OUT" = write ] && ok || bad "case-alternatives: pr edit want write, got '$OUT'"
call "$G" pr close 3
[ "$OUT" = write ] && ok || bad "case-alternatives: pr close want write, got '$OUT'"
call "$G" pr view 3
[ "$OUT" = other ] && ok || bad "case-alternatives: pr view want other, got '$OUT'"

fresh padded
ghfake_route "$G" --padded '*" -i "*' --out inc
ghfake_route "$G" '*' --out plain
call "$G" -i x
[ "$OUT" = inc ] && ok || bad "padded: ' -i ' at the start want inc, got '$OUT'"

fresh rc-then
ghfake_install "$G" --then-rc 3
ghfake_route "$G" '*x*' --out x
ghfake_route "$G" '*y*' --out y --rc 5
ghfake_route "$G" '*z*' --cat-q "$T/rc-then/missing"
call "$G" x; [ "$RC" = 3 ] && ok || bad "rc-then: --then-rc 3 want 3, got $RC"
call "$G" y; [ "$RC" = 5 ] && ok || bad "rc-then: an explicit --rc wins, want 5, got $RC"
fresh rc-last
ghfake_route "$G" '*z*' --cat-q "$T/rc-last/missing"
call "$G" z; [ "$RC" = 1 ] && [ -z "$ERR" ] && ok || bad "rc-last: no --then-rc, the last action's rc (cat of a missing file) want 1 and no stderr, got $RC '$ERR'"

fresh api-only
ghfake_install "$G" --api-only 1
ghfake_route "$G" '*' --out any
call "$G" pr list
[ "$RC" = 1 ] && [ -z "$OUT" ] && ok || bad "api-only: a non-api call want rc 1 and no output, got $RC '$OUT'"
call "$G" api x
[ "$OUT" = any ] && ok || bad "api-only: an api call want any, got '$OUT'"

# roundtrip: tabs, quotes, a multi-line printf and a `$` in a body are served
# byte for byte.
fresh roundtrip
FMT=$'HTTP/2.0 200 OK\r\nx-stub: 1\r\n\r\n{"a":"$HOME","t":"\t","q":"\'"}\n'
ghfake_route "$G" '*"/pulls/"*' --printf "$FMT"
ghfake_route "$G" '*body*' --out $'line1\nline 2 "$x" \\ `y`'
ghfake_route "$G" '*args*' --printf '%s|%s\n' --with 'a b' --with '$c'
"$G" api repos/o/r/pulls/1 > "$T/roundtrip/got"
printf -- "$FMT" > "$T/roundtrip/want"
cmp -s "$T/roundtrip/got" "$T/roundtrip/want" && ok || bad "roundtrip: printf bytes differ"
call "$G" body
[ "$OUT" = $'line1\nline 2 "$x" \\ `y`' ] && ok || bad "roundtrip: --out bytes differ: '$OUT'"
call "$G" args
[ "$OUT" = 'a b|$c' ] && ok || bad "roundtrip: --with args differ: '$OUT'"

fresh envfile
ghfake_route "$G" '*' --cat '$GHFX_DIR/answer'
mkdir -p "$T/envfile/fx"; echo from-env > "$T/envfile/fx/answer"
OUT=$(GHFX_DIR="$T/envfile/fx" "$G" anything)
[ "$OUT" = from-env ] && ok || bad "envfile: a file arg expands \$NAME at call time, got '$OUT'"

fresh reinstall-resets
ghfake_route "$G" '*' --out old
ghfake_install "$G"
call "$G" x
[ "$RC" = 97 ] && [ -z "$OUT" ] && ok || bad "reinstall-resets: a second install must empty the table, got rc $RC '$OUT'"
ls "$T/reinstall-resets/fakebin" > "$T/reinstall-resets.ls"
[ "$(cat "$T/reinstall-resets.ls")" = gh ] && ok || bad "reinstall-resets: a glob over fakebin sees only gh, got: $(cat "$T/reinstall-resets.ls")"

# ── the old contract stays ──────────────────────────────────────────────────
mkdir -p "$T/old"
OLD=$(GHT="$T/old" gh_rest_stub api -i -X GET repos/o/r/unknown/route)
[ "$(head -1 <<<"$OLD" | tr -d '\r')" = "HTTP/2 200" ] && [ -z "$(awk 'f{print} /^\r?$/{f=1}' <<<"$OLD")" ] \
  && ok || bad "gh-rest-stub-unchanged: gh_rest_stub's unknown route must stay 200 empty, got '$OLD'"

echo "gh-fake.bh-10688: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
