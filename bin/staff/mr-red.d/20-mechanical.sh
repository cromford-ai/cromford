# bin/staff/mr-red.d/20-mechanical.sh — Mr Red lever 2: mechanical fixes on a
# red approved PR (BH-9541, BH-9532.2). bin/staff/mr-red.sh sources it; the
# tick calls _match, _approach and _act, the pool calls _work.
# owner: BH-9532.2
#
# MATCH: an item of class pr-red, not held by a resolver claim, with no check
# in staff.mr-red.migration_gate_checks (BH-9532.3 owns that red), whose
# failed job logs were all read, and where one fix class detects. The first
# class that detects is the approach mech:<class>:
#   rerun      a failed job log line that is one of staff.mr-red.rerun_patterns
#              (a whole line; JSON array of regexes), or a stuck:<name> check.
#              ACT on the hub: POST .../actions/runs/<id>/rerun-failed-jobs, or
#              .../cancel for a stuck run (the next tick reruns it). No push.
#   plan-bind  `plan-diff-bind: changed-not-planned <path> <plan>` lines (the
#              rules-pack prefix; a planned-not-changed line never detects).
#              The fix adds each path under the plan's `## Files to touch`
#              in the section's own line format (mrr_mech_plan_line).
#   catalog    one of four lint lines, each regex copied from its lint:
#              state-paths  `UNCLASSIFIED state/<seg> (<who>)`
#                           (bin/pool-state-paths-lint.sh:111): a new
#                           catalog/state-paths.d/<n>-mr-red-<seg>.json.
#              escalate     `X1|X2: <tree>/ reads these outside its tree with no
#                           spa|worker row; add each to catalog/ci-batch-escalate.d/
#                           <TICKET>.tsv ...: <file> -> <path>`
#                           (tests/ci-plan-spa-worker.bh-4969-test.sh:176,178):
#                           rows in catalog/ci-batch-escalate.d/<KEY>.tsv.
#              prompt-markers `R1: catalog/prompt-markers.json does not pin the new
#                           heading` (tests/rules-fewest-tickets.bh-8739-test.sh:39):
#                           each `## ` heading the PR adds under rules/topics/
#                           goes into the "rules" array.
#              knob-row     `7 wired lanes read env knobs the registry does not
#                           carry: <lane>/<ENV> ...` (tests/lanes-registry-test.sh:387):
#                           catalog/lanes.d/<lane>.knobs.d/<ENV>.json, its default
#                           read from ${ENV:-<default>} in the lane's script.
#   sandbox    `scratch.sh: refusing to run as root next to live harness` and a
#              named suite (read at the head over REST) with exactly one line
#              that runs a tests/*.sh with no HARNESS_TEST_SANDBOX=1: the fix
#              prefixes that line.
#   lint-var   a line that matches a key of staff.mr-red.lint_exempt_markers
#              (JSON map, seed {}) and names <file>:<line> and a $VAR: the fix
#              appends that lint's own exemption marker to the line.
#   merge-main a mergeable:dirty check: git merge of the
#              PR's own base (origin/$MRF_BASE, main for most PRs) on the pool; a conflict goes to lever codefix (merge-conflict).
# Every class but rerun dispatches (mrr_dispatch, rc 3). WORK on the pool:
# mrf_work_start (still needed, a usable base, no hold; else declined), the
# checks red on the unfixed tree (else declined not-red-here), the tree cleaned of what that run wrote, the fix, a
# commit of the paths the class edited and no other, the checks green (else failed still-red, no
# push; a check that cannot run, before or after = failed check-could-not-run),
# a normal push while the row is still open (refused = push-rejected, not
# delivered = push-failed, which mrr_next_try tries again as <approach>:r<k>), PATCH done with verified_red_at and verified_green_at.
# The red/green commands come from fixed forms only (mrf_verify_cmds).
# Note: docs/notes/2026-11-28-BH-9541-mr-red-fix.md.
# shellcheck source=bin/lib/mr-red-fix.sh
. "${HARNESS:-${H:-}}/bin/lib/mr-red-fix.sh" 2>/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/../../lib/mr-red-fix.sh" 2>/dev/null || true
# shellcheck source=bin/lib/gh-rest.sh
command -v gh_rest >/dev/null 2>&1 || . "${HARNESS:-${H:-}}/bin/lib/gh-rest.sh" 2>/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/../../lib/gh-rest.sh" 2>/dev/null || true

