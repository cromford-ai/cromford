# shellcheck shell=bash
# bin/lib/dequeue-watch/requeue-cap.sh — the requeue bound of dequeue-watch:
# at most DEQUEUE_WATCH_REQUEUE_MAX requeues per PR, counted across heads, with
# DEQUEUE_WATCH_REQUEUE_BACKOFF_S between two of them. The dequeue after the
# last one sets the ticket's custody row to next_action=dead_letter and sends
# ONE alert. Sourced by bin/lib/dequeue-watch/act.sh, never run; nothing here
# runs on source. docs/notes/2026-11-28-BH-10651-dequeue-requeue-cap.md.
#
# THE STORE is the PR's ticket_custody row (bin/lib/jobs/custody.sh), no new
# table. The count is one token in last_evidence, written in one claim:
#   dqw-requeue pr=<num> n=<int> head=<sha40> at=<epoch>[ dead-letter]
# A token for another PR number of the same ticket is no token: a new PR
# starts at 0, and another PR's dead-letter does not stop it.
#
#   dqw_rq_gate <P> <slug> <num> <head> <ticket-key> <verdict>
#     Prints one line, "<word> <n>", always rc 0:
#       unbounded 0  the bound is off (MAX=0) or the branch has no ticket key
#       unread 0     the custody row could not be read (never read as 0)
#       held 0       another lane holds the row on a live lease
#       go <n>       requeue; <n> requeues are spent
#       backoff <n>  the last requeue is younger than BACKOFF_S
#       cap <n>      <n> >= MAX: dead-letter it now
#       dead <n>     already dead-lettered, and nothing cleared it
#     A dead_letter row is cleared by a person (any custody write that sets
#     next_action to another word, or that drops the token), or by a standing
#     lead verdict (MERGE, MERGE-WITH-NOTES) on a head that is not the
#     dead-lettered head. Then the count starts at 0.
#   dqw_rq_spend <P> <key> <num> <head> <n>   writes n+1 (state in_queue, wait)
#   dqw_rq_dead  <P> <key> <num> <head> <n>   writes the dead-letter (ejected, dead_letter)
#     rc 0 = written; 9 = another lane holds the row; 1 = not written.
#   dqw_rq_deadletter <P> <slug> <num> <url> <head> <class> <key> <word> <n>
#     The act for a gate word cap or dead: cap writes the dead-letter, then
#     the one alert dequeue-dead:<slug>#<num>, then the action row done
#     (alert rc != 0: the row is failed, so dqw_watchdog pages the head);
#     dead sets the action row done only. [note-prefix] leads each row note.
#
# KNOBS (catalog/lanes.d/dequeue-watch.knobs.d/, lane_env_apply exports them):
#   DEQUEUE_WATCH_REQUEUE_MAX        3    0 = no bound (no custody read or write)
#   DEQUEUE_WATCH_REQUEUE_BACKOFF_S  600  seconds after a requeue before the next
# A value that is not a whole number in range is the fallback, plus one warn.
# DQW_NOW is the lane's sandbox-only clock seam (HARNESS_TEST_SANDBOX=1).

# Code fallbacks. Each names its settings row.
DQW_RQ_MAX_DEFAULT=3        # row lane.dequeue-watch.dequeue_watch_requeue_max
DQW_RQ_BACKOFF_DEFAULT=600  # row lane.dequeue-watch.dequeue_watch_requeue_backoff_s
DQW_RQ_LANE=dequeue-watch

_dqw_rq_log() { if declare -F _dqw_log >/dev/null; then _dqw_log "$@"; fi; return 0; }

_dqw_rq_now() {
  if [ "${HARNESS_TEST_SANDBOX:-}" = 1 ] && [[ "${DQW_NOW:-}" =~ ^[0-9]{1,12}$ ]]; then
    printf '%s' "$((10#$DQW_NOW))"
  else
    date -u +%s
  fi
}

