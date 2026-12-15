#!/bin/bash
# bin/lib/tracker-cmd.sh — the contract arm of the console's ticket commands
# (BH-11452, slice C3 of #7923). bin/lib/ticket-hold-cmd.sh (hold, unhold),
# bin/lib/issue-comment-cmd.sh (comment) and bin/lib/steer-deliver.sh (steer
# notes) call it for a project whose tickets live on Linear or Jira. A
# github-issues project never comes here: its calls stay on the exact-argv gh
# path in those libs (bin/lib/tracker/gh-thread.sh). A board project is refused
# by those libs, as before.
#
# Sourced, never executed: functions only, nothing at source time, safe under
# `set -u`, a second source is inert.
#
#   tcmd_contract_kind <project>
#     rc 0 only when fleet.conf column 4 is `-` AND tracker_kind is linear or
#     jira; sets TCMD_KIND. rc 1 otherwise (github-issues, board, unreadable):
#     the caller then runs its own GitHub path, which refuses a board.
#   tcmd_key <project> <tag>
#     <tag> is ticket-hold-cmd's `t:<ticket>` / `i:<n>`, or a bare <n>. Sets
#     TCMD_KEY to <prefix>-<n> (prefix = tracker_key_prefix). A `t:` ticket must
#     be exactly <prefix>-<n> (case included). rc 3 on a wrong prefix or shape,
#     rc 1 when the prefix cannot be read.
#   tcmd_hold <hold|unhold> <project> <tag> <reason> <actor>
#     the hold label through tracker_label_add / tracker_label_remove, then the
#     same comment text ticket-hold-cmd posts on GitHub, then a tracker_read
#     re-read, then the ticket_hold ledger row `<project>#<KEY>`. ONE result
#     line; rc 0 OK, 1 retry, 3 refused.
#   tcmd_comment_cmd <project> <n> <payload-json> <marker> <command-id>
#     one comment `<body>\n\n<marker>`, once: a comment that already carries the
#     marker means the command ran before. A thread that cannot be read in full
#     posts nothing (rc 1).
#   tcmd_steer_one <note-json>
#     a steer note (mode ticket or hold), the same cases as steer-deliver's
#     _sd_one, with the marker `<!-- steer-note:<id> -->`.
#
# The writes run in a subshell, so the TRK_* context (a Linear key included)
# never stays in the caller's shell. A thread read goes to a temp FILE, never
# through `$( )` around a read whose rc matters.

# shellcheck source=bin/lib/tracker.sh
declare -F tracker_kind >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/tracker.sh" 2>/dev/null || true

# tcmd_contract_kind <project> — see the header.
tcmd_contract_kind() {
  local p="${1:-}" bp
  TCMD_KIND=""
  declare -F tracker_board_prefix >/dev/null 2>&1 && declare -F tracker_kind >/dev/null 2>&1 || return 1
  bp=$(tracker_board_prefix "$p" 2>/dev/null) || return 1
  [ "$bp" = "-" ] || return 1
  # In this shell, not in $( ): tracker_kind warms its per-process cache.
  tracker_kind "$p" >/dev/null 2>&1 || return 1
  TCMD_KIND=$(tracker_kind "$p" 2>/dev/null) || { TCMD_KIND=""; return 1; }
  case "$TCMD_KIND" in linear|jira) return 0 ;; esac
  TCMD_KIND=""
  return 1
}

# tcmd_key <project> <tag> — see the header.
tcmd_key() {
  local p="${1:-}" tag="${2:-}" pre n
  TCMD_KEY=""
  pre=$(tracker_key_prefix "$p" 2>/dev/null) || return 1
  [[ "$pre" =~ ^[A-Za-z][A-Za-z0-9_]{0,15}$ ]] || return 1
  case "$tag" in
    t:*)
      [[ "${tag#t:}" =~ ^${pre}-([1-9][0-9]{0,9})$ ]] || return 3
      n="${BASH_REMATCH[1]}" ;;
    i:*)
      [[ "${tag#i:}" =~ ^([1-9][0-9]{0,9})$ ]] || return 3
      n="${BASH_REMATCH[1]}" ;;
    *)
      [[ "$tag" =~ ^([1-9][0-9]{0,9})$ ]] || return 3
      n="${BASH_REMATCH[1]}" ;;
  esac
  TCMD_KEY="$pre-$n"
  return 0
}

