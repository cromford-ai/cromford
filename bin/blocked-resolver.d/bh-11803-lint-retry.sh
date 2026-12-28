# shellcheck shell=bash
# bin/blocked-resolver.d/bh-11803-lint-retry.sh — a fix round whose ONLY red is
# a pre-push lint goes back to its own agent session with the exact finding
# lines, before anything is pushed (slice C1 of BH-11803; BH-11899). A resolver
# fragment: bin/blocked-resolver.sh sources it, never run.
#
# The build's pre-push gate has this loop (bin/lib/rb/pr.sh). A fix round did
# not: a red rules pack or red fast lints ended the round, and the next round
# bought a whole new agent call for a finding of one line.
#
# br_fix_round (config/blocked-resolver.d/5200-br-preflight-after-push.txt)
# calls, one line each:
#   brlr_retry <p> <ck> <wt> <verify-out>
#       after the verify block. Reads br_fix_round's locals by dynamic scope
#       (rc lease mref br fix_model gienv vkg) and may set its vrc. When
#       brlr_only_lint_red says yes, the agent's rc is 0 and the tree is one the
#       driver would push but for the lint, it runs up to prepush.fix_rounds
#       agent calls (bin/lib/prepush-rounds.sh), each followed by the two lints
#       on the new HEAD. The result is a new <verify-out>:
#         green            the lint lines, then the rest of the verify (brlr_tail)
#         could-not-run    the lint lines with REQUIRED_COULD_NOT_RUN: refused
#         red at the bound, prepush.at_bound = block: the red line, refused
#         red at the bound, push: the first red line of each lint becomes
#                          `<WORD>_EXIT: at-bound-push (was 1)`, then the rest
#                          of the verify. Any other red still refuses the push.
#       Not enough verify budget for a call: the red line, refused; the bound
#       was not reached. Always rc 0.
#   brlr_after_push <p> <ck> <pr-url> <head>
#       after a push that landed. Nothing unless the head was pushed red at the
#       bound. Then one PR comment, one PREPUSH-RED-PUSHED line in
#       logs/prepush-gate.log and one prepush-red stage event on its own job row
#       (the counter, GET /api/prepush-red/count). Each is fail-open: one say
#       line, never a change of the push result.
# frpk_round_brief (bh-10018-fixround-pack.sh) calls:
#   brlr_plan_paths_brief       prompts/fix-round.d/plan-paths.md for the brief
# Used inside:
#   brlr_only_lint_red <verify-out>     rc 0: a lint is the only red
#   brlr_ids <p> <ck> "<id> [<id>]"     `rules-pack [<component>,...], fast-lints [<suite>,...]`
#   brlr_tail <p> <ck> <wt> <out> [gates]   the driver's verify steps after the
#       lints; `gates` = only the two steps a red lint made the driver skip
#
# State, per round, cleared at the start of each retry: $ST/<p>/<ck>.lint-retry/
#   verify-first.txt, gate-<r>.txt (the brief's findings), run-<r>.txt (the
#   call), lints.txt, uncommitted.patch.
# Look for `LINT-RETRY` in logs/blocked-resolver.log.
# Knob: BR_LINT_RETRY_MIN_S (catalog/lanes.d/blocked-resolver.knobs.d/BR_LINT_RETRY_MIN_S.json).
# Rows: prepush.fix_rounds, prepush.at_bound, run_build.verify.fix_timeout_s.
# Test: tests/br-lint-retry.bh-11899-test.sh.

# _brlr_red <file> — the lint ids whose FIRST exit line is 1, space separated.
# The first line decides: unit output can print the same words later.
_brlr_red() {
  local ids=""
  [ "$(grep -m1 '^RULES_PACK_EXIT: ' "$1" 2>/dev/null)" = "RULES_PACK_EXIT: 1" ] && ids="rules-pack"
  [ "$(grep -m1 '^FAST_LINTS_EXIT: ' "$1" 2>/dev/null)" = "FAST_LINTS_EXIT: 1" ] && ids="${ids:+$ids }fast-lints"
  printf '%s' "$ids"
}

