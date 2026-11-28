#!/bin/bash
# tests/unblock-owed-rules.bh-10236-test.sh — BH-10236: every open fleet PR
# outside the queue is read from live GitHub state on each unblock tick, and
# the one step it owes is named and dispatched.
#
# bin/lib/unblock/collectors/owed.sh prints one pr-owed record per PR that owes
# a step; the shipped rules U15-CR, U15-CONFLICT, U15-BEHIND and U15-RED
# (catalog/unblock-rules.d) turn it into one decision per (PR, head, rule).
# Every case runs the production pipe `ub_collect_owed | ub_rules_eval`
# against the SHIPPED rule files. The only stub is gh_rest (a shell function
# that answers from the case fixture and logs each call) and pr_attempt_count.
# The fixture is the project-3 list of 2026-11-26.
#
#   S1-S16  ub_owed_state (pure), one row per rule and per rule order
#   C1  #1750 red, 5 commits behind main, took main 0 times: U15-BEHIND,
#       update_branch, no brief, 0 model calls
#   C2  #1735 conflicts with main: U15-CONFLICT, fix_round, the brief says
#       merge and never force
#   C3  #1696 CHANGES_REQUESTED on its head by a member: U15-CR, fix_round,
#       the brief carries the review text and its id
#   C4  #1685 red and level with main: U15-RED, fix_round, the brief names the
#       failing checks
#   C5  #1718 green, clean, label dequeued: a record, no act rule (U12 card)
#   C6  no record: #1522 green and clean; #1717 with a hold label; #1719 whose
#       CHANGES_REQUESTED is on an older head; #1800 queued; #1801 draft;
#       #1802 a person's branch (not a fleet PR); a review by a non-member
#   C7  one decision per (PR, head, rule): a second run makes the same keys;
#       a new head makes a new key
#   C8  the 3rd return: fix rounds at the limit -> no act, one escalation;
#       fix rounds unread -> no act
#   C9  #1750 took main 3 times and is red and behind again: U15-RED, not a
#       4th merge
#   C10 an unread check-runs answer: one queue-unreadable record that names
#       the PR, no act; an unread open list: one record
#   C11 every call is a GET; UNBLOCK_OWED_PR_MAX=2 reads 2 PRs
#   C12 the 2 knobs and the 4 rules are registered and load
#
# MUTATIONS this suite must catch (each makes at least one case red):
#   M1 answer `red` before `behind-red`                    -> S8, C1
#   M2 read a CHANGES_REQUESTED on an older head as owed   -> S5, C6
#   M3 ignore the hold label                               -> S1, C6
#   M4 drop the fixrounds bound from a rule                -> C8
#   M5 key a decision without the head                     -> C7
#   M6 read a queued PR or a person's PR                   -> C6
#   M7 drop a PR whose checks were not read                -> C10
#   M8 ignore UNBLOCK_OWED_UPDATE_MAX                      -> S9, C9
# No clock and no network. Each case has its own fixture dir.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/unblock-owed-rules.bh-10236-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: expected '$3', got '$2'"; fi; }
command -v jq >/dev/null || { echo "FAIL: jq missing"; exit 1; }
unset UNBLOCK_OWED_PR_MAX UNBLOCK_OWED_UPDATE_MAX UNBLOCK_FIXROUND_MAX UNBLOCK_BRIEF_MAX_CHARS

COL="$DIR/bin/lib/unblock/collectors/owed.sh"
RULES="$DIR/catalog/unblock-rules.d"
[ -r "$COL" ] || { echo "FAIL: $COL is missing"; exit 1; }
export HARNESS="$T/h"; mkdir -p "$HARNESS"
# shellcheck source=/dev/null
. "$COL" || { echo "FAIL: the collector did not source"; exit 1; }
# shellcheck source=/dev/null
. "$DIR/bin/lib/unblock/rules.sh" || { echo "FAIL: bin/lib/unblock/rules.sh did not source"; exit 1; }
SLUG=example-org/project-3

