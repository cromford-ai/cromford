# shellcheck shell=bash
# bin/staff/mr-red.d/40-freeze.sh — Mr Red lever seam (the main-red freeze).
# bin/staff/mr-red.sh tick sources it. Items of class main-red and
# freeze-relabel (bin/staff/mr-red-collect.d/40-main-red.sh).
# owner: BH-9532.3
#
# MATCH  class main-red or freeze-relabel, a repo in staff.mr-red.unblock_repos
#        (mru_repo_ok), a 40-hex head, a 64-hex fingerprint. main-red: the
#        episode's hotfix issue reads (found or not). freeze-relabel: the repo
#        has no live freeze (mru_frozen). Else no match: an observe row this
#        tick, and the next tick asks again.
# APPROACH  lift:<red12> (main-red) or relabel:<red12> (freeze-relabel),
#        lift:<red12>:issue when a lift:<red12> try declined before the hotfix
#        issue was filed (evidence no_issue) and the issue is there now;
#        lift:<red12>[:issue]:r<k> when the codefix row of this red ended for a
#        transient reason and mrr_next_try allows retry k: a new tick row, so the
#        hand-off runs again. All of them go
#        through mru_try: :t<n> after a failed try; <base>:spent past
#        staff.mr-red.unblock_tries (the act then writes declined tries-spent).
# ACT, class main-red (the lift):
#   1  the episode's hotfix issue (read by the match): GET repos/<slug>/issues?labels=hotfix&
#      state=all&since=<since>, pages up to gh_page_max, body marker
#      `<!-- main-red-breaker: <slug>@<since> -->` (bin/main-red-breaker.sh).
#      The last green sha is the `last green \`<sha>\`` of its body.
#   2  green known: GET repos/<slug>/compare/<green>...<red>, mru_real_merges.
#      Real merges = an outcome row `declined {reason: real-merge, merges,
#      green, red}`; then the hand-off (_mrf_handoff, when a codefix lever
#      defines mrr_codefix_main_red): one codefix row (target main, target_kind
#      main, this item's fingerprint), then mrf_dispatch codefix with kind
#      fix-main-red, rc 3. That row owns the work: the spend claim, the kept fix,
#      the retries, the stale sweep and the queue in the row all key on it. No
#      codefix lever = an outcome row `not-configured {reason:
#      no-codefix-lever}`, rc 0. No real merge = rule (a).
#   3  green unknown or the compare undecided (truncated): rule (b): the red
#      run's failed job logs (at most gh_page_max jobs), mru_log_failing_tests,
#      and the culprit rows of the repo (verdict culprit or mixed, inside
#      lookback_h). Every test in a row's failing_suites, and 1+ tests = rule
#      (b); else an outcome row `declined {reason: unmapped-test |
#      no-failing-tests, tests}`, rc 0.
#   4  POST /api/main-red/clear {name, sha: red, actor: mr-red, reason}, then
#      GET /api/main-red: the name gone = PATCH the tick row's evidence {rule,
#      name, sha, green, cleared_at, verified: true}, rc 0. 409 `not red` =
#      evidence {already_clear: true}, rc 0. 409 `moved to a new sha`, still
#      listed, or a failed read or write = rc 1 (the next tick takes :t<n>).
# ACT, class freeze-relabel (plan A7): the breaker's ledger row
#   main_red_breaker <slug> `resumed` = evidence {resumed_by: breaker}, rc 0.
#   Else each open PR (GET repos/<slug>/pulls?state=open, pages up to
#   gh_page_max) with the pause label (MAIN_RED_BREAKER_PAUSE_LABEL, default
#   merge-queue-paused, the breaker's own knob), plus each PR an earlier failed
#   try left with retry: true: mru_frozen again (a new live freeze stops the
#   pass, rc 1), DELETE the label (404 = gone), then mru_requeue (head-bound
#   verdict, dequeue-watch, conductor mark and holds). Evidence {relabel: [{pr,
#   head, label, requeue, retry}]}, written before the first DELETE (all
#   pending) and after the pass; rc 1 when any PR has retry: true.
# Every write is followed by its proof read, and the evidence PATCH lands
# before the act returns (the tick's final PATCH merges into it).
# Knobs: staff.mr-red.gh_page_max (10), .lookback_h (24), .unblock_tries (3),
# .unblock_repos; MAIN_RED_BREAKER_PAUSE_LABEL (the breaker's row).

