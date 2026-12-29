# shellcheck shell=bash
# bin/staff/mr-red.d/60-migration.sh — Mr Red lever seam (the migration apply).
# bin/staff/mr-red.sh tick sources it. Items of class pr-red whose only red
# checks are the migration gate (the WAIT_MIGRATION rows of
# bin/staff/mr-red-collect.d/50-parks.sh, plan A11, or #9541's 20-pr-red.sh).
# owner: BH-9532.3
#
# MATCH  class pr-red; a repo in staff.mr-red.unblock_repos (mru_repo_ok); a
#        40-hex head; target #<n>; a 64-hex fingerprint; checks non-empty and
#        EVERY check named in staff.mr-red.migration_gate_checks (comma list,
#        exact names); then mmh_decide <project> <slug> <n> <slug>#<n> <head>
#        (bin/lib/migration-hold.sh) answers applied or missing. Any other
#        answer (unreadable, none, lane, off) = no match: an observe row this
#        tick, and the next tick asks again.
# APPROACH  through mru_try (:t<n> after a failed try; <base>:spent past
#        staff.mr-red.unblock_tries, the act then writes declined tries-spent):
#   applied  rerun:<head12>
#   missing  apply:<fp12>, fp12 = sha256 over the sorted `name<TAB>sha256`
#            lines of the MISSING files at the head (mmh_head_sums), so the
#            same SQL replays and never applies twice. A file that lands in
#            the ledger leaves the list, so the next file gets its own row.
# ACT
#   rerun  the head's failed gate check runs (pages up to gh_page_max) → their
#          Actions run ids (details_url /actions/runs/<id>) → POST
#          repos/<slug>/actions/runs/<id>/rerun-failed-jobs once each.
#          Evidence {ledger: applied, names, runs}. 0 apply-seam calls.
#   apply  THE FILES are the ones the ledger does not hold (_mrm_paths: the
#          MMH_PATHS rows named in MMH_NAMES). A name with no path = no act.
#          1. mra_kind <project> (bin/lib/mr-red-apply.sh) none or bad = an
#             outcome row <appr>:nc, not-configured {reason: no-apply-path}.
#          2. each file at the head (GET repos/<slug>/contents/<path>?ref=<head>):
#             mru_sql_statements, mru_sql_destructive on each statement.
#          3. staff.mr-red.authority.prod_apply off (the seed) = an outcome row
#             <appr>:dry, dry_run=1, state done, with the files, every
#             statement and the exact command (mra_command apply; a
#             destructive file adds snapshot_command). No seam call.
#          4. on: a destructive file = mra_call snapshot, then snapshot_verify.
#             A non-zero rc = evidence {reason: no-snapshot (rc 4, the path
#             has no snapshot method) | snapshot-verify}, 0 apply calls, rc 1.
#             Then mra_call apply per file (rc 3 = async), then mra_call
#             verify (the ledger re-read is the verification query).
#          ONE APPLY PER FILE. The evidence and the entry sent: [{file, sha256,
#          state}] are PATCHed BEFORE each apply; a refused PATCH = no apply.
#          A file whose sha256 has an entry in any earlier row of this PR, in
#          any state but `refused` (the dispatch answered 4xx: not sent), is
#          never sent again: the row is dispatched, verify_result pending, and
#          the ledger answers later. A file that was sent and never landed
#          needs a person.
#          ONE FILE IN FLIGHT. An async apply (rc 3) ends the pass: the files
#          after it are evidence waiting, and a later tick sends the next one
#          when the ledger holds this one. A file of the list that an earlier
#          row sent and the ledger does not hold yet stops the pass too: the
#          run order of two dispatches is not guaranteed.
#          The statements are cut to fit the worker's evidence limit
#          (_mrm_bound); after an apply no failed PATCH makes the act fail.
#          Evidence {files, statements, destructive, row_counts (from the apply
#          answer's rows, null when async), verify_query, verify_result} is
#          PATCHed on the tick row BEFORE the act returns, so the tick's final
#          PATCH (done | dispatched | failed) lands after it. An async apply =
#          verify_result pending, rc 3 (dispatched).
# Knobs: staff.mr-red.migration_gate_checks (migration-gate),
# .apply_path.<project> (-), .authority.prod_apply (off), .gh_page_max (10),
# .unblock_tries (3), .unblock_repos.

