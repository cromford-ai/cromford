#!/bin/bash
# bin/lead-enqueue.sh — BH-11601: the lead's way to put a cleared lead PR into a
# parallel merge queue. The merge conductor runs it for a `lead-unpinned` PR
# (mc_lead_enqueue_step, BH-11923); a person can run it on the hub.
#
#   lead-enqueue.sh <owner/repo> <n> <head40> [--dry-run]
#
# WHY. Since queue_partition.lanes = on (2026-12-01), Mergify takes a PR only
# after its scopes are sent, and only qp_enqueue_step (bin/lib/queue-partition.sh,
# called by mc_enqueue_mergify) sends them. The conductor never enqueues a cleared
# lead PR (BH-1606, ready-why kind `lead-unpinned`), so a hand `merge-queue`
# label waited on `scopes-available` for ever (#11590, 2026-12-08).
#
# GATES, cheapest first. The first refusal ends the run with one line:
#   LEAD-ENQUEUE HOLD <slug>#<n> <head12> gate=<word> <detail>        rc 3
#   LEAD-ENQUEUE UNREADABLE <slug>#<n> <head12> gate=<word> <detail>  rc 75
#   head          one uncached pulls read: open, not a draft (gate=state), and
#                 the live head is <head40> (gate=head-moved)
#   lead-verdict  a standing lead/human MERGE or MERGE-WITH-NOTES on <head40>
#                 (vd_standing, the row vd_clear_word reads)
#   ready-why     the conductor's ready-why note on <head40> is `lead-unpinned`
#   culprit       <head40> is not marked as the culprit of a failed merge batch
#                 (mc_same_head_hold, BH-11923; only a new head clears it)
# Then the REAL qp_enqueue_step (the same PARTITION lines in
# logs/merge-conductor.log, the scopes PUT, the scopes ledger), and only on its
# rc 0 the merge-queue label, through the tracker seam (trk_gh_label_add in
# bin/lib/tracker/github-issues.sh).
#
# THE LABEL IS A REQUEST, NOT A PLACE IN THE QUEUE (BH-11923). On 2026-12-27
# #11807 got the label at 22:40Z and Mergify did nothing until a person posted
# `@mergifyio queue`. So after the label the tool asks Mergify:
#   - a PR with Mergify's `dequeued` label gets the queue command at once (as a
#     person's token, mc_mergify_command);
#   - the tool then reads the confirmation for MC_MERGIFY_WAIT_S seconds: a
#     `queued` or `checking` label, a live queue check (mc_mergify_witness in
#     FRESH mode), or the PR merged. Only that prints QUEUED;
#   - with no confirmation it posts the command, if this run did not and the ask
#     ledger allows it, and prints
#       LEAD-ENQUEUE UNCONFIRMED <slug>#<n> <head12>: …                rc 4
#     The mark `rqwait <slug>#<n> <head40>` (written before the label) stays, so
#     no reader takes the label as "queued", and the next run asks again.
#
# --dry-run runs the gates and qp_enqueue_step with the mode forced to shadow
# and the upload stubbed: it prints the PARTITION lane line (lane, scope count)
# and `LEAD-ENQUEUE DRY-RUN … nothing sent`. No PUT, no label, no conductor log.
# On a parallel queue (BH-8978: the live .mergify.yml mode first) the step also
# prints its `scopes not uploaded … (partition mode shadow); the queue is
# parallel, not labelled` line: that is the expected dry-run result.
#
# The verdict gate reads vd_standing, not vd_clear_word: vd_clear_word folds an
# unreadable verdicts answer (rc 2) into "none" (rc 1), and this tool must tell
# UNREADABLE (75) from HOLD (3). The pass rule is vd_clear_word's: MERGE or
# MERGE-WITH-NOTES.
#
# Every result line also goes to logs/lead-enqueue.log. Exit codes: 0 QUEUED
# (Mergify confirmed) or DRY-RUN; 1 a lib is missing, the scopes were not sent
# (no label), or the label write failed (the scopes stay sent: a re-run sends no
# new PUT, the ledger answers first, and labels); 2 usage (nothing read); 3
# HOLD; 4 UNCONFIRMED; 75 UNREADABLE.
# The tool takes no merge budget and no conductor lock: the conductor takes the
# budget before it runs the tool, and the label and qp_upload are idempotent.
# gh-rest: no-graphql
set -uo pipefail
H="${HARNESS:-/root/harness}"
export HARNESS="$H"
SELF="$(cd "$(dirname "$0")" && pwd)"
LE_LOG="$H/logs/lead-enqueue.log"

