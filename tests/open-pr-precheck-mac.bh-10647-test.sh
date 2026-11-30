#!/bin/bash
# tests/open-pr-precheck-mac.bh-10647-test.sh — BH-10647: open_pr_for_key
# (bin/lib/open-pr-precheck.sh) also counts an open PR on a `mac/<key>` or
# `mac/<key>-*` head as the ticket's owner.
#
# The real lib, the real gh-rest.sh and gh-rest-var.sh. Only the bottom of the
# GitHub path is stubbed: gh_rest (the matching-refs read) and gh_rest_pr_list
# (the head probes). Every call is logged. 0 vendor calls.
#
#   X1  refs [mac/bh-123-x], open PR #9 on it -> #9 rc 0; reads: agent, ticket,
#       the refs path, one probe example-org:mac/bh-123-x
#   X2  exact mac/bh-123 -> found
#   X3  mac/bh-123-pr-owed -> found
#   X4  agent/ hit -> rc 0, 1 read, no refs read
#   X5  refs [mac/bh-1234-x, mac/bh-1234] -> rc 1, no PR probe
#   X6  mac/bh-123x -> rc 1     X7 mac/bh-123.2-x -> rc 1
#   X8  closed PR on mac/bh-123-x -> rc 1
#   X9  refs [mac/bh-123-a (closed), mac/bh-123-b (open #12)] -> #12
#   X10 refs read 403 -> rc 2; 502 -> rc 2
#   X11 refs body {} -> rc 2; not json -> rc 2
#   X12 a full page of 100 refs, none matching -> rc 2
#   X13 the PR probe on a kept branch fails 502 -> rc 2
#   X14 refs [] -> rc 1, exactly 3 reads; key BH-123 asks lowercase mac/bh-123
#   X15 an open PR on another owner's mac/bh-123-x: the probe is owner-scoped
#   X16 no gh_rest defined -> rc 2 (unknown, never none)
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/open-pr-precheck-mac.bh-10647-test.sh
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
command -v jq >/dev/null 2>&1 || { echo "FAIL: jq is required"; exit 1; }

LIB="$REPO/bin/lib/open-pr-precheck.sh"
# shellcheck source=bin/lib/open-pr-precheck.sh
. "$LIB" || { echo "FAIL: $LIB does not source"; exit 1; }

S=example-org/cromford
mkdir -p "$T/fx"
# Head-probe fixtures: $T/fx/<head with : and / as _> holds "rc|status|body".
fx() { printf '%s' "$2" > "$T/fx/$(printf '%s' "$1" | tr ':/' '__')"; }
# The refs fixture: $T/refs holds "rc|status|body"; absent = 0|200|[].
refs() { printf '%s' "$1" > "$T/refs"; }
gh_rest_pr_list() {
  local f row
  printf 'PR %s|%s|%s|%s\n' "$1" "$2" "${3:-}" "${4:-}" >> "$T/calls"
  f="$T/fx/$(printf '%s' "${3:-}" | tr ':/' '__')"
  row=$(cat "$f" 2>/dev/null || printf '0|200|[]')
  GH_REST_STATUS="${row#*|}"; GH_REST_STATUS="${GH_REST_STATUS%%|*}"
  if [ "${row%%|*}" != 0 ]; then return "${row%%|*}"; fi
  printf '%s\n' "${row#*|*|}"
}
gh_rest() {
  local row
  printf 'REST %s\n' "$*" >> "$T/calls"
  row=$(cat "$T/refs" 2>/dev/null || printf '0|200|[]')
  GH_REST_STATUS="${row#*|}"; GH_REST_STATUS="${GH_REST_STATUS%%|*}"
  if [ "${row%%|*}" != 0 ]; then return "${row%%|*}"; fi
  printf '%s\n' "${row#*|*|}"
}
pr() { printf '[{"number":%s,"state":"%s","head":{"ref":"%s"}}]' "$1" "$2" "$3"; }
reflist() { # reflist <branch>... -> a matching-refs body
  local b out="["
  for b in "$@"; do out="$out{\"ref\":\"refs/heads/$b\",\"object\":{\"sha\":\"0000\",\"type\":\"commit\"}},"; done
  printf '%s]' "${out%,}"
}
run() { # run <key>: sets RC, OUT, NCALLS (in THIS shell)
  rm -f "$T/calls" "$T/out"; : > "$T/calls"; RC=0
  open_pr_for_key "$S" "$1" > "$T/out" || RC=$?
  OUT=$(cat "$T/out"); NCALLS=$(wc -l < "$T/calls" | tr -d ' ')
}
reset() { rm -f "$T/fx/"* "$T/refs"; }
nprobe() { grep -c '^PR .*:mac/' "$T/calls"; }

