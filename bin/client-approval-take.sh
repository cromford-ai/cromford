#!/bin/bash
# bin/client-approval-take.sh <project> <owner/repo> <pr> <head40>
#
# BH-9900 (BH-9887 slice C1). Take the client's answer for ONE PR head that
# client mode withholds and whose approval request the board took (the C0
# marker state/client-approval/<project>/<pr>-<head>.json, status done|sent).
# The conductor fragment bin/merge-conductor.d/bh-9900-client-approval-take.sh
# spawns it detached, at most once per head per client_approval_board.poll_s.
# bin/client-approval-notify.sh (BH-11645) runs it with CA_TAKE_NOTIFY=1 when
# the board's approval.decided notify arrives: that run ignores poll_s only.
#
# THE BOX ASSERTS NOTHING. It sends POST /api/client-approvals {repo, pr,
# head_sha} to the jobs worker. The WORKER reads the board itself
# (GET {board}/approvals?prNumber=&headSha=), compares repo, PR and head, and
# writes the client-approval MERGE row only on a match
# (worker/jobs/src/routes/client-approvals.js).
#
# All under flock -n locks/client-approval-<project>-<pr>.lock, the lock of the
# request and close scripts (held = another run is on it: exit 0). The marker
# is read again under the lock and ca_take_due must still say due. Answers:
#   201/200 approved     take=approved, approver, approval_url, verdict_id;
#                        hub ledger row status approved; then PUBLISH
#   200 pending          take=pending, asked again after poll_s
#   200 hold             take=hold, hold_reason, approver; then HOLD COMMENT;
#                        never asked again for this head
#   409 mismatch         take=mismatch, one log line per head
#   409 off|not-client-mode  take=off, terminal for this head
#   503 not-configured   take=not-configured, ONE ALERTS line per project
#   404                  take=absent-route (the worker has no route yet),
#                        asked again after absent_recheck_s
#   else (502, transport) take=failed, take_attempts+1; at retry_max:
#                        take=cap-spent + ONE ALERTS line
# PUBLISH: vd_standing must show a lead or human MERGE(-WITH-NOTES), then
#   la_decide <slug> <pr> <head> conductor must be rc 0 (it re-reads the live
#   head and now sees the approval), then vs_publish lead-verdict success.
#   published=1 only after vs_publish rc 0. Nothing standing:
#   published=no-standing (the lead review's own post publishes later). A later
#   run on take=approved retries the publish only, with no worker request.
# HOLD COMMENT: tracker_comment with ca_hold_comment_body. The marker holds
#   take=hold BEFORE the comment is tried, so a crash retries the comment only.
#   hold_comment=posted only after rc 0; at retry_max cap-spent + ONE ALERTS line.
# Log: logs/client-approval.log. Exit 0 on every path but bad arguments (2).
set -uo pipefail
HARNESS="${HARNESS:-/root/harness}"
H="$HARNESS"
LIB="$(cd "$(dirname "$0")" && pwd)/lib"
[ -r "$LIB/client-approval.sh" ] || LIB="$HARNESS/bin/lib"
LOG="$HARNESS/logs/client-approval.log"
ca_log() { mkdir -p "${LOG%/*}" 2>/dev/null; printf '%s client-approval: %s\n' "$(date -u '+%F %TZ')" "$*" >> "$LOG" 2>/dev/null; }

