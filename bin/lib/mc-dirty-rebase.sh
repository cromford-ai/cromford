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

# ---------------------------------------------------------------------------
# BH-11635: a queue-conditions wait with NO queue request is not a hold.
#
# On a repo that queues by label (MC_MERGIFY_LABEL), Mergify posts the same
# "Waiting for queue conditions to match" check on every PR it has evaluated,
# with no label and no request. mc_mergify_holds read it as a hold, so a READY
# PR with a stale schema stamp never got its restamp rebase: the label cannot
# go on before the restamp, and only a push ends the wait (#10524, #11391).
#
# A request for this head is: a `$MC_MERGIFY_LABEL`, `queued` or `checking`
# label; this tick's autoenqueue `asked` mark; or an autoenqueue ledger row for
# `<url>@<head>` whose status is not `failed-*` (a failed send posted nothing).
# A ledger that cannot be read is a request (fail closed: a push cancels a
# waiting request, project-6 #2309). A running batch ("In merge queue",
# "embarked") is never a wait-only check list, so it stays a hold.
#
# mc_mergify_holds itself is unchanged: three of its callers pass no labels
# and cannot tell "no label" from "label not read". The rule is judged at the
# gate (labels known), written as the mark `norequnheld <key> <head>`, and read
# again at the push (mc_noreq_push_ok), the same as dirtyunheld above.
#
# Knob MC_NOREQ_WAIT (row catalog/lanes.d/merge-conductor.knobs.d/MC_NOREQ_WAIT.json):
# 1 = on (the code fallback below), 0 = the hold as before.

# mc_noreq_request <pr-url> <head-sha> [labels-csv] [project] [key]
#   rc 0  a queue request exists for this head (see above).
#   rc 1  no request: no request label, no `asked` mark, and the ledger is a
#         real miss with no file line, or its status is `failed-*`.
#   rc 2  the ledger could not be read and the file ledger has no line.
mc_noreq_request() {
  local url="$1" head="$2" labels="${3:-}" p="${4:-}" key="${5:-}" lab="${MC_MERGIFY_LABEL:-merge-queue}"
  local l st="" rc=1 fst="" arr=()
  IFS=, read -r -a arr <<<"$labels"
  for l in "${arr[@]}"; do
    case "$l" in "$lab"|queued|checking) return 0 ;; esac
  done
  if [ -n "$p" ] && [ -n "$key" ] && declare -F _ae_marked >/dev/null 2>&1 \
     && _ae_marked "$p" asked "$key" "$head"; then
    return 0
  fi
  # One read, no backoff: this is a gate read, and a hold is the safe answer.
  if declare -F job_ledger_get >/dev/null 2>&1; then
    st=$(job_ledger_get autoenqueue "$url@$head" 2>/dev/null); rc=$?
  fi
  if [ "$rc" = 0 ] && [ -n "$st" ]; then
    case "$st" in failed-*) return 1 ;; *) return 0 ;; esac
  fi
  # A ledger miss is not "never sent" (bin/lib/autoenqueue.sh _ae_status): a
  # file line answers a miss as well as an outage.
  declare -F _ae_file_status >/dev/null 2>&1 && fst=$(_ae_file_status "$url" "$head")
  if [ -n "$fst" ]; then
    case "$fst" in failed-*) return 1 ;; *) return 0 ;; esac
  fi
  [ "$rc" = 2 ] && return 1
  return 2
}

# mc_mergify_req_holds <owner/repo> <pr-url> <head-sha> <labels-csv> [project] [key]
#   mc_mergify_holds plus the no-request rule. rc 0 held (prints the hold's
#   reason), rc 1 not held, rc 2 the check runs could not be read. rc 1 for a
#   wait-only check list only when the knob is on and mc_noreq_request answers
#   rc 1; every other case is mc_mergify_holds's own answer.
mc_mergify_req_holds() {
  local slug="$1" url="$2" head="$3" labels="${4:-}" p="${5:-}" key="${6:-}" why rc
  why=$(mc_mergify_holds "$slug" "$url" "$head" "$labels"); rc=$?
  if [ "$rc" = 0 ] && [ "${MC_NOREQ_WAIT:-1}" != 0 ]; then
    case "$why" in
      "Mergify label"*) : ;;
      *) if mc_mergify_waiting_only "$slug" "$url" "$head" >/dev/null; then
           mc_noreq_request "$url" "$head" "$labels" "$p" "$key"
           [ "$?" = 1 ] && return 1
         fi ;;
    esac
  fi
  printf '%s' "$why"
  return "$rc"
}

# mc_noreq_unheld <what> <why> — reads pr_worker's row variables
#   (SLUG URL HEAD KEY RAWLBL P). <why> is what mc_mergify_holds printed.
#   rc 0 when the hold is only a queue-conditions wait and no queue request
#   exists for this head: the attempt mark `norequnheld <key> <head>` is written
#   and one REBASE_NOREQ_UNHELD line is logged per (PR, head). rc 1 otherwise:
#   the caller keeps the hold.
mc_noreq_unheld() {
  local what="${1:-rebase}" why="${2:-}" title mark rc
  [ "${MC_NOREQ_WAIT:-1}" != 0 ] || return 1
  case "$why" in "Mergify label"*) return 1 ;; esac
  title=$(mc_mergify_waiting_only "${SLUG:-}" "${URL:-}" "${HEAD:-}") || return 1
  mc_noreq_request "${URL:-}" "${HEAD:-}" "${RAWLBL:-}" "${P:-}" "${KEY:-}"; rc=$?
  [ "$rc" = 1 ] || return 1
  mark="norequnheld ${KEY:-} ${HEAD:-}"
  mc_attempt_has "$mark" 2>/dev/null \
    || mc_log "${KEY:-} REBASE_NOREQ_UNHELD ${HEAD:0:8} — Mergify only waits on its queue conditions (\"$title\") and no queue request exists for this head (no ${MC_MERGIFY_LABEL:-merge-queue}/queued/checking label, no autoenqueue ledger row); the conductor $what rebase runs (BH-11635)"
  mc_attempt_put "$mark"
  return 0
}

# mc_noreq_push_ok <owner/repo> <pr-url> <head-sha> [project] — the hub
#   push-time read. rc 0 only when the gate wrote `norequnheld <slug>#<num>
#   <head>`, Mergify still only waits on its queue conditions, a fresh label
#   read carries no request label, and mc_noreq_request answers rc 1 now.
#   Any read failure answers rc 1: the caller keeps the skip.
mc_noreq_push_ok() {
  local slug="$1" url="$2" head="$3" p="${4:-}" num lab rc
  [ "${MC_NOREQ_WAIT:-1}" != 0 ] || return 1
  num="${url##*/}"
  case "$num" in ''|*[!0-9]*) return 1 ;; esac
  mc_attempt_has "norequnheld $slug#$num $head" 2>/dev/null || return 1
  mc_mergify_waiting_only "$slug" "$url" "$head" >/dev/null || return 1
  command -v mc_pr_view >/dev/null 2>&1 || return 1
  lab=$(mc_pr_view "$url" .LABELS 2>/dev/null); rc=$?
  [ "$rc" = 0 ] || return 1
  mc_noreq_request "$url" "$head" "$lab" "$p" "$slug#$num"
  [ "$?" = 1 ]
}