# shellcheck source=bin/lib/gh-rest.sh
. "${H:-}/bin/lib/gh-rest.sh" 2>/dev/null || . "${LIBD:-}/lib/gh-rest.sh" 2>/dev/null
# The pause label goes off through the tracker seam (BH-7919): trk_gh_label_remove.
# shellcheck source=bin/lib/tracker.sh
. "${H:-}/bin/lib/tracker.sh" 2>/dev/null || . "${LIBD:-}/lib/tracker.sh" 2>/dev/null
# shellcheck source=bin/lib/tracker/github-issues.sh
. "${H:-}/bin/lib/tracker/github-issues.sh" 2>/dev/null || . "${LIBD:-}/lib/tracker/github-issues.sh" 2>/dev/null
# shellcheck source=bin/lib/mr-red-unblock.sh
. "${H:-}/bin/lib/mr-red-unblock.sh" 2>/dev/null || . "${LIBD:-}/lib/mr-red-unblock.sh" 2>/dev/null

_mrf_log() { if declare -F log >/dev/null; then log "freeze: $*"; fi; }
_mrf_now() {
  if [ "${HARNESS_TEST_SANDBOX:-}" = 1 ] && [[ ${MRR_NOW:-} =~ ^[0-9]+$ ]]; then printf '%s\n' "$MRR_NOW"; else date -u +%s; fi
}

# ── match ────────────────────────────────────────────────────────────────────
mrr_freeze_match() {
  local it="${1:-}" c
  c=$(jq -r '.class // ""' <<<"$it" 2>/dev/null)
  case "$c" in main-red|freeze-relabel) ;; *) return 1 ;; esac
  declare -F mru_repo_ok >/dev/null || return 1
  mru_repo_ok "$(jq -r '.repo // ""' <<<"$it")" || return 1
  [[ $(jq -r '.head // ""' <<<"$it") =~ ^[0-9a-f]{40}$ ]] || return 1
  [[ $(jq -r '.fingerprint // ""' <<<"$it") =~ ^[0-9a-f]{64}$ ]] || return 1
  local slug rc=0; slug=$(jq -r .repo <<<"$it")
  if [ "$c" = main-red ]; then _mrf_issue "$it"; return $?; fi
  mru_frozen "$slug" || rc=$?
  [ "$rc" = 1 ] && return 0
  _mrf_log "relabel of $slug waits: a live freeze, or its read failed (rc=$rc); asked again next tick"
  return 1
}

# _mrf_issue <it> — the episode's hotfix issue in _MRF_ISSUE (JSON, or empty
# when none is filed yet). rc 1 = the list did not read.
_MRF_ISSUE=""
_mrf_issue() {
  local slug since W rc=0
  _MRF_ISSUE=""
  slug=$(jq -r .repo <<<"$1"); since=$(jq -r '.since // ""' <<<"$1")
  [ -n "$since" ] && declare -F gh_rest >/dev/null || return 0
  W=$(mktemp -d "${TMPDIR:-/tmp}/mrr-freeze.XXXXXX") || return 1
  _mrf_pages "repos/$slug/issues?labels=hotfix&state=all&since=$since" "$W/issues" || rc=$?
  [ "$rc" = 0 ] && _MRF_ISSUE=$(jq -c --arg m "<!-- main-red-breaker: $slug@$since -->" '.[] | select((.body // "") | contains($m)) | {number, body}' "$W/issues" | head -1)
  rm -rf "$W"
  [ "$rc" = 0 ] || { _mrf_log "hotfix issues of $slug did not read (rc=$rc); asked again next tick"; return 1; }
}