usage() { echo "usage: lead-enqueue.sh <owner/repo> <n> <head40> [--dry-run]" >&2; exit 2; }

# ── argument parse: nothing is read before the arguments are good ────────
DRY=0; ARGS=()
for a in "$@"; do
  case "$a" in --dry-run) DRY=1 ;; *) ARGS+=("$a") ;; esac
done
[ "${#ARGS[@]}" -eq 3 ] || usage
SLUG="${ARGS[0]}"; N="${ARGS[1]}"; HEAD=$(printf '%s' "${ARGS[2]}" | tr 'A-F' 'a-f')
[[ $SLUG =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || usage
[[ $N =~ ^[1-9][0-9]*$ ]] || usage
[[ $HEAD =~ ^[0-9a-f]{40}$ ]] || { echo "lead-enqueue: the head must be a full 40-hex sha, got '${ARGS[2]}'" >&2; exit 2; }
H12="${HEAD:0:12}"; PRK="$SLUG#$N"

mkdir -p "$H/logs" 2>/dev/null
le_line() { printf '%s\n' "$*"; printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" >> "$LE_LOG" 2>/dev/null; return 0; }
le_hold() { le_line "LEAD-ENQUEUE HOLD $PRK $H12 gate=$1 $2"; exit 3; }
le_unread() { le_line "LEAD-ENQUEUE UNREADABLE $PRK $H12 gate=$1 $2"; exit 75; }

. "$H/bin/lib/env-path.sh" 2>/dev/null || . "$SELF/lib/env-path.sh" 2>/dev/null \
  || harness_env_dir() { printf '%s\n' "${1:-$H}/env"; }
HENV=$(harness_env_dir "$H")
# shellcheck disable=SC1091
[ -r "$HENV/global.env" ] && { set -a; . "$HENV/global.env" 2>/dev/null; set +a; }
le_nolib() { le_line "LEAD-ENQUEUE ERROR $PRK $H12: $1 did not source (a lib is missing)"; exit 1; }
# shellcheck disable=SC1091
{
  # lane_knob, for the settings rows this tool shares with the conductor.
  # Absent, each knob reads the env var, then its fallback.
  . "$SELF/lib/lane-gate.sh" 2>/dev/null || true
  . "$SELF/jobs-client.sh" || le_nolib jobs-client.sh
  . "$SELF/lib/jobs/settings.sh" || le_nolib lib/jobs/settings.sh
  . "$SELF/lib/gh-rest.sh" || le_nolib lib/gh-rest.sh
  . "$SELF/lib/merge-conductor-lib.sh" || le_nolib lib/merge-conductor-lib.sh
  . "$SELF/lib/verdicts.sh" || le_nolib lib/verdicts.sh
  . "$SELF/lib/queue-partition.sh" || le_nolib lib/queue-partition.sh
  . "$SELF/lib/tracker/github-issues.sh" || le_nolib lib/tracker/github-issues.sh
}
for f in gh_rest_var vd_standing mc_ready_why_kind mc_same_head_hold mc_log mc_mergify_witness mc_mergify_command mc_mergify_ask_due mc_rqwait_on mc_attempt_put qp_enqueue_step trk_gh_label_add; do
  command -v "$f" >/dev/null 2>&1 || { le_line "LEAD-ENQUEUE ERROR $PRK $H12: $f is not defined (a lib is missing)"; exit 1; }
done
command -v jq >/dev/null 2>&1 || { le_line "LEAD-ENQUEUE ERROR $PRK $H12: jq missing"; exit 1; }
if command -v gh_repo_use_token >/dev/null 2>&1; then
  gh_repo_use_token "$SLUG" || le_unread head "no token on this box can see $SLUG"
fi

# ── gate 1: the live head (one uncached read) ────────────────────────────────
PJ=""; rc=0
GH_REASON=record-miss:lead-enqueue-head GH_ETAG=0 gh_rest_var PJ GET "repos/$SLUG/pulls/$N" || rc=$?
[ "$rc" = 0 ] && [ -n "$PJ" ] || le_unread head "the pull read failed (rc $rc, HTTP ${GH_REST_STATUS:-000})"
LIVE=$(jq -r '[(.state // ""), ((.draft // false) | tostring), ((.head.sha // "") | ascii_downcase), ([.labels[]?.name] | join(","))] | @tsv' <<<"$PJ" 2>/dev/null) \
  || le_unread head "the pull answer did not parse"
IFS=$'\t' read -r ST DRAFT LHEAD LABELS <<<"$LIVE"
[ "$ST" = open ] || le_hold state "the PR is ${ST:-unknown}, not open"
[ "$DRAFT" = false ] || le_hold state "the PR is a draft"
[ "$LHEAD" = "$HEAD" ] || le_hold head-moved "the live head is ${LHEAD:0:12}, not $H12; re-check the lead verdict on the new head"

# ── gate 2: the lead verdict on this head ───────────────────────────────────
VL=""; rc=0
VL=$(vd_standing "$SLUG" "$N" "$HEAD") || rc=$?
case "$rc" in
  0) ;;
  1) le_hold lead-verdict "no lead/human MERGE stands on $H12" ;;
  *) le_unread lead-verdict "the verdicts read failed (rc $rc)" ;;
