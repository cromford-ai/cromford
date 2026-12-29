#!/bin/bash
# bin/nightly-ticket.sh <verdict-dir> — a red nightly run OPENS TICKETS
# (2026-09-28, the nightly tier; one issue per failing suite since BH-6838).
#
# .github/workflows/harness-nightly.yml calls this whenever the nightly run on
# main is red. A nightly red never blocks a merge: it files the red where the
# fleet's work comes from — issues on this repository.
#
# ONE ISSUE PER FAILING SUITE (BH-6838). It reads the shard logs the nightly
# shards upload next to their verdicts (`shard-<i>.log`,
# bin/test-trace-safety.sh --gate output). A `--- <suite> rc=<n> <s>s` line
# with n != 0, in the log of a shard that left its verdict (`shard-<i>.txt`),
# is a failed suite. For each one, sorted:
#   - the ticket is found and filed through the filer seam (BH-11535):
#     `trk_file_once` in bin/lib/trk-file.sh, called by nt_file. It searches
#     the OPEN issues by title (`Nightly: <suite> red on main`, exact match) and
#     reads each match's body for the marker `<!-- harness-nightly-red:<suite> -->`.
#     Found: one comment (sha, run url, range) on that issue. Not found: a new
#     issue with that title, labelled ai-build, whose body has the run url, the
#     sha, the range NT_LAST_GREEN..NT_SHA with its compare link, at most 30
#     commit subjects of that range (local `git log`, NT_GIT_DIR or the cwd;
#     said when it cannot be read) and the suite's log tail. The create
#     searches again first (a live trk_file_once), so a ticket that appeared
#     since the dry search gets the comment, never a second issue.
#   - no OPEN ticket, but the newest closed one with that title and marker was
#     closed by a green night (BH-11924): it is opened again, as the App, with a
#     `Red again` comment, and gets ai-build back if it lost it. The proof is a
#     bot comment with `<!-- harness-nightly-green:<suite> -->`
#     (bin/nightly-close.sh) at most one hour before its closed_at. A ticket
#     that a person or a merged PR closed gets a new issue, as before. A closed
#     ticket or thread that cannot be read is `skipped-unreadable`; a refused
#     reopen files nothing and exits 1. NIGHTLY_AUTO_CLOSE=0 turns this off.
#   - NT_SEARCH_PACE_S (default 2) seconds pass between two seam calls (nt_pace),
#     so a mass-red night stays under GitHub's search limit.
#   - at most NT_MAX_NEW (default 10) new issues a run. A suite past the cap is
#     an `over-cap` row, listed on the run-level ticket.
#   - a search that is not a clean read is a `skipped-unreadable` row: nothing
#     is filed for that suite (no blind create, no blind comment). The suite is
#     named on the run-level ticket.
# With no NT_LAST_GREEN the range is `<sha>~20..<sha>`, and the body says so.
#
# NOT a per-suite red (the negative list): a `--- <suite> rc=0` line; a suite
# with ANY rc=0 line (it passed on a retry); a failed line in the log of a shard
# that left no verdict (cancelled, timed out: that shard is named on the
# run-level ticket instead); a trace line that is not `HIT `.
#
# THE RUN-LEVEL TICKET keeps the old marker `<!-- harness-nightly-red -->` and
# title, and is filed through the same seam (nt_file: an open one gets a
# comment) only when the run has a red
# that is not a suite: a failed plan, a shard with no verdict, a trace HIT, a
# red strict ratchet pass (strict.md, quoted whole), a red nightly lint pass
# (lints.md, quoted whole), an over-cap or unsearchable suite, or a red run
# with no failing suite to blame (never goes quiet).
#
# Every decision is one row in <verdict-dir>/ticket-requests.tsv (rewritten
# each run): `suite<TAB>range<TAB>action<TAB>url`, action one of
# new|comment|reopened|over-cap|skipped-unreadable|run-level, url `-` when none (the
# run-level row's suite is `-`). A row is written AFTER GitHub answers; a
# refused create or comment writes no row. stderr ends with
# `nightly-ticket: filed <k> new, <c> comments, <o> over cap`.
#
# THE REPORT TRACKING ISSUE (BH-10020). <verdict-dir>/payload-pin.md holds the
# findings of the nightly payload-pin report (rc 1, never red). When it is not
# empty, ONE open issue with the marker `<!-- harness-nightly-report:payload-pin -->`
# gets a comment with tonight's findings, or a new issue `Nightly: payload-pin
# findings on main` is opened (labelled ai-build, as the App, like the others).
# tsv row: `payload-pin-report<TAB>range<TAB>new|comment|skipped-unreadable<TAB>url`.
# NT_RED=0 (the verdict job's green night with a report) files ONLY this: no
# per-suite issue and no run-level ticket. Unset or 1 is a red night, as before.
#
# Environment: NT_REPO (owner/name), NT_RUN_URL, NT_SHA, NT_LAST_GREEN (sha of
# the last green nightly; empty = none recorded), NT_MAX_NEW, NT_PLAN_RESULT,
# NT_STRICT_RESULT, NT_PLAN_N (the shard count the plan published),
# NT_GIT_DIR (the checkout for the commit subjects; default the cwd),
# NT_SERVER_URL (default https://github.com), NT_GH (the gh binary; the test
# seam), GH_TOKEN (the workflow's own token — issues: write, nothing else),
# NT_APP_TOKEN (the harness App installation token, cromford[bot]).
# The create call and its label call run as NT_APP_TOKEN when it is set, so the
# `labeled ai-build` actor is one the trigger-actor gate accepts
# (bin/lib/trigger-actor.sh); the workflow token's actor, github-actions[bot],
# is refused there. Reads and comments keep GH_TOKEN. With NT_APP_TOKEN empty
# no issue is opened (BH-8272): a create as GH_TOKEN would carry a label the
# gate ignores, so stderr says so once (one ::error:: under Actions), the
# create is refused, and the script exits 1. Comments on open issues still post.
# NT_MAX_NEW and NT_SEARCH_PACE_S (whole seconds; 0 is off; anything else is
# the default 2 with one stderr line) are workflow envs with these code
# defaults: settings rows are not readable inside a GitHub workflow.
# A new issue is opened labelled `ai-build` (BH-3411); a comment on an open one
# never adds or re-adds the label, so a ticket a person unlabelled stays so.
# rc 0 when every needed ticket was filed or updated, 1 when GitHub refused a
# read the run-level ticket needed or any write (including a new issue that
# could not be labelled ai-build), 2 on usage.
set -uo pipefail
VDIR="${1:-}"
[ -n "$VDIR" ] || { echo "nightly-ticket: usage: $0 <verdict-dir>" >&2; exit 2; }
REPO="${NT_REPO:-}"
[ -n "$REPO" ] || { echo "nightly-ticket: NT_REPO is not set" >&2; exit 2; }
GH="${NT_GH:-gh}"
MARK="<!-- harness-nightly-red -->"
TITLE="Nightly test tier is red on main"
SHA="${NT_SHA:-main}"
SERVER="${NT_SERVER_URL:-https://github.com}"
MAX_NEW="${NT_MAX_NEW:-10}"
case "$MAX_NEW" in
  ''|*[!0-9]*) echo "nightly-ticket: NT_MAX_NEW='$MAX_NEW' is not an integer; using the default 10" >&2; MAX_NEW=10 ;;