# The transient signatures (whole lines). Fallback of the row staff.mr-red.rerun_patterns.
MRR_RERUN_FALLBACK='["The runner has received a shutdown signal.*",".*lost communication with the server.*","The operation was canceled\\.?","npm ERR! code ECONNRESET","fatal: unable to access .*: Connection reset by peer"]'

# mrr_mech_detect <item> — MRR_MECH_CLASS and MRR_MECH_DATA (JSON); rc 1 none.
mrr_mech_detect() {
  local it="$1" fp text pats d
  fp=$(jq -r '.fingerprint // ""' <<<"$it" 2>/dev/null)
  if [ -n "$fp" ] && [ "${MRR_MECH_FP:-}" = "$fp" ]; then [ -n "${MRR_MECH_CLASS:-}" ]; return; fi
  MRR_MECH_FP="$fp"; MRR_MECH_CLASS=""; MRR_MECH_DATA='{}'
  mrf_fixable "$it" || return 1
  text=$(mrf_log_text)
  # 1 rerun: a transient whole line in a failed run's own log, or a stuck run.
  pats=$(mrr_setting rerun_patterns "$MRR_RERUN_FALLBACK" 2>/dev/null)   # row staff.mr-red.rerun_patterns
  jq -e 'type == "array"' <<<"$pats" >/dev/null 2>&1 || pats=$MRR_RERUN_FALLBACK
  d=$(_mrr_rerun_runs "$it" "$pats")
  if [ -n "$d" ]; then MRR_MECH_CLASS=rerun; MRR_MECH_DATA=$d; return 0; fi
  # 2 plan-bind.
  d=$(sed -nE 's/^(.*[[:space:]])?plan-diff-bind: changed-not-planned ([^[:space:]]+) ([^[:space:]]+plan\.md)([[:space:]].*)?$/\2 \3/p' <<<"$text" \
      | awk '$1 ~ /^[A-Za-z0-9._\/-]+$/ && $1 !~ /\.\./ && $1 !~ /^\// && $2 ~ /^\.harness\/specs\/[A-Za-z0-9._-]+\/plan\.md$/' \
      | jq -Rsc 'split("\n") | map(select(. != "") | split(" ")) | if length == 0 then empty
                 else {plan: .[0][1], paths: (map(.[0]) | unique)} end')
  if [ -n "$d" ]; then MRR_MECH_CLASS=plan-bind; MRR_MECH_DATA=$d; return 0; fi
  # 3 catalog.
  for f in mrr_mech_catalog_state_paths mrr_mech_catalog_escalate mrr_mech_catalog_prompt_markers mrr_mech_catalog_knob_row; do
    d=$("$f" detect "$text")
    if [ -n "$d" ]; then MRR_MECH_CLASS=catalog; MRR_MECH_DATA=$d; return 0; fi
  done
  # 4 sandbox.
  d=$(_mrr_sandbox_detect "$it" "$text")
  if [ -n "$d" ]; then MRR_MECH_CLASS=sandbox; MRR_MECH_DATA=$d; return 0; fi
  # 5 lint-var.
  d=$(_mrr_lintvar_detect "$text")
  if [ -n "$d" ]; then MRR_MECH_CLASS=lint-var; MRR_MECH_DATA=$d; return 0; fi
  # 6 merge-main.
  d=$(jq -c '[.checks[]? | select(. == "mergeable:dirty")] | if length > 0 then {state: "dirty"} else empty end' <<<"$it")
  if [ -n "$d" ]; then MRR_MECH_CLASS=merge-main; MRR_MECH_DATA=$d; return 0; fi
  return 1
}

# _mrr_rerun_runs <item> <patterns> — {rerun:[run ids], cancel:[run ids]} or nothing.
_mrr_rerun_runs() {
  local it="$1" pats="$2" repo id run p re rerun=() cancel=()
  repo=$(jq -r .repo <<<"$it")
  re=$(jq -r 'map("(" + . + ")") | join("|")' <<<"$pats")
  while IFS=$'\t' read -r id run; do
    [[ $run =~ ^[0-9]+$ ]] || continue
    p=$(mrf_job_log "$repo" "$id") || continue
    sed -E 's/^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z //; s/^##\[error\]//; s/[[:space:]]+$//' "$p" | grep -xE "$re" >/dev/null && rerun+=("$run")   # reads to EOF: no SIGPIPE under pipefail
  done < <(jq -r '.failed_runs[]? | select(.conclusion != "stuck") | "\(.id)\t\(.run_id // "")"' <<<"$it")
  while IFS= read -r run; do [[ $run =~ ^[0-9]+$ ]] && cancel+=("$run"); done \
    < <(jq -r '.failed_runs[]? | select(.conclusion == "stuck") | .run_id // empty' <<<"$it")
  [ "${#rerun[@]}" -gt 0 ] || [ "${#cancel[@]}" -gt 0 ] || return 0
  jq -nc '{rerun: ($ARGS.positional | map(select(startswith("r:")) | ltrimstr("r:") | tonumber) | unique),
           cancel: ($ARGS.positional | map(select(startswith("c:")) | ltrimstr("c:") | tonumber) | unique)}' \
    --args ${rerun[@]+"${rerun[@]/#/r:}"} ${cancel[@]+"${cancel[@]/#/c:}"}
}