# ── approach ─────────────────────────────────────────────────────────────────
mrr_freeze_approach() {
  local it="${1:-}" base a rows next
  case "$(jq -r '.class // ""' <<<"$it")" in
    main-red)
      base="lift:$(jq -r '.head[0:12]' <<<"$it")"
      if [ -n "$_MRF_ISSUE" ]; then
        rows=$(mrr_actions_get "fingerprint=$(jq -r .fingerprint <<<"$it")&lever=freeze&limit=100") || return 1
        jq -e --arg b "$base" '.actions | any((.approach == $b or (.approach | startswith($b + ":t"))) and .evidence.no_issue == true)' \
          <<<"$rows" >/dev/null 2>&1 && base="$base:issue"
      fi
      # The code fix of this red may be tried again: a new row, so the act runs.
      next=$(mrr_next_try "$(_mrf_main_item "$it")" codefix codefix)
      [[ $next =~ ^codefix(:r[0-9]+)$ ]] && base="$base${BASH_REMATCH[1]}" ;;
    freeze-relabel) base="relabel:$(jq -r '.head[0:12]' <<<"$it")" ;;
    *) return 1 ;;
  esac
  a=$(mru_try "$(jq -r .fingerprint <<<"$it")" freeze "$base") || return 1
  [ "$a" = spent ] && a="$base:spent"
  printf '%s\n' "$a"
}

# ── act ──────────────────────────────────────────────────────────────────────
mrr_freeze_act() {
  local it="${1:-}" act="${2:-}" appr W rc
  appr=$(jq -r '.approach // ""' <<<"$act")
  case "$appr" in
    *:spent)
      mru_outcome "$it" freeze "${appr%:spent}:declined" declined 0 '{"reason":"tries-spent"}' >/dev/null || return 1
      return 0 ;;
    lift:*|relabel:*) ;;
    *) return 1 ;;
  esac
  if ! declare -F gh_rest >/dev/null; then
    mru_outcome "$it" freeze "$appr:nc" not-configured 0 '{"reason":"no-gh-rest"}' >/dev/null || return 1
    return 0
  fi
  W=$(mktemp -d "${TMPDIR:-/tmp}/mrr-freeze.XXXXXX") || return 1
  case "$appr" in
    lift:*) _mrf_lift "$it" "$act" "$W"; rc=$? ;;
    *) _mrf_relabel "$it" "$act" "$W"; rc=$? ;;
  esac
  rm -rf "$W"
  return "$rc"
}

# _mrf_pages <path-with-?> <out> — GET page 1.. of a list until a page holds
# under 100 entries, at most gh_page_max pages; the pages are appended to
# <out>, one JSON array a line. rc 0, or the gh_rest rc of a failed page.
_mrf_pages() {
  local path="$1" out="$2" max p=1 rc n
  max=$(staff_knob mr-red gh_page_max 10)   # fallback 10; row staff.mr-red.gh_page_max
  : > "$out"
  while [ "$p" -le "$max" ]; do
    rc=0; GH_REASON=record-miss:mr-red-list gh_rest GET "${path}&per_page=100&page=$p" < /dev/null > "$out.p" || rc=$?
    [ "$rc" = 0 ] || return "$rc"
    n=$(jq -r 'if type == "array" then length else error("shape") end' "$out.p" 2>/dev/null) || return 1
    jq -c . "$out.p" >> "$out"
    [ "$n" -lt 100 ] && return 0
    p=$((p + 1))
  done
  return 0
}