# _dqw_rq_knob <NAME> <default> <min> <max> — the knob's value, or the default
# plus one warn when it is not a whole number in [min, max].
_dqw_rq_knob() {
  local name="$1" def="$2" lo="$3" hi="$4" v
  v="${!name:-}"
  [ -n "$v" ] || { printf '%s' "$def"; return 0; }
  if [[ "$v" =~ ^[0-9]{1,9}$ ]] && [ "$((10#$v))" -ge "$lo" ] && [ "$((10#$v))" -le "$hi" ]; then
    printf '%s' "$((10#$v))"; return 0
  fi
  if declare -F _dqw_alert >/dev/null; then
    _dqw_alert --severity warn --id "dqw-knob:$name" dequeue-watch \
      "$name is '$v', not a whole number from $lo to $hi. dequeue-watch is using $def until it is fixed."
  fi
  printf '%s' "$def"
}

dqw_rq_max()     { _dqw_rq_knob DEQUEUE_WATCH_REQUEUE_MAX "$DQW_RQ_MAX_DEFAULT" 0 20; }
dqw_rq_backoff() { _dqw_rq_knob DEQUEUE_WATCH_REQUEUE_BACKOFF_S "$DQW_RQ_BACKOFF_DEFAULT" 0 86400; }

# _dqw_rq_load — the custody client, from this file's own directory, when the
# caller did not load it. rc 1 when custody_row/custody_claim are still missing.
_dqw_rq_load() {
  if ! declare -F custody_row >/dev/null || ! declare -F custody_claim >/dev/null; then
    # shellcheck source=bin/lib/jobs/custody.sh
    . "$(dirname "${BASH_SOURCE[0]}")/../jobs/custody.sh" 2>/dev/null || return 1
  fi
  declare -F custody_row >/dev/null && declare -F custody_claim >/dev/null
}

dqw_rq_gate() {
  local P="$1" slug="$2" num="$3" head="$4" key="$5" verdict="${6:-}"
  local max backoff body rc na ev settled owned owner n th at dl now
  max=$(dqw_rq_max)
  if [ "$max" = 0 ]; then echo "unbounded 0"; return 0; fi
  if [ -z "$key" ]; then
    _dqw_rq_log "act: $slug#$num ${head:0:12} no ticket branch, requeue cap not applied"
    echo "unbounded 0"; return 0
  fi
  if ! _dqw_rq_load; then
    _dqw_rq_log "act: $slug#$num $key custody client not loaded, requeue count unread"
    echo "unread 0"; return 0
  fi
  body=$(custody_row "$P" "$key" 2>/dev/null); rc=$?
  case "$rc" in
    2) echo "go 0"; return 0 ;;
    0) ;;
    *) _dqw_rq_log "act: $slug#$num $key custody row unreadable (rc $rc), requeue count unread"
       echo "unread 0"; return 0 ;;
  esac
  if ! jq -e '.row | type == "object"' >/dev/null 2>&1 <<<"$body"; then
    _dqw_rq_log "act: $slug#$num $key custody row has no row object, requeue count unread"
    echo "unread 0"; return 0
  fi
  # The unit separator, not a tab: a tab IFS folds an empty field into the next.
  IFS=$'\x1f' read -r na ev settled owned owner < <(jq -r \
    '[(.row.next_action // ""), (.row.last_evidence // "" | gsub("[\u001f\n]"; " ")), (.row.settled_at // ""), (.owned == true | tostring), (.row.owner_lane // "")] | join("\u001f")' <<<"$body")
  # A settled row is a closed or merged PR: a new PR on the ticket starts at 0.
  if [ -n "$settled" ]; then echo "go 0"; return 0; fi
  if [ "$owned" = true ] && [ "$owner" != "$DQW_RQ_LANE" ]; then
    _dqw_rq_log "act: $slug#$num $key custody held by $owner, requeue deferred"
    echo "held 0"; return 0
  fi
  n="" th="" at="" dl=""
  if [[ "$ev" =~ ^dqw-requeue\ pr=([0-9]{1,9})\ n=([0-9]{1,6})\ head=([0-9a-f]{40})\ at=([0-9]{1,12})(\ dead-letter)?$ ]]; then
    if [ "$((10#${BASH_REMATCH[1]}))" = "$((10#$num))" ]; then
      n=$((10#${BASH_REMATCH[2]})) th="${BASH_REMATCH[3]}" at=$((10#${BASH_REMATCH[4]})) dl="${BASH_REMATCH[5]}"
    fi
  elif [[ "$ev" == dqw-requeue* ]]; then
    _dqw_rq_log "act: $slug#$num $key token unreadable: '$ev'"
  fi
  if [ "$na" = dead_letter ]; then
    if [ -z "$n" ]; then
      # No token of THIS PR: another PR's dead-letter, or a person dropped it.
      _dqw_rq_log "act: $slug#$num ${head:0:12} $key dead_letter row with no token of this PR, count starts at 0"
      echo "go 0"; return 0
    fi
    if [ "$th" != "$head" ] && case "$verdict" in MERGE|MERGE-WITH-NOTES) true ;; *) false ;; esac; then
      _dqw_rq_log "act: $slug#$num ${head:0:12} $key dead-letter cleared by lead MERGE on a new head, count starts at 0"
      echo "go 0"; return 0
    fi
    echo "dead $n"; return 0
  fi
  if [ -n "$dl" ]; then
    # The token says dead-letter and next_action does not: a person cleared it.
    _dqw_rq_log "act: $slug#$num ${head:0:12} $key dead-letter cleared by a custody write (next_action ${na:-none}), count starts at 0"
    echo "go 0"; return 0
  fi
  # No token: no requeue was counted, or a person (or another writer) cleared it.
  [ -n "$n" ] || { echo "go 0"; return 0; }
  if [ "$n" -ge "$max" ]; then echo "cap $n"; return 0; fi
  backoff=$(dqw_rq_backoff)
  now=$(_dqw_rq_now)
  if [ "$now" -lt $((at + backoff)) ]; then echo "backoff $n"; return 0; fi
  echo "go $n"
}

