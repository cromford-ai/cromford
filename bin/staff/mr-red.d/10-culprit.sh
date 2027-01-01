# shellcheck shell=bash
# bin/staff/mr-red.d/10-culprit.sh — Mr Red lever seam (the culprit map). bin/staff/mr-red.sh tick
# sources it. Lever 1 (name the culprit of a failed merge-queue batch, requeue
# the innocent members) and lever 5 (a main-side red: one hotfix issue, requeue
# the batch). Items of class failed-batch (bin/staff/mr-red-collect.d/10-drafts.sh).
# owner: BH-9532.1
#
# THREE STAGES, one action row each; the stage is in the approach:
#   A  hub, approach proof:<n>: mrr_culprit_act dispatches ONE lane-run row
#      (mrr_dispatch culprit <payload>) and returns 3 (row dispatched).
#   B  pool, mrr_culprit_work <payload>: reads the draft, its failed job logs
#      and the members' file lists and heads (REST, read only), maps each
#      failing suite to members (bin/lib/mr-red-map.sh), runs the proof (plain
#      main, then main + each candidate PR) and PATCHes the proof row with the
#      verdict. No GitHub write on the pool.
#      A suite that plain main does not have is `absent`, never main-red: it
#      does not run there, and it is proved on each bound member whose merged
#      tree has the file (BH-12177).
#      HEAD-BOUND (BH-9540 r10): each member is bound to the head the batch
#      merged. A member's live head that is not an ancestor of the draft head
#      (pushed after the batch) is `head_moved`: never proved, never requeued.
#      A bound member is proved at that pinned sha, not at refs/pull/<n>/head.
#   C  hub, approach verdict:<v>:<try>: the GitHub writes, each idempotent by
#      a marker or a mark: the culprit comment, the requeue of the innocent
#      members, and for main-side one hotfix issue per fingerprint. A requeue
#      needs the live head = the batch head AND a head-bound MERGE or
#      MERGE-WITH-NOTES row on it (standing, or the box row), and no standing
#      BLOCK (bin/lib/verdicts.sh; unreadable = a failed try, never a requeue).
#
# Knobs (staff_knob mr-red <k>, the fallback is the seed): file_max_day 10,
# proof_tries 2, proof_reruns 2, proof_suite_timeout_s 1200, proof_suites_max
# 8, proof_stale_min 120, verdict_tries 3, map_select_timeout_s 300,
# gh_page_max 10, evidence_suites_max 20; staff.mr-red.culprit_repos (mrr_setting, fallback
# example-org/cromford; `-` = none).
# Note: docs/notes/2026-11-28-BH-9540-mr-red-culprit.md.

# shellcheck source=bin/lib/mr-red-map.sh
. "${H:-}/bin/lib/mr-red-map.sh" 2>/dev/null || . "${LIBD:-}/lib/mr-red-map.sh" 2>/dev/null
# shellcheck source=bin/lib/gh-rest.sh
. "${H:-}/bin/lib/gh-rest.sh" 2>/dev/null || . "${LIBD:-}/lib/gh-rest.sh" 2>/dev/null
# The GitHub writes (the culprit comment, the hotfix issue) go through the
# tracker seam (BH-7919): trk_gh_comment_raw and trk_gh_create.
# shellcheck source=bin/lib/tracker.sh
. "${H:-}/bin/lib/tracker.sh" 2>/dev/null || . "${LIBD:-}/lib/tracker.sh" 2>/dev/null
# shellcheck source=bin/lib/tracker/github-issues.sh
. "${H:-}/bin/lib/tracker/github-issues.sh" 2>/dev/null || . "${LIBD:-}/lib/tracker/github-issues.sh" 2>/dev/null
# shellcheck source=bin/lib/gh-budget.sh
. "${H:-}/bin/lib/gh-budget.sh" 2>/dev/null || . "${LIBD:-}/lib/gh-budget.sh" 2>/dev/null
# shellcheck source=bin/lib/lane-run-warm.sh
. "${H:-}/bin/lib/lane-run-warm.sh" 2>/dev/null || . "${LIBD:-}/lib/lane-run-warm.sh" 2>/dev/null

MRR_CULPRIT_ROWS=""

_mrc_log() { if declare -F log >/dev/null; then log "culprit: $*"; fi; }
_mrc_now() {
  if [ "${HARNESS_TEST_SANDBOX:-}" = 1 ] && [[ ${MRR_NOW:-} =~ ^[0-9]+$ ]]; then printf '%s\n' "$MRR_NOW"; else date -u +%s; fi
}

