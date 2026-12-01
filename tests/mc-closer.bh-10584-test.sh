#!/bin/bash
# tests/mc-closer.bh-10584-test.sh — BH-9438 item 8 (BH-10584): a harness PR
# closed with no harness lane as the closer gets the actor and any successor PR
# link in its CLOSED row.
#
#   C1   closed_by octo-fixture + one same-repo PR cross-reference #12:
#        "closed by octo-fixture; successor <url of #12>", 2 reads, 1 CLOSER line
#   C2   a second call: 0 reads, the same text (the .closer cache)
#   C3   cross-references from an issue and from another repo only: no successor
#   C4   two PR cross-references: the newer one
#   C5   MC_CLOSER_READ=0: empty text, 0 reads
#   C6   the WHOLE bin/merge-conductor.sh tick: a harness PR closed unmerged with
#        its issue open -> row CLOSED, reason
#        "closed-unmerged-issue-open — closed by octo-fixture; successor <url>",
#        exactly 1 alert
#   C6b  read 1 answers 502: "closer unread (HTTP 502)", no .closer file
#   C7   a <num>.closer file in the closed-watch dir: closed_unmerged_rows prints
#        no candidate for it
#   C8   every `gh_rest GET` line in mc_closer_note carries GH_REASON= (BH-10352),
#        and there are exactly 2 of them
#   V1   0 network calls: every GitHub read went to the stub
#
# HOW. C1-C5, C6b, C7, C8: the conductor lib (bin/lib/mc/settle.sh) is sourced from a
# scratch harness (scratch_install_closure); gh_rest is a stub over fixture
# files. C6: the real bin/merge-conductor.sh with a fake gh and curl first on PATH.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/mc-closer.bh-10584-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/gh-rest-stub.bh-10688.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: mc-closer: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v flock >/dev/null || { echo "FAIL: flock missing"; exit 1; }
unset GH_TOKEN GITHUB_TOKEN MC_CLOSER_READ

SLUG=example-org/demo-os
FX="$T/fx"
export HARNESS="$T/h"
mkdir -p "$T/h/logs" "$T/h/state" "$T/h/env" "$T/h/tmp" "$FX"
scratch_install_closure bin/lib/merge-conductor-lib.sh "$T/h" >/dev/null || { echo "closure install failed"; exit 1; }
# shellcheck source=/dev/null
. "$T/h/bin/lib/merge-conductor-lib.sh"; mc_init
# mc_closer_note lives in bin/lib/mc/settle.sh (loaded by the lib above).
declare -F mc_closer_note >/dev/null || { echo "FAIL: mc_closer_note did not load from bin/lib/mc/settle.sh"; exit 1; }
MC_CLOSED_WATCH_DIR="$MC_STATE_DIR/closed-watch"

# gh_rest: issues/<n> from FX/issue-<n>.json (FX/issue-<n>.code = an HTTP
# status other than 200), the timeline from FX/tl-<n>.json. Anything else is
# recorded as unexpected.
gh_rest() {
  local path="$2" n
  echo "$path" >> "$FX/rest.log"
  case "$path" in
    repos/"$SLUG"/issues/*/timeline)
      n="${path%/timeline}"; n="${n##*/}"
      GH_REST_STATUS=200; cat "$FX/tl-$n.json" 2>/dev/null || echo '[]' ;;
    repos/"$SLUG"/issues/*)
      n="${path##*/}"
      if [ -f "$FX/issue-$n.code" ]; then GH_REST_STATUS=$(cat "$FX/issue-$n.code"); return 75; fi
      GH_REST_STATUS=200; cat "$FX/issue-$n.json" ;;
    *) echo "$*" >> "$FX/unexpected"; GH_REST_STATUS=000; return 75 ;;
  esac
}
LOG="$MC_LOG"
reads() { if [ -f "$FX/rest.log" ]; then grep -c . "$FX/rest.log"; else echo 0; fi; }
reset() { : > "$LOG"; rm -f "$FX/rest.log" "$FX"/issue-* "$FX"/tl-*; scratch_rm "$MC_CLOSED_WATCH_DIR" 2>/dev/null; unset MC_CLOSER_READ; }
issue() { printf '{"number":%s,"state":"closed","closed_by":{"login":"%s"}}\n' "$1" "$2" > "$FX/issue-$1.json"; }
# xref <repo> <num> <is-pr 0|1> <created_at> — one cross-referenced timeline event
xref() {
  jq -nc --arg r "$1" --argjson n "$2" --argjson pr "$3" --arg at "$4" \
    '{event: "cross-referenced", created_at: $at,
      source: {type: "issue", issue: ({number: $n, html_url: ("https://github.com/" + $r + (if $pr == 1 then "/pull/" else "/issues/" end) + ($n | tostring)),
        repository: {full_name: $r}} + (if $pr == 1 then {pull_request: {url: "x"}} else {} end))}}'
}
timeline() { local n="$1"; shift; { printf '[{"event":"closed","created_at":"2026-11-20T09:00:00Z"}'; for e in "$@"; do printf ',%s' "$e"; done; printf ']\n'; } > "$FX/tl-$n.json"; }

