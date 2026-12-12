#!/bin/bash
# gh-identity: app-token
# gh-rest: no-graphql
# bin/lifecycle-stale-close.sh — BH-11584: the repair for ticket lifecycle rows
# that stay in `pr_open` or `in_queue` after their PR merged or closed. Run by
# hand, dry run first. The default is a dry run: it writes nothing but its
# audit row.
# OPERATOR-TOOL: a person on the box that owns <project>, dry run first, when lifecycle-stuck lists pr_open/in_queue rows whose PR ended.
#
# usage: lifecycle-stale-close.sh <project> [--apply] [--fixture <dir>]
#
# WHY. On 2026-12-08 `bin/jobs-client.sh lifecycle-stuck project-6-os` listed
# 30 rows in pr_open and 35 in in_queue, most of them from 2026-11-10..18,
# for PRs that merged or closed weeks before. The PR close hook
# (worker/jobs/src/lib/pr-close-lifecycle.js) acts on a state CHANGE of a PR
# record, so a PR that ended before its record existed never moved its ticket.
# bin/lifecycle-backfill.sh starts from OPEN ai-build issues, so it does not
# see a ticket whose issue is closed.
#
# GITHUB-ISSUE BOARDS ONLY (board_prefix `-` in fleet.conf): the ticket key
# <PFX>-<n> is issue <n>. Any other board prints `skip` and writes the audit row
# with status `skipped`.
#
# INPUTS, ALL READ BEFORE ANYTHING IS WRITTEN (the stuck read failing is exit 1
# and no write, no audit row):
#   1. lifecycle_stuck <project> (GET /api/lifecycle/stuck): the rows with
#      phase pr_open or in_queue. A `truncated` answer is reported truncated=1:
#      run again after the apply.
#   2. per row: GET /api/lifecycle/history -> the newest event with a PR number.
#   3. per row with a PR: gh_rest GET repos/<repo>/pulls/<pr> (state, merged_at,
#      head.ref) and gh_rest_issue_state <repo> <n>. REST only.
#   --fixture <dir> reads stuck.json (the stuck answer), history.json
#   ({<KEY>: history answer}), prs.json ({"<pr>": pulls answer}) and
#   issues.json ({"<n>": "open"|"closed"}) instead, and makes 0 network calls.
#
# DECISION per row, first match wins. UNKNOWN IS NOT FALSE: a read that fails
# keeps the row.
#   no PR number in the history            keep no_pr
#   the PR cannot be read                  keep pr_unreadable
#   the PR head does not name this ticket  keep pr_not_this_ticket (the last
#                                          path part of the head, upper case, is
#                                          <KEY> or starts with `<KEY>-`: the
#                                          worker's own rule, mergedHeadNames)
#   the PR is open                         keep pr_still_open
#   the issue cannot be read               keep issue_unreadable
#   the issue is open                      keep issue_open (a close-out is owed:
#                                          the results sweep or
#                                          bin/lifecycle-backfill.sh owns it)
#   PR merged, issue closed                close (-> closed, pr = the PR)
#   PR closed unmerged, phase pr_open      abandon (-> abandoned)
#   PR closed unmerged, phase in_queue     keep in_queue_pr_closed (in_queue has
#                                          no move to abandoned; the conductor
#                                          ejects it)
#
# --apply ACTIONS (a dry run prints would-<decision> and writes nothing):
#   close    pr_record_put <repo> <pr> github {state: merged, head_ref,
#            merged_at} (the worker refuses a move to closed with no merged PR
#            record), then lifecycle_transition <p> <key> closed reconcile
#            "stale-close: PR #<n> merged" <pr>.
#   abandon  lifecycle_transition <p> <key> abandoned reconcile
#            "stale-close: PR #<n> closed unmerged" <pr>.
#   A 409 (rc 9) counts refused with its error and current phase. A refused or
#   failed move never stops the run.
#
# OUTPUT: one TSV line per row `<key> <phase> <decision> <why> <pr|->`, then
#   lifecycle-stale-close <p> mode=<dry-run|apply> seen=N close=C abandon=A keep=K refused=R failed=F truncated=<0|1>
# AUDIT: one `job_ledger_put lifecycle_stale_close "<p> <UTC stamp>" <dry-run|applied|skipped> "<summary>"`
#   per run. With --fixture it is printed as `AUDIT lifecycle_stale_close …`
#   and not sent. LIFECYCLE_STALE_CLOSE_NOW (epoch seconds) pins the stamp.
#
# TEST SEAM: --apply with --fixture needs LIFECYCLE_STALE_CLOSE_STUBS=<file>, a
#   file that defines lifecycle_transition and pr_record_put. It is sourced
#   INSTEAD of the jobs client, so fixture data can never write to the live
#   coordination DB. The variable is ignored without --fixture.
#
# EXIT: 0 the run finished (refusals and failed moves included), 1 the stuck
#   read failed (nothing written), 3 bad arguments.
set -o pipefail