# _tcmd_one_line <text> — one result line (tabs and newlines become spaces).
_tcmd_one_line() { printf '%s\n' "$(printf '%s' "$1" | tr '\t\n' '  ')"; }

# _tcmd_has_hold <ticket-file> — rc 0 when a label named hold (any case) is on.
_tcmd_has_hold() {
  jq -e '[(.labels // [])[] | tostring | ascii_downcase] | index("hold") != null' "$1" >/dev/null 2>&1
}

# _tcmd_posted <ticket-file> <marker> [prefix] — rc 0 when a comment carries the
# marker or starts with prefix, 1 when none does, 2 when the file is no ticket.
_tcmd_posted() {
  jq -e --arg m "$2" --arg p "${3:-}" \
    'if (.comments | type) != "array" then error("no thread") else . end
     | [.comments[] | (.body // "") | select(contains($m) or ($p != "" and startswith($p)))] | length > 0' \
    "$1" >/dev/null 2>&1
  case $? in 0) return 0 ;; 1) return 1 ;; *) return 2 ;; esac
}

# tcmd_hold <hold|unhold> <project> <tag> <reason> <actor> — see the header.
tcmd_hold() (
  verb="${1:-}" project="${2:-}" tag="${3:-}" reason="${4:-}" actor="${5:-}"
  note="" changed=0
  case "$verb" in hold|unhold) ;; *) echo "refused: bad verb"; exit 3 ;; esac
  tcmd_key "$project" "$tag"; rc=$?
  case "$rc" in
    0) key="$TCMD_KEY" ;;
    3) echo "refused: bad ticket"; exit 3 ;;
    *) echo "ticket hold not changed: the ticket key prefix of $project could not be read; retry"; exit 1 ;;
  esac
  if ! tracker_context "$project" console-command 2>/dev/null; then
    echo "ticket hold not changed: tracker context for $project could not be read (${TRK_CTX_MISSING:-context}); retry"; exit 1
  fi
  f=$(mktemp) || { echo "ticket hold not changed: no temp file"; exit 1; }
  trap 'rm -f "$f" "${f}.c" "${f}.r"' EXIT
  tracker_read "$key" > "$f" 2>/dev/null; rc=$?
  case "$rc" in
    0) jq -e 'type == "object"' "$f" >/dev/null 2>&1 || { echo "ticket hold not changed: $key read unparseable; retry"; exit 1; } ;;
    1) echo "refused: $key not found"; exit 3 ;;
    *) echo "ticket hold not changed: $key could not be read; retry"; exit 1 ;;
  esac
  [ "$(jq -r '.state // "open"' "$f")" = closed ] && { echo "refused: $key is closed"; exit 3; }
  had=false; _tcmd_has_hold "$f" && had=true

  if [ "$verb" = hold ] && [ "$had" != true ]; then
    tracker_label_add "$key" hold >/dev/null 2>&1; rc=$?
    [ "$rc" = 0 ] || { echo "hold not set: label add failed (tracker rc $rc)"; exit 1; }
    changed=1
  elif [ "$verb" = unhold ] && [ "$had" = true ]; then
    tracker_label_remove "$key" hold >/dev/null 2>&1; rc=$?
    case "$rc" in
      0) changed=1 ;;
      44) ;;
      *) echo "hold not lifted: label remove failed (tracker rc $rc)"; exit 1 ;;
    esac
  fi

  if [ "$changed" = 1 ]; then
    if [ "$verb" = hold ]; then
      text="Held from Mission Control by $actor: $reason. The \`hold\` label stops every build, rebuild and requeue of this ticket. Remove the label, or UNHOLD it from the console, to lift it."
    else
      text="Hold lifted from Mission Control by $actor: $reason."
    fi
    printf '%s' "$text" > "$f.c"
    tracker_comment "$key" "$f.c" >/dev/null 2>&1; rc=$?
    [ "$rc" = 0 ] || note="$note; comment not posted (tracker rc $rc)"
  fi

  # The re-read: the label as the tracker now has it.
  if tracker_read "$key" > "$f.r" 2>/dev/null && jq -e 'type == "object"' "$f.r" >/dev/null 2>&1; then
    if _tcmd_has_hold "$f.r"; then verdict=held; why="hold label on $key"
    else verdict=clear; why="no hold label on $key"; fi
  else
    verdict=unreadable; why="re-read failed"
  fi
  if [ "$verb" = hold ]; then
    status=held; [ "$verdict" = unreadable ] && why="re-read unreadable: $why"
    if [ "$changed" = 1 ]; then res="held $key (label added)"; else res="already held $key (label was on)"; fi
  else
    case "$verdict" in held) status=held ;; clear) status=clear ;; *) status=unknown ;; esac
    if [ "$changed" = 1 ]; then
      case "$status" in
        clear) res="hold lifted on $key" ;;
        held) res="hold label removed from $key; still held: $why" ;;
        *) res="hold label removed from $key; hold state unknown: $why" ;;
      esac
    else
      case "$status" in
        clear) res="hold label was not on $key; not held" ;;
        held) res="hold label was not on $key; still held: $why" ;;
        *) res="hold label was not on $key; hold state unknown: $why" ;;
      esac
    fi
  fi

  detail="$verb by $actor at $(date -u +%Y-%m-%dT%H:%M:%SZ): $reason | $why"
  if ! command -v job_ledger_put >/dev/null 2>&1; then note="$note; card not updated (no jobs client)"
  elif ! job_ledger_put ticket_hold "$project#$key" "$status" "$detail"; then
    note="$note; card not updated (ledger http=${JOBS_HTTP:-unreachable})"
  fi
  _tcmd_one_line "$res$note"
  exit 0
)

