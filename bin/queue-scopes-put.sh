#!/bin/bash
# bin/queue-scopes-put.sh <owner/repo> <pr> — upload the Mergify scopes of a PR
# that is NOT a harness PR, so it can enter the parallel merge queue.
#
# WHY. On a parallel queue (manual scopes, #11278) Mergify waits for
# `scopes-available` on every queue rule, and only the merge conductor uploads
# scopes (qp_enqueue_step, bin/lib/queue-partition.sh). The conductor ignores a
# PR with no ticket/* branch, no build record and no `harness build` marker
# (mc_is_harness_pr), so a lead's mac/* PR never gets scopes (#10275 waited 4
# days). This is the supported operator path (docs/MERGIFY.md, "A PR that is
# not a harness PR"). Run it on the hub after the lead verdict is on the head,
# then queue the PR with the merge-queue label.
#
# WHAT IT DOES, in this order (each refusal is one stderr line
# `queue-scopes-put: refused: <reason>`):
#   1. the key: MERGIFY_CI_KEY from the env, else the last MERGIFY_CI_KEY= line
#      of global.env in the harness env dir, PARSED, never sourced and never
#      printed. No usable key: rc 2, before any network call.
#   2. the opt-in: config/mergify/repos/<repo>.conf names the slug and has a
#      queue_mode= line (the qp_enqueue_step rule). The row queue_partition.mode
#      `off` refuses; `shadow` and `enforce` upload (this run is an explicit ask).
#   3. the PR (open), and the combined status of its head: the queue clearance
#      rule vs_clear_row (lead-verdict success, or harness-verdict success with
#      no lead failure) must say success.
#   4. the file list, 100 per page, stopping at a short page or as soon as the
#      count passes QP_MAX_FILES (that is already the serial answer). A failed
#      page refuses: a partial list is never read as complete.
#   5. the scopes, with the conductor's own functions and knobs: qp_impact,
#      the lane-red rule on an effective parallel queue (qlr_hit, no alert: the
#      conductor owns that), qp_scopes_json.
#   6. qp_upload with the conductor's ledger, so a repeat on the same head and
#      payload sends nothing.
#
# LOG (logs/merge-conductor.log, the conductor's formats, so its readers count
# them): `PARTITION <slug>#<n>@<head12> lane=… scopes=… reason=…`, for a scoped
# PR `PARTITION-SCOPES <slug>#<n>@<head12> <names>`, the result line
# `PARTITION <slug>#<n>: scopes [not ]uploaded on <head12> (<why>)`, and the
# actor line `PARTITION-PUT <slug>#<n>@<head12> by=<actor> uploaded|failed (<why>)`.
# The actor is QSP_ACTOR, else <user>@<host>.
#
# EXIT: 0 uploaded (or the ledger already holds this head and payload);
# 1 refused or Mergify answered non-2xx; 2 no usable MERGIFY_CI_KEY; 64 usage.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
H="${HARNESS:-$(cd "$HERE/.." && pwd)}"
HARNESS="$H"
LOG="$H/logs/merge-conductor.log"

usage() { echo "usage: $0 <owner/repo> <pr-number>" >&2; exit 64; }
refuse() { printf 'queue-scopes-put: refused: %s\n' "$1" >&2; exit "${2:-1}"; }
mc_stamp() { date -u '+%Y-%m-%d %H:%M:%SZ'; }
# mc_log is the name queue-partition.sh's _qp_log writes through, so its own
# lines (a mode warning, PARTITION-NARROW) land in the same log.
mc_log() { mkdir -p "${LOG%/*}" 2>/dev/null; echo "$(mc_stamp) $*" >> "$LOG"; }