PROJ="${1:-}"; SLUG="${2:-}"; PR="${3:-}"; HEAD=$(printf '%s' "${4:-}" | tr 'A-F' 'a-f')
bad_args() { ca_log "take: bad arguments ($1): nothing done"; echo "usage: $0 <project> <owner/repo> <pr> <head40>" >&2; exit 2; }
[[ "$PROJ" =~ ^[A-Za-z0-9_.-]+$ ]] || bad_args project
[[ "$SLUG" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || bad_args slug
[[ "$PR" =~ ^[0-9]{1,9}$ ]] || bad_args pr
[[ "$HEAD" =~ ^[0-9a-f]{40}$ ]] || bad_args head
FCS="$HARNESS/bin/fleet-conf.sh"; [ -x "$FCS" ] || FCS="$LIB/../fleet-conf.sh"
FREPO=$("$FCS" "$PROJ" repo 2>/dev/null) || FREPO=""
[ -n "$FREPO" ] || bad_args "project not in fleet.conf"
[ "$(printf '%s' "$FREPO" | tr 'A-Z' 'a-z')" = "$(printf '%s' "$SLUG" | tr 'A-Z' 'a-z')" ] || bad_args "repo is not the project's"

# shellcheck source=bin/lib/client-approval.sh
. "$LIB/client-approval.sh" || { ca_log "take: no lib, nothing done"; exit 0; }
# shellcheck source=/dev/null
[ -r "$HARNESS/bin/jobs-client.sh" ] && . "$HARNESS/bin/jobs-client.sh" >/dev/null 2>&1
set +e
KEY="$SLUG#$PR@${HEAD:0:8}"
H12="${HEAD:0:12}"
PR_URL="https://github.com/$SLUG/pull/$PR"

mkdir -p "$HARNESS/locks" 2>/dev/null
exec 7>"$HARNESS/locks/client-approval-$PROJ-$PR.lock" || { ca_log "$KEY lock file not writable: no take"; exit 0; }
flock -n 7 || exit 0

RETRY_MAX=$(ca_knob retry_max "$CA_RETRY_MAX_DEFAULT")
RECHECK_S=$(ca_knob absent_recheck_s "$CA_ABSENT_RECHECK_S_DEFAULT")
POLL_S=$(ca_knob poll_s "$CA_POLL_S_DEFAULT")
# BH-11645: a run from bin/client-approval-notify.sh (the board's
# approval.decided notify) sets CA_TAKE_NOTIFY=1 and ignores poll_s for this
# one run. The terminal takes and absent_recheck_s still hold.
DUE_POLL_S="$POLL_S"
[ "${CA_TAKE_NOTIFY:-0}" = 1 ] && DUE_POLL_S=0
REASON_MAX=$(ca_knob hold_reason_max_chars "$CA_HOLD_REASON_MAX_DEFAULT")
NAME_MAX=$(ca_knob approver_name_max "$CA_APPROVER_NAME_MAX_DEFAULT")
KEEP_D=$(ca_knob marker_keep_d "$CA_MARKER_KEEP_D_DEFAULT")
PRUNE_MAX=$(ca_knob prune_max "$CA_PRUNE_MAX_DEFAULT")

finish() {
  local n
  n=$(ca_prune "$PROJ" "$KEEP_D" "$PRUNE_MAX")
  [ "${n:-0}" -gt 0 ] 2>/dev/null && ca_log "pruned $n marker(s) of $PROJ older than $KEEP_D days"
  exit 0
}

MARK=$(ca_mark_file "$PROJ" "$PR" "$HEAD") || { ca_log "$KEY no harness root: no marker path, no take"; exit 0; }
M=$(ca_mark_read "$MARK") || finish
ca_take_due "$M" "$DUE_POLL_S" "$RECHECK_S" || finish
[ "${CA_TAKE_NOTIFY:-0}" = 1 ] && ca_log "$SLUG#$PR@${HEAD:0:8} take (notify)"
mget() { printf '%s' "$M" | jq -r "$1 // empty | tostring"; }
mset() { M=$(printf '%s' "$M" | jq -c "$@") || return 1; }
save() { ca_mark_write "$MARK" "$M" || ca_log "$KEY marker write failed ($MARK)"; }
num() { local v; v=$(mget "$1" | tr -cd '0-9'); printf '%s' "${v:-0}"; }
TID=$(mget .ticket_id)

# ── PUBLISH: lead-verdict success, only after the approval row exists ───────
publish() {
  local line rc=0 word who vid desc
  if ! command -v vd_standing >/dev/null 2>&1; then
    [ -r "$LIB/verdicts.sh" ] && . "$LIB/verdicts.sh" 2>/dev/null
  fi
  if ! command -v vs_publish >/dev/null 2>&1 || ! command -v la_decide >/dev/null 2>&1; then
    [ -r "$LIB/verdict-status.sh" ] && . "$LIB/verdict-status.sh" 2>/dev/null
  fi
  if ! command -v vd_standing >/dev/null 2>&1 || ! command -v vs_publish >/dev/null 2>&1 || ! command -v la_decide >/dev/null 2>&1; then
    mset '.published = "0"'; save
    ca_log "$KEY approved, but the verdict libs did not load: lead-verdict not published"
    return 0
  fi
  line=$(vd_standing "$SLUG" "$PR" "$HEAD" 2>/dev/null) || rc=$?
  case "$rc" in
    0) ;;
    1) mset '.published = "no-standing"'; save
       ca_log "$KEY approved; no lead or human verdict stands yet, the lead review publishes on its own post"
       return 0 ;;
    *) mset '.published = "0"'; save
       ca_log "$KEY approved; the standing verdict could not be read, publish retried on the next take"
       return 0 ;;
  esac
  word=$(printf '%s' "$line" | cut -f1)
  case "$word" in
    MERGE|MERGE-WITH-NOTES) ;;
    *) mset '.published = "0"'; save
       ca_log "$KEY approved, but a $word verdict stands on the head: lead-verdict not published"
       return 0 ;;
  esac
  command -v la_memo_reset >/dev/null 2>&1 && la_memo_reset
  rc=0; la_decide "$SLUG" "$PR" "$HEAD" conductor || rc=$?
  if [ "$rc" != 0 ]; then
    mset '.published = "0"'; save
    ca_log "$KEY approved, but la_decide is rc $rc (${LA_REASON:-}): lead-verdict not published"
    return 0
  fi
  who=$(mget .approver); vid=$(mget .verdict_id)
  desc="MERGE, client approval by ${who:-the client} (verdict #${vid:-?})"
  if vs_publish "$SLUG" "$HEAD" success "$desc" "$PR_URL" 2>>"$LOG"; then
    mset '.published = "1"'; save
    ca_log "$KEY lead-verdict success published (client approval by ${who:-?}, verdict #${vid:-?})"
    return 0
  fi
  mset '.published = "0"'; save
  ca_log "$KEY approved, but publishing lead-verdict success failed"
  if [ "$(mget .publish_alerted)" != 1 ]; then
    mset '.publish_alerted = 1'; save
    "$HARNESS/bin/alert-line.sh" --id "client-approval-publish-$PROJ-$PR-$H12" --project "$PROJ" \
      "client-approval: the client approved PR $PR_URL head $H12 on the board (${who:-?}, verdict #${vid:-?}), but lead-verdict success could not be published (see logs/client-approval.log). The conductor's status republish retries it; else run bin/lead-verdict.sh post $SLUG $PR $HEAD MERGE." \
      >/dev/null 2>&1
  fi
  return 0
}

