#!/bin/bash
# tests/blocked-resolver-open-pr-gate.bh-10730-test.sh — BH-10730: the blocked-
# build resolver queued "rescue-giving-up rebuild 1 of 3" for project-3 TK-934
# while the Mac's PR #2402 (ticket/TK-934-r4) was open, and a rebuild row named
# no PR it replaces, so the pool could not tell it from a duplicate.
#
# WHAT RUNS. The real fragment bin/blocked-resolver.d/bh-10730-open-pr-gate.sh
# (bopg_open_pr_gate), the real to_pr_identity (bin/lib/ticket-ownership.sh),
# the real br_rebuild_fresh, br_rebuild_retry and br_enqueue_fresh lifted out of
# bin/blocked-resolver.sh, and the real queue_row_job_file
# (bin/lib/queue-row-job.sh). Stubs: br_open_prs (the tick's open-PR list),
# say, and every resolver helper the two rungs call before their enqueue. A fake
# gh and curl on PATH record any call that would leave the box.
#
#   R1  record url -, open PR ticket/TK-934-r4 #2402: br_rebuild_fresh writes no
#       queue row, closes nothing, spends no counter; one line names #2402
#   R2  the same through br_rebuild_retry
#   R3  record url = #2400, the only open PR is #2400: the rebuild proceeds
#   R4  no open PR for the key: the rescue row is queued (today)
#   R5  the decision table through bopg_open_pr_gate
#   R6  br_open_prs fails: the rebuild proceeds, one line; no vendor call
#   Q1  br_enqueue_fresh puts supersedes_pr:2402 in the row meta for a PR url
#   Q2  and none for url -
#   Q3  queue_row_job_file carries 2402, drops 2402x
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/blocked-resolver-open-pr-gate.bh-10730-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3] got [$2]"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

H="$T/h"
mkdir -p "$H/bin/blocked-resolver.d" "$H/logs" "$T/fakebin"
( cd "$DIR" && scratch_install_closure bin/lib/ticket-ownership.sh "$H" ) >/dev/null || exit 1
( cd "$DIR" && scratch_install_closure bin/lib/queue-row-job.sh "$H" ) >/dev/null || exit 1
FRAG="$DIR/bin/blocked-resolver.d/bh-10730-open-pr-gate.sh"
[ -r "$FRAG" ] && cp "$FRAG" "$H/bin/blocked-resolver.d/" && ok || bad "R0: no fragment $FRAG"
printf '#!/bin/bash\n[ "$2" = repo ] && echo example-org/project-3\nexit 0\n' > "$H/bin/fleet-conf.sh"
chmod +x "$H/bin/fleet-conf.sh"
for c in gh curl claude; do
  printf '#!/bin/bash\necho "%s $*" >> "%s/vendor.txt"\nexit 97\n' "$c" "$T" > "$T/fakebin/$c"
  chmod +x "$T/fakebin/$c"
done
export PATH="$T/fakebin:$PATH"
for f in br_rebuild_fresh br_rebuild_retry br_enqueue_fresh; do
  awk -v f="$f" '$0 ~ "^" f "\\(\\) *\\{" {p=1} p {print} p && /^}$/ {exit}' "$DIR/bin/blocked-resolver.sh" >> "$T/lift.sh"
  grep -q "^$f()" "$T/lift.sh" && ok || bad "R0 lift: $f() not found in bin/blocked-resolver.sh"
done