# tcmd_comment_cmd <project> <n> <payload-json> <marker> <command-id> — see the header.
tcmd_comment_cmd() (
  project="${1:-}" n="${2:-}" payload="${3:-}" marker="${4:-}" id="${5:-}"
  tcmd_key "$project" "$n"; rc=$?
  case "$rc" in
    0) key="$TCMD_KEY" ;;
    3) echo "refused: bad issue"; exit 3 ;;
    *) echo "comment not posted: the ticket key prefix of $project could not be read; retry"; exit 1 ;;
  esac
  if ! tracker_context "$project" console-command 2>/dev/null; then
    echo "comment not posted: tracker context for $project could not be read (${TRK_CTX_MISSING:-context}); retry"; exit 1
  fi
  f=$(mktemp) || { echo "comment not posted: no temp file"; exit 1; }
  trap 'rm -f "$f" "${f}.c"' EXIT
  # Never post blind: a failed or partial thread read posts nothing.
  tracker_read "$key" > "$f" 2>/dev/null; rc=$?
  [ "$rc" = 0 ] || { echo "comment not posted: comments read failed on $key; retry"; exit 1; }
  _tcmd_posted "$f" "$marker"; rc=$?
  case "$rc" in
    0) echo "comment already posted on $key (command $id)"; exit 0 ;;
    1) ;;
    *) echo "comment not posted: comments read failed on $key; retry"; exit 1 ;;
  esac
  jq -j --arg m "$marker" '.body + "\n\n" + $m' <<<"$payload" > "$f.c" 2>/dev/null \
    || { echo "comment not posted on $key (bad body)"; exit 1; }
  tracker_comment "$key" "$f.c" >/dev/null 2>&1; rc=$?
  [ "$rc" = 0 ] || { echo "comment not posted on $key (tracker rc $rc)"; exit 1; }
  echo "commented on $key (command $id)"
  exit 0
)