# ============================================================================
# S — ub_owed_state
# ============================================================================
st() { # st <labels-json> <cr_on_head> <mergeable> <checks> <behind> <updates>
  jq -nc --argjson l "$1" --argjson cr "$2" --argjson m "$3" --argjson c "$4" --argjson b "$5" --argjson u "$6" \
    '{labels: $l, cr_on_head: $cr, mergeable_state: $m, checks: $c, behind_by: $b, updates: $u, update_max: 3}' | ub_owed_state
}
eq "S1 a hold label: a person owns it"          "$(st '["hold"]' true '"dirty"' '"red"' 5 0)" ""
eq "S2 human-required"                          "$(st '["human-required"]' false '"dirty"' '"red"' 5 0)" ""
eq "S3 changes requested on this head"          "$(st '[]' true '"clean"' '"green"' 0 0)" changes-requested
eq "S4 changes requested beats a conflict"      "$(st '[]' true '"dirty"' '"red"' 5 0)" changes-requested
eq "S5 no review on this head, clean and green" "$(st '[]' false '"clean"' '"green"' 0 0)" ""
eq "S6 a conflict"                              "$(st '[]' false '"dirty"' '"green"' 9 0)" conflict
eq "S7 a conflict beats a red check"            "$(st '[]' false '"dirty"' '"red"' 9 0)" conflict
eq "S8 red and behind"                          "$(st '[]' false '"blocked"' '"red"' 5 0)" behind-red
eq "S9 red and behind, took main 3 times"       "$(st '[]' false '"blocked"' '"red"' 5 3)" red
eq "S10 red and level with main"                "$(st '[]' false '"unstable"' '"red"' 0 0)" red
eq "S11 checks still running"                   "$(st '[]' false '"blocked"' '"running"' 5 0)" ""
eq "S12 dequeued, green and clean"              "$(st '["dequeued"]' false '"clean"' '"green"' 0 0)" stale-queue-label
eq "S13 the pause label left on a green PR"     "$(st '["merge-queue-paused"]' false '"clean"' '"green"' 0 0)" stale-queue-label
eq "S14 dequeued and red: the red check first"  "$(st '["dequeued"]' false '"blocked"' '"red"' 0 0)" red
eq "S15 reviews unread: nothing on a guess"     "$(st '[]' null '"dirty"' '"red"' 5 0)" ""
eq "S16 red, the compare unread"                "$(st '[]' false '"blocked"' '"red"' null 0)" ""

