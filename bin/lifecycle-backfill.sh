#!/bin/bash
# gh-identity: app-token
# bin/lifecycle-backfill.sh — BH-8732 (lifecycle 2/6): the one-time, per-project
# backfill of the ticket lifecycle for open `ai-build` issues. Run by hand, dry
# run first (docs/notes/2026-11-02-BH-8732-pr-close-abandons.md has the order).
#
# usage: lifecycle-backfill.sh <project> [--apply] [--fixture <dir>] [--limit <n>] [--pr-limit <n>]
#
# GITHUB-ISSUE BOARDS ONLY (board_prefix `-` in fleet.conf). Any other board
# prints `skip <p>: not a GitHub-issues board` and writes the audit row with
# status `skipped`: an in-app board has no open ai-build issue to read.
#
# INPUTS, ALL READ BEFORE ANYTHING IS WRITTEN (a failed read is exit 1 and no
# write, no audit row):
#   1. the open ai-build issues through the tracker seam (bin/lib/tracker.sh
#      tracker_list, adapter github-issues; at most 200 rows, its REST list
#      cap), cut to <n>. <n> is --limit, else the knob
#      lifecycle.backfill.issue_limit, else 500. A list of exactly <n> issues,
#      or a full 200-row answer, is reported truncated=1.
#   2. queue_list <p> "" "" "" 500 (the build_queue rows). 500 is the worker's
#      own page clamp (worker/jobs/src/routes/queue.js), not a new limit. The
#      page is the OLDEST 500 rows, so when it is full a key missing from it is
#      not proof of "no row": that key is asked again with queue_status.
#   3. per issue: gh pr list -R <repo> --state all --search "head:ticket/<key>"
#      --limit <m> --json number,state,headRefName,mergedAt,createdAt,url, kept
#      only when the head matches the ticket-branch grammar for THIS key
#      (^ticket/<KEY>(-r<n>)?$, so ticket/bh-87320 is never BH-8732's). <m> is
#      --pr-limit, else the knob lifecycle.backfill.pr_limit, else 200; a whole
#      number 1..1000 (the gh search ceiling), any other row value uses 200.
#      `head:` is a PREFIX search: ticket/bh-1 also finds ticket/bh-10..bh-19.
#      A RAW answer (before the grammar filter) of >= <m> rows is not the whole
#      list, so the key gets `keep pr_list_truncated` (see DECISION).
#   4. job_ledger_row pr_merged <url> for the newest PR when it is closed
#      unmerged (the train evidence, written by bin/batch-resolve.sh).
#   --fixture <dir> reads issues.json, queue.json (the GET /api/queue answer),
#   prs.json (every PR; per key the script keeps the rows whose head starts
#   with ticket/<key>, as gh's prefix search does, cuts them to <m> in file
#   order, then filters as above) and ledger.json
#   ({<url>: job_ledger_row answer}) instead. It makes 0 network calls and never
#   sources the jobs client.
#
# DECISION per open issue <PFX>-<n>, first match wins:
#   row queued/claimed/ready            keep owned
#   any open PR                         keep pr_open
#   raw PR answer has >= <m> rows       keep pr_list_truncated (the cut can
#                                       hide this key's own PRs: no abandon,
#                                       close or triage on an incomplete list)
#   row done/failed, newest PR merged   close (pr = newest)
#   row done/failed, newest closed, ledger pr_merged = merged
#                                       keep merged_via_train (no move: the
#                                       ledger has the train sha, not its PR)
#   row done/failed, newest closed      abandon "PR #<n> closed unmerged"
#   row done/failed, no PR              abandon "no PR"
#   no row                              triage "no queue row"
#   any other row                       keep row=<status>
#
# --apply ACTIONS (dry run prints would-<decision> and writes nothing):
#   abandon  lifecycle_transition <p> <key> abandoned reconcile "backfill: <why>" [pr]
#   close    pr_record_put <repo> <pr> github {state: merged, head_ref, merged_at},
#            then issue_close_shipped (comment, verified close, label strip), and
#            only after a verified close lifecycle_transition ... closed reconcile.
#            A failed step moves no phase and counts failed.
#   triage   POST /api/queue {project, key, status: ready} (no launch: the
#            launch stays with bin/orphan-reconcile.sh), then
#            lifecycle_transition <p> <key> triaged reconcile "backfill: no queue row".
#   A 409 (rc 9) counts refused with its error and current. A refused or failed
#   move never stops the run.
#
# OUTPUT: one TSV line per issue `<key> <decision> <why> <pr|->`, then
#   lifecycle-backfill <p> mode=<dry-run|apply> seen=N abandon=A close=C triage=T keep=K refused=R failed=F truncated=<0|1> pr_truncated=<n>
#   pr_truncated counts the pr_list_truncated keeps (they are in keep too).
# AUDIT: one `job_ledger_put lifecycle_backfill "<p> <UTC stamp>" <dry-run|applied|skipped> "<summary>"`
#   per run. With --fixture it is printed as `AUDIT lifecycle_backfill <p> <stamp> <status> <summary>`
#   and not sent. LIFECYCLE_BACKFILL_NOW (epoch seconds) pins the stamp.
#
# TEST SEAM: --apply with --fixture needs LIFECYCLE_BACKFILL_STUBS=<file>, a
#   file that defines lifecycle_transition, job_ledger_put, pr_record_put,
#   issue_close_shipped and _jobs_req. It is sourced INSTEAD of the jobs client,
#   so fixture data can never write to the live coordination DB. The variable is
#   ignored without --fixture. tests/lifecycle-backfill.bh-8732-test.sh uses it.
#
# EXIT: 0 the run finished (refusals and failed moves included), 1 an input read
#   failed (nothing written), 3 bad arguments.
set -o pipefail