# ── HOLD COMMENT: one ticket comment, the marker already says hold ──────────
hold_comment() {
  local cf n
  TRK_LIB="$LIB/tracker.sh"; [ -r "$TRK_LIB" ] || TRK_LIB="$HARNESS/bin/lib/tracker.sh"
  if [ -n "$TID" ] && [[ "$TID" =~ ^[A-Za-z0-9_.:-]+$ ]] && . "$TRK_LIB" 2>/dev/null \
     && tracker_context "$PROJ" client-approval 2>/dev/null; then
    cf=$(mktemp "${TMPDIR:-/tmp}/ca-hold.XXXXXX") || cf=""
    if [ -n "$cf" ]; then
      ca_hold_comment_body "$PR_URL" "$PR" "$(mget .approver)" "$(mget .hold_reason)" > "$cf"
      if tracker_comment "$TID" "$cf" >/dev/null 2>&1; then
        rm -f "$cf"
        mset '.hold_comment = "posted"'; save
        ca_log "hold comment posted for $KEY on ticket $TID"
        return 0
      fi
      rm -f "$cf"
    fi
  fi
  n=$(( $(num .hold_comment_attempts) + 1 ))
  if [ "$n" -ge "$RETRY_MAX" ]; then
    mset --argjson n "$n" '.hold_comment = "cap-spent" | .hold_comment_attempts = $n'; save
    ca_log "$KEY hold comment failed $n time(s): cap spent, alerted"
    "$HARNESS/bin/alert-line.sh" --id "client-approval-hold-comment-$PROJ-$PR-$H12" --project "$PROJ" \
      "client-approval: the $PROJ client put PR $PR_URL head $H12 on hold on the board, but the ticket comment failed $n times (ticket ${TID:-none}). The PR stays withheld. Tell the client on the ticket that this version will not merge." \
      >/dev/null 2>&1
  else
    mset --argjson n "$n" '.hold_comment = "pending" | .hold_comment_attempts = $n'; save
    ca_log "$KEY hold comment failed, attempt $n of $RETRY_MAX"
  fi
  return 0
}

# A take already answered: retry only the step still owed.
case "$(mget .take)" in
  approved) publish; finish ;;
  hold) hold_comment; finish ;;
esac

# ── the worker request ──────────────────────────────────────────────────────
if ! command -v _jobs_req >/dev/null 2>&1; then
  ca_log "$KEY no jobs client: no take"
  finish
fi
BODY=$(jq -nc --arg r "$SLUG" --argjson pr "$PR" --arg h "$HEAD" '{repo: $r, pr: $pr, head_sha: $h}')
ANS=$(mktemp "${TMPDIR:-/tmp}/ca-take.XXXXXX") || { ca_log "$KEY mktemp failed: no take"; finish; }
trap 'rm -f "$ANS"' EXIT
JOBS_HTTP=""; JOBS_BODY=""; RC=0
_jobs_req POST /api/client-approvals "$BODY" > "$ANS" 2>/dev/null || RC=$?
CODE="${JOBS_HTTP:-000}"
case "$RC" in
  0|9) RESULT=$(jq -r 'if type == "object" then (.result // "") else "" end' "$ANS" 2>/dev/null) ;;
  *) RESULT=$(printf '%s' "${JOBS_BODY:-}" | jq -r 'if type == "object" then (.result // "") else "" end' 2>/dev/null) ;;