# ============================================================================
# The fixture: one dir per case; fx <n> <what> writes one answer.
# ============================================================================
H() { printf '%s%036d' "${HPFX:-0000}" "$1"; }   # a head sha that carries the PR number
newfx() { FX="$T/fx.$1"; rm -rf "$T/fx.$1"; mkdir -p "$FX"; : > "$FX/calls.txt"; echo '[]' > "$FX/open.json"; : > "$FX/fixrounds.txt"; }
pr() { # pr <n> <branch> <user-type> <labels-csv> [draft]
  local l; l=$(jq -Rc 'split(",") | map(select(. != "") | {name: .})' <<<"$4")
  jq -c --argjson n "$1" --arg ref "$2" --arg ut "$3" --argjson l "$l" --arg h "$(H "$1")" --argjson d "${5:-false}" \
    '. + [{number: $n, draft: $d, head: {ref: $ref, sha: $h}, base: {ref: "main"}, user: {type: $ut, login: "x"}, labels: $l}]' \
    "$FX/open.json" > "$FX/open.tmp" && mv "$FX/open.tmp" "$FX/open.json"
}
facts() { # facts <n> <mergeable> <checks: green|red:<names>|running|none> <behind> <updates> [review-state:login:assoc:on-head|old]
  local n="$1" runs='[]' i commits='[]'
  printf '{"mergeable_state":"%s"}' "$2" > "$FX/pull-$n.json"
  case "$3" in
    green) runs='[{"name":"Unit Tests","status":"completed","conclusion":"success"}]' ;;
    running) runs='[{"name":"Unit Tests","status":"in_progress","conclusion":null}]' ;;
    red:*) runs=$(jq -Rc 'split(",") | map({name: ., status: "completed", conclusion: "failure"}) + [{name: "Lint", status: "completed", conclusion: "success"}]' <<<"${3#red:}") ;;
  esac
  jq -nc --argjson r "$runs" '{total_count: ($r | length), check_runs: $r}' > "$FX/checks-$n.json"
  printf '{"behind_by":%s,"ahead_by":2}' "$4" > "$FX/compare-$n.json"
  commits=$(jq -nc --argjson u "$5" '[{parents: [1]}, {parents: [1]}] + [range(0; $u) | {parents: [1, 2]}]')
  printf '%s' "$commits" > "$FX/commits-$n.json"
  echo '[]' > "$FX/reviews-$n.json"
  if [ -n "${6:-}" ]; then
    IFS=: read -r rs rl ra rh <<<"$6"
    [ "$rh" = on-head ] && rh=$(H "$n") || rh=$(H 9)
    jq -nc --arg s "$rs" --arg l "$rl" --arg a "$ra" --arg h "$rh" \
      '[{id: 4242, state: $s, user: {login: $l}, author_association: $a, commit_id: $h, submitted_at: "2026-11-26T12:00:00Z", body: "Rename linkLogin to linkOwnedLogin.\nAdd the ownership check."}]' > "$FX/reviews-$n.json"
  fi
}
gh_rest() {
  printf '%s\n' "$*" >> "$FX/calls.txt"
  [ "$1" = GET ] || return 75
  local f=""
  case "$2" in
    "repos/$SLUG/pulls?state=open&per_page=100") f="$FX/open.json" ;;
    "repos/$SLUG/pulls/"*"/reviews?per_page=100") f="$FX/reviews-$(sed -n 's|.*/pulls/\([0-9]*\)/.*|\1|p' <<<"$2").json" ;;
    "repos/$SLUG/pulls/"*"/commits?per_page=100") f="$FX/commits-$(sed -n 's|.*/pulls/\([0-9]*\)/.*|\1|p' <<<"$2").json" ;;
    "repos/$SLUG/pulls/"[0-9]*) f="$FX/pull-${2##*/}.json" ;;
    "repos/$SLUG/commits/"*"/check-runs?per_page=100") f="$FX/checks-$(sed -n 's|.*/commits/....0*\([0-9]*\)/.*|\1|p' <<<"$2").json" ;;
    "repos/$SLUG/compare/main..."*) f="$FX/compare-$(sed -n 's|.*\.\.\.....0*\([0-9]*\)?.*|\1|p' <<<"$2").json" ;;
  esac
  [ -n "$f" ] && [ -r "$f" ] || return 75
  cat "$f"
}
pr_attempt_count() { # <slug> <n> <kind> — $FX/fixrounds.txt holds `<n> <count>` lines; no line = 0
  # The worker matches the kind exactly, and bin/lib/br/record.sh writes the
  # rows as kind `fixround`: any other kind has no rows (review of 0df7aece5).
  [ "$3" = fixround ] || { printf 0; return 0; }
  local c; c=$(awk -v n="$2" '$1 == n { print $2 }' "$FX/fixrounds.txt")
  [ "$c" = unread ] && return 1
  printf '%s' "${c:-0}"
}
run() { ub_collect_owed project-3 "$SLUG" > "$FX/records.jsonl"; ub_rules_eval "$RULES" < "$FX/records.jsonl" > "$FX/decisions.jsonl"; }
rec() { jq -r --argjson n "$1" "select(.pr == \$n) | $2" "$FX/records.jsonl"; }
dec() { jq -r --argjson n "$1" "select(.pr == \$n) | $2" "$FX/decisions.jsonl"; }
project-3() { # the 2026-11-26 list
  newfx "$1"
  pr 1750 ticket/TK-931 Bot ""; facts 1750 blocked "red:Unit Tests" 5 0
  pr 1735 ticket/TK-925 Bot ""; facts 1735 dirty green 12 0
  pr 1696 ticket/TK-918 Bot ""; facts 1696 clean green 0 0 CHANGES_REQUESTED:operator:MEMBER:on-head
  pr 1685 ticket/TK-873 Bot ""; facts 1685 unstable "red:Unit Tests,Typecheck" 0 0
  pr 1718 ticket/TK-915 Bot "dequeued"; facts 1718 clean green 0 1
  pr 1522 ticket/TK-801 Bot ""; facts 1522 clean green 0 0
  pr 1717 ticket/TK-914 Bot "hold"; facts 1717 dirty "red:Unit Tests" 4 0
  pr 1719 ticket/TK-916 Bot ""; facts 1719 clean green 0 0 CHANGES_REQUESTED:operator:OWNER:old
  pr 1800 ticket/TK-940 Bot "merge-queue,queued"; facts 1800 dirty "red:Unit Tests" 4 0
  pr 1801 ticket/TK-941 Bot "" true; facts 1801 dirty "red:Unit Tests" 4 0
  pr 1802 lacey/copy-fix User ""; facts 1802 dirty "red:Unit Tests" 4 0
  pr 1803 ticket/TK-942 Bot ""; facts 1803 clean green 0 0 CHANGES_REQUESTED:drive-by:NONE:on-head
  pr 1804 dependabot/npm_and_yarn/next-16.0.1 Bot ""; facts 1804 dirty "red:Unit Tests" 4 0
  pr 1805 renovate/prisma-7.x Bot ""; facts 1805 dirty "red:Unit Tests" 4 0
}

