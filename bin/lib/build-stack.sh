# shellcheck shell=bash
# bin/lib/build-stack.sh — overlap holds become stacked builds (BH-9723, Part B
# of BH-9582). Sourced, never executed; nothing runs at source time.
#
# WHY. A build whose plan overlaps another key's work stood down with
# `After: <KEY>` (`# >>> plan overlap` in bin/lib/rb/gates.sh) and sat idle for
# the blocker's whole review and merge. When the blocker already has an OPEN
# PR in the same repo, its work exists on its branch, so the build can stack on
# it the way a Blocked-by child already does (`# >>> stacked child builds`).
#
# THE ROW. One build_stacks row per (repo, key) in the jobs DB
# (worker/jobs/src/routes/build-stacks.js), through the jobs-client verbs
# build-stacks-put / -get / -held-due. The repo is the lower-cased owner/repo.
#   stacked     bs_try found an open same-repo PR and depth < max
#   held        it could not stack; today's After: hold goes on, with
#               hold_deadline_at = first hold + STACK_WAIT_CAP_H (sw_cap) and
#               recheck_at on the BH-9283 ladder (_dfs_gap, POOL_WAIT_RECHECK_MIN)
#   retargeted  the blocker merged and the child PR now targets the base
#   replanned   the blocker closed unmerged (child PR closed, the ticket builds
#               fresh on main), or a held build reached the adopt gate
#
# FUNCTIONS (the root is ${HARNESS:-${H:-}}; no root reads as "off"):
#   bs_on <project>                 rc 0 when stacking is on
#   bs_blocker <slug> <po_msg>      the blocker's open PR (rc 1 none, 2 unreadable)
#   bs_try <project> <slug> <KEY> <ticket> <po_msg>
#                                   rc 0 stacked (prints branch, pr, url),
#                                   rc 1 held (row written), rc 2 not applied
#   bs_recheck <project> <slug> <KEY>  rc 0 when the row is (now) stacked
#   bs_adopt <project> <slug> <KEY>    prints branch, url, pr of a stacked row
#   bs_on_closed <slug> <pr>        the wake-class body for a closed blocker PR
# rc 2 of bs_try is ALWAYS "do today's defer and write nothing": an off switch,
# an unreadable read (D11: never taken as "no PR"), or a row that could not be
# written (no restack without a row to adopt).
#
# Kill switches: STACKED_BUILDS=0, the switch stacked-builds-off (lane_switch
# file mode: its settings row, else flags/stacked-builds-off), or the settings row
# build_stack.enabled=0. Knobs: build_stack.max_depth (2),
# build_stack.recheck_per_drain (5, the wake class), build_stacks.list_max
# (the worker's list cap, and bs_on_closed's page size, at most 100). The hold reuses STACK_WAIT_CAP_H and POOL_WAIT_RECHECK_MIN.
# Clock seam: BS_NOW (epoch seconds).

_BS_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_BS_KEY_RE='^[A-Za-z0-9._-]{1,64}$'
_BS_SLUG_RE='^[a-z0-9._-]+/[a-z0-9._-]+$'
_BS_REF_RE='^[A-Za-z0-9._/-]{1,200}$'

_bs_root() { printf '%s' "${HARNESS:-${H:-}}"; }
bs_now() { local n="${BS_NOW:-}"; case "$n" in ''|*[!0-9]*) n=$(date -u +%s) ;; esac; printf '%s\n' "$n"; }
_bs_iso() { date -u -d "@$1" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null; }
_bs_epoch() { [ -n "${1:-}" ] && [ "$1" != - ] || return 1; date -u -d "$1" +%s 2>/dev/null; }
_bs_lc() { printf '%s' "${1:-}" | tr 'A-Z' 'a-z'; }
_bs_plain() { local k="${1:-}"; [[ $k =~ ^(.*)-r[0-9]+$ ]] && k="${BASH_REMATCH[1]}"; printf '%s' "$k"; }
_bs_say() { printf 'build-stack: %s\n' "$*" >&2; return 0; }

# _bs_int <settings key> <fallback> <min> <max> — a whole-number knob. The
# fallback is used for no row, an outage, or a value out of range.
_bs_int() {
  local v=""
  command -v setting_get >/dev/null 2>&1 && v=$(setting_get "$1" 2>/dev/null)
  if [[ $v =~ ^[0-9]{1,6}$ ]] && [ "$((10#$v))" -ge "$3" ] && [ "$((10#$v))" -le "$4" ]; then
    printf '%s\n' "$((10#$v))"
  else
    printf '%s\n' "$2"
  fi
}

