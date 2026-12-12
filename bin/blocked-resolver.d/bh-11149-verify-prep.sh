# shellcheck shell=bash
# bin/blocked-resolver.d/bh-11149-verify-prep.sh — a fix round's verify runs
# the repo's CI typecheck script on a prepared round tree, and a failed round
# records why (BH-11149). Sourced by the driver's blocked-resolver.d block;
# functions only, no exit.
#
# WHY. On 2026-11-30 ten project-6 PRs reached the review fix cap with every
# round `agent rc=0, verify rc=1 — no verified commit`. The verify ran plain
# `npm run typecheck` (tsc out of heap; CI runs `typecheck:ci`) on a
# `git worktree add` tree with no node_modules and no generated Prisma client.
# The rebase job solved the tree half in BH-7656/BH-7953 (bin/lib/rebase-job.sh
# steps 6d and 7); the fix round never got it. Nothing said why a round failed.
#
# Call sites (each `command -v` guarded, so BR_OPT_OFF=bh-11149-verify-prep
# runs as before):
#   br_fix_round     the typecheck step: brvp_typecheck_step; the failed-round
#                    record: brvp_round_failed
#   brlad_vb_build   (bh-9437-verify-baseline) brvp_prepare + brvp_tc_script
#
# Knobs (catalog/lanes.d/blocked-resolver.knobs.d/):
#   BR_VERIFY_TYPECHECK_SCRIPTS  "typecheck:ci typecheck"  the first script the
#                                tree's package.json declares is run
#   BR_VERIFY_PREPARE            1  link the checkout's node_modules into a tree
#                                that has none, and run the root postinstall
# Tests: tests/br-verify-prep.bh-11149-test.sh.

# brvp_tc_script <dir> — the typecheck script to run in <dir>, or rc 1.
brvp_tc_script() {
  local dir="$1" def="typecheck:ci typecheck" list w
  local -a ws=()
  # BR_VERIFY_TYPECHECK_SCRIPTS: catalog/lanes.d/blocked-resolver.knobs.d/BR_VERIFY_TYPECHECK_SCRIPTS.json (fallback "typecheck:ci typecheck")
  list="${BR_VERIFY_TYPECHECK_SCRIPTS:-$def}"
  read -r -a ws <<<"$list"
  for w in ${ws[@]+"${ws[@]}"}; do
    [[ "$w" =~ ^[A-Za-z0-9:_.-]+$ ]] && continue
    say "knob BR_VERIFY_TYPECHECK_SCRIPTS='$list' holds a word that is not a script name — using the default '$def' (BH-11149)"
    read -r -a ws <<<"$def"
    break
  done
  [ -r "$dir/package.json" ] || return 1
  for w in ${ws[@]+"${ws[@]}"}; do
    jq -e --arg s "$w" '(.scripts // {}) | type == "object" and has($s)' "$dir/package.json" >/dev/null 2>&1 \
      && { printf '%s' "$w"; return 0; }
  done
  return 1
}