# _mrr_sandbox_detect <item> <text> — {suite, line} or nothing.
_mrr_sandbox_detect() {
  local it="$1" text="$2" repo head s t cands=() n
  grep -qF 'scratch.sh: refusing to run as root next to live harness' <<<"$text" || return 0
  repo=$(jq -r .repo <<<"$it"); head=$(jq -r .head <<<"$it")
  t=$(mktemp "${TMPDIR:-/tmp}/mrr-sbx.XXXXXX") || return 0
  while IFS= read -r s; do
    _mrf_path_ok "$s" || continue
    GH_REASON=backstop gh_rest GET "repos/$repo/contents/$s?ref=$head" > "$t" 2>/dev/null || continue
    while IFS= read -r n; do cands+=("$s:$n"); done < <(jq -r '.content // "" | @base64d' "$t" 2>/dev/null | _mrr_sandbox_lines)
  done < <(grep -oE '(^|[^A-Za-z0-9._/-])tests/[A-Za-z0-9._/-]+\.sh' <<<"$text" | grep -oE 'tests/.*' | sort -u)
  rm -f "$t"
  [ "${#cands[@]}" = 1 ] || return 0
  jq -nc --arg s "${cands[0]%:*}" --argjson n "${cands[0]##*:}" '{kind: "sandbox", suite: $s, line: $n}'
}
# _mrr_sandbox_lines — stdin a suite; the numbers of the lines that run a
# tests/*.sh with bash or sh and set no HARNESS_TEST_SANDBOX.
_mrr_sandbox_lines() {
  awk '/^[[:space:]]*#/ { next }
       /(^|[;&|[:space:]])(bash|sh)[[:space:]]+["'"'"']?[^[:space:]]*tests\/[A-Za-z0-9._\/-]+\.sh/ && !/HARNESS_TEST_SANDBOX=/ { print NR }'
}

# _mrr_lintvar_detect <text> — {file, line, var, marker} or nothing.
_mrr_lintvar_detect() {
  local text="$1" map key marker hit
  map=$(mrr_setting lint_exempt_markers '{}' 2>/dev/null)   # fallback {}; row staff.mr-red.lint_exempt_markers
  jq -e 'type == "object" and length > 0' <<<"$map" >/dev/null 2>&1 || return 0
  while IFS=$'\t' read -r key marker; do
    [ -n "$key" ] && [ -n "$marker" ] || continue
    hit=$(grep -E -- "$key" <<<"$text" 2>/dev/null | grep -E '\$\{?[A-Za-z_][A-Za-z0-9_]*\}?' \
          | grep -oE '(^|[[:space:]])[A-Za-z0-9._/-]+:[0-9]+:' | head -1 | tr -d ' \t')
    [ -n "$hit" ] || continue
    hit=${hit%:}
    _mrf_path_ok "${hit%:*}" || continue
    jq -nc --arg f "${hit%:*}" --argjson l "${hit##*:}" --arg m "$marker" \
      --arg v "$(grep -E -- "$key" <<<"$text" | grep -oE '\$\{?[A-Za-z_][A-Za-z0-9_]*\}?' | head -1)" \
      '{kind: "lint-var", file: $f, line: $l, var: $v, marker: $m, guard_exempt: true}'
    return 0
  done < <(jq -r 'to_entries[] | select((.value | type) == "string") | "\(.key)\t\(.value)"' <<<"$map")
}

