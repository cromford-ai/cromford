#!/bin/bash
# tests/parent-close-seen.bh-10303-test.sh — BH-10303 point 2: the in-app lane
# of bin/decompose-parent-close.sh keeps a once-ledger of the parents it closed
# or whose move answered HTTP 409, and does not try them again until the
# parent's board list entry (id, key, own status, child ids, child statuses)
# changes. updatedAt is NOT part of the entry: our own move bumps it.
#
# WHAT THIS PINS. The REAL bin/decompose-parent-close.sh, run as the cron runs
# it, against a fake board behind a fake `curl` in PATH that logs every request
# (method + URL). There is no jobs worker (bin/jobs-client.sh is not installed),
# so the ledger is the file fallback state/parent-close-seen-<project>-<id>.
#
# Cases P1-P9 are the plan's acceptance list (P4 has a 4b: the parent status).
# P6 holds every no-record path: move 500, comment 500, move 200 with no echo,
# child GET 500. Each case uses its own scratch tree and project name.
#
# Run from anywhere: tests/parent-close-seen.bh-10303-test.sh (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

command -v jq >/dev/null 2>&1 || { echo "parent-close-seen: jq is required"; exit 1; }

# ── the fake board, shared by every case (it reads its state from $STUBDIR) ──
mkdir -p "$T/fakebin"
cat > "$T/fakebin/curl" <<'SH'
#!/bin/bash
OUT=""; METHOD=GET; URL=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) OUT="$2"; shift ;;
    -X) METHOD="$2"; shift ;;
    -H|-m|-w|--data-binary|--connect-timeout) shift ;;
    http*) URL="$1" ;;
    *) ;;
  esac
  shift
done
printf '%s %s\n' "$METHOD" "$URL" >> "$STUBDIR/REQ.log"
w() { if [ -n "$OUT" ]; then printf '%s' "$1" > "$OUT"; else printf '%s' "$1"; fi; }
CODE=200
case "$METHOD $URL" in
  "POST "*/move)
    id="${URL%/move}"; id="${id##*/}"
    [ -r "$STUBDIR/move-$id.code" ] && CODE=$(cat "$STUBDIR/move-$id.code")
    if [ -r "$STUBDIR/move-$id.json" ]; then w "$(cat "$STUBDIR/move-$id.json")"
    else w "{\"id\":$id,\"status\":\"done\"}"; fi ;;
  "POST "*/comments)
    id="${URL%/comments}"; id="${id##*/}"
    [ -r "$STUBDIR/comment-$id.code" ] && CODE=$(cat "$STUBDIR/comment-$id.code")
    w '{"id":1}' ;;
  "GET "*/boards)           w '[{"id":"b1","name":"Product Board"}]' ;;
  "GET "*/boards/*/tickets) w "$(cat "$STUBDIR/LIST.json")" ;;
  "GET "*/tickets/*)
    id="${URL##*/}"
    [ -r "$STUBDIR/rec-$id.code" ] && CODE=$(cat "$STUBDIR/rec-$id.code")
    w "$(cat "$STUBDIR/rec-$id.json" 2>/dev/null || printf '{}')" ;;
  *) CODE=404; w '{}' ;;
esac
printf '%s' "$CODE"
SH
printf '#!/bin/bash\nexit 1\n' > "$T/fakebin/gh"
chmod +x "$T/fakebin/curl" "$T/fakebin/gh"
export PATH="$T/fakebin:$PATH" REVDEP_WAKE=1
unset GH_ISSUES_REPO PARENT_CLOSE_MAX PARENT_CLOSE_COOLDOWN_S PARENT_CLOSE_SEEN JOBS_URL 2>/dev/null || true

