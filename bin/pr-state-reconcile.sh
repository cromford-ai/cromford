#!/bin/bash
# bin/pr-state-reconcile.sh tick — BH-4954 (BH-4950.1): the sweep that keeps the
# PR gate facts (`state='gate'` rows in pr_state_events, worker/jobs/src/lib/
# pr-gate.js) true when a webhook, an artifact hook or a verdict hook was lost.
# Every 15 minutes (cron/lanes/716-pr-state-reconcile.cron), for each repo in
# LEAD_REVIEW_AUTO_REPOS (lead-review-land's knob, read through its
# lane_env_apply; empty = not configured, nothing is written):
#   budget   gh_budget_low rc 0 = the repo is skipped this pass, no read at all.
#   db       pr_gate_facts <slug>: the folded facts. Unreadable = no corrections.
#   list     harness_pr_list open. Unreadable = next repo.
#   per open PR, the live head (prs_pr_get .head.sha) first; unreadable skips the
#   PR, because every other fact is judged against it. Then, in this order, one
#   correcting event per field whose db value differs from the live one:
#     head                  the live head
#     draft                 isDraft as 0/1 (db null reads as 0)
#     closed=0              only when the db says closed=1 (it is open again)
#     builder_approved_sha  job_verdict APPROVE with reviewed_sha == head, or
#                           job_verdict_headbound == reapproved@<head>; rc 1 = skipped
#     lead_verdict_*        vd_standing on the head; rc 2 = skipped
#     held                  hold_check_thread rc 1 = 1, rc 0 = 0; rc 2 = skipped
#     ci_green_sha=<head>   frp_ci state green; unreadable = skipped. Last, and
#                           only when the db is not already green on the head:
#                           it costs two GitHub reads.
#   closed   when the open list is complete (< 100 rows), every db PR that is not
#            closed and not in the list is read (gh_rest pulls/<n>); state closed
#            = closed=1. Unreadable = skipped. A full list skips this step.
# A sha fact is never corrected backwards (NULL is "no news"): it is always
# compared with `head`, so a new head already invalidates it.
# Each event: pr_gate_event_put <slug> <n> reconcile@<head12>@<field>@<sweep
# epoch> reconcile <field=value>... The epoch keeps a second correction of the
# same field on the same head from colliding with the first on the dedupe key.
# PR_STATE_RECONCILE_MAX_PER_SWEEP caps the corrections a sweep writes; the
# rest are deferred, and the next sweep sees the same difference.
# Then two hub jobs that bin/lead-review-enqueue.sh ran before BH-7235 (nothing
# starts the enqueue now), each fail-open (its rc is ignored; a missing lib is
# one log line a sweep), on the facts this sweep judged for the live head. The
# cap does not apply to them:
#   live probes   (BH-5801) not draft, not held, builder APPROVE and CI green on
#                 the head, no lead verdict on it: lp_run_for_head
#                 (bin/lib/live-probes.sh), once per head by its own marker.
#   console qa    (BH-5909) a lead verdict on the head, in fleet.conf's
#                 cromford repo: cqg_clear_block (bin/lib/console-qa-gate.sh)
#                 resets a console-qa-gate BLOCK once a QA: PASS names the head.
#                 Its marker stays in state/lead-review-enqueue/, so a head
#                 the enqueue reset is not reset again.
# Marker retention, once in 24 h (stamp state/pr-state-reconcile/marker-sweep.stamp):
# state/pr-state-reconcile/alerted-*, state/live-probes/* and
# state/lead-review-enqueue/qa-reset-* older than PR_STATE_RECONCILE_MARKER_KEEP_DAYS
# (a required registry knob, default 14; 0 = off) are deleted. The first sweep
# on a box (no stamp) is a dry run that only counts them. One `marker-sweep:`
# line a run. A value that is not a whole number deletes nothing.
# Unreadable is never written as a fact. A failed write is failed, not corrected.
# THE PR RECORD (BH-9937, BH-9926 wave 5). The open list and the closed sweep's
# state read go through prr_read (bin/lib/prr-shadow.sh) with the seam
# bin/lib/prr-shadow.d/pr-state-reconcile.sh. The step is the settings row
# lane.pr-state-reconcile.gh_source (knob GH_SOURCE, default shadow), read ONCE
# after this lane's own lane_env_apply, so another lane's env cannot change it:
#   off     GitHub only, as before BH-9937.
#   shadow  both; the lane acts on GitHub, and a record answer that differs
#           writes one PRR_SHADOW line in logs/prr-shadow.log. Every PR is read.
#   record  the record (a miss reads GitHub and logs PRR_MISS), plus the per-PR
#           wake gate bin/lib/prr-seen.sh: a PR with no `pr` wake and no
#           `checks` wake on its head since its last complete read is QUIET. A
#           quiet PR makes 0 GitHub reads: its head is the list head, held is
#           not judged (a HOLD or RESUME comment is a `pr` wake), the builder and
#           lead verdicts are still judged (jobs reads), CI is judged from the
#           record (prr_ci_state, green only), and the live probe and the
#           console QA reset wait for its next read. A due PR is read as today
#           and marked only when none of its reads was skipped, deferred or
#           failed, so an unread input is read again next tick. A db PR that
#           the record calls closed or merged gets closed=1 with no GitHub read.
#           BH-10351, read only after a change: a due PR's pulls/<n> read
#           carries GH_REASON (backstop, first-seen, record-miss:due-<word>),
#           counted on the summary as due=wake:,head:,no-state:,backstop:,
#           no-feed:,off:. A live head that is not the record's list head is
#           written back (prr_note_pull, at = the read's start), so the next
#           tick is quiet. A skip of a jobs read alone (builder verdict,
#           headbound, standing verdict) does not block the mark: a quiet PR
#           judges those again from jobs. A list or closed-sweep record miss
#           writes GitHub's answer back (psr_list_note, psr_state_note).
# THE ISSUE RECORD (BH-10199). The held fact's PR thread read
# (hold_check_thread, bin/lib/hold.sh) goes through irr_read
# (bin/lib/issue-record.sh) under the knob GH_SOURCE_ISSUES (row
# lane.pr-state-reconcile.gh_source_issues, default shadow; GH_SOURCE off
# makes it off): off = GitHub;
# shadow = GitHub decides, the record is compared (PRR_SHADOW key=<repo>#<n>@comments);
# record = the record, a miss reads GitHub and writes it back.
# Hub only. Kill switch: flags/lane-off-pr-state-reconcile.
# Log: logs/pr-state-reconcile.log, one line per correction, one per reset, and one
# `checked= corrected= skipped= deferred= failed= repos=` summary a sweep; in step
# record the summary ends ` due=<6 counts> quiet=<n> step=record` (the PRs the gate skipped).
set -uo pipefail
H="${HARNESS:-/root/harness}"
. "${HARNESS:-/root/harness}/bin/lib/env-path.sh" 2>/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/lib/env-path.sh" 2>/dev/null || harness_env_dir() { printf '%s\n' "${1:-${HARNESS:-/root/harness}}/env"; }; HENV=$(harness_env_dir "$H")
set -a; . "$HENV/global.env" 2>/dev/null; set +a

