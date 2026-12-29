# shellcheck shell=bash
# bin/staff/mr-red.d/50-unstick.sh — Mr Red lever seam (unstick a green PR that
# waits with no code defect). bin/staff/mr-red.sh tick sources it. Items of
# class parked, unqueued (bin/staff/mr-red-collect.d/50-parks.sh) and
# ttl-green (55-ttl-green.sh).
# owner: BH-9532.3
#
# MATCH  class parked, unqueued or ttl-green; a repo in
#        staff.mr-red.unblock_repos (mru_repo_ok); a 40-hex head; target #<n>;
#        a 64-hex fingerprint. Then the gate (_mrs_gate), when this item's
#        next approach has no row yet. A reason that can end on the same head
#        (a pending or red check, a fix-round claim, no MERGE verdict, a
#        dequeue-watch requeue, a conductor hold) = an outcome row <appr>:declined
#        with the reason, and NO match: an observe row this tick, and the next
#        tick asks again. So a wait never uses up the approach.
# APPROACH  through mru_try (:t<n> after a failed try; <base>:spent past
#        staff.mr-red.unblock_tries, the act then writes declined tries-spent):
#   parked     unstick:<head12>
#   ttl-green  rerun:<head12>
#   unqueued   enqueue:<head12>; merge:<head12> only when the queue is broken:
#              an enqueue:<head12> row of this fingerprint is done with
#              evidence.enqueue_rc 3 (Mergify never answered) and is older than
#              staff.mr-red.queue_stale_min, AND the head has no Mergify check
#              run (app.slug mergify), or only Mergify runs that are not
#              completed and started before that window. A read that fails
#              keeps enqueue:<head12> (the tick replays it: no act).
# GATE (the match asks it, the act asks it again: no push, no merge, no
#   dispatch past it): GET repos/<slug>/pulls/<n>: open, live head = the item
#   head (else final: the act writes an outcome row declined head-moved, or
#   pr-closed / pr-merged); the head's check runs (pages up to gh_page_max)
#   green by mru_head_green (else wait head-not-green); mru_fix_round_held rc 0
#   or 2 = wait fix-round-claim (the resolver holds a claim: no push). Enqueue
#   and merge also: mru_verdict (a MERGE on the head), mru_dw_owned (no
#   dequeue-watch requeue on it) and mru_conductor_hold (no main-red freeze, no
#   open declared dependency, no conductor hold note on the head), else wait
#   <why> (wait conductor-hold {hold, why}). A read that fails = the act fails.
#   A wait that starts between the match and the act = rc 1 (the next try).
# ACT
#   unstick  mergeable_state behind = PUT repos/<slug>/pulls/<n>/update-branch
#            {expected_head_sha}; else the resolver release (plan A8): the
#            conductor's keyed re-check kw_conductor <slug> <n> "mr-red unstick"
#            (bin/lib/keyed-wake.sh). Evidence {unstick: update-branch |
#            conductor-wake}. A wake that did not launch = rc 1.
#   enqueue  mc_enqueue <url> <head> in a subshell that loads the conductor
#            lib. Evidence {enqueue_rc, enqueue_out}; rc 0/2/3 = 0, else 1.
#   merge    authority.merge on = PUT
#            repos/<slug>/pulls/<n>/merge {sha: head, merge_method}, then a
#            re-read must show it merged (evidence {merged: true}); off (the
#            seed) = an outcome row <appr>:dry, dry_run=1, state done, with the
#            exact command; no merge call.
#   rerun    plan A9: GET repos/<slug>/commits/main; the prequeue-gate.yml
#            dispatch runs (per_page 30): a run titled `prequeue pr=<n>
#            head=<head> main=<main>` = evidence {already_run: <id>}, no
#            dispatch; else POST .../prequeue-gate.yml/dispatches {ref: main,
#            inputs: {pr, head, main}} (the title the conductor reads back,
#            BH-8152).
# Every write is followed by its proof (the REST 2xx, the conductor rc, the
# merged re-read), and the evidence PATCH lands before the act returns.
# Knobs: staff.mr-red.queue_stale_min (30), .gh_page_max (10),
# .unblock_tries (3), .unblock_repos, .authority.merge (off).

