#!/bin/bash
# tests/mc-comment-once.bh-11379-test.sh — BH-11379 W4 (#9557 item 10): a
# conductor state comment posts once per (PR, state, head sha).
#
#   M1  5 ticks on the same (PR, state, head) -> 1 POST; the mark is a
#       ledgers(kind=commented) row `prcomment <slug>#<num> <state> <head12>`;
#       a wiped state dir with the row present posts nothing; a ledger outage
#       falls to the file mark
#   M2  a new head -> a 2nd POST
#   M3  a new state -> a 2nd POST
#   M4  the mark flipped to `cleared` -> posts again
#   M5  knob MC_COMMENT_ONCE=0 (env or settings row) -> today's path: every
#       call posts, no mark
#   M6  a failed POST passes its rc back and clears the mark; the next call
#       posts (the e2e/dar writers' own retry stands)
#   M7  the real writer mc_dar_comment (bin/merge-conductor.d/bh-10978-*) with
#       its darcmt attempt row lost between ticks -> 1 POST over 3 ticks
#   M8  the real writer pq_red_comment (bin/lib/mc-prequeue.d/red-comment.sh)
#       on one (head, main) twice -> 1 POST; a new main -> a 2nd POST
#   M9  the conductor's tick scope sources the helper
#
# The jobs DB is modelled on disk (the bin/lib/comment-mark.sh test's stub):
# rc 0 row, rc 2 no row, rc 1 when $DB-down exists. The POST is a stub that
# appends to $T/posts; no network.
# Run from anywhere; exit 0 = all pass.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null 2>&1 || { echo "FAIL: jq is required"; exit 1; }
command -v flock >/dev/null 2>&1 || { echo "FAIL: flock is required"; exit 1; }
LIB="$DIR/bin/lib/mc-comment-once.sh"
[ -r "$LIB" ] || { echo "FAIL: bin/lib/mc-comment-once.sh does not exist"; exit 1; }

SLUG=example-org/Mgfy-OS
H1=$(printf 'a%.0s' $(seq 40)); H2=$(printf 'b%.0s' $(seq 40))
M1S=$(printf 'c%.0s' $(seq 40)); M2S=$(printf 'd%.0s' $(seq 40))

export H="$T/h" HARNESS="$T/h" MC_H="$T/h" MC_STATE_DIR="$T/h/state/merge-conductor"
mkdir -p "$H/locks" "$MC_STATE_DIR"
DB="$T/db"; LOG="$T/log"; POSTS="$T/posts"
_db() { printf '%s/%s--%s' "$DB" "$1" "$(printf '%s' "$2" | tr -c 'A-Za-z0-9._-' _)"; }
job_ledger_row() { [ -e "$DB-down" ] && return 1; [ -f "$(_db "$1" "$2")" ] || return 2; cat "$(_db "$1" "$2")"; }
job_ledger_put() {
  [ -e "$DB-down" ] && return 1
  local f; f=$(_db "$1" "$2"); mkdir -p "$DB"
  jq -nc --arg s "$3" --arg d "${4:-}" '{status:$s,detail:$d}' > "$f"
}
rowst() { jq -r .status "$(_db commented "$1")" 2>/dev/null; }
mc_log() { printf '%s\n' "$*" >> "$LOG"; }
lane_knob() { [ -f "$T/knob" ] && cat "$T/knob"; return 0; }
# the POST seam: one line per call; rc from $T/post-rc (default 0)
post() { printf '%s\n' "$*" >> "$POSTS"; return "$(cat "$T/post-rc" 2>/dev/null || echo 0)"; }
gh_rest_comment() { post "gh_rest_comment $*"; }
n() { grep -c . "$POSTS" 2>/dev/null || true; }
reset() { scratch_rm "$DB"; rm -f "$DB-down" "$T/knob" "$T/post-rc"; : > "$POSTS"; : > "$LOG"
          scratch_rm "$MC_STATE_DIR"; mkdir -p "$MC_STATE_DIR"; unset MC_COMMENT_ONCE; }