# ============================================================================
# C1 / C2 the actor and the successor, then the cache
# ============================================================================
reset; issue 11 octo-fixture
timeline 11 "$(xref "$SLUG" 12 1 2026-11-20T10:00:00Z)" "$(xref "$SLUG" 11 1 2026-11-20T11:00:00Z)"
mc_closer_note "$SLUG" 11
[ "$MC_CLOSER_TXT" = "closed by octo-fixture; successor https://github.com/$SLUG/pull/12" ] && ok \
  || bad "C1: want 'closed by octo-fixture; successor https://github.com/$SLUG/pull/12', got '$MC_CLOSER_TXT'"
[ "$(reads)" = 2 ] && ok || bad "C1: want 2 REST reads, got $(reads)"
[ "$(grep -c "$SLUG#11 CLOSER by=octo-fixture successor=https://github.com/$SLUG/pull/12 (BH-9438 item 8)" "$LOG")" = 1 ] && ok \
  || bad "C1: one CLOSER log line: $(cat "$LOG")"
mc_closer_note "$SLUG" 11
[ "$MC_CLOSER_TXT" = "closed by octo-fixture; successor https://github.com/$SLUG/pull/12" ] && ok || bad "C2: the cached text must match, got '$MC_CLOSER_TXT'"
[ "$(reads)" = 2 ] && ok || bad "C2: a second call must read nothing (reads $(reads))"
[ "$(grep -c "CLOSER by=" "$LOG")" = 1 ] && ok || bad "C2: the cache hit logs no second line"

# ============================================================================
# C3 / C4 the successor pick
# ============================================================================
reset; issue 21 octo-fixture
timeline 21 "$(xref "$SLUG" 30 0 2026-11-20T10:00:00Z)" "$(xref example-org/other-os 31 1 2026-11-20T10:05:00Z)"
mc_closer_note "$SLUG" 21
[ "$MC_CLOSER_TXT" = "closed by octo-fixture" ] && ok || bad "C3: an issue or another repo is not a successor, got '$MC_CLOSER_TXT'"
reset; issue 22 octo-fixture
timeline 22 "$(xref "$SLUG" 41 1 2026-11-21T10:00:00Z)" "$(xref "$SLUG" 40 1 2026-11-20T10:00:00Z)"
mc_closer_note "$SLUG" 22
[ "$MC_CLOSER_TXT" = "closed by octo-fixture; successor https://github.com/$SLUG/pull/41" ] && ok \
  || bad "C4: the newer PR reference must win, got '$MC_CLOSER_TXT'"

# ============================================================================
# C5 the knob at 0
# ============================================================================
reset; issue 23 octo-fixture
MC_CLOSER_READ=0 mc_closer_note "$SLUG" 23
[ -z "$MC_CLOSER_TXT" ] && [ "$(reads)" = 0 ] && ok || bad "C5: MC_CLOSER_READ=0 must read nothing (text '$MC_CLOSER_TXT', reads $(reads))"

# ============================================================================
# C6b read 1 fails
# ============================================================================
reset; echo 502 > "$FX/issue-24.code"
mc_closer_note "$SLUG" 24
[ "$MC_CLOSER_TXT" = "closer unread (HTTP 502)" ] && ok || bad "C6b: want 'closer unread (HTTP 502)', got '$MC_CLOSER_TXT'"
[ ! -e "$(closed_watch_dir "$SLUG")/24.closer" ] && ok || bad "C6b: a failed read must write no cache file"
[ "$(reads)" = 1 ] && ok || bad "C6b: no timeline read after a failed read 1 (reads $(reads))"
# A closed_by that GitHub does not record: said as that.
reset; printf '{"number":25,"state":"closed","closed_by":null}\n' > "$FX/issue-25.json"
mc_closer_note "$SLUG" 25
[ "$MC_CLOSER_TXT" = "closer not recorded by GitHub" ] && ok || bad "C6c: no closed_by, got '$MC_CLOSER_TXT'"

# ============================================================================
# C7 the cache file is never a closed-unmerged candidate
# ============================================================================
reset; issue 26 octo-fixture; mc_closer_note "$SLUG" 26
[ -s "$(closed_watch_dir "$SLUG")/26.closer" ] && ok || bad "C7: fixture: the .closer file must exist"
gh_rest_save=$(declare -f gh_rest)
mc_rest_pr_json() { echo "probe $2" >> "$FX/probes"; return 75; }
OUT=$(closed_unmerged_rows demo "$SLUG" "")
[ -z "$OUT" ] && ok || bad "C7: a .closer file must yield no candidate (got '$OUT')"
[ ! -e "$FX/probes" ] && ok || bad "C7: no PR probe for a .closer file ($(cat "$FX/probes"))"
unset -f mc_rest_pr_json; eval "$gh_rest_save"
[ ! -e "$FX/unexpected" ] && ok || bad "V1: a REST call the stub did not plan: $(cat "$FX/unexpected")"

# ============================================================================
# C8 every GET line names its reason (BH-10352)
# ============================================================================
NGET=$(declare -f mc_closer_note | grep -c 'gh_rest GET' || true)
NRSN=$(declare -f mc_closer_note | grep 'gh_rest GET' | grep -c 'GH_REASON=' || true)
[ "$NGET" = 2 ] && [ "$NRSN" = 2 ] && ok || bad "C8: want 2 gh_rest GET lines each with GH_REASON= (GET $NGET, reasoned $NRSN)"

# ============================================================================
# C6 the whole tick
# ============================================================================
# shellcheck source=tests/lib/fixture-harness.sh
. "$DIR/tests/lib/fixture-harness.sh" || exit 1
. "$DIR/tests/lib/gh-list-bridge.sh" || exit 1
HD=$(printf 'd%.0s' $(seq 40))
C="$T/c6"; mkdir -p "$C"
fx_mc_harness "$DIR" "$C" || { echo "FAIL: cannot build c6"; exit 1; }
fx_conductor_tick "$DIR" "$C" || { echo "FAIL: cannot build c6"; exit 1; }
[ -f "$DIR/bin/merge-conductor.sh" ] || exit 1   # impact: this suite drives the whole tick
mkdir -p "$C/h/state/merge-conductor" || exit 1
# An issue-driven project (board_prefix -): the closed-unmerged settle asks ticket_open.
printf 'demo example-org/demo - - 2 box-demo\n' > "$C/h/fleet.conf"
: > "$C/h/env/global.env"
printf '#!/bin/bash\necho "" > "$4"; exit 0\n' > "$C/h/bin/agent-call.sh"; chmod +x "$C/h/bin/agent-call.sh"
# PR #915 on ticket/demo-77 (issue #77, still open) was closed by octo-fixture;
# #916 cross-references it.
TL=$(jq -nc '[{event:"cross-referenced",created_at:"2026-11-20T10:00:00Z",
  source:{type:"issue",issue:{number:916,html_url:"https://github.com/example-org/demo/pull/916",pull_request:{url:"x"},repository:{full_name:"example-org/demo"}}}}]')