esac
case "$(cut -f1 <<<"$VL")" in
  MERGE|MERGE-WITH-NOTES) ;;
  *) le_hold lead-verdict "the standing verdict on $H12 is $(cut -f1 <<<"$VL"), not MERGE" ;;
esac

# ── gate 3: the conductor's ready-why note says lead-unpinned on this head ──
KIND=$(mc_ready_why_kind "$PRK" "$HEAD")
[ "$KIND" = lead-unpinned ] || le_hold ready-why "the ready-why note on $H12 is ${KIND:-none}, not lead-unpinned"

# ── gate 4: this head did not break a merge batch ───────────────────────────
mc_same_head_hold "$PRK" "$HEAD" \
  && le_hold culprit "$H12 is the culprit of a failed merge batch; only a new head clears it"

# ── dry run: the real step, mode shadow, upload stubbed, nothing sent ───────
if [ "$DRY" = 1 ]; then
  DRYF=$(mktemp "${TMPDIR:-/tmp}/lead-enqueue-dry.XXXXXX") || { le_line "LEAD-ENQUEUE ERROR $PRK $H12: mktemp failed"; exit 1; }
  ( qp_mode() { printf shadow; }
    qp_upload() { QP_UPLOAD_WHY="dry run"; return 2; }
    qlr_alert_once() { :; }
    _qp_hold_once() { return 0; }
    mc_log() { printf '%s\n' "$*" >> "$DRYF"; }
    qp_enqueue_step "$SLUG" "$N" "$HEAD" >/dev/null 2>&1 ) || true
  grep -E '^PARTITION(-SCOPES)? ' "$DRYF"
  rm -f "$DRYF"
  le_line "LEAD-ENQUEUE DRY-RUN $PRK $H12: nothing sent"
  exit 0
fi

# ── live: scopes first, the label only after they went ──────────────────────
QOUT=""; rc=0
QOUT=$(qp_enqueue_step "$SLUG" "$N" "$HEAD") || rc=$?
if [ "$rc" != 0 ]; then
  le_line "LEAD-ENQUEUE FAILED $PRK $H12 scopes: ${QOUT:-qp_enqueue_step rc $rc}; not labelled"
  exit 1
