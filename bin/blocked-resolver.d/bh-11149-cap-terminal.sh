# shellcheck shell=bash
# bin/blocked-resolver.d/bh-11149-cap-terminal.sh — the review fix cap gets a
# terminal, every terminal or park on that path tells the PR once, and a
# queued re-plan that never builds alerts once (BH-11149). Sourced by the
# driver's blocked-resolver.d block; functions only, no exit.
#
# WHY. On 2026-11-30 project-6 #4031 logged "review re-plan not bought this
# tick" 211 times. The lead's BLOCK on the head, the finding that sent the
# ticket to the re-plan, made br_supersede_guard decline the close on every
# tick. No terminal came, the PR said nothing, and TK-3979's queued re-plan
# had no build for two days with no alert.
#
# Call sites (each `command -v` guarded):
#   br_supersede_guard   brct_cap_spent_on: a lead BLOCK on a head whose review
#                        fix rounds are spent does not keep the PR
#   bdm_skip             (bh-9029) the same answer clears a decline mark
#   brlad_review_replan  (bh-9437) brct_queued after an enqueue; brct_held on
#                        a tick that bought nothing
#   br_fix_adopt         brct_adopt_note: the round's verify reason, once
#   brvp_round_failed    (bh-11149-verify-prep) brct_round_comment
#   brnn_note            (bh-10248) one parked comment at the PARKED transition
#   br_from_rebuilds, br_opt_stale_rung   brct_nobuild
#
# Record fields: cap_hold_head, cap_hold_since (epoch), cap_terminal
# (replan-queued | abandoned), replan_nobuild_alerted (job id). A comment is
# deduped on the once-ledger (bin/lib/comment-mark.sh, key
# `brpath <slug>#<num> <event> <id>`), marked BEFORE the send.
#
# Knobs (catalog/lanes.d/blocked-resolver.knobs.d/):
#   BR_CAP_REPLAN_HOLD_SECS       3600   a held re-plan at the cap is abandoned
#                                        after this long (0 = on the first held tick)
#   BR_REPLAN_NOBUILD_ALERT_SECS  14400  a queued job with no build alerts after
#                                        this long (0 = off)
#   BR_PATH_PR_COMMENTS           1      0 = say WOULD, post nothing
# Tests: tests/br-cap-terminal.bh-11149-test.sh, tests/br-replan-nobuild.bh-11149-test.sh.

# brct_now — epoch seconds. BRCT_NOW is the tests' clock seam.
brct_now() { printf '%s' "${BRCT_NOW:-$(date -u +%s)}"; }