# shellcheck source=bin/lib/gh-rest.sh
. "${H:-}/bin/lib/gh-rest.sh" 2>/dev/null || . "${LIBD:-}/lib/gh-rest.sh" 2>/dev/null
# shellcheck source=bin/lib/mr-red-unblock.sh
. "${H:-}/bin/lib/mr-red-unblock.sh" 2>/dev/null || . "${LIBD:-}/lib/mr-red-unblock.sh" 2>/dev/null
# shellcheck source=bin/lib/mr-red-apply.sh
. "${H:-}/bin/lib/mr-red-apply.sh" 2>/dev/null || . "${LIBD:-}/lib/mr-red-apply.sh" 2>/dev/null
if ! declare -F mmh_decide >/dev/null; then
  # shellcheck source=bin/lib/migration-hold.sh
  . "${H:-}/bin/lib/migration-hold.sh" 2>/dev/null || . "${LIBD:-}/lib/migration-hold.sh" 2>/dev/null
fi

_mrm_log() { if declare -F log >/dev/null; then log "migration: $*"; fi; }
# This tick's ledger answer for the item the match accepted (the approach runs
# in a subshell right after the match and reads it).
_MRM_FP=""; _MRM_V=""

# _mrm_gates — the gate check names, one a line.
_mrm_gates() {
  mrr_setting migration_gate_checks migration-gate \
    | tr ',' '\n' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//' | grep -v '^$'   # fallback migration-gate; row staff.mr-red.migration_gate_checks
}

# ── match ────────────────────────────────────────────────────────────────────
mrr_migration_match() {
  local it="${1:-}" slug n hd fp project ck gates c
  _MRM_FP=""; _MRM_V=""
  [ "$(jq -r '.class // ""' <<<"$it" 2>/dev/null)" = pr-red ] || return 1
  declare -F mru_repo_ok >/dev/null && declare -F mmh_decide >/dev/null || return 1
  slug=$(jq -r '.repo // ""' <<<"$it"); hd=$(jq -r '.head // ""' <<<"$it"); fp=$(jq -r '.fingerprint // ""' <<<"$it")
  n=$(jq -r '.target // "" | ltrimstr("#")' <<<"$it"); project=$(jq -r '.project // ""' <<<"$it")
  mru_repo_ok "$slug" || return 1
  [[ $hd =~ ^[0-9a-f]{40}$ ]] && [[ $n =~ ^[0-9]+$ ]] && [[ $fp =~ ^[0-9a-f]{64}$ ]] && [ -n "$project" ] || return 1
  ck=$(jq -r '.checks // [] | .[] | strings' <<<"$it" 2>/dev/null)
  [ -n "$ck" ] || return 1
  gates=$(_mrm_gates)
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    grep -qxF -- "$c" <<<"$gates" || return 1
  done <<<"$ck"
  mmh_decide "$project" "$slug" "$n" "$slug#$n" "$hd"
  case "${MMH_VERDICT:-}" in
    applied|missing) _MRM_FP=$fp; _MRM_V=$MMH_VERDICT; return 0 ;;
  esac
  _mrm_log "$slug#$n ledger answer ${MMH_VERDICT:-none} (${MMH_DETAIL:-}); observe"
  return 1
}

# _mrm_paths <project> <slug> <n> — the paths of the migrations the ledger does
# not hold (the names in MMH_NAMES), one a line, in the PR's file order.
# mmh_decide sets MMH_PATHS; a cache hit leaves it empty, so mmh_paths reads it.
# rc 1, nothing printed: no names, or a name with no path in the PR.
_mrm_paths() {
  local name path left=" ${MMH_NAMES:-} " out=""
  if [ -z "${MMH_PATHS:-}" ]; then mmh_paths "$1" "$2" "$3" || return 1; fi
  while IFS=$'\t' read -r name path; do
    [ -n "$name" ] && [ -n "$path" ] && [[ " ${MMH_NAMES:-} " == *" $name "* ]] || continue
    out+="$path"$'\n'; left=${left/" $name "/ }
  done <<<"${MMH_PATHS:-}"
  if [ -z "$out" ] || [ -n "${left//[[:space:]]/}" ]; then
    _mrm_log "$2#$3: no path for the missing migration(s) ${left:-(none named)}; no act"; return 1
  fi
  printf '%s' "$out"
}

