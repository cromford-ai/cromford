#!/bin/bash
# bin/lib/drain-doctor.sh — the drain doctor's detect and classify steps
# (BH-11225 slice 1). Sourced by bin/drain-doctor.sh, never executed. Plain
# function definitions only: no exit, no output and no read at source time.
#
# gh-identity: app-token
# gh-rest: no-graphql
#
#   dd_rows <rows-file> <now> <stall-min>
#       The conductor rows (state/merge-conductor/pr-state.tsv: key state since
#       head reviewed alerted reason url) of each open PR that has a lead
#       verdict (reviewed is a sha, not - or empty) and is past <stall-min>
#       minutes in its current state. Prints key TAB state TAB since TAB age-min
#       TAB reason TAB url TAB head (slice 2 reads the head for its attempt cap). MERGED, CLOSED and ABANDONED rows are not open.
#   dd_scan <log-file> <tail-lines> <rows-out-of-dd_rows>
#       One awk pass over the last <tail-lines> lines of the conductor log.
#       For each row key: the newest cause line at or after the row's since
#       (HOLD_REASON, PREQUEUE_CALL_TIMEOUT, PREQUEUE_RED, PREQUEUE_RENDER_CLASH,
#       BLOCKED_*, queue-ejected, ` ejected `, `PARKED `, `HOLD <word>`,
#       head-not-reapproved, main-red, MAIN_RED, prequeue-restamp) and the newest action line (any line for the key but
#       STUCK, PREQUEUE_CALL timings and STEP_ lines). Prints key TAB cause TAB
#       action TAB ticked; `-` for none. ticked is 1 when the tail has any
#       line for the key: a row the conductor no longer logs about (a PR that
#       closed without a CLOSED row) is 0, and the driver skips it.
#   dd_cause_of <text>
#       The fixed cause word for one line of text: render-clash, dep-hold,
#       prequeue-timeout, prequeue-red, queue-ejected, stale-replan,
#       head-not-reapproved, block-gate, main-red, prequeue-restamp (BH-11225
#       fix: 25 of 36 hub rows were unknown on 2026-12-01), or unknown. The
#       five newer classes escalate only: no allowed action serves them.
#   dd_classify <state> <reason> <cause-line>
#       cause TAB evidence. WAIT_LEAD is wait-lead and WAIT_SPECIALIST is
#       wait-specialist. Else the cause line decides,
#       else the row reason, else unknown.
#   dd_advice <cause>
#       recommended next step TAB the default that applies with no reply.
#   dd_question <comments-json-file> <now> <min-age-s>
#       rc 0 and at TAB question TAB recommended answer when the newest
#       needs-human comment from a bot has no later comment from a person and
#       is at least <min-age-s> old. rc 1 otherwise (also on bad JSON).
#   dd_owner_question <slug> <pr-num> <now> <min-age-s> <dir>
#       The GitHub reads for owner-question: pulls/<n> (the head branch names
#       the ticket, ticket/<prefix>-<n>), then the PR thread and the ticket
#       thread through the tracker seam. Each read spends one of DD_GH_LEFT.
#       rc 0 and `#<n> TAB dd_question's line` on a hit; rc 1 none; rc 2 not
#       read (no budget or a failed read).

dd_rows() {
  local f="${1:-}" now="${2:-}" min="${3:-}"
  [ -r "$f" ] && [[ "$now" =~ ^[0-9]+$ ]] && [[ "$min" =~ ^[0-9]+$ ]] || return 1
  awk -F'\t' -v OFS='\t' -v now="$now" -v min="$min" '
    $2 == "" || $2 == "MERGED" || $2 == "CLOSED" || $2 == "ABANDONED" { next }
    $5 == "" || $5 == "-" { next }
    $3 !~ /^[0-9]+$/ { next }
    { age = int((now - $3) / 60); if (age < min) next
      print $1, $2, $3, age, ($7 == "" ? "-" : $7), ($8 == "" ? "-" : $8), ($4 == "" ? "-" : $4) }' "$f"
}

