#!/bin/bash
# tests/mc-page-grace.bh-9448-test.sh — the conductor's critical page rules
# (BH-9448): the grace table of auto-resolving reasons (settings row
# mc.page_grace), the resolver summary a review-block page carries, and
# the repeat cap per PR, state and reason word (settings row mc.page_repeat_h).
#
# DRIVEN, NOT GREPPED. Every case calls mc_budget_check itself, the one
# function bin/merge-conductor.sh calls for every row each tick, on a scratch
# harness (tests/lib/fixture-harness.sh fx_mc_harness). There is no
# bin/lane-alert.sh in the scratch tree, so mc_alert writes the page to
# $T/h/logs/ALERTS.log and nothing reaches Telegram, GitHub or a model.
# mc_now is pinned per case (NOWV) so "59 minutes later" is a value, not a wait.
# setting_get is a shell stub: rc 2 (no row) unless a case sets STUB_<row>.
# Run from anywhere: tests/mc-page-grace.bh-9448-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$(dirname "$0")/lib/verdict-fixture.sh" || exit 1
vpf_export || exit 1
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
. "$DIR/tests/lib/fixture-harness.sh" || exit 1
export HARNESS="$T/h"; fx_mc_harness "$DIR" "$T" || exit 1
[ -f "$DIR/bin/lib/mc/log.sh" ] || exit 1   # impact: bin/lib/mc/log.sh holds mc_budget_check and the grace table
SEED="$DIR/worker/jobs/schema.d/202612101720-bh-9448-critical-page-settings.sql"
# shellcheck source=/dev/null
. "$T/h/bin/lib/merge-conductor-lib.sh"; mc_init
printf '#!/bin/bash\nexit 0\n' > "$T/h/bin/beat.sh"; chmod +x "$T/h/bin/beat.sh"
rm -f "$T/h/bin/lane-alert.sh"
H1=aaaaaaaa1111
NOWV=1900000000
mc_now() { printf '%s' "$NOWV"; }
STUB_GRACE=""; STUB_REPEAT=""
setting_get() {
  case "${1:-}" in
    mc.page_grace)    [ -n "$STUB_GRACE" ]  && { printf '%s' "$STUB_GRACE"; return 0; } ;;
    mc.page_repeat_h) [ -n "$STUB_REPEAT" ] && { printf '%s' "$STUB_REPEAT"; return 0; } ;;
  esac
  return 2
}
fresh() { unset MC_PAGE_GRACE_JSON_CACHE; STUB_GRACE=""; STUB_REPEAT=""; }
pages() { local n; n=$(grep -c -F "conductor: $1 BLOCKED_HUMAN" "$T/h/logs/ALERTS.log" 2>/dev/null); printf '%s' "${n:-0}"; }
logs()  { local n; n=$(grep -c -F "$1" "$MC_LOG" 2>/dev/null); printf '%s' "${n:-0}"; }
# bc <key> <since> <reason> — one tick's budget check for a BLOCKED_HUMAN row
bc() {
  local key="$1" since="$2" why="$3" row
  row=$(mc_row_get "$key")
  if [ -z "$row" ] || [ "$(cut -f3 <<<"$row")" != "$since" ] || [ "$(cut -f7 <<<"$row")" != "$why" ]; then
    mc_row_put "$key" BLOCKED_HUMAN "$since" $H1 $H1 - "$why" "https://github.com/example-org/${key#example-org/}"
  fi
  mc_budget_check "$key" BLOCKED_HUMAN "$since" "https://github.com/example-org/x/pull/${key##*#}" "$why"
}
touch "$T/h/flags/merge-conductor-actions"
HF="hotfix-migration-hold: the stage held (flagged, quiet window, or no apply path); a human reads the proof comment"