# open_prs <ref> <number>... — the tick's open list, in br_open_prs' shape.
open_prs() {
  jq -nc '[$ARGS.positional as $a | range(0; $a|length; 2) | {number: ($a[.+1]|tonumber), url: ("https://github.com/example-org/project-3/pull/" + $a[.+1]), headRefName: $a[.], headRefOid: "0000000000000000000000000000000000000000", baseRefName: "main", isDraft: false, updatedAt: "2026-11-28T13:25:00Z"}]' \
    --args "$@" > "$T/open.json"
}
# RUNG <fn> <url> — the rung in a subshell with the stubs. Every step that would
# act is a line in $T/seq.txt; say lines go to $T/say.txt.
RUNG() {
  : > "$T/seq.txt"; : > "$T/say.txt"
  ( export H HARNESS="$H" OBSERVE=0 MAX_REBUILDS=3
    STAMP() { echo 2026-11-28T14:18:21Z; }
    say() { printf '%s\n' "$*" >> "$T/say.txt"; }
    . "$H/bin/lib/ticket-ownership.sh" || exit 99
    # Missing (the merge base), the rungs run as the driver runs them without it.
    [ -r "$H/bin/blocked-resolver.d/bh-10730-open-pr-gate.sh" ] && { . "$H/bin/blocked-resolver.d/bh-10730-open-pr-gate.sh" || exit 99; }
    . "$T/lift.sh" || exit 99
    br_open_prs() { echo "READ $1" >> "$T/seq.txt"; [ -e "$T/open-broken" ] && return 1; cat "$T/open.json"; }
    br_use_token() { :; }
    br_cap_key() { echo "$2"; }
    br_is_external() { return 1; }
    br_pr_state() { echo open; }
    br_hold_gate() { return 0; }
    br_board_done_gate() { return 0; }
    br_load() { echo '{}'; }
    br_num() { echo 0; }
    br_cap_rows() { echo 0; }
    br_rebuild_cap() { echo 3; }
    br_jobs_count() { echo 0; }
    br_rebuild_inflight() { return 1; }
    br_supersede_guard() { return 0; }
    br_close_facts() { :; }
    br_ladder_class() { echo ladder; }
    br_event() { :; }
    br_close_pr() { echo "CLOSE $1" >> "$T/seq.txt"; return 0; }
    br_set_field() { echo "SET $3=$4" >> "$T/seq.txt"; }
    br_enqueue_fresh() { echo "ENQ $2 $7" >> "$T/seq.txt"; return 0; }
    br_rebuild_settle() { echo "SETTLE $9" >> "$T/seq.txt"; }
    "$@"; echo $? > "$T/rc" )
}
enq() { grep -c '^ENQ ' "$T/seq.txt"; }
U2400=https://github.com/example-org/project-3/pull/2400

# ── R1: the TK-934 case through br_rebuild_fresh ──────────────────────────
open_prs ticket/TK-934-r4 2402
RUNG br_rebuild_fresh project-3 TK-934 rescue-giving-up - - TK-934
eq "R1 rc" "$(cat "$T/rc")" 0
eq "R1 no queue row" "$(enq)" 0
grep -q '^CLOSE\|^SET\|^SETTLE' "$T/seq.txt" && bad "R1 nothing closed, no field or counter written: $(cat "$T/seq.txt")" || ok
eq "R1 one line" "$(grep -c 'open PR #2402 (ticket/TK-934-r4) for TK-934' "$T/say.txt")" 1

# ── R2: the same through br_rebuild_retry ─────────────────────────────────
RUNG br_rebuild_retry project-3 TK-934 rescue-giving-up - - TK-934
eq "R2 rc" "$(cat "$T/rc")" 0
eq "R2 no queue row" "$(enq)" 0
eq "R2 one line" "$(grep -c 'open PR #2402 (ticket/TK-934-r4) for TK-934' "$T/say.txt")" 1

# ── R3: the record's own PR is the one the rung closes ────────────────────
open_prs ticket/TK-934 2400
RUNG br_rebuild_fresh project-3 TK-934 review-blocked "$U2400" - TK-934
grep -q "^CLOSE $U2400" "$T/seq.txt" && ok || bad "R3 the record's own PR is closed: $(cat "$T/seq.txt")"
eq "R3 the rebuild is queued" "$(enq)" 1
RUNG br_rebuild_retry project-3 TK-934 review-blocked "$U2400" - TK-934
eq "R3 retry: the rebuild is queued" "$(enq)" 1

# ── R4: no open PR for the key: today's behaviour ─────────────────────────
open_prs ticket/TK-9340 3000 ticket/TK-934-0-local 3001 x/TK-934 3002
RUNG br_rebuild_fresh project-3 TK-934 rescue-giving-up - - TK-934
eq "R4 the rescue row is queued" "$(enq)" 1
eq "R4 no gate line" "$(grep -c 'open PR #' "$T/say.txt")" 0
RUNG br_rebuild_retry project-3 TK-934 rescue-giving-up - - TK-934
eq "R4 retry: the rescue row is queued" "$(enq)" 1