case "${1:-tick}" in tick) ;; *) echo "usage: bin/pr-state-reconcile.sh tick" >&2; exit 2 ;; esac

# >>> lane gate (BH-1165). Registry: catalog/lanes.json. Operator: bin/harness-ctl.sh off pr-state-reconcile.
# shellcheck disable=SC1091
. "${HARNESS:-/root/harness}/bin/lib/lane-gate.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit pr-state-reconcile
command -v lane_env_apply    >/dev/null 2>&1 && lane_env_apply    pr-state-reconcile
# The PR-record step (BH-9937), read once, BEFORE lead-review-land's env apply
# below. No helper = off: today's GitHub reads.
PSR_STEP=off
# shellcheck source=bin/lib/prr-shadow.sh
if . "${HARNESS:-/root/harness}/bin/lib/prr-shadow.sh" 2>/dev/null; then PSR_STEP=$(prr_step pr-state-reconcile); fi
# The issue-record step (BH-10199), read once here too: the held fact's PR
# thread read (hold_check_thread) goes through bin/lib/issue-record.sh while
# IRR_LANE is set. Knob GH_SOURCE_ISSUES (row
# lane.pr-state-reconcile.gh_source_issues, default shadow); off, or no lib,
# leaves IRR_LANE empty: today's GitHub read. The lane's GH_SOURCE step off
# turns it off too: off makes no record read at all.
IRR_STEP="${GH_SOURCE_ISSUES:-}"; IRR_LANE=""
[ "$PSR_STEP" = off ] && IRR_STEP=off
# shellcheck source=bin/lib/issue-record.sh
if [ "$IRR_STEP" != off ] && . "${HARNESS:-/root/harness}/bin/lib/issue-record.sh" 2>/dev/null; then IRR_LANE=pr-state-reconcile; fi
# LEAD_REVIEW_AUTO_REPOS is lead-review-land's knob (BH-3479.0 contract).
command -v lane_env_apply    >/dev/null 2>&1 && lane_env_apply    lead-review-land