# setup <case> <project> -> sets C (case dir), H (its harness), P (project)
# Parents: A=2001 (children 2011, 2012), B=2002 (child 2021), C=2003 (child
# 2031). All children done in the list and in their own records. Each case
# picks the parents it lists with `list`.
setup() {
  C="$T/$1"; H="$C/h"; P="$2"
  mkdir -p "$H/env" "$H/logs" "$H/state" "$H/flags"
  scratch_install_closure bin/decompose-parent-close.sh "$H" >/dev/null || bad "$1: closure install"
  scratch_install_closure bin/internal-token-for.sh "$H" >/dev/null || bad "$1: closure install"
  scratch_install_closure bin/fleet-conf.sh "$H" >/dev/null || bad "$1: closure install"
  chmod +x "$H/bin/"*.sh
  printf '%s  example-org/%s  https://x.test  /api/board  3  local\n' "$P" "$P" > "$H/fleet.conf"
  : > "$H/env/global.env"
  printf 'X_API_BASE=https://x.test\nX_INTERNAL_API_TOKEN=tok-fixture-1\n' > "$H/env/$P.env"
  : > "$C/REQ.log"
  local id
  for id in 2011 2012 2021 2022 2031; do
    jq -n --argjson i "$id" '{id:$i, key:("PC-" + ($i|tostring)), status:"done", title:"part", comments:[]}' \
      > "$C/rec-$id.json"
  done
  for id in 2001 2002 2003; do
    jq -n --argjson i "$id" '{id:$i, key:("PA-" + ($i|tostring)), status:"in_progress", title:"master", comments:[]}' \
      > "$C/rec-$id.json"
  done
}

# list <parent ids...> -> LIST.json with those parents (plus their children)
list() {
  jq -n --arg ids "$*" '
    def kid($i): {id:$i, key:("PC-" + ($i|tostring)), status:"done"};
    def par($i; $ks): {id:$i, key:("PA-" + ($i|tostring)), status:"in_progress",
                       updatedAt:"2026-11-27T00:00:00Z", children:[$ks[] | kid(.)]};
    {tickets: [ ( ($ids | split(" ") | .[] | tonumber) as $p
                  | if $p == 2001 then par(2001; [2011, 2012])
                    elif $p == 2002 then par(2002; [2021])
                    else par(2003; [2031]) end ),
                ( [2011, 2012, 2021, 2031][] | {id:., key:("PC-" + tostring), status:"done", children:[]} ) ]}' \
    > "$C/LIST.json"
}

# edit <jq filter> -> rewrite LIST.json
edit() { jq "$1" "$C/LIST.json" > "$C/LIST.tmp" && mv "$C/LIST.tmp" "$C/LIST.json"; }

tick() { # tick [flags...] -> one run of the production entry point; stdout in $C/out
  : > "$C/REQ.log"
  STUBDIR="$C" HARNESS="$H" FLEET_CONF="$H/fleet.conf" \
    "$H/bin/decompose-parent-close.sh" "$P" "$@" > "$C/out" 2> "$C/err"
}
reqs()  { grep -c "/tickets/$1\(/\|$\)" "$C/REQ.log"; }                 # requests that name ticket <id>
posts() { grep -c "^POST .*/tickets/$1/$2\$" "$C/REQ.log"; }            # POSTs of <kind> on <id>
seenf() { printf '%s' "$H/state/parent-close-seen-$P-$1"; }
seen()  { cat "$(seenf "$1")" 2>/dev/null; }
held()  { grep -c "PARENT_CLOSE_HELD PA-$1 " "$H/logs/$P.log" 2>/dev/null; }

# ---------------------------------------------------------------------------
# P1. tick 1 closes A (move echoes done): the seen file holds the row hash
# ---------------------------------------------------------------------------
setup p1 p1-os; list 2001
tick; RC=$?
[ "$RC" = 0 ] && ok || bad "P1: rc must be 0 (got $RC)"
[ "$(cat "$C/out")" = PA-2001 ] && ok || bad "P1: A must close on tick 1 (out='$(cat "$C/out")' req=$(cat "$C/REQ.log"))"
seen 2001 | grep -qxE '[0-9a-f]{64}' && ok || bad "P1: the seen file must hold a sha256 (got '$(seen 2001)')"