ghfake_install "$C/fakebin/gh" --log "${C}/gh-calls.txt" --then-rc 0
ghfake_route "$C/fakebin/gh" '*"auth token"*' --out tok-fixture-1
ghfake_route "$C/fakebin/gh" '*"pr merge"*|*"push"*|*"pr comment"*|*"issue close"*|*"issue comment"*|*"pr review"*|*"pr edit"*|*"-X PATCH"*|*"-X POST"*|*"-X PUT"*' --log "${C}/gh-writes.txt" 'WRITE VERB: %s\n' --rc 1
ghfake_route "$C/fakebin/gh" '*"pr list -R example-org/demo --state open"*' --out '[]'
ghfake_route "$C/fakebin/gh" '*"api -i -X GET repos/example-org/demo/pulls/915/"*' --restpr --with --raw --with 200 --with '[]'
ghfake_route "$C/fakebin/gh" '*"api -i -X GET repos/example-org/demo/pulls/915"*' --restpr --with CLOSED --with "${HD}" --with ticket/demo-77 --with main
ghfake_route "$C/fakebin/gh" '*"api -i -X GET repos/example-org/demo/issues/915/timeline"*' --log "${C}/closer-reads.txt" '%s\n' --restpr --with --raw --with 200 --with "${TL}"
ghfake_route "$C/fakebin/gh" '*"api -i -X GET repos/example-org/demo/issues/915"*' --log "${C}/closer-reads.txt" '%s\n' --restpr --with --raw --with 200 --with '{"number":915,"state":"closed","closed_by":{"login":"octo-fixture"},"pull_request":{"url":"x"}}'
ghfake_route "$C/fakebin/gh" '*"api -i -X GET repos/example-org/demo/issues/77"*' --restpr --with --raw --with 200 --with '{"number":77,"state":"open"}'
ghfake_route "$C/fakebin/gh" '*"pr list"*' --out '[]'
ghfake_route "$C/fakebin/gh" '*"api rate_limit"*' --out '{"resources":{"core":{"remaining":5000,"limit":5000,"reset":2000000000},"graphql":{"remaining":5000,"limit":5000,"reset":2000000000}}}'
ghfake_route "$C/fakebin/gh" '*' --out ''
cat > "$C/fakebin/curl" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$C/curl-calls.txt"
printf '{"error":"not found"}\n404\n'
EOF
chmod +x "$C/fakebin/curl"
: > "$C/gh-calls.txt"; : > "$C/gh-writes.txt"; : > "$C/curl-calls.txt"
printf 'example-org/demo#915\tWAIT_CI\t1\t%s\t%s\t-\tci pending\thttps://github.com/example-org/demo/pull/915\n' "$HD" "$HD" \
  > "$C/h/state/merge-conductor/pr-state.tsv"
