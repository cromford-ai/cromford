# shellcheck shell=bash
# bin/merge-conductor.d/bh-11152-eject-handoff.sh — A GREEN HEAD THE MERGE
# QUEUE EJECTED FOR FAILING CHECKS GOES TO bin/blocked-resolver.sh AS
# `queue-dequeued`, NOT TO WAIT_CI (BH-11152 item 1). Sourced by
# bin/merge-conductor.sh (the BH-7453 fragment block); functions only, no side
# effect at source time.
#
# WHY. project-4 #2542, 2026-11-26 18:42: Mergify ejected head f2dc9499 with
# `checks (Unit tests …, Unit tests shard 4/4)`. The head was green alone; the
# failure existed only merged in the batch. The row went to WAIT_CI and logged
# `WAIT_CI … ci=green` 48 times over 84 hours, with no owner. A green head has
# nothing for CI to do, and a culprit head is never re-queued (BH-5819), so
# only a fix round against the failing batch checks can move it.
#
# THE RULE. The row parks BLOCKED_HUMAN `queue-dequeued: checks (<names>)`, a
# resolver-owned, sticky hand-off (mc_resolver_owns, mc_handoff_owns), and the
# resolver is started for this PR now (mc_ejh_fix_now, the mc_eject_fix_now
# pattern). The resolver writes the `.dequeue` brief onto its record
# (bin/blocked-resolver.d/bh-11152-capped-block.sh brqd_note) and runs one fix
# round; at its cap it rebuilds fresh, then ABANDONED.
# Two call sites:
#   mc_ejh_settle  the settle pass, first ejection, when Mergify's dequeue code
#                  is CHECKS_FAILED (QDQ `checks-failed:`): Mergify named this
#                  PR's own checks, so the row never says WAIT_CI.
#   mc_ejh_apply   the open pass, after the re-entry arm, only for a row the
#                  arm named the culprit (WHY `ejected on <head> as the
#                  culprit:`, mc_ejh_culprit_why) and left in WAIT_CI with
#                  green CI. A batch-wide dequeue, a main-red hold, an
#                  unreadable branch or any other WAIT_CI reason is left as it
#                  is (BH-11746: an allow-list, not a deny-list). A row the arm
#                  means to requeue (MC_EJH_REQUEUE_DUE=1) is left to it.
# Both hand off only when ALL of these are true: the knob is 1, the newest
# eject-cause line for the head is `checks` with names, CI is green on the
# head, and the head has no requeued mark, no live batch-victim solo run and
# no dequeue-watch culprit mark (that lane owns its fix round).
#
# MARKS (the conductor's attempt ledger): `ejhfix <key> <head>` once per (PR,
# head), written before the launch; `ejhfix-unread <key> <head>` counts the
# failed runs reads (MC_EJH_RUNS_READ_MAX, default 3, then the hand-off goes
# on without runs).
# KNOB: MC_EJECT_HANDOFF (catalog/lanes.d/merge-conductor.knobs.d/
# MC_EJECT_HANDOFF.json), fallback 1; 0 = the row goes to WAIT_CI as before.

# mc_ejh_on — rc 0 when the knob is 1. The settings row
#   lane.merge-conductor.mc_eject_handoff through lane_knob, else the env var,
#   else 1. Anything but 0 or 1 reads as 1.
mc_ejh_on() {
  local v=""
  command -v lane_knob >/dev/null 2>&1 && v=$(lane_knob merge-conductor MC_EJECT_HANDOFF "${P:-}" 2>/dev/null)
  [ -n "$v" ] || v="${MC_EJECT_HANDOFF:-}"
  [ "$v" != 0 ]
}

# mc_ejh_checks <slug> <num> <head> — prints the failing checks of the newest
#   eject-cause record line for head; rc 1 when that line's cause is not
#   `checks`, its detail is empty, or there is no line for this head.
mc_ejh_checks() {
  local f l c d
  command -v ec_file >/dev/null 2>&1 && command -v _ec_find >/dev/null 2>&1 || return 1
  [ "${#3}" -ge 7 ] || return 1
  f=$(ec_file "$1" "$2") || return 1
  l=$(_ec_find "$f" "$3"); [ -n "$l" ] || return 1
  IFS=$'\t' read -r _ _ _ c d <<<"$l"
  [ "$c" = checks ] && [ -n "$d" ] || return 1
  printf '%s' "$d"
}