echo "X1: an open PR on mac/bh-123-x is found for BH-123"
reset; refs "0|200|$(reflist mac/bh-123-x)"; fx "example-org:mac/bh-123-x" "0|200|$(pr 9 open mac/bh-123-x)"
run BH-123
[ "$RC" = 0 ] && [ "$OUT" = "#9" ] && ok "X1 rc 0, #9" || bad "X1 rc=$RC out=$OUT calls=$(cat "$T/calls")"
want="PR $S|open|example-org:agent/BH-123|1
PR $S|open|example-org:ticket/bh-123|1
REST GET repos/$S/git/matching-refs/heads/mac/bh-123 -F per_page=100
PR $S|open|example-org:mac/bh-123-x|1"
[ "$(cat "$T/calls")" = "$want" ] && ok "X1 reads: agent, ticket, refs, one mac probe" || bad "X1 calls: $(cat "$T/calls")"

echo "X2/X3: mac/<key> exact and mac/<key>-pr-owed"
for b in mac/bh-123 mac/bh-123-pr-owed; do
  reset; refs "0|200|$(reflist "$b")"; fx "example-org:$b" "0|200|$(pr 31 open "$b")"
  run BH-123
  [ "$RC" = 0 ] && [ "$OUT" = "#31" ] && ok "X2/X3 $b found" || bad "X2/X3 $b rc=$RC out=$OUT"
done

echo "X4: an agent/ hit reads nothing more"
reset; fx "example-org:agent/BH-123" "0|200|$(pr 5 open agent/BH-123)"; refs "0|200|$(reflist mac/bh-123-x)"
run BH-123
[ "$RC" = 0 ] && [ "$OUT" = "#5" ] && [ "$NCALLS" = 1 ] && ok "X4 rc 0, 1 read" || bad "X4 rc=$RC out=$OUT n=$NCALLS"
grep -q '^REST' "$T/calls" && bad "X4 a refs read was made" || ok "X4 no refs read"

echo "X5-X7: near misses are not BH-123"
reset; refs "0|200|$(reflist mac/bh-1234-x mac/bh-1234)"
fx "example-org:mac/bh-1234-x" "0|200|$(pr 7 open mac/bh-1234-x)"; fx "example-org:mac/bh-1234" "0|200|$(pr 8 open mac/bh-1234)"
run BH-123
[ "$RC" = 1 ] && [ -z "$OUT" ] && [ "$(nprobe)" = 0 ] && ok "X5 bh-1234 -> rc 1, no probe" || bad "X5 rc=$RC out=$OUT probes=$(nprobe)"
for b in mac/bh-123x mac/bh-123.2-x; do
  reset; refs "0|200|$(reflist "$b")"; fx "example-org:$b" "0|200|$(pr 7 open "$b")"
  run BH-123
  [ "$RC" = 1 ] && [ -z "$OUT" ] && [ "$(nprobe)" = 0 ] && ok "X6/X7 $b -> rc 1" || bad "X6/X7 $b rc=$RC out=$OUT"
done