# shellcheck source=bin/lib/gh-rest.sh
. "${H:-}/bin/lib/gh-rest.sh" 2>/dev/null || . "${LIBD:-}/lib/gh-rest.sh" 2>/dev/null
# shellcheck source=bin/lib/mr-red-unblock.sh
. "${H:-}/bin/lib/mr-red-unblock.sh" 2>/dev/null || . "${LIBD:-}/lib/mr-red-unblock.sh" 2>/dev/null

_mrs_log() { if declare -F log >/dev/null; then log "unstick: $*"; fi; }
_mrs_now() {
  if [ "${HARNESS_TEST_SANDBOX:-}" = 1 ] && [[ ${MRR_NOW:-} =~ ^[0-9]+$ ]]; then printf '%s\n' "$MRR_NOW"; else date -u +%s; fi
}
# The conductor's own merge method (mc_merge --squash, bin/lib/mc/queue.sh).
_MRS_MERGE_METHOD=squash

# ── match ────────────────────────────────────────────────────────────────────
mrr_unstick_match() {
  local it="${1:-}" c
  c=$(jq -r '.class // ""' <<<"$it" 2>/dev/null)
  case "$c" in parked|unqueued|ttl-green) ;; *) return 1 ;; esac
  declare -F mru_repo_ok >/dev/null || return 1
  mru_repo_ok "$(jq -r '.repo // ""' <<<"$it")" || return 1
  [[ $(jq -r '.head // ""' <<<"$it") =~ ^[0-9a-f]{40}$ ]] || return 1
  [[ $(jq -r '.target // ""' <<<"$it") =~ ^#[0-9]+$ ]] || return 1
  [[ $(jq -r '.fingerprint // ""' <<<"$it") =~ ^[0-9a-f]{64}$ ]] || return 1
  _mrs_ready "$it"
}

# _mrs_ready <it> — rc 1 while the item waits: its next approach has no row and
# the gate holds it. rc 0 = act (or replay), a failed read included.
_mrs_ready() {
  local it="$1" fp appr rows W rc ev
  fp=$(jq -r .fingerprint <<<"$it"); _MRS_FP=""; _MRS_APPR=""
  declare -F gh_rest >/dev/null || return 0
  appr=$(_mrs_next "$it") || return 0
  _MRS_FP=$fp; _MRS_APPR=$appr
  [[ $appr == *:spent ]] && return 0
  rows=$(mrr_actions_get "fingerprint=$fp&lever=unstick&limit=100") || return 0
  jq -e --arg a "$appr" '.actions | any(.approach == $a)' <<<"$rows" >/dev/null 2>&1 && return 0
  W=$(mktemp -d "${TMPDIR:-/tmp}/mrr-unstick.XXXXXX") || return 0
  rc=0; _mrs_gate "$it" "$appr" "$W" < /dev/null || rc=$?
  rm -rf "$W"
  [ "$rc" = 1 ] || return 0
  # One write per reason, not one per tick.
  ev=$(jq -nc --arg r "$_MRS_WHY" --argjson x "$_MRS_X" '{reason: $r, wait: true} + $x') || return 1
  jq -e --arg a "$appr:declined" --arg r "$_MRS_WHY" '.actions | any(.approach == $a and .evidence.reason == $r)' <<<"$rows" >/dev/null 2>&1 \
    || mru_outcome "$it" unstick "$appr:declined" declined 0 "$ev" >/dev/null \
    || _mrs_log "the wait $_MRS_WHY of $(jq -r .target <<<"$it") was not recorded"
  _mrs_log "$(jq -r '"\(.repo)\(.target)"' <<<"$it") waits: $_MRS_WHY; asked again next tick"
  return 1
}

# _mrs_runs <slug> <head> <out> — the head's check runs, page 1.. until a page
# holds under 100 runs, at most gh_page_max pages, one answer a line in <out>.
_mrs_runs() {
  local slug="$1" hd="$2" out="$3" max p=1 rc n
  max=$(staff_knob mr-red gh_page_max 10)   # fallback 10; row staff.mr-red.gh_page_max
  : > "$out"
  while [ "$p" -le "$max" ]; do
    rc=0; GH_REASON=record-miss:mr-red-check-runs gh_rest GET "repos/$slug/commits/$hd/check-runs?filter=latest&per_page=100&page=$p" < /dev/null > "$out.p" || rc=$?
    [ "$rc" = 0 ] || return "$rc"
    n=$(jq -r 'if (.check_runs | type) == "array" then (.check_runs | length) else error("shape") end' "$out.p" 2>/dev/null) || return 1
    jq -c . "$out.p" >> "$out"
    [ "$n" -lt 100 ] && return 0
    p=$((p + 1))
  done
  return 0
}

# _mrs_queue_broken <it> <h12> — rc 0 when the item's enqueue went unanswered
# past queue_stale_min and the head shows no live Mergify run; rc 1 otherwise
# (or when a read fails).
_mrs_queue_broken() {
  local it="$1" h12="$2" fp slug hd stale now rows W rc
  declare -F gh_rest >/dev/null || return 1
  fp=$(jq -r .fingerprint <<<"$it"); slug=$(jq -r .repo <<<"$it"); hd=$(jq -r .head <<<"$it")
  stale=$(staff_knob mr-red queue_stale_min 30)   # fallback 30; row staff.mr-red.queue_stale_min
  [[ $stale =~ ^[0-9]+$ ]] || stale=30            # fallback 30; row staff.mr-red.queue_stale_min
  now=$(_mrs_now)
  rows=$(mrr_actions_get "fingerprint=$fp&lever=unstick&limit=20") || return 1
  jq -e --arg b "enqueue:$h12" --argjson now "$now" --argjson s "$stale" '
    (.actions | type) == "array" and (.actions | any(
      (.approach == $b or (.approach | startswith($b + ":t")))
      and .state == "done" and ((.evidence.enqueue_rc // -1) == 3)
      and ($now - ((.created_at // "") | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601? // $now)) >= ($s * 60)))' \
    <<<"$rows" >/dev/null 2>&1 || return 1
  W=$(mktemp -d "${TMPDIR:-/tmp}/mrr-unstick.XXXXXX") || return 1
  rc=0; _mrs_runs "$slug" "$hd" "$W/runs" || rc=$?
  if [ "$rc" = 0 ]; then
    jq -s -e --argjson now "$now" --argjson s "$stale" '
      [.[].check_runs[] | select((.app.slug // "") == "mergify")]
      | all(.status != "completed"
            and ($now - ((.started_at // "") | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601? // $now)) >= ($s * 60))' \
      "$W/runs" >/dev/null 2>&1 || rc=1
  fi
  rm -rf "$W"
  [ "$rc" = 0 ]
}

# ── approach ─────────────────────────────────────────────────────────────────
# The match's own answer for this item (the approach runs right after it).
_MRS_FP=""; _MRS_APPR=""
mrr_unstick_approach() {
  if [ -n "$_MRS_FP" ] && [ "$_MRS_FP" = "$(jq -r '.fingerprint // ""' <<<"${1:-}")" ]; then printf '%s\n' "$_MRS_APPR"; return 0; fi
  _mrs_next "${1:-}"
}

_mrs_next() {
  local it="${1:-}" h12 base a
  h12=$(jq -r '.head[0:12]' <<<"$it")
  case "$(jq -r '.class // ""' <<<"$it")" in
    parked) base="unstick:$h12" ;;
    ttl-green) base="rerun:$h12" ;;
    unqueued) base="enqueue:$h12"; _mrs_queue_broken "$it" "$h12" && base="merge:$h12" ;;
    *) return 1 ;;
  esac
  a=$(mru_try "$(jq -r .fingerprint <<<"$it")" unstick "$base") || return 1
  [ "$a" = spent ] && a="$base:spent"
  printf '%s\n' "$a"
}

# ── act ──────────────────────────────────────────────────────────────────────
mrr_unstick_act() {
  local it="${1:-}" act="${2:-}" appr W rc
  appr=$(jq -r '.approach // ""' <<<"$act")
  case "$appr" in
    *:spent)
      mru_outcome "$it" unstick "${appr%:spent}:declined" declined 0 '{"reason":"tries-spent"}' >/dev/null || return 1
      return 0 ;;
    unstick:*|enqueue:*|merge:*|rerun:*) ;;
    *) return 1 ;;
  esac
  if ! declare -F gh_rest >/dev/null; then
    mru_outcome "$it" unstick "$appr:nc" not-configured 0 '{"reason":"no-gh-rest"}' >/dev/null || return 1
    return 0
  fi
  W=$(mktemp -d "${TMPDIR:-/tmp}/mrr-unstick.XXXXXX") || return 1
  _mrs_act "$it" "$act" "$appr" "$W"; rc=$?
  rm -rf "$W"
  return "$rc"
}

# _mrs_decline <it> <appr> <reason> [extra-json] — an outcome row declined <reason>, rc 0.
_mrs_decline() {
  local ev
  ev=$(jq -nc --arg r "$3" --argjson x "${4:-"{}"}" '{reason: $r} + $x') || return 1
  mru_outcome "$1" unstick "$2:declined" declined 0 "$ev" >/dev/null || return 1
  return 0
}

# _mrs_gate <it> <appr> <W> — rc 0 clear; 1 wait (the reason can end on this
# head); 2 final (this head never acts); 3 a read failed. Sets _MRS_WHY and
# _MRS_X (extra evidence); leaves the PR in <W>/pr.json.
_MRS_WHY=""; _MRS_X='{}'
_mrs_gate() {
  local it="$1" appr="$2" W="$3" slug n hd project rc st live url w
  _MRS_WHY=""; _MRS_X='{}'
  slug=$(jq -r .repo <<<"$it"); n=$(jq -r '.target | ltrimstr("#")' <<<"$it"); hd=$(jq -r .head <<<"$it")
  project=$(jq -r '.project // ""' <<<"$it")
  rc=0; GH_REASON=record-miss:mr-red-live-head gh_rest GET "repos/$slug/pulls/$n" < /dev/null > "$W/pr.json" || rc=$?
  [ "$rc" = 0 ] || { _mrs_log "PR $slug#$n did not read (rc=$rc)"; return 3; }
  st=$(jq -r 'if .merged_at != null then "merged" else (.state // "") end' "$W/pr.json" 2>/dev/null)
  live=$(jq -r '.head.sha // ""' "$W/pr.json" 2>/dev/null)
  url=$(jq -r '.html_url // ""' "$W/pr.json" 2>/dev/null); [ -n "$url" ] || url="https://github.com/$slug/pull/$n"
  case "$st" in open) ;; merged|closed) _MRS_WHY="pr-$st"; return 2 ;; *) return 3 ;; esac
  if [ "$live" != "$hd" ]; then _MRS_WHY=head-moved; _MRS_X=$(jq -nc --arg h "$live" '{live_head: $h}'); return 2; fi
  rc=0; _mrs_runs "$slug" "$hd" "$W/runs" || rc=$?
  [ "$rc" = 0 ] || { _mrs_log "check runs of $slug#$n did not read (rc=$rc)"; return 3; }
  rc=0; mru_head_green "$W/runs" || rc=$?
  if [ "$rc" != 0 ]; then _MRS_WHY=head-not-green; _MRS_X="{\"green_rc\":$rc}"; return 1; fi
  rc=0; mru_fix_round_held "$project" "$slug" "$n" || rc=$?
  if [ "$rc" != 1 ]; then _MRS_WHY=fix-round-claim; _MRS_X="{\"held_rc\":$rc}"; return 1; fi
  case "$appr" in enqueue:*|merge:*) ;; *) return 0 ;; esac
  rc=0; w=$(mru_verdict "$slug" "$n" "$hd") || rc=$?
  case "$rc" in 0) ;; 1) _MRS_WHY=$w; return 1 ;; *) return 3 ;; esac
  rc=0; mru_dw_owned "$slug" "$n" "$hd" || rc=$?
  case "$rc" in 1) ;; 0) _MRS_WHY=owned-by-dequeue-watch; return 1 ;; *) return 3 ;; esac
  rc=0; w=$(mru_conductor_hold "$project" "$slug" "$n" "$url" "$hd") || rc=$?
  case "$rc" in
    1) return 0 ;;
    0) _MRS_WHY=conductor-hold; _MRS_X=$(jq -nc --arg h "${w%%$'\t'*}" --arg y "${w#*$'\t'}" '{hold: $h, why: $y}'); return 1 ;;
    *) _mrs_log "the conductor holds of $slug#$n did not read (rc=$rc): ${w:0:200}"; return 3 ;;
  esac
}