dd_scan() {
  local log="${1:-}" n="${2:-}" rows="${3:-}" kf k s rc
  [ -r "$rows" ] || return 1
  [[ "$n" =~ ^[0-9]+$ ]] || n=200000
  kf=$(mktemp "${TMPDIR:-/tmp}/dd-keys.XXXXXX") || return 1
  while IFS=$'\t' read -r k _ s _; do
    [ -n "$k" ] || continue
    printf '%s\t%s\n' "$k" "$(date -u -d "@$s" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || date -u -r "$s" '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
  done < "$rows" > "$kf"
  { [ -r "$log" ] && tail -n "$n" "$log"; } | awk -v kf="$kf" -v OFS='\t' '
    BEGIN { while ((getline l < kf) > 0) { split(l, kv, "\t"); if (kv[1] != "") { since[kv[1]] = kv[2]; order[++o] = kv[1] } } }
    {
      k = $3; if (!(k in since)) next
      seen[k] = 1
      if ($4 == "STUCK" || $4 == "STEP_START" || $4 == "STEP_END" || $4 == "PREQUEUE_CALL") next
      ts = $1 " " substr($2, 1, 8)
      if (ts < since[k]) next
      line = $0; sub(/^[^ ]+ [^ ]+ [^ ]+ /, "", line)
      short = substr($2, 1, 5) "Z " line
      act[k] = short
      if ($0 ~ /HOLD_REASON |PREQUEUE_CALL_TIMEOUT|PREQUEUE_RED |PREQUEUE_RENDER_CLASH|BLOCKED_[A-Z]+|queue-ejected| ejected |PARKED |HOLD [a-z]|head-not-reapproved|main-red|MAIN_RED|prequeue-restamp/) cause[k] = short
    }
    END { for (i = 1; i <= o; i++) { k = order[i]; print k, (k in cause ? cause[k] : "-"), (k in act ? act[k] : "-"), (k in seen ? 1 : 0) } }'
  rc=$?
  rm -f "$kf"
  return "$rc"
}

dd_cause_of() {
  local t="${1:-}"
  case "$t" in
    *PREQUEUE_RENDER_CLASH*|*render-clash*|*"render clash"*) printf 'render-clash' ;;
    *dep-hold*|*"dependency gate"*) printf 'dep-hold' ;;
    *PREQUEUE_CALL_TIMEOUT*|*prequeue-timeout*) printf 'prequeue-timeout' ;;
    *PREQUEUE_RED*|*prequeue-red*) printf 'prequeue-red' ;;
    *queue-ejected*|*" ejected "*) printf 'queue-ejected' ;;
    *stale-replan*) printf 'stale-replan' ;;
    *head-not-reapproved*) printf 'head-not-reapproved' ;;
    *block-gate*) printf 'block-gate' ;;
    *main-red*|*MAIN_RED*) printf 'main-red' ;;
    *prequeue-restamp*) printf 'prequeue-restamp' ;;
    *) printf 'unknown' ;;
  esac
}

dd_classify() {
  local st="${1:-}" why="${2:--}" line="${3:--}" c
  case "$st" in
    WAIT_LEAD) c=wait-lead ;;
    WAIT_SPECIALIST) c=wait-specialist ;;
    *) c="" ;;
  esac
  if [ -n "$c" ]; then
    if [ "$line" = "-" ]; then printf '%s\trow reason: %s\n' "$c" "$why"; else printf '%s\t%s\n' "$c" "$line"; fi
    return 0
  fi
  if [ "$line" != "-" ]; then
    c=$(dd_cause_of "$line")
    [ "$c" != unknown ] && { printf '%s\t%s\n' "$c" "$line"; return 0; }
  fi
  c=$(dd_cause_of "$why")
  if [ "$c" != unknown ]; then printf '%s\trow reason: %s\n' "$c" "$why"; return 0; fi
  if [ "$line" != "-" ]; then printf 'unknown\t%s\n' "$line"; else printf 'unknown\trow reason: %s\n' "$why"; fi
}

dd_advice() {
  case "${1:-}" in
    dep-hold) printf '%s\t%s\n' "Merge or close the PR this one depends on." "The PR waits on its dependency; the conductor re-checks each tick." ;;
    render-clash) printf '%s\t%s\n' "Let the clashing PR land first, then re-queue this one." "The conductor re-queues it after the other PR lands." ;;
    prequeue-red) printf '%s\t%s\n' "Fix the red suite in the evidence on this PR's branch." "The blocked-resolver fix round runs on its own budget." ;;
    prequeue-timeout) printf '%s\t%s\n' "Check the test host load, then raise the pre-queue call budget if the host is healthy." "The conductor retries the pre-queue call each tick." ;;
    queue-ejected) printf '%s\t%s\n' "Read the failed batch check and push a fix to the PR." "The blocked-resolver fix round runs on its own budget." ;;
    wait-lead) printf '%s\t%s\n' "Post the lead verdict on the current head." "The PR stays in WAIT_LEAD." ;;
    wait-specialist) printf '%s\t%s\n' "Read bin/lead-verdict.sh show for the PR, then the lens lines in logs/lead-review.log." "The lead review lane runs the owed lens again; the PR stays in WAIT_SPECIALIST." ;;
    stale-replan) printf '%s\t%s\n' "Check the re-plan build the resolver's age rung started (bin/lib/br/opt/stale.sh); close this PR if the ticket is done." "The re-plan's PR supersedes this one; this PR stays parked until then." ;;
    head-not-reapproved) printf '%s\t%s\n' "Read the lead's findings on the current head; the resolver fix round answers them, or post a new verdict." "The blocked-resolver fix round runs on its own budget." ;;
    block-gate) printf '%s\t%s\n' "Read the standing CHANGES_REQUESTED review; push a commit that answers it, or ask its author to dismiss it." "The PR stays held until a newer commit lands or that author clears the review." ;;
    main-red) printf '%s\t%s\n' "Fix main first (the fix-main-red PR); this PR needs no change." "The PR merges when the main-red flag is gone." ;;
    prequeue-restamp) printf '%s\t%s\n' "Read the restamp rebase lines for this PR in logs/merge-conductor.log (rebase slots MC_LAND_REBASE_PARALLEL, merge mode)." "The conductor asks for the restamp rebase again each tick." ;;
    owner-question) printf '%s\t%s\n' "Answer the question in the thread." "The PR stays parked, and the doctor asks again on the next UTC day." ;;
    *) printf '%s\t%s\n' "Read the conductor lines for this PR in logs/merge-conductor.log." "No action; the PR stays in the daily table." ;;
  esac
}