project-3 main; run
# C1
eq "C1 #1750 owes behind-red" "$(rec 1750 '.owed')" behind-red
eq "C1 #1750 U15-BEHIND acts with update_branch" "$(dec 1750 '[.decision, .rule_id, .action.name] | join(" ")')" "act U15-BEHIND update_branch"
eq "C1 the decision has no judge (no model call)" "$(dec 1750 '.judge | tostring')" null
# C2
eq "C2 #1735 U15-CONFLICT acts with fix_round" "$(dec 1735 '[.decision, .rule_id, .action.name] | join(" ")')" "act U15-CONFLICT fix_round"
dec 1735 '.action.args.brief' | grep -q 'Merge origin/main into the branch' && ok || bad "C2 the brief says merge main: $(dec 1735 '.action.args.brief')"
dec 1735 '.action.args.brief' | grep -q 'Never force-push' && ok || bad "C2 the brief says never force"
# C3
eq "C3 #1696 U15-CR acts with fix_round" "$(dec 1696 '[.decision, .rule_id, .action.name] | join(" ")')" "act U15-CR fix_round"
dec 1696 '.action.args.brief' | grep -q 'Review 4242 by operator.*Rename linkLogin to linkOwnedLogin. Add the ownership check.' && ok || bad "C3 the brief carries the review: $(dec 1696 '.action.args.brief')"
# C4
eq "C4 #1685 U15-RED acts with fix_round" "$(dec 1685 '[.decision, .rule_id, .action.name] | join(" ")')" "act U15-RED fix_round"
dec 1685 '.action.args.brief' | grep -q 'Typecheck, Unit Tests' && ok || bad "C4 the brief names the failing checks: $(dec 1685 '.action.args.brief')"
eq "C4 the passing check is not named" "$(rec 1685 '.failing_checks | join(",")')" "Typecheck,Unit Tests"
# C5
eq "C5 #1718 owes stale-queue-label" "$(rec 1718 '.owed')" stale-queue-label
eq "C5 no rule acts on it: one escalation" "$(dec 1718 '.decision')" escalate
# C6
for n in 1522 1717 1719 1800 1801 1802 1803 1804 1805; do
  eq "C6 #$n owes nothing: no record" "$(rec "$n" '.kind' | grep -c . || true)" 0
done
for n in 1800 1801 1802 1804 1805; do  # 1804, 1805: a dependency bot rebases its own branch
  eq "C6 #$n is not read at all" "$(grep -c "pulls/$n\b" "$FX/calls.txt" || true)" 0