# ---------------------------------------------------------------------------
# P2. tick 2, list unchanged: 0 requests for A
# ---------------------------------------------------------------------------
tick
[ "$(reqs 2001)" = 0 ] && ok || bad "P2: a closed parent must cost 0 requests on tick 2 (got: $(cat "$C/REQ.log"))"
[ "$(grep -c '^POST' "$C/REQ.log")" = 0 ] && ok || bad "P2: no POST at all on tick 2"
[ -s "$C/out" ] && bad "P2: nothing closed on tick 2 (out='$(cat "$C/out")')" || ok

# ---------------------------------------------------------------------------
# P3. B's move answers 409: one HELD line; tick 2: 0 requests for B
# ---------------------------------------------------------------------------
setup p3 p3-os; list 2002
echo 409 > "$C/move-2002.code"
tick
[ "$(posts 2002 move)" = 1 ] && ok || bad "P3: tick 1 makes the move (got $(posts 2002 move))"
[ "$(held 2002)" = 1 ] && ok || bad "P3: one PARENT_CLOSE_HELD line after the 409: $(cat "$H/logs/$P.log" 2>/dev/null)"
grep -q 'PARENT_CLOSE_HELD PA-2002 (move answered 409; held until its board entry changes)' "$H/logs/$P.log" 2>/dev/null \
  && ok || bad "P3: the HELD line text: $(cat "$H/logs/$P.log" 2>/dev/null)"
seen 2002 | grep -qxE '[0-9a-f]{64}' && ok || bad "P3: a 409 is recorded (got '$(seen 2002)')"
tick
[ "$(reqs 2002)" = 0 ] && ok || bad "P3: a held parent costs 0 requests on tick 2 (got: $(cat "$C/REQ.log"))"
[ "$(held 2002)" = 1 ] && ok || bad "P3: the HELD line is written once, not per tick (got $(held 2002))"

# ---------------------------------------------------------------------------
# P4. B's entry changes (a child is added): tick 3 makes exactly 1 move POST
# ---------------------------------------------------------------------------
edit '.tickets |= map(if .id == 2002 then .children += [{id:2022, key:"PC-2022", status:"done"}] else . end)'
tick
[ "$(posts 2002 move)" = 1 ] && ok || bad "P4: a changed entry is tried once (moves=$(posts 2002 move): $(cat "$C/REQ.log"))"
tick
[ "$(reqs 2002)" = 0 ] && ok || bad "P4: …and held again after its second 409 (got: $(cat "$C/REQ.log"))"
# P4b. the parent's own status changes in the list: tried again
edit '.tickets |= map(if .id == 2002 then .status = "todo" else . end)'
tick
[ "$(posts 2002 move)" = 1 ] && ok || bad "P4b: a changed parent status is tried once (moves=$(posts 2002 move))"

# ---------------------------------------------------------------------------
# P5. only updatedAt of A changes: still 0 requests
# ---------------------------------------------------------------------------
setup p5 p5-os; list 2001
tick
[ "$(cat "$C/out")" = PA-2001 ] && ok || bad "P5: A closes on tick 1"
edit '.tickets |= map(if .id == 2001 then .updatedAt = "2026-11-27T00:10:00Z" else . end)'
tick
[ "$(reqs 2001)" = 0 ] && ok || bad "P5: an updatedAt-only change must not re-try (got: $(cat "$C/REQ.log"))"

# ---------------------------------------------------------------------------
# P6. no record on a failed write or read; the next tick retries
# ---------------------------------------------------------------------------
setup p6a p6a-os; list 2001
echo 500 > "$C/move-2001.code"
tick
[ -e "$(seenf 2001)" ] && bad "P6a: a move 500 must not be recorded" || ok
tick
[ "$(posts 2001 move)" = 1 ] && ok || bad "P6a: a move 500 is retried next tick (moves=$(posts 2001 move))"

