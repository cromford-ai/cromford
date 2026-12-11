#!/bin/bash
# gh-identity: app-token
# bin/merge-conductor.d/bh-11265-prequeue-unverdicted.sh — A LABELLED HEAD
# WITH NO PRE-QUEUE VERDICT LOSES THE LABEL, WITH ONE COMMENT (BH-11265).
# Sourced by bin/merge-conductor.sh from its `merge-conductor.d fragments
# (BH-7453)` block, never executed; no side effect at source time. It defines
# one function, pq_unverdicted, and it never exits.
#
# WHY. The default queue of a repo whose conf sets
# `default_status_check=prequeue-verdict` (config/mergify/repos/<repo>.conf)
# admits only a head with `prequeue-verdict` = success. A `merge-queue` label
# that any other actor added to a head with no such status then waits in
# Mergify with no word to anyone. PR #10027 was queued 7 times from a hand
# label and never passed the pre-queue gate. This hook takes that label off
# once per (PR, head) and posts one comment that names the missing step. The
# row then falls to the READY arm: pq_gate runs, publishes the status, and the
# enqueue adds the label back (the BH-3806 mc_nhv_unqueue pattern).
#
# THE CALL. Fragment 1700 of bin/merge-conductor.sh, the `mergify)` arm, the
# line after mc_nhv_unqueue. rc 0 tells the caller to set MC_INQUEUE=0.
#
#   pq_unverdicted <slug> <key> <url> <num> <head> <labels-csv> <merges>
#
# rc 1 (nothing done) at the first guard that fails, cheapest first:
#   1. the labels hold MC_MERGIFY_LABEL (csv-exact item);
#   2. the labels hold none of queued, checking (Mergify holds it),
#      MC_MAIN_RED_LABEL, the conf's solo_label= or flake_fix_label= (those
#      queues keep their own rules);
#   3. the knob MC_PREQUEUE_UNVERDICTED is not 0;
#   4. the conf of the repo exists, names this slug, and has the line
#      default_status_check=prequeue-verdict (a local file, no network);
#   5. ACTIONS is 1, and no attempt line pqunv, pqunvok or nhvunqueue exists
#      for <key> <head>;
#   6. the status read answers `absent`. rc 2 (unread) writes nothing and asks
#      again next tick. Any state (success, failure, error, pending) writes
#      `pqunvok <key> <head>`, so the head costs no more reads;
#   7. merges is 1. Else one WOULD line per (PR, head) (`pqunvwould`).
# Then the label DELETE through mc_label_remove (2xx = done; else one log line
# and rc 1, tried again next tick; a 404 ends at step 1 next tick), the `pqunv <key> <head>` mark, and ONE comment. A failed
# comment is logged and never retried. The hook never publishes a status.

# _pq_unv_conf <slug> -> the repo conf path when it exists. rc 1 = none, or no
#   harness root (D43: no default root for a sourced lib).
_pq_unv_conf() {
  local root="${HARNESS:-${H:-}}" f
  [ -n "$root" ] || return 1
  f="$root/config/mergify/repos/${1#*/}.conf"
  [ -r "$f" ] || return 1
  printf '%s' "$f"
}

# _pq_unv_key <conf> <key> -> the value of the first `<key>=` line, trimmed.
_pq_unv_key() {
  sed -n "s/^[[:space:]]*$2=//p" "$1" 2>/dev/null | head -1 | tr -d '[:space:]'
}

# _pq_unv_knob -> MC_PREQUEUE_UNVERDICTED for this project: the lane knob
#   (settings row lane.merge-conductor[.<project>].mc_prequeue_unverdicted),
#   else the env, else 1 (the documented fallback of that row).
_pq_unv_knob() {
  local v=""
  command -v lane_knob >/dev/null 2>&1 && v=$(lane_knob merge-conductor MC_PREQUEUE_UNVERDICTED "${P:-}" 2>/dev/null)
  [ -n "$v" ] || v="${MC_PREQUEUE_UNVERDICTED:-1}"
  printf '%s' "$v"
}

pq_unverdicted() {
  local slug="${1:-}" key="${2:-}" url="${3:-}" num="${4:-}" head="${5:-}" labels="${6:-}" merges="${7:-0}"
  local lbl="${MC_MERGIFY_LABEL:-merge-queue}" conf l st body
  [ -n "$slug" ] && [ -n "$key" ] && [ -n "$num" ] && [ -n "$head" ] || return 1
  case ",$labels," in *",$lbl,"*) ;; *) return 1 ;; esac
  case ",$labels," in *",queued,"*|*",checking,"*) return 1 ;; esac
  case ",$labels," in *",${MC_MAIN_RED_LABEL:-fix-main-red},"*) return 1 ;; esac
  [ "$(_pq_unv_knob)" = 0 ] && return 1
  conf=$(_pq_unv_conf "$slug") || return 1
  [ "$(_pq_unv_key "$conf" slug)" = "$slug" ] || return 1
  grep -qxE '[[:space:]]*default_status_check=prequeue-verdict[[:space:]]*' "$conf" || return 1
  for l in "$(_pq_unv_key "$conf" solo_label)" "$(_pq_unv_key "$conf" flake_fix_label)"; do
    [ -n "$l" ] || continue
    case ",$labels," in *",$l,"*) return 1 ;; esac
  done
  [ "${ACTIONS:-0}" = 1 ] || return 1
  mc_attempt_has "pqunv $key $head" 2>/dev/null && return 1
  mc_attempt_has "pqunvok $key $head" 2>/dev/null && return 1
  mc_attempt_has "nhvunqueue $key $head" 2>/dev/null && return 1
  st=$(mc_vs_state_on "$slug" "$head" prequeue-verdict) || return 1
  if [ "$st" != absent ]; then
    mc_attempt_put "pqunvok $key $head"
    return 1
  fi
  if [ "$merges" != 1 ]; then
    if ! mc_attempt_has "pqunvwould $key $head" 2>/dev/null; then
      mc_attempt_put "pqunvwould $key $head"
      mc_log "$key WOULD unqueue ${head:0:8}: no prequeue-verdict (merges off)"
    fi
    return 1
  fi
  mc_use_token "$slug"  # the unqueue and the comment go out on the App token of this repo, like every conductor write
  # mc_label_remove (bin/lib/mc/classify.sh) is the armed lib's PR label writer;
  # a fragment never calls the issues API itself (BH-7919 ratchet). A label that
  # is already gone fails here too, and next tick's fresh label list no longer
  # holds it, so the early return above ends the retry.
  if ! mc_label_remove "$url" "$lbl"; then
    mc_log "$key PQ_UNVERDICTED unqueue of ${head:0:8} FAILED: $lbl could not be removed — tried again next tick: $url"
    return 1
  fi
  mc_attempt_put "pqunv $key $head"
  body="This head (\`${head:0:12}\`) has the \`$lbl\` label but no \`prequeue-verdict\` status, so the default merge queue does not take it. Missing step: the merge conductor's pre-queue gate. I took the label off. The conductor runs the gate and adds the label back when the gate passes. A path that adds the label itself must first publish \`prequeue-verdict\` = \`success\` on the head."
  if mc_issue_comment "$slug" "$num" "$body" >/dev/null 2>&1; then
    mc_log "PQ_UNVERDICTED $key $head label off, comment=posted"
  else
    mc_log "PQ_UNVERDICTED $key $head label off, comment=failed"
  fi
  return 0
}