usage() { echo "usage: lifecycle-stale-close.sh <project> [--apply] [--fixture <dir>]" >&2; exit 3; }

PROJECT="" APPLY=0 FIXTURE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=1; shift ;;
    --fixture) [ $# -ge 2 ] && [ -n "$2" ] || usage; FIXTURE="$2"; shift 2 ;;
    -*) echo "lifecycle-stale-close: unknown flag $1" >&2; usage ;;
    *) [ -z "$PROJECT" ] || usage; PROJECT="$1"; shift ;;
  esac
done
[ -n "$PROJECT" ] || usage
if [ "$APPLY" = 1 ] && [ -n "$FIXTURE" ] && [ -z "${LIFECYCLE_STALE_CLOSE_STUBS:-}" ]; then
  echo "lifecycle-stale-close: --apply with --fixture needs LIFECYCLE_STALE_CLOSE_STUBS (a stub jobs client); refusing to write fixture data" >&2
  exit 3
fi

H="${HARNESS:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
export HARNESS="$H"
MODE=dry-run; [ "$APPLY" = 1 ] && MODE=apply
die_input() { echo "lifecycle-stale-close $PROJECT: input read failed: $*" >&2; exit 1; }

NOW="${LIFECYCLE_STALE_CLOSE_NOW:-$(date -u +%s)}"
[[ $NOW =~ ^[0-9]+$ ]] || { echo "lifecycle-stale-close: LIFECYCLE_STALE_CLOSE_NOW must be epoch seconds" >&2; exit 3; }
STAMP=$(date -u -d "@$NOW" +%Y-%m-%dT%H:%M:%SZ) || exit 3

if [ -n "$FIXTURE" ]; then
  for f in stuck.json history.json prs.json issues.json; do
    [ -r "$FIXTURE/$f" ] || die_input "no $FIXTURE/$f"
  done
  if [ "$APPLY" = 1 ]; then
    # shellcheck source=/dev/null
    . "$LIFECYCLE_STALE_CLOSE_STUBS" || { echo "lifecycle-stale-close: cannot load $LIFECYCLE_STALE_CLOSE_STUBS" >&2; exit 3; }
  fi
else
  # shellcheck source=bin/jobs-client.sh
  . "$H/bin/jobs-client.sh" || die_input "cannot load the jobs client"
  # shellcheck source=bin/lib/jobs/lifecycle.sh
  . "$H/bin/lib/jobs/lifecycle.sh" || die_input "cannot load bin/lib/jobs/lifecycle.sh"
  # shellcheck source=bin/lib/gh-rest.sh
  . "$H/bin/lib/gh-rest.sh" || die_input "cannot load bin/lib/gh-rest.sh"
  if [ "$APPLY" = 1 ]; then
    # shellcheck source=bin/lib/pr-record.sh
    . "$H/bin/lib/pr-record.sh" || die_input "cannot load bin/lib/pr-record.sh"
  fi
fi

audit() { # audit <status> <summary> — one row per run; printed, not sent, in fixture mode
  if [ -n "$FIXTURE" ]; then
    printf 'AUDIT lifecycle_stale_close %s %s %s %s\n' "$PROJECT" "$STAMP" "$1" "$2"
  elif ! job_ledger_put lifecycle_stale_close "$PROJECT $STAMP" "$1" "$2"; then
    echo "lifecycle-stale-close $PROJECT: the audit row did not write (job_ledger_put lifecycle_stale_close \"$PROJECT $STAMP\")" >&2
  fi
}