esac
MAX_NEW=$((10#$MAX_NEW))
# NT_SEARCH_PACE_S (BH-11535): seconds between two filer-seam calls, so a
# mass-red night stays under GitHub's search limit (30 requests a minute a
# token). A workflow env with this code default, like NT_MAX_NEW; 0 is off.
PACE="${NT_SEARCH_PACE_S:-2}"
case "$PACE" in
  *[!0-9]*) echo "nightly-ticket: NT_SEARCH_PACE_S='$PACE' is not a whole number of seconds; using the default 2" >&2; PACE=2 ;;
esac
PACE=$((10#$PACE))
if [ -n "${NT_LAST_GREEN:-}" ]; then FROM="$NT_LAST_GREEN"; FALLBACK=0
else FROM="$SHA~20"; FALLBACK=1
fi
RANGE="$FROM..$SHA"
COMPARE="$SERVER/$REPO/compare/$FROM...$SHA"
REQ="$VDIR/ticket-requests.tsv"
mkdir -p "$VDIR" 2>/dev/null; : > "$REQ" 2>/dev/null || { echo "nightly-ticket: cannot write $REQ" >&2; exit 2; }
WORK=$(mktemp -d "${TMPDIR:-/tmp}/nightly-ticket.XXXXXX") || { echo "nightly-ticket: no temp dir" >&2; exit 2; }
trap 'rm -rf "$WORK"' EXIT
RC=0
RED_RUN="${NT_RED:-1}"
row() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:--}" >> "$REQ"; }

# ── the filer seam (BH-11535, BH-10020) ─────────────────────────────────────
# bin/lib/trk-file.sh (which loads tracker.sh and gh-rest.sh) for the tickets,
# bin/lib/tracker/github-issues.sh for the report issue. NT_GH (the test seam)
# is the gh that gh_rest calls too. The seam's ETag cache and quota ledger live
# under $HARNESS/state; a runner has no harness, so they go to this run's temp.
export HARNESS="${HARNESS:-$WORK/harness}"
NT_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib"
# shellcheck source=bin/lib/trk-file.sh
[ -r "$NT_LIB/trk-file.sh" ] && . "$NT_LIB/trk-file.sh"
# shellcheck source=bin/lib/tracker/github-issues.sh
[ -r "$NT_LIB/tracker/github-issues.sh" ] && . "$NT_LIB/tracker/github-issues.sh"
if ! command -v trk_file_once >/dev/null 2>&1 || ! command -v tracker_comment >/dev/null 2>&1 \
   || ! command -v gh_rest >/dev/null 2>&1 || ! command -v trk_gh_create >/dev/null 2>&1; then
  echo "nightly-ticket: the filer seam ($NT_LIB/trk-file.sh, tracker/github-issues.sh) did not load; nothing filed" >&2
  exit 1
fi
if [ "$GH" != gh ]; then gh() { "$GH" "$@"; }; fi

# nt_pace — before every trk_file_once call after the first in the run.
NT_SEAM_CALLS=0
nt_pace() {
  if [ "$NT_SEAM_CALLS" -gt 0 ] && [ "$PACE" -gt 0 ]; then sleep "$PACE"; fi
  NT_SEAM_CALLS=$((NT_SEAM_CALLS + 1))
}

# ── read the shard logs ─────────────────────────────────────────────────────
# $WORK/lines: <suite> <rc> <shard> <finished 1|0>, one per `--- ` line.
: > "$WORK/lines"
for f in "$VDIR"/shard-*.log; do
  [ -e "$f" ] || continue
  i="${f##*/shard-}"; i="${i%.log}"
  fin=0; [ -r "$VDIR/shard-$i.txt" ] && fin=1
  sed -n 's/^--- \(tests\/[A-Za-z0-9._/-]*\) rc=\([0-9][0-9]*\)\( .*\)\{0,1\}$/\1 \2/p' "$f" \
    | while read -r s r; do printf '%s %s %s %s\n' "$s" "$r" "$i" "$fin"; done >> "$WORK/lines"
done
PASSED=$(awk '$2 == 0 { print $1 }' "$WORK/lines" | LC_ALL=C sort -u)
notpassed() { awk 'NR == FNR { p[$1] = 1; next } !($1 in p)' <(printf '%s\n' "$PASSED") -; }
# A failed suite: nonzero in a finished shard, never green. First shard wins.
awk '$2 != 0 && $4 == 1' "$WORK/lines" | notpassed | LC_ALL=C sort -k1,1 -s | awk '!seen[$1]++' > "$WORK/failed"
# Nonzero only in a shard that did not finish: named on the run-level ticket.
awk '$2 != 0 && $4 == 0' "$WORK/lines" | notpassed \
  | awk 'NR == FNR { f[$1] = 1; next } !($1 in f)' "$WORK/failed" - | LC_ALL=C sort -u -k1,1 > "$WORK/unfinished"
HITS=$(cat "$VDIR"/shard-*.log 2>/dev/null | sed -n 's/^HIT \([^ ]*\) .*/\1/p' | LC_ALL=C sort -u)
MISSING=""
N="${NT_PLAN_N:-0}"; case "$N" in ''|*[!0-9]*) N=0 ;; esac
for ((i = 0; i < N; i++)); do
  [ -r "$VDIR/shard-$i.txt" ] || MISSING="$MISSING $i"
done
for f in "$VDIR"/shard-*.log; do
  [ -e "$f" ] || continue
  i="${f##*/shard-}"; i="${i%.log}"
  [ -r "$VDIR/shard-$i.txt" ] && continue
  case " $MISSING " in *" $i "*) ;; *) MISSING="$MISSING $i" ;; esac