# _bs_jc <verb> [args] — the jobs client, run as a script (its jobs-client.d
# verbs load only that way). rc 1 with no client.
_bs_jc() {
  local r; r=$(_bs_root)
  [ -n "$r" ] && [ -r "$r/bin/jobs-client.sh" ] || return 1
  bash "$r/bin/jobs-client.sh" "$@" 2>/dev/null
}

_bs_load_gh() {
  # shellcheck source=bin/lib/gh-rest.sh
  command -v gh_rest >/dev/null 2>&1 || . "$_BS_LIB/gh-rest.sh" 2>/dev/null
  # shellcheck source=bin/lib/gh-rest-var.sh
  command -v gh_rest_pr_list_var >/dev/null 2>&1 || . "$_BS_LIB/gh-rest-var.sh" 2>/dev/null
  # shellcheck source=bin/lib/open-pr-precheck.sh
  command -v open_pr_for_key >/dev/null 2>&1 || . "$_BS_LIB/open-pr-precheck.sh" 2>/dev/null
  command -v gh_rest >/dev/null 2>&1 && command -v gh_rest_var >/dev/null 2>&1 \
    && command -v open_pr_for_key >/dev/null 2>&1
}

# bs_on <project> — rc 0 when overlap stacking is on.
bs_on() {
  local r v=""
  [ "${STACKED_BUILDS:-1}" = 0 ] && return 1
  r=$(_bs_root); [ -n "$r" ] || return 1
  # shellcheck source=bin/lib/lane-switch.sh
  command -v lane_switch >/dev/null 2>&1 || . "$_BS_LIB/lane-switch.sh" 2>/dev/null
  if command -v lane_switch >/dev/null 2>&1 && HARNESS="$r" lane_switch stacked-builds-off file; then return 1; fi
  # Settings row build_stack.enabled; no row or an outage is on (fallback 1).
  command -v setting_get >/dev/null 2>&1 && v=$(setting_get build_stack.enabled 2>/dev/null)
  [ "$v" = 0 ] && return 1 # build_stack.enabled
  return 0
}

# _bs_row <slug> <KEY> — reads one row into BS_R_*. rc 0 row, 1 none,
# 2 unreadable.
_bs_row() {
  local out
  BS_R_ST=""; BS_R_TICKET=-; BS_R_BKEY=-; BS_R_BPR=-; BS_R_BBR=-; BS_R_DEPTH=0
  BS_R_DEADLINE=-; BS_R_RECHECK=-; BS_R_RECHECKS=0
  out=$(_bs_jc build-stacks-get "$1" key "$2") || return 2
  [ -n "$out" ] || return 1
  IFS=$'\t' read -r _ BS_R_TICKET BS_R_BKEY BS_R_BPR BS_R_BBR BS_R_DEPTH BS_R_ST BS_R_DEADLINE BS_R_RECHECK BS_R_RECHECKS _ \
    <<<"$(head -n 1 <<<"$out")"
  [[ $BS_R_DEPTH =~ ^[0-9]+$ ]] || BS_R_DEPTH=0
  [[ $BS_R_RECHECKS =~ ^[0-9]+$ ]] || BS_R_RECHECKS=0
  [ -n "$BS_R_ST" ] || return 2
  return 0
}