_mrs_act() {
  local it="$1" act="$2" appr="$3" W="$4" slug n hd key rc ms url out
  slug=$(jq -r .repo <<<"$it"); n=$(jq -r '.target | ltrimstr("#")' <<<"$it"); hd=$(jq -r .head <<<"$it")
  key=$(jq -r '.action_key // ""' <<<"$act")
  rc=0; _mrs_gate "$it" "$appr" "$W" < /dev/null || rc=$?
  case "$rc" in
    0) ;;
    2) _mrs_decline "$it" "$appr" "$_MRS_WHY" "$_MRS_X"; return $? ;;
    1) mrr_action_patch "$key" "$(jq -nc --arg r "$_MRS_WHY" --argjson x "$_MRS_X" '{evidence_json: ({wait: $r} + $x)}')" >/dev/null; return 1 ;;
    *) return 1 ;;
  esac
  ms=$(jq -r '.mergeable_state // ""' "$W/pr.json" 2>/dev/null)
  url=$(jq -r '.html_url // ""' "$W/pr.json" 2>/dev/null); [ -n "$url" ] || url="https://github.com/$slug/pull/$n"

  case "$appr" in
    unstick:*)
      if [ "$ms" = behind ]; then
        jq -nc --arg h "$hd" '{expected_head_sha: $h}' > "$W/ub.json"
        rc=0; gh_rest PUT "repos/$slug/pulls/$n/update-branch" --input "$W/ub.json" < /dev/null > "$W/ub.out" || rc=$?
        [ "$rc" = 0 ] || { mrr_action_patch "$key" "$(jq -nc --arg s "${GH_REST_STATUS:-000}" '{evidence_json: {unstick: "update-branch", status: $s}}')" >/dev/null; return 1; }
        mrr_action_patch "$key" "$(jq -nc --arg s "${GH_REST_STATUS:-}" '{evidence_json: {unstick: "update-branch", status: $s}}')" >/dev/null || return 1
        return 0
      fi
      rc=0
      (
        # shellcheck source=bin/lib/keyed-wake.sh
        declare -F kw_conductor >/dev/null || . "${HARNESS:-${H:-}}/bin/lib/keyed-wake.sh" >/dev/null 2>&1
        declare -F kw_conductor >/dev/null || exit 2
        kw_conductor "$slug" "$n" "mr-red unstick"
      ) || rc=$?
      mrr_action_patch "$key" "$(jq -nc --argjson r "$rc" --arg m "$ms" '{evidence_json: {unstick: "conductor-wake", wake_rc: $r, mergeable_state: $m}}')" >/dev/null || return 1
      [ "$rc" = 0 ] || return 1
      return 0 ;;

    enqueue:*|merge:*)
      if [ "${appr%%:*}" = enqueue ]; then
        rc=0
        out=$(
          # shellcheck source=bin/lib/merge-conductor-lib.sh
          . "${HARNESS:-${H:-}}/bin/lib/merge-conductor-lib.sh" >/dev/null 2>&1
          declare -F mc_enqueue >/dev/null || { echo "not-configured (mc_enqueue)"; exit 1; }
          mc_enqueue "$url" "$hd" 2>/dev/null
        ) || rc=$?
        mrr_action_patch "$key" "$(jq -nc --argjson r "$rc" --arg o "${out:0:200}" '{evidence_json: {enqueue_rc: $r, enqueue_out: $o}}')" >/dev/null || return 1
        case "$rc" in 0|2|3|4) return 0 ;; *) return 1 ;; esac
      fi
      _mrs_merge "$it" "$appr" "$W" "$slug" "$n" "$hd" "$key"; return $? ;;

    rerun:*)
      _mrs_rerun "$slug" "$n" "$hd" "$key" "$W"; return $? ;;
  esac
  return 1
}