LOG="$H/logs/pr-state-reconcile.log"
STATE="$H/state/pr-state-reconcile"
log() { mkdir -p "$H/logs" 2>/dev/null; echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') $*" >> "$LOG"; }

# shellcheck source=bin/lib/hub-box.sh
. "$H/bin/lib/hub-box.sh" 2>/dev/null || { log "missing bin/lib/hub-box.sh; pr-state-reconcile tick skipped"; exit 0; }
BOX=$(local_box_name)
if ! is_hub_box "$BOX"; then log "not the hub (${BOX:-unnamed}); pr-state-reconcile runs on the hub only"; exit 0; fi

# jobs-client.sh exits its caller on a missing module, so every piece is checked first.
for f in bin/jobs-client.sh bin/lib/jobs/req.sh bin/lib/verdicts.sh bin/lib/hold.sh bin/lib/gh-rest.sh \
         bin/lib/gh-pr-list.sh bin/lib/gh-budget.sh bin/lib/pr-snapshot.sh bin/lib/fixround-preflight.sh; do
  [ -r "$H/$f" ] || { log "missing $f; pr-state-reconcile tick skipped"; exit 0; }
done
# shellcheck source=/dev/null
{ . "$H/bin/jobs-client.sh"; . "$H/bin/lib/verdicts.sh"; . "$H/bin/lib/hold.sh"
  . "$H/bin/lib/gh-rest.sh"; . "$H/bin/lib/gh-pr-list.sh"; . "$H/bin/lib/gh-budget.sh"
  . "$H/bin/lib/pr-snapshot.sh"; . "$H/bin/lib/fixround-preflight.sh"; }
# The two hub jobs (header). Missing = that block is skipped, one log line a
# sweep (below).
# shellcheck source=bin/lib/live-probes.sh
LP=0; . "$H/bin/lib/live-probes.sh" 2>/dev/null && LP=1
# shellcheck source=bin/lib/console-qa-gate.sh
CQG=0; . "$H/bin/lib/lead-reviews.sh" 2>/dev/null && . "$H/bin/lib/console-qa-gate.sh" 2>/dev/null && CQG=1
CQG_HREPO=$(awk '$1 == "cromford" {print $2; exit}' "${FLEET_CONF:-$H/fleet.conf}" 2>/dev/null)
# The seam and the gate (BH-9937, header). A missing seam is step off; a
# missing gate in step record reads every PR.
# shellcheck source=bin/lib/prr-shadow.d/pr-state-reconcile.sh
if [ "$PSR_STEP" != off ] && ! { . "$H/bin/lib/prr-shadow.d/pr-state-reconcile.sh" 2>/dev/null \
     && command -v psr_list_record >/dev/null 2>&1; }; then
  PSR_STEP_WAS=$PSR_STEP; PSR_STEP=off
fi
PSR_GATE=0
if [ "$PSR_STEP" = record ]; then
  # shellcheck source=bin/lib/prr-seen.sh
  . "$H/bin/lib/prr-seen.sh" 2>/dev/null && command -v prr_seen_due >/dev/null 2>&1 && PSR_GATE=1
  # shellcheck source=bin/lib/prr-ci-state.sh
  command -v prr_ci_state >/dev/null 2>&1 || . "$H/bin/lib/prr-ci-state.sh" 2>/dev/null || true
fi
# The lane's GitHub side of the two record reads (prr_read's github-fn).
# BH-10351: after a record miss in step record, the seam's psr_list_whole
# reads the WHOLE REST open list for its write-back (rc 3 = not asked, or no
# seam: today's harness_pr_list).
psr_list_github() {
  local rc
  if command -v psr_list_whole >/dev/null 2>&1; then
    psr_list_whole "${1:-}" "${2:-}"; rc=$?
    [ "$rc" = 3 ] || return "$rc"
  fi
  harness_pr_list "${2:-}" open number,url,isDraft,baseRefName,headRefOid,updatedAt > "${1:-}" 2>/dev/null
}
psr_state_github() { gh_rest GET "repos/${2:-}/pulls/${3:-}" > "${1:-}" 2>/dev/null; }
# psr_read <key> <out-file> <record-fn> <github-fn> <norm-fn> [args...] —
# prr_read under the step captured above; off is the github-fn alone.
psr_read() {
  if [ "$PSR_STEP" = off ] || ! command -v prr_read >/dev/null 2>&1; then
    PRR_SOURCE=github; "$4" "$2" "${@:6}"; return $?
  fi
  GH_SOURCE="$PSR_STEP" prr_read pr-state-reconcile "$@"
}

# A required registry knob: no literal here. Empty or not a positive integer
# means the registry was not read, and that is never "go".
MAX="${PR_STATE_RECONCILE_MAX_PER_SWEEP:-}"
case "$MAX" in ''|*[!0-9]*|0*) log "PR_STATE_RECONCILE_MAX_PER_SWEEP='$MAX' is not a positive integer; nothing written"; exit 0 ;; esac
# Owned by lead-review-land and exported by its lane_env_apply above. Empty =
# not configured, never "all repos".
AUTO_REPOS=""; [ -n "${LEAD_REVIEW_AUTO_REPOS+x}" ] && AUTO_REPOS=$LEAD_REVIEW_AUTO_REPOS
[ -n "${AUTO_REPOS// /}" ] || { log "LEAD_REVIEW_AUTO_REPOS is empty; nothing written"; exit 0; }