# _tcmd_post <key> <text> — one tracker_comment from a temp file. Prints the
# reason on failure. rc 0 posted, 1 not. Needs tracker_context first.
_tcmd_post() {
  local key="$1" text="$2" cf rc
  cf=$(mktemp) || { echo "comment not posted: no temp file"; return 1; }
  printf '%s' "$text" > "$cf"
  tracker_comment "$key" "$cf" >/dev/null 2>&1; rc=$?
  rm -f "$cf"
  [ "$rc" = 0 ] || { echo "comment not posted: tracker rc $rc"; return 1; }
  return 0
}

# tcmd_steer_one <note-json> — see the header. Prints the detail line; rc 0 ok.
tcmd_steer_one() (
  note="${1:-}"
  project=$(jq -r '.project // ""' <<<"$note"); ticket=$(jq -r '.ticket // ""' <<<"$note")
  mode=$(jq -r '.mode // ""' <<<"$note"); text=$(jq -r '.text // ""' <<<"$note")
  actor=$(jq -r '.actor // "console"' <<<"$note"); id=$(jq -r '.id // ""' <<<"$note")
  mark=$'\n\n'"<!-- steer-note:$id -->"
  case "$mode" in ticket|hold) ;; *) echo "refused: mode $mode is not delivered by the hub"; exit 1 ;; esac
  tcmd_key "$project" "t:$ticket"; rc=$?
  case "$rc" in
    0) key="$TCMD_KEY" ;;
    3) echo "refused: $project $ticket is not a ticket of this project"; exit 1 ;;
    *) echo "the ticket key prefix of $project could not be read; retry"; exit 1 ;;
  esac
  if ! tracker_context "$project" console-command 2>/dev/null; then
    echo "tracker context for $project could not be read (${TRK_CTX_MISSING:-context}); retry"; exit 1
  fi
  f=$(mktemp) || { echo "no temp file"; exit 1; }
  trap 'rm -f "$f"' EXIT
  case "$mode" in
    ticket)
      if tracker_read "$key" > "$f" 2>/dev/null; then _tcmd_posted "$f" "<!-- steer-note:$id -->"; rc=$?; else rc=2; fi
      case "$rc" in
        0) echo "comment already on $key"; exit 0 ;;
        2) echo "comment not posted: the comments on $key could not be read"; exit 1 ;;
      esac
      _tcmd_post "$key" "Note from $actor, sent from Mission Control:"$'\n\n'"$text$mark" || exit 1
      echo "comment posted on $key" ;;
    hold)
      command -v thc_run >/dev/null 2>&1 || { echo "hold not set: bin/lib/ticket-hold-cmd.sh not loaded"; exit 1; }
      # thc_run writes "console" for an actor outside its pattern.
      ta="$actor"; [[ "$ta" =~ ^[A-Za-z0-9._@-]{1,96}$ ]] || ta=console
      if tracker_read "$key" > "$f" 2>/dev/null; then
        _tcmd_posted "$f" "<!-- steer-note:$id -->" "Held from Mission Control by $ta: $text. "; held=$?
      else held=2; fi
      [ "$held" = 2 ] && { echo "hold not set: the comments on $key could not be read"; exit 1; }
      payload=$(jq -nc --arg t "$key" --arg r "$text" --arg a "$actor" '{ticket:$t,reason:$r,actor:$a}')
      res=$(thc_run hold "$project" "$payload"); rc=$?
      [ "$rc" = 0 ] || { echo "hold not set: $res"; exit 1; }
      if [ "$held" = 0 ]; then echo "$res; the note was already on $key"; exit 0; fi
      case "$res" in
        "already held"*)
          cr=$(_tcmd_post "$key" "Note from $actor while this ticket is held, sent from Mission Control:"$'\n\n'"$text$mark") \
            || { echo "$res; $cr"; exit 1; } ;;
        *"comment not posted"*) echo "$res"; exit 1 ;;
      esac
      echo "$res" ;;
  esac
  exit 0
)