done

# log_tail <shard> <suite> — the suite's own output: the lines after its `---`
# line up to the next suite or the scan's summary, last 40, 300 chars a line.
log_tail() {
  awk -v s="$2" '
    index($0, "--- " s " rc=") == 1 { on = 1; next }
    on && (/^--- tests\// || /^TRACE: / || /^GATE: /) { on = 0 }
    on { print }' "$VDIR/shard-$1.log" 2>/dev/null | tail -n 40 | cut -c1-300 | sed 's/```/'"'''"'/g'
}

# The commit subjects of the range, read once.
COMMITS=""; COMMITS_OK=0; TOTAL=""
GITDIR="${NT_GIT_DIR:-.}"
if COMMITS=$(git -C "$GITDIR" log --format='%h %s' -n 30 --end-of-options "$RANGE" -- 2>/dev/null); then
  COMMITS_OK=1
  TOTAL=$(git -C "$GITDIR" rev-list --count --end-of-options "$RANGE" -- 2>/dev/null) || TOTAL=""
fi

range_text() {
  printf 'Range: `%s` (%s)\n' "$RANGE" "$COMPARE"
  [ "$FALLBACK" = 0 ] || printf 'No green nightly is recorded (NT_LAST_GREEN is empty), so the range is the 20 commits before `%s`.\n' "$SHA"
}

# wgh <gh args> — the two writes that set the label actor: as the App when
# NT_APP_TOKEN is set. Without it, no gh call and rc 1 (BH-8272): an issue the
# workflow token opens is labelled by github-actions[bot], which the
# trigger-actor gate refuses, so it would wait for nobody. The refusal prints
# once per run (a marker file, because create runs in a command substitution).
# A refused App call is not retried as the workflow token either.
wgh() {
  if [ -n "${NT_APP_TOKEN:-}" ]; then GH_TOKEN="$NT_APP_TOKEN" "$GH" "$@"; return; fi
  if [ ! -e "$WORK/app-token-refused" ]; then
    : > "$WORK/app-token-refused"
    echo "nightly-ticket: no App token; refusing to file a ticket the trigger-actor gate would ignore" >&2
    [ "${GITHUB_ACTIONS:-}" = true ] && echo "::error::nightly-ticket: no App token; refusing to file a ticket the trigger-actor gate would ignore" >&2
  fi
  return 1
}

# nt_reopen <title> <marker> <comment-file> — the ticket a green night closed is
# opened again (BH-11924, the header). rc 0: decided, NT_ACT is set. rc 1: there
# is no such ticket, so the caller goes on to the create. It runs before the cap:
# a reopen is not a new issue.
NT_GREEN_WINDOW_S=3600   # a constant: the green marker must be at most this long before the close (one nightly-close run)
nt_reopen() {
  local title="$1" mk="$2" cf="$3" suite rows id at since gf="$WORK/nt-green" rf="$WORK/nt-closed"
  case "$mk" in "<!-- harness-nightly-red:"*" -->") suite="${mk#<!-- harness-nightly-red:}"; suite="${suite% -->}" ;; *) return 1 ;; esac
  [ "${NIGHTLY_AUTO_CLOSE:-1}" != 0 ] && [ "${TRK_ADAPTER:-github-issues}" = github-issues ] || return 1
  nt_pace
  rows=$(tracker_search "$title" 2>/dev/null) || { NT_ACT=unreadable; return 0; }
  id=$(jq -r --arg t "$title" '[.[] | select(.state == "closed" and .title == $t) | .id | tonumber] | max // empty' <<<"$rows" 2>/dev/null)
  [ -n "$id" ] || return 1
  TRK_SLUG="$REPO" trk_gh_issue_raw "$id" > "$rf" 2>/dev/null || { NT_ACT=unreadable; return 0; }
  jq -e --arg m "$mk" '.state == "closed" and ((.body // "") | contains($m))' "$rf" >/dev/null 2>&1 || return 1
  at=$(date -u -d "$(jq -r '.closed_at // empty' "$rf")" +%s 2>/dev/null) && [ -n "$at" ] || return 1
  since=$(date -u -d "@$((at - NT_GREEN_WINDOW_S))" +%Y-%m-%dT%H:%M:%SZ)
  TRK_SLUG="$REPO" trk_gh_comments_since "$id" "$since" > "$gf" 2>/dev/null \
    && jq -e 'type == "array"' "$gf" >/dev/null 2>&1 || { NT_ACT=unreadable; return 0; }
  jq -e --arg m "<!-- harness-nightly-green:$suite -->" 'any(.[]; .user.type == "Bot" and ((.body // "") | contains($m)))' "$gf" >/dev/null 2>&1 || return 1
  NT_NUM="$id"; NT_URL="$SERVER/$REPO/issues/$id"
  if [ -z "${NT_APP_TOKEN:-}" ]; then wgh; NT_ACT=refused; return 0; fi
  if ! GH_TOKEN="$NT_APP_TOKEN" TRK_SLUG="$REPO" trk_gh_transition "$id" open >/dev/null 2>&1; then NT_ACT=reopen-failed; return 0; fi
  NT_ACT=reopened
  sed '1s/^Still red on/Red again on/' "$cf" > "$WORK/nt-again.md"
  TRK_SLUG="$REPO" trk_gh_comment "$id" "$WORK/nt-again.md" >/dev/null 2>&1 \
    || { echo "nightly-ticket: reopened #$id but the comment was refused" >&2; RC=1; }
  jq -e '[.labels[]? | if type == "object" then .name else . end] | index("ai-build") != null' "$rf" >/dev/null 2>&1 \
    || GH_TOKEN="$NT_APP_TOKEN" TRK_SLUG="$REPO" trk_gh_label_add "$id" ai-build >/dev/null 2>&1 || NT_LM=ai-build
  return 0
}

# nt_file <title> <marker> <body-file> <comment-file> <cap 0|1> — one ticket
# through the filer seam (bin/lib/trk-file.sh, BH-11535). The ticket is the
# open issue whose title EQUALS <title> and whose body holds <marker>.
#   Step A: a dry trk_file_once as GH_TOKEN (the workflow token): a title
#   search and the marker read of each match, no write. A match gets
#   <comment-file> through tracker_comment, as the workflow token.
#   No match: with <cap> 1, a run that already opened NT_MAX_NEW is over cap.
#   No NT_APP_TOKEN: wgh refuses (BH-8272), no create.
#   Step B: a live trk_file_once as NT_APP_TOKEN: it searches again, then
#   creates once, labelled ai-build (the label added once when GitHub dropped
#   it). A ticket that appeared between A and B gets the comment instead.
# Not in $( ): the tracker context trk_file_once sets stays in this shell for
# tracker_comment. Sets NT_ACT (comment|comment-failed|new|reopened|
# reopen-failed|overcap|refused|unreadable|failed), NT_NUM, NT_URL, NT_LM (labels the seam could not add).
nt_file() {
  local title="$1" mk="$2" bf="$3" cf="$4" cap="$5" tf="$WORK/nt-title" o="$WORK/nt-out" rc=0 act id
  NT_ACT=failed; NT_NUM=""; NT_URL=""; NT_LM=""
  printf '%s\n' "$title" > "$tf"
  nt_pace
  TRK_DRY=1 trk_file_once "$REPO" "$title" "$tf" "$bf" --exact --marker "$mk" --label ai-build \
    > "$o" 2> "$WORK/nt-err" < /dev/null || rc=$?
  act=$(jq -r '.action // empty' "$o" 2>/dev/null)
  if [ "$rc" != 0 ] || { [ "$act" != existing ] && [ "$act" != would-create ]; }; then NT_ACT=unreadable; return 0; fi
  if [ "$act" = would-create ]; then
    nt_reopen "$title" "$mk" "$cf" && return 0
    if [ "$cap" = 1 ] && [ "$NEWN" -ge "$MAX_NEW" ]; then NT_ACT=overcap; return 0; fi
    if [ -z "${NT_APP_TOKEN:-}" ]; then wgh; NT_ACT=refused; return 0; fi
    nt_pace
    rc=0
    GH_TOKEN="$NT_APP_TOKEN" trk_file_once "$REPO" "$title" "$tf" "$bf" --exact --marker "$mk" --label ai-build \
      > "$o" 2> "$WORK/nt-err" < /dev/null || rc=$?
    act=$(jq -r '.action // empty' "$o" 2>/dev/null)
    [ "$rc" = 0 ] || act=""
  fi
  id=$(jq -r '.id // empty' "$o" 2>/dev/null)
  case "$id" in ''|*[!0-9]*) NT_ACT=failed; return 0 ;; esac
  NT_NUM="$id"; NT_URL="$SERVER/$REPO/issues/$id"
  case "$act" in
    existing)
      if tracker_comment "$id" "$cf" >/dev/null 2>&1; then NT_ACT=comment; else NT_ACT=comment-failed; fi ;;
    created)
      NT_ACT=new
      NT_LM=$(jq -r '(.labelsMissing // []) | join(",")' "$o" 2>/dev/null) ;;
    *) NT_ACT=failed ;;
  esac
  return 0
}

# ── one issue per failing suite ─────────────────────────────────────────────
NEWN=0; COMN=0; OVER=0
: > "$WORK/overcap"; : > "$WORK/unreadable"; : > "$WORK/done"
while read -r SUITE SRC SHARD _; do
  [ -n "$SUITE" ] || continue
  SMARK="<!-- harness-nightly-red:$SUITE -->"
  {
    printf 'Still red on `%s`: `%s` (rc %s).\n\n' "$SHA" "$SUITE" "$SRC"
    printf 'Run: %s\n' "${NT_RUN_URL:-(no run url)}"
    range_text
  } > "$WORK/comment.md"
  {
    printf '%s\n' "$SMARK"
    printf 'The nightly run on main is red for `%s` (rc %s) on `%s`.\n\n' "$SUITE" "$SRC" "$SHA"
    printf 'Run: %s\n' "${NT_RUN_URL:-(no run url)}"
    range_text
    printf '\n'
    if [ "$COMMITS_OK" = 1 ] && [ -n "$COMMITS" ]; then
      if [ -n "$TOTAL" ] && [ "$TOTAL" -gt 30 ] 2>/dev/null; then printf 'Commits in the range (the newest 30 of %s):\n' "$TOTAL"
      else printf 'Commits in the range:\n'
      fi
      printf '%s\n' "$COMMITS" | sed 's/^/- /'
    else
      printf 'The commit subjects of `%s` could not be read from the checkout (shallow clone or unknown sha); open the compare link.\n' "$RANGE"
    fi
    printf '\nLog tail (shard %s):\n```\n' "$SHARD"
    log_tail "$SHARD" "$SUITE"
    printf '```\n\nFix the suite or the code. A nightly red never blocks a merge; this issue is the only place it shows up.\n'
  } > "$WORK/suite.md"
  nt_file "Nightly: $SUITE red on main" "$SMARK" "$WORK/suite.md" "$WORK/comment.md" 1
  case "$NT_ACT" in
    unreadable)
      echo "nightly-ticket: the open-issue search for $SUITE did not read cleanly; nothing filed for it" >&2
      row "$SUITE" "$RANGE" skipped-unreadable -
      printf '%s (rc %s)\n' "$SUITE" "$SRC" >> "$WORK/unreadable" ;;
    comment)
      row "$SUITE" "$RANGE" comment "$NT_URL"
      COMN=$((COMN + 1))
      echo "nightly-ticket: updated #$NT_NUM"
      printf '%s (rc %s): comment on %s\n' "$SUITE" "$SRC" "$NT_URL" >> "$WORK/done" ;;
    comment-failed)
      echo "nightly-ticket: could not comment on #$NT_NUM for $SUITE" >&2; RC=1 ;;
    reopened)
      row "$SUITE" "$RANGE" reopened "$NT_URL"
      COMN=$((COMN + 1))
      echo "nightly-ticket: reopened #$NT_NUM"
      printf '%s (rc %s): opened again %s\n' "$SUITE" "$SRC" "$NT_URL" >> "$WORK/done"
      [ -z "$NT_LM" ] || { echo "nightly-ticket: reopened #$NT_NUM but could not label it ai-build" >&2; RC=1; } ;;
    reopen-failed)
      echo "nightly-ticket: could not reopen #$NT_NUM for $SUITE; no second ticket was filed" >&2; RC=1 ;;
    overcap)
      printf '%s (rc %s)\n' "$SUITE" "$SRC" >> "$WORK/overcap" ;;
    new)
      row "$SUITE" "$RANGE" new "$NT_URL"
      NEWN=$((NEWN + 1))
      printf '%s (rc %s): new %s\n' "$SUITE" "$SRC" "$NT_URL" >> "$WORK/done"
      if [ -n "$NT_LM" ]; then
        echo "nightly-ticket: opened #$NT_NUM but could not label it ai-build" >&2; RC=1
      else
        echo "nightly-ticket: opened #$NT_NUM"
      fi ;;
    *) # refused (no App token; wgh said so once) or a create the tracker refused
      echo "nightly-ticket: could not open an issue on $REPO for $SUITE" >&2; RC=1 ;;
  esac
