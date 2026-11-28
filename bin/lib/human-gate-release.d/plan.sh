# shellcheck shell=bash
# bin/lib/human-gate-release.d/plan.sh — the plan lane's human-gate release
# (BH-9559 part A). hg_release plan <repo> <key> <answer> calls hgr_plan.
#
# hgr_plan <project> <KEY> <answer> [ticket-id] [size] [kind]
#   requeues the ticket through bin/queue-line-put.sh, with the answer in the
#   queue line's reason (one line, first 200 characters).
#
#   THE TICKET ID IS RESOLVED, NEVER GUESSED (BH-9581 refute review). On a
#   product board the board id is not the key's number (TK-4 is board id
#   1004), and a requeue line `TK-4 4 ...` launches a build of board ticket 4
#   under key TK-4. With no ticket-id argument, the id comes from, in order:
#     1. the tracker: github-issues -> the key's number; jira|linear -> the key
#        itself (tracker_kind, bin/lib/tracker.sh; without it, fleet.conf
#        column 4 `-` is github-issues, the test bin/human-gate-sweep.sh's
#        hgs_target applies);
#     2. a board tracker: state/<p>.keymap.json (key -> id), the map
#        bin/triage-gate.sh rebuilds every tick;
#     3. the key's existing READY-QUEUE.log line (its second field).
#   None of these: rc 7, one stderr line, no queue write.
#
#   SIZE AND KIND ARE KEPT. queue-line-put.sh keeps one line per key and
#   replaces a different one, so a line that says size=L kind=migration is
#   never overwritten with M/feature. With no size or kind argument, the
#   existing line's values are used; with no line, M and feature.
#
#   A CONSOLE ANSWER IS POSTED ON THE THREAD FIRST (HG_ANSWERED_BY=console,
#   hgr_plan_thread_post below): the planner reads the thread, not the queue
#   line. A failed post requeues nothing (rc 8).
#
# rc = queue-line-put's rc; rc 1 with no HARNESS root; rc 7 when the ticket id
# does not resolve; rc 8 when a console answer could not be posted.
hgr_plan() {
  local p="${1:-}" key="${2:-}" ans="${3:-}" tid="${4:-}" size="${5:-}" kind="${6:-}" root="${HARNESS:-${H:-}}"
  local here line qtid="" qsize="" qkind="" tk=""
  [ -n "$root" ] && [ -x "$root/bin/queue-line-put.sh" ] || { echo "hgr_plan: no bin/queue-line-put.sh (no HARNESS root)" >&2; return 1; }
  here="${BASH_SOURCE[0]%/*}"

  # The key's existing queue line, for its id, size and kind.
  line=$(awk -v k="$key" -v pp="project=$p" '$1 == k && $NF == pp' "$root/logs/READY-QUEUE.log" 2>/dev/null | tail -1)
  if [[ "$line" =~ ^[^[:space:]]+\ ([^[:space:]=]+)\ size=(S|M|L|XL)\ kind=(bug|feature|copy|migration|infra)\  ]]; then
    qtid="${BASH_REMATCH[1]}"; qsize="${BASH_REMATCH[2]}"; qkind="${BASH_REMATCH[3]}"
  fi

  if [ -z "$tid" ]; then
    if ! command -v tracker_kind >/dev/null 2>&1; then
      # shellcheck source=bin/lib/tracker.sh
      . "$here/../tracker.sh" 2>/dev/null || . "$root/bin/lib/tracker.sh" 2>/dev/null || true
    fi
    if command -v tracker_kind >/dev/null 2>&1; then
      tk=$(HARNESS="$root" tracker_kind "$p" 2>/dev/null) || tk=""
    fi
    if [ -z "$tk" ] && command -v tracker_board_prefix >/dev/null 2>&1; then
      case "$(HARNESS="$root" tracker_board_prefix "$p" 2>/dev/null)" in
        -) tk=github-issues ;;
        ?*) tk=board ;;
      esac
    fi
    case "$tk" in
      github-issues) [[ "$key" =~ ^[A-Z]+-([0-9]+)$ ]] && tid="${BASH_REMATCH[1]}" ;;
      jira|linear) tid="$key" ;;
      *) tid=$(jq -r --arg k "$key" 'if type == "object" then (.[$k] // empty | tostring) else empty end' "$root/state/$p.keymap.json" 2>/dev/null) || tid="" ;;
    esac
    [ -n "$tid" ] || tid="$qtid"
    if [ -z "$tid" ]; then
      echo "hgr_plan: $p $key: refused: no ticket id (tracker '${tk:-unknown}', not in state/$p.keymap.json, no queue line); nothing requeued" >&2
      return 7
    fi
  fi
  [ -n "$size" ] || size="${qsize:-M}"
  [ -n "$kind" ] || kind="${qkind:-feature}"
  ans=$(printf '%s' "$ans" | tr '\r\n\t' '   ' | tr -s ' ' | sed 's/^ //; s/ $//')
  if [ "${HG_ANSWERED_BY:-}" = console ]; then
    hgr_plan_thread_post "$p" "$key" "$tid" "$ans" || return 8
  fi
  "$root/bin/queue-line-put.sh" "$p" "$key" "$tid" "$size" "$kind" "human-gate answer (plan): ${ans:0:200}"
}