esac
[ "$RC" = 2 ] && CODE=404
PREV_TAKE=$(mget .take)
mset --arg h "$CODE" --argjson t "$(date -u +%s)" '.take_at = $t | .take_last_http = $h'
UNCONF_FLAG="$(_ca_root)/state/client-approval/$PROJ/.take-unconfigured-alerted"
[ "$RESULT" = not-configured ] || rm -f "$UNCONF_FLAG" 2>/dev/null

case "$RC:$RESULT" in
  0:approved)
    mset --argjson nmax "$NAME_MAX" --slurpfile a "$ANS" '
      ($a[0].verdict // {}) as $v
      | .take = "approved" | .take_attempts = 0
      | .approver = (($v.reviewer // "") | tostring | .[:$nmax])
      | .approval_url = ($v.report_url // null)
      | .verdict_id = ($v.id // null)' || { ca_log "$KEY approved answer unreadable"; finish; }
    save
    ca_log "approved $KEY by $(mget .approver) (verdict #$(mget .verdict_id), HTTP $CODE)"
    hrc=0; ca_hub_put "$PROJ" "$SLUG" "$PR" approved "$M" || hrc=$?
    case "$hrc" in 0|3) ;; *) ca_log "$KEY hub ledger row approved not written (the console still shows the wait)" ;; esac
    publish
    finish ;;
  0:pending)
    mset '.take = "pending"'; save
    finish ;;
  0:hold)
    mset --argjson rmax "$REASON_MAX" --argjson nmax "$NAME_MAX" --slurpfile a "$ANS" '
      .take = "hold" | .hold_comment = "pending" | .hold_comment_attempts = 0
      | .approver = (($a[0].approver // "") | tostring | gsub("^\\s+|\\s+$"; "") | .[:$nmax])
      | .hold_reason = (($a[0].reason // "") | tostring | gsub("^\\s+|\\s+$"; "") | .[:$rmax])' \
      || { ca_log "$KEY hold answer unreadable"; finish; }
    save
    ca_log "hold $KEY by $(mget .approver): no merge for this head"
    hold_comment
    finish ;;
  9:mismatch)
    mset '.take = "mismatch"'; save
    [ "$PREV_TAKE" = mismatch ] || ca_log "$KEY the board answer does not match the PR or head (409 mismatch): no row, asked again after ${POLL_S}s"
    finish ;;
  9:off|9:not-client-mode)
    mset '.take = "off"'; save
    ca_log "$KEY the worker answered $RESULT: no take for this head"
    finish ;;
esac
if [ "$RESULT" = not-configured ]; then
  mset '.take = "not-configured"'; save
  if [ ! -e "$UNCONF_FLAG" ]; then
    ca_log "$KEY the jobs worker has no board configured for $SLUG (503 not-configured), alerted"
    "$HARNESS/bin/alert-line.sh" --id "client-approval-take-unconfigured-$PROJ" --project "$PROJ" \
      "client-approval: the jobs worker cannot read the $PROJ board approvals for $SLUG: set the jobs worker secret CLIENT_APPROVAL_BOARDS (wrangler secret put CLIENT_APPROVAL_BOARDS; docs/notes/2026-11-28-BH-9900-client-approval-take.md). Withheld PRs stay withheld until it is set." \
      >/dev/null 2>&1 && { mkdir -p "${UNCONF_FLAG%/*}" 2>/dev/null; : > "$UNCONF_FLAG"; }
  fi
  finish
fi
if [ "$RC" = 2 ]; then
  mset '.take = "absent-route"'; save
  [ "$PREV_TAKE" = absent-route ] || ca_log "$KEY the jobs worker has no /api/client-approvals route (404): asked again after ${RECHECK_S}s"
  finish
fi

# Everything else is a failed attempt: 502 board-error, another status, transport.
N=$(( $(num .take_attempts) + 1 ))
WHAT="HTTP $CODE${RESULT:+ $RESULT}"
[ "$CODE" = 000 ] && WHAT="no answer from the jobs worker"
if [ "$N" -ge "$RETRY_MAX" ]; then
  mset --argjson n "$N" '.take = "cap-spent" | .take_attempts = $n'; save
  ca_log "$KEY take failed $N time(s), last $WHAT: cap spent, alerted"
  "$HARNESS/bin/alert-line.sh" --id "client-approval-take-$PROJ-$PR-$H12" --project "$PROJ" \
    "client-approval: the jobs worker could not read the $PROJ board approval for PR $PR_URL head $H12 after $N tries (last $WHAT). The PR stays withheld. Check the board route GET /approvals, then remove .take from $MARK to ask again." \
    >/dev/null 2>&1
else
  mset --argjson n "$N" '.take = "failed" | .take_attempts = $n'; save
  ca_log "$KEY take failed ($WHAT), attempt $N of $RETRY_MAX"
fi
finish