done < "$WORK/failed"
OVER=$(grep -c . "$WORK/overcap")

# ── the run-level ticket ────────────────────────────────────────────────────
PLAN_OK=1; [ "${NT_PLAN_RESULT:-success}" = success ] || PLAN_OK=0
STRICT_RED=0; { [ -s "$VDIR/strict.md" ] || [ "${NT_STRICT_RESULT:-success}" != success ]; } && STRICT_RED=1
NEED=0
{ [ "$PLAN_OK" = 0 ] || [ -n "$MISSING$HITS" ] || [ "$STRICT_RED" = 1 ] || [ -s "$VDIR/lints.md" ] \
  || [ -s "$WORK/overcap" ] || [ -s "$WORK/unreadable" ] || [ ! -s "$WORK/failed" ]; } && NEED=1

# A green night (NT_RED=0) reached here only for the report: no run-level ticket.
[ "$RED_RUN" = 0 ] && NEED=0

if [ "$NEED" = 1 ]; then
  BODY_FILE="$WORK/run.md"
  {
    printf '%s\n' "$MARK"
    printf 'The nightly run on main failed on `%s`.\n\n' "$SHA"
    printf 'Run: %s\n' "${NT_RUN_URL:-(no run url)}"
    range_text
    printf '\n'
    if [ -s "$WORK/done" ]; then
      printf 'Failing suites with their own issue:\n'; sed 's/^\([^ ]*\) (rc/- `\1` (rc/' "$WORK/done"; printf '\n'
    fi
    if [ -s "$WORK/overcap" ]; then
      printf 'Failing suites over the cap of %s new issues a run (NT_MAX_NEW), not filed tonight:\n' "$MAX_NEW"
      sed 's/^\([^ ]*\) (rc/- `\1` (rc/' "$WORK/overcap"; printf '\n'
    fi
    if [ -s "$WORK/unreadable" ]; then
      printf 'Failing suites whose open-issue search did not read cleanly, so nothing was filed for them:\n'
      sed 's/^\([^ ]*\) (rc/- `\1` (rc/' "$WORK/unreadable"; printf '\n'
    fi
    if [ -s "$WORK/unfinished" ]; then
      printf 'Failed in a shard that did not finish (not filed per suite):\n'
      awk '{ printf "- `%s` (rc %s, shard %s)\n", $1, $2, $3 }' "$WORK/unfinished"; printf '\n'
    fi
    if [ -n "$HITS" ]; then
      printf 'Trace hits (a test deleted or redirected outside a temp root):\n'; printf '%s\n' "$HITS" | sed 's/^/- `/; s/$/`/'; printf '\n'
    fi
    if [ -s "$VDIR/strict.md" ]; then
      printf 'Strict ratchets (the whole tree against its baseline; catalog/nightly-strict.txt):\n\n'; cat "$VDIR/strict.md"; printf '\n'
    elif [ "${NT_STRICT_RESULT:-success}" != success ]; then
      printf 'The strict ratchet pass did not succeed (%s) and left no summary.\n\n' "${NT_STRICT_RESULT:-}"
    fi
    if [ -s "$VDIR/lints.md" ]; then
      printf 'Nightly lints (the strict lints that no longer block a PR):\n\n'; cat "$VDIR/lints.md"; printf '\n'
    fi
    [ "$PLAN_OK" = 1 ] || printf 'The plan job did not succeed (%s), so no suite ran.\n\n' "${NT_PLAN_RESULT:-}"
    [ -z "$MISSING" ] || printf 'Shard(s)%s left no verdict: the job died, timed out or was cancelled before its scan finished.\n\n' "$MISSING"
    if [ ! -s "$WORK/failed" ] && [ -z "$HITS$MISSING" ] && [ "$PLAN_OK" = 1 ] \
       && [ "$STRICT_RED" = 0 ] && [ ! -s "$VDIR/lints.md" ]; then
      printf 'No failing suite could be read from the shard logs; open the run.\n\n'
    fi
    printf 'A nightly red never blocks a merge, so this ticket is the only place this red shows up. Fix the suite or the code.\n'
  } > "$BODY_FILE"

  # The run-level ticket goes through the same filer seam as a suite (nt_file,
  # BH-11535): a title search for TITLE, the marker read of each match, a
  # comment on the match, else one create as the App. No cap applies to it.
  RURL=""; RNUM=""
  nt_file "$TITLE" "$MARK" "$BODY_FILE" "$BODY_FILE" 0
  RNUM="$NT_NUM"
  case "$NT_ACT" in
    unreadable)
      echo "nightly-ticket: could not list the open issues of $REPO" >&2; RC=1 ;;
    comment)
      RURL="$NT_URL"; echo "nightly-ticket: updated #$RNUM" ;;
    comment-failed)
      echo "nightly-ticket: could not comment on #$RNUM" >&2; RC=1 ;;
    new)
      RURL="$NT_URL"
      if [ -n "$NT_LM" ]; then echo "nightly-ticket: opened #$RNUM but could not label it ai-build" >&2; RC=1
      else echo "nightly-ticket: opened #$RNUM"
      fi ;;
    *) # refused (no App token; wgh said so once) or a create the tracker refused
      echo "nightly-ticket: could not open an issue on $REPO" >&2; RC=1 ;;
  esac
  [ -z "$RURL" ] || row - "$RANGE" run-level "$RURL"
  # Over-cap rows point at the run-level ticket that lists them, written after
  # GitHub answered for it (`-` when it refused).
  while read -r s _; do [ -n "$s" ] && row "$s" "$RANGE" over-cap "${RURL:--}"; done < "$WORK/overcap"