# _bs_put <slug> <KEY> <ticket|-> <blocker key> <pr|-> <branch|-> <depth>
#         <status> <deadline iso|-> <recheck iso|-> <rechecks>
_bs_put() {
  local body
  body=$(jq -nc --arg repo "$1" --arg key "$2" --arg t "$3" --arg bk "$4" --arg pr "$5" --arg br "$6" \
      --argjson d "$7" --arg st "$8" --arg dl "$9" --arg rc "${10}" --argjson n "${11}" \
      'def nul: if . == "-" or . == "" then null else . end;
       {repo: $repo, key: $key, ticket_id: ($t | nul), blocker_key: $bk,
        blocker_pr: (($pr | nul) | if . == null then null else tonumber end),
        blocker_branch: (if $br == "-" then "" else $br end), depth: $d, status: $st,
        hold_deadline_at: ($dl | nul), recheck_at: ($rc | nul), rechecks: $n}' 2>/dev/null) || return 1
  _bs_jc build-stacks-put "$body" >/dev/null
}

# bs_blocker <slug> <po_msg> — the open PR of the key a plan-overlap line names
# (`OVERLAP_DEFER <KEY> vs <OTHER> …`). The PR number is a `PR #<n>` token in
# the line, else open_pr_for_key on OTHER (then on OTHER without -rN). Prints
# `<blocker key>\t<pr>\t<head ref>\t<head repo>\t<url>`. rc 1: no open PR;
# rc 2: unreadable (never "no PR").
bs_blocker() {
  local slug="${1:-}" w1 other plain n="" rc=0 pull="" st ref hrepo url
  read -r w1 _ _ other _ <<<"${2:-}"
  [ "${w1:-}" = OVERLAP_DEFER ] && [[ ${other:-} =~ $_BS_KEY_RE ]] || return 2
  plain=$(_bs_plain "$other")
  _bs_load_gh || return 2
  [[ ${2:-} =~ PR\ \#([0-9]+) ]] && n="${BASH_REMATCH[1]}"
  if [ -z "$n" ]; then
    n=$(open_pr_for_key "$slug" "$other" 2>/dev/null) || rc=$?
    if [ "$rc" = 1 ] && [ "$plain" != "$other" ]; then
      rc=0; n=$(open_pr_for_key "$slug" "$plain" 2>/dev/null) || rc=$?
    fi
    case "$rc" in 0) n="${n#\#}" ;; 1) return 1 ;; *) return 2 ;; esac
  fi
  [[ $n =~ ^[1-9][0-9]*$ ]] || return 2
  # gh_rest_var: the body goes into a shell variable, so no temp file here.
  rc=0; GH_REASON=record-miss:stack-blocker-pr gh_rest_var pull GET "repos/$slug/pulls/$n" || rc=$?
  case "$rc" in
    0) ;;
    44) return 1 ;;
    75|*) return 2 ;; # bs_blocker unreadable
  esac
  IFS=$'\t' read -r st ref hrepo url <<<"$(jq -r '[(.state // "-"), (.head.ref // "-"), (.head.repo.full_name // "-"), (.html_url // "-")] | @tsv' <<<"$pull" 2>/dev/null)"
  [ -n "${st:-}" ] && [ "$st" != - ] || return 2
  [ "$st" = open ] || return 1
  printf '%s\t%s\t%s\t%s\t%s\n' "$plain" "$n" "$ref" "$hrepo" "$url"
}