tick() {
  ( cd "$C" && env PATH="$C/fakebin:$PATH" HARNESS="$C/h" HARNESS_SECRET=x MC_PR_PARALLEL=1 \
      MC_MERGE_SETTLE=0 MC_MERGE_TREE=0 MC_DETACHED_REBASE=0 MC_REHYDRATE=0 LAND_FIRE=0 \
      bash "$C/h/bin/merge-conductor.sh" >> "$C/tick.out" 2>&1 )
}
tick
ROWR=$(awk -F'\t' '$1=="example-org/demo#915" {print $2 "|" $7}' "$C/h/state/merge-conductor/pr-state.tsv")
[ "$ROWR" = "CLOSED|closed-unmerged-issue-open — closed by octo-fixture; successor https://github.com/example-org/demo/pull/916" ] && ok \
  || bad "C6: the row must be CLOSED with the closer suffix (row '$ROWR'; log: $(grep -E '#915' "$C/h/logs/merge-conductor.log" | tail -4); out: $(tail -3 "$C/tick.out"))"
NAL=$(grep -c 'example-org/demo#915 CLOSED — closed .* without merging and its issue is still open' "$C/h/logs/ALERTS.log" 2>/dev/null || true)
[ "$NAL" = 1 ] && ok || bad "C6: exactly one closed-unmerged alert (got $NAL: $(cat "$C/h/logs/ALERTS.log" 2>/dev/null | tail -3))"
[ "$(grep -c . "$C/closer-reads.txt" 2>/dev/null || echo 0)" = 2 ] && ok || bad "C6: the tick reads the closer twice (issue + timeline), got $(cat "$C/closer-reads.txt" 2>/dev/null)"
# A second tick: the row is CLOSED, so no read and no second alert.
tick
[ "$(grep -c . "$C/closer-reads.txt" 2>/dev/null || echo 0)" = 2 ] && ok || bad "C6: a second tick must not read the closer again"
NAL=$(grep -c 'example-org/demo#915 CLOSED — closed .* without merging' "$C/h/logs/ALERTS.log" 2>/dev/null || true)
[ "$NAL" = 1 ] && ok || bad "C6: still exactly one alert after a second tick (got $NAL)"
[ -s "$C/gh-writes.txt" ] && bad "V1: a gh write verb was used: $(head -2 "$C/gh-writes.txt")" || ok
grep -qE 'https?://(api\.)?github\.com' "$C/curl-calls.txt" && bad "V1: curl reached GitHub" || ok

echo "mc-closer.bh-10584: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
