#!/bin/bash
# bin/lib/queue-scopes-missing.sh — BH-11601: a PR that carries the merge-queue
# label on a parallel queue but whose scopes were never sent for its head.
# Sourced by bin/pipeline-health.sh (fleet run), never executed.
#
#   qsm_check <now>   always rc 0
#
# WHY. Mergify takes a PR into a parallel queue only after its scopes are sent
# (`scopes-available`). Only qp_enqueue_step sends them, and the conductor never
# runs it for a cleared lead PR (BH-1606). A hand label then waits for ever
# (#11590, 2026-12-08, 2 h). This check pages, and the page names the fix:
# bin/lead-enqueue.sh.
#
# THE CALLER gives alert <ttl> <key> <line>, $FIRED and gh_rest_var (pipeline-
# health has all three). Without one of them the check does nothing. The root is
# ${HARNESS:-${H:-}} and nothing else; empty = no run.
#
# WHAT ONE RUN DOES:
#  1. Hub only (is_hub_box): the scopes ledger is the hub conductor's state.
#  2. A low GitHub budget (gh_budget_low pipeline-health): no read, every
#     `queuescopes:` key carried.
#  3. Each config/mergify/repos/*.conf with a slug= line and a queue_mode=
#     line whose EFFECTIVE mode is parallel, by the rule of qp_enqueue_step
#     (BH-8978): the root's .mergify.yml decides when it has a merge_queue: key
#     (_qp_live_mode); without one, a last queue_mode=parallel line AND
#     qp_lanes = on. Any other repo: no read, no key.
#  4. One list read per repo through the tracker seam (trk_gh_label_open_page):
#     open items with the merge-queue label; only pull requests count. A failed read carries `+^queuescopes:<slug>#`.
#  5. One pulls read per labelled PR, up to PH_QUEUE_SCOPES_MISSING_MAX_PRS.
#     A failed read carries that PR's keys. The PRs past the cap are carried,
#     and one log line names how many were not read.
#  6. The ledger $root/state/merge-conductor/queue-partition/<slug_>_<n>
#     (qp_upload writes `<head>\t<sha256>` after a 2xx): field 1 = live head is
#     clean. A missing file or another head is missing.
#  7. The clock $root/state/queue-scopes-missing/since.tsv holds
#     `<slug>#<n>\t<head>\t<first-seen>` for the pairs still missing (and the
#     pairs not read this run). It is rewritten each run, so it never grows past
#     the labelled set. A missing pair at least PH_QUEUE_SCOPES_MISSING_MIN
#     minutes old pages once per PH_QUEUE_SCOPES_MISSING_TTL_S under
#     queuescopes:<slug>#<n>:<head12>. The key is in RETRACT_NS: when the scopes
#     land or the label goes, the epilogue resolves it.
#  8. One count line in logs/pipeline-health.log.
# Alerts only: nothing is paused, held, labelled or sent.
[ -n "${_QSM_LOADED:-}" ] && return 0
_QSM_LOADED=1

_qsm_int() { # _qsm_int <value> <fallback> — a non-number reads as the fallback
  case "${1:-}" in ''|*[!0-9]*) printf '%s' "$2" ;; *) printf '%s' "$1" ;; esac
}