# bs_try <project> <slug> <KEY> <ticket> <po_msg> — the decision at the plan
# overlap defer. rc 0: a `stacked` row is written and `<branch>\t<pr>\t<url>`
# printed; the caller ends BUILD_DEFERRED restack. rc 1: a `held` row is
# written; the caller defers as today. rc 2: nothing written; defer as today.
# F2 (lr-9738, the restack loop): a build that is already stacked is never
# restacked. STACK_ON set (any branch), or this key's own row `stacked`, takes
# the held arm, so an A/B alternation costs no PLAN session per round. The
# hold deadline is per KEY: the first hold's deadline is kept when the blocker
# changes, so STACK_WAIT_CAP_H bounds the alternation. The deadline and the
# re-check count also ride through a `stacked` row (refute, BH-9723): the cycle
# held -> stacked -> held keeps the first deadline, so a re-plan that defers
# again after a stack cannot move the deadline forward each round.
bs_try() {
  local project="${1:-}" slug key="${3:-}" ticket="${4:--}" w1 other bkey max bd=0 out rc=0 rrc
  local bpr=- bbr=- brepo burl why now dl rechecks gap own=- odl=- orc=0
  bs_on "$project" || { _bs_say "off — $key defers as before"; return 2; }
  if [ "${SCHED_ADMITTED:-}" = 1 ]; then _bs_say "scheduler.mode=enforce owns build order — $key defers as before"; return 2; fi
  slug=$(_bs_lc "${2:-}")
  [[ $slug =~ $_BS_SLUG_RE ]] && [[ $key =~ $_BS_KEY_RE ]] || return 2
  read -r w1 _ _ other _ <<<"${5:-}"
  [ "${w1:-}" = OVERLAP_DEFER ] && [[ ${other:-} =~ $_BS_KEY_RE ]] || return 2
  bkey=$(_bs_plain "$other")
  [ "$bkey" != "$key" ] || return 2
  # Settings row build_stack.max_depth (0-20, fallback 2).
  max=$(_bs_int build_stack.max_depth 2 0 20)
  rrc=0; _bs_row "$slug" "$key" || rrc=$?
  [ "$rrc" = 2 ] && { _bs_say "the stack row of $key is unreadable — $key defers as before"; return 2; }
  [ "$rrc" = 0 ] && { own="$BS_R_ST"; odl="$BS_R_DEADLINE"; orc="$BS_R_RECHECKS"; }
  out=$(bs_blocker "$slug" "$5") || rc=$?
  case "$rc" in
    0)
      IFS=$'\t' read -r _ bpr bbr brepo burl <<<"$out"
      rrc=0; _bs_row "$slug" "$bkey" || rrc=$?
      [ "$rrc" = 2 ] && { _bs_say "the stack row of $bkey is unreadable — $key defers as before"; return 2; }
      [ "$rrc" = 0 ] && [ "$BS_R_ST" = stacked ] && bd="$BS_R_DEPTH"
      if [ "$(_bs_lc "$brepo")" != "$slug" ]; then
        why="PR #$bpr's head is in $brepo, not $slug"
      elif ! [[ $bbr =~ $_BS_REF_RE ]] || [[ $bbr == -* || $bbr == *..* ]]; then
        why="PR #$bpr's head ref is not a usable branch"
      elif [ -n "${STACK_ON:-}" ]; then
        why="already stacked on $STACK_ON (a stacked build is never restacked)"
      elif [ "$own" = stacked ]; then
        why="its own build_stacks row is already stacked (a stacked build is never restacked)"
      elif [ "$bd" -ge "$max" ]; then
        why="$bkey is at stack depth $bd of build_stack.max_depth=$max"
      else
        _bs_put "$slug" "$key" "$ticket" "$bkey" "$bpr" "$bbr" "$((bd + 1))" stacked "$odl" - "$orc" \
          || { _bs_say "the stacked row of $key could not be written — $key defers as before"; return 2; }
        _bs_say "$key stacks on $bbr (PR #$bpr of $bkey, depth $((bd + 1)))"
        printf '%s\t%s\t%s\n' "$bbr" "$bpr" "$burl"
        return 0
      fi ;;
    1) why="$bkey has no open PR (still in flight)" ;;
    *) _bs_say "the PR of $bkey could not be read — $key defers as before"; return 2 ;;
  esac
  # HELD. The deadline is the FIRST hold's, per KEY (F2): it is kept on every
  # re-defer and re-check, also when the blocker changes, and from a row of any
  # status that carries one (a `stacked` row keeps it); the ladder index grows
  # each time.
  now=$(bs_now)
  rrc=0; _bs_row "$slug" "$key" || rrc=$?
  [ "$rrc" = 2 ] && { _bs_say "the stack row of $key is unreadable — $key defers as before"; return 2; }
  if [ "$rrc" = 0 ] && dl=$(_bs_epoch "$BS_R_DEADLINE"); then
    rechecks=$((BS_R_RECHECKS + 1))
  else
    # shellcheck source=bin/lib/stack-wait.sh
    command -v sw_cap >/dev/null 2>&1 || . "$_BS_LIB/stack-wait.sh" 2>/dev/null
    command -v sw_cap >/dev/null 2>&1 || return 2
    dl=$(( now + $(sw_cap "$1") * 3600 ))
    rechecks=1
  fi
  # shellcheck source=bin/lib/defer-after-stop.sh
  command -v _dfs_gap >/dev/null 2>&1 || . "$_BS_LIB/defer-after-stop.sh" 2>/dev/null
  command -v _dfs_gap >/dev/null 2>&1 || return 2
  gap=$(_dfs_gap "$rechecks")
  _bs_put "$slug" "$key" "$ticket" "$bkey" "$bpr" "$bbr" 0 held "$(_bs_iso "$dl")" "$(_bs_iso $((now + gap * 60)))" "$rechecks" \
    || { _bs_say "the held row of $key could not be written"; return 2; }
  _bs_say "$key held on $bkey: $why (re-check in ${gap}m, deadline $(_bs_iso "$dl"))"
  return 1
}