# ── the four catalog classes: <fn> detect <text> | <fn> fix <wt> <data> <key> ──
mrr_mech_catalog_state_paths() {
  case "$1" in
    detect) sed -nE 's/^(.*[[:space:]])?UNCLASSIFIED state\/([A-Za-z0-9_.-]+) \((.*)\)[[:space:]]*$/\2\t\3/p' <<<"$2" \
              | jq -Rsc 'split("\n") | map(select(. != "") | split("\t") | {seg: .[0], who: .[1]}) | unique_by(.seg)
                         | if length == 0 then empty else {kind: "state-paths", segs: .} end' ;;
    fix)
      local wt="$2" data="$3" key="$4" seg who n f
      n=$(printf '%s' "$key" | tr -cd '0-9'); [ -n "$n" ] || return 1
      while IFS=$'\t' read -r seg who; do
        f="$wt/catalog/state-paths.d/$n-mr-red-$(printf '%s' "$seg" | tr 'A-Z_' 'a-z-' | tr -cd 'a-z0-9.-').json"
        mkdir -p "${f%/*}" || return 1
        jq -nc --arg s "$seg" --arg w "$who" --arg k "$key" \
          '{path: $s, class: "box-local", authority: "\($w) (\($k); row added by Mr Red)",
            note: "state/\($s)/ written by \($w). Class box-local: machine-local, never carried. Mr Red added this row for the lint; the lead review confirms the class."}' \
          | { printf '[\n    '; cat; printf ']\n'; } > "$f" || return 1
      done < <(jq -r '.segs[] | "\(.seg)\t\(.who)"' <<<"$data")
      return 0 ;;
  esac
}
mrr_mech_catalog_escalate() {
  case "$1" in
    detect)
      awk '
        match($0, /X[12]: (console-ui|worker\/jobs)\/ reads these outside its tree with no (spa|worker) row; add each to catalog\/ci-batch-escalate\.d\/<TICKET>\.tsv \(a new file named for your ticket\): /) {
          kind = ($0 ~ /with no spa row/) ? "spa" : "worker"; rest = substr($0, RSTART + RLENGTH); on = 1
          if (rest ~ /^[^ ]+ -> [^ ]+$/) print kind "\t" rest; next }
        on && /^[^ ]+ -> [^ ]+$/ { print kind "\t" $0; next }
        { on = 0 }' <<<"$2" \
        | jq -Rsc 'split("\n") | map(select(. != "") | split("\t") | {kind: .[0], from: (.[1] | split(" -> ")[0]), path: (.[1] | split(" -> ")[1])})
                   | map(select(.path | test("^[A-Za-z0-9._/-]+$") and (contains("..") | not)))
                   | if length == 0 then empty else {kind: "escalate", rows: (unique_by(.path))} end' ;;
    fix)
      local wt="$2" data="$3" key="$4" f k p from
      [[ $key =~ ^[A-Za-z0-9-]+$ ]] || return 1
      f="$wt/catalog/ci-batch-escalate.d/$key.tsv"
      mkdir -p "${f%/*}" || return 1
      [ -s "$f" ] || printf '# %s: cross-tree reads the CI plan lint named (rows added by Mr Red).\n' "$key" > "$f"
      while IFS=$'\t' read -r k p from; do
        grep -qP "^\Q$p\E\t" "$f" 2>/dev/null && continue
        printf '%s\t%s\t%s reads it from outside its tree (%s, Mr Red)\n' "$p" "$k" "$from" "$key" >> "$f"
      done < <(jq -r '.rows[] | "\(.kind)\t\(.path)\t\(.from)"' <<<"$data")
      return 0 ;;
  esac
}
mrr_mech_catalog_prompt_markers() {
  case "$1" in
    detect) grep -qE '(^|[[:space:]])R1: catalog/prompt-markers\.json does not pin the new heading' <<<"$2" \
              && printf '{"kind":"prompt-markers"}\n' ;;
    fix)
      local wt="$2" f h added=0
      f="$wt/catalog/prompt-markers.json"
      [ -s "$f" ] || return 1
      while IFS= read -r h; do
        jq -e --arg h "$h" '[.. | strings] | index($h) != null' "$f" >/dev/null 2>&1 && continue
        # A new line after the last entry of "rules", in the file's own layout.
        awk -v line="    $(jq -Rn --arg h "$h" '$h')" '
          /^  "rules": \[/ { inr = 1 }
          inr && /^  \],?$/ { sub(/[[:space:]]*$/, ",", prev); print prev; print line; prev = $0; inr = 0; held = 1; next }
          { if (NR > 1) print prev; prev = $0 }
          END { print prev }' "$f" > "$f.new" && jq -e . "$f.new" >/dev/null 2>&1 && mv -f "$f.new" "$f" || { rm -f "$f.new"; return 1; }
        added=$((added + 1))
      done < <(git -C "$wt" diff "origin/$MRF_BASE...HEAD" -- rules/topics/ 2>/dev/null | sed -n 's/^+\(## .*\)$/\1/p')
      [ "$added" -gt 0 ] ;;
  esac
}
mrr_mech_catalog_knob_row() {
  case "$1" in
    detect) sed -nE 's/^(.*[[:space:]])?7 wired lanes read env knobs the registry does not carry:(( [A-Za-z0-9_.-]+\/[A-Z][A-Z0-9_]+)+)[[:space:]]*$/\2/p' <<<"$2" \
              | tr ' ' '\n' | jq -Rsc 'split("\n") | map(select(. != "") | split("/") | {lane: .[0], env: .[1]}) | unique
                                      | if length == 0 then empty else {kind: "knob-row", pairs: .} end' ;;
    fix)
      local wt="$2" data="$3" key="$4" lane env script def f
      while IFS=$'\t' read -r lane env; do
        [[ $lane =~ ^[A-Za-z0-9_.-]+$ ]] && [[ $env =~ ^[A-Z][A-Z0-9_]+$ ]] || return 1
        script=$(jq -r '.script // ""' "$wt/catalog/lanes.d/$lane.json" 2>/dev/null)
        _mrf_path_ok "$script" && [ -f "$wt/$script" ] || return 1
        def=$(grep -oE "\\\$\\{$env:-[^}]*\\}" "$wt/$script" | head -1) || return 1
        def=${def#*:-}; def=${def%\}}
        f="$wt/catalog/lanes.d/$lane.knobs.d/$env.json"
        mkdir -p "${f%/*}" || return 1
        jq -n --arg e "$env" --arg s "$script" --arg d "$def" --arg k "$key" '
          {env: $e, read_in: $s, type: (if ($d | test("^[0-9]+$")) then "int" else "string" end),
           default: (if ($d | test("^[0-9]+$")) then ($d | tonumber) else $d end), required: false,
           note: "\($k). Read as ${\($e):-\($d)} in \($s). Mr Red added this row for the lanes registry lint; the lead review checks the note."}' \
          > "$f" || return 1
      done < <(jq -r '.pairs[] | "\(.lane)\t\(.env)"' <<<"$data")
      return 0 ;;
  esac
}