brlr_only_lint_red() {
  [ -r "${1:-}" ] && [ -n "$(_brlr_red "$1")" ] || return 1
  grep -qE '^(TYPECHECK|UNIT|CLOSURE_LINT)_EXIT: [1-9]|^CI_LOCAL_EXIT: 1|SELECTION_GATE_EXIT: 1|^VERIFY_TIMEOUT: |^REQUIRED_COULD_NOT_RUN: |^REPRO_EXIT: (still-red|could-not-run)' "$1" && return 1   # other-red
  return 0
}

# _brlr_findings <p> <ck> <id> — the findings file of one lint.
_brlr_findings() { printf '%s' "$ST/$1/$2.$3/findings.txt"; }

brlr_ids() {
  local id f names out=""
  for id in $3; do
    f=$(_brlr_findings "$1" "$2" "$id")
    case "$id" in
      rules-pack) names=$(sed -nE 's/^([A-Za-z0-9_.-]+): .*/\1/p' "$f" 2>/dev/null) ;;
      *)          names=$(sed -nE 's/^fast-lints: done ([^ ]+) rc=[1-9].*/\1/p' "$f" 2>/dev/null) ;;
    esac
    names=$(printf '%s\n' "$names" | sed '/^$/d' | LC_ALL=C sort -u | paste -sd, -)
    out="${out:+$out, }$id${names:+ [$names]}"
  done
  printf '%s' "$out"
}

brlr_plan_paths_brief() {
  command -v _pprd_plan_paths >/dev/null 2>&1 || . "${H:-}/bin/lib/prepush-rounds.sh" 2>/dev/null
  command -v _pprd_plan_paths >/dev/null 2>&1 || return 0
  printf '\n\n'
  HARNESS="${H:-}" _pprd_plan_paths
}

# _brlr_session <p> <ck> <wt> <dir> — the round's agent session when it can take
# one more turn, else nothing. A session file older than the worktree belongs to
# an earlier round (a verify-only retry makes no agent call), whose tree is gone.
_brlr_session() {
  local run="$ST/$1/$2.fix-run.txt" d="$4" f
  [ -s "$run.session" ] && [ "$run.session" -nt "$3/.git" ] || return 0
  cp "$run.session" "$d/execute-run.txt.session" 2>/dev/null || return 0
  for f in "$run.ctxkill" "$d"/run-*.txt.ctxkill; do
    [ -e "$f" ] && : > "$d/execute-run.txt.ctxkill"
  done
  HARNESS="$H" pprd_session "$d"
}

brlr_tail() {
  local p="$1" ck="$2" wt="$3" out="$4" only="${5:-}" base="origin/${mref:-main}" fd="$ST/$1/$2.closure-lint" w
  if [ "$only" != gates ]; then
    echo "== typecheck =="
    if command -v brvp_typecheck_step >/dev/null 2>&1; then brvp_typecheck_step "$wt" "${vkg:-60}"; else echo "TYPECHECK_EXIT: 127"; fi   # fallback 60: row lane.fix-round-claim.FIX_ROUND_KILL_GRACE_S
    echo "== unit =="
    if command -v brrv_unit_step >/dev/null 2>&1; then brrv_unit_step "$wt" "${lease:-}" "$p" "$ck" "${vkg:-60}"; else echo "UNIT_EXIT: 127"; fi   # the same row
    if brvb_spent; then echo "VERIFY_TIMEOUT: closure-lint"; return 0; fi
    echo "== scratch-closure =="
    if command -v frcl_scan >/dev/null 2>&1; then
      mkdir -p "$fd" 2>/dev/null
      frcl_dir="$fd"   # br_fix_round's local: its say line reads the findings there
      w=$(frcl_scan "$wt" origin/main "$fd")
      case "$w" in
        red)   frcl_findings "$fd"; echo "CLOSURE_LINT_EXIT: 1" ;;
        clean) echo "CLOSURE_LINT_EXIT: 0" ;;
        *)     echo "CLOSURE_LINT_EXIT: ${w:-could-not-run}" ;;
      esac
    else echo "CLOSURE_LINT_EXIT: skipped (bin/lib/fixround-closure-lint.sh not on this box)"; fi
    if command -v cl_verify_lines >/dev/null 2>&1; then
      cl_verify_lines "$wt" "$base" "$ST/$p/$ck.ci-local" ${FRPK_RAN:+--skip-rules-pack}
    else echo "== ci-local =="; echo "CI_LOCAL_EXIT: skipped (bin/lib/ci-local-verify.sh not on this box)"; fi
  fi
  command -v br_sg_verify >/dev/null 2>&1 && br_sg_verify "$wt" "$base" "$ST/$p/$ck.selection-gate" "$p" "$out"
  command -v brfr_verify >/dev/null 2>&1 && ! brfr_verify "$wt" "$ST/$p/$ck" "$out" && vrc=1   # br_fix_round's vrc, as in the driver
  return 0
}