# shellcheck source=bin/lib/mc-comment-once.sh
. "$LIB" || { echo "FAIL: the helper does not source"; exit 1; }
BF="$T/body"; printf 'hello' > "$BF"
once() { mc_comment_once "$SLUG" 31 "$1" "$2" "$BF"; }

# ── M1 ──────────────────────────────────────────────────────────────────────
reset
for _ in 1 2 3 4 5; do once e2e-red "$H1"; done
[ "$(n)" = 1 ] && ok || bad "M1 5 ticks on one (PR, state, head) give 1 POST (posts: $(n))"
grep -qxF "gh_rest_comment $SLUG 31 $BF" "$POSTS" && ok || bad "M1 the default POST is gh_rest_comment <slug> <num> <body-file> (posts: $(cat "$POSTS"))"
K="prcomment example-org/mgfy-os#31 e2e-red ${H1:0:12}"
[ "$(rowst "$K")" = commented ] && ok || bad "M1 the mark is the ledger row '$K' (status: $(rowst "$K"))"
[ "$(grep -c "^COMMENT_ONCE posted $K\$" "$LOG")" = 1 ] && [ "$(grep -c "^COMMENT_ONCE skip $K\$" "$LOG")" = 4 ] && ok \
  || bad "M1 one posted line and four skip lines (log: $(cat "$LOG"))"
scratch_rm "$MC_STATE_DIR"; mkdir -p "$MC_STATE_DIR"; once e2e-red "$H1"
[ "$(n)" = 1 ] && ok || bad "M1 a wiped state dir with the row present posts nothing (posts: $(n))"
reset; once e2e-red "$H1"; : > "$DB-down"; once e2e-red "$H1"
[ "$(n)" = 1 ] && ok || bad "M1 a ledger outage falls to the file mark, no 2nd POST (posts: $(n))"

# ── M2, M3 ─────────────────────────────────────────────────────────────────
reset; once e2e-red "$H1"; once e2e-red "$H2"; once e2e-red "$H2"
[ "$(n)" = 2 ] && ok || bad "M2 a new head gives a 2nd POST, once (posts: $(n))"
reset; once e2e-red "$H1"; once deploy-author-refused "$H1"; once deploy-author-refused "$H1"
[ "$(n)" = 2 ] && ok || bad "M3 a new state gives a 2nd POST, once (posts: $(n))"

# ── M4 ──────────────────────────────────────────────────────────────────────
reset; once e2e-red "$H1"
job_ledger_put commented "$K" cleared -
once e2e-red "$H1"
[ "$(n)" = 2 ] && ok || bad "M4 a cleared mark posts again (posts: $(n))"
once e2e-red "$H1"
[ "$(n)" = 2 ] && [ "$(rowst "$K")" = commented ] && ok || bad "M4 ...and is marked again after that post (posts: $(n), row: $(rowst "$K"))"

# ── M5 ──────────────────────────────────────────────────────────────────────
reset; export MC_COMMENT_ONCE=0
for _ in 1 2 3; do once e2e-red "$H1"; done
[ "$(n)" = 3 ] && [ -z "$(rowst "$K")" ] && ! grep -q COMMENT_ONCE "$LOG" && ok \
  || bad "M5 env knob 0: every call posts, no mark, no line (posts: $(n), row: $(rowst "$K"))"
reset; echo 0 > "$T/knob"
for _ in 1 2; do once e2e-red "$H1"; done
[ "$(n)" = 2 ] && ok || bad "M5 settings row 0: every call posts (posts: $(n))"
reset; echo 1 > "$T/knob"; export MC_COMMENT_ONCE=0
for _ in 1 2; do once e2e-red "$H1"; done
[ "$(n)" = 1 ] && ok || bad "M5 a settings row 1 wins over env 0 (posts: $(n))"
unset MC_COMMENT_ONCE

# ── M6 ──────────────────────────────────────────────────────────────────────
reset; echo 7 > "$T/post-rc"
RC=0; once e2e-red "$H1" || RC=$?
[ "$RC" = 7 ] && [ "$(rowst "$K")" = cleared ] && [ ! -e "$MC_STATE_DIR/comment-once/${K//[^A-Za-z0-9._-]/_}" ] \
  && grep -q "^COMMENT_ONCE failed $K: POST rc 7" "$LOG" && ok \
  || bad "M6 a failed POST: rc 7 back, mark cleared, one failed line (rc $RC, row $(rowst "$K"), log: $(cat "$LOG"))"