# mc_ejh_owned <key> <head> — rc 0 when another path owns this head: it was
#   re-queued (waiting for Mergify), a batch victim's solo run is live, or
#   dequeue-watch named it the culprit of its batch.
mc_ejh_owned() {
  [ -n "$(mc_requeued_mark "$1" "$2" 2>/dev/null)" ] && return 0
  command -v mc_bv_requeue_live >/dev/null 2>&1 && mc_bv_requeue_live "$1" "$2" && return 0
  mc_attempt_has "dqwculprit $1 $2" 2>/dev/null && return 0
  return 1
}

# mc_ejh_why <names> — the park reason.
mc_ejh_why() { printf 'queue-dequeued: checks (%s)' "$1"; }

# mc_ejh_line <key> <names> <head> <url> — the hand-off line. Its shape is
#   what bin/blocked-resolver.sh's br_handoff_lines parses.
mc_ejh_line() {
  mc_log "$1 BLOCKED_AGENT queue-dequeued: the merge queue ejected ${3:0:8} for failing checks ($2) and the head is green alone — handed to bin/blocked-resolver.sh (fix round with the failing batch checks): $4"
}

# mc_ejh_culprit_why <why> <head> — rc 0 when <why> is the culprit WHY for this
#   head: it starts with `ejected on <head:0:8> as the culprit:`. The writers
#   are the re-entry arm in config/merge-conductor.d/2700-the-settle-pass-of-
#   this-tick-ejected-it.txt (lines 19 and 47). rc 1 for a head under 8 chars.
mc_ejh_culprit_why() {
  [ "${#2}" -ge 8 ] || return 1
  case "$1" in "ejected on ${2:0:8} as the culprit:"*) return 0 ;; esac
  return 1
}

# mc_ejh_apply — the open pass. Reads and may set the pr_worker globals STATE
#   and WHY. rc 0 always.
mc_ejh_apply() {
  local names prev
  [ "${QUEUE:-0}" = 1 ] && [ "${STATE:-}" = WAIT_CI ] && [ "${CI:-}" = green ] || return 0
  [ "${MC_EJH_REQUEUE_DUE:-0}" = 1 ] && return 0
  mc_ejh_culprit_why "${WHY:-}" "${HEAD:-}" || return 0
  mc_ejh_on || return 0
  names=$(mc_ejh_checks "$SLUG" "$NUM" "$HEAD") || return 0
  mc_ejh_owned "$KEY" "$HEAD" && return 0
  command -v mc_ejection_live >/dev/null 2>&1 && ! mc_ejection_live "$KEY" "$HEAD" && return 0
  prev="$(mc_row_field "$KEY" 2 2>/dev/null) $(mc_row_field "$KEY" 7 2>/dev/null)"
  STATE=BLOCKED_HUMAN; WHY=$(mc_ejh_why "$names")
  case "$prev" in "BLOCKED_HUMAN queue-dequeued:"*) return 0 ;; esac
  mc_transition "$KEY" BLOCKED_HUMAN "$WHY" "$HEAD" "${REVIEWED:-}" "$URL" "${VERDICT:-}" "${MSTATE:-UNKNOWN}" "${REC:-}" >/dev/null || return 0
  mc_ejh_line "$KEY" "$names" "$HEAD" "$URL"
  mc_ejh_fix_now "$P" "$SLUG" "$KEY" "$HEAD" "$URL"
  return 0
}

# mc_ejh_settle <project> <slug> <key> <head> <url> <reviewed> <verdict>
#               <record> <eject-cause> <dequeue-reason>
#   The settle pass, first ejection. rc 0 = parked and handed off (the caller
#   skips its WAIT_CI transition); rc 1 = not this rule, the caller goes on.
mc_ejh_settle() {
  local p="$1" slug="$2" key="$3" head="$4" url="$5" rev="${6:-}" v="${7:-}" rec="${8:-}" ec="${9:-}" dq="${10:-}" names ci
  case "$dq" in checks-failed:*) ;; *) return 1 ;; esac
  [ "${ec%%$'\t'*}" = checks ] || return 1
  mc_ejh_on || return 1
  names=$(mc_ejh_checks "$slug" "${key##*#}" "$head") || return 1
  mc_ejh_owned "$key" "$head" && return 1
  ci=$(mc_ci_state "$slug" "$head" "${key##*#}" 2>/dev/null)
  [ "$ci" = green ] || return 1
  mc_transition "$key" BLOCKED_HUMAN "$(mc_ejh_why "$names")" "$head" "$rev" "$url" "$v" UNKNOWN "$rec" >/dev/null || return 1
  mc_ejh_line "$key" "$names" "$head" "$url"
  mc_ejh_fix_now "$p" "$slug" "$key" "$head" "$url"
  return 0
}