# G1 hotfix-migration-hold at 0m: no page, one auto-resolving line naming the owner
fresh; S=$NOWV
bc example-org/hf#1 "$S" "$HF"
[ "$(pages example-org/hf#1)" = 0 ] && ok || bad "G1 hotfix-migration-hold at 0m must not page (got $(pages example-org/hf#1))"
[ "$(logs 'example-org/hf#1 0m in BLOCKED_HUMAN (hotfix-migration-hold) — auto-resolving, not paged (owner merge-conductor)')" = 1 ] \
  && ok || bad "G1 the conductor log must say auto-resolving with the owner lane: $(grep 'hf#1' "$MC_LOG")"
# G2 the same hold 59m later: still no page, still exactly one log line
NOWV=$((S + 59*60)); bc example-org/hf#1 "$S" "$HF"
[ "$(pages example-org/hf#1)" = 0 ] && ok || bad "G2 hotfix-migration-hold at 59m must not page"
[ "$(logs 'example-org/hf#1' )" = 1 ] && ok || bad "G2 the auto-resolving line must log once per hold (got $(logs 'example-org/hf#1'))"
# G3 61m: the window ran out, it pages once
NOWV=$((S + 61*60)); bc example-org/hf#1 "$S" "$HF"
[ "$(pages example-org/hf#1)" = 1 ] && ok || bad "G3 hotfix-migration-hold at 61m must page once (got $(pages example-org/hf#1))"
NOWV=$((S + 62*60)); bc example-org/hf#1 "$S" "$HF"
[ "$(pages example-org/hf#1)" = 1 ] && ok || bad "G3 the page past the window is sent once, not every tick"

# G4 review-block at 23h: no page. Since BH-9260 (main, 2026-11-23)
# mc_resolver_owns answers review-block*, and that check runs BEFORE the grace
# table (plan: "the check stays AFTER mc_resolver_owns"), so the row is handed
# to bin/blocked-resolver.sh, like head-not-reapproved. Its grace row is kept
# (the ticket lists it) but is not reached while the resolver owns the reason.
fresh; NOWV=1900100000; S=$((NOWV - 23*3600))
bc example-org/rb#4 "$S" "review-block"
[ "$(pages example-org/rb#4)" = 0 ] && ok || bad "G4 review-block at 23h must not page"
[ "$(logs 'example-org/rb#4 1380m in BLOCKED_AGENT (review-block) — handed to bin/blocked-resolver.sh, not paged')" = 1 ] \
  && ok || bad "G4 review-block must be handed to the resolver (BH-9260): $(grep 'rb#4' "$MC_LOG")"
# near miss: the key matches as a PREFIX, so a longer reason holds too
bc example-org/rb#41 "$NOWV" "hotfix-migration-hold-extra"
[ "$(pages example-org/rb#41)" = 0 ] && ok || bad "G13 hotfix-migration-hold-extra matches the hotfix-migration-hold prefix and must hold"
[ "$(logs 'example-org/rb#41 0m in BLOCKED_HUMAN (hotfix-migration-hold) — auto-resolving')" = 1 ] && ok || bad "G13 the prefix hold must log under the table key: $(grep 'rb#41' "$MC_LOG")"

# G15 the window LENGTH is the row (a knob), and a hold still firing after
# the window pages then: a 600s row holds at 9m and pages at 11m, once.
fresh; NOWV=1900150000; S=$NOWV
STUB_GRACE='{"hotfix-migration-hold":{"grace_s":600,"owner":"merge-conductor"}}'
NOWV=$((S + 9*60)); bc example-org/hk#15 "$S" "$HF"
[ "$(pages example-org/hk#15)" = 0 ] && ok || bad "G15 a 600s row must hold at 9m (got $(pages example-org/hk#15))"
[ "$(logs 'example-org/hk#15 9m in BLOCKED_HUMAN (hotfix-migration-hold) — auto-resolving, not paged (owner merge-conductor)')" = 1 ] \
  && ok || bad "G15 the hold must log once: $(grep 'hk#15' "$MC_LOG")"