mkdir -p "$STATE" 2>/dev/null
# A sweep dedupe, never a queue: a second tick while one runs skips.
exec 9>"$STATE/tick.lock"; flock -n 9 || { log "another sweep holds $STATE/tick.lock; skipped"; exit 0; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/pr-state-reconcile.XXXXXX") || { log "mktemp failed; sweep skipped"; exit 0; }
trap 'rm -rf "$WORK"' EXIT
command -v prs_gc >/dev/null 2>&1 && prs_gc

STAMP=$(date -u +%s)
# The gate's mark is the time the sweep STARTED its reads (bin/lib/prr-seen.sh).
TICK0=$STAMP; [ "$PSR_GATE" = 1 ] && TICK0=$(prr_seen_now)
[ -n "${PSR_STEP_WAS:-}" ] && log "bin/lib/prr-shadow.d/pr-state-reconcile.sh missing; step $PSR_STEP_WAS read as off this sweep"
[ "$LP" = 1 ] || log "bin/lib/live-probes.sh missing; no live probes this sweep"
[ "$CQG" = 1 ] || log "bin/lib/console-qa-gate.sh or bin/lib/lead-reviews.sh missing; no console QA reset this sweep"
REPOS=0; CHECKED=0; CORRECTED=0; SKIPPED=0; DEFERRED=0; FAILED=0; QUIET=0
# BH-10351 (step record): JSKIP counts the skips of a jobs read (the builder
# verdict, its headbound, the standing verdict). A quiet PR judges those again
# from jobs on every tick, so they alone do not block the mark. DUE_* count the
# reasons a PR was read (prr_seen_due's word), for the summary's due= field.
JSKIP=0; DUE_WAKE=0; DUE_HEAD=0; DUE_NOSTATE=0; DUE_BACKSTOP=0; DUE_NOFEED=0; DUE_OFF=0
# psr_due_reason <prr_seen_due word> — the ledger reason (GH_REASON) of the
# PR read it causes; also adds 1 to its DUE_* count.
psr_due_reason() {
  case "${1:-}" in
    backstop)      DUE_BACKSTOP=$((DUE_BACKSTOP + 1)); PSR_RSN=backstop ;;
    no-state)      DUE_NOSTATE=$((DUE_NOSTATE + 1)); PSR_RSN=first-seen ;;
    head)          DUE_HEAD=$((DUE_HEAD + 1)); PSR_RSN=record-miss:due-head ;;
    wake:pr:*)     DUE_WAKE=$((DUE_WAKE + 1)); PSR_RSN=record-miss:due-wake-pr ;;
    wake:checks:*) DUE_WAKE=$((DUE_WAKE + 1)); PSR_RSN=record-miss:due-wake-checks ;;
    no-feed)       DUE_NOFEED=$((DUE_NOFEED + 1)); PSR_RSN=record-miss:due-no-feed ;;
    off)           DUE_OFF=$((DUE_OFF + 1)); PSR_RSN=record-miss:due-off ;;
    *)             DUE_NOSTATE=$((DUE_NOSTATE + 1)); PSR_RSN=first-seen ;;
  esac
}
s12() { case "$1" in ????????????*) printf '%s' "${1:0:12}" ;; '') printf 'null' ;; *) printf '%s' "$1" ;; esac; }