[ "$#" = 2 ] || usage
SLUG="$1"; NUM="$2"
[[ "$SLUG" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || usage
[[ "$NUM" =~ ^[0-9]+$ ]] || usage

# shellcheck source=bin/lib/env-path.sh
. "$H/bin/lib/env-path.sh" 2>/dev/null || true
# shellcheck source=bin/lib/queue-partition.sh
. "$H/bin/lib/queue-partition.sh" 2>/dev/null || refuse "bin/lib/queue-partition.sh is missing under $H"
# shellcheck source=bin/lib/gh-rest.sh
. "$H/bin/lib/gh-rest.sh" 2>/dev/null || refuse "bin/lib/gh-rest.sh is missing under $H"
# shellcheck source=bin/lib/gh-rest-var.sh
. "$H/bin/lib/gh-rest-var.sh" 2>/dev/null || refuse "bin/lib/gh-rest-var.sh is missing under $H"
# shellcheck source=bin/lib/verdict-status.sh
. "$H/bin/lib/verdict-status.sh" 2>/dev/null || refuse "bin/lib/verdict-status.sh is missing under $H"

# 1. THE KEY, before any network read. The bin/mergify-sync.sh parse.
KEY_IN="${MERGIFY_CI_KEY:-}"
if [ -z "$KEY_IN" ] && command -v harness_env_dir >/dev/null 2>&1; then
  GE="$(harness_env_dir "$H")/global.env"
  [ -r "$GE" ] && KEY_IN=$(sed -n 's/^[[:space:]]*\(export[[:space:]][[:space:]]*\)\{0,1\}MERGIFY_CI_KEY=//p' "$GE" 2>/dev/null | tail -1 \
    | sed 's/[[:space:]]*$//; s/^"\(.*\)"$/\1/; s/^'"'"'\(.*\)'"'"'$/\1/')
fi
WHY=$(qp_key_why "$KEY_IN") || refuse "$WHY" 2
MERGIFY_CI_KEY="$KEY_IN"; unset KEY_IN

# 2. THE OPT-IN and the mode row.
CONF="$H/config/mergify/repos/${SLUG#*/}.conf"
{ [ -r "$CONF" ] && grep -qx "slug=$SLUG" "$CONF" 2>/dev/null && grep -q '^queue_mode=' "$CONF" 2>/dev/null; } \
  || refuse "$SLUG does not take manual scopes (no queue_mode= in config/mergify/repos/${SLUG#*/}.conf)"
# The settings rows: the jobs client gives setting_get, lane-gate gives lane_knob.
# Both are optional: without them the rows read as their code fallbacks.
# shellcheck source=bin/jobs-client.sh
. "$H/bin/jobs-client.sh" 2>/dev/null || true
# shellcheck source=bin/lib/lane-gate.sh
. "$H/bin/lib/lane-gate.sh" 2>/dev/null || true
[ "$(qp_mode)" = off ] && refuse "queue_partition.mode is off"
# The conductor's knobs, so the scopes are the ones the conductor would compute.
# The conductor's order (lane_env_apply merge-conductor, no project): the
# settings row, else the env value, else the default. queue-partition.sh has
# already put its default in QP_MAX_FILES, so a set variable is no reason to
# skip the row.
for K in QP_MAX_FILES QP_SCOPE_MODE QP_INFRA_NARROW QP_LANE_RED_PCT QP_LANE_RED_WINDOW_H QP_LANE_RED_MIN; do
  V=""; command -v lane_knob >/dev/null 2>&1 && V=$(lane_knob merge-conductor "$K" 2>/dev/null)
  [ -n "$V" ] && printf -v "$K" '%s' "$V"
done
# The lib's own rule for a bad value (queue-partition.sh, top).
case "$QP_MAX_FILES" in ''|*[!0-9]*) QP_MAX_FILES=25 ;; esac
[ "$QP_MAX_FILES" -ge 1 ] 2>/dev/null || QP_MAX_FILES=25
export QP_SCOPE_MODE QP_INFRA_NARROW

TMPD=$(mktemp -d "${TMPDIR:-/tmp}/qsp.XXXXXX") || refuse "no temp dir"
trap 'rm -rf "$TMPD"' EXIT

# 3. THE PR and its clearance.
PJ=""
GH_REASON=record-miss:queue-scopes-put-pr gh_rest_var PJ GET "repos/$SLUG/pulls/$NUM" || refuse "cannot read $SLUG#$NUM (HTTP ${GH_REST_STATUS:-000})"
PSTATE=$(jq -r '.state // ""' <<<"$PJ" 2>/dev/null)
HEAD=$(jq -r '.head.sha // ""' <<<"$PJ" 2>/dev/null)
[ "$PSTATE" = open ] || refuse "$SLUG#$NUM is not open (${PSTATE:-unreadable})"
[[ "$HEAD" =~ ^[0-9a-f]{40}$ ]] || refuse "$SLUG#$NUM has no readable head sha"
H12="${HEAD:0:12}"
GH_REASON=record-miss:queue-scopes-put-status gh_rest GET "repos/$SLUG/commits/$HEAD/status" > "$TMPD/status.json" \
  || refuse "cannot read the commit status of $H12 (HTTP ${GH_REST_STATUS:-000})"
ROW=$(vs_clear_row "$TMPD/status.json") || refuse "cannot parse the commit status of $H12"
CSTATE="${ROW%%$'\t'*}"
[ "$CSTATE" = success ] || refuse "no lead-verdict or harness-verdict success on $H12 (${CSTATE:--})"

# 4. THE FILE LIST, bounded by the knob QP_MAX_FILES.
: > "$TMPD/files"
PAGE=1
while :; do
  FJ=""
  GH_REASON=record-miss:queue-scopes-put-files gh_rest_var FJ GET "repos/$SLUG/pulls/$NUM/files?per_page=100&page=$PAGE" \
    || refuse "cannot read page $PAGE of the files of $SLUG#$NUM (HTTP ${GH_REST_STATUS:-000})"
  N=$(jq -r 'if type == "array" then length else error("not a list") end' <<<"$FJ" 2>/dev/null) \
    || refuse "page $PAGE of the files of $SLUG#$NUM is not a list"
  jq -r '.[].filename // empty' <<<"$FJ" >> "$TMPD/files"
  [ "$N" -lt 100 ] && break
  [ "$(grep -c . "$TMPD/files")" -gt "$QP_MAX_FILES" ] && break
  PAGE=$((PAGE + 1))
done

# 5. THE SCOPES: the conductor's functions, the conductor's lane-red rule.
( QP_TITLE=$(jq -r '.title // ""' <<<"$PJ" 2>/dev/null)
  QP_HEAD_REF=$(jq -r '.head.ref // ""' <<<"$PJ" 2>/dev/null)
  QP_LABELS=$(jq -r '[.labels[]?.name] | join(",")' <<<"$PJ" 2>/dev/null)
  QP_META_FILE="$TMPD/impact.meta"
  qp_impact "$TMPD/files" ) > "$TMPD/impact"
QMODE=$(sed -n 's/^queue_mode=\([a-z]*\)[[:space:]]*$/\1/p' "$CONF" | tail -1)
LIVE=$(_qp_live_mode "$H")
if [ -n "$LIVE" ]; then QMODE=$LIVE
elif [ "$QMODE" = parallel ] && [ "$(qp_lanes)" != on ]; then QMODE=serial; fi
if [ "$QMODE" = parallel ] && [ "$(head -1 "$TMPD/impact")" = lane=scoped ]; then
  # shellcheck source=bin/lib/queue-lane-red.sh
  . "$H/bin/lib/queue-lane-red.sh" 2>/dev/null || true
  if command -v qlr_hit >/dev/null 2>&1; then
    HIT=$(qlr_hit "$SLUG" "$TMPD/impact" 2>/dev/null)
    [ -n "$HIT" ] && printf 'lane=serial reason=lane red (%s)\n' "$HIT" > "$TMPD/impact"
  fi
fi
LANE=$(head -1 "$TMPD/impact")
case "$LANE" in
  lane=scoped) K=$(tail -n +2 "$TMPD/impact" | grep -c .); REASON="$K impact suite(s)"; LANE=scoped
    META=$(cat "$TMPD/impact.meta" 2>/dev/null)
    case "$META" in areas=*\ suites=*) REASON="direct: ${META#areas=} suite(s)"; REASON="${REASON/ suites=/ area(s), }" ;; esac ;;
  *) K=0; REASON="${LANE#lane=serial reason=}"; LANE=serial ;;