usage() { echo "usage: lifecycle-backfill.sh <project> [--apply] [--fixture <dir>] [--limit <n>] [--pr-limit <n>]" >&2; exit 3; }

# A per-key PR list cap: a whole number 1..1000 (gh's search ceiling).
pr_limit_ok() { [[ $1 =~ ^[1-9][0-9]{0,3}$ ]] && [ "$1" -le 1000 ]; }

PROJECT="" APPLY=0 FIXTURE="" LIMIT="" PR_LIMIT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) APPLY=1; shift ;;
    --fixture) [ $# -ge 2 ] && [ -n "$2" ] || usage; FIXTURE="$2"; shift 2 ;;
    --limit) [ $# -ge 2 ] || usage; LIMIT="$2"; shift 2
             [[ $LIMIT =~ ^[1-9][0-9]{0,5}$ ]] || { echo "lifecycle-backfill: --limit wants a positive integer, got '$LIMIT'" >&2; exit 3; } ;;
    --pr-limit) [ $# -ge 2 ] || usage; PR_LIMIT="$2"; shift 2
             pr_limit_ok "$PR_LIMIT" || { echo "lifecycle-backfill: --pr-limit wants a whole number 1..1000, got '$PR_LIMIT'" >&2; exit 3; } ;;
    -*) echo "lifecycle-backfill: unknown flag $1" >&2; usage ;;
    *) [ -z "$PROJECT" ] || usage; PROJECT="$1"; shift ;;
  esac
done
[ -n "$PROJECT" ] || usage
if [ "$APPLY" = 1 ] && [ -n "$FIXTURE" ] && [ -z "${LIFECYCLE_BACKFILL_STUBS:-}" ]; then
  echo "lifecycle-backfill: --apply with --fixture needs LIFECYCLE_BACKFILL_STUBS (a stub jobs client); refusing to write fixture data" >&2
  exit 3
fi

H="${HARNESS:-/root/harness}"
export HARNESS="$H"
MODE=dry-run; [ "$APPLY" = 1 ] && MODE=apply

die_input() { echo "lifecycle-backfill $PROJECT: input read failed: $*" >&2; exit 1; }

# The UTC stamp of the audit key. LIFECYCLE_BACKFILL_NOW pins it (epoch seconds).
NOW="${LIFECYCLE_BACKFILL_NOW:-$(date -u +%s)}"
[[ $NOW =~ ^[0-9]+$ ]] || { echo "lifecycle-backfill: LIFECYCLE_BACKFILL_NOW must be epoch seconds" >&2; exit 3; }
STAMP=$(date -u -d "@$NOW" +%Y-%m-%dT%H:%M:%SZ) || exit 3