# hgr_plan_thread_post <project> <KEY> <ticket-id> <answer>
#   THE PLANNER READS THE THREAD, NOT THE QUEUE LINE (BH-9581 refute review,
#   data-loss). The plan stage plans from the ticket's text and comments; no
#   planner reads human_gates or the READY-QUEUE reason. A reply or a default
#   is already on the thread (the person's comment; the sweep's "No reply by"
#   comment). A console answer is not, so hgr_plan posts it here, as the
#   harness, through the tracker seam bin/trk (every tracker kind), BEFORE the
#   requeue. Without this the next plan does not see the answer, blocks on the
#   same question, and asks it again.
#   The gate id and question come from HG_GATE_ID and HG_QUESTION (set by
#   bin/unblock-reply.sh gate_reply); both are optional.
#   rc 0 posted. rc 1 not posted: one stderr line and one alert line, and the
#   caller requeues nothing (a requeue without the answer re-asks the client).
hgr_plan_thread_post() {
  local p="$1" key="$2" tid="$3" ans="$4" root="${HARNESS:-${H:-}}" q f rc=0 gid=""
  q=$(printf '%s' "${HG_QUESTION:-}" | tr '\r\n\t' '   ' | tr -s ' ' | sed 's/^ //; s/ $//')
  [[ "${HG_GATE_ID:-}" =~ ^[0-9]{1,15}$ ]] && gid=" (gate g-$HG_GATE_ID)"
  f=$(mktemp "${TMPDIR:-/tmp}/hgr-plan.XXXXXX") || { echo "hgr_plan: $p $key: no temp file; the answer was not posted, nothing requeued" >&2; return 1; }
  {
    printf 'Answer to the open question%s, given on the team console: %s\n' "$gid" "$ans"
    [ -n "$q" ] && printf '\nThe question was: %s\n' "$q"
    printf '\nWe will plan this ticket again with this answer.\n'
  } > "$f"
  if [ -x "$root/bin/trk" ]; then
    HARNESS="$root" "$root/bin/trk" comment "$p" "$tid" --body-file "$f" >/dev/null 2>&1 || rc=$?
  else
    rc=127
  fi
  rm -f "$f"
  [ "$rc" = 0 ] && return 0
  echo "hgr_plan: $p $key: the console answer was not posted on ticket $tid (bin/trk rc $rc); nothing requeued" >&2
  [ -x "$root/bin/alert-line.sh" ] && "$root/bin/alert-line.sh" --project "$p" --id "human-gate-plan-post-$p-$key" \
    "hgr_plan: $p $key: the console answer${gid} is stored in human_gates but was not posted on ticket $tid (bin/trk rc $rc), so $key was not requeued. Post the answer on the ticket, then requeue $key: $ans" >/dev/null 2>&1
  return 1
}