fi

# ── the report tracking issue (BH-10020) ────────────────────────────────────
# Its read, comment and create go through the tracker seam (BH-7919):
# bin/lib/tracker/github-issues.sh, gh_rest underneath, sourced at the top.
RPMARK="<!-- harness-nightly-report:payload-pin -->"
RPTITLE="Nightly: payload-pin findings on main"

# pp_find <out> — the open issue carrying RPMARK into <out> (empty: none),
# every page of ALL open issues, any labels: a split keeps the parent open and
# takes ai-build off it (bin/lib/fc-issues.sh), so a labelled-only read would
# open a new issue every night. THE RULE: the oldest (lowest number) marked
# issue that is not a split child; a child (a `Part of #N` line,
# bin/lib/file-children.sh) may have copied the marker. Only children carry
# it: the oldest child. rc 1 on a page that did not read cleanly.
pp_find() {
  local page=1 raw="$WORK/pp-page.json" all="$WORK/pp-marked" n
  : > "$1"; : > "$all"
  while :; do
    TRK_SLUG="$REPO" trk_gh_open_issue_page "$page" > "$raw" || return 1
    n=$(jq -e 'if type == "array" then length else error("not a list") end' "$raw" 2>/dev/null) || return 1
    # <child 0|1> <number>, so a plain sort puts non-children first, oldest first.
    jq -r --arg m "$RPMARK" '.[] | select(.pull_request == null) | select((.body // "") | contains($m))
      | "\(if ((.body // "") | test("(^|\n)Part of #[0-9]+")) then 1 else 0 end) \(.number)"' \
      "$raw" >> "$all" 2>/dev/null || return 1
    [ "$n" -lt 100 ] && break
    page=$((page + 1))
  done
  sort -k1,1n -k2,2n "$all" | awk 'NR == 1 { print $2 }' > "$1"
}