# ── approach ─────────────────────────────────────────────────────────────────
mrr_migration_approach() {
  local it="${1:-}" fp slug hd n project base a sums list
  local -a ps
  fp=$(jq -r .fingerprint <<<"$it"); slug=$(jq -r .repo <<<"$it"); hd=$(jq -r .head <<<"$it")
  n=$(jq -r '.target | ltrimstr("#")' <<<"$it"); project=$(jq -r '.project // ""' <<<"$it")
  [ "$_MRM_FP" = "$fp" ] || return 1
  case "$_MRM_V" in
    applied) base="rerun:${hd:0:12}" ;;
    missing)
      list=$(_mrm_paths "$project" "$slug" "$n") || return 1
      mapfile -t ps <<<"$list"
      sums=$(mmh_head_sums "$slug" "$hd" "${ps[@]}") || return 1
      base="apply:$(LC_ALL=C sort <<<"$sums" | sha256sum | cut -c1-12)" ;;
    *) return 1 ;;
  esac
  a=$(mru_try "$fp" migration "$base") || return 1
  [ "$a" = spent ] && a="$base:spent"
  printf '%s\n' "$a"
}

# ── act ──────────────────────────────────────────────────────────────────────
mrr_migration_act() {
  local it="${1:-}" act="${2:-}" appr W rc
  appr=$(jq -r '.approach // ""' <<<"$act")
  case "$appr" in
    *:spent)
      mru_outcome "$it" migration "${appr%:spent}:declined" declined 0 '{"reason":"tries-spent"}' >/dev/null || return 1
      return 0 ;;
    rerun:*|apply:*) ;;
    *) return 1 ;;
  esac
  if ! declare -F gh_rest >/dev/null; then
    mru_outcome "$it" migration "$appr:nc" not-configured 0 '{"reason":"no-gh-rest"}' >/dev/null || return 1
    return 0
  fi
  W=$(mktemp -d "${TMPDIR:-/tmp}/mrr-migration.XXXXXX") || return 1
  rc=0
  case "$appr" in
    rerun:*) _mrm_rerun "$it" "$act" "$W" || rc=$? ;;
    apply:*) _mrm_apply "$it" "$act" "$appr" "$W" || rc=$? ;;
  esac
  rm -rf "$W"
  return "$rc"
}