# brct_int <name> <value> <default> <max> — a whole number 0..max, else the default.
brct_int() {
  local v="$2"
  case "$v" in ''|*[!0-9]*) [ -n "$v" ] && say "knob $1='$v' is not a number — using the default $3 (BH-11149)"; printf '%s' "$3"; return 0 ;; esac
  v=$((10#$v)); [ "$v" -gt "$4" ] && v=$4
  printf '%s' "$v"
}

# brct_comment <url> <event> <id> <text> — one PR comment per (PR, event, id).
#   rc 0 posted, already posted, or knob off; rc 1 not posted (no marker).
brct_comment() {
  local url="${1:--}" ev="$2" id="$3" text="$4" slug num key file fid
  # BR_PATH_PR_COMMENTS: catalog/lanes.d/blocked-resolver.knobs.d/BR_PATH_PR_COMMENTS.json (fallback 1)
  if [ "$(brct_int BR_PATH_PR_COMMENTS "${BR_PATH_PR_COMMENTS:-1}" 1 1)" = 0 ] || [ "${OBSERVE:-0}" = 1 ]; then
    say "WOULD comment on $url ($ev $id) — BR_PATH_PR_COMMENTS=0 or observe mode"
    return 0
  fi
  slug=$(br_slug_of_url "$url") || return 1
  num=$(mc_num_of_url "$url"); [ -n "$num" ] || return 1
  key="brpath $slug#$num $ev $id"
  fid="${id//[^A-Za-z0-9._@~-]/_}"
  file="$ST/${slug//\//_}/$num.brpath-$ev-$fid"
  command -v cm_has >/dev/null 2>&1 && cm_has "$key" - "$file" && return 0
  # The mark first: a double comment is the worse failure (comment-mark rule).
  if ! { command -v cm_put >/dev/null 2>&1 && cm_put "$key" - "$file"; }; then
    say "$url: the $ev comment could not be marked as sent — not posted (BH-11149)"
    return 1
  fi
  br_pr_comment "$url" "<!-- harness-br-path: $ev $id -->"$'\n'"$text" \
    || say "$url: the $ev comment ($id) was refused by GitHub — marked, not retried (BH-11149)"
  return 0
}

# brct_cap_spent_on <p> <record-json> <reason> <head> — rc 0 when <head> took
#   a review fix round and the review fix rounds are spent.
brct_cap_spent_on() {
  local p="$1" st="$2" reason="$3" head n cap
  head=$(printf '%s' "${4:-}" | tr 'A-F' 'a-f')
  [ "$reason" = review-changes-requested ] && [ -n "$head" ] || return 1
  printf '%s' "$st" | jq -e --arg h "$head" '[(.review_fix_heads // [])[] | strings | ascii_downcase] | index($h) != null' >/dev/null 2>&1 || return 1
  n=$(br_num "$st" fixrounds); command -v brff_used >/dev/null 2>&1 && n=$(brff_used "$st" "$reason" "$n")   # BH-11152: this reason's family only
  cap=$(br_fix_cap "$st" "$reason" "$p" 2>/dev/null)
  case "$cap" in ''|*[!0-9]*) return 1 ;; esac
  [ "$n" -ge "$cap" ]
}

# brct_round_comment <p> <url> <head> <n> <cap> <why> — the round-failed comment.
brct_round_comment() {
  local p="$1" url="$2" head="${3:--}" n="${4:-?}" cap="${5:-?}" why="$6" h12 nxt
  h12="${head:0:12}"
  if [ "$n" -lt "$cap" ] 2>/dev/null; then nxt="another fix round can run on a later tick ($n of $cap used)"
  else nxt="the fix-round cap is reached ($n of $cap); the resolver takes its next rung and says so here"; fi
  brct_comment "$url" round-failed "$h12-r$n" "Fix round $n of $cap on $h12 did not push. The harness verify failed: $why.
Next: $nxt.
To re-open the round: push a commit to this branch."
}

# brct_adopt_note <p> <ck> <rkey> <reason> <url> <box> — br_fix_adopt's done
#   line, then the round-failed comment for a round that recorded a reason.
#   Always rc 0.
brct_adopt_note() {
  local p="$1" ck="$2" rkey="$3" reason="$4" url="$5" box="$6" st a act det head n cap
  st=$(br_load "$p" "$ck")
  IFS=$'\t' read -r act head det < <(printf '%s' "$st" | jq -r '(.attempts // [])[-1] // {} | [(.action // "-"), (.head // "-"), (.detail // "-")] | map(gsub("[\t\n]"; " ")) | @tsv' 2>/dev/null)
  say "$p/$rkey [$reason]: fix round ran on $box: ${det:--}"
  [ "$act" = fix-round ] || return 0
  case "$det" in *" · verify: "*) ;; *) return 0 ;; esac
  n=$(br_num "$st" fixrounds); command -v brff_used >/dev/null 2>&1 && n=$(brff_used "$st" "$reason" "$n"); cap=$(br_fix_cap "$st" "$reason" "$p" 2>/dev/null)   # BH-11152: this reason's family only
  brct_round_comment "$p" "$url" "$head" "$n" "$cap" "${det##* · verify: }"
  return 0
}