# The board kind comes from the tracker lib (BH-7919: no direct tracker read
# outside bin/lib/tracker.sh). The lib beside this script, so a fixture root
# needs only its fleet-conf.sh.
# shellcheck source=bin/lib/tracker.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/tracker.sh" || die_input "cannot load bin/lib/tracker.sh"
BP=$(tracker_board_prefix "$PROJECT") || die_input "no fleet.conf row for $PROJECT"
if [ "$BP" != "-" ]; then
  echo "skip $PROJECT: not a GitHub-issues board"
  audit skipped "skip $PROJECT: not a GitHub-issues board"
  exit 0
fi
REPO=$("$H/bin/fleet-conf.sh" "$PROJECT" repo 2>/dev/null) || die_input "no repo for $PROJECT in fleet.conf"
[ -n "$REPO" ] && [ "$REPO" != "-" ] || die_input "no repo for $PROJECT in fleet.conf"
if [ -z "$FIXTURE" ]; then
  # Live mode reads GitHub on the repo's App installation token, not the fleet PAT.
  # shellcheck source=bin/lib/gh-app-auth.sh
  [ -r "$H/bin/lib/gh-app-auth.sh" ] && . "$H/bin/lib/gh-app-auth.sh"
  command -v gh_auth_for >/dev/null 2>&1 && gh_auth_for "$REPO" || true
fi

# ---------------------------------------------------------------------------
# The reads. Each prints its answer, rc 1 = could not read.
# ---------------------------------------------------------------------------
uri() { jq -rn --arg v "$1" '$v|@uri'; }
read_stuck() {
  if [ -n "$FIXTURE" ]; then cat "$FIXTURE/stuck.json"; else JOBS_ALERT=0 lifecycle_stuck "$PROJECT"; fi
}
read_history() { # <key>
  if [ -n "$FIXTURE" ]; then jq -ce --arg k "$1" '.[$k] // empty' "$FIXTURE/history.json"
  else JOBS_ALERT=0 _jobs_req GET "/api/lifecycle/history?project=$(uri "$PROJECT")&ticket_key=$(uri "$1")"; fi
}
read_pr() { # <pr>
  if [ -n "$FIXTURE" ]; then jq -ce --arg n "$1" '.[$n] // empty' "$FIXTURE/prs.json"
  else GH_REASON=backstop gh_rest GET "repos/$REPO/pulls/$1"; fi
}
read_issue() { # <n> -> open|closed
  if [ -n "$FIXTURE" ]; then jq -re --arg n "$1" '.[$n] // empty' "$FIXTURE/issues.json"
  else gh_rest_issue_state "$REPO" "$1"; fi
}

STUCK=$(read_stuck) || die_input "lifecycle_stuck $PROJECT"
jq -e '.rows | type == "array"' <<<"$STUCK" >/dev/null 2>&1 || die_input "the stuck answer has no .rows list"
TRUNC=0; [ "$(jq -r '.truncated // false' <<<"$STUCK")" = true ] && TRUNC=1

D_KEY=() D_PHASE=() D_DEC=() D_WHY=() D_PR=() D_HEAD=() D_MAT=()
while IFS=$'\t' read -r key phase; do
  [ -n "$key" ] || continue
  dec=keep why="" pr="-" head="" mat=""
  n="${key##*-}"
  hist=$(read_history "$key" 2>/dev/null) || hist=""
  p=$(jq -r '[.events[]? | select(.pr != null)] | (max_by(.id) // {}) | .pr // empty' <<<"${hist:-null}" 2>/dev/null)
  if ! [[ $n =~ ^[1-9][0-9]*$ ]]; then why=key_has_no_issue_number
  elif ! [[ $p =~ ^[1-9][0-9]*$ ]]; then why=no_pr
  else
    pr="$p"
    pj=$(read_pr "$pr" 2>/dev/null) || pj=""
    pstate=$(jq -r 'if .state == "closed" and .merged_at != null then "merged" else (.state // "") end' <<<"${pj:-null}" 2>/dev/null)
    head=$(jq -r '.head.ref // ""' <<<"${pj:-null}" 2>/dev/null); mat=$(jq -r '.merged_at // ""' <<<"${pj:-null}" 2>/dev/null)
    seg=$(printf '%s' "${head##*/}" | tr '[:lower:]' '[:upper:]'); ukey=$(printf '%s' "$key" | tr '[:lower:]' '[:upper:]')
    case "$pstate" in
      open|merged|closed)
        if [ "$seg" != "$ukey" ] && [ "${seg#"$ukey"-}" = "$seg" ]; then why=pr_not_this_ticket
        elif [ "$pstate" = open ]; then why=pr_still_open
        else
          istate=$(read_issue "$n" 2>/dev/null) || istate=""
          case "$istate" in
            closed)
              if [ "$pstate" = merged ]; then dec=close why="PR #$pr merged"
              elif [ "$phase" = pr_open ]; then dec=abandon why="PR #$pr closed unmerged"
              else why=in_queue_pr_closed; fi ;;
            open) why=issue_open ;;
            *) why=issue_unreadable ;;
          esac
        fi ;;
      *) why=pr_unreadable ;;
    esac
  fi
  D_KEY+=("$key") D_PHASE+=("$phase") D_DEC+=("$dec") D_WHY+=("$why") D_PR+=("$pr") D_HEAD+=("$head") D_MAT+=("$mat")