echo "X8: a closed PR on a matching head does not count"
reset; refs "0|200|$(reflist mac/bh-123-x)"; fx "example-org:mac/bh-123-x" "0|200|$(pr 9 closed mac/bh-123-x)"
run BH-123
[ "$RC" = 1 ] && [ -z "$OUT" ] && ok "X8 rc 1" || bad "X8 rc=$RC out=$OUT"

echo "X9: the second of two branches has the open PR"
reset; refs "0|200|$(reflist mac/bh-123-a mac/bh-123-b)"
fx "example-org:mac/bh-123-a" "0|200|$(pr 11 closed mac/bh-123-a)"; fx "example-org:mac/bh-123-b" "0|200|$(pr 12 open mac/bh-123-b)"
run BH-123
[ "$RC" = 0 ] && [ "$OUT" = "#12" ] && [ "$(nprobe)" = 2 ] && ok "X9 #12 after 2 probes" || bad "X9 rc=$RC out=$OUT probes=$(nprobe)"

echo "X10/X11: an unreadable refs answer is unknown (rc 2)"
for c in "75|403|" "75|502|" "0|200|{}" "0|200|not json" "44|404|"; do
  reset; refs "$c"
  run BH-123
  [ "$RC" = 2 ] && [ -z "$OUT" ] && ok "X10/X11 [$c] -> rc 2" || bad "X10/X11 [$c] rc=$RC out=$OUT"
done

echo "X12: a full page of refs is unknown"
reset
big=$(for i in $(seq 1 100); do printf 'mac/bh-123%03d ' "$i"; done)
# shellcheck disable=SC2086
refs "0|200|$(reflist $big)"
run BH-123
[ "$RC" = 2 ] && [ "$(nprobe)" = 0 ] && ok "X12 100 refs -> rc 2" || bad "X12 rc=$RC probes=$(nprobe)"
reset
big=$(for i in $(seq 1 99); do printf 'mac/bh-123%03d ' "$i"; done)
# shellcheck disable=SC2086
refs "0|200|$(reflist $big)"
run BH-123
[ "$RC" = 1 ] && ok "X12 99 refs, none matching -> rc 1" || bad "X12b rc=$RC"

echo "X13: a failed probe on a kept branch is unknown"
reset; refs "0|200|$(reflist mac/bh-123-x)"; fx "example-org:mac/bh-123-x" "75|502|"
run BH-123
[ "$RC" = 2 ] && [ -z "$OUT" ] && ok "X13 rc 2" || bad "X13 rc=$RC out=$OUT"

echo "X14: no mac/ ref: rc 1 after exactly 3 reads, the key lowercased"
reset
run BH-123
[ "$RC" = 1 ] && [ -z "$OUT" ] && [ "$NCALLS" = 3 ] && ok "X14 rc 1, 3 reads" || bad "X14 rc=$RC n=$NCALLS"
grep -qx "REST GET repos/$S/git/matching-refs/heads/mac/bh-123 -F per_page=100" "$T/calls" \
  && ok "X14 the refs path is lowercase" || bad "X14 calls: $(cat "$T/calls")"

echo "X15: the probe names our owner, so another owner's branch never matches"
reset; refs "0|200|$(reflist mac/bh-123-x)"; fx "Other:mac/bh-123-x" "0|200|$(pr 4 open mac/bh-123-x)"
run BH-123
[ "$RC" = 1 ] && grep -q '^PR .*|example-org:mac/bh-123-x|1$' "$T/calls" && ok "X15 rc 1, probe example-org:mac/bh-123-x" \
  || bad "X15 rc=$RC calls=$(cat "$T/calls")"
grep -q "ticket/bh-123-mac" "$T/calls" && bad "X15 an odd head was probed" || ok "X15 ticket/bh-123-mac is never asked"

echo "X16: no gh_rest at all is unknown"
reset
RC=0; ( unset -f gh_rest; open_pr_for_key "$S" BH-123 >/dev/null ) || RC=$?
[ "$RC" = 2 ] && ok "X16 rc 2" || bad "X16 rc=$RC"

echo "open-pr-precheck-mac: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
