#!/bin/bash
# shellcheck shell=bash
# bin/lib/review-ready.sh — BH-11928: may this head merge, as far as its planned
# specialist lenses go. The reading half of bin/lib/review-specialists.sh (which
# loads this file). Sourced, never run.
#
# WHY ITS OWN FILE. bin/lib/verdict-status.sh loads it on every verdict post, also on
# a Mac with bash 3.2 (tests/lead-verdict-bash32.bh-3565-test.sh lints everything that
# post can load). The router loads libs that need bash 4, so it must not be in reach.
#
#   rs_ready <owner/repo> <head> [pr|-] [project]
#       May this head merge, as far as the specialist lenses go (GET
#       /api/review-plan/ready, asked twice at most). Its readers: vs_publish, the
#       conductor hold, the batch train, mru_conductor_hold (the Mr Red requeue), the
#       external-PR enqueue (_ae_gates), afq_conductor_gates, the migration lane
#       (ml_gate_pr, before it applies) and rs_merge_hold. With no project it is looked up in fleet.conf.
#       rc 0  yes: every planned lens stands, or the mode is not enforce, or a human
#             MERGE stands on the head (read only when the answer is no and <pr> is known)
#       rc 1  no; RS_WHY says what is owed and RS_OWED is the JSON list
#       rc 2  the answer, or the human verdict, could not be read, and the mode is
#             known to be enforce (_rsp_mode). A caller holds.
#       rc 3  no hold. RS_WHY empty: nothing to ask (no jobs client, no JOBS_URL or
#             HARNESS_SECRET, or the worker answers 404: it has no such route; the
#             route itself never does). RS_WHY set: the plan could not be read and
#             the mode is shadow, off or unknown; the caller logs it and goes on. One
#             route that is down must not stop every merge of a fleet that has not
#             switched the lenses on, nor the rollback to shadow.
#
#   rs_merge_hold <owner/repo> <pr> <head> <project|-> <log file> <line prefix>
#       rs_ready for a lane that merges by itself: bin/review-prs.sh, the tier-1 merge
#       (bin/lib/rb/result.sh), bin/merge-queue.sh and bin/merge-sweep.sh.
#       rc 0  do not merge (rs_ready rc 1 or 2); one MERGE_HELD line says why
#       rc 1  no objection; an unread plan that holds nothing is one line
#       A head with no plan at all (a PR that the conductor does not list has nobody to
#       ask for it) gets a lead review request, which plans it. The worker keeps one
#       request per (PR, head), so a repeat adds none.
#
# The caller loads bin/jobs-client.sh. Private names are _rsp_*.

RS_WHY=""; RS_OWED="[]"
# The words in a request's notes that make it lens-only on a head with a lead MERGE
# (rs_only). Written by mc_specialists_hold and lg_tick_specialists.
RS_ASK_NOTE="auto: specialist-lenses"

# _rsp_project <owner/repo> — its fleet.conf project; nothing when it has none.
_rsp_project() {
  local f="${FLEET_CONF:-${HARNESS:-${H:-}}/fleet.conf}"
  [ -r "$f" ] || f="${BASH_SOURCE[0]%/*}/../../fleet.conf"
  awk -v r="$1" '$1 !~ /^#/ && $2 == r {print $1; exit}' "$f" 2>/dev/null
}

# _rsp_mode <project> — the mode that this box knows when the plan route does not
#   answer: row review.specialists_mode.<project>, else review.specialists_mode, else
#   shadow (the order and the fallback of modeOf in worker/jobs/src/routes/review-plan.js).
#   When the settings cannot be read, the box cache at any age answers: lane-gate uses
#   it as its outage copy too. No copy: prints nothing.
_rsp_mode() {
  local p key v rc f="${JOBS_HARNESS:-${HARNESS:-${H:-}}}/state/settings-cache.json"
  p=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  for key in ${p:+"review.specialists_mode.$p"} review.specialists_mode; do
    rc=1; v=""
    command -v setting_get >/dev/null 2>&1 && { rc=0; v=$(JOBS_ALERT=0 setting_get "$key" 2>/dev/null) || rc=$?; }
    if [ "$rc" != 0 ] && [ "$rc" != 2 ]; then
      v=$(jq -r --arg k "$key" 'if (.values | type) == "object" then .values[$k] // .seeded[$k] // "" else error("no copy") end' "$f" 2>/dev/null) || return 0
    fi
    v=$(printf '%s' "$v" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')
    case "$v" in off|shadow|enforce) printf '%s' "$v"; return 0 ;; esac
  done
  printf shadow
}