# pp_create <body-file> <out> — open the report issue labelled ai-build AS THE
# APP (the trigger-actor gate, BH-8272), number into <out>. GitHub drops labels
# on create for a caller without push access, so the answer is read and a
# dropped label is added once. rc 1 no issue; rc 3 opened but not labelled.
pp_create() {
  local req="$WORK/pp-req.json" resp="$WORK/pp-resp.json" num
  : > "$2"
  [ -n "${NT_APP_TOKEN:-}" ] || { wgh; return 1; }
  jq -n --arg t "$RPTITLE" --rawfile b "$1" '{title: $t, body: $b, labels: ["ai-build"]}' > "$req" 2>/dev/null || return 1
  GH_TOKEN="$NT_APP_TOKEN" TRK_SLUG="$REPO" trk_gh_create "$req" "$resp" || return 1
  num=$(jq -r '.number // empty' "$resp" 2>/dev/null)
  case "$num" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "$num" > "$2"
  jq -e '[.labels[]?.name] | index("ai-build") != null' "$resp" >/dev/null 2>&1 && return 0
  GH_TOKEN="$NT_APP_TOKEN" TRK_SLUG="$REPO" trk_gh_label_add "$num" ai-build || return 3
  return 0
}

if [ -s "$VDIR/payload-pin.md" ]; then
  head -n 50 "$VDIR/payload-pin.md" | cut -c1-300 | sed 's/```/'"'''"'/g' > "$WORK/pp-findings"
  PPN=$(grep -c . "$VDIR/payload-pin.md")
  if ! pp_find "$WORK/pp-num"; then
    echo "nightly-ticket: the open-issue read for the payload-pin report did not read cleanly; nothing filed for it" >&2
    row payload-pin-report "$RANGE" skipped-unreadable -; RC=1
  elif [ -s "$WORK/pp-num" ]; then
    PPNUM=$(cat "$WORK/pp-num")
    {
      printf 'New payload-pin findings on `%s` (%s lines; the first 50 below).\n\n' "$SHA" "$PPN"
      printf 'Run: %s\n' "${NT_RUN_URL:-(no run url)}"
      range_text
      printf '\n```\n'; cat "$WORK/pp-findings"; printf '```\n'
    } > "$WORK/pp-comment.md"
    if TRK_SLUG="$REPO" trk_gh_comment "$PPNUM" "$WORK/pp-comment.md"; then
      row payload-pin-report "$RANGE" comment "$SERVER/$REPO/issues/$PPNUM"; COMN=$((COMN + 1))
      echo "nightly-ticket: updated #$PPNUM (payload-pin report)"
    else
      echo "nightly-ticket: could not comment on #$PPNUM for the payload-pin report" >&2; RC=1
    fi
  else
    {
      printf '%s\n' "$RPMARK"
      printf 'The nightly payload-pin lint (`bin/test-payload-pin-lint.sh --strict`, a report since BH-10007) found whole-payload pins on `%s` (%s lines; the first 50 below).\n\n' "$SHA" "$PPN"
      printf 'Run: %s\n' "${NT_RUN_URL:-(no run url)}"
      range_text
      printf '\n```\n'; cat "$WORK/pp-findings"; printf '```\n\n'
      printf 'Assert the fields the ticket owns, or name the file a contract test (docs in the lint header). Each later night with new findings comments here. A report never makes the night red; this issue is where the findings stay.\n'
    } > "$WORK/pp-issue.md"
    CRC=0; pp_create "$WORK/pp-issue.md" "$WORK/pp-new" || CRC=$?
    PPNUM=$(cat "$WORK/pp-new" 2>/dev/null)
    if [ -z "$PPNUM" ]; then
      echo "nightly-ticket: could not open the payload-pin report issue on $REPO" >&2; RC=1
    else
      row payload-pin-report "$RANGE" new "$SERVER/$REPO/issues/$PPNUM"; NEWN=$((NEWN + 1))
      if [ "$CRC" = 3 ]; then echo "nightly-ticket: opened #$PPNUM but could not label it ai-build" >&2; RC=1
      else echo "nightly-ticket: opened #$PPNUM (payload-pin report)"
      fi
    fi
  fi
fi

echo "nightly-ticket: filed $NEWN new, $COMN comments, $OVER over cap" >&2
exit "$RC"