done < <(jq -r --arg p "$PROJECT" '.rows[] | select(.project == $p and (.phase == "pr_open" or .phase == "in_queue")) | [.ticket_key, .phase] | @tsv' <<<"$STUCK")

# ---------------------------------------------------------------------------
# Report, and in --apply act. A refused or failed move never stops the run.
# ---------------------------------------------------------------------------
C_CLOSE=0 C_ABANDON=0 C_KEEP=0 C_REFUSED=0 C_FAILED=0
line() { printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5"; }
move() { # move <key> <to> <reason> <pr> — sets MOVE_OUT: ok | refused <error> current=<c> | failed …
  local body rc
  body=$(lifecycle_transition "$PROJECT" "$1" "$2" reconcile "$3" "$4"); rc=$?
  case "$rc" in
    0) MOVE_OUT=ok ;;
    9) MOVE_OUT="refused $(jq -r '"\(.error // "refused") current=\(.current // "-")"' <<<"${body:-null}" 2>/dev/null || echo "refused current=-")" ;;
    *) MOVE_OUT="failed lifecycle_transition rc=$rc" ;;
  esac
}
for i in "${!D_KEY[@]}"; do
  key="${D_KEY[$i]}" phase="${D_PHASE[$i]}" dec="${D_DEC[$i]}" why="${D_WHY[$i]}" pr="${D_PR[$i]}"
  if [ "$dec" = keep ]; then C_KEEP=$((C_KEEP + 1)); line "$key" "$phase" keep "$why" "$pr"; continue; fi
  if [ "$APPLY" != 1 ]; then
    case "$dec" in close) C_CLOSE=$((C_CLOSE + 1)) ;; abandon) C_ABANDON=$((C_ABANDON + 1)) ;; esac
    line "$key" "$phase" "would-$dec" "$why" "$pr"; continue
  fi
  MOVE_OUT=""
  if [ "$dec" = close ]; then
    fields=$(jq -nc --arg h "${D_HEAD[$i]}" --arg m "${D_MAT[$i]}" \
      '{state: "merged", head_ref: $h} + (if $m == "" then {} else {merged_at: $m} end)')
    if pr_record_put "$REPO" "$pr" github "$fields" >/dev/null; then move "$key" closed "stale-close: $why" "$pr"
    else MOVE_OUT="failed pr_record_put"; fi
  else
    move "$key" abandoned "stale-close: $why" "$pr"
  fi
  case "$MOVE_OUT" in
    ok) case "$dec" in close) C_CLOSE=$((C_CLOSE + 1)) ;; abandon) C_ABANDON=$((C_ABANDON + 1)) ;; esac
        line "$key" "$phase" "$dec" "$why" "$pr" ;;
    refused\ *) C_REFUSED=$((C_REFUSED + 1)); line "$key" "$phase" refused "${MOVE_OUT#refused }" "$pr" ;;
    *) C_FAILED=$((C_FAILED + 1)); line "$key" "$phase" failed "$MOVE_OUT" "$pr" ;;
  esac
done

SUMMARY="lifecycle-stale-close $PROJECT mode=$MODE seen=${#D_KEY[@]} close=$C_CLOSE abandon=$C_ABANDON keep=$C_KEEP refused=$C_REFUSED failed=$C_FAILED truncated=$TRUNC"
echo "$SUMMARY"
if [ "$APPLY" = 1 ]; then audit applied "$SUMMARY"; else audit dry-run "$SUMMARY"; fi
exit 0