# ── R5: the decision table through the gate ───────────────────────────────
gate() { # gate <want 0|1> <ref>
  open_prs "$2" 2402
  RUNG bopg_open_pr_gate project-3 TK-934 rescue-giving-up - TK-934
  eq "R5 $2" "$(cat "$T/rc")" "$1"
}
gate 1 ticket/TK-934;        gate 1 ticket/TK-934-r4;   gate 1 ticket/TK-934-mac
gate 1 ticket/TK-934-local;  gate 1 TICKET/TK-934-R4;   gate 1 ticket/TK-934-mac-r2
gate 0 ticket/TK-9340;       gate 0 ticket/TK-934-0;    gate 0 ticket/TK-934-0-local
gate 0 ticket/TK-934.1;      gate 0 x/TK-934;           gate 0 ticket/TK-93
open_prs ticket/TK-934-r4 2402
RUNG bopg_open_pr_gate project-3 - rescue-giving-up - -
eq "R5 no ticket key: the gate does not apply" "$(cat "$T/rc")" 0

# ── R6: the open list is unreadable: fail open, one line ──────────────────
: > "$T/open-broken"
RUNG br_rebuild_fresh project-3 TK-934 rescue-giving-up - - TK-934
eq "R6 the rebuild proceeds" "$(enq)" 1
eq "R6 one line" "$(grep -c 'open-PR list unreadable' "$T/say.txt")" 1
rm -f "$T/open-broken"

# ── Q1-Q2: br_enqueue_fresh names the PR it supersedes ────────────────────
QE() {
  : > "$T/q.txt"
  ( export H HARNESS="$H"
    say() { :; }
    . "$T/lift.sh" || exit 99
    br_pool_routed() { return 0; }
    br_ticket_id() { echo 1034; }
    br_queue_enq() { echo 2026-11-28T14:18:21Z; }
    queue_put() { printf '%s\n' "$6" >> "$T/q.txt"; echo queued; }
    br_enqueue_fresh "$@" )
}
QE project-3 TK-934 0 "ci-replan rebuild 1 of 1" - TK-934 https://github.com/example-org/project-3/pull/2402
eq "Q1 supersedes_pr" "$(jq -r '.supersedes_pr' "$T/q.txt")" 2402
eq "Q1 blocked_resolver kept" "$(jq -r '.blocked_resolver' "$T/q.txt")" "ci-replan rebuild 1 of 1"
QE project-3 TK-934 0 "rescue rebuild 1 of 3" - TK-934 -
eq "Q2 no supersedes_pr for url -" "$(jq -r 'has("supersedes_pr")' "$T/q.txt")" false
QE project-3 TK-934 0 "rescue rebuild 1 of 3" - TK-934 https://github.com/example-org/project-3/issues/2402
eq "Q2 no supersedes_pr for an issue url" "$(jq -r 'has("supersedes_pr")' "$T/q.txt")" false

# ── Q3: the job file carries it, digits only ──────────────────────────────
QJ() {
  ( export HARNESS="$H"; . "$H/bin/lib/queue-row-job.sh" || exit 99
    queue_row_job_file project-3 "$T/job.json" TK-934 1034 0 "$1" )
}
QJ '{"deferrals":0,"deaths":0,"branch_suffix":"-r1","blocked_resolver":"ci-replan","supersedes_pr":2402}'
eq "Q3 carried" "$(jq -r '.supersedes_pr' "$T/job.json")" 2402
eq "Q3 a number" "$(jq -r '.supersedes_pr | type' "$T/job.json")" number
eq "Q3 still a rebuild" "$(jq -r '.rebuild' "$T/job.json")" true
QJ '{"deferrals":0,"deaths":0,"blocked_resolver":"ci-replan","supersedes_pr":"2402x"}'
eq "Q3 2402x dropped" "$(jq -r 'has("supersedes_pr")' "$T/job.json")" false
QJ '{"deferrals":0,"deaths":0}'
eq "Q3 absent stays absent" "$(jq -r 'has("supersedes_pr")' "$T/job.json")" false

[ -s "$T/vendor.txt" ] && bad "a vendor call left the box: $(cat "$T/vendor.txt")" || ok
echo "blocked-resolver-open-pr-gate.bh-10730: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