# brct_queued <p> <ck> <tkey> <url> <head> <job> <reason> [inflight] — the
#   re-plan-queued terminal: one comment with the job key, cap_terminal set.
brct_queued() {
  local p="$1" ck="$2" tkey="$3" url="$4" head="${5:-}" job="$6" reason="$7" how="${8:-}" st n cap vf h12 what
  st=$(br_load "$p" "$ck"); n=$(br_num "$st" fixrounds); command -v brff_used >/dev/null 2>&1 && n=$(brff_used "$st" "$reason" "$n"); cap=$(br_fix_cap "$st" "$reason" "$p" 2>/dev/null)
  vf=$(printf '%s' "$st" | jq -r '.verify_fail // "none recorded"' 2>/dev/null)
  h12="${head:0:12}"; [ -n "$h12" ] || h12="its last head"
  if [ "$how" = inflight ]; then
    what="A build of $tkey is already queued: job $job. The re-plan opens a new PR for $tkey."
  else
    what="We queued a re-plan of $tkey: job $job. The re-plan opens a new PR; this PR is closed."
  fi
  brct_comment "$url" replan-queued "$job" "The fix-round cap is reached ($n of $cap) on $h12. An ALWAYS-BLOCK finding still stands. Last verify: $vf.
$what
To stop the re-plan: put a HOLD on the ticket."
  br_set_field "$p" "$ck" cap_terminal replan-queued \
    || say "$p/$ck: cap_terminal could not be written (BH-11149)"
  return 0
}

# brct_hold_line <p> <rkey> <reason> — the last line this row said before the
#   re-plan was held (the hold's own reason), from the tail of $LOG.
brct_hold_line() {
  local pre="$1/$2 [$3]: "
  [ -r "${LOG:-}" ] || { printf 'the rebuild rung held it (no log line)'; return 0; }
  tail -n 400 "$LOG" 2>/dev/null | grep -F -- "$pre" | grep -v -e 're-plan not bought' -e 'BH-11149' | tail -1 \
    | sed -E "s/^.*\\[$3\\]: //" | cut -c1-200 | grep . || printf 'the rebuild rung held it (no log line)'
}