# mrr_mech_plan_line <plan-file> <path> — add <path> under `## Files to touch`
# in the format of the section's last entry line. rc 0 written or already
# named; rc 1 no section or no entry line with a path.
mrr_mech_plan_line() {
  local plan="$1" path="$2"
  [ -f "$plan" ] && _mrf_path_ok "$path" || return 1
  awk -v P="$path" '
    function pathtok(s,   r) { return match(s, /[A-Za-z0-9_.-]+(\/[A-Za-z0-9_.<>*-]+)+\/?/) }
    { L[NR] = $0 }
    /^## / { if (insec) { insec = 0; endsec = NR } if ($0 ~ /^## Files to touch[[:space:]]*$/) { insec = 1; start = NR } next }
    insec && /^ ?([-*+][ \t]|[0-9]+[.)][ \t]|\|)/ && !/^ ?\|[- :|]+$/ && pathtok($0) { tpl = NR }
    insec { s = $0; while (match(s, /[A-Za-z0-9_.-]+(\/[A-Za-z0-9_.<>*-]+)+/)) { if (substr(s, RSTART, RLENGTH) == P) named = 1; s = substr(s, RSTART + RLENGTH) } }
    END {
      if (!start || !tpl) exit 1
      if (!named) {
        t = L[tpl]; pathtok(t); pre = substr(t, 1, RSTART - 1); post = substr(t, RSTART + RLENGTH)
        cq = (substr(post, 1, 1) == "`") ? "`" : ""
        rest = substr(post, length(cq) + 1)
        if (t ~ /^ ?\|/) { n = gsub(/\|/, "|", rest); tail = ""; for (i = 0; i < n; i++) tail = tail " |"; new = pre P cq tail }
        else {
          if (match(pre, /[0-9]+/) && pre ~ /^ ?[0-9]+[.)]/) pre = substr(pre, 1, RSTART - 1) (substr(pre, RSTART, RLENGTH) + 1) substr(pre, RSTART + RLENGTH)
          new = pre P cq ((rest ~ /\(/) ? " (edit)" : "")
        }
      }
      for (i = 1; i <= NR; i++) { print L[i]; if (!named && i == tpl) print new }
    }' "$plan" > "$plan.new" || { rm -f "$plan.new"; return 1; }
  mv -f "$plan.new" "$plan"
}