NOWV=$((S + 11*60)); bc example-org/hk#15 "$S" "$HF"
[ "$(pages example-org/hk#15)" = 1 ] && ok || bad "G15 a hold still firing past a 600s row must page at 11m (got $(pages example-org/hk#15))"
NOWV=$((S + 12*60)); bc example-org/hk#15 "$S" "$HF"
[ "$(pages example-org/hk#15)" = 1 ] && ok || bad "G15 the page past the window is sent once"

# G5 a reason not in the table pages at once, as today; so does a reason SHORTER than a key
fresh; NOWV=1900200000; S=$NOWV
bc example-org/tg#5 "$S" "tightened"
[ "$(pages example-org/tg#5)" = 1 ] && ok || bad "G5 tightened (not in the table) must page at 0m"
bc example-org/tg#51 "$S" "hotfix-migration"
[ "$(pages example-org/tg#51)" = 1 ] && ok || bad "G13 hotfix-migration is shorter than the key and must page at 0m"

# G6 the table is READ: a row with grace 0 pages at 0m
fresh; NOWV=1900300000; S=$NOWV
STUB_GRACE='{"hotfix-migration-hold":{"grace_s":0,"owner":"x"}}'
bc example-org/hf#6 "$S" "$HF"
[ "$(pages example-org/hf#6)" = 1 ] && ok || bad "G6 a fixture row with grace_s 0 must page at 0m (the row, not the fallback)"
# an unparseable row falls back to the code table (holds) and says so once
fresh; STUB_GRACE='{not json'
bc example-org/hf#61 "$S" "$HF"
[ "$(pages example-org/hf#61)" = 0 ] && ok || bad "G6 an unparseable mc.page_grace row must fall back to the code table"
[ "$(logs 'mc.page_grace row is not valid JSON')" = 1 ] && ok || bad "G6 the unparseable row must be one conductor log line"
# a non-numeric grace ignores that row (fail toward paging)
fresh; STUB_GRACE='{"hotfix-migration-hold":{"grace_s":"soon","owner":"x"}}'
bc example-org/hf#62 "$S" "$HF"
[ "$(pages example-org/hf#62)" = 1 ] && ok || bad "G13 a non-numeric grace_s must page (the row is ignored)"

# G7 review-block past 24h: still the resolver's (BH-9260), so no conductor
# page. The resolver summary a review-block page would carry is read by
# mc_resolver_summary; G7-G8 drive it directly with the same records.
fresh; NOWV=1900400000; S=$((NOWV - 24*3600 - 60))
mkdir -p "$T/h/state/blocked-resolver/tp"
jq -nc '{project:"tp",rkey:"example-org-tp-9",rebuilds:1,fixrounds:2,outcome:"",
  attempts:[{at:"2026-11-10T01:00:00Z",action:"rebuild"},{at:"2026-11-10T09:30:00Z",action:"fix-round"}]}' \
  > "$T/h/state/blocked-resolver/tp/example-org-tp-9.json"
bc example-org/tp#9 "$S" "review-block"
[ "$(pages example-org/tp#9)" = 0 ] && ok || bad "G7 a resolver-owned review-block must not be paged by the conductor (BH-9260)"
[ "$(mc_resolver_summary example-org/tp#9 https://github.com/example-org/x/pull/9)" = "2 fix rounds, 1 rebuilds, last: fix-round open 2026-11-10T09:30:00Z" ] \
  && ok || bad "G7 the resolver summary must read the PR record: $(mc_resolver_summary example-org/tp#9 https://github.com/example-org/x/pull/9)"
# G8 no record: the summary says so
[ "$(mc_resolver_summary example-org/tq#8 https://github.com/example-org/x/pull/8)" = "no rung recorded for this PR" ] \
  && ok || bad "G8 with no resolver record the summary must say no rung recorded"