# Writers. Fixture mode: the stub file (apply) or nothing at all (dry run).
# Live mode: the jobs client, the lifecycle verbs, the PR record, gh-rest and
# the issue close-out.
if [ -n "$FIXTURE" ]; then
  if [ "$APPLY" = 1 ]; then
    # shellcheck source=/dev/null
    . "$LIFECYCLE_BACKFILL_STUBS" || { echo "lifecycle-backfill: cannot load $LIFECYCLE_BACKFILL_STUBS" >&2; exit 3; }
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
    # shellcheck source=bin/lib/issue-state-lib.sh
    . "$H/bin/lib/issue-state-lib.sh" || die_input "cannot load bin/lib/issue-state-lib.sh"
  fi
fi

# audit <status> <summary> — one row per run; printed, not sent, in fixture mode.
audit() {
  if [ -n "$FIXTURE" ]; then
    printf 'AUDIT lifecycle_backfill %s %s %s %s\n' "$PROJECT" "$STAMP" "$1" "$2"
  elif ! job_ledger_put lifecycle_backfill "$PROJECT $STAMP" "$1" "$2"; then
    echo "lifecycle-backfill $PROJECT: the audit row did not write (job_ledger_put lifecycle_backfill \"$PROJECT $STAMP\")" >&2
  fi
}

# The board has to be GitHub issues (fleet.conf column 4 is `-`), read through
# the tracker seam (bin/lib/tracker.sh tracker_board_prefix).
# shellcheck source=bin/lib/tracker.sh
. "$H/bin/lib/tracker.sh" || die_input "cannot load bin/lib/tracker.sh"
BP=$(tracker_board_prefix "$PROJECT") || die_input "no fleet.conf row for $PROJECT"
if [ "$BP" != "-" ]; then
  echo "skip $PROJECT: not a GitHub-issues board"
  audit skipped "skip $PROJECT: not a GitHub-issues board"
  exit 0
fi
REPO=$("$H/bin/fleet-conf.sh" "$PROJECT" repo 2>/dev/null) || die_input "no repo for $PROJECT in fleet.conf"
# Live mode reads GitHub on the repo's App installation token, not the fleet PAT.
if [ -z "$FIXTURE" ]; then
  # shellcheck source=bin/lib/gh-app-auth.sh
  [ -r "$H/bin/lib/gh-app-auth.sh" ] && . "$H/bin/lib/gh-app-auth.sh"
  command -v gh_auth_for >/dev/null 2>&1 && gh_auth_for "$REPO" || true
fi
[ -n "$REPO" ] && [ "$REPO" != "-" ] || die_input "no repo for $PROJECT in fleet.conf"
# shellcheck source=bin/lib/preplan-lib.sh
. "$H/bin/lib/preplan-lib.sh" 2>/dev/null || die_input "cannot load bin/lib/preplan-lib.sh"
PFX=$(preplan_key_prefix "$H" "$PROJECT" 2>/dev/null) && [ -n "$PFX" ] || die_input "no key prefix for $PROJECT (prompts/$PROJECT.md)"

# The issue cap. Knob row: settings `lifecycle.backfill.issue_limit`
# (worker/jobs/schema.d/202611020312-bh-8732-lifecycle-pr-close.sql). 500 is the
# documented code fallback when the row or the worker cannot answer.
if [ -z "$LIMIT" ]; then
  LIMIT=500
  if [ -z "$FIXTURE" ] && v=$(setting_get lifecycle.backfill.issue_limit 2>/dev/null) && [[ $v =~ ^[1-9][0-9]{0,5}$ ]]; then
    LIMIT=$v
  fi
fi
# The per-key PR cap. Knob row: settings `lifecycle.backfill.pr_limit` (same
# fragment). 200 is the documented code fallback when the row is absent, out of
# 1..1000 or the worker cannot answer. Fixture mode reads no row.
if [ -z "$PR_LIMIT" ]; then
  PR_LIMIT=200
  if [ -z "$FIXTURE" ] && v=$(setting_get lifecycle.backfill.pr_limit 2>/dev/null) && pr_limit_ok "$v"; then
    PR_LIMIT=$v
  fi
fi