# mc_ejh_runs_read_max — MC_EJH_RUNS_READ_MAX: the settings row
#   lane.merge-conductor.mc_ejh_runs_read_max through lane_knob, else the env
#   var, else 3 (catalog/lanes.d/merge-conductor.knobs.d/MC_EJH_RUNS_READ_MAX.json).
#   A whole number clamped to [1, 10]; anything else reads as 3.
mc_ejh_runs_read_max() {
  local v=""
  command -v lane_knob >/dev/null 2>&1 && v=$(lane_knob merge-conductor MC_EJH_RUNS_READ_MAX "${P:-}" 2>/dev/null)
  [ -n "$v" ] || v="${MC_EJH_RUNS_READ_MAX:-}"
  case "$v" in ''|*[!0-9]*) v=3 ;; esac
  v=$((10#$v)); [ "$v" -lt 1 ] && v=1; [ "$v" -gt 10 ] && v=10
  printf '%s' "$v"
}

# mc_ejh_fix_now <project> <slug> <key> <head> <url> — once per (PR, head):
#   the failing batch run to mc_eject_runs_file, then bin/blocked-resolver.sh
#   for this one PR, detached (BR_ONLY_PR). Observe mode: one WOULD line. An
#   unreadable runs read (rc 2) writes no mark; the parked-row pass of the next
#   tick asks again, and the MC_EJH_RUNS_READ_MAX-th failure (default 3) hands
#   off without runs. rc 0 always.
mc_ejh_fix_now() {
  local p="$1" slug="$2" key="$3" head="$4" url="$5" runs="" rc=0 f tries max
  [ -n "$key" ] && [ -n "$head" ] || return 0
  mc_attempt_has "ejhfix $key $head" 2>/dev/null && return 0
  if [ "${ACTIONS:-0}" != 1 ]; then
    mc_log "$key would hand queue-dequeued to a fix round now with its failing batch run (observe mode: nothing written)"; return 0; fi
  command -v bej_eject_runs >/dev/null 2>&1 && { runs=$(bej_eject_runs "$slug" "${key##*#}" 1) || rc=$?; }
  if [ "$rc" = 2 ]; then
    tries=$(mc_attempt_count ejhfix-unread "$key" "$head")
    case "$tries" in ''|*[!0-9]*) tries=0 ;; esac
    max=$(mc_ejh_runs_read_max)
    if [ "$tries" -lt $((max - 1)) ]; then
      mc_attempt_put_n ejhfix-unread "$key" "$head"
      mc_log "$key queue-dequeued: the dequeue comments could not be read (rc 2, read $((tries + 1)) of $max) — the next tick's parked-row pass asks again"
      return 0
    fi
  fi
  mc_attempt_put "ejhfix $key $head"
  if [ -n "$runs" ]; then
    f=$(mc_eject_runs_file "$key")
    mkdir -p "$(dirname "$f")" 2>/dev/null
    { printf '%s\n' "$head"; printf '%s\n' "$runs"; } > "$f.tmp.$$" 2>/dev/null && mv -f "$f.tmp.$$" "$f" 2>/dev/null
  else
    mc_log "$key queue-dequeued: the failing batch run could not be read from Mergify's dequeue comments (rc $rc) — the fix round starts with the check names only"
  fi
  ( BR_ONLY_PR="$key" setsid "$MC_H/bin/blocked-resolver.sh" "$p" </dev/null >>"$MC_H/logs/blocked-resolver-cron.log" 2>&1 9>&- 8>&- 7>&- 6>&- & ) 2>/dev/null
  mc_log "$key queue-dequeued — bin/blocked-resolver.sh launch requested for this PR now (BR_ONLY_PR), its fix round handed $(grep -c . <<<"$runs") failing batch run(s): $url"
  return 0
}