_mrs_merge() {
  local it="$1" appr="$2" W="$3" slug="$4" n="$5" hd="$6" key="$7" cmd rc
  cmd="gh api -X PUT repos/$slug/pulls/$n/merge -f sha=$hd -f merge_method=$_MRS_MERGE_METHOD"
  if [ "$(mrr_setting authority.merge off)" != on ]; then   # row staff.mr-red.authority.merge; fallback off
    mru_outcome "$it" unstick "$appr:dry" done 1 "$(jq -nc --arg c "$cmd" '{reason: "authority-merge-off", command: $c}')" >/dev/null || return 1
    return 0
  fi
  jq -nc --arg h "$hd" --arg m "$_MRS_MERGE_METHOD" '{sha: $h, merge_method: $m}' > "$W/merge.json"
  rc=0; gh_rest PUT "repos/$slug/pulls/$n/merge" --input "$W/merge.json" < /dev/null > "$W/merge.out" || rc=$?
  if [ "$rc" != 0 ]; then
    mrr_action_patch "$key" "$(jq -nc --arg c "$cmd" --arg s "${GH_REST_STATUS:-000}" '{evidence_json: {command: $c, merge_status: $s, merged: false}}')" >/dev/null
    return 1
  fi
  rc=0; GH_REASON=write-readback gh_rest GET "repos/$slug/pulls/$n" < /dev/null > "$W/pr2.json" || rc=$?
  if [ "$rc" != 0 ] || ! jq -e '.merged_at != null' "$W/pr2.json" >/dev/null 2>&1; then
    mrr_action_patch "$key" "$(jq -nc --arg c "$cmd" '{evidence_json: {command: $c, merged: false, why: "re-read not merged"}}')" >/dev/null
    return 1
  fi
  mrr_action_patch "$key" "$(jq -nc --arg c "$cmd" --arg h "$hd" '{evidence_json: {command: $c, sha: $h, merged: true}}')" >/dev/null || return 1
  return 0
}

