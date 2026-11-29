# shellcheck shell=bash
# bin/lib/mc-dirty-rebase.sh — BH-9438 item 6 (BH-10584). Sourced, never run.
#
# A DIRTY PR that Mergify only WAITS on gets the conductor rebase.
#
# A `@mergifyio queue` request on a PR that conflicts with main puts a check
# titled "Waiting for queue conditions to match" on the head and no label
# (project-6 #2300). mc_mergify_holds (bin/lib/mc/queue.sh) reads that check as
# a hold, which is right for a PR that can still match its conditions: a push
# cancels the request. A DIRTY PR can never match them, so the hold waited for
# ever and the gate logged `LAND_SKIP mergify-queue … no needs-rebase rebase`
# on every head. The rebase is the only thing that can free it.
#
# A running batch is still a hold: a `queued`/`checking` label, or any live
# Mergify check that is not a queue-conditions wait ("In merge queue", "The
# pull request is embarked for merge", ...).
#
# Knob MC_DIRTY_REBASE (row catalog/lanes.d/merge-conductor.knobs.d/MC_DIRTY_REBASE.json):
# 1 = on (the code fallback below), 0 = the hold as before.

# mc_mergify_waiting_only <owner/repo> <pr-url> <head-sha>
#   rc 0  every live Mergify check on the head that is not a failure and not a
#         dequeue is a queue-conditions wait. Prints the first title.
#   rc 1  some other live check remains (a running batch), or none remains.
#   rc 2  the check runs could not be read.
mc_mergify_waiting_only() {
  local chk rc
  command -v mc_mergify_check_live >/dev/null 2>&1 || return 2
  chk=$(mc_mergify_check_live "$1" "$2" "$3"); rc=$?
  [ "$rc" = 0 ] || return 2
  # The same failure and dequeue filter mc_mergify_holds applies.
  chk=$(printf '%s\n' "$chk" | grep -vE '^[^|]*\|(failure|cancelled|timed_out|action_required|startup_failure|stale)\|' \
        | grep -viE '^[^|]*\|[^|]*\|(.*dequeued|another queue action already ran)' | sed '/^$/d' || true)
  [ -n "$chk" ] || return 1
  # Any line whose title is not a queue-conditions wait is a running batch.
  grep -qviE '^[^|]*\|[^|]*\|.*wait.*queue conditions' <<<"$chk" && return 1
  printf '%s' "$(head -1 <<<"$chk" | cut -d'|' -f3 | tr -d '\t\r')"
  return 0
}

# mc_dirty_unheld <what> <why> — reads pr_worker's row variables
#   (MSTATE MGABLE RAWLBL SLUG URL HEAD KEY). <why> is what mc_mergify_holds
#   printed. rc 0 when the hold is only a queue-conditions wait on a DIRTY (or
#   CONFLICTING) PR: the attempt mark `dirtyunheld <key> <head>` is written and
#   one REBASE_DIRTY_UNHELD line is logged per (PR, head). rc 1 otherwise: the
#   caller keeps the hold.
mc_dirty_unheld() {
  local what="${1:-rebase}" why="${2:-}" title mark
  [ "${MC_DIRTY_REBASE:-1}" != 0 ] || return 1
  { [ "${MSTATE:-}" = DIRTY ] || [ "${MGABLE:-}" = CONFLICTING ]; } || return 1
  case "$why" in "Mergify label"*) return 1 ;; esac
  grep -qE '(^|,)(queued|checking)(,|$)' <<<"${RAWLBL:-}" && return 1
  title=$(mc_mergify_waiting_only "${SLUG:-}" "${URL:-}" "${HEAD:-}") || return 1
  mark="dirtyunheld ${KEY:-} ${HEAD:-}"
  mc_attempt_has "$mark" 2>/dev/null \
    || mc_log "${KEY:-} REBASE_DIRTY_UNHELD ${HEAD:0:8} — DIRTY, and Mergify only waits on its queue conditions (\"$title\"), not a running batch; the conductor $what rebase runs (BH-9438 item 6)"
  mc_attempt_put "$mark"
  return 0
}

# mc_dirty_push_ok <owner/repo> <pr-url> <head-sha> — the hub push-time read.
#   rc 0 when the gate wrote `dirtyunheld <slug>#<num> <head>` for this head AND
#   Mergify still only waits on its queue conditions. rc 1 otherwise.
mc_dirty_push_ok() {
  local slug="$1" url="$2" head="$3" num
  [ "${MC_DIRTY_REBASE:-1}" != 0 ] || return 1
  num="${url##*/}"
  case "$num" in ''|*[!0-9]*) return 1 ;; esac
  mc_attempt_has "dirtyunheld $slug#$num $head" 2>/dev/null || return 1
  mc_mergify_waiting_only "$slug" "$url" "$head" >/dev/null
}