esac
mc_log "PARTITION $SLUG#$NUM@$H12 lane=$LANE scopes=$K reason=$REASON"
JSON=$(qp_scopes_json "$TMPD/impact")
[ -n "$JSON" ] || refuse "no scopes payload for $H12"
[ "$LANE" = scoped ] && mc_log "PARTITION-SCOPES $SLUG#$NUM@$H12 $(jq -r '.scopes | join(",")' <<<"$JSON" 2>/dev/null)"

# 6. THE UPLOAD, through the conductor's ledger.
ACTOR="${QSP_ACTOR:-$(id -un 2>/dev/null)@$(hostname -s 2>/dev/null)}"
ACTOR=$(printf '%s' "$ACTOR" | tr -d '\t\r\n ')
URC=0
MC_STATE_DIR="$H/state/merge-conductor" qp_upload "$SLUG" "$HEAD" "$JSON" "$NUM" || URC=$?
if [ "$URC" = 0 ]; then
  mc_log "PARTITION $SLUG#$NUM: scopes uploaded on $H12 ($QP_UPLOAD_WHY)"
  mc_log "PARTITION-PUT $SLUG#$NUM@$H12 by=$ACTOR uploaded ($QP_UPLOAD_WHY)"
  printf '%s\n' "$JSON"
  printf 'scopes are on %s; queue it with the merge-queue label or `@mergifyio queue`\n' "$H12"
  exit 0
fi
mc_log "PARTITION $SLUG#$NUM: scopes not uploaded on $H12 ($QP_UPLOAD_WHY)"
mc_log "PARTITION-PUT $SLUG#$NUM@$H12 by=$ACTOR failed ($QP_UPLOAD_WHY)"
[ "$URC" = 2 ] && refuse "$QP_UPLOAD_WHY" 2
refuse "Mergify did not take the scopes for $H12 ($QP_UPLOAD_WHY)"
