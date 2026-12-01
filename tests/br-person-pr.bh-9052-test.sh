#!/bin/bash
# tests/br-person-pr.bh-9052-test.sh — BH-9052: the blocked-resolver never
# closes, supersedes or rebuilds a PERSON'S PR.
#
# THE DEFECT (project-6#3604, 2026-11-04 07:43Z). A PR a person opened by hand
# as the operator login (operator) reached the review fix cap. br_abandon called
# br_close_pr, whose only author belt is harness_pr_author_match, and that set
# holds the operator login because PAT builds open PRs as it. So the PR was
# read as "ours" and closed.
#
# WHAT IS CLAIMED. bin/blocked-resolver.d/bh-9052-person-pr.sh defines the
# person rule (brpp_is_person), the close belt (brpp_close_belt) and the person
# stop (brpp_stop), and the driver calls them from br_close_pr, br_rebuild_fresh
# and br_abandon. The cases lift those driver functions (sourcing the driver
# runs a tick), source the real record/keys/ladder modules, the real
# gh-pr-list.sh and the real fragment, and spy on every GitHub write.
#   P1  person PR at the review cap: no close, ABANDONED + person-stopped, one
#       comment naming the BLOCK line, "Push" and the lead-verdict command
#   P2  the same PR on a second tick: no second comment, no close
#   P3  the builders App at the review cap: closed and ABANDONED (today)
#   P4  the builders App red-twice at the rebuild rung: closed, rebuild offered
#   P5  person PR on the red-twice ladder: mechanical, fix-round, then the
#       rebuild rung stops: no close, no supersede guard, no enqueue
#   P6  the belt alone: br_close_pr refuses rc 3 with nothing posted
#   P7  the decision table of brpp_is_person
#   P8  the PR read fails: br_close_pr rc 75, brpp_stop writes nothing
#   P9  a merged PR: brpp_stop rc 1 (today's merged path)
#   P10 observe mode: a WOULD line, nothing written
#   P11 an outsider login keeps the external belt, byte for byte
#   P12 the three call sites are in the driver; BR_OPT_OFF turns it off
#
# Run from anywhere: tests/br-person-pr.bh-9052-test.sh   (exit 0 = pass)
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

FRAG="$DIR/bin/blocked-resolver.d/bh-9052-person-pr.sh"
H="$T/h"
mkdir -p "$H/bin/lib" "$H/logs" "$H/state" "$T/f"
# The side-effect scripts the terminals run: each one only records its call.
for f in alert-line.sh beat.sh lane-alert.sh; do
  printf '#!/bin/bash\nprintf "%s %%s\\n" "$*" >> "%s/side.txt"\nexit 0\n' "$f" "$T" > "$H/bin/$f"
  chmod +x "$H/bin/$f"
done

# shellcheck source=tests/lib/br-corpus.sh
. "$DIR/tests/lib/br-corpus.sh" || exit 1
br_corpus "$DIR" "$T/br-corpus.sh" || exit 1
: > "$T/lift.sh"
for fn in br_close_pr br_abandon br_rebuild_fresh br_fix_terminal br_is_external br_xpr_parked \
          br_pr_field br_pr_state br_pr_comment br_slug_of_url br_close_facts; do
  awk -v f="^$fn\\\\(\\\\)" '
    $0 ~ f { p=1; if ($0 ~ /\}$/ && $0 !~ /\{ *$/) { print; exit } }
    p { print } p && /^}$/ { exit }' "$T/br-corpus.sh" >> "$T/lift.sh"
done
for fn in br_close_pr br_abandon br_rebuild_fresh br_fix_terminal br_pr_field; do
  grep -q "^$fn()" "$T/lift.sh" && ok || bad "lift: $fn() was not found in the resolver corpus"
done