# brvp_link_ws <repo> <wt> — link each npm workspace's nested node_modules
#   from the checkout (bin/lib/rebase-job.sh _rj_link_ws, BH-7953).
brvp_link_ws() {
  local repo="$1" wt="$2" g d
  jq -r '((.workspaces | if type == "object" then .packages else . end) // [])
         | if type == "array" then .[] else empty end | strings' \
    "$wt/package.json" 2>/dev/null | while IFS= read -r g; do
    case "$g" in ''|/*|*..*|*'**'*|'!'*) continue ;; esac
    # shellcheck disable=SC2086  # the glob must expand
    for d in "$repo"/${g%/}; do
      d="${d#"$repo"/}"
      [ -d "$repo/$d/node_modules" ] && [ -d "$wt/$d" ] && [ ! -e "$wt/$d/node_modules" ] \
        && ln -s "$repo/$d/node_modules" "$wt/$d/node_modules" 2>/dev/null \
        && echo "PREPARE: linked $d/node_modules from the checkout"
    done
  done
  return 0
}

# brvp_nm_writer <wt> — rc 0 and the first tracked .prisma file whose
#   generator block has no `output =` (its client lands in node_modules).
brvp_nm_writer() {
  local f
  while IFS= read -r f; do
    [ -r "$1/$f" ] || continue
    awk '/^[[:space:]]*generator[[:space:]]+[A-Za-z0-9_]+[[:space:]]*\{/ { g = 1; o = 0; next }
         g && /^[[:space:]]*output[[:space:]]*=/ { o = 1; if ($0 ~ /node_modules/) bad = 1 }
         g && /^[[:space:]]*\}/ { if (!o) bad = 1; g = 0 }
         END { exit bad ? 0 : 1 }' "$1/$f" && { printf '%s' "$f"; return 0; }
  done < <(git -C "$1" ls-files -- '*.prisma' 2>/dev/null)
  return 1
}

# brvp_prepare <wt> <repo> <budget-s> [kill-grace-s] — make a round tree look
#   like the checkout CI installs. Prints PREPARE lines; never a red step.
brvp_prepare() {
  local wt="$1" repo="${2:-}" to="${3:-1800}" kg="${4:-60}" r
  # BR_VERIFY_PREPARE: catalog/lanes.d/blocked-resolver.knobs.d/BR_VERIFY_PREPARE.json (fallback 1)
  case "${BR_VERIFY_PREPARE:-1}" in 0) echo "PREPARE: off (BR_VERIFY_PREPARE=0)"; return 0 ;; esac
  if [ ! -e "$wt/node_modules" ] && [ ! -L "$wt/node_modules" ] && [ -n "$repo" ] && [ -d "$repo/node_modules" ]; then
    ln -s "$repo/node_modules" "$wt/node_modules" 2>/dev/null && echo "PREPARE: linked node_modules from $repo"
    brvp_link_ws "$repo" "$wt"
  fi
  # The generate step (rebase-job 6d): only with deps at hand. Its output is
  # kept with a `PREPARE| ` prefix, so no failure parser reads it as the
  # typecheck's. A red postinstall refuses nothing: the typecheck decides.
  [ -e "$wt/node_modules" ] || return 0
  jq -e '(.scripts // {}) | type == "object" and has("postinstall")' "$wt/package.json" >/dev/null 2>&1 || return 0
  # A linked node_modules is the checkout's SHARED copy: concurrent rounds and
  # the rebase job read it. A Prisma generator with no `output` writes its
  # client into node_modules/.prisma, which would rewrite that copy from this
  # branch's schema. Then the postinstall is not run here.
  if [ -L "$wt/node_modules" ] && r=$(brvp_nm_writer "$wt"); then
    echo "PREPARE: postinstall skipped: $r writes into the shared node_modules (a generator with no output =)"
    return 0
  fi
  ( cd "$wt" && timeout -k "$kg" "$to" npm run postinstall 2>&1 ) | sed 's/^/PREPARE| /'
  r=${PIPESTATUS[0]}
  echo "PREPARE_POSTINSTALL_EXIT: $r"
  return 0
}

# brvp_repo_of <wt> — the checkout a worktree was added from, or nothing.
brvp_repo_of() {
  local c
  c=$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 0
  case "$c" in */.git) printf '%s' "${c%/.git}" ;; esac
}

# brvp_typecheck_step <wt> <kill-grace-s> — the verify's typecheck step:
#   the prepare, then CI's typecheck script, each under the verify budget.
brvp_typecheck_step() {
  local wt="$1" vkg="${2:-60}" s vleft repo
  repo=$(brvp_repo_of "$wt"); [ -n "$repo" ] || repo="${REPOS:-}/${p:-}"
  if ! s=$(brvp_tc_script "$wt"); then echo "TYPECHECK_EXIT: no-typecheck-script"; return 0; fi
  brvp_prepare "$wt" "$repo" "$(brvb_left 2>/dev/null || echo 1800)" "$vkg"
  if command -v brvb_spent >/dev/null 2>&1 && brvb_spent; then echo "VERIFY_TIMEOUT: typecheck"; return 0; fi
  vleft=$(brvb_left 2>/dev/null || echo 1800)
  echo "TYPECHECK_SCRIPT: $s"
  ( cd "$wt" && timeout -k "$vkg" "$vleft" npm run "$s" 2>&1 ); echo "TYPECHECK_EXIT: $?"
}