# bs_recheck <project> <slug> <KEY> — the plan-after re-check of a held row.
#   rc 0 when the row is stacked, or is a due held row inside its deadline that
#   bs_try stacks now. rc 1 otherwise: no row, not due (no GitHub read), past
#   the deadline (the BH-9283 cap decides), or still not stackable (bs_try
#   moved recheck_at out on the ladder).
bs_recheck() {
  local slug key="${3:-}" now due dl rc=0
  bs_on "${1:-}" || return 1
  slug=$(_bs_lc "${2:-}")
  _bs_row "$slug" "$key" || return 1
  case "$BS_R_ST" in stacked) return 0 ;; held) ;; *) return 1 ;; esac
  now=$(bs_now)
  due=$(_bs_epoch "$BS_R_RECHECK") || due=0
  dl=$(_bs_epoch "$BS_R_DEADLINE") || dl=0
  [ "$now" -lt "$due" ] && return 1 # not due
  [ "$dl" -gt 0 ] || return 1
  [ "$now" -ge "$dl" ] && return 1 # past the deadline
  bs_try "${1:-}" "$slug" "$key" "$BS_R_TICKET" "OVERLAP_DEFER $key vs $BS_R_BKEY files=[]" >/dev/null || rc=$?
  [ "$rc" = 0 ]
}

# bs_adopt <project> <slug> <KEY> — the re-offer. A stacked row prints
# `<branch>\t<url>\t<pr>` (rc 0). A held row moves to replanned: the hold was
# released, so this build goes on main (rc 1). Anything else: rc 1.
bs_adopt() {
  local slug key="${3:-}"
  bs_on "${1:-}" || return 1
  slug=$(_bs_lc "${2:-}")
  _bs_row "$slug" "$key" || return 1
  case "$BS_R_ST" in
    stacked)
      [ "$BS_R_BBR" != - ] && [[ $BS_R_BPR =~ ^[1-9][0-9]*$ ]] || return 1
      printf '%s\thttps://github.com/%s/pull/%s\t%s\n' "$BS_R_BBR" "${2:-$slug}" "$BS_R_BPR" "$BS_R_BPR"
      return 0 ;;
    held)
      _bs_put "$slug" "$key" "$BS_R_TICKET" "$BS_R_BKEY" "$BS_R_BPR" "$BS_R_BBR" "$BS_R_DEPTH" replanned \
        "$BS_R_DEADLINE" "$BS_R_RECHECK" "$BS_R_RECHECKS" \
        || _bs_say "the held row of $key could not be moved to replanned"
      return 1 ;;
  esac
  return 1
}

# _bs_retarget <slug> <child> <base> / _bs_close <slug> <child> <body> — the
# merge conductor's own REST writes (bin/lib/mc/rebase.sh mc_retarget_base and
# mc_close_for_rebuild: `gh pr edit --base` reports success and changes
# nothing). In a subshell, so the conductor's module state stays out of the
# caller. _bs_close rc 3 = the ticket is on HOLD and its PR is kept (BH-1460).
_bs_mc() {
  # shellcheck source=bin/lib/mc/log.sh
  . "$_BS_LIB/mc/log.sh" >/dev/null 2>&1 || return 1
  # shellcheck source=bin/lib/mc/rebase.sh
  . "$_BS_LIB/mc/rebase.sh" >/dev/null 2>&1 || return 1
}
_bs_retarget() { ( _bs_mc || exit 1; mc_retarget_base "$1" "$2" "$3" ); }
_bs_close() {
  ( _bs_mc || exit 1
    mc_close_for_rebuild "$1" "$2" "$3" && exit 0
    mc_hold_keeps_pr "$1" "$2" >/dev/null 2>&1 && exit 3
    exit 1 )
}
# _bs_alert <id> <text> — one alert line through bin/alert-line.sh (the beat
# and logs/ALERTS.log). No helper on the box: the say line is all there is.
_bs_alert() {
  local r al; r=$(_bs_root); [ -n "$r" ] || return 0
  al="$r/bin/alert-line.sh"
  [ -x "$al" ] || return 0
  "$al" --severity warn --id "$1" "build-stack: $2" >/dev/null 2>&1 || true
  return 0
}