# ---------------------------------------------------------------------------
# Read every input. Nothing is written in this half.
# ---------------------------------------------------------------------------
if [ -n "$FIXTURE" ]; then
  for f in issues.json queue.json prs.json ledger.json; do
    [ -r "$FIXTURE/$f" ] || die_input "no $FIXTURE/$f"
  done
  ISSUES=$(jq -ce --argjson n "$LIMIT" 'if type == "array" then .[:$n] else error("not an array") end' "$FIXTURE/issues.json" 2>/dev/null) \
    || die_input "$FIXTURE/issues.json"
  jq -e '.queue | type == "array"' "$FIXTURE/queue.json" >/dev/null 2>&1 || die_input "$FIXTURE/queue.json"
  QROWS=$(jq -r '.queue[] | [.ticket_key, .status] | @tsv' "$FIXTURE/queue.json" 2>/dev/null) || die_input "$FIXTURE/queue.json"
  PRS_ALL=$(jq -ce 'if type == "array" then . else error("not an array") end' "$FIXTURE/prs.json" 2>/dev/null) || die_input "$FIXTURE/prs.json"
  LEDGER=$(jq -ce 'if type == "object" then . else error("not an object") end' "$FIXTURE/ledger.json" 2>/dev/null) || die_input "$FIXTURE/ledger.json"
  QFULL=0
else
  TRK_SLUG="$REPO"
  tracker_load github-issues || die_input "cannot load the github-issues tracker adapter"
  ILIST=$(mktemp "${TMPDIR:-/tmp}/lifecycle-backfill.XXXXXX") || die_input "mktemp"
  tracker_list --state open --label ai-build > "$ILIST" 2>/dev/null || { rm -f "$ILIST"; die_input "tracker_list $REPO"; }
  ISSUES=$(jq -ce --argjson n "$LIMIT" 'if type == "array" then [.[] | {number: (.id | tonumber), title}] | .[:$n] else error("not an array") end' "$ILIST" 2>/dev/null) \
    || { rm -f "$ILIST"; die_input "tracker_list $REPO"; }
  [ "$(jq 'length' "$ILIST")" -ge 200 ] && LIST_FULL=1
  rm -f "$ILIST"
  QOUT=$(queue_list "$PROJECT" "" "" "" 500) || die_input "queue_list $PROJECT"
  QROWS=$(awk -F'\t' 'NF >= 4 {print $2 "\t" $4}' <<<"$QOUT")
  QFULL=0; [ "$(grep -c . <<<"$QROWS")" -ge 500 ] && QFULL=1
fi

SEEN=$(jq 'length' <<<"$ISSUES")
TRUNC=0; { [ "$SEEN" -eq "$LIMIT" ] || [ "${LIST_FULL:-0}" = 1 ]; } && TRUNC=1
declare -A ROW=()
while IFS=$'\t' read -r k s; do
  [ -n "$k" ] && ROW[$k]=$s
done <<<"$QROWS"