# brvp_fail_reason <verify-out> <agent-rc> [verify-rc] [detail] — one line:
#   why the round did not push. A verify rc of 0 (brlad_vb_rescore clears a red
#   that main shares) means the verify passed: the markers in <verify-out> are
#   not the reason then, the detail's no-change or conflict tail is, else
#   "no new commit on the head".
brvp_fail_reason() {
  local out="$1" arc="${2:-0}" vrc="${3:-}" det="${4:-}" ln m step code line
  case "$arc" in
    124) printf 'agent timed out (rc 124)'; return 0 ;;
    0|'') ;;
    *) printf 'agent rc %s' "$arc"; return 0 ;;
  esac
  if [ "$vrc" = 0 ]; then
    m=$(printf '%s' "$det" | grep -oE 'tree unchanged \(.*\), not pushed' | head -1 | sed 's/, not pushed$//')
    [ -n "$m" ] && { printf 'the verify passed; own commits changed no file: %s' "$m"; return 0; }
    m=$(printf '%s' "$det" | grep -oE 'fix-round-conflict failed[^·]*' | head -1 | sed -E 's/ +$//')
    [ -n "$m" ] && { printf 'the verify passed; no new commit on the head (%s)' "$m"; return 0; }
    printf 'the verify passed; no new commit on the head'; return 0
  fi
  [ -r "$out" ] || { printf 'no new commit on the head'; return 0; }
  m=$(grep -n -m1 -E '^(TYPECHECK|UNIT|CLOSURE_LINT|RULES_PACK|FAST_LINTS)_EXIT: [1-9][0-9]*|^REQUIRED_COULD_NOT_RUN:|SELECTION_GATE_EXIT: 1|^CI_LOCAL_EXIT: 1|^UNRESOLVED_PATHS:|^AUTHOR_MISMATCH:|^AUTHOR_CHECK: could-not-run' "$out")
  [ -n "$m" ] || { printf 'no new commit on the head'; return 0; }
  ln="${m%%:*}"; m="${m#*:}"
  case "$m" in
    REQUIRED_COULD_NOT_RUN:*) printf 'a required check could not run: %s' "$(printf '%s' "${m#REQUIRED_COULD_NOT_RUN:}" | sed -E 's/^ +//' | cut -c1-160)"; return 0 ;;
    UNRESOLVED_PATHS:*) printf 'unresolved merge paths: %s' "$(printf '%s' "${m#UNRESOLVED_PATHS:}" | sed -E 's/^ +//; s/ +$//' | cut -c1-160)"; return 0 ;;
    AUTHOR_MISMATCH:*) printf 'author mismatch: %s' "$(printf '%s' "${m#AUTHOR_MISMATCH:}" | sed -E 's/^ +//' | cut -c1-160)"; return 0 ;;
    AUTHOR_CHECK:*) printf 'the commit author check could not run'; return 0 ;;
  esac
  step=$(printf '%s' "$m" | sed -E 's/^.*(TYPECHECK|UNIT|CLOSURE_LINT|RULES_PACK|FAST_LINTS|SELECTION_GATE|CI_LOCAL)_EXIT: .*$/\1/' | tr 'A-Z_' 'a-z-')
  code=$(printf '%s' "$m" | sed -nE 's/^.*_EXIT: ([0-9]+).*$/\1/p')
  # The first error-looking line of that step's section: from the last
  # `== … ==` header above the marker to the marker. PREPARE lines are the
  # prepare's, never the step's.
  line=$(awk -v n="$ln" 'NR < n { if ($0 ~ /^== .* ==$/) { delete b; k = 0 } else b[++k] = $0 } NR == n { for (i = 1; i <= k; i++) print b[i]; exit }' "$out" \
    | LC_ALL=C sed -E 's/\x1b\[[0-9;]*m//g' | grep -v '^PREPARE' \
    | grep -m1 -E 'error|Error|ERR!|FAIL|heap|Cannot find' | sed -E 's/^[[:space:]]+//' | cut -c1-160)
  printf '%s rc %s%s' "$step" "${code:-1}" "${line:+: $line}"
}

# brvp_round_failed <p> <ck> <reason> <url> <head> <agent-rc> <verify-rc> <verify-out> <detail>
#   The failed-round record of br_fix_round, with the verify reason. Always
#   rc 0 once the record call ran (the caller's fallback would count twice).
brvp_round_failed() {
  local p="$1" ck="$2" reason="$3" url="${4:--}" head="${5:--}" arc="$6" vrc="$7" out="$8" detail="$9" why st n cap nxt
  why=$(brvp_fail_reason "$out" "$arc" "$vrc" "$detail")
  br_record "$p" "$ck" fix-round "$reason" "$detail · verify: $why" fixrounds "$url" "$head"
  br_set_field "$p" "$ck" verify_fail "$why" \
    || say "$p/$ck [$reason]: verify_fail could not be written to $(br_file "$p" "$ck") (BH-11149)"
  say "$p/$ck [$reason]: the fix round did not push (agent rc=$arc, verify rc=$vrc): $why"
  # On the owning box the hub posts it when it adopts the round (brct_adopt_note).
  [ "${BR_FIX_HERE:-0}" = 1 ] && return 0
  command -v brct_round_comment >/dev/null 2>&1 || return 0
  st=$(br_load "$p" "$ck"); n=$(br_num "$st" fixrounds); command -v brff_used >/dev/null 2>&1 && n=$(brff_used "$st" "$reason" "$n")   # BH-11152: this reason's family only
  cap=$(br_fix_cap "$st" "$reason" "$p" 2>/dev/null)
  brct_round_comment "$p" "$url" "$head" "$n" "$cap" "$why"
  return 0
}