# _rsp_unread <project> <why> — the rc of rs_ready when the plan was not read.
_rsp_unread() {
  local m; m=$(_rsp_mode "$1")
  RS_WHY="$2"
  [ "$m" != enforce ] || return 2
  RS_WHY="$2; no hold, review.specialists_mode is ${m:-unknown}"
  return 3
}

rs_ready() {
  local slug="$1" head pr="${3:-}" project="${4:-}" q t i rc ans line
  RS_WHY=""; RS_OWED="[]"
  head=$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')
  command -v _jobs_req >/dev/null 2>&1 && [ -n "${JOBS_URL:-}" ] && [ -n "${HARNESS_SECRET:-}" ] || return 3
  case "$pr" in ''|*[!0-9]*) pr="" ;; esac
  [ -n "$project" ] || project=$(_rsp_project "$slug")
  q=$(jq -rn --arg r "$slug" --arg h "$head" --arg p "$pr" --arg j "$project" '"repo=\($r|@uri)&head=\($h|@uri)"
    + (if $p == "" then "" else "&pr=\($p)" end) + (if $j == "" then "" else "&project=\($j|@uri)" end)' 2>/dev/null) || { _rsp_unread "$project" "the review plan could not be asked for"; return; }
  t=$(mktemp "${TMPDIR:-/tmp}/review-ready.XXXXXX" 2>/dev/null) || { _rsp_unread "$project" "the review plan could not be asked for (no scratch file)"; return; }
  ans=""
  for i in 1 2; do
    # To a file: JOBS_HTTP is set in this shell only.
    rc=0; JOBS_ALERT=0 _jobs_req GET "/api/review-plan/ready?$q" > "$t" 2>/dev/null || rc=$?
    if [ "$rc" = 2 ] && [ "${JOBS_HTTP:-}" = 404 ]; then rm -f "$t"; return 3; fi
    if [ "$rc" = 0 ] && jq -e '(.ready | type) == "boolean" and (.owed | type) == "array"' "$t" >/dev/null 2>&1; then ans=$(cat "$t"); break; fi
  done
  rm -f "$t"
  if [ -z "$ans" ]; then _rsp_unread "$project" "the review plan could not be read (HTTP ${JOBS_HTTP:-none})"; return; fi
  RS_WHY=$(jq -r '.why // "" | tostring | gsub("[\u0000-\u001f]"; " ")' <<<"$ans"); RS_OWED=$(jq -c .owed <<<"$ans")
  [ "$(jq -r .ready <<<"$ans")" != true ] || return 0
  [ -n "$RS_WHY" ] || RS_WHY="a specialist review is owed"
  [ -n "$pr" ] || return 1
  # shellcheck source=bin/lib/verdicts.sh
  command -v vd_standing >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/verdicts.sh" 2>/dev/null || return 1
  rc=0; line=$(vd_standing "$slug" "$pr" "$head" 2>/dev/null) || rc=$?
  case "$rc" in
    0) case "$(cut -f1,2 <<<"$line" | tr '\t' ' ')" in "MERGE human"|"MERGE-WITH-NOTES human") return 0 ;; esac ;;
    1) ;;
    *) RS_WHY="$RS_WHY; the standing verdict could not be read"; return 2 ;;
  esac
  return 1
}

rs_merge_hold() {
  local slug="$1" pr="$2" head="$3" project="${4#-}" log="${5:-/dev/null}" prefix="${6:-}" rc=0 cli="${HARNESS:-${H:-}}/bin/lead-verdict.sh" ask=""
  rs_ready "$slug" "$head" "$pr" "$project" || rc=$?
  case "$rc" in
    1|2) ;;
    3) [ -z "$RS_WHY" ] || printf '%s specialist-review on %s: %s\n' "$prefix" "${head:0:12}" "$RS_WHY" >> "$log"; return 1 ;;
    *) return 1 ;;
  esac
  if [ "$rc" = 1 ] && jq -e 'any(.[]; .lens == "router" and .status == null)' <<<"$RS_OWED" >/dev/null 2>&1; then
    if [ -r "$cli" ] && bash "$cli" request "$slug" "$pr" "$head" --notes "$RS_ASK_NOTE on ${head:0:12}" >/dev/null 2>&1; then ask="; its review plan was asked for"
    else ask="; its review plan could not be asked for"; fi
  fi
  printf '%s MERGE_HELD specialist-review on %s: %s%s — not merged this pass\n' "$prefix" "${head:0:12}" "$RS_WHY" "$ask" >> "$log"
  return 0
}