# G7b-d A factory PR has a ticket key, so bin/blocked-resolver.sh saves its
# record under br_cap_key: <project>/<project>-<TKEY>.json, not the PR key.
# G7c the key comes from the build record that opened the PR (ticket-meta.json)
mkdir -p "$T/h/state/blocked-resolver/tr" "$T/h/builds/tr-TR-7-202611110000"
printf 'PR_CREATED https://github.com/example-org/x/pull/7\n' > "$T/h/builds/tr-TR-7-202611110000/RESULT"
printf '{"key":"TR-7"}' > "$T/h/builds/tr-TR-7-202611110000/ticket-meta.json"
jq -nc '{project:"tr",rkey:"tr-TR-7",rebuilds:0,fixrounds:1,outcome:"",attempts:[{at:"2026-11-10T05:00:00Z",action:"fix-round"}]}' \
  > "$T/h/state/blocked-resolver/tr/tr-TR-7.json"
[ "$(mc_resolver_summary example-org/tr#7 https://github.com/example-org/x/pull/7)" = "1 fix rounds, 0 rebuilds, last: fix-round open 2026-11-10T05:00:00Z" ] \
  && ok || bad "G7c a ticket-keyed record (build record) must be read: $(mc_resolver_summary example-org/tr#7 https://github.com/example-org/x/pull/7)"
# G7b the key comes from the resolver's ticket-key cache <rkey>.tkey
mkdir -p "$T/h/state/blocked-resolver/tc"
printf 'TC-6\n' > "$T/h/state/blocked-resolver/tc/example-org-tc-6.tkey"
jq -nc '{project:"tc",rkey:"tc-TC-6",rebuilds:2,fixrounds:0,outcome:"",attempts:[{at:"2026-11-10T06:00:00Z",action:"rebuild"}]}' \
  > "$T/h/state/blocked-resolver/tc/tc-TC-6.json"
[ "$(mc_resolver_summary example-org/tc#6 https://github.com/example-org/x/pull/6)" = "0 fix rounds, 2 rebuilds, last: rebuild open 2026-11-10T06:00:00Z" ] \
  && ok || bad "G7b a ticket-keyed record (.tkey cache) must be read: $(mc_resolver_summary example-org/tc#6 https://github.com/example-org/x/pull/6)"
# G7d no key at hand: the record whose last counted rung ran on this PR's url
mkdir -p "$T/h/state/blocked-resolver/td"
jq -nc '{project:"td",rkey:"td-TD-5",rebuilds:1,fixrounds:3,outcome:"",rung_pr:"https://github.com/example-org/x/pull/5",
  attempts:[{at:"2026-11-10T07:00:00Z",action:"fix-round"}]}' > "$T/h/state/blocked-resolver/td/td-TD-5.json"
[ "$(mc_resolver_summary example-org/td#5 https://github.com/example-org/x/pull/5)" = "3 fix rounds, 1 rebuilds, last: fix-round open 2026-11-10T07:00:00Z" ] \
  && ok || bad "G7d a ticket-keyed record (rung_pr) must be read: $(mc_resolver_summary example-org/td#5 https://github.com/example-org/x/pull/5)"

# G9 repeat cap: same PR, state and reason word, two entries 2h apart -> one page
fresh; NOWV=1900500000; S1=$NOWV
bc example-org/rc#9 "$S1" "red-ci-unowned (run 1)"
NOWV=$((S1 + 7200)); S2=$NOWV
bc example-org/rc#9 "$S2" "red-ci-unowned (run 2)"
[ "$(pages example-org/rc#9)" = 1 ] && ok || bad "G9 a repeat page inside mc.page_repeat_h must be suppressed (got $(pages example-org/rc#9))"
[ "$(logs 'example-org/rc#9 0m in BLOCKED_HUMAN (red-ci-unowned) — repeat page suppressed (last page 2h ago, cap 24h)')" = 1 ] \
  && ok || bad "G9 the suppressed repeat must be one conductor log line: $(grep 'rc#9' "$MC_LOG")"