mrr_mechanical_match() { command -v mrf_reoffer >/dev/null 2>&1 && mrf_reoffer "$1"; mrr_mech_detect "$1"; }
mrr_mechanical_approach() { mrr_mech_detect "$1" && printf 'mech:%s\n' "$MRR_MECH_CLASS"; }

mrr_mechanical_act() {
  local it="$1" act="$2" key repo id rc=0 pay
  mrr_mech_detect "$it" || return 1
  key=$(jq -r .action_key <<<"$act"); repo=$(jq -r .repo <<<"$it")
  if [ "$MRR_MECH_CLASS" = rerun ]; then
    for id in $(jq -r '.rerun[]' <<<"$MRR_MECH_DATA"); do gh_rest POST "repos/$repo/actions/runs/$id/rerun-failed-jobs" >/dev/null || rc=1; done
    for id in $(jq -r '.cancel[]' <<<"$MRR_MECH_DATA"); do gh_rest POST "repos/$repo/actions/runs/$id/cancel" >/dev/null || rc=1; done
    # job_ids: a rerun keeps its run id and gets new job ids (mrr_next_try reads them).
    mrf_patch "$key" "" "$(jq -c --argjson i "$it" '{fix_class: "rerun", job_ids: [$i.failed_runs[]?.id | select(. != null)]} + .' <<<"$MRR_MECH_DATA")" || true
    return "$rc"
  fi
  pay=$(jq -c --arg k "$key" --arg a "$(jq -r .approach <<<"$act")" --argjson d "$MRR_MECH_DATA" '
    {lever: "mechanical", action_key: $k, approach: $a, fix: $d, project, repo, target, target_kind: (.target_kind // "pr"),
     fingerprint, head, head_ref, head_repo, base, checks, failed_runs, ticket}' <<<"$it") || return 1
  mrf_dispatch mechanical "$pay"; rc=$?
  case "$rc" in 0|3) return 3 ;; *) return 1 ;; esac
}

# mrr_mechanical_work <payload> — one payload in a subshell (its worktree goes
# on its EXIT), then the queued rows of the same repo (mrf_drain).
mrr_mechanical_work() { local pay; if pay=$(mrf_payload "$1"); then ( _mrr_mech_work1 "$pay" ); fi; mrf_drain "$1"; return 0; }
_mrr_mech_work1() {
  local pay="$1" key class data cmds red_at green_at out sha pid ref files tk res
  key=$(jq -r .action_key <<<"$pay"); class=$(mrr_approach_base "$(jq -r '.approach | ltrimstr("mech:")' <<<"$pay")")
  data=$(jq -c '.fix // {}' <<<"$pay"); ref=$(jq -r '.head_ref // ""' <<<"$pay")
  tk=$(jq -r '.ticket // ("PR-" + (.target | ltrimstr("#")))' <<<"$pay")
  mrf_work_start "$pay" || return 0
  mrf_item_logs "$pay"
  if [ "$class" = merge-main ]; then _mrr_merge_main "$pay"; return 0; fi
  cmds="$MRF_WTD/cmds"
  case "$class" in catalog) mrf_verify_cmds "$MRF_WT" "catalog-$(jq -r .kind <<<"$data")" > "$cmds" ;; *) mrf_verify_cmds "$MRF_WT" "$class" > "$cmds" ;; esac
  [ -s "$cmds" ] || { mrf_patch "$key" declined '{"why":"no-repro-command"}'; return 0; }
  MRF_CHECK_OUT="$MRF_WTD/check.out"
  res=$(mrf_run_checks "$MRF_WT" "$cmds")
  [ "$res" != norun ] || { mrf_norun_row "$key" "$(jq -nc --arg c "$class" '{fix_class: $c}')"; return 0; }
  [ "$res" = red ] || { mrf_patch "$key" declined '{"why":"not-red-here"}'; return 0; }
  red_at=$(mrf_now)
  # On a clean tree: a file the red run wrote is not an edit of the class.
  if ! mrf_tree_clean "$MRF_WT" || ! _mrr_apply "$class" "$data" "$tk"; then mrf_patch "$key" failed '{"why":"fix-not-applicable"}' "$red_at"; return 0; fi
  mrf_dirt "$MRF_WT" | cut -f2- > "$MRF_WTD/files"
  files=$(jq -Rsc 'split("\n") | map(select(. != ""))' "$MRF_WTD/files")
  [ "$files" != '[]' ] || { mrf_patch "$key" failed '{"why":"fix-not-applicable"}' "$red_at"; return 0; }
  out=$(mrf_stage "$MRF_WT" < "$MRF_WTD/files" && mrf_commit "$MRF_WT" "mr-red: $class fix for $(jq -r '.checks[0] // ""' <<<"$pay")" "$key") \
    || { mrf_patch "$key" failed '{"why":"commit-failed"}' "$red_at"; return 0; }
  read -r sha pid <<<"$out"
  res=$(mrf_run_checks "$MRF_WT" "$cmds")
  [ "$res" != norun ] || { mrf_norun_row "$key" "$(jq -nc --arg c "$class" --arg p "$pid" '{fix_class: $c, patch_id: $p}')" "$red_at"; return 0; }
  if [ "$res" != green ]; then
    # fallback 2000; row staff.mr-red.evidence_output_chars
    mrf_patch "$key" failed "$(jq -nc --arg c "$class" --arg p "$pid" --rawfile o "$MRF_CHECK_OUT" --argjson oc "$(_mrf_knob evidence_output_chars 2000)" '{why: "still-red", fix_class: $c, patch_id: $p, output: ($o | .[0:$oc])}')" "$red_at"
    return 0
  fi
  green_at=$(mrf_now)
  mrf_row_open "$pay" "$red_at" "$green_at" || return 0
  if ! mrf_push "$MRF_WT" "$ref" "$(jq -r .head <<<"$pay")"; then
    mrf_patch "$key" failed "$(jq -nc --arg w "$(_mrr_mech_push_why)" --arg c "$class" --arg p "$pid" '{why: $w, fix_class: $c, patch_id: $p}')" "$red_at" "$green_at"
    return 0
  fi
  mrf_patch "$key" done "$(jq -nc --arg c "$class" --arg p "$pid" --arg s "$sha" --argjson f "$files" --argjson d "$data" \
    '{fix_class: $c, patch_id: $p, pushed_sha: $s, files: $f} + (if $d.guard_exempt then {guard_exempt: true} else {} end)')" "$red_at" "$green_at"
  return 0
}