_mrs_rerun() {
  local slug="$1" n="$2" hd="$3" key="$4" W="$5" main title rc id wf=prequeue-gate.yml
  rc=0; GH_REASON=record-miss:mr-red-main-head gh_rest GET "repos/$slug/commits/main" < /dev/null > "$W/main.json" || rc=$?
  [ "$rc" = 0 ] || { _mrs_log "main of $slug did not read (rc=$rc)"; return 1; }
  main=$(jq -r '.sha // ""' "$W/main.json" 2>/dev/null)
  [[ $main =~ ^[0-9a-f]{40}$ ]] || return 1
  title="prequeue pr=$n head=$hd main=$main"
  rc=0; GH_REASON=record-miss:mr-red-gate-runs gh_rest GET "repos/$slug/actions/workflows/$wf/runs?event=workflow_dispatch&per_page=30" < /dev/null > "$W/runs.json" || rc=$?
  [ "$rc" = 0 ] || { _mrs_log "the $wf runs of $slug did not read (rc=$rc)"; return 1; }
  jq -e '(.workflow_runs | type) == "array"' "$W/runs.json" >/dev/null 2>&1 || return 1
  id=$(jq -r --arg t "$title" '[.workflow_runs[] | select((.display_title // .name // "") == $t) | .id] | first // ""' "$W/runs.json")
  if [ -n "$id" ]; then
    mrr_action_patch "$key" "$(jq -nc --arg t "$title" --arg i "$id" '{evidence_json: {title: $t, already_run: ($i | tonumber? // $i)}}')" >/dev/null || return 1
    return 0
  fi
  jq -nc --arg n "$n" --arg h "$hd" --arg m "$main" '{ref: "main", inputs: {pr: $n, head: $h, main: $m}}' > "$W/dispatch.json"
  rc=0; gh_rest POST "repos/$slug/actions/workflows/$wf/dispatches" --input "$W/dispatch.json" < /dev/null > "$W/dispatch.out" || rc=$?
  if [ "$rc" != 0 ]; then
    mrr_action_patch "$key" "$(jq -nc --arg t "$title" --arg s "${GH_REST_STATUS:-000}" '{evidence_json: {title: $t, dispatch_status: $s}}')" >/dev/null
    return 1
  fi
  mrr_action_patch "$key" "$(jq -nc --arg t "$title" --arg m "$main" '{evidence_json: {title: $t, main: $m, dispatched: true}}')" >/dev/null || return 1
  return 0
}