# alert_once <id> <severity> <text> — one lane-alert per id, deduped by
#   state/pr-state-reconcile/alerted-<id>, written only after the call returned
#   0. bin/lib/live-probes.sh calls it when a head runs out of post tries.
alert_once() {
  local id="$1" sev="$2" text="$3" mark
  mark="$STATE/alerted-$(printf '%s' "$id" | tr -c 'A-Za-z0-9._-' '_')"
  [ -e "$mark" ] && return 0
  "$H/bin/lane-alert.sh" --severity "$sev" --id "$id" pr-state-reconcile "$text" >/dev/null 2>&1 || return 1
  : > "$mark"
}

# marker_sweep — the marker retention of the header. Always rc 0.
marker_sweep() {
  local keep="${PR_STATE_RECONCILE_MARKER_KEEP_DAYS:-}" stamp="$STATE/marker-sweep.stamp" mode=deleted n=0 f
  case "$keep" in ''|*[!0-9]*) log "PR_STATE_RECONCILE_MARKER_KEEP_DAYS='$keep' is not a whole number; no marker sweep"; return 0 ;; esac
  [ "$keep" = 0 ] && return 0
  if [ ! -e "$stamp" ]; then mode=dry-run
  elif [ -n "$(find "$stamp" -mmin -1440 2>/dev/null)" ]; then return 0; fi
  while IFS= read -r -d '' f; do
    if [ "$mode" = dry-run ]; then n=$((n + 1)); else rm -f -- "$f" 2>/dev/null && n=$((n + 1)); fi
  done < <(find "$STATE" -maxdepth 1 -type f -name 'alerted-*' -mmin +$((keep * 1440)) -print0 2>/dev/null
           find "$H/state/live-probes" -maxdepth 1 -type f -mmin +$((keep * 1440)) -print0 2>/dev/null
           find "$H/state/lead-review-enqueue" -maxdepth 1 -type f -name 'qa-reset-*' -mmin +$((keep * 1440)) -print0 2>/dev/null)
  : > "$stamp"
  log "marker-sweep: $mode files=$n keep=${keep}d"
}
marker_sweep

# fix <field> <db> <live> <field=value>... — one correcting event, under the cap.
# Uses SLUG, N and HEAD from the loop.
fix() {
  local field="$1" db="$2" live="$3"; shift 3
  if [ "$CORRECTED" -ge "$MAX" ]; then DEFERRED=$((DEFERRED + 1)); return 0; fi
  if pr_gate_event_put "$SLUG" "$N" "reconcile@${HEAD:0:12}@$field@$STAMP" reconcile "$@" 2>/dev/null; then
    CORRECTED=$((CORRECTED + 1))
    log "$SLUG $N $field db=$(s12 "$db") live=$(s12 "$live")"
  else
    FAILED=$((FAILED + 1))
    log "$SLUG $N $field db=$(s12 "$db") live=$(s12 "$live"): the correcting event was not written; next sweep retries"
  fi
}