# _mrm_runs <slug> <head> <out> — the head's check runs, one page answer a line.
_mrm_runs() {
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

# _mrm_patch <key> <evidence-json> — merge evidence into the tick row.
_mrm_patch() { mrr_action_patch "$1" "$(jq -nc --argjson e "$2" '{evidence_json: $e}')" >/dev/null; }

# _mrm_bound <evidence-json> — the evidence with its statements cut to fit, so
# the worker's EVIDENCE_MAX (16384, worker/jobs/src/routes/mr-red.js) never
# refuses the row. Over the room: destructive statements first, 200 characters
# each, as many as fit, plus the count and the sha256 of the full list.
_MRM_STM_ROOM=8000
_mrm_bound() {
  local sum
  if [ "$(jq '.statements | tojson | length' <<<"$1")" -le "$_MRM_STM_ROOM" ]; then printf '%s\n' "$1"; return 0; fi
  sum=$(jq -c .statements <<<"$1" | sha256sum | cut -d' ' -f1)
  jq -c --argjson room "$_MRM_STM_ROOM" --arg sum "$sum" '
    (.statements | length) as $n
    | .statements |= (sort_by(.destructive | not) | map(.sql |= .[0:200])
        | reduce .[] as $s ({o: [], l: 2}; ($s | tojson | length + 1) as $k | if .l + $k > $room then . else {o: (.o + [$s]), l: (.l + $k)} end) | .o)
    | . + {statements_cut: true, statements_total: $n, statements_sha256: $sum}' <<<"$1"
}

# _mrm_sent <slug> <n> — the sent entries of every row of this PR that may have
# reached the apply path, one JSON array, newest row first. It reads every page
# (the worker caps one at 100 rows). rc 1 = a page did not read, or the cursor
# did not move: a part of the list is never an answer.
_mrm_sent() {
  local out cur="" next one all=""
  while :; do
    out=$(mrr_actions_get "repo=$1&target=%23$2&lever=migration&limit=100${cur:+&cursor=$cur}") || return 1
    one=$(jq -ce 'if (.actions | type) != "array" then error("shape")
      else [.actions[].evidence.sent // [] | .[] | select(.state != "refused")] end' <<<"$out" 2>/dev/null) || return 1
    all+="$one"$'\n'
    next=$(jq -r '.next_cursor // ""' <<<"$out" 2>/dev/null) || return 1
    [ -n "$next" ] || break
    [ "$next" != "$cur" ] || return 1
    cur=$next
  done
  jq -sc 'add' <<<"$all"
}

_mrm_rerun() {
  local it="$1" act="$2" W="$3" slug hd key gates ids id rc ok="" bad=""
  slug=$(jq -r .repo <<<"$it"); hd=$(jq -r .head <<<"$it"); key=$(jq -r '.action_key // ""' <<<"$act")
  rc=0; _mrm_runs "$slug" "$hd" "$W/runs" || rc=$?
  [ "$rc" = 0 ] || { _mrm_log "check runs of $slug@${hd:0:12} did not read (rc=$rc)"; return 1; }
  gates=$(_mrm_gates | jq -Rsc 'split("\n") | map(select(. != ""))')
  ids=$(jq -r --argjson g "$gates" '.check_runs[]
      | select((.conclusion == "failure" or .conclusion == "timed_out") and (.name as $n | $g | index($n)))
      | ((.details_url // "") + " " + (.html_url // "")) | (capture("/actions/runs/(?<id>[0-9]+)")? | .id)' "$W/runs" 2>/dev/null | LC_ALL=C sort -u)
  if [ -z "$ids" ]; then
    _mrm_patch "$key" "$(jq -nc --arg n "${MMH_NAMES:-}" '{ledger: "applied", names: $n, reason: "no-gate-run"}')"
    return 1
  fi
  for id in $ids; do
    if gh_rest POST "repos/$slug/actions/runs/$id/rerun-failed-jobs" < /dev/null > /dev/null; then ok="$ok $id"; else bad="$bad $id"; fi
  done
  _mrm_patch "$key" "$(jq -nc --arg n "${MMH_NAMES:-}" --arg o "$ok" --arg b "$bad" '
    {ledger: "applied", names: $n, runs: ($o | split(" ") | map(select(. != "") | tonumber)),
     rerun_failed: ($b | split(" ") | map(select(. != "") | tonumber))}')" || return 1
  [ -z "$bad" ]
}

_mrm_apply() {
  local it="$1" act="$2" appr="$3" W="$4" slug hd n project key kind p rc st d i=0 files cmd scmd destr base out rows async=0 vq vres old sent='[]' sha list held='[]'
  local -a ps todo=()
  slug=$(jq -r .repo <<<"$it"); hd=$(jq -r .head <<<"$it"); n=$(jq -r '.target | ltrimstr("#")' <<<"$it")
  project=$(jq -r '.project // ""' <<<"$it"); key=$(jq -r '.action_key // ""' <<<"$act")

  # 1. the apply path of the project
  kind=$(mra_kind "$project")
  if [ "$kind" != workflow ]; then
    mru_outcome "$it" migration "$appr:nc" not-configured 0 "$(jq -nc --arg k "$kind" '{reason: "no-apply-path", kind: $k}')" >/dev/null || return 1
    return 0
  fi

  # 2. every statement of every missing file at the head, classified
  list=$(_mrm_paths "$project" "$slug" "$n") || return 1
  mapfile -t ps <<<"$list"
  : > "$W/stm.jsonl"; : > "$W/cmd"; : > "$W/scmd"
  for p in "${ps[@]}"; do
    i=$((i + 1))
    rc=0; GH_REASON=record-miss:mr-red-migration-file gh_rest GET "repos/$slug/contents/$p?ref=$hd" < /dev/null > "$W/c.json" || rc=$?
    [ "$rc" = 0 ] || { _mrm_log "$p at ${hd:0:12} did not read (rc=$rc)"; return 1; }
    jq -r 'if .encoding == "base64" and (.content | type) == "string" then .content else error("shape") end' "$W/c.json" 2>/dev/null \
      | base64 -d > "$W/f$i.sql" 2>/dev/null || { _mrm_log "$p at ${hd:0:12} did not decode"; return 1; }
    mru_sql_statements "$W/f$i.sql" > "$W/s$i" || return 1
    while IFS= read -r st; do
      [ -n "$st" ] || continue
      d=false; mru_sql_destructive "$st" && d=true
      jq -nc --arg f "$p" --arg s "$st" --argjson d "$d" '{file: $f, sql: $s, destructive: $d}' >> "$W/stm.jsonl"
    done < "$W/s$i"
    mra_command "$project" "$slug" apply "$(jq -nc --arg f "$p" --arg r "$hd" '{file: $f, ref: $r}')" >> "$W/cmd" || return 1
    if [ -n "$(jq -c --arg f "$p" 'select(.file == $f and .destructive)' "$W/stm.jsonl" 2>/dev/null)" ]; then
      mra_command "$project" "$slug" snapshot "$(jq -nc --arg f "$p" '{files: [$f]}')" >> "$W/scmd"
    fi
  done
  files=$(printf '%s\n' "${ps[@]}" | jq -Rsc 'split("\n") | map(select(. != ""))')
  destr=$(jq -sc 'any(.destructive)' "$W/stm.jsonl")
  cmd=$(cat "$W/cmd"); scmd=$(cat "$W/scmd")
  base=$(_mrm_bound "$(jq -nc --argjson f "$files" --slurpfile s "$W/stm.jsonl" --argjson d "$destr" '{files: $f, statements: $s, destructive: $d}')") || return 1

  # 3. authority off (the seed): a dry row with every statement and the command
  if [ "$(mrr_setting authority.prod_apply off)" != on ]; then   # row staff.mr-red.authority.prod_apply; fallback off
    mru_outcome "$it" migration "$appr:dry" done 1 "$(jq -c --arg c "$cmd" --arg sc "$scmd" '
      . + {reason: "authority-prod-apply-off", command: $c} + (if $sc == "" then {} else {snapshot_command: $sc} end)' <<<"$base")" >/dev/null || return 1
    return 0
  fi

  # 4. on: the files that no earlier row of this PR sent
  old=$(_mrm_sent "$slug" "$n") || { _mrm_log "the earlier applies of $slug#$n did not read; no apply"; return 1; }
  i=0
  for p in "${ps[@]}"; do
    i=$((i + 1)); sha=$(sha256sum < "$W/f$i.sql" | cut -d' ' -f1)
    st=$(jq -r --arg f "$p" --arg s "$sha" 'map(select(.file == $f and .sha256 == $s)) | first | .state // ""' <<<"$old")
    if [ -z "$st" ]; then todo+=("$p"$'\t'"$sha"); continue; fi
    [ "$st" = applied ] || async=1
    base=$(jq -c --arg f "$p" '.already_sent = ((.already_sent // []) + [$f])' <<<"$base")
  done
  #    one of them is still on its way to the ledger: the others wait for it
  if [ "$async" = 1 ]; then
    [ "${#todo[@]}" = 0 ] || held=$(printf '%s\n' "${todo[@]%%$'\t'*}" | jq -Rsc 'split("\n") | map(select(. != ""))')
    todo=()
  fi
  #    snapshot and verify before any destructive apply
  if [ "$destr" = true ] && [ "${#todo[@]}" -gt 0 ]; then
    rc=0; out=$(mra_call "$project" "$slug" snapshot "$(jq -nc --argjson f "$files" '{files: $f}')") || rc=$?
    if [ "$rc" = 0 ]; then
      rc=0; mra_call "$project" "$slug" snapshot_verify "$(jq -nc --argjson f "$files" --arg o "$out" '{files: $f, snapshot: ($o | fromjson? // $o)}')" > /dev/null || rc=$?
      [ "$rc" = 0 ] || { _mrm_patch "$key" "$(jq -c --argjson r "$rc" '. + {reason: "snapshot-verify", snapshot_verify_rc: $r}' <<<"$base")"; return 1; }
    else
      d=snapshot-verify; [ "$rc" = 4 ] && d=no-snapshot
      _mrm_patch "$key" "$(jq -c --arg w "$d" --argjson r "$rc" '. + {reason: $w, snapshot_rc: $r}' <<<"$base")"
      return 1
    fi
  fi
  : > "$W/rows"
  for p in ${todo[@]+"${todo[@]}"}; do
    if [ "$async" = 1 ]; then held=$(jq -c --arg f "${p%%$'\t'*}" '. + [$f]' <<<"$held"); continue; fi
    sha=${p#*$'\t'}; p=${p%%$'\t'*}
    sent=$(jq -c --arg f "$p" --arg s "$sha" '. + [{file: $f, sha256: $s, state: "sending"}]' <<<"$sent")
    _mrm_patch "$key" "$(jq -c --argjson s "$sent" '. + {sent: $s}' <<<"$base")" || { _mrm_log "the evidence of $slug#$n was refused; $p not applied"; return 1; }
    rc=0; out=$(mra_call "$project" "$slug" apply "$(jq -nc --arg f "$p" --arg r "$hd" '{file: $f, ref: $r}')") || rc=$?
    case "$rc" in
      0) st=applied; rows=$(jq -c '.rows // .row_counts // null | if (tojson | length) > 200 then "cut" else . end' <<<"$out" 2>/dev/null) || rows=null; [ -n "$rows" ] || rows=null ;;
      3) st=sent; async=1; rows=null ;;
      5) st=refused ;;
      *) st=unknown ;;
    esac
    sent=$(jq -c --arg t "$st" '.[-1].state = $t' <<<"$sent")
    if [ "$st" = refused ] || [ "$st" = unknown ]; then
      _mrm_patch "$key" "$(jq -c --argjson s "$sent" --arg f "$p" --argjson r "$rc" '. + {sent: $s, reason: "apply-failed", file: $f, apply_rc: $r}' <<<"$base")"
      return 1
    fi
    printf '%s\n' "$rows" >> "$W/rows"
  done
  rows=$(jq -sc . "$W/rows")
  vq=$(mra_command "$project" "$slug" verify "$(jq -nc --arg n "$n" --arg k "$slug#$n" --arg h "$hd" '{pr: $n, key: $k, head: $h}')") || vq=""
  rc=0; vres=pending
  if [ "$async" = 0 ]; then
    mra_call "$project" "$slug" verify "$(jq -nc --arg n "$n" --arg k "$slug#$n" --arg h "$hd" '{pr: $n, key: $k, head: $h}')" > /dev/null || rc=$?
    vres=applied; [ "$rc" = 0 ] || vres=not-applied
  fi
  # Everything is sent: a failed PATCH here is a log line, never a new try.
  _mrm_patch "$key" "$(jq -c --argjson s "$sent" --argjson r "$rows" --arg q "$vq" --arg v "$vres" --argjson w "$held" '
    . + {sent: $s, row_counts: $r, verify_query: $q, verify_result: $v} + (if $w == [] then {} else {waiting: $w} end)' <<<"$base")" \
    || _mrm_log "the final evidence of $slug#$n was not written (verify $vres)"
  [ "$async" = 0 ] || return 3
  [ "$rc" = 0 ]
}