# The ledger has its own first segment under state/ (classed box-local in
# catalog/state-paths.d/9448-mc-page-repeat.json), not a merge-conductor subdir.
[ -s "$T/h/state/mc-page-repeat/example-org_rc_9" ] && ok || bad "G9 the page-repeat ledger must exist after the page (state/mc-page-repeat/)"
[ ! -e "$T/h/state/merge-conductor/page-repeat" ] && ok || bad "G9 the ledger must not be written under state/merge-conductor/ (no state-paths class covers it)"
# a different PR in the same state and reason still pages
bc example-org/rc#90 "$S2" "red-ci-unowned (run 2)"
[ "$(pages example-org/rc#90)" = 1 ] && ok || bad "G9 a different PR must still page"
# 25h later the cap has run out
NOWV=$((S1 + 25*3600)); S3=$NOWV
bc example-org/rc#9 "$S3" "red-ci-unowned (run 3)"
[ "$(pages example-org/rc#9)" = 2 ] && ok || bad "G9 past mc.page_repeat_h the same page is sent again"

# G10 a row of 1 hour: two entries 2h apart -> two pages
fresh; STUB_REPEAT=1; NOWV=1900700000; S1=$NOWV
bc example-org/rc#10 "$S1" "red-ci-unowned"
NOWV=$((S1 + 7200))
bc example-org/rc#10 "$NOWV" "red-ci-unowned"
[ "$(pages example-org/rc#10)" = 2 ] && ok || bad "G10 with mc.page_repeat_h=1 a page 2h later must be sent (got $(pages example-org/rc#10))"

# G11 a different reason word on the same PR inside 24h pages
fresh; NOWV=1900800000; S1=$NOWV
bc example-org/rc#11 "$S1" "red-ci-unowned"
NOWV=$((S1 + 3600))
bc example-org/rc#11 "$NOWV" "tightened"
[ "$(pages example-org/rc#11)" = 2 ] && ok || bad "G11 a different reason word must page (got $(pages example-org/rc#11))"

# G12 the seeded mc.page_grace value parses and holds hotfix-migration-hold for 3600s
fresh
SEEDV=$(sed -n "s/^.*('mc\.page_grace','\([^']*\)'.*$/\1/p" "$SEED" 2>/dev/null)
[ -n "$SEEDV" ] && jq -e . <<<"$SEEDV" >/dev/null 2>&1 && ok || bad "G12 the seed row mc.page_grace must be valid JSON (got: $SEEDV)"
STUB_GRACE="$SEEDV"
R=$(mc_page_grace_row "$HF")
[ -n "$SEEDV" ] && [ "$(cut -f1 <<<"$R")" = 3600 ] && [ "$(cut -f3 <<<"$R")" = hotfix-migration-hold ] && ok || bad "G12 the seed row must give hotfix-migration-hold 3600s (got: $R)"
[ -n "$SEEDV" ] && [ "$(cut -f1 <<<"$(mc_page_grace_row review-block)")" = 86400 ] && ok || bad "G12 the seed row must give review-block 86400s"
[ "$(mc_page_grace_row tightened; echo "rc=$?")" = "rc=1" ] && ok || bad "G12 a reason not in the table answers rc 1"

# G14 a BH-3630 claimed park pages under its own claim ledger, not the cap:
# an unclaimed page stamps the cap ledger, then the same PR, state and reason
# word parks again 1h later under a resolver claim, and its first page still goes.
fresh; NOWV=1900900000; S1=$NOWV
bc example-org/cl#14 "$S1" "tightened"
[ "$(pages example-org/cl#14)" = 1 ] && ok || bad "G14 the unclaimed park pages once (got $(pages example-org/cl#14))"
NOWV=$((S1 + 3600))
mc_resolver_claim example-org/cl#14 $H1 tightened
bc example-org/cl#14 "$NOWV" "tightened"
[ "$(pages example-org/cl#14)" = 2 ] && ok || bad "G14 a claimed park's first page is exempt from the repeat cap (got $(pages example-org/cl#14))"
[ "$(logs 'example-org/cl#14 0m in BLOCKED_HUMAN (tightened) — repeat page suppressed')" = 0 ] && ok || bad "G14 a claimed park must not log a suppressed repeat"

echo "mc-page-grace: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