# _mrf_tests <slug> <run_url> <W> — the failing tests of the red run's failed
# jobs, one a line. rc 1 = a read failed.
_mrf_tests() {
  local slug="$1" run="$2" W="$3" id max jid
  [[ $run =~ /actions/runs/([0-9]+) ]] || return 1
  id=${BASH_REMATCH[1]}
  max=$(staff_knob mr-red gh_page_max 10)   # fallback 10; row staff.mr-red.gh_page_max: the job logs read
  GH_REASON=record-miss:mr-red-run-jobs gh_rest GET "repos/$slug/actions/runs/$id/jobs?filter=latest&per_page=100" < /dev/null > "$W/jobs.json" || return 1
  jq -e '.jobs | type == "array"' "$W/jobs.json" >/dev/null 2>&1 || return 1
  mkdir -p "$W/logs"
  for jid in $(jq -r --argjson m "$max" '[.jobs[] | select(.conclusion == "failure") | .id][:$m][]' "$W/jobs.json"); do
    [[ $jid =~ ^[0-9]+$ ]] || continue
    GH_REASON=record-miss:mr-red-job-log gh_rest GET "repos/$slug/actions/jobs/$jid/logs" --allow-escape-sequences < /dev/null > "$W/logs/$jid.log" || return 1
  done
  compgen -G "$W/logs/*.log" >/dev/null || return 0
  mru_log_failing_tests "$W"/logs/*.log
}

# _mrf_bisect <slug> <red> <tests> — the main_red_bisect ledger row of the
# episode (bin/main-red-bisect.sh key <slug>@<red>@<sha256(suites):12>), or null.
_mrf_bisect() {
  local key row
  [ -n "$3" ] && declare -F job_ledger_row >/dev/null || { echo null; return 0; }
  key="$1@$2@$(printf '%s\n' "$3" | LC_ALL=C sort -u | sha256sum | cut -c1-12)"
  row=$(job_ledger_row main_red_bisect "$key" 2>/dev/null) || { echo null; return 0; }
  jq -c --arg k "$key" '{key: $k} + .' <<<"$row" 2>/dev/null || echo null
}

# _mrf_main_item <it> — the item as the code-fix lever names it: target_kind main
# (the collector writes branch).
_mrf_main_item() { jq -c '.target = "main" | .target_kind = "main"' <<<"$1"; }

# _mrf_failed_runs <run_url> <W> — the red run's failed jobs as the code-fix lever
# reads them, from the jobs list that _mrf_tests wrote. No run id in the URL = [].
# rc 1 = the jobs list did not read: that is never "no failed job".
_mrf_failed_runs() {
  [[ $1 =~ /actions/runs/[0-9]+ ]] || { echo '[]'; return 0; }
  jq -ce 'if (.jobs | type) == "array" then [.jobs[] | select(.conclusion | IN("failure", "timed_out")) | {id, conclusion, html_url}]
    else error("shape") end' "$2/jobs.json" 2>/dev/null
}

# _mrf_handoff <it> <freeze key> <fields-json> <W> — give this red main to the
# code-fix lever. <fields-json> = {issue, green, merges, tests, bisect}. The
# codefix row is on record, and dispatched, before the enqueue: a fast pool run's
# end is never overwritten. rc 3 handed over (now or before), rc 0 nothing to hand
# over (the fix has its end, or its tries are spent: evidence codefix: spent), rc
# 1 a read or a write failed.
_mrf_handoff() {
  local it key="$2" f="$3" W="$4" a runs body out ckey st pay max rc
  it=$(_mrf_main_item "$1") || return 1
  a=$(mrr_next_try "$it" codefix codefix)
  case "$a" in
    codefix|codefix:r*) ;;
    spent) mrr_action_patch "$key" '{"evidence_json":{"codefix":"spent"}}' >/dev/null || return 1; return 0 ;;
    *) _mrf_log "the codefix rows of this red did not read; no hand-off"; return 1 ;;
  esac
  runs=$(_mrf_failed_runs "$(jq -r '.run_url // ""' <<<"$it")" "$W") || { _mrf_log "the red run's jobs did not read; no hand-off"; return 1; }
  body=$(jq -c --arg a "$a" --arg k "$key" --argjson f "$f" '{lever: "codefix", target, target_kind, fingerprint, repo, project, approach: $a,
    state: "started", dry_run: 0, red_check: (.checks[0] // null), evidence_json: {head, checks, freeze: $k[0:12], issue: $f.issue}}' <<<"$it") || return 1
  out=$(mrr_action_post "$body") || { _mrf_log "the codefix row was not recorded (HTTP ${JOBS_HTTP:-none}); no hand-off"; return 1; }
  read -r ckey st < <(jq -r '"\(.action.action_key) \(.action.state)"' <<<"$out" 2>/dev/null)
  [[ ${ckey:-} =~ ^[0-9a-f]{64}$ ]] || return 1
  case "$st" in started) ;; dispatched) return 3 ;; *) return 0 ;; esac
  max=$(staff_knob mr-red payload_runs_max 60)   # fallback 60; row staff.mr-red.payload_runs_max
  pay=$(jq -c --arg k "$ckey" --arg a "$a" --argjson f "$f" --argjson runs "$runs" --argjson n "$max" '
    {lever: "codefix", action_key: $k, approach: $a, project, repo, target: ($f.issue // "main"), target_kind, kind: "fix-main-red",
     fingerprint, head, red: .head, green: $f.green, checks, failed_runs: $runs, run_url, merges: $f.merges[:$n], tests: $f.tests[:$n], bisect: $f.bisect}
    + (if ($f.merges | length) > $n then {merges_total: ($f.merges | length)} else {} end)
    + (if ($f.tests | length) > $n then {tests_total: ($f.tests | length)} else {} end)' <<<"$it") || return 1
  mrr_action_patch "$ckey" '{"state":"dispatched"}' >/dev/null || return 1
  mrf_dispatch codefix "$pay"; rc=$?
  case "$rc" in 0|3) return 3 ;; esac
  mrr_action_patch "$ckey" '{"state":"dispatch-failed"}' >/dev/null
  return 1
}

_mrf_lift() {
  local it="$1" act="$2" W="$3" slug red name run key rc issue="" green="" merges mrc rule tests
  local look now cov un reason body out ev at
  slug=$(jq -r .repo <<<"$it"); red=$(jq -r .head <<<"$it"); name=$(jq -r '.name // ""' <<<"$it")
  run=$(jq -r '.run_url // ""' <<<"$it")
  key=$(jq -r '.action_key // ""' <<<"$act")
  [[ $name =~ ^main-red- ]] || { mru_outcome "$it" freeze "$(jq -r .approach <<<"$act"):declined" declined 0 '{"reason":"no-freeze-name"}' >/dev/null || return 1; return 0; }

  # 1 the hotfix issue (the match read it) and its last green sha
  if [ -n "$_MRF_ISSUE" ]; then
    issue=$(jq -r '.number // ""' <<<"$_MRF_ISSUE")
    green=$(jq -r '.body // ""' <<<"$_MRF_ISSUE" | sed -nE 's/.*last green `([0-9a-f]{7,40})`.*/\1/p' | head -1)
  else
    # Not filed yet: a decline below must not end this red (see APPROACH).
    mrr_action_patch "$key" '{"evidence_json":{"no_issue":true}}' >/dev/null || return 1
  fi

  # 2 rule (a): the compare
  rule=b
  if [ -n "$green" ]; then
    rc=0; GH_REASON=record-miss:mr-red-compare gh_rest GET "repos/$slug/compare/$green...$red" < /dev/null > "$W/compare.json" || rc=$?
    [ "$rc" = 0 ] || { _mrf_log "compare ${green:0:12}...${red:0:12} did not read (rc=$rc)"; return 1; }
    merges=$(mru_real_merges "$W/compare.json"); mrc=$?
    if [ "$mrc" = 0 ] && [ -n "$merges" ]; then
      tests=$(_mrf_tests "$slug" "$run" "$W" 2>/dev/null) || tests=""
      ev=$(jq -nc --arg g "$green" --arg r "$red" --arg m "$merges" \
        '{reason: "real-merge", merges: ($m | split("\n") | map(select(. != "") | tonumber)), green: $g, red: $r}')
      mru_outcome "$it" freeze "$(jq -r .approach <<<"$act"):declined" declined 0 "$ev" >/dev/null || return 1
      # A lever that fixes a red main defines mrr_codefix_main_red.
      if ! declare -F mrr_codefix_main_red >/dev/null; then
        mru_outcome "$it" freeze "$(jq -r .approach <<<"$act"):nc" not-configured 0 '{"reason":"no-codefix-lever"}' >/dev/null || return 1
        return 0
      fi
      _mrf_handoff "$it" "$key" "$(jq -nc --arg i "${issue:+#$issue}" --argjson ev "$ev" --argjson b "$(_mrf_bisect "$slug" "$red" "$tests")" --arg ts "$tests" '
        {issue: (if $i == "" then null else $i end), green: $ev.green, merges: $ev.merges, tests: ($ts | split("\n") | map(select(. != ""))), bisect: $b}')" "$W"
      return $?
    fi
    [ "$mrc" = 0 ] && rule=a
  fi

  # 3 rule (b): every failing test is in a culprit row
  if [ "$rule" = b ]; then
    tests=$(_mrf_tests "$slug" "$run" "$W") || { _mrf_log "the red run's logs of $slug did not read"; return 1; }
    if [ -z "$tests" ]; then
      mru_outcome "$it" freeze "$(jq -r .approach <<<"$act"):declined" declined 0 \
        "$(jq -nc --arg g "$green" '{reason: "no-failing-tests", tests: [], green: (if $g == "" then null else $g end)}')" >/dev/null || return 1
      return 0
    fi
    look=$(staff_knob mr-red lookback_h 24)   # fallback 24; row staff.mr-red.lookback_h
    now=$(_mrf_now)
    out=$(mrr_actions_get "lever=culprit&repo=$slug&limit=100") || { _mrf_log "culprit rows of $slug did not read"; return 1; }
    jq -e '.actions | type == "array"' <<<"$out" >/dev/null 2>&1 || return 1
    cov=$(jq -r --argjson now "$now" --argjson lh "$look" '
      [.actions[] | select(((.evidence.verdict // "") | IN("culprit", "mixed"))
        and ($now - ((.created_at // "1970-01-01T00:00:00Z") | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601)) < ($lh * 3600))
        | (.evidence.failing_suites // [])[]] | unique[]' <<<"$out" 2>/dev/null) || return 1
    un=$(comm -23 <(printf '%s\n' "$tests" | LC_ALL=C sort -u) <(printf '%s\n' "$cov" | grep -v '^$' | LC_ALL=C sort -u))
    if [ -n "$un" ]; then
      mru_outcome "$it" freeze "$(jq -r .approach <<<"$act"):declined" declined 0 \
        "$(jq -nc --arg t "$tests" --arg u "$un" --arg g "$green" '{reason: "unmapped-test", tests: ($t | split("\n") | map(select(. != ""))),
          unmapped: ($u | split("\n") | map(select(. != ""))), green: (if $g == "" then null else $g end)}')" >/dev/null || return 1
      return 0
    fi
  fi

  # 4 the lift through the audited clear, then its proof read
  if [ "$rule" = a ]; then
    reason="Mr Red rule (a): no PR merge between the last green ${green:0:12} and the red ${red:0:12}. Suspect merges: none."
  else
    reason="Mr Red rule (b): every failing test of the red ${red:0:12} is in a culprit row ($(printf '%s\n' "$tests" | paste -sd, - | cut -c1-300)). Last green: ${green:-unknown}."
  fi
  body=$(jq -nc --arg n "$name" --arg s "$red" --arg r "$reason" '{name: $n, sha: $s, actor: "mr-red", reason: $r}')
  JOBS_HTTP=""; rc=0; out=$(_jobs_req POST /api/main-red/clear "$body") || rc=$?
  if [ "$rc" = 9 ]; then
    case "$(jq -r '.error // ""' <<<"$out" 2>/dev/null)" in
      "not red")
        mrr_action_patch "$key" "$(jq -nc --arg r "$rule" --arg n "$name" '{evidence_json: {rule: $r, name: $n, already_clear: true}}')" >/dev/null || return 1
        return 0 ;;
      *) mrr_action_patch "$key" "$(jq -nc --arg e "$(jq -r '.error // ""' <<<"$out" 2>/dev/null)" '{evidence_json: {clear_refused: $e}}')" >/dev/null
         _mrf_log "clear of $name refused: $(jq -r '.error // ""' <<<"$out" 2>/dev/null)"; return 1 ;;
    esac
  fi
  [ "$rc" = 0 ] || { _mrf_log "clear of $name failed (rc=$rc HTTP ${JOBS_HTTP:-none})"; return 1; }
  at=$(jq -r '.main_red.cleared_at // ""' <<<"$out" 2>/dev/null)
  [[ $at =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T ]] || at=$(date -u -d "@$(_mrf_now)" +%FT%TZ)
  rc=0; out=$(_jobs_req GET /api/main-red) || rc=$?
  [ "$rc" = 0 ] && jq -e '.main_red | type == "array"' <<<"$out" >/dev/null 2>&1 || return 1
  if jq -e --arg n "$name" '.main_red | any(.name == $n)' <<<"$out" >/dev/null 2>&1; then
    _mrf_log "$name still listed after the clear"; return 1
  fi
  ev=$(jq -nc --arg r "$rule" --arg n "$name" --arg s "$red" --arg g "$green" --arg c "$at" --arg i "$issue" --arg why "$reason" \
    '{rule: $r, name: $n, sha: $s, green: (if $g == "" then null else $g end), issue: ($i | tonumber? // null),
      cleared_at: $c, reason: $why, verified: true}')
  mrr_action_patch "$key" "$(jq -nc --argjson e "$ev" '{evidence_json: $e}')" >/dev/null || return 1
  return 0
}

_mrf_relabel() {
  local it="$1" act="$2" W="$3" slug key project row rc lab n hd on o drc rows left fail=0 res
  slug=$(jq -r .repo <<<"$it"); project=$(jq -r '.project // ""' <<<"$it"); key=$(jq -r '.action_key // ""' <<<"$act")
  # The PRs an earlier failed try did not finish: their label is gone, so no
  # label list shows them. The newest row that names a PR decides.
  rows=$(mrr_actions_get "fingerprint=$(jq -r .fingerprint <<<"$it")&lever=freeze&limit=100") || return 1
  left=$(jq -c --arg k "$key" '
    [.actions[] | select(.action_key != $k) | .evidence.relabel // [] | .[] | select(.head)]
    | reduce .[] as $o ({}; if has($o.pr | tostring) then . else .[$o.pr | tostring] = $o end)
    | [.[] | select(.retry == true) | {pr, head, label: "removed", retry}]' <<<"$rows") || return 1
  : > "$W/pulls"
  lab="${MAIN_RED_BREAKER_PAUSE_LABEL:-merge-queue-paused}"   # the breaker's knob, row main_red_breaker_pause_label
  rc=0; row=$(job_ledger_row main_red_breaker "$slug" 2>/dev/null) || rc=$?
  case "$rc" in 0|2) ;; *) _mrf_log "the main_red_breaker row of $slug did not read (rc=$rc)"; return 1 ;; esac
  if [ "$rc" = 0 ] && [ "$(jq -r '.status // ""' <<<"$row")" = resumed ]; then
    # The breaker took its labels off; only what our own tries left is ours.
    mrr_action_patch "$key" '{"evidence_json":{"resumed_by":"breaker"}}' >/dev/null || return 1
    [ "$left" != '[]' ] || return 0
  else
    rc=0; _mrf_pages "repos/$slug/pulls?state=open" "$W/pulls" || rc=$?
    [ "$rc" = 0 ] || { _mrf_log "open PRs of $slug did not read (rc=$rc)"; return 1; }
  fi
  res=$(jq -c -s --arg l "$lab" --argjson left "$left" '
    [.[][] | select(any(.labels[]?; .name == $l)) | {pr: .number, head: (.head.sha // ""), label: "on", retry: true}] as $on
    | $on + [$left[] | select(.pr as $p | $on | any(.pr == $p) | not)]' "$W/pulls") || return 1
  # On record before the first DELETE: a pass that stops here loses no PR.
  mrr_action_patch "$key" "$(jq -nc --argjson r "$res" '{evidence_json: {relabel: $r}}')" >/dev/null || return 1
  # _mrf_mark <n> <json> — merge the result of one PR into res.
  _mrf_mark() { res=$(jq -c --argjson n "$1" --argjson x "$2" 'map(if .pr == $n then . + $x else . end)' <<<"$res"); }
  while IFS=$'\t' read -r n hd on; do
    [[ $n =~ ^[0-9]+$ ]] || continue
    # A clear covers one sha: a new red freezes the repo again mid-pass.
    rc=0; mru_frozen "$slug" || rc=$?
    [ "$rc" = 1 ] || { _mrf_log "relabel of $slug stopped at #$n: a live freeze, or its read failed (rc=$rc)"; fail=1; break; }
    if [ "$on" = on ]; then
      drc=0; TRK_SLUG="$slug" TRK_LOG="" TRK_DRY=0 trk_gh_label_remove "$n" "$lab" < /dev/null >/dev/null || drc=$?
      if [ "$drc" != 0 ] && [ "$drc" != 44 ]; then   # 44 = the label was not there
        fail=1; _mrf_mark "$n" "$(jq -nc --arg s "${GH_REST_STATUS:-000}" '{label: "delete-failed", status: $s}')"; continue
      fi
    fi
    rc=0; o=$(mru_requeue "$slug" "$n" "$hd" "$project" < /dev/null) || rc=$?
    [ "$rc" = 0 ] || fail=1
    _mrf_mark "$n" "$(jq -nc --arg o "$o" --argjson r "$rc" '{label: "removed", requeue: $o, retry: ($r != 0)}')"
  done < <(jq -r '.[] | "\(.pr)\t\(.head)\t\(.label)"' <<<"$res")
  mrr_action_patch "$key" "$(jq -nc --argjson r "$res" '{evidence_json: {relabel: $r}}')" >/dev/null || return 1
  [ "$fail" = 0 ]
}