# _dqw_rq_write <P> <key> <num> <head> <n> <state> <next_action> [suffix]
_dqw_rq_write() {
  local P="$1" key="$2" num="$3" head="$4" n="$5" st="$6" na="$7" sfx="${8:-}" rc
  _dqw_rq_load || return 1
  [[ "$n" =~ ^[0-9]+$ ]] && [[ "$num" =~ ^[0-9]+$ ]] && [ -n "$key" ] || return 1
  # Lease 1 s: the row keeps the count, not a lease, so a person's clear is
  # never refused by dequeue-watch's own hold.
  custody_claim "$P" "$key" "$DQW_RQ_LANE" "$st" "$na" --pr "$num" --lease-s 1 \
    --evidence "dqw-requeue pr=$num n=$n head=$head at=$(_dqw_rq_now)$sfx" >/dev/null 2>&1; rc=$?
  case "$rc" in 0|9) return "$rc" ;; *) return 1 ;; esac
}

dqw_rq_spend() { _dqw_rq_write "$1" "$2" "$3" "$4" "$(( ${5:-0} + 1 ))" in_queue wait; }
dqw_rq_dead()  { _dqw_rq_write "$1" "$2" "$3" "$4" "${5:-0}" ejected dead_letter " dead-letter"; }

dqw_rq_deadletter() {
  local P="$1" slug="$2" num="$3" url="$4" head="$5" class="$6" key="$7" word="$8" n="$9" np="${10:+${10}: }" rc
  if [ "$word" = dead ]; then
    _dqw_set "$slug" "$num" "$head" "$class" "done" "" "${np}dead-letter (already)" hold
    return 0
  fi
  dqw_rq_dead "$P" "$key" "$num" "$head" "$n"; rc=$?
  if [ "$rc" != 0 ]; then
    # No alert: the next dequeue reads `cap` again and tries the write again.
    _dqw_set "$slug" "$num" "$head" "$class" failed "" "${np}dead-letter could not be written (rc $rc)" hold
    return 0
  fi
  # lane-alert keeps one open alert per id, so a re-sent id is not a second page.
  "$(_dqw_root)/bin/lane-alert.sh" --severity critical --id "dequeue-dead:$slug#$num" dequeue-watch \
    "$url was dequeued on ${head:0:12} after $n requeues. dequeue-watch stopped requeueing it: the $key custody row is dead_letter. A lead MERGE on a new head, or a person's custody claim, clears it." \
    >/dev/null 2>&1; rc=$?
  if [ "$rc" != 0 ]; then
    # A failed row owns nothing, so dqw_watchdog pages the head: no silent stop.
    _dqw_set "$slug" "$num" "$head" "$class" failed "" "${np}dead-letter written, alert not sent (rc $rc)" hold
    return 0
  fi
  _dqw_set "$slug" "$num" "$head" "$class" "done" "" "${np}dead-letter: $n requeues spent" hold
  return 0
}