for SLUG in $AUTO_REPOS; do
  REPOS=$((REPOS + 1))
  case "$SLUG" in */*) ;; *) log "'$SLUG' in LEAD_REVIEW_AUTO_REPOS is not owner/repo; skipped"; continue ;; esac
  if gh_budget_low pr-state-reconcile; then log "budget low; $SLUG skipped this pass"; SKIPPED=$((SKIPPED + 1)); continue; fi
  if ! pr_gate_facts "$SLUG" > "$WORK/facts" 2>/dev/null || ! jq -e '.rows | type == "array"' "$WORK/facts" >/dev/null 2>&1; then
    log "$SLUG: the gate facts are unreadable; no corrections this pass"; SKIPPED=$((SKIPPED + 1)); continue
  fi
  psr_read "$SLUG#open" "$WORK/list" psr_list_record psr_list_github psr_list_norm "$SLUG"; RC=$?
  if [ "$RC" != 0 ] || ! jq -e 'type == "array"' "$WORK/list" >/dev/null 2>&1; then
    log "$SLUG: the open PR list is unreadable (rc $RC); next sweep retries"; SKIPPED=$((SKIPPED + 1)); continue
  fi
  while IFS=$'\t' read -r N URL DRAFT BASE LHEAD LUPD; do
    case "$N" in ''|*[!0-9]*) continue ;; esac
    CHECKED=$((CHECKED + 1))
    HEAD=""; PQ=0; SK0=$SKIPPED; DF0=$DEFERRED; FL0=$FAILED; JS0=$JSKIP; LH=""
    # The wake gate (step record): a quiet PR's head is the list head.
    if [ "$PSR_GATE" = 1 ]; then
      LH=$(printf '%s' "$LHEAD" | tr 'A-F' 'a-f')
      DUEW=no-state
      if [[ "$LH" =~ ^[0-9a-f]{40}$ ]] && ! DUEW=$(prr_seen_due pr-state-reconcile "$SLUG" "$N" "$LH"); then
        PQ=1; HEAD="$LH"; QUIET=$((QUIET + 1))
      fi
    fi
    if [ "$PQ" = 0 ]; then
      if [ "$PSR_GATE" = 1 ]; then
        # BH-10351: the read carries its reason (ledger column 16), and a head
        # that is not the record's list head is written back, so the next
        # tick's list head is GitHub's and the PR is quiet until a change.
        psr_due_reason "$DUEW"; PRAT=""; command -v prr_now_iso >/dev/null 2>&1 && PRAT=$(prr_now_iso); PGRC=0
        GH_REASON="$PSR_RSN" prs_pr_get "$SLUG" "$N" "$LHEAD" "$LUPD" "$BASE" "$WORK/pr" 2>/dev/null || PGRC=$?
        [ "$PGRC" = 0 ] && HEAD=$(jq -r '.head.sha // empty' "$WORK/pr" 2>/dev/null | tr 'A-F' 'a-f')
        if [ "$PGRC" = 0 ] && [[ "$HEAD" =~ ^[0-9a-f]{40}$ ]] && [ "$HEAD" != "$LH" ] && command -v prr_note_pull >/dev/null 2>&1; then
          prr_note_pull "$WORK/pr" 0 "$SLUG" "$N" "$PRAT" || log "$SLUG $N: the record head was not written back (head $(s12 "$HEAD")); the next tick reads the PR again"
        fi
      else
        prs_pr_get "$SLUG" "$N" "$LHEAD" "$LUPD" "$BASE" "$WORK/pr" 2>/dev/null && HEAD=$(jq -r '.head.sha // empty' "$WORK/pr" 2>/dev/null | tr 'A-F' 'a-f')
      fi
      [[ "$HEAD" =~ ^[0-9a-f]{40}$ ]] || { log "$SLUG $N: live head unreadable; PR skipped"; SKIPPED=$((SKIPPED + 1)); continue; }
    fi
    # The db's facts for this PR, '' for null (no row = every field null). A
    # null rides as '-' because read collapses adjacent tabs.
    IFS=$'\t' read -r D_HEAD D_DRAFT D_CLOSED D_CI D_APP D_LEAD D_HELD < <(jq -r --argjson n "$N" '
      ([.rows[] | select(.number == $n)] | first // {}) as $r
      | [$r.head, $r.draft, $r.closed, $r.ci_green_sha, $r.builder_approved_sha, $r.lead_verdict_sha, $r.held]
      | map(if . == null or . == "" then "-" else tostring end) | @tsv' "$WORK/facts")
    for v in D_HEAD D_DRAFT D_CLOSED D_CI D_APP D_LEAD D_HELD; do [ "${!v:--}" = - ] && printf -v "$v" '%s' ""; done
    [ "$HEAD" != "${D_HEAD:-}" ] && fix head "${D_HEAD:-}" "$HEAD" "head=$HEAD"
    LDRAFT=0; [ "$DRAFT" = true ] && LDRAFT=1
    [ "$LDRAFT" != "${D_DRAFT:-0}" ] && fix draft "${D_DRAFT:-}" "$LDRAFT" "draft=$LDRAFT"
    [ "${D_CLOSED:-0}" = 1 ] && fix closed 1 0 closed=0
    # The facts this sweep judged for the live head, for the two jobs after
    # CI: 1 = true on HEAD, 0 = not, or not judged. Held starts at 1, so an
    # unread thread never runs a probe.
    E_APP=0; E_LEAD=0; E_CI=0; E_HELD=1
    [ "${D_APP:-}" = "$HEAD" ] && E_APP=1
    [ "${D_LEAD:-}" = "$HEAD" ] && E_LEAD=1
    [ "${D_CI:-}" = "$HEAD" ] && E_CI=1
    # A builder APPROVE bound to the head (the builder gate's rule,
    # bin/lib/lead-gates.d/10-builder.sh).
    if [ "${D_APP:-}" != "$HEAD" ]; then
      JRC=0; JV=$(job_verdict "$URL" 2>/dev/null) || JRC=$?
      case "$JRC" in
        0)
          IFS=$'\t' read -r V _ _ _ _ RSHA <<<"$JV"
          RSHA=$(printf '%s' "$RSHA" | tr 'A-F' 'a-f')
          if [ "$V" = APPROVE ]; then
            if [ "$RSHA" = "$HEAD" ]; then E_APP=1; fix builder_approved_sha "${D_APP:-}" "$HEAD" "builder_approved_sha=$HEAD"
            elif HB=$(job_verdict_headbound "$URL" 2>/dev/null); then
              [ "$(printf '%s' "$HB" | tr 'A-F' 'a-f')" = "reapproved@$HEAD" ] && { E_APP=1; fix builder_approved_sha "${D_APP:-}" "$HEAD" "builder_approved_sha=$HEAD"; }
            else
              log "$SLUG $N: the builder verdict's headbound is unreadable; builder_approved_sha not judged"; SKIPPED=$((SKIPPED + 1)); JSKIP=$((JSKIP + 1))
            fi
          fi ;;
        2) ;;
        *) log "$SLUG $N: the builder verdict is unreadable; builder_approved_sha not judged"; SKIPPED=$((SKIPPED + 1)); JSKIP=$((JSKIP + 1)) ;;
      esac
    fi
    if [ "${D_LEAD:-}" != "$HEAD" ]; then
      VRC=0; VL=$(vd_standing "$SLUG" "$N" "$HEAD" 2>/dev/null) || VRC=$?
      case "$VRC" in
        0) E_LEAD=1; fix lead_verdict "${D_LEAD:-}" "$HEAD" "lead_verdict_sha=$HEAD" "lead_verdict_word=$(cut -f1 <<<"$VL")" ;;
        1) ;;
        *) log "$SLUG $N: the standing verdict is unreadable; lead_verdict not judged"; SKIPPED=$((SKIPPED + 1)); JSKIP=$((JSKIP + 1)) ;;
      esac
    fi
    # A quiet PR: held is not judged (no wake = no HOLD or RESUME comment).
    if [ "$PQ" = 0 ]; then
      HRC=0; hold_check_thread "$SLUG" "$N" >/dev/null 2>&1 || HRC=$?
      case "$HRC" in
        0|1) LHELD=$((HRC == 1 ? 1 : 0)); E_HELD=$LHELD; [ "$LHELD" != "${D_HELD:-0}" ] && fix held "${D_HELD:-}" "$LHELD" "held=$LHELD" ;;
        *) log "$SLUG $N: the PR thread is unreadable; held not judged"; SKIPPED=$((SKIPPED + 1)) ;;
      esac
    fi
    # A quiet PR's CI is the record's word, green only, with no GitHub read
    # (PRR_CI_GUARD=0). Any other word judges nothing.
    if [ "$PQ" = 1 ] && [ "${D_CI:-}" != "$HEAD" ]; then
      CI=unknown; command -v prr_ci_state >/dev/null 2>&1 && CI=$(PRR_CI_GUARD=0 prr_ci_state "$SLUG" "$N" "$HEAD" 2>/dev/null)
      [ "$CI" = green ] && { E_CI=1; fix ci_green_sha "${D_CI:-}" "$HEAD" "ci_green_sha=$HEAD"; }
    # CI last: two GETs, and only when the db is not already green on the head.
    elif [ "${D_CI:-}" != "$HEAD" ]; then
      CI=$(frp_ci "$SLUG" "$HEAD" | jq -r '.state // "unreadable"' 2>/dev/null)
      case "$CI" in
        green) E_CI=1; fix ci_green_sha "${D_CI:-}" "$HEAD" "ci_green_sha=$HEAD" ;;
        pending|red|none) ;;
        *) log "$SLUG $N: CI on $(s12 "$HEAD") is unreadable; ci_green_sha not judged"; SKIPPED=$((SKIPPED + 1)) ;;
      esac
    fi
    # >>> live probes (BH-5801): the PR's declared catalog probes, run once per
    # head and posted to the PR. This sweep is not ordered against the box's
    # lead review: the worklist gate bin/lib/lead-gates.d/72-probe-hold.sh
    # holds the review of a head that declares a catalog probe until this
    # comment is on the PR (bounded by LEAD_REVIEW_PROBE_WAIT_MAX_MIN). Fail-open.
    if [ "$PQ" = 0 ] && [ "$LP" = 1 ] && [ "$LDRAFT" = 0 ] && [ "$E_HELD" = 0 ] && [ "$E_APP" = 1 ] && [ "$E_CI" = 1 ] && [ "$E_LEAD" = 0 ]; then
      lp_run_for_head "$SLUG" "$N" "$HEAD" "$WORK/pr" || true
    fi
    # <<< live probes
    # >>> console qa clear (BH-5909): a console-qa-gate BLOCK on this head is
    # reviewed again, with no push, once a QA: PASS comment names the head.
    if [ "$PQ" = 0 ] && [ "$CQG" = 1 ] && [ "$E_LEAD" = 1 ] && [ -n "$CQG_HREPO" ] && [ "${SLUG,,}" = "${CQG_HREPO,,}" ]; then
      mkdir -p "$H/state/lead-review-enqueue" 2>/dev/null
      CQL=$(cqg_clear_block "$SLUG" "$N" "$HEAD" "$H/state/lead-review-enqueue") || true
      [ -n "$CQL" ] && log "$SLUG $N @$(s12 "$HEAD"): $CQL"
    fi
    # <<< console qa clear
    # The wake gate's mark (step record): a due PR whose reads all answered
    # and whose corrections were all written. Anything unread, deferred or
    # failed leaves no mark, so the next tick reads the PR again. BH-10351: a
    # skip of a jobs read alone does not block it (JSKIP, above).
    if [ "$PSR_GATE" = 1 ] && [ "$PQ" = 0 ] && [ "$((SKIPPED - SK0))" = "$((JSKIP - JS0))" ] && [ "$DEFERRED" = "$DF0" ] && [ "$FAILED" = "$FL0" ]; then
      prr_seen_mark pr-state-reconcile "$SLUG" "$N" "$HEAD" "$TICK0"
    fi
  done < <(jq -r '.[] | [(.number|tostring), (.url // ""), (.isDraft|tostring), (.baseRefName // "main"),
      ((.headRefOid // "") | if . == "" then "-" else . end), ((.updatedAt // "") | if . == "" then "-" else . end)] | @tsv' "$WORK/list")

  # The gate's retention: the marks of PRs that are no longer open go.
  # shellcheck disable=SC2046 # one word per PR number
  [ "$PSR_GATE" = 1 ] && prr_seen_keep pr-state-reconcile "$SLUG" $(jq -r '.[].number' "$WORK/list" 2>/dev/null)
  # Closed on GitHub, open in the db. Only a complete list can say "not open".
  if [ "$(jq 'length' "$WORK/list")" -ge 100 ]; then
    log "$SLUG: list may be truncated; closed sweep skipped"
    continue
  fi
  while IFS=$'\t' read -r N HEAD; do
    case "$N" in ''|*[!0-9]*) continue ;; esac
    [ "$HEAD" = - ] && HEAD=""
    CRC=0; psr_read "$SLUG#$N@state" "$WORK/one" psr_state_record psr_state_github psr_state_norm "$SLUG" "$N" || CRC=$?
    ST=$(jq -r '.state // empty' "$WORK/one" 2>/dev/null)
    if [ "$CRC" != 0 ] || [ -z "$ST" ]; then
      log "$SLUG $N: the PR is not in the open list and its state is unreadable; closed not judged"; SKIPPED=$((SKIPPED + 1)); continue
    fi
    [ "$ST" = closed ] && fix closed 0 1 closed=1
  done < <(jq -r --slurpfile open "$WORK/list" '($open[0] | map(.number)) as $o
      | .rows[] | select(.closed != 1) | select(.number as $n | $o | index($n) | not)
      | [(.number|tostring), (.head // "-")] | @tsv' "$WORK/facts")
done

QSUF=""; [ "$PSR_STEP" = record ] && QSUF=" due=wake:$DUE_WAKE,head:$DUE_HEAD,no-state:$DUE_NOSTATE,backstop:$DUE_BACKSTOP,no-feed:$DUE_NOFEED,off:$DUE_OFF quiet=$QUIET step=record"
log "checked=$CHECKED corrected=$CORRECTED skipped=$SKIPPED deferred=$DEFERRED failed=$FAILED repos=$REPOS$QSUF"
exit 0