fi
LED="$MC_STATE_DIR/queue-partition/${SLUG//\//_}_$N"
if [ "$(cut -f1 "$LED" 2>/dev/null)" = "$HEAD" ]; then SENT="scopes sent"; else SENT="no scopes needed on this queue"; fi
LABEL="${MC_MERGIFY_LABEL:-merge-queue}"
URL="https://github.com/$SLUG/pull/$N"
CMD="${MC_MERGIFY_REQUEUE_CMD:-@mergifyio queue}"
ASKF=$(mc_mergify_ask_file "$SLUG" "$URL")
# The mark goes on before the label, so a stop between the two leaves a head
# that the next run asks for again. The first ask of a head starts a new ask
# ledger: an older ask of the same command must not swallow this one.
if ! mc_rqwait_on "$PRK" "$HEAD"; then
  [ -z "$ASKF" ] || rm -f "$ASKF" 2>/dev/null
  mc_attempt_put "rqwait $PRK $HEAD"
fi
# The tracker seam's label add (bin/lib/tracker/github-issues.sh). A plain
# command, not in $( ), so GH_REST_STATUS stays set for the failure line.
GH_REST_STATUS=""; rc=0
TRK_SLUG="$SLUG" trk_gh_label_add "$N" "$LABEL" || rc=$?
if [ "$rc" != 0 ]; then
  le_line "LEAD-ENQUEUE FAILED $PRK $H12 label: the label add failed (rc $rc, HTTP ${GH_REST_STATUS:-000}); $SENT, re-run to add the label"
  exit 1
fi
mc_log "$PRK lead-enqueue: $SENT and $LABEL added on $H12 by bin/lead-enqueue.sh"

# ── the queue command and Mergify's confirmation (BH-11923) ─────────────────
# le_ask — post the queue command once per ask window; ASKED says what happened.
# The window is MC_MERGIFY_REASK_S; the conductor gives a shorter one in
# LE_REASK_S (its row lane.merge-conductor.mc_requeue_reask_s).
ASKED="$CMD not posted"
le_ask() {
  MC_MERGIFY_REASK_S="${LE_REASK_S:-${MC_MERGIFY_REASK_S:-}}" mc_mergify_ask_due "$ASKF" "$HEAD" "$CMD" || { ASKED="$CMD was posted earlier on this head"; return 0; }
  mc_mergify_command "$SLUG" "$N" "$CMD" || { ASKED="$CMD could not be posted"; return 0; }
  ASKED="$CMD posted"
  [ -z "$ASKF" ] || { mkdir -p "${ASKF%/*}" 2>/dev/null; printf '%s\t%s\n' "$HEAD" "$CMD" > "$ASKF"; } 2>/dev/null
}
le_queued() {
  [ -z "$ASKF" ] || rm -f "$ASKF" 2>/dev/null
  mc_rqwait_clear "$PRK" "$HEAD"
  le_line "LEAD-ENQUEUE QUEUED $PRK $H12: $SENT, label $LABEL added, $1"
  exit 0
}
case ",$LABELS," in *,dequeued,*) le_ask ;; esac
# MC_MERGIFY_WAIT_S and MC_MERGIFY_SETTLE: the _lib.mc-queue rows, applied by
# bin/lib/mc/queue.sh. Not a number reads as 0: one read, no wait.
WAITED=0; STEP="${MC_MERGIFY_SETTLE:-}"; LIMIT="${MC_MERGIFY_WAIT_S:-}"
case "$STEP" in ''|*[!0-9]*) STEP=0 ;; esac
case "$LIMIT" in ''|*[!0-9]*) LIMIT=0 ;; esac
while :; do
  [ "$(mc_queue_state "$URL" "$HEAD")" = merged ] && le_queued "Mergify merged it"
  rc=0; MC_WITNESS_FRESH=1 mc_mergify_witness "$SLUG" "$URL" "$HEAD" || rc=$?
  [ "$rc" = 0 ] && le_queued "Mergify confirmed it"
  [ "$WAITED" -ge "$LIMIT" ] || [ "$STEP" -le 0 ] && break
  sleep "$STEP"; WAITED=$((WAITED + STEP))
done
[ "$ASKED" = "$CMD not posted" ] && le_ask
WORD="Mergify has not confirmed it"
[ "$rc" = 1 ] || WORD="unread: Mergify's answer could not be read (rc $rc)"
mc_log "$PRK lead-enqueue: NOT confirmed on $H12: $WORD; $ASKED"
le_line "LEAD-ENQUEUE UNCONFIRMED $PRK $H12: $SENT, label $LABEL added; $WORD; $ASKED; run again to check"
exit 4