# _brlr_lints <p> <ck> <wt> <dir> — both lints on HEAD, into <dir>/lints.txt.
_brlr_lints() {
  local p="$1" ck="$2" wt="$3" d="$4" w
  {
    command -v frpk_verify_lines >/dev/null 2>&1 && frpk_verify_lines "$wt" "origin/${mref:-main}" "$ST/$p/$ck.rules-pack" "$(brvb_left)"
    command -v frfl_verify_lines >/dev/null 2>&1 && frfl_verify_lines "$wt" "$ST/$p/$ck.fast-lints" "$(brvb_left)" "$d/lints.txt"
  } > "$d/lints.txt" 2>&1
  # A lint the first verify ran and this run has no exit line for is not green.
  for w in RULES_PACK FAST_LINTS; do
    grep -q "^${w}_EXIT: " "$d/verify-first.txt" && ! grep -q "^${w}_EXIT: " "$d/lints.txt" \
      && echo "REQUIRED_COULD_NOT_RUN: $w (no exit line on the re-run)" >> "$d/lints.txt"
  done
  return 0
}

# _brlr_dirty <wt> <cksum> — rc 0 when the tree holds a tracked edit that is in
# no commit and was not there before the first retry call (<cksum> of its diff).
_brlr_dirty() {
  git -C "$1" diff --quiet HEAD 2>/dev/null && return 1
  [ "$(git -C "$1" diff HEAD 2>/dev/null | cksum)" != "$2" ]
}