# The ticket-branch grammar: ticket/<KEY>[-r<n>], key compared upper-cased.
# shellcheck disable=SC2016 # a jq program, not a shell expansion
PR_FILTER='[ .[] | (.headRefName // "") as $h
  | select($h | test("^ticket/[A-Za-z][A-Za-z0-9]*-[0-9]+(\\.[0-9]+)*(-r[0-9]+)?$"))
  | select(($h | capture("^ticket/(?<k>[A-Za-z][A-Za-z0-9]*-[0-9]+(\\.[0-9]+)*)(-r[0-9]+)?$").k | ascii_upcase) == ($key | ascii_upcase)) ]
  | sort_by(.createdAt // "", .number)'

D_KEY=() D_ISSUE=() D_DEC=() D_WHY=() D_PR=() D_URL=() D_HEAD=() D_MAT=()
mapfile -t NUMS < <(jq -r '.[].number' <<<"$ISSUES")
for n in "${NUMS[@]}"; do
  [[ $n =~ ^[1-9][0-9]*$ ]] || die_input "issue number '$n'"
  key="$PFX-$n"
  status="${ROW[$key]-}"
  if [ -z "$status" ] && [ "$QFULL" = 1 ]; then
    status=$(queue_status "$PROJECT" "$key"); qrc=$?
    case "$qrc" in 0) ;; 2) status="" ;; *) die_input "queue_status $PROJECT $key" ;; esac
  fi
  if [ -n "$FIXTURE" ]; then
    prs=$(jq -c --arg p "ticket/${key,,}" --argjson m "$PR_LIMIT" \
      '[ .[] | select((.headRefName // "") | ascii_downcase | startswith($p)) ] | .[:$m]' <<<"$PRS_ALL" 2>/dev/null) \
      || die_input "PR list for $key"
  else
    # gh-guard-allow on the next line: REST pulls?head= is an exact branch match and
    # misses the ticket/<key>-r<n> rebuild branches (plan NOTE 6); hand-run, dry run first.
    prs=$(gh pr list -R "$REPO" --state all --search "head:ticket/${key,,}" --limit "$PR_LIMIT" --json number,state,headRefName,mergedAt,createdAt,url 2>/dev/null) || die_input "gh pr list -R $REPO for $key"  # gh-guard-allow: prefix head search for ticket/<key>-r<n> rebuilds, no REST equivalent; hand-run backfill, empty answer is die_input
  fi
  # An empty or non-array answer is a failed read (#768), never "no PR": no abandon on silence.
  raw_n=$(jq -e 'if type == "array" then length else error end' <<<"$prs" 2>/dev/null) || die_input "PR list for $key"
  [[ $raw_n =~ ^[0-9]+$ ]] || die_input "PR list for $key"
  mine=$(jq -c --arg key "$key" "$PR_FILTER" <<<"$prs" 2>/dev/null) || die_input "PR list for $key"
  open_pr=$(jq -r '[.[] | select(.state == "OPEN")] | last | .number // empty' <<<"$mine")
  # \x1f, not a tab: IFS whitespace would fold the empty mergedAt of a closed PR.
  nw_num="" nw_state="" nw_head="" nw_mat="" nw_url=""
  IFS=$'\x1f' read -r nw_num nw_state nw_head nw_mat nw_url < <(jq -r 'last // empty
    | [(.number | tostring), .state, (.headRefName // ""), (.mergedAt // ""), (.url // "")] | join("\u001f")' <<<"$mine")
  dec="" why="" pr="-" url="" head="" mat=""
  case "$status" in
    queued|claimed|ready) dec=keep why="owned row=$status" ;;
  esac
  if [ -z "$dec" ] && [ -n "$open_pr" ]; then dec=keep why=pr_open pr="$open_pr"; fi
  if [ -z "$dec" ] && [ "$raw_n" -ge "$PR_LIMIT" ]; then dec=keep why=pr_list_truncated; fi
  if [ -z "$dec" ]; then
    case "$status" in
      done|failed)
        if [ -z "${nw_num:-}" ]; then
          dec=abandon why="no PR"
        elif [ "$nw_state" = MERGED ]; then
          dec=close why="PR #$nw_num merged" pr="$nw_num" url="$nw_url" head="$nw_head" mat="$nw_mat"
        else
          if [ -n "$FIXTURE" ]; then
            lrow=$(jq -c --arg u "$nw_url" '.[$u] // empty' <<<"$LEDGER")
          else
            lrow=$(job_ledger_row pr_merged "$nw_url"); lrc=$?
            case "$lrc" in 0) ;; 2) lrow="" ;; *) die_input "job_ledger_row pr_merged $nw_url" ;; esac
          fi
          if [ "$(jq -r '.status // empty' <<<"${lrow:-null}" 2>/dev/null)" = merged ]; then
            dec=keep why="merged_via_train $(jq -r '.detail // "" | gsub("[\t\r\n]+"; " ")' <<<"$lrow")" pr="$nw_num"
          else
            dec=abandon why="PR #$nw_num closed unmerged" pr="$nw_num"
          fi
        fi ;;
      "") dec=triage why="no queue row" ;;
      *) dec=keep why="row=$status" ;;
    esac
  fi
  D_KEY+=("$key") D_ISSUE+=("$n") D_DEC+=("$dec") D_WHY+=("$why") D_PR+=("$pr") D_URL+=("$url") D_HEAD+=("$head") D_MAT+=("$mat")
done

# ---------------------------------------------------------------------------
# Report, and in --apply act. A refused or failed move never stops the run.
# ---------------------------------------------------------------------------
C_ABANDON=0 C_CLOSE=0 C_TRIAGE=0 C_KEEP=0 C_REFUSED=0 C_FAILED=0 C_PTRUNC=0
line() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4"; }