# _bs_train_landed <slug> <pr> — rc 0 when bin/batch-resolve.sh closed this PR
# as a member of a merge train that LANDED (its work is on the base; only the
# member PR was closed unmerged). settle_member writes the batch-hold marker
# before the train opens and removes it only after the close, the ledger row
# and state/batch-closed.txt are written; so one of the two hub files below
# exists at every moment after the close. Both are hub-local: 0 GitHub calls.
# The owner/repo match is case-blind (the class lower-cases the slug; the
# conductor keeps the configured case). READ ONLY. The loop variable is `hold`,
# a name no other line in this file assigns: tests/no-state-files.bh-4159-test.sh
# expands a $VAR with every value the file gives it, so a shared name such as
# `f` made every `> "$f"` temp-file write elsewhere count as a state/ write.
_bs_train_landed() {
  local r slug pr hold n
  r=$(_bs_root); [ -n "$r" ] || return 1
  slug=$(_bs_lc "$1"); pr="$2"
  grep -qixF "https://github.com/$slug/pull/$pr" "$r/state/batch-closed.txt" 2>/dev/null && return 0
  n="${slug//[^a-z0-9._-]/_}_$pr"
  for hold in "$r/state/merge-conductor/batch-hold"/*_"$pr"; do
    [ -s "$hold" ] || continue
    [ "$(_bs_lc "${hold##*/}")" = "$n" ] && return 0
  done
  return 1
}