brlr_retry() {
  local p="$1" ck="$2" wt="$3" out="$4" d="$ST/$1/$2.lint-retry" who="$1/${rkey:-$2} [${reason:-}]"
  local red ids n r=0 used left to fto min not sid crc id line log="" end="" base only=""
  local hv hl h d0   # hv: the head the first verify judged; hl: the head the lints judged last
  BRLR_RED_IDS=""; BRLR_ROUNDS=0
  brlr_only_lint_red "$out" || return 0
  [ "${rc:-1}" = 0 ] && [ "${vrc:-1}" = 0 ] || return 0
  hv=$(git -C "$wt" rev-parse HEAD 2>/dev/null) && [ -n "$hv" ] && [ "$hv" != "${lease:-}" ] || return 0
  [ -z "$(git -C "$wt" diff --name-only --diff-filter=U 2>/dev/null)" ] || return 0
  # The driver's own author check, with its arguments: a round it refuses anyway buys no call.
  not="${lease:-}"
  git -C "$wt" rev-parse --verify -q origin/main >/dev/null 2>&1 && not="$not origin/main"
  [ "${mref:-main}" != main ] && not="$not origin/$mref"
  # shellcheck disable=SC2086
  command -v gi_check >/dev/null 2>&1 && gi_check "$wt" $not >/dev/null 2>&1 || return 0
  command -v brvb_left >/dev/null 2>&1 && command -v brvb_spent >/dev/null 2>&1 || return 0
  command -v pprd_rounds >/dev/null 2>&1 || . "${H:-}/bin/lib/prepush-rounds.sh" 2>/dev/null
  command -v pprd_rounds >/dev/null 2>&1 || return 0
  rm -rf -- "${d:?}"; mkdir -p "$d" 2>/dev/null && cp "$out" "$d/verify-first.txt" || return 0

  n=$(PROJECT="$p" pprd_rounds)
  fto=$(PROJECT="$p" _pprd_int run_build.verify.fix_timeout_s 60 7200 1800)   # fallback 1800: the row's, as in bin/lib/rb/pr.sh
  min="${BR_LINT_RETRY_MIN_S:-120}"   # fallback of the BR_LINT_RETRY_MIN_S registry knob
  case "$min" in ''|*[!0-9]*) min=120 ;; esac
  used=$(( BRVB_BUDGET - $(brvb_left) ))
  d0=$(git -C "$wt" diff HEAD 2>/dev/null | cksum)
  hl="$hv"; base="$d/verify-first.txt"
  red=$(_brlr_red "$base"); ids=$(brlr_ids "$p" "$ck" "$red")

  while [ -n "$red" ] && [ -z "$end" ] && [ "$r" -lt "$n" ]; do
    # The re-verify keeps the time the first verify took, so the whole loop stays
    # inside the round's verify budget (the bound in bin/fix-round-claim.sh).
    left=$(brvb_left); to=$(( left - used )); [ "$fto" -lt "$to" ] && to="$fto"
    if [ "$to" -lt "$min" ]; then
      end=no-time
      say "$who: LINT-RETRY no call: ${to}s of the verify budget is left for one, under BR_LINT_RETRY_MIN_S (${min}s) — the red lint refuses the push"
      break
    fi
    r=$((r + 1))
    for id in $red; do
      echo "prepush-gate: $id red rc=1"
      sed 's/^/  /' "$(_brlr_findings "$p" "$ck" "$id")" 2>/dev/null
    done > "$d/gate-$r.txt"
    sid=$(_brlr_session "$p" "$ck" "$wt" "$d")
    command -v br_count >/dev/null 2>&1 && br_count llm
    crc=0
    # agent-call-tools: the fix agent edits files, runs the lints and commits on the fix branch
    ( cd "$wt" && env ${gienv[@]+"${gienv[@]}"} ${sid:+LADDER_RESUME_SID="$sid"} AGENT_CALL_LANE=blocked-resolver AGENT_CALL_ROLE=build.execute.fallback HARNESS="$H" timeout -k "${vkg:-60}" "$to" "$H/bin/agent-call.sh" execute "$p" "$fix_model" \
        "$to" "$d/run-$r.txt" "$(HARNESS="$H" pprd_brief "$d/gate-$r.txt" "$ids" "${br:-HEAD}" "origin/${mref:-main}" "$r" "$n")" ) >>"$LOG" 2>&1 || crc=$?   # kill grace fallback 60: row lane.fix-round-claim.FIX_ROUND_KILL_GRACE_S
    # The lints read the tree and the push sends HEAD: with no new commit, or
    # with an edit that is in no commit, a green lint would prove nothing.
    h=$(git -C "$wt" rev-parse HEAD 2>/dev/null)
    if [ -n "$h" ] && [ "$h" != "$hl" ] && ! _brlr_dirty "$wt" "$d0"; then
      command -v brvb_mark_agent_done >/dev/null 2>&1 && brvb_mark_agent_done "$p" "$ck" "$lease" "$wt" "${mref:-main}"   # a verify timeout keeps this commit
      _brlr_lints "$p" "$ck" "$wt" "$d"; hl="$h"; base="$d/lints.txt"
      grep -q '^REQUIRED_COULD_NOT_RUN: ' "$base" && end=could-not-run
      red=$(_brlr_red "$base"); ids=$(brlr_ids "$p" "$ck" "$red")
    fi
    line="LINT-RETRY round $r/$n session=${sid:-fresh} rc=$crc red=[$ids]${end:+ $end}"
    say "$who: $line"; log="$log$line"$'\n'
  done

  if [ -n "$red" ] && [ -z "$end" ]; then
    end=refused
    if [ "$(PROJECT="$p" pprd_at_bound)" = push ]; then
      # The commit is what goes out, so the lints and the rest of the verify
      # read the commit: an edit the last call left is saved, then dropped.
      if ! _brlr_dirty "$wt" "$d0" \
         || { git -C "$wt" diff HEAD > "$d/uncommitted.patch" 2>/dev/null && git -C "$wt" reset -q --hard HEAD 2>/dev/null; }; then
        end=at-bound
        h=$(git -C "$wt" rev-parse HEAD 2>/dev/null)
        if [ "$h" != "$hl" ]; then   # a commit the loop did not lint
          _brlr_lints "$p" "$ck" "$wt" "$d"; hl="$h"; base="$d/lints.txt"
          red=$(_brlr_red "$base"); ids=$(brlr_ids "$p" "$ck" "$red")
          [ -n "$red" ] || end=""
          grep -q '^REQUIRED_COULD_NOT_RUN: ' "$base" && end=could-not-run
        fi
      fi
    fi
  fi

  # The new verify file. Written aside, then moved: a failed write leaves the red one.
  {
    printf '%s' "$log"
    if [ "$end" = at-bound ]; then
      # Only the FIRST line of each lint changes; a later red word still refuses.
      awk '/^RULES_PACK_EXIT: / && !p++ && $0 == "RULES_PACK_EXIT: 1" { $0 = "RULES_PACK_EXIT: at-bound-push (was 1)" }
           /^FAST_LINTS_EXIT: / && !f++ && $0 == "FAST_LINTS_EXIT: 1" { $0 = "FAST_LINTS_EXIT: at-bound-push (was 1)" }
           /^(SELECTION_GATE|REPRO)_EXIT: skipped \(an earlier verify step is red/ { next }
           { print }' "$base"
    else cat "$base"; fi
  } > "$d/out.new" 2>/dev/null || return 0
  case "$end" in
    ''|at-bound)
      [ "$end" = at-bound ] && [ "$hl" = "$hv" ] && only=gates   # the first verify judged this head but for the two steps it skipped
      brlr_tail "$p" "$ck" "$wt" "$d/out.new" "$only" >> "$d/out.new" 2>&1   # full-tail
      ;;
  esac
  mv -f "$d/out.new" "$out" 2>/dev/null || { say "$who: LINT-RETRY could not write $out — the red lint refuses the push"; return 0; }
  if [ "$end" = at-bound ]; then
    BRLR_RED_IDS="$ids"; BRLR_ROUNDS="$r"
    say "$who: LINT-RETRY red at the bound ($r round(s)), prepush.at_bound=push: the lint red does not refuse the push, any other red does red=[$ids]"
  fi
  return 0
}