# ---------------------------------------------------------------------------
# Fixtures. Every case seeds its own PR number, so no case reads another's.
# PR <n> <login> <branch> <title> [state open|merged]
PR() {
  jq -nc --argjson n "$1" --arg l "$2" --arg br "$3" --arg ti "$4" --arg s "${5:-open}" \
    '{number:$n, html_url:("https://github.com/o/mk/pull/"+($n|tostring)),
      state:(if $s == "merged" then "closed" else $s end),
      merged_at:(if $s == "merged" then "2026-11-04T07:00:00Z" else null end),
      title:$ti, user:{login:$l}, head:{sha:("abc"+($n|tostring)), ref:$br}}' > "$T/f/pr-$1.json"
}
# REVIEW <n> <body> — the standing review br_review_newest answers with.
REVIEW() { printf '%s\n' "$2" > "$T/f/review-$1"; }
URL() { printf 'https://github.com/o/mk/pull/%s' "$1"; }
REC() { cat "$H/state/blocked-resolver/mk-os/$1.json" 2>/dev/null; }

# RUN <fn> [args...] — the lifted functions in a subshell with the spies. The
# rc is in RC; the shell's BR_PERSON_REFUSED in $T/refused.
RC=0
RUN() {
  RC=0
  ( export HARNESS="$H" H LOG="$H/logs/blocked-resolver.log" ST="$H/state/blocked-resolver"
    export OBSERVE="${OBSERVE:-0}" HARNESS_OPERATOR_LOGIN=operator TMPDIR="$T"
    unset HARNESS_PR_AUTHORS HARNESS_SELF_APPS
    say() { echo "$*" >> "$LOG"; }
    STAMP() { echo 2026-11-14T15:00:00Z; }
    . "$DIR/bin/lib/gh-pr-list.sh"
    . "$DIR/bin/lib/br/record.sh"; . "$DIR/bin/lib/br/keys.sh"; . "$DIR/bin/lib/br/ladder.sh"
    . "$DIR/bin/lib/rebuild-ledger.sh"
    . "$T/lift.sh"
    [ "${NOFRAG:-0}" = 1 ] || . "$FRAG"
    mc_slug_of_url() { sed -E 's#https://github.com/([^/]+/[^/]+)/pull/.*#\1#' <<<"$1"; }
    mc_num_of_url()  { grep -oE '[0-9]+$' <<<"$1"; }
    gh_rest() {
      echo "GET $2" >> "$T/gh.txt"
      local n=${2##*/}
      if [ -f "$T/f/pr-$n.502" ]; then GH_REST_STATUS=502; return 75; fi
      [ -f "$T/f/pr-$n.json" ] || { GH_REST_STATUS=404; return 44; }
      GH_REST_STATUS=200; cat "$T/f/pr-$n.json"
    }
    gh_rest_close()   { echo "PATCH repos/$1/pulls/$2 state=closed" >> "$T/gh.txt"; return 0; }
    gh_rest_comment() { echo "COMMENT $1#$2" >> "$T/gh.txt"; cp "$3" "$T/comment-$2-$(grep -c "^COMMENT $1#$2\$" "$T/gh.txt")"; return 0; }
    br_review_newest() { [ -f "$T/f/review-$2" ] || return 1; base64 -w0 < "$T/f/review-$2"; echo; }
    br_review_cleared() { return 1; }
    br_cap_notes() { return 1; }
    br_hold_gate() { return 0; }
    br_board_done_gate() { return 0; }
    br_rebuild_inflight() { return 1; }
    br_cap_rows() { printf '%s' "$4"; }
    br_supersede_guard() { echo "SUPERSEDE_GUARD $*" >> "$T/spy.txt"; return 0; }
    br_enqueue_fresh()   { echo "ENQUEUE $*" >> "$T/spy.txt"; return 0; }
    br_rebuild_settle()  { echo "SETTLE $*" >> "$T/spy.txt"; return 0; }
    br_resolve_merged()  { echo "MERGED $*" >> "$T/spy.txt"; return 0; }
    br_row_closed()      { echo "ROW_CLOSED $*" >> "$T/spy.txt"; }
    mc_transition()      { echo "MC_TRANSITION $*" >> "$T/spy.txt"; }
    mc_contested_list()  { :; }
    queue_done()         { echo "QUEUE_DONE $*" >> "$T/spy.txt"; }
    job_ledger_put()     { echo "LEDGER_PUT $*" >> "$T/spy.txt"; }
    BR_PERSON_REFUSED=0
    xrc=0; "$@" || xrc=$?
    echo "${BR_PERSON_REFUSED:-0}" > "$T/refused"; exit "$xrc" ) || RC=$?
}
RESET() { rm -rf "$T/f" "$H/state/blocked-resolver" "$T"/comment-* "$H/logs/blocked-resolver.log"
          mkdir -p "$T/f" "$H/state/blocked-resolver/mk-os"
          : > "$T/gh.txt"; : > "$T/spy.txt"; : > "$T/side.txt"; : > "$T/refused"; }
has()  { grep -qF -- "$2" "$1" 2>/dev/null; }
LOGF="$H/logs/blocked-resolver.log"
CLOSES() { grep -c "^PATCH repos/o/mk/pulls/$1 state=closed" "$T/gh.txt"; }
COMMENTS() { grep -c "^COMMENT o/mk#$1\$" "$T/gh.txt"; }
BLOCKLINE='- [BLOCK hardcoded-knob] the 30s timeout is a literal'

# ===========================================================================
# P1: a person's PR at the review fix cap is left open, recorded, told once.
RESET
PR 3604 operator hotfix/sync-preflight "deploy preflight"
REVIEW 3604 "Lead review.
$BLOCKLINE
- [NOTE] a log line could be shorter"
RUN br_fix_terminal mk-os o-TK-3604 review-changes-requested "$(URL 3604)" - -
[ "$(CLOSES 3604)" = 0 ] && ok || bad "P1: the person PR was closed: $(cat "$T/gh.txt")"
[ "$(REC o-TK-3604 | jq -r '.outcome')" = ABANDONED ] && ok || bad "P1: outcome is not ABANDONED: $(REC o-TK-3604)"
[ "$(REC o-TK-3604 | jq -r '[.attempts[] | select(.action == "person-stopped")] | length')" = 1 ] && ok \
  || bad "P1: no person-stopped attempt: $(REC o-TK-3604)"
[ "$(REC o-TK-3604 | jq -r '.person_pr')" = true ] && ok || bad "P1: person_pr not set"
[ "$(COMMENTS 3604)" = 1 ] && ok || bad "P1: comments posted: $(COMMENTS 3604), want 1"
C="$T/comment-3604-1"
has "$C" "$BLOCKLINE" && ok || bad "P1: the comment does not quote the BLOCK line: $(cat "$C" 2>/dev/null)"
has "$C" "[NOTE]" && bad "P1: the comment quotes a NOTE line" || ok
has "$C" "Push" && ok || bad "P1: the comment does not say Push"
has "$C" "bin/lead-verdict.sh request o/mk 3604" && ok || bad "P1: the comment does not give the lead-verdict command"
has "$C" "stays open" && ok || bad "P1: the comment does not say the PR stays open"
grep -q '—' "$C" 2>/dev/null && bad "P1: the comment has an em dash" || ok
grep -qE '^(MC_TRANSITION|QUEUE_DONE|LEDGER_PUT abandoned|ROW_CLOSED|ENQUEUE)' "$T/spy.txt" && bad "P1: a conductor/queue write ran: $(cat "$T/spy.txt")" || ok
has "$T/side.txt" "alert-line.sh" && bad "P1: an ALERTS line was written: $(cat "$T/side.txt")" || ok
has "$LOGF" "EVENT resolver_abandoned mk-os/o-TK-3604" && ok || bad "P1: no resolver_abandoned event line"
[ "$RC" = 0 ] && ok || bad "P1: br_fix_terminal rc $RC, want 0 (it swallows br_abandon's rc)"

# P2: the same PR on the next tick: nothing new.
: > "$T/gh.txt"
RUN br_fix_terminal mk-os o-TK-3604 review-changes-requested "$(URL 3604)" - -
[ "$(COMMENTS 3604)" = 0 ] && ok || bad "P2: a second comment was posted"
[ "$(CLOSES 3604)" = 0 ] && ok || bad "P2: the PR was closed on the second tick"
[ "$(REC o-TK-3604 | jq -r '[.attempts[] | select(.action == "person-stopped")] | length')" = 1 ] && ok \
  || bad "P2: a second person-stopped attempt was recorded"

# ===========================================================================
# P3: the builders App at the review cap: today's close and ABANDONED.
RESET
PR 3701 'cromford-builders[bot]' hotfix/sync-preflight "deploy preflight"
REVIEW 3701 "$BLOCKLINE"
RUN br_fix_terminal mk-os o-TK-3701 review-changes-requested "$(URL 3701)" - -
[ "$(CLOSES 3701)" = 1 ] && ok || bad "P3: the App PR was not closed: $(cat "$T/gh.txt")"
[ "$(REC o-TK-3701 | jq -r '.outcome')" = ABANDONED ] && ok || bad "P3: the App PR outcome is not ABANDONED"
[ "$(REC o-TK-3701 | jq -r '[.attempts[] | select(.action == "person-stopped")] | length')" = 0 ] && ok \
  || bad "P3: the App PR got a person-stopped attempt"
has "$T/side.txt" "alert-line.sh" && ok || bad "P3: today's ABANDONED alert line is missing"

# ===========================================================================
# P4: the builders App red-twice at the rebuild rung: closed, rebuild offered.
RESET
PR 3702 'cromford-builders[bot]' ticket/TK-77 "TK-77: sync"
RUN br_rebuild_fresh mk-os o-TK-3702 red-twice "$(URL 3702)" - TK-77
[ "$(CLOSES 3702)" = 1 ] && ok || bad "P4: the App PR was not closed as superseded: $(cat "$T/gh.txt")"
has "$T/spy.txt" "ENQUEUE mk-os TK-77" && ok || bad "P4: no rebuild was offered: $(cat "$T/spy.txt")"

# P4b: the operator login on a ticket branch is a PAT build, not a person: closed and rebuilt.
RESET
PR 3703 operator ticket/TK-78-r2 "sync fix"
RUN br_rebuild_fresh mk-os o-TK-3703 red-twice "$(URL 3703)" - -
[ "$(CLOSES 3703)" = 1 ] && ok || bad "P4b: the PAT-built PR on ticket/TK-78-r2 was not closed: $(cat "$T/gh.txt"; cat "$LOGF")"

# ===========================================================================
# P5: a person's PR on the red-twice ladder.
RESET
PR 3605 operator hotfix/sync-preflight "deploy preflight"
OUT=$( ( . "$DIR/bin/lib/br/ladder.sh"; br_ladder_rung ci-red 0 0 1 ) )
[ "$OUT" = mechanical ] && ok || bad "P5: rung 1 is '$OUT', want mechanical"
OUT=$( ( . "$DIR/bin/lib/br/ladder.sh"; br_ladder_rung ci-red 1 0 1 ) )
[ "$OUT" = fix-round ] && ok || bad "P5: rung 2 is '$OUT', want fix-round"
RUN br_rebuild_fresh mk-os o-TK-3605 red-twice "$(URL 3605)" - -
[ "$RC" = 3 ] && ok || bad "P5: br_rebuild_fresh rc $RC, want 3"
[ "$(CLOSES 3605)" = 0 ] && ok || bad "P5: the person PR was closed as superseded"
grep -qE '^(ENQUEUE|SUPERSEDE_GUARD)' "$T/spy.txt" && bad "P5: a rebuild or supersede ran: $(cat "$T/spy.txt")" || ok
[ "$(REC o-TK-3605 | jq -r '.outcome')" = ABANDONED ] && ok || bad "P5: outcome is not ABANDONED"
[ "$(COMMENTS 3605)" = 1 ] && ok || bad "P5: comments posted: $(COMMENTS 3605), want 1"
has "$T/comment-3605-1" "the findings in the latest review on this head" && ok \
  || bad "P5: with no standing review, the comment does not use the fallback sentence"
# P5b: the rebuild rung on the next tick reads brpp_stop's own ABANDONED marker
# (br_rebuild_fresh has no early outcome check of its own, unlike br_abandon).
: > "$T/gh.txt"; : > "$T/spy.txt"
RUN br_rebuild_fresh mk-os o-TK-3605 red-twice "$(URL 3605)" - -
[ "$RC" = 3 ] && ok || bad "P5b: br_rebuild_fresh rc $RC on the second tick, want 3"
[ "$(COMMENTS 3605)$(CLOSES 3605)" = 00 ] && ok || bad "P5b: the second tick posted or closed: $(cat "$T/gh.txt")"
[ "$(REC o-TK-3605 | jq -r '[.attempts[] | select(.action == "person-stopped")] | length')" = 1 ] && ok \
  || bad "P5b: a second person-stopped attempt was recorded"

# ===========================================================================
# P6: the belt alone.
RESET
PR 3606 operator hotfix/sync-preflight "deploy preflight"
RUN br_close_pr "$(URL 3606)" "closing"
[ "$RC" = 3 ] && ok || bad "P6: br_close_pr rc $RC, want 3"
[ "$(CLOSES 3606)" = 0 ] && ok || bad "P6: the PR was closed"
[ "$(COMMENTS 3606)" = 0 ] && ok || bad "P6: a comment was posted"
[ "$(cat "$T/refused")" = 1 ] && ok || bad "P6: BR_PERSON_REFUSED is not 1"
has "$LOGF" "refused: $(URL 3606) is a person's PR (operator, no ticket key)" && ok || bad "P6: no refused line: $(cat "$LOGF")"

# ===========================================================================
# P7: the decision table. <n> <login> <branch> <title> <want-rc>
RESET
while IFS='|' read -r n login br ti want; do
  [ -n "$n" ] || continue
  PR "$n" "$login" "$br" "$ti"
  RUN brpp_is_person "$(URL "$n")"
  [ "$RC" = "$want" ] && ok || bad "P7: $login $br '$ti' -> rc $RC, want $want"
done <<'EOF'
3710|operator|hotfix/sync-preflight|deploy preflight|0
3711|operator|fix/ticket-sync|ticket sync|0
3712|operator|main-hotfix|MK hotfix|0
3713|cromford-builders[bot]|hotfix/x|deploy|1
3714|app/cromford|hotfix/x|deploy|1
3715|operator|ticket/TK-3604|deploy|1
3716|operator|ticket/bh-9052-r3|deploy|1
3717|operator|free/branch|TK-123: fix x|1
3718||hotfix/x|deploy|1
3719|cromford[bot]|hotfix/x|deploy|1
EOF
PR 3720 operator hotfix/x deploy; touch "$T/f/pr-3720.502"
RUN brpp_is_person "$(URL 3720)"
[ "$RC" = 75 ] && ok || bad "P7: an unreadable PR -> rc $RC, want 75"
# A row with a ticket key is never a person's: no read at all.
PR 3721 operator hotfix/x deploy; : > "$T/gh.txt"
RUN brpp_stop mk-os o-TK-3721 red-twice "$(URL 3721)" - TK-9 "why"
[ "$RC" = 1 ] && ok || bad "P7: a keyed row -> brpp_stop rc $RC, want 1"
[ -s "$T/gh.txt" ] && bad "P7: a keyed row made a read: $(cat "$T/gh.txt")" || ok

# ===========================================================================
# P8: the PR read fails.
RESET
PR 3608 operator hotfix/x deploy; touch "$T/f/pr-3608.502"
RUN br_close_pr "$(URL 3608)" "closing"
[ "$RC" = 75 ] && ok || bad "P8: br_close_pr rc $RC, want 75"
RUN brpp_stop mk-os o-TK-3608 red-twice "$(URL 3608)" - - "why"
[ "$RC" = 0 ] && ok || bad "P8: brpp_stop rc $RC, want 0"
[ -s "$H/state/blocked-resolver/mk-os/o-TK-3608.json" ] && bad "P8: a record was written" || ok
[ "$(CLOSES 3608)$(COMMENTS 3608)" = 00 ] && ok || bad "P8: a close or comment ran"
# An unparsable PR body: nothing written.
RESET
PR 3628 operator hotfix/x deploy
cat > "$T/f/pr-3628.json" <<'EOF'
not json
EOF
RUN brpp_stop mk-os o-TK-3628 red-twice "$(URL 3628)" - - "why"
[ "$RC" = 0 ] && ok || bad "P8c: brpp_stop on an unparsable read rc $RC, want 0"
[ -s "$H/state/blocked-resolver/mk-os/o-TK-3628.json" ] && bad "P8c: a record was written on an unparsable read" || ok

# ===========================================================================
# P9: a merged PR is not this rule's.
RESET
PR 3609 operator hotfix/x deploy merged
RUN brpp_stop mk-os o-TK-3609 red-twice "$(URL 3609)" - - "why"
[ "$RC" = 1 ] && ok || bad "P9: brpp_stop on a merged PR rc $RC, want 1"
[ "$(COMMENTS 3609)" = 0 ] && ok || bad "P9: a comment was posted on a merged PR"

# ===========================================================================
# P10: observe mode.
RESET
PR 3610 operator hotfix/x deploy
OBSERVE=1 RUN brpp_stop mk-os o-TK-3610 red-twice "$(URL 3610)" - - "why"
[ "$RC" = 0 ] && ok || bad "P10: rc $RC, want 0"
has "$LOGF" "WOULD stop the ladder: a person's PR, left open" && ok || bad "P10: no WOULD line"
[ -s "$H/state/blocked-resolver/mk-os/o-TK-3610.json" ] && bad "P10: a record was written in observe mode" || ok
[ "$(COMMENTS 3610)" = 0 ] && ok || bad "P10: a comment was posted in observe mode"

# ===========================================================================
# P11: an outsider keeps the external belt, with no extra read.
RESET
PR 3611 collaborator-1 hotfix/x deploy
RUN br_close_pr "$(URL 3611)" "closing"
[ "$RC" = 3 ] && ok || bad "P11: rc $RC, want 3"
has "$LOGF" "refused: $(URL 3611) is an external author's PR — never closed by this lane" && ok || bad "P11: the external line changed"
has "$LOGF" "person's PR" && bad "P11: the person belt answered for an outsider" || ok
[ "$(grep -c '^GET' "$T/gh.txt")" = 2 ] && ok || bad "P11: reads $(grep -c '^GET' "$T/gh.txt"), want 2 (state + author)"
# An App PR passes the belt with no extra read either.
RESET
PR 3612 'cromford-builders[bot]' hotfix/x deploy
RUN br_close_pr "$(URL 3612)" "closing"
[ "$RC" = 0 ] && [ "$(CLOSES 3612)" = 1 ] && ok || bad "P11: the App PR was not closed (rc $RC)"
[ "$(grep -c '^GET' "$T/gh.txt")" = 2 ] && ok || bad "P11: the App PR made $(grep -c '^GET' "$T/gh.txt") reads, want 2"

# ===========================================================================
# P12: the driver's three call sites, and BR_OPT_OFF.
D="$DIR/bin/blocked-resolver.sh"
for fn in br_close_pr br_rebuild_fresh br_abandon; do
  n=$(awk -v f="^$fn\\\\(\\\\)" '$0 ~ f {p=1} p && /# BH-9052/ {c++} p && /^}$/ {exit} END {print c+0}' "$D")
  [ "$n" = 1 ] && ok || bad "P12: $fn has $n BH-9052 call lines, want 1"
done
grep -qE '^\s*(fi|done);' <<<"$(grep -E '# BH-9052' "$D")" && bad "P12: a BH-9052 call site is joined to another statement" || ok
blk=$(awk 'index($0,"# blocked-resolver.d (BH-7450)")==1{on=1} on{print} on&&index($0,"done; unset _br_frags")==1{on=0}' "$D")
for off in bh-9052-person-pr none; do
  out=$(env -i PATH="$PATH" H="$DIR" BR_OPT_OFF="$off" bash --norc --noprofile -c '
    say() { :; }; eval "$1"; command -v brpp_stop >/dev/null 2>&1 && echo defined || echo undefined' _ "$blk")
  want=defined; [ "$off" = bh-9052-person-pr ] && want=undefined
  [ "$out" = "$want" ] && ok || bad "P12: BR_OPT_OFF=$off -> brpp_stop $out, want $want"
done

echo "br-person-pr.bh-9052: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