# bs_on_closed <slug> <pr> — a blocker PR closed. One line per action on
# stdout (the wake class says them). For each `stacked` row of that PR:
#   merged    the open child PR on the blocker's branch is retargeted to the
#             blocker's base (REST PATCH); the row moves to retargeted only
#             after the PATCH returns 0. A refused PATCH leaves `stacked` and
#             writes one ALERTS line. No open child there (GitHub or the
#             conductor already moved it, or it was never opened): retargeted.
#   train     closed unmerged by bin/batch-resolve.sh because the merge train
#             that carried it landed (_bs_train_landed): the work is on the
#             base, so the child is handled exactly as for `merged`.
#   unmerged  the child PR is closed with one comment; the ticket stays open,
#             so the next triage tick builds it fresh on main. The row moves to
#             replanned after the close, or when there is no open child. A
#             child whose ticket is on HOLD is kept and its row stays stacked.
# The open-PR list of a blocker branch is ONE page of min(build_stacks.list_max,
# 100) PRs. A full page may be truncated, so the rows on that branch stay
# stacked (fail safe) and one line says so; the next close event re-reads.
# A PR with no stacked rows costs 0 GitHub calls. rc 1 = a read failed.
bs_on_closed() {
  local slug pr="${2:-}" rows pull="" page="" pp rc=0 st merged base brs br key bkey bpr bbr depth ticket child body
  slug=$(_bs_lc "${1:-}")
  [[ $slug =~ $_BS_SLUG_RE ]] && [[ $pr =~ ^[1-9][0-9]*$ ]] || return 1
  rows=$(_bs_jc build-stacks-get "$slug" blocker "$pr" stacked) || { echo "$slug#$pr: the build_stacks rows could not be read"; return 1; }
  [ -n "$rows" ] || return 0
  _bs_load_gh || { echo "$slug#$pr: bin/lib/gh-rest.sh missing"; return 1; }
  GH_REASON=record-miss:stack-closed-pr gh_rest_var pull GET "repos/$slug/pulls/$pr" || rc=$?
  if [ "$rc" != 0 ]; then echo "$slug#$pr: the PR read failed (rc $rc); its stacked rows stay"; return 1; fi
  IFS=$'\t' read -r st merged base <<<"$(jq -r '[(.state // "-"), ((.merged // false) | tostring), (.base.ref // "-")] | @tsv' <<<"$pull" 2>/dev/null)"
  [ "${st:-}" = closed ] || { echo "$slug#$pr is ${st:-unreadable}, not closed — nothing to do"; return 0; }
  [[ ${base:-} =~ $_BS_REF_RE ]] || { echo "$slug#$pr: no base ref"; return 1; }
  # A train member is closed unmerged after its train landed: that is a merge.
  if [ "$merged" != true ] && _bs_train_landed "$slug" "$pr"; then
    merged=true
    echo "$slug#$pr was closed by its merge train, which landed: its stacked children follow it as a merge"
  fi
  # The open PRs on each blocker branch, one list read per branch. The page
  # size is the settings row build_stacks.list_max (1-100000, fallback 200),
  # clamped to GitHub's 100 per page.
  pp=$(_bs_int build_stacks.list_max 200 1 100000)
  [ "$pp" -gt 100 ] && pp=100
  brs=$(cut -f5 <<<"$rows" | sort -u)
  declare -A kids=() full=()
  while IFS= read -r br; do
    [ -n "$br" ] && [ "$br" != - ] || continue
    rc=0; GH_REASON=record-miss:stack-children gh_rest_var page GET "repos/$slug/pulls" -f state=open -f "base=$br" -F "per_page=$pp" || rc=$?
    if [ "$rc" != 0 ] || ! jq -e 'type == "array"' <<<"$page" >/dev/null 2>&1; then
      echo "$slug#$pr: the open PRs on $br could not be read (rc $rc); its stacked rows stay"; return 1
    fi
    if [ "$(jq 'length' <<<"$page" 2>/dev/null)" -ge "$pp" ]; then
      full[$br]=1
      echo "$slug#$pr: the open PRs on $br fill a page of $pp (build_stacks.list_max); the list may be truncated, so its stacked rows stay"
      continue
    fi
    kids[$br]=$(jq -r '.[] | [(.number | tostring), (.head.ref // "")] | @tsv' <<<"$page" 2>/dev/null)
  done <<<"$brs"
  while IFS=$'\t' read -r key ticket bkey bpr bbr depth _; do
    [ -n "$key" ] || continue
    [ -z "${full[$bbr]:-}" ] || continue # a truncated list: the row stays stacked
    # The child's own PR: head ticket/<key>[-rN] or agent/<KEY>, newest first.
    child=$(awk -F'\t' -v t="ticket/$(_bs_lc "$key")" -v a="agent/$key" \
      '$2 == t || $2 == a || index($2, t "-r") == 1 && substr($2, length(t) + 3) ~ /^[0-9]+$/ { print $1 }' \
      <<<"${kids[$bbr]:-}" | sort -n | tail -n 1)
    if [ "$merged" = true ]; then
      if [ -n "$child" ]; then
        if _bs_retarget "$slug" "$child" "$base"; then
          _bs_put "$slug" "$key" "$ticket" "$bkey" "$bpr" "$bbr" "$depth" retargeted - - 0 \
            && echo "$slug#$pr merged: $key's PR #$child retargeted to $base" \
            || echo "$slug#$pr merged: $key's PR #$child retargeted to $base, but the row write failed (the next wake reads the base and settles it)"
        else
          _bs_alert "build-stack-retarget-$child" "retarget of $slug pulls/$child ($key) from $bbr to $base was refused after #$pr merged; the row stays stacked — retarget it by hand: gh api -X PATCH repos/$slug/pulls/$child -f base=$base"
          echo "$slug#$pr merged: retarget of $key's PR #$child refused; row stays stacked"
        fi
      else
        _bs_put "$slug" "$key" "$ticket" "$bkey" "$bpr" "$bbr" "$depth" retargeted - - 0 \
          && echo "$slug#$pr merged: $key has no open PR on $bbr; row retargeted"
      fi
    else
      if [ -n "$child" ]; then
        body="The PR this one was stacked on (#$pr, branch \`$bbr\`) was closed without a merge, so this stacked PR is closed unmerged. The ticket stays open: the next triage tick builds $key fresh on \`$base\`."
        rc=0; _bs_close "$slug" "$child" "$body" || rc=$?
        case "$rc" in
          0) _bs_put "$slug" "$key" "$ticket" "$bkey" "$bpr" "$bbr" "$depth" replanned - - 0 \
               && echo "$slug#$pr closed unmerged: $key's PR #$child closed; $key builds fresh on $base" ;;
          3) echo "$slug#$pr closed unmerged: $key is on HOLD; PR #$child kept, row stays stacked" ;;
          *) echo "$slug#$pr closed unmerged: closing $key's PR #$child failed (rc $rc); row stays stacked" ;;
        esac
      else
        _bs_put "$slug" "$key" "$ticket" "$bkey" "$bpr" "$bbr" "$depth" replanned - - 0 \
          && echo "$slug#$pr closed unmerged: $key has no open PR on $bbr; row replanned"
      fi
    fi
  done <<<"$rows"
  return 0
}