brlr_after_push() {
  local p="$1" ck="$2" url="$3" head="$4" slug num id="" ids="${BRLR_RED_IDS:-}" r="${BRLR_ROUNDS:-0}" who
  [ -n "$ids" ] || return 0
  BRLR_RED_IDS=""
  who="$p/${rkey:-$ck} [${reason:-}]"
  slug=$(br_slug_of_url "$url" 2>/dev/null); num=$(mc_num_of_url "$url" 2>/dev/null)
  if br_pr_comment "$url" "$(pprd_comment "$ids" "$r" "$head")" >/dev/null 2>&1; then
    say "$who: PREPUSH-RED comment posted for ${head:0:12} red=[$ids]"
  else say "$who: PREPUSH-RED the PR comment was not posted for ${head:0:12} red=[$ids]"; fi
  [ -d "$H/logs" ] && echo "$(STAMP) PREPUSH-RED-PUSHED project=$p key=$ck head=${head:0:12} ids=$ids rounds=$r" >> "$H/logs/prepush-gate.log" 2>/dev/null
  # A fix round has no job row of its own: one row per head pushed red, as
  # review_saving_event (bin/lib/review-saving.sh) does.
  if command -v job_open >/dev/null 2>&1 && command -v job_event >/dev/null 2>&1; then
    id=$(job_open "$p" "prepush-red/blocked-resolver/${slug:--}#${num:--}@$head" prepush-red prepush-red 2>/dev/null) || id=""
  fi
  if [ -n "$id" ] && job_event "$id" prepush-red PREPUSH_RED_PUSHED "head=${head:0:12} rounds=$r red=$ids" >/dev/null 2>&1; then
    say "$who: PREPUSH-RED count posted for ${head:0:12}"
  else say "$who: PREPUSH-RED the count was not posted for ${head:0:12}"; fi
  [ -n "$id" ] && command -v job_update >/dev/null 2>&1 && job_update "$id" status=done stage=done >/dev/null 2>&1
  return 0
}