# ── match ────────────────────────────────────────────────────────────────────
mrr_culprit_match() {
  local it="${1:-}" repo repos def fp t
  [ "$(jq -r '.class // ""' <<<"$it" 2>/dev/null)" = failed-batch ] || return 1
  repo=$(jq -r '.repo // ""' <<<"$it")
  # BH-4080: the fallback is HARNESS_REPO, whose default lives in the deployment
  # defaults home (bin/lib/deployment.sh), never a literal here. Row staff.mr-red.culprit_repos.
  def="${HARNESS_REPO:-}"
  if ! [[ $def =~ ^[A-Za-z0-9_.-]{1,100}/[A-Za-z0-9_.-]{1,100}$ ]]; then
    # shellcheck source=bin/lib/deployment.sh
    def=$(unset HARNESS_REPO; . "${HARNESS_DEPLOYMENT_FILE-${LIBD:-$H/bin}/lib/deployment.sh}" >/dev/null 2>&1; printf '%s' "${HARNESS_REPO:-}")
  fi
  repos=$(mrr_setting culprit_repos "${def:--}" 2>/dev/null)
  [ -n "$repo" ] && [ "$repos" != - ] && grep -qxF -- "$repo" <<<"$(tr ', ' '\n\n' <<<"$repos")" || return 1
  [[ $(jq -r '.head // ""' <<<"$it") =~ ^[0-9a-f]{40}$ ]] || return 1
  [[ $(jq -r '.target // ""' <<<"$it") =~ ^#[0-9]+$ ]] || return 1
  fp=$(jq -r '.fingerprint // ""' <<<"$it")
  [[ $fp =~ ^[0-9a-f]{64}$ ]] || return 1
  t=$(mrr_actions_get "fingerprint=$fp&lever=culprit&limit=20") || return 1
  jq -e '.actions | type == "array"' <<<"$t" >/dev/null 2>&1 || return 1
  MRR_CULPRIT_ROWS=$t
  return 0
}

# ── approach ─────────────────────────────────────────────────────────────────
# Prints the approach; a trailing ` spent` word means the tries are used up
# (the approach is the newest row's, so the tick replays it).
_mrc_pick() {
  jq -r --argjson now "$(_mrc_now_real)" \
    --argjson tto "$(staff_knob mr-red tick_timeout_s 240)" \
    --argjson stale "$(staff_knob mr-red proof_stale_min 120)" \
    --argjson pt "$(staff_knob mr-red proof_tries 2)" \
    --argjson vt "$(staff_knob mr-red verdict_tries 3)" '
    def age: $now - ((.created_at // "1970-01-01T00:00:00Z") | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601);
    (.actions // []) as $a
    | ($a | map(select(.approach | startswith("verdict:")))) as $v
    | ($a | map(select(.approach | startswith("proof:")))) as $p
    | ($v | map(select(.state == "done")) | first) as $vd
    | ($p | map(select((.evidence.verdict // "") as $x | $x != "" and $x != "unproven")) | first) as $pv
    | ($p | first) as $np
    | if $vd != null then $vd.approach
      elif $pv != null then
        (1 + ($v | map(select(.state == "failed" or .state == "dispatch-failed" or (.state == "started" and age > $tto))) | length)) as $t
        | if $t > $vt then (($v | first | .approach) // "verdict:\($pv.evidence.verdict):\($vt)") + " spent"
          else "verdict:\($pv.evidence.verdict):\($t)" end
      elif $np != null and ($np.state == "dispatched" or $np.state == "started") and ($np | age) < ($stale * 60) then $np.approach
      else ([$p[] | .approach | ltrimstr("proof:") | tonumber?] | max // 0) as $n
        | if $n + 1 <= $pt then "proof:\($n + 1)" else "\($np.approach) spent" end
      end' <<<"${MRR_CULPRIT_ROWS:-{\}}"
}
# Row ages are worker times, so they compare with the real clock.
_mrc_now_real() { date -u +%s; }

mrr_culprit_approach() {
  local a
  a=$(_mrc_pick) || return 1
  case "$a" in
    *" spent") a=${a% spent}
      case "$a" in verdict:*) _mrc_log "verdict tries spent for $(jq -r .target <<<"${1:-{\}}")" ;;
                   *) _mrc_log "proof tries spent for $(jq -r .target <<<"${1:-{\}}")" ;; esac ;;
  esac
  printf '%s\n' "$a"
}

# ── act (hub) ────────────────────────────────────────────────────────────────
mrr_culprit_act() {
  local it="${1:-}" act="${2:-}" appr pay rc
  appr=$(jq -r '.approach // ""' <<<"$act")
  case "$appr" in
    proof:*)
      pay=$(jq -c --argjson a "$act" '{lever: "culprit", action_key: $a.action_key, project, repo, target, head, checks, fingerprint}' <<<"$it") || return 1
      mrr_dispatch culprit "$pay"; rc=$?
      case "$rc" in 0|3) return 3 ;; *) return 1 ;; esac ;;
    verdict:*) mrr_culprit_verdict_act "$it" "$act" ;;
    *) return 1 ;;
  esac
}

# ── pool: the proof ──────────────────────────────────────────────────────────
# _mrc_pages <path-with-?> <jq-items-filter> <out> — GET page 1.. until a page
# is short. rc 0 complete, 2 capped at gh_page_max, else the gh_rest rc.
_mrc_pages() {
  local path="$1" filt="$2" out="$3" max p=1 rc n
  max=$(staff_knob mr-red gh_page_max 10)   # fallback 10; row staff.mr-red.gh_page_max
  : > "$out"
  while :; do
    rc=0
    gh_rest GET "${path}per_page=100&page=$p" > "$out.page" < /dev/null || rc=$?
    [ "$rc" = 0 ] || return "$rc"
    jq -c "$filt" "$out.page" >> "$out" 2>/dev/null || return 75
    n=$(jq "$filt" "$out.page" 2>/dev/null | jq -s length)
    [ "$n" -lt 100 ] && return 0
    [ "$p" -ge "$max" ] && return 2
    p=$((p + 1))
  done
}

mrr_culprit_work() {
  local pay="${1:-}" W rc
  mrr_killed >/dev/null 2>&1 && return 0
  W=$(mktemp -d "${TMPDIR:-/tmp}/mr-red-culprit.XXXXXX") || return 75
  _mrc_work "$pay" "$W"; rc=$?
  rm -rf -- "$W"
  return "$rc"
}

# fail <why> — the proof row goes failed with verdict unproven; rc 75, or 1
# when the PATCH itself fails (the row stays dispatched and goes stale).
_mrc_fail() {
  _mrc_patch_proof "$MRC_AKEY" failed "$(jq -nc --arg w "$1" '{verdict: "unproven", why: $w}')" || return 1
  return 75
}

# _mrc_patch_proof <key> <state> <evidence-json> [verified_red_at]
_mrc_patch_proof() {
  local body
  body=$(jq -nc --arg s "$2" --argjson e "$3" --arg r "${4:-}" '{state: $s, evidence_json: $e} + (if $r == "" then {} else {verified_red_at: $r} end)')
  mrr_action_patch "$1" "$body" >/dev/null
}

_mrc_work() {
  local pay="$1" W="$2" akey slug proj tgt n head base members m rc id r cands c tree th trees reruns sto mto smax f lh bound="" moved=""
  local -A treeof headof bhead
  akey=$(jq -r '.action_key // ""' <<<"$pay"); slug=$(jq -r '.repo // ""' <<<"$pay")
  proj=$(jq -r '.project // ""' <<<"$pay"); tgt=$(jq -r '.target // ""' <<<"$pay"); head=$(jq -r '.head // ""' <<<"$pay")
  [[ $akey =~ ^[0-9a-f]{64}$ ]] && [[ $tgt =~ ^#[0-9]+$ ]] && [[ $head =~ ^[0-9a-f]{40}$ ]] || return 2
  [[ $slug =~ ^[A-Za-z0-9_.-]{1,100}/[A-Za-z0-9_.-]{1,100}$ ]] && [[ $proj =~ ^[A-Za-z0-9_.-]{1,100}$ ]] \
    && [ "$proj" != . ] && [ "$proj" != .. ] || return 2
  n=${tgt#\#}
  MRC_AKEY=$akey
  for f in gh_rest gh_budget_low mrm_failing_suites lw_warm_ensure; do declare -F "$f" >/dev/null || { _mrc_fail "not-configured ($f)"; return; }; done
  gh_budget_low staff-mr-red && { _mrc_fail budget-low; return; }
  # 1 reads
  rc=0; gh_rest GET "repos/$slug/pulls/$n" > "$W/draft.json" < /dev/null || rc=$?
  [ "$rc" = 0 ] || { _mrc_fail "read-draft rc=$rc"; return; }
  mrm_members "$W/draft.json" > "$W/members" || { _mrc_fail no-members; return; }
  base=$(sed -n 's/^base=//p' "$W/members"); members=$(grep -E '^[0-9]+$' "$W/members")
  [[ $base =~ ^[0-9a-f]{40}$ ]] || { _mrc_fail no-base; return; }
  _mrc_pages "repos/$slug/commits/$head/check-runs?filter=latest&" '.check_runs[]' "$W/runs"; rc=$?
  [ "$rc" = 0 ] || { _mrc_fail "read-checks rc=$rc"; return; }
  mkdir -p "$W/logs" "$W/files" "$W/why" "$W/out"
  for id in $(jq -r --argjson ck "$(jq -c '.checks // []' <<<"$pay")" 'select((.conclusion == "failure" or .conclusion == "timed_out")
      and ((.app.slug // "") == "github-actions") and (.name as $x | $ck | index($x)) and ((.id | type) == "number")) | .id' "$W/runs" | sort -u); do
    rc=0; gh_rest GET "repos/$slug/actions/jobs/$id/logs" --allow-escape-sequences > "$W/logs/$id.log" < /dev/null || rc=$?
    [ "$rc" = 0 ] || { _mrc_fail "read-log $id rc=$rc"; return; }
  done
  : > "$W/unknown"
  for m in $members; do
    _mrc_pages "repos/$slug/pulls/$m/files?" '.[].filename' "$W/files/$m.json"; rc=$?
    case "$rc" in
      0) jq -r . "$W/files/$m.json" > "$W/files/$m.txt" ;;
      2) echo "$m" >> "$W/unknown" ;;
      *) _mrc_fail "read-files #$m rc=$rc"; return ;;
    esac
    rc=0; gh_rest GET "repos/$slug/pulls/$m" > "$W/pr.$m" < /dev/null || rc=$?
    [ "$rc" = 0 ] || { _mrc_fail "read-pull #$m rc=$rc"; return; }
  done
  # 2 failing suites
  mrm_failing_suites "$W"/logs/*.log > "$W/suites" 2> "$W/unparsed"
  smax=$(staff_knob mr-red proof_suites_max 8)   # fallback 8; row staff.mr-red.proof_suites_max
  # The unproved list is cut to a head of the list: the proof row's evidence
  # must fit the worker's EVIDENCE_MAX (worker/jobs/src/routes/mr-red.js).
  local ev0 emax
  emax=$(staff_knob mr-red evidence_suites_max 20)   # fallback 20; row staff.mr-red.evidence_suites_max
  ev0=$(jq -nc --rawfile s "$W/suites" --arg b "$base" --arg ms "$members" --arg up "$(sed -n 's/^mrm: unparsed=//p' "$W/unparsed")" --argjson mx "$smax" --argjson ex "$emax" '
    ($s | split("\n") | map(select(. != ""))) as $all
    | {failing_suites: $all[0:$mx], unproved_suites: $all[$mx:][0:$ex], unproved_count: ($all[$mx:] | length), base_sha: $b,
       members: ($ms | split("\n") | map(select(. != "") | tonumber)), unparsed: ($up | tonumber? // 0)}')
  if [ ! -s "$W/suites" ]; then
    _mrc_patch_proof "$akey" done "$(jq -c '. + {verdict: "unproven", why: "no-suite-parsed", culprit: null}' <<<"$ev0")" \
      || { _mrc_log "proof evidence not patched for $tgt"; return 1; }
    return 0
  fi
  # 3 clone, base tree, map
  lw_warm_ensure "$proj" || { _mrc_fail "clone (${LW_WARM_WHY:-})"; return; }
  local clone="${REPOS_ROOT:-/root/repos}/$proj"
  mrm_draft_fetch "$clone" "$slug" "$n" "$head" || { _mrc_fail draft-head; return; }
  # the base is read from the draft body: only a commit of main (and of the
  # draft) gets a tree, because mrm_select runs that tree's selector
  mrm_base_on_main "$clone" "$slug" "$base" "$head" || { _mrc_fail base-not-main; return; }
  r=$(mrm_tree "$clone" "$slug" "$base") || { _mrc_fail tree; return; }
  tree=${r%% *}; trees=$tree
  # bind each member to the head the batch merged (the draft head's ancestry)
  for m in $members; do
    lh=$(jq -r '.head.sha // ""' "$W/pr.$m" 2>/dev/null)
    if mrm_in_batch "$clone" "$head" "$lh"; then bhead[$m]=$lh; bound+="$m "; else moved+="$m "; fi
  done
  mto=$(staff_knob mr-red map_select_timeout_s 300)   # fallback 300; row staff.mr-red.map_select_timeout_s
  for m in $bound; do
    [ -f "$W/files/$m.txt" ] || continue
    mrm_select "$tree" "$W/files/$m.txt" "$W/why/$m.tsv" "$mto" || { rm -f "$W/why/$m.tsv"; echo "$m" >> "$W/unknown"; }
  done
  # 4 proof
  reruns=$(staff_knob mr-red proof_reruns 2)            # fallback 2; row staff.mr-red.proof_reruns
  sto=$(staff_knob mr-red proof_suite_timeout_s 1200)   # fallback 1200; row staff.mr-red.proof_suite_timeout_s
  : > "$W/proofs"; : > "$W/map"
  local s runs res k red="" absent
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    cands=$(mrm_candidates "$s" "$W/why")
    jq -nc --arg s "$s" --arg c "$cands" '{key: $s, value: {signal: ($c | split("\n") | map(select(. != "") | tonumber))}}' >> "$W/map"
    runs=""; res=green; absent=""
    mrm_has_suite "$tree" "$s" || { absent=1; res=absent; }
    for ((k = 1; k <= reruns; k++)); do
      [ -n "$absent" ] && break
      rc=$(mrm_proof_run "$tree" "$s" "$sto" "$W/out/main.$k")
      # no isolated runner here: a failed try, never a red run
      [ "$rc" = norun ] && { for th in $trees; do mrm_tree_rm "$clone" "$th"; done; _mrc_fail proof-isolation; return; }
      runs+="$rc "
      if [ "$rc" != 0 ]; then res=main-red; [ "$rc" = 124 ] && res=main-slow; break; fi
    done
    jq -nc --arg s "$s" --arg r "$runs" --arg res "$res" '{suite: $s, pr: "main", runs: ($r | split(" ") | map(select(. != "") | tonumber)), result: $res}' >> "$W/proofs"
    case "$res" in main-red|main-slow) red=1; continue ;; esac
    # a bound member with no map (file list capped, select failed) may be the
    # culprit too, so it is proved beside the mapped candidates
    # an absent suite: the merged tree says who carries it, not the signal map
    if [ -n "$absent" ]; then cands=$bound
    elif [ -n "$cands" ]; then cands=$(printf '%s\n' $cands $(grep -xF -f <(printf '%s\n' $bound) "$W/unknown") | awk 'NF && !s[$0]++')
    else cands=$bound; fi
    for c in $cands; do
      if [ -z "${treeof[$c]:-}" ]; then
        rc=0; r=$(mrm_tree "$clone" "$slug" "$base" "$c" "${bhead[$c]}") || rc=$?
        if [ "$rc" = 0 ]; then treeof[$c]=${r%% *}; headof[$c]=${r##* }; trees+=" ${treeof[$c]}"
        elif [ "$rc" = 3 ]; then treeof[$c]=conflict
        else for th in $trees; do mrm_tree_rm "$clone" "$th"; done; _mrc_fail "tree #$c"; return; fi
      fi
      if [ "${treeof[$c]}" = conflict ]; then
        jq -nc --arg s "$s" --argjson c "$c" '{suite: $s, pr: $c, runs: [], result: "unproven", why: "conflict"}' >> "$W/proofs"; continue
      fi
      # main does not have the suite and neither does this member: no run, no
      # row. (A member that removes a suite main has is proved: it is red, 127.)
      [ -n "$absent" ] && ! mrm_has_suite "${treeof[$c]}" "$s" && continue
      runs=""; local reds=0
      for ((k = 1; k <= reruns; k++)); do
        rc=$(mrm_proof_run "${treeof[$c]}" "$s" "$sto" "$W/out/$c.$k")
        [ "$rc" = norun ] && { for th in $trees; do mrm_tree_rm "$clone" "$th"; done; _mrc_fail proof-isolation; return; }
        runs+="$rc "; [ "$rc" != 0 ] && reds=$((reds + 1))
      done
      res=flaky; [ "$reds" = "$reruns" ] && { res=culprit; red=1; }; [ "$reds" = 0 ] && res=innocent
      jq -nc --arg s "$s" --argjson c "$c" --arg h "${headof[$c]}" --arg r "$runs" --arg res "$res" \
        '{suite: $s, pr: $c, head: $h, runs: ($r | split(" ") | map(select(. != "") | tonumber)), result: $res}' >> "$W/proofs"
    done
  done < <(jq -r '.failing_suites[]' <<<"$ev0")
  for th in $trees; do mrm_tree_rm "$clone" "$th"; done
  # 5 verdict
  local v ev red_at=""
  v=$(mrm_verdict "$W/proofs") || { _mrc_fail verdict; return; }
  local hj
  hj=$(for m in $bound; do printf '%s %s\n' "$m" "${bhead[$m]}"; done | jq -Rsc 'split("\n") | map(select(. != "") | split(" ") | {key: .[0], value: .[1]}) | from_entries')
  ev=$(jq -nc --argjson e "$ev0" --argjson v "$v" --slurpfile p "$W/proofs" --slurpfile mp "$W/map" --rawfile u "$W/unknown" \
      --argjson hs "$hj" --arg mv "$moved" '
    ($hs | keys | map(tonumber)) as $ms
    | $e + $v + {proofs: $p, map: ($mp | from_entries), unknown: ($u | split("\n") | map(select(. != "") | tonumber) | unique),
       heads: $hs, head_moved: ($mv | split(" ") | map(select(. != "") | tonumber)),
       requeue: (if $v.verdict == "unproven" then [] else ($ms - ([$v.culprits[]] | add // [])) end)}')
  [ -n "$red" ] && red_at=$(date -u +%FT%TZ)
  _mrc_patch_proof "$akey" done "$ev" "$red_at" || { _mrc_log "proof evidence not patched for $tgt ($(printf '%s' "$ev" | wc -c) bytes); the row goes stale"; return 1; }
  return 0
}

# ── hub: the verdict act ─────────────────────────────────────────────────────
# _mrc_find_marker <path-with-?> <marker> <out> — rc 0 found, 1 not found, else the read rc.
_mrc_find_marker() {
  local rc=0
  _mrc_pages "$1" '.[] | {number, body: (.body // ""), created_at}' "$3" || rc=$?
  case "$rc" in 0|2) ;; *) return "$rc" ;; esac
  jq -e --arg m "$2" 'select(.body | contains($m))' "$3" >/dev/null 2>&1 && return 0
  return 1
}

# _mrc_requeue <slug> <n> <W> <batch-head> -> prints the outcome; rc 1 on a
# failure. Head-bound: no batch head, a live head that moved past it, a
# standing BLOCK or no MERGE row on that head is a skip (rc 0), never a requeue.
_mrc_requeue() {
  local slug="$1" n="$2" W="$3" bh="${4:-}" rc=0 st hd url q root
  gh_rest GET "repos/$slug/pulls/$n" > "$W/pr.$n" < /dev/null || rc=$?
  [ "$rc" = 0 ] || { echo "read-failed rc=$rc"; return 1; }
  st=$(jq -r 'if .merged_at != null then "merged" else (.state // "") end' "$W/pr.$n")
  hd=$(jq -r '.head.sha // ""' "$W/pr.$n"); url=$(jq -r '.html_url // ""' "$W/pr.$n")
  case "$st" in merged) echo merged-meanwhile; return 0 ;; closed) echo closed; return 0 ;; open) ;; *) echo "read-failed state=$st"; return 1 ;; esac
  [[ $hd =~ ^[0-9a-f]{40}$ ]] || { echo "read-failed head"; return 1; }
  [[ $bh =~ ^[0-9a-f]{40}$ ]] || { echo no-batch-head; return 0; }
  [ "$hd" = "$bh" ] || { echo "head-moved ${bh:0:8}->${hd:0:8}"; return 0; }
  [ -n "$url" ] || url="https://github.com/$slug/pull/$n"
  q=$(_jobs_req GET "/api/dequeue-watch/actions?repo=$(tr '[:upper:]' '[:lower:]' <<<"$slug")&pr=$n&head=$hd") || { echo "dequeue-watch-read-failed"; return 1; }
  if jq -e '.rows | any(.action == "requeue" and (.status == "claimed" or .status == "done" or .status == "waiting"))' <<<"$q" >/dev/null 2>&1; then
    echo owned-by=dequeue-watch; return 0
  fi
  root="${HARNESS:-${H:-}}"
  [ -n "$root" ] || { echo not-configured; return 1; }
  (
    # shellcheck source=bin/lib/merge-conductor-lib.sh
    . "$root/bin/lib/merge-conductor-lib.sh" >/dev/null 2>&1
    # shellcheck source=bin/lib/verdicts.sh
    declare -F vd_standing >/dev/null || . "$root/bin/lib/verdicts.sh" >/dev/null 2>&1
    for f in mc_requeue_mergify mc_requeued_mark mc_requeued_record vd_standing vd_box_word; do declare -F "$f" >/dev/null || { echo "not-configured ($f)"; exit 1; }; done
    # the head-bound verdict, read before the mark: a standing row first, then the box row
    w=$(vd_standing "$slug" "$n" "$hd" 2>/dev/null); r=$?
    case "$r" in
      0) case "$(cut -f1 <<<"$w")" in BLOCK) echo verdict-block; exit 0 ;; MERGE|MERGE-WITH-NOTES) ;; *) echo no-verdict; exit 0 ;; esac ;;
      1) w=$(vd_box_word "$slug" "$n" "$hd" 2>/dev/null); r=$?
         case "$r:$w" in 0:MERGE|0:MERGE-WITH-NOTES) ;; 2:*) echo verdict-unreadable; exit 1 ;; *) echo no-verdict; exit 0 ;; esac ;;
      *) echo verdict-unreadable; exit 1 ;;
    esac
    if declare -F mc_attempt_has >/dev/null && mc_attempt_has "dqwculprit $slug#$n $hd" 2>/dev/null; then echo owned-by=dequeue-watch-fixround; exit 0; fi
    [ -n "$(mc_requeued_mark "$slug#$n" "$hd" 2>/dev/null)" ] && { echo owned-by=conductor; exit 0; }
    mc_requeued_record "$slug#$n" "$hd" >/dev/null 2>&1 || { echo mark-failed; exit 1; }
    o=$(mc_requeue_mergify "$slug" "$url" "$hd" 2>/dev/null); r=$?
    case "$r" in 0) echo requeued ;; 2) echo merged-meanwhile ;; 3) echo posted-no-ack ;; *) echo "failed rc=$r ${o:0:120}"; exit 1 ;; esac
  )
}

mrr_culprit_verdict_act() {
  local it="${1:-}" act="${2:-}" W rc
  W=$(mktemp -d "${TMPDIR:-/tmp}/mr-red-verdict.XXXXXX") || return 1
  _mrc_verdict "$it" "$act" "$W"; rc=$?
  rm -rf -- "$W"
  return "$rc"
}

_mrc_verdict() {
  local it="$1" act="$2" W="$3" pe slug draft akey v fail=0 out pr suites hd fp mk base12 b m day0 cnt cap
  akey=$(jq -r '.action_key // ""' <<<"$act")
  slug=$(jq -r .repo <<<"$it"); draft=$(jq -r .target <<<"$it")
  pe=$(jq -c '[.actions[] | select((.approach | startswith("proof:")) and ((.evidence.verdict // "") as $x | $x != "" and $x != "unproven"))] | first | .evidence // empty' <<<"${MRR_CULPRIT_ROWS:-{\}}")
  [ -n "$pe" ] || return 1
  v=$(jq -r .verdict <<<"$pe"); b=$(jq -r '.base_sha // ""' <<<"$pe"); base12=${b:0:12}
  : > "$W/comments"; : > "$W/requeued"; printf 'null' > "$W/issue"
  # culprit comments
  if [ "$v" = culprit ] || [ "$v" = mixed ]; then
    for pr in $(jq -r '[.culprits[][]] | unique | .[]' <<<"$pe"); do
      suites=$(jq -r --argjson p "$pr" '[.culprits | to_entries[] | select(.value | index($p)) | .key] | sort | join(",")' <<<"$pe")
      hd=$(jq -r --argjson p "$pr" '[.proofs[] | select(.pr == $p) | .head] | first // ""' <<<"$pe")
      fp=$(mrm_fp12 culprit "$slug" "#$pr" "$hd" "$suites"); mk="<!-- mr-red:culprit $fp -->"
      rc=0; _mrc_find_marker "repos/$slug/issues/$pr/comments?" "$mk" "$W/c.$pr" || rc=$?
      case "$rc" in
        0) out=existing ;;
        1) jq -r --arg p "$pr" --arg d "$draft" --arg b "$base12" --arg h "${hd:0:12}" --arg m "$mk" '
             (.culprits | to_entries | map(select(.value | index($p | tonumber)) | .key)) as $cs
             | ([.proofs[] | select(.pr == "main" and .result == "absent") | .suite]) as $ab
             | ($cs - ($cs - $ab)) as $new
             | "Mr Red: this PR made the merge-queue batch \($d) fail.\n\nFailing suites:\n"
             + ($cs | map("- `\(.)`" + (if IN($new[]) then " (not on plain main: this PR adds it)" else "" end)) | join("\n"))
             + "\n\nProof: each suite is red on `main \($b) + #\($p) \($h)` in every run, and "
             + (if $new == [] then "green on plain `main \($b)`." else "each suite that is on plain `main \($b)` is green there." end)
             + "\nThe other members of the batch are requeued. Fix the suite on this branch, then queue it again."
             + "\n\nDraft: https://github.com/\(.repo // "")\n\n\($m)"' <<<"$(jq -c --arg r "$slug/pull/${draft#\#}" '. + {repo: $r}' <<<"$pe")" > "$W/body.$pr"
           if TRK_SLUG="$slug" trk_gh_comment_raw "$pr" "$W/body.$pr" > /dev/null < /dev/null; then out=posted; else out="post-failed"; fail=1; fi ;;
        *) out="read-failed rc=$rc"; fail=1 ;;
      esac
      jq -nc --argjson p "$pr" --arg f "$fp" --arg o "$out" '{pr: $p, fp12: $f, comment: $o}' >> "$W/comments"
    done
  fi
  # main-side issue
  if [ "$v" = main-side ] || [ "$v" = mixed ]; then
    suites=$(jq -r '.main_red | sort | join(",")' <<<"$pe")
    fp=$(mrm_fp12 main-side "$slug" "$suites"); mk="<!-- mr-red:main-side $fp -->"
    rc=0; _mrc_find_marker "repos/$slug/issues?state=open&labels=hotfix&" "$mk" "$W/open" || rc=$?
    case "$rc" in
      0) out="existing #$(jq -r --arg m "$mk" 'select(.body | contains($m)) | .number' "$W/open" | head -1)" ;;
      1)
        day0=$(( $(_mrc_now) / 86400 * 86400 ))
        cap=$(staff_knob mr-red file_max_day 10)   # fallback 10; row staff.mr-red.file_max_day
        rc=0; _mrc_pages "repos/$slug/issues?state=all&labels=hotfix&since=$(date -u -d "@$day0" +%FT%TZ)&" \
          '.[] | {number, body: (.body // ""), created_at}' "$W/today" || rc=$?
        cnt=-1
        case "$rc" in
          0|2) cnt=$(jq -s --arg d "$(date -u -d "@$day0" +%FT%TZ)" '[.[] | select((.body | contains("<!-- mr-red:main-side ")) and (.created_at >= $d))] | length' "$W/today") ;;
          *) out="read-failed rc=$rc"; fail=1 ;;
        esac
        if [ "$cnt" -ge 0 ]; then
          if [ "$cnt" -ge "$cap" ]; then out=capped
          else
            jq -nc --arg s "$suites" --arg d "$draft" --arg b "$base12" --arg m "$mk" --arg r "$slug" --argjson pe "$pe" '
              ($pe.proofs | map(select(.pr == "main" and (.result == "main-red" or .result == "main-slow")))) as $red
              | {title: "Main-side red: \($s | split(",") | join(", "))", labels: ["ai-build", "hotfix"],
                 body: ("Mr Red found suites that are red on plain `main \($b)`, with no batch member applied.\n\n"
                   + ($red | map("- `\(.suite)`: \(.result), rc \(.runs | map(tostring) | join(" ")) in \(.runs | map(select(. != 0)) | length) of \(.runs | length) runs") | join("\n"))
                   + "\n\nThe failed batch: https://github.com/\($r)/pull/\($d | ltrimstr("#")). Every member of it is requeued."
                   + "\n\n[no-repro: cause-proven — " + ($red | map("\(.suite) rc=\(.runs[-1]) on plain main \($b)") | join("; ")) + "]"
                   + "\n\n\($m)")}' > "$W/issue.json"
            if TRK_SLUG="$slug" trk_gh_create "$W/issue.json" "$W/issue.out" > /dev/null < /dev/null; then out="filed #$(jq -r '.number // "?"' "$W/issue.out" 2>/dev/null)"
            else out=file-failed; fail=1; fi
          fi
        fi ;;
      *) out="read-failed rc=$rc"; fail=1 ;;
    esac
    jq -nc --arg f "$fp" --arg o "$out" '{fp12: $f, issue: $o}' > "$W/issue"
  fi
  # requeue
  for m in $(jq -r '.requeue[]?' <<<"$pe"); do
    out=$(_mrc_requeue "$slug" "$m" "$W" "$(jq -r --arg m "$m" '.heads[$m] // ""' <<<"$pe")") || fail=1
    jq -nc --argjson n "$m" --arg o "$out" '{pr: $n, outcome: $o}' >> "$W/requeued"
  done
  jq -nc --argjson pe "$pe" --slurpfile c "$W/comments" --slurpfile r "$W/requeued" --slurpfile i "$W/issue" \
    '{failing_suites: $pe.failing_suites, verdict: $pe.verdict, head_moved: ($pe.head_moved // []), culprit: $pe.culprit, culprits: $pe.culprits,
      main_red: $pe.main_red, comment: $c, requeued: $r, issue: $i[0]}' > "$W/ev"
  mrr_action_patch "$akey" "$(jq -c '{evidence_json: .}' "$W/ev")" >/dev/null || _mrc_log "verdict evidence not patched for $draft"
  [ "$fail" = 0 ]
}