rm -f "$T/post-rc"; RC=0; once e2e-red "$H1" || RC=$?
[ "$RC" = 0 ] && [ "$(n)" = 2 ] && [ "$(rowst "$K")" = commented ] && ok \
  || bad "M6 the next call posts and marks (rc $RC, posts $(n), row $(rowst "$K"))"

# ── M7 — the real writer mc_dar_comment ────────────────────────────────────
reset
ATT="$T/attempts"; : > "$ATT"
mc_attempt_has() { grep -qxF "$1" "$ATT"; }
mc_attempt_put() { printf '%s\n' "$1" >> "$ATT"; }
mc_issue_comment() { post "mc_issue_comment $1 $2"; }
# shellcheck source=bin/merge-conductor.d/bh-10978-deploy-author-refused.sh
. "$DIR/bin/merge-conductor.d/bh-10978-deploy-author-refused.sh" || bad "M7 the dar fragment does not source"
KEY="$SLUG#31"; NUM=31; HEAD="$H1"; ACTIONS=1; KILL=0
for _ in 1 2 3; do mc_dar_comment "refused"; : > "$ATT"; done
[ "$(n)" = 1 ] && grep -qxF "mc_issue_comment $SLUG 31" "$POSTS" && ok \
  || bad "M7 mc_dar_comment with its darcmt row lost every tick: 1 POST over 3 ticks (posts: $(cat "$POSTS"))"
HEAD="$H2"; mc_dar_comment "refused"
[ "$(n)" = 2 ] && ok || bad "M7 a new head: the writer posts again (posts: $(n))"
reset; : > "$ATT"; HEAD="$H1"; echo 9 > "$T/post-rc"; mc_dar_comment "refused"
rm -f "$T/post-rc"; mc_dar_comment "refused"
[ "$(n)" = 2 ] && grep -qxF "darcmt $KEY $H1" "$ATT" && ok \
  || bad "M7 a failed POST is tried again next tick, then darcmt is written (posts: $(n), attempts: $(cat "$ATT"))"

# ── M8 — the real writer pq_red_comment ────────────────────────────────────
reset
gh_rest() { post "gh_rest $*"; }
mc_use_token() { :; }
# shellcheck source=bin/lib/mc-prequeue.d/red-comment.sh
. "$DIR/bin/lib/mc-prequeue.d/red-comment.sh" || bad "M8 red-comment.sh does not source"
PQ="$T/pq"; printf '### INV-1\nFAIL: x\n' > "$PQ.fail"
pq_red_comment "$SLUG" 31 "https://github.com/$SLUG/pull/31" "$H1" "$M1S" "$PQ"
pq_red_comment "$SLUG" 31 "https://github.com/$SLUG/pull/31" "$H1" "$M1S" "$PQ"
[ "$(n)" = 1 ] && grep -q "^gh_rest POST repos/$SLUG/issues/31/comments -F body=@" "$POSTS" && ok \
  || bad "M8 pq_red_comment on one (head, main) twice: 1 POST through its own gh_rest (posts: $(cat "$POSTS"))"
[ "$(rowst "prcomment example-org/mgfy-os#31 prequeue-red-${M1S:0:12} ${H1:0:12}")" = commented ] && ok \
  || bad "M8 the key carries the main sha as part of the state"
pq_red_comment "$SLUG" 31 "https://github.com/$SLUG/pull/31" "$H1" "$M2S" "$PQ"
[ "$(n)" = 2 ] && ok || bad "M8 a new main gives a 2nd POST (posts: $(n))"

# ── M9 — the conductor loads the helper ────────────────────────────────────
grep -qE '^\[ -r "\$H/bin/lib/mc-comment-once.sh" \] && \. "\$H/bin/lib/mc-comment-once.sh"$' "$DIR/bin/merge-conductor.sh" && ok \
  || bad "M9 bin/merge-conductor.sh sources bin/lib/mc-comment-once.sh in its tick scope"

echo "mc-comment-once: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