qsm_check() {
  local now="${1:-}" root min ttl maxp conf slug qmode lbl list rc n i num pj live led age first
  local since new lf log repos=0 labelled=0 missing=0 alerted=0 key livem=""
  root="${HARNESS:-${H:-}}"
  [ -n "$root" ] || return 0
  [[ $now =~ ^[0-9]+$ ]] || return 0
  command -v alert >/dev/null 2>&1 && [ -n "${FIRED:-}" ] && command -v gh_rest_var >/dev/null 2>&1 || return 0
  command -v is_hub_box >/dev/null 2>&1 || {
    # shellcheck source=bin/lib/hub-box.sh
    [ -r "$root/bin/lib/hub-box.sh" ] && . "$root/bin/lib/hub-box.sh"; }
  command -v is_hub_box >/dev/null 2>&1 && is_hub_box "$(local_box_name)" || return 0
  if command -v gh_budget_low >/dev/null 2>&1 && gh_budget_low pipeline-health; then
    echo "+^queuescopes:" >> "$FIRED"; return 0
  fi
  command -v qp_lanes >/dev/null 2>&1 || {
    # shellcheck source=bin/lib/queue-partition.sh
    [ -r "$root/bin/lib/queue-partition.sh" ] && . "$root/bin/lib/queue-partition.sh"; }
  command -v qp_lanes >/dev/null 2>&1 || return 0
  command -v trk_gh_label_open_page >/dev/null 2>&1 || {
    # shellcheck source=bin/lib/tracker/github-issues.sh
    [ -r "$root/bin/lib/tracker/github-issues.sh" ] && . "$root/bin/lib/tracker/github-issues.sh"; }
  command -v trk_gh_label_open_page >/dev/null 2>&1 || return 0
  # Knobs: catalog/lanes.d/pipeline-health.knobs.d/PH_QUEUE_SCOPES_MISSING_MIN.json
  # (fallback 15 min), ..._TTL_S.json (fallback 86400 s), ..._MAX_PRS.json
  # (fallback 30 PRs per repo per run).
  min=$(_qsm_int "${PH_QUEUE_SCOPES_MISSING_MIN:-}" 15)
  ttl=$(_qsm_int "${PH_QUEUE_SCOPES_MISSING_TTL_S:-}" 86400)
  maxp=$(_qsm_int "${PH_QUEUE_SCOPES_MISSING_MAX_PRS:-}" 30)
  lbl="${MC_MERGIFY_LABEL:-merge-queue}"
  log="$root/logs/pipeline-health.log"
  since="$root/state/queue-scopes-missing/since.tsv"
  command -v _qp_live_mode >/dev/null 2>&1 && livem=$(_qp_live_mode "$root")
  new=$(mktemp "${TMPDIR:-/tmp}/qsm-since.XXXXXX") || return 0
  lf=$(mktemp "${TMPDIR:-/tmp}/qsm-list.XXXXXX") || { rm -f "$new"; return 0; }
  for conf in "$root"/config/mergify/repos/*.conf; do
    [ -r "$conf" ] || continue
    slug=$(sed -n 's/^slug=\([A-Za-z0-9_.-]*\/[A-Za-z0-9_.-]*\)[[:space:]]*$/\1/p' "$conf" | tail -1)
    qmode=$(sed -n 's/^queue_mode=\([a-z]*\)[[:space:]]*$/\1/p' "$conf" | tail -1)
    [ -n "$slug" ] && [ -n "$qmode" ] || continue
    if [ -n "$livem" ]; then
      qmode=$livem
    elif [ "$qmode" = parallel ] && [ "$(qp_lanes)" != on ]; then
      qmode=serial
    fi
    [ "$qmode" = parallel ] || continue
    repos=$((repos + 1))
    # The tracker seam's labelled list, into a file (no $( ) around gh_rest).
    rc=0
    TRK_SLUG="$slug" trk_gh_label_open_page "$lbl" > "$lf" 2>/dev/null || rc=$?
    list=$(cat "$lf" 2>/dev/null)
    if [ "$rc" != 0 ] || ! jq -e 'type == "array"' >/dev/null 2>&1 <<<"$list"; then
      echo "+^queuescopes:$slug#" >> "$FIRED"
      grep -F "$slug#" "$since" 2>/dev/null >> "$new"
      continue
    fi
    i=0
    while IFS= read -r num; do
      [ -n "$num" ] || continue
      i=$((i + 1)); labelled=$((labelled + 1))
      if [ "$i" -gt "$maxp" ]; then
        echo "+^queuescopes:$slug#$num:" >> "$FIRED"
        awk -F'\t' -v k="$slug#$num" '$1 == k' "$since" 2>/dev/null >> "$new"
        continue
      fi
      pj=""; rc=0
      GH_REASON=backstop gh_rest_var pj GET "repos/$slug/pulls/$num" || rc=$?
      live=$(jq -r '(.head.sha // "") | ascii_downcase' <<<"$pj" 2>/dev/null)
      if [ "$rc" != 0 ] || ! [[ $live =~ ^[0-9a-f]{40}$ ]]; then
        echo "+^queuescopes:$slug#$num:" >> "$FIRED"
        awk -F'\t' -v k="$slug#$num" '$1 == k' "$since" 2>/dev/null >> "$new"
        continue
      fi
      led="$root/state/merge-conductor/queue-partition/${slug//\//_}_$num"
      [ "$(cut -f1 "$led" 2>/dev/null)" = "$live" ] && continue
      missing=$((missing + 1))
      first=$(awk -F'\t' -v k="$slug#$num" -v h="$live" '$1 == k && $2 == h { print $3; exit }' "$since" 2>/dev/null)
      [[ $first =~ ^[0-9]+$ ]] || first="$now"
      printf '%s#%s\t%s\t%s\n' "$slug" "$num" "$live" "$first" >> "$new"
      age=$(( (now - first) / 60 ))
      [ "$age" -ge "$min" ] || continue
      key="queuescopes:$slug#$num:${live:0:12}"
      alert "$ttl" "$key" "$slug #$num has the $lbl label on ${live:0:12} for ${age}m but no queue scopes were sent for that head (the queue is parallel), so Mergify waits on scopes-available; send them: bin/lead-enqueue.sh $slug $num $live on the hub: https://github.com/$slug/pull/$num"
      alerted=$((alerted + 1))
    done < <(jq -r --arg l "$lbl" '.[] | select(.pull_request != null) | select([.labels[]?.name] | index($l)) | .number' <<<"$list" 2>/dev/null)
    [ "$i" -gt "$maxp" ] && echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') queue scopes missing: $slug: $((i - maxp)) labelled PR(s) past PH_QUEUE_SCOPES_MISSING_MAX_PRS=$maxp not read; their keys are carried" >> "$log"
  done
  if [ "$repos" -gt 0 ] || [ -s "$since" ]; then
    mkdir -p "${since%/*}" 2>/dev/null && sort -u "$new" > "$since.tmp.$$" 2>/dev/null && mv -f "$since.tmp.$$" "$since" 2>/dev/null
  fi
  rm -f "$new" "$lf" "$since.tmp.$$"
  [ "$repos" -gt 0 ] && echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') queue scopes missing: repos=$repos labelled=$labelled missing=$missing alerted=$alerted" >> "$log"
  return 0
}