setup p6b p6b-os; list 2001
echo 500 > "$C/comment-2001.code"
tick
[ "$(posts 2001 move)" = 0 ] && ok || bad "P6b: no move after a failed comment"
[ -e "$(seenf 2001)" ] && bad "P6b: a comment 500 must not be recorded" || ok
tick
[ "$(posts 2001 comments)" = 1 ] && ok || bad "P6b: a comment 500 is retried next tick"

setup p6c p6c-os; list 2001
printf '{"ok":true}' > "$C/move-2001.json"
tick
[ "$(posts 2001 move)" = 1 ] && ok || bad "P6c: the move is attempted"
[ -e "$(seenf 2001)" ] && bad "P6c: a move 200 with no echo must not be recorded" || ok
tick
[ "$(posts 2001 move)" = 1 ] && ok || bad "P6c: …and is retried next tick"

setup p6d p6d-os; list 2001
echo 500 > "$C/rec-2012.code"
tick
[ "$(grep -c '^POST' "$C/REQ.log")" = 0 ] && ok || bad "P6d: no write when a child record 500s"
[ -e "$(seenf 2001)" ] && bad "P6d: a child GET 500 must not be recorded" || ok
rm -f "$C/rec-2012.code"
tick
[ "$(cat "$C/out")" = PA-2001 ] && ok || bad "P6d: the next tick retries and closes (out='$(cat "$C/out")')"

# ---------------------------------------------------------------------------
# P7. PARENT_CLOSE_SEEN=0: tick 2 repeats today's requests for A and B
# ---------------------------------------------------------------------------
setup p7 p7-os; list 2001 2002
echo 409 > "$C/move-2002.code"
export PARENT_CLOSE_SEEN=0
tick
N1A=$(reqs 2001); N1B=$(reqs 2002)
tick
[ "$N1A" -gt 0 ] && [ "$(reqs 2001)" = "$N1A" ] && ok || bad "P7: off = A tried again ($N1A then $(reqs 2001))"
[ "$N1B" -gt 0 ] && [ "$(reqs 2002)" = "$N1B" ] && ok || bad "P7: off = B tried again ($N1B then $(reqs 2002))"
[ -e "$(seenf 2001)" ] || [ -e "$(seenf 2002)" ] && bad "P7: off = no seen record written" || ok
[ "$(held 2002)" = 0 ] && ok || bad "P7: off = no HELD line"
unset PARENT_CLOSE_SEEN

# ---------------------------------------------------------------------------
# P8. a held parent does not count against PARENT_CLOSE_MAX=1
# ---------------------------------------------------------------------------
setup p8 p8-os; list 2001 2003
export PARENT_CLOSE_MAX=1
tick
[ "$(cat "$C/out")" = PA-2001 ] && [ "$(reqs 2003)" = 0 ] && ok \
  || bad "P8: tick 1 spends the cap on A only (out='$(cat "$C/out")' C reqs=$(reqs 2003))"
tick
[ "$(reqs 2001)" = 0 ] && ok || bad "P8: A is held on tick 2"
[ "$(cat "$C/out")" = PA-2003 ] && ok || bad "P8: C behind A is examined and closed on tick 2 (out='$(cat "$C/out")')"
unset PARENT_CLOSE_MAX

# ---------------------------------------------------------------------------
# P9. --dry-run writes no seen record
# ---------------------------------------------------------------------------
setup p9 p9-os; list 2001 2002
tick --dry-run
[ "$(grep -c '^POST' "$C/REQ.log")" = 0 ] && ok || bad "P9: --dry-run sends no POST"
[ "$(grep -c '^DRYRUN POST' "$C/err")" -ge 2 ] && ok || bad "P9: --dry-run still names its calls: $(cat "$C/err")"
ls "$H/state"/parent-close-seen-* >/dev/null 2>&1 && bad "P9: --dry-run must write no seen record" || ok

echo "parent-close-seen: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