# _mrr_mech_push_why — after a failed push: the remote said no (final), or the
# push did not get there (transient, so mrr_next_try gives it another try).
_mrr_mech_push_why() { if mrf_push_refused; then echo push-rejected; else echo push-failed; fi; }

# _mrr_apply <class> <data> <ticket-key> — the fix in $MRF_WT.
_mrr_apply() {
  local class="$1" data="$2" tk="$3" p plan f n
  case "$class" in
    plan-bind)
      plan=$(jq -r .plan <<<"$data")
      _mrf_path_ok "$plan" && [ -f "$MRF_WT/$plan" ] || return 1
      while IFS= read -r p; do mrr_mech_plan_line "$MRF_WT/$plan" "$p" || return 1; done < <(jq -r '.paths[]' <<<"$data") ;;
    catalog) "mrr_mech_catalog_$(jq -r '.kind | gsub("-"; "_")' <<<"$data")" fix "$MRF_WT" "$data" "$tk" ;;
    sandbox)
      f=$(jq -r .suite <<<"$data"); n=$(jq -r .line <<<"$data")
      _mrf_path_ok "$f" && [ -f "$MRF_WT/$f" ] && [[ $n =~ ^[0-9]+$ ]] || return 1
      [ "$(_mrr_sandbox_lines < "$MRF_WT/$f")" = "$n" ] || return 1
      sed -i -E "${n}s/(^|[;&|[:space:]])(bash|sh)([[:space:]])/\\1HARNESS_TEST_SANDBOX=1 \\2\\3/" "$MRF_WT/$f" ;;
    lint-var)
      f=$(jq -r .file <<<"$data"); n=$(jq -r .line <<<"$data")
      _mrf_path_ok "$f" && [ -f "$MRF_WT/$f" ] && [[ $n =~ ^[0-9]+$ ]] || return 1
      awk -v n="$n" -v m="$(jq -r .marker <<<"$data")" 'NR == n && index($0, m) == 0 { $0 = $0 " " m } { print }' "$MRF_WT/$f" > "$MRF_WT/$f.new" \
        && cat "$MRF_WT/$f.new" > "$MRF_WT/$f" && rm -f "$MRF_WT/$f.new" ;;
    *) return 1 ;;
  esac
}