# brct_held <p> <rkey> <reason> <url> <rec> <tkey> <ck> <head> — a tick at
#   the review cap whose re-plan bought nothing. Always rc 0.
brct_held() {
  local p="$1" rkey="$2" reason="$3" url="$4" rec="$5" tkey="$6" ck="$7" head="${8:-}" st row enq job ep
  local h12 hh since now win hl ut left irc=1 live lrc
  h12="${head:0:12}"; [ -n "$h12" ] || h12=unknown
  st=$(br_load "$p" "$ck")
  if command -v br_rebuild_inflight >/dev/null 2>&1; then row=$(br_rebuild_inflight "$p" "$tkey" 2>/dev/null); irc=$?; fi
  # 1. A build of the key is queued or claimed: that IS the re-plan.
  if [ "$irc" = 0 ]; then
    enq=$(printf '%s' "$row" | cut -f2)
    job=$(br_job_for_enq "$st" "$enq" 2>/dev/null); [ -n "$job" ] || job="$tkey@$enq"
    brct_queued "$p" "$ck" "$tkey" "$url" "$head" "$job" "$reason" inflight
    [ -n "$enq" ] && [ "$enq" != - ] && ep=$(date -u -d "$enq" +%s 2>/dev/null) && brct_nobuild "$p" "$ck" "$tkey" "$ep" "$st"
    return 0
  fi
  # 2. Another open PR carries the key (BH-10730): its outcome decides.
  if command -v bopg_open_pr_gate >/dev/null 2>&1 && ! bopg_open_pr_gate "$p" "$rkey" "$reason" "$url" "$tkey"; then
    brct_comment "$url" parked-sibling "$h12" "The fix-round cap is reached on $h12 and an ALWAYS-BLOCK finding still stands. The re-plan is not queued: another open PR carries $tkey. This PR re-opens to the ladder when that PR merges or closes."
    return 0
  fi
  # 3. A HOLD on the ticket, or a read that failed closed: never abandoned.
  #    The queue read too: rc 2 (unreadable) or 3 (no reader, no key) is an
  #    unknown state, and br_rebuild_fresh holds on it without BR_HOLD_PARKED.
  if [ "${BR_HOLD_PARKED:-0}" = 1 ] || [ "$irc" = 2 ] || [ "$irc" = 3 ]; then
    [ "$irc" = 2 ] || [ "$irc" = 3 ] && say "$p/$rkey [$reason]: the review cap's re-plan is held and the build queue could not be read (rc $irc) — parked, never abandoned on an unknown state (BH-11149)"
    brct_comment "$url" parked-hold "$h12" "The fix-round cap is reached on $h12 and an ALWAYS-BLOCK finding still stands. The re-plan is not queued: the ticket is on HOLD, or a read failed. Remove the HOLD to re-open."
    return 0
  fi
  # 4. Any other hold: parked, then ABANDONED once it lasts the window.
  now=$(brct_now)
  # BR_CAP_REPLAN_HOLD_SECS: catalog/lanes.d/blocked-resolver.knobs.d/BR_CAP_REPLAN_HOLD_SECS.json (fallback 3600)
  win=$(brct_int BR_CAP_REPLAN_HOLD_SECS "${BR_CAP_REPLAN_HOLD_SECS:-3600}" 3600 604800)
  IFS=$'\t' read -r hh since < <(printf '%s' "$st" | jq -r '[(.cap_hold_head // ""), ((.cap_hold_since // "") | tostring)] | @tsv' 2>/dev/null)
  if [ "${hh:-}" != "$head" ] || ! [[ "${since:-}" =~ ^[0-9]+$ ]]; then
    since=$now
    # shellcheck disable=SC2016  # $h $s are jq variables
    br_json_edit "$p" "$ck" '.cap_hold_head = $h | .cap_hold_since = ($s | tonumber)' --arg h "$head" --arg s "$since" \
      || say "$p/$rkey [$reason]: cap_hold_since could not be written — the hold window restarts next tick (BH-11149)"
  fi
  hl=$(brct_hold_line "$p" "$rkey" "$reason")
  left=$(( since + win - now ))
  if [ "$left" -gt 0 ]; then
    ut=$(date -u -d "@$((since + win))" '+%Y-%m-%d %H:%MZ' 2>/dev/null)
    say "$p/$rkey [$reason]: the review cap's re-plan is held (${left}s of BR_CAP_REPLAN_HOLD_SECS=${win}s left): $hl (BH-11149)"
    brct_comment "$url" parked-held "$h12" "The fix-round cap is reached on $h12 and an ALWAYS-BLOCK finding still stands. The re-plan is held: $hl. If it is still held at $ut, the harness abandons this PR. To re-open the ladder: push a commit to this branch."
    return 0
  fi
  # The head this window was kept for must still be the PR's head: a person's
  # push re-opens the ladder, it is never abandoned on a stale head. (br_abandon's
  # br_head_gate refuses it too; this check does not depend on its rung fields.)
  live=$(br_pr_field "$url" '.head.sha' "pr head before the cap abandon" 2>/dev/null); lrc=$?
  live=$(printf '%s' "$live" | tr 'A-F' 'a-f')
  if [ "$lrc" != 0 ] || [ -z "$live" ] || [ "$live" != "$(printf '%s' "$head" | tr 'A-F' 'a-f')" ]; then
    say "$p/$rkey [$reason]: the review cap's hold window is over, but the PR head is '${live:0:12}' (rc $lrc), not the held ${h12} — not abandoned (BH-11149)"
    return 0
  fi
  if br_abandon "$p" "$ck" "$reason" "$url" "$rec" "the review fix cap was reached on $h12 and the re-plan was held for $((now - since))s ($hl); to re-open, queue a new build of $tkey" "$tkey" \
     && [ "$(br_load "$p" "$ck" | jq -r '.outcome // ""' 2>/dev/null)" = ABANDONED ]; then
    br_set_field "$p" "$ck" cap_terminal abandoned || say "$p/$ck: cap_terminal could not be written (BH-11149)"
  fi
  return 0
}