# move <key> <to> <reason> [pr] — one lifecycle_transition. Sets MOVE_OUT
# (`ok`, `refused <error> current=<current>` or `failed rc=<n>`). rc 0 moved.
move() {
  local body rc
  body=$(lifecycle_transition "$PROJECT" "$1" "$2" reconcile "$3" ${4:+"$4"}); rc=$?
  case "$rc" in
    0) MOVE_OUT=ok; return 0 ;;
    9) MOVE_OUT="refused $(jq -r '"\(.error // "refused") current=\(.current // "-")"' <<<"${body:-null}" 2>/dev/null || echo "refused current=-")"
       return 9 ;;
    *) MOVE_OUT="failed lifecycle_transition rc=$rc"; return 1 ;;
  esac
}
# settle <i> <counter-var> <decision> — print the line for a move's outcome.
settle() {
  local i=$1 var=$2 dec=$3
  case "$MOVE_OUT" in
    ok) printf -v "$var" '%s' "$(( ${!var} + 1 ))"; line "${D_KEY[$i]}" "$dec" "${D_WHY[$i]}" "${D_PR[$i]}" ;;
    refused\ *) C_REFUSED=$((C_REFUSED + 1)); line "${D_KEY[$i]}" refused "${MOVE_OUT#refused }" "${D_PR[$i]}" ;;
    *) C_FAILED=$((C_FAILED + 1)); line "${D_KEY[$i]}" failed "$MOVE_OUT" "${D_PR[$i]}" ;;
  esac
}

for i in "${!D_KEY[@]}"; do
  key="${D_KEY[$i]}" dec="${D_DEC[$i]}" why="${D_WHY[$i]}" pr="${D_PR[$i]}"
  if [ "$dec" = keep ]; then
    C_KEEP=$((C_KEEP + 1)); [ "$why" = pr_list_truncated ] && C_PTRUNC=$((C_PTRUNC + 1))
    line "$key" keep "$why" "$pr"; continue
  fi
  if [ "$APPLY" != 1 ]; then
    case "$dec" in abandon) C_ABANDON=$((C_ABANDON + 1)) ;; close) C_CLOSE=$((C_CLOSE + 1)) ;; triage) C_TRIAGE=$((C_TRIAGE + 1)) ;; esac
    line "$key" "would-$dec" "$why" "$pr"; continue
  fi
  case "$dec" in
    abandon)
      move "$key" abandoned "backfill: $why" "${pr#-}"
      settle "$i" C_ABANDON abandon ;;
    close)
      fields=$(jq -nc --arg h "${D_HEAD[$i]}" --arg m "${D_MAT[$i]}" \
        '{state: "merged", head_ref: $h} + (if $m == "" then {} else {merged_at: $m} end)')
      if ! pr_record_put "$REPO" "$pr" github "$fields" >/dev/null; then
        MOVE_OUT="failed pr_record_put"
      elif ! w=$(issue_close_shipped "$REPO" "${D_ISSUE[$i]}" \
          "Merged in ${D_URL[$i]}. The lifecycle backfill closed this issue." "$H" "${D_URL[$i]}"); then
        w="${w:-no answer}"; MOVE_OUT="failed issue close: ${w//[$'\t\r\n']/ }"
      else
        move "$key" closed "backfill: $why" "$pr"
      fi
      settle "$i" C_CLOSE close ;;
    triage)
      qbody=$(jq -nc --arg p "$PROJECT" --arg k "$key" '{project: $p, key: $k, status: "ready"}')
      if ! qans=$(_jobs_req POST /api/queue "$qbody"); then
        MOVE_OUT="failed POST /api/queue"
      elif [ "$(jq -r '.duplicate // false' <<<"${qans:-null}" 2>/dev/null)" = true ]; then
        MOVE_OUT="refused duplicate current=$(jq -r '.queued.status // "-"' <<<"$qans" 2>/dev/null)"
      else
        move "$key" triaged "backfill: $why"
      fi
      settle "$i" C_TRIAGE triage ;;
  esac
done

SUMMARY="lifecycle-backfill $PROJECT mode=$MODE seen=$SEEN abandon=$C_ABANDON close=$C_CLOSE triage=$C_TRIAGE keep=$C_KEEP refused=$C_REFUSED failed=$C_FAILED truncated=$TRUNC pr_truncated=$C_PTRUNC"
echo "$SUMMARY"
if [ "$APPLY" = 1 ]; then audit applied "$SUMMARY"; else audit dry-run "$SUMMARY"; fi
exit 0