# _mrr_merge_main <payload> — red: the PR's base is not in the head. A clean
# merge, the failing checks green, a normal push. A conflict: failed
# merge-conflict, and one codefix row dispatched with approach merge-conflict.
_mrr_merge_main() {
  local pay="$1" key ref red_at green_at sha pid cmds id=() ck ckey res=green
  key=$(jq -r .action_key <<<"$pay"); ref=$(jq -r '.head_ref // ""' <<<"$pay")
  if git -C "$MRF_WT" merge-base --is-ancestor "origin/$MRF_BASE" HEAD 2>/dev/null; then
    mrf_patch "$key" declined '{"why":"not-red-here"}'; return 0
  fi
  red_at=$(mrf_now)
  [ -n "$(git -C "$MRF_WT" config user.email 2>/dev/null)" ] || id=(-c user.name="Mr Red" -c user.email=mr-red@localhost)
  if ! mrf_git_auth "$MRF_SLUG" git -C "$MRF_WT" ${id[@]+"${id[@]}"} merge -q --no-edit -m "Merge origin/$MRF_BASE (Mr Red)" -m "Mr-Red-Action: $key" "origin/$MRF_BASE" >/dev/null 2>&1; then
    git -C "$MRF_WT" merge --abort >/dev/null 2>&1
    mrf_patch "$key" failed "$(jq -nc --arg b "$MRF_BASE" '{why: "merge-conflict", fix_class: "merge-main", base: $b}')" "$red_at"
    ck=$(jq -c '{lever: "codefix", target, fingerprint, repo, project, target_kind: (.target_kind // "pr"), approach: "merge-conflict",
                 state: "started", dry_run: 0, red_check: (.checks[0] // null), evidence_json: {head, checks, why: "merge-conflict from mechanical"}}' <<<"$pay")
    # A row that exists is the hub's or an earlier run's: never dispatched twice, never opened again.
    ckey=$(mrr_action_post "$ck" | jq -er 'select(.ok == true and .existing == false) | .action.action_key' 2>/dev/null) || return 0
    mrf_dispatch codefix "$(jq -c --arg k "$ckey" '. + {lever: "codefix", action_key: $k, approach: "merge-conflict"} | del(.fix)' <<<"$pay")"
    case $? in
      0|3) mrf_patch "$ckey" dispatched '{"act_rc":3,"from":"mechanical"}' ;;
      *) mrf_patch "$ckey" dispatch-failed '{"from":"mechanical"}' ;;
    esac
    return 0
  fi
  sha=$(git -C "$MRF_WT" rev-parse HEAD); pid=$(git -C "$MRF_WT" diff HEAD^1 HEAD | git patch-id --stable | cut -d' ' -f1)
  # An unread job log leaves the command list short: that is not "no command".
  [ "${MRF_LOGS_OK:-0}" = 1 ] || { mrf_patch "$key" failed "$(jq -nc --arg b "$MRF_BASE" '{why: "logs-unread", fix_class: "merge-main", base: $b}')" "$red_at"; return 0; }
  cmds="$MRF_WTD/cmds"; mrf_verify_cmds "$MRF_WT" merge-main > "$cmds"
  MRF_CHECK_OUT="$MRF_WTD/check.out"
  [ ! -s "$cmds" ] || res=$(mrf_run_checks "$MRF_WT" "$cmds")
  [ "$res" != norun ] || { mrf_norun_row "$key" "$(jq -nc --arg p "${pid:-none}" --arg b "$MRF_BASE" '{fix_class: "merge-main", patch_id: $p, base: $b}')" "$red_at"; return 0; }
  if [ "$res" != green ]; then
    mrf_patch "$key" failed "$(jq -nc --arg p "${pid:-none}" --arg b "$MRF_BASE" '{why: "still-red", fix_class: "merge-main", patch_id: $p, base: $b}')" "$red_at"; return 0
  fi
  # No command = no check ran: verified_green_at stays empty and the row says so.
  if [ -s "$cmds" ]; then green_at=$(mrf_now); else green_at=""; fi
  mrf_row_open "$pay" "$red_at" "$green_at" || return 0
  if ! mrf_push "$MRF_WT" "$ref" "$(jq -r .head <<<"$pay")"; then
    mrf_patch "$key" failed "$(jq -nc --arg w "$(_mrr_mech_push_why)" --arg b "$MRF_BASE" '{why: $w, fix_class: "merge-main", base: $b}')" "$red_at" "$green_at"; return 0
  fi
  mrf_patch "$key" done "$(jq -nc --arg p "${pid:-none}" --arg s "$sha" --arg g "$green_at" --arg b "$MRF_BASE" '{fix_class: "merge-main", patch_id: $p, pushed_sha: $s, base: $b}
     + (if $g == "" then {green_check: "none: no red/green command for this item"} else {} end)')" "$red_at" "$green_at"
}