dd_question() {
  local f="${1:-}" now="${2:-}" age="${3:-}" row at ts body q rec
  [ -r "$f" ] && [[ "$now" =~ ^[0-9]+$ ]] && [[ "$age" =~ ^[0-9]+$ ]] || return 1
  row=$(jq -r '
    if type != "array" then empty else
    [.[] | {at: (.created_at // ""), bot: (((.user.type // "") == "Bot") or ((.user.login // "") | endswith("[bot]"))), body: (.body // "")}]
    | sort_by(.at)
    | (map(select(.bot | not)) | last | .at // "") as $h
    | map(select(.bot and (.body | test("needs-human:|NEEDS_HUMAN:"; "i")) and .at > $h)) | last
    | if . == null then empty else [.at, (.body | @base64)] | @tsv end end' "$f" 2>/dev/null) || return 1
  [ -n "$row" ] || return 1
  at=${row%%$'\t'*}; body=$(printf '%s' "${row#*$'\t'}" | base64 -d 2>/dev/null) || return 1
  [ -n "$at" ] || return 1
  ts=$(date -u -d "$at" +%s 2>/dev/null || date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$at" +%s 2>/dev/null) || return 1
  [[ "$ts" =~ ^[0-9]+$ ]] && [ $((now - ts)) -ge "$age" ] || return 1
  q=$(grep -m1 -E '\?[[:space:]]*$' <<<"$body")
  [ -n "$q" ] || q=$(grep -m1 -iE 'needs-human:|NEEDS_HUMAN:' <<<"$body")
  rec=$(sed -nE 's/^[^[:alnum:]]*(recommended( answer)?|recommendation)[[:space:]]*:[[:space:]]*(.+)$/\3/Ip' <<<"$body" | head -n 1)
  if [ -z "$rec" ]; then
    case "$body" in
      *"design collision"*) rec="Rebuild on current main and keep main's newer version where the two designs overlap." ;;
      *) rec="Rebuild the ticket on current main." ;;
    esac
  fi
  q=$(printf '%s' "$q" | tr -d '\r' | tr '\t' ' ' | sed -E 's/^[>[:space:]-]+//; s/[[:space:]]+/ /g')
  printf '%s\t%s\t%s\n' "$at" "${q:0:200}" "${rec:0:200}"
}

# _dd_read <dir> <name> <fn> <args...> — one GitHub read into <dir>/<name>.json,
# never inside $( ). Spends one of DD_GH_LEFT. rc 0 read, 1 failed, 2 no budget.
_dd_read() {
  local d="$1" n="$2"; shift 2
  [ "${DD_GH_LEFT:-0}" -gt 0 ] 2>/dev/null || return 2
  DD_GH_LEFT=$((DD_GH_LEFT - 1))
  "$@" > "$d/$n.json" 2>/dev/null </dev/null || return 1
  [ -s "$d/$n.json" ]
}

dd_owner_question() {
  local slug="${1:-}" num="${2:-}" now="${3:-}" age="${4:-}" d="${5:-}" rc ref tnum n hit since
  [ -n "$slug" ] && [[ "$num" =~ ^[0-9]+$ ]] && [ -d "$d" ] || return 2
  command -v gh_rest >/dev/null 2>&1 && command -v trk_gh_comments_since >/dev/null 2>&1 || return 2
  since=$(date -u -d "@$((now - 14 * 86400))" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r "$((now - 14 * 86400))" +%Y-%m-%dT%H:%M:%SZ)
  _dd_read "$d" pr gh_rest GET "repos/$slug/pulls/$num"; rc=$?
  [ "$rc" = 0 ] || return 2
  ref=$(jq -r '.head.ref // ""' "$d/pr.json" 2>/dev/null)
  tnum=""; [[ "$ref" =~ ^ticket/[A-Za-z]+-([0-9]+)(-r[0-9]+)? ]] && tnum="${BASH_REMATCH[1]}"
  for n in $tnum "$num"; do
    rc=0; TRK_SLUG="$slug" _dd_read "$d" "c$n" trk_gh_comments_since "$n" "$since" || rc=$?
    [ "$rc" = 0 ] || return 2
    if hit=$(dd_question "$d/c$n.json" "$now" "$age"); then printf '#%s\t%s\n' "$n" "$hit"; return 0; fi
  done
  return 1
}