done
eq "C6 5 records for 14 open PRs" "$(grep -c . "$FX/records.jsonl")" 5
# C11
eq "C11 every call is a GET" "$(grep -vc '^GET ' "$FX/calls.txt" || true)" 0
# C7
K1=$(dec 1750 '.decision_key'); KALL=$(jq -r '.decision_key' "$FX/decisions.jsonl" | sort | paste -sd, -)
run
eq "C7 a second run makes the same keys" "$(jq -r '.decision_key' "$FX/decisions.jsonl" | sort | paste -sd, -)" "$KALL"
eq "C7 5 keys, all different" "$(jq -r '.decision_key' "$FX/decisions.jsonl" | sort -u | grep -c .)" 5
HPFX=aaaa project-3 c7b; HPFX=aaaa run
[ -n "$(dec 1750 '.decision_key')" ] && [ "$(dec 1750 '.decision_key')" != "$K1" ] && ok || bad "C7 a new head of #1750 must make a new key (was $K1, is $(dec 1750 '.decision_key'))"
eq "C7 the new head still owes the same step" "$(dec 1750 '.rule_id')" U15-BEHIND

# C8 — the return alert: the PR had its fix rounds; nothing acts, one escalation.
project-3 c8; printf '1685 2\n1735 unread\n' > "$FX/fixrounds.txt"; run
eq "C8 #1685 at the fix-round limit: escalate, not a 3rd round" "$(dec 1685 '[.decision, (.action.name // "card")] | join(" ")')" "escalate card"
eq "C8 #1685 the near miss names the bound" "$(dec 1685 '[.near_misses[]? | select(.rule == "U15-RED") | .failed[]?] | join(" ") | test("fixround_max")')" true
eq "C8 #1735 fix rounds unread: no act" "$(dec 1735 '.decision')" escalate
eq "C8 #1750 is not bound by fix rounds: update_branch still acts" "$(dec 1750 '.action.name')" update_branch

# C9 — #1750 took main 3 times and is red and behind again.
project-3 c9; facts 1750 blocked "red:Unit Tests" 5 3; run
eq "C9 #1750 after 3 merges of main: red, a fix round" "$(rec 1750 '.owed') $(dec 1750 '.rule_id')" "red U15-RED"

# C10 — unread inputs are said.
project-3 c10; rm -f "$FX/checks-1750.json"; run
eq "C10 #1750 unread checks: one queue-unreadable record naming the PR" "$(rec 1750 '[.kind, .input, .subject_kind] | join(" ")')" "queue-unreadable owed:checks pr"
eq "C10 #1750 unread: no act" "$(dec 1750 'select(.decision == "act") | .rule_id' | grep -c . || true)" 0
eq "C10 the other PRs are still decided" "$(dec 1735 '.rule_id')" U15-CONFLICT
project-3 c10b; rm -f "$FX/open.json"; run
eq "C10 an unread open list: one record" "$(jq -r '[.kind, .input] | join(" ")' "$FX/records.jsonl")" "queue-unreadable owed:open-pulls"

# C11 — the cap.
project-3 c11; UNBLOCK_OWED_PR_MAX=2 run
eq "C11 UNBLOCK_OWED_PR_MAX=2 reads 2 PRs" "$(grep -c 'check-runs' "$FX/calls.txt")" 2
eq "C11 and the records say the list was cut" "$(jq -r '.truncated' "$FX/records.jsonl" | sort -u | paste -sd, -)" true

# C12 — registered.
for k in UNBLOCK_OWED_PR_MAX UNBLOCK_OWED_UPDATE_MAX; do
  eq "C12 knob $k is registered" "$(jq -r '.env' "$DIR/catalog/lanes.d/unblock.knobs.d/$k.json" 2>/dev/null)" "$k"
done
eq "C12 the 4 rules load with every shipped rule" "$(ub_rules_load "$RULES" | jq -r '[.[] | select(.id | startswith("U15-")) | .id] | join(",")')" "U15-CR,U15-CONFLICT,U15-BEHIND,U15-RED"

echo "unblock-owed-rules.bh-10236: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