# brct_nobuild <p> <ck> <key> <since-epoch> [record-json] — one warn alert
#   when a queued rebuild/re-plan has no build after BR_REPLAN_NOBUILD_ALERT_SECS.
#   No read at all inside the window. Always rc 0.
brct_nobuild() {
  local p="$1" ck="$2" key="$3" since="$4" win now st job qst row qrc d dep what
  # BR_REPLAN_NOBUILD_ALERT_SECS: catalog/lanes.d/blocked-resolver.knobs.d/BR_REPLAN_NOBUILD_ALERT_SECS.json (fallback 14400)
  # No fork before the window check: discovery calls this for every waiting row.
  win="${BR_REPLAN_NOBUILD_ALERT_SECS:-14400}"
  [[ "$win" =~ ^[0-9]{1,6}$ ]] || win=$(brct_int BR_REPLAN_NOBUILD_ALERT_SECS "$win" 14400 604800)
  win=$((10#$win)); [ "$win" -gt 604800 ] && win=604800
  [ "$win" -gt 0 ] || return 0
  [[ "$since" =~ ^[0-9]+$ ]] || return 0
  now="${BRCT_NOW:-${EPOCHSECONDS:-}}"; [ -n "$now" ] || now=$(date -u +%s)
  [ $(( now - since )) -ge "$win" ] || return 0
  # Already alerted for this wait (the caller's record in hand): no fork.
  case "${5:-}" in *"\"replan_nobuild_at\":\"$since\""*) return 0 ;; esac
  [ "${OBSERVE:-0}" = 1 ] && { say "$p/$ck: WOULD check the queue for a build of $key (queued $(( (now - since) / 3600 ))h ago) — observe mode"; return 0; }
  st=$(br_load "$p" "$ck")
  job=$(printf '%s' "$st" | jq -r '(.wait_job // "") as $w | if $w != "" then $w else ((.rebuild_jobs // [])[-1].id // "") end' 2>/dev/null)
  [ -n "$job" ] || job=$(printf '%s' "$st" | jq -r '[(.attempts // [])[] | select(.action == "stale-replan" or .action == "review-replan") | .detail // ""] | last // ""' 2>/dev/null \
    | sed -nE 's/.*\(job ([^) ]+)\).*/\1/p')
  case "$job" in ''|already) job="$key@$since" ;; esac
  [ "$(printf '%s' "$st" | jq -r '.replan_nobuild_alerted // ""' 2>/dev/null)" = "$job" ] && return 0
  if br_pool_routed "$p"; then
    command -v queue_row >/dev/null 2>&1 || { say "$p/$ck: no queue reader on this box — the no-build check for job $job is skipped (BH-11149)"; return 0; }
    row=$(queue_row "$p" "$key" 2>/dev/null); qrc=$?
    case "$qrc" in
      0) qst=$(printf '%s' "$row" | cut -f1) ;;
      2) qst=none ;;
      *) say "$p/$ck: the pool queue could not be read — the no-build check for job $job is skipped this tick (BH-11149)"; return 0 ;;
    esac
    [ "$qst" = claimed ] && return 0
  else
    for d in "$H"/builds/pool-"$p"-"$key"-* "$H"/builds/fly-"$p"-"$key"-* "$H"/builds/"$p"-"$key"-*; do
      [ -d "$d" ] || continue
      dep=$(date -u -r "$d" +%s 2>/dev/null) || continue
      [ "$dep" -ge "$since" ] && return 0
    done
    qst="not pool-routed, no build dir since the job"
  fi
  # shellcheck disable=SC2016  # $j $s are jq variables
  br_json_edit "$p" "$ck" '.replan_nobuild_alerted = $j | .replan_nobuild_at = $s' --arg j "$job" --arg s "$since" \
    || { say "$p/$ck: replan_nobuild_alerted could not be written — no alert this tick (BH-11149)"; return 0; }
  # A done or failed row: a build ran and ended, but no successor PR or outcome
  # came of it (PLAN_BLOCKED, or a result br_from_rebuilds has not read yet).
  case "$qst" in
    done|failed) what="a build ran and ended (queue row: $qst) with no successor PR or outcome read yet. Check the build's result (PLAN_BLOCKED?) for $p." ;;
    *) what="no build has started (queue row: $qst). Check the pool queue (HANDOFF-WAIT) for $p." ;;
  esac
  "$H/bin/lane-alert.sh" --id "replan-nobuild:$p:$job" --severity warn blocked-resolver \
    "[$p] re-plan job $job of $key was queued $(( (now - since) / 3600 ))h ago and $what" \
    >/dev/null 2>&1 || say "$p/$ck: the no-build alert for job $job could not be sent (BH-11149)"
  return 0
}
