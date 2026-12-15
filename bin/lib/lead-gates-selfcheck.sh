#!/bin/bash
# shellcheck shell=bash
# bin/lib/lead-gates-selfcheck.sh — what gates 7 and 8 of the worklist share
# (75-self-check.sh, 78-body-lint.sh): the pre-review self-check of
# bin/lead-review-enqueue.sh (BH-5798, BH-5790, header `self`). Sourced by
# those gate files, never run.
#
#   lgsc_run <slug> <n> <head>   runs psc_check (bin/lib/pr-self-check.sh)
#       ONCE per head per process, and caches its output in
#       $(lgs_dir)/psc-<slug_>-<n>-<h12> (LGSC_OUT is that path). rc 0 = it
#       ran: the file holds its REFUSE/NOTE lines. rc 2 = it cannot run, which
#       holds nothing (the enqueue's rule: "a check that cannot run holds
#       nothing"): PR_SELF_CHECK=0, no psc_check, no catalog, no clone of the
#       repo, no PR body, or a base or head the clone cannot get.
#       The body comes from lgs_pr_body (55-snapshot.sh), else a live gh_rest
#       read. The clone fetches the base and the head only when it lacks one of
#       them. The linked issue (Closes/Fixes/Resolves/Refs/Part of #N) is read
#       once: its body for the body-* rules, its title and labels for the perf
#       trigger, and the repo and number for that trigger's one parent hop. A
#       failed read leaves all of them empty. The title key (`BH-N: ...`) is
#       the PR's own key (BH-6392).
#       Recheck (BH-11103): with _LGSC_RECHECK_BODY naming a file, it drops
#       the cached result of this head, puts that file's text into the cached
#       PR JSON as .body, and checks again without a new PR read. Unset = the
#       behaviour above, unchanged. LGSC_REPO and LGSC_BASE keep the clone path
#       and the base ref of the run (cached beside it in $LGSC_OUT.ctx).
#   lgsc_repair <slug> <n> <head>   BH-11103: sources psc-body-repair.sh on
#       its first call (never at load time) and calls pbr_build only in $( ).
#       On a refusal, ONE try per (head,
#       body cksum) to repair the body from the plan the PR diff carries
#       (pbr_build, bin/lib/psc-body-repair.sh): PATCH repos/<slug>/pulls/<n>
#       body, then lgsc_run again on the new body (the recheck). rc 0 = the
#       body was patched and the check ran again (read lgsc_refusals again);
#       rc 1 = nothing done: PR_SELF_CHECK_REPAIR=0, already tried for this
#       cksum, nothing repairable, or the PATCH failed. The marker lines
#       `repaired <cksum>` (after a 2xx) and `repair-failed <cksum>` (one
#       _lgt_log line) go in the hold marker below; line 1 stays the epoch.
#   lgsc_hold <slug> <n> <head> <refusals>   the enqueue's hold, moved: the
#       marker state/lead-review-enqueue/selfcheck-<slug_>-<n>-<h12> (first
#       line = first-sight epoch), ONE PR comment per (head, body cksum) naming
#       <refusals> (a `commented <cksum>` line, written only after a 2xx), and
#       the bound PR_SELF_CHECK_MAX_WAIT_MIN. rc 11 while the marker is younger
#       than the bound (one `[skip selfcheck]` line); rc 0 past it, with one
#       log line.
#   lgsc_refusals <class>  the cached REFUSE lines, `REFUSE ` cut: class body =
#       the body-* rules, other = the rest, all = every one.
#   lgsc_notes             the cached NOTE body-* lines (the note rules).
#                          and the NOTE callers-not-ported lines (BH-7815).

# shellcheck source=bin/lib/pr-self-check.sh
command -v psc_check >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/pr-self-check.sh" 2>/dev/null || true
# shellcheck source=bin/lib/lead-gates-knobs.sh
command -v lgk_load >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/lead-gates-knobs.sh" 2>/dev/null || true
# BH-8935: the machine marker the hub's conductor reads off the refusal comment.
# shellcheck source=bin/lib/psc-refusal-mark.sh
command -v psc_refusal_mark >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/psc-refusal-mark.sh" 2>/dev/null || true
# BH-11103: the body repair lib (bin/lib/psc-body-repair.sh) is NOT sourced
# here. lgsc_repair sources it on its first call, so sourcing this file never
# defines more than it did before (a caller's stub psc_check stays).

declare -g LGSC_OUT="" LGSC_BODY="" LGSC_REPO="" LGSC_BASE="" _LGSC_RECHECK_BODY=""
declare -gA _lgsc_repair_tried=()

_lgsc_safe() { printf '%s' "${1//\//_}" | tr -cd 'A-Za-z0-9._-'; }

lgsc_run() {
  local slug="$1" n="$2" head h12="${3:0:12}" root="${HARNESS:-${H:-}}" d safe out project repo bf tf ij tn tk base rc it il ir itn
  head=$(printf '%s' "$3" | tr 'A-F' 'a-f')
  LGSC_OUT=""; LGSC_BODY=""; LGSC_REPO=""; LGSC_BASE=""
  command -v lgk_load >/dev/null 2>&1 || return 2
  lgk_load
  [ "$LGK_PSC" = 1 ] || return 2
  command -v psc_check >/dev/null 2>&1 || return 2
  [ -n "$root" ] || return 2
  [ -r "${PR_SELF_CHECK_CATALOG:-$root/catalog/pr-self-check.tsv}" ] || return 2
  d=$(lgs_dir 2>/dev/null) || return 2
  safe=$(_lgsc_safe "$slug")
  out="$d/psc-$safe-$n-$h12"
  bf="$d/psc-pr-$safe-$n.json"
  if [ -n "$_LGSC_RECHECK_BODY" ]; then
    # BH-11103 recheck: the repaired body replaces the cached one; no PR read.
    [ -r "$_LGSC_RECHECK_BODY" ] && [ -s "$bf" ] || return 2
    rm -f "$out" "$out.rc" "$out.ctx"
    jq --rawfile b "$_LGSC_RECHECK_BODY" '.body = $b' "$bf" > "$bf.new" 2>/dev/null && mv -f "$bf.new" "$bf" || { rm -f "$bf.new"; return 2; }
  fi
  if [ -e "$out.rc" ]; then
    LGSC_OUT="$out"; LGSC_BODY="$d/psc-body-$safe-$n"
    { IFS= read -r LGSC_REPO; IFS= read -r LGSC_BASE; } < "$out.ctx" 2>/dev/null
    rc=$(cat "$out.rc" 2>/dev/null)
    [ "$rc" = 2 ] && return 2
    return 0
  fi
  # Decided once per head per process: a check that cannot run is not retried
  # by the second gate.
  echo 2 > "$out.rc"
  project=$(awk -v r="$slug" '$1 !~ /^#/ && $2 == r {print $1; exit}' "${FLEET_CONF:-$root/fleet.conf}" 2>/dev/null)
  [ -n "$project" ] || return 2
  repo="${REPOS_ROOT:-/root/repos}/$project"
  [ -d "$repo/.git" ] || return 2
  if [ -n "$_LGSC_RECHECK_BODY" ]; then
    :
  elif command -v lgs_pr_body >/dev/null 2>&1; then
    lgs_pr_body "$slug" "$n" || return 2
    cp "$LGS_BODY_FILE" "$bf" 2>/dev/null || return 2
  else
    gh_rest GET "repos/$slug/pulls/$n" > "$bf" 2>/dev/null || return 2
  fi
  LGSC_BODY="$d/psc-body-$safe-$n"
  jq -r '.body // ""' "$bf" > "$LGSC_BODY" 2>/dev/null || return 2
  base=$(jq -r '.base.ref // empty' "$bf" 2>/dev/null)
  [ -n "$base" ] || return 2
  LGSC_REPO="$repo"; LGSC_BASE="origin/$base"
  printf '%s\n%s\n' "$LGSC_REPO" "$LGSC_BASE" > "$out.ctx" 2>/dev/null
  if ! git -C "$repo" cat-file -e "$head^{commit}" 2>/dev/null \
     || ! git -C "$repo" rev-parse -q --verify "origin/$base^{commit}" >/dev/null 2>&1; then
    git -C "$repo" fetch -q origin "$base" "$head" >/dev/null 2>&1 || return 2
  fi
  tf="$d/psc-ticket-$safe-$n"; : > "$tf"; ij="$d/psc-ticket-$safe-$n.json"; : > "$ij"; it=""; il=""; ir=""; itn=""
  tn=$(grep -oiE '(closes|fixes|resolves|refs|part of)[[:space:]]+#[0-9]+' "$LGSC_BODY" 2>/dev/null | head -1 | grep -oE '[0-9]+$')
  # BH-11452: the ticket GET goes through the github-issues adapter (the same
  # GET, the same rc). Sourced here, not at load time, so sourcing this file
  # defines no more than before; the adapter keeps a caller's gh_rest stub.
  # shellcheck source=bin/lib/tracker/github-issues.sh
  declare -F trk_gh_issue_raw >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/tracker/github-issues.sh" 2>/dev/null || true
  if [ -n "$tn" ] && declare -F trk_gh_issue_raw >/dev/null 2>&1 \
     && TRK_SLUG="$slug" trk_gh_issue_raw "$tn" > "$ij" 2>/dev/null; then
    jq -r '.body // ""' "$ij" > "$tf" 2>/dev/null
    it=$(jq -r '.title // ""' "$ij" 2>/dev/null); il=$(jq -r '[.labels[]?.name] | join(",")' "$ij" 2>/dev/null)
    ir="$slug"; itn="$tn"
  fi
  tk=$(jq -r '.title // ""' "$bf" 2>/dev/null | sed -nE 's/^([A-Za-z]+-[0-9]+(\.[0-9]+)*):.*/\1/p')
  PR_SELF_CHECK_CATALOG="${PR_SELF_CHECK_CATALOG:-$root/catalog/pr-self-check.tsv}" PSC_PR_KEY="$tk" \
    PSC_TICKET_TITLE="$it" PSC_TICKET_LABELS="$il" PSC_TICKET_REPO="$ir" PSC_TICKET_N="$itn" \
    PSC_PR_REPO="$slug" PSC_PR_N="$n" PSC_PROJECT="$project" \
    psc_check "$repo" "origin/$base" "$head" "$LGSC_BODY" "$tf" > "$out" 2>/dev/null
  rc=$?
  echo "$rc" > "$out.rc"
  [ "$rc" = 2 ] && return 2
  LGSC_OUT="$out"
  return 0
}

lgsc_refusals() {
  [ -r "$LGSC_OUT" ] || return 0
  case "$1" in
    body)  sed -n 's/^REFUSE \(body-.*\)/\1/p' "$LGSC_OUT" ;;
    other) sed -n 's/^REFUSE //p' "$LGSC_OUT" | grep -v '^body-' ;;
    *)     sed -n 's/^REFUSE //p' "$LGSC_OUT" ;;
  esac
  return 0
}

lgsc_notes() {
  [ -r "$LGSC_OUT" ] || return 0
  sed -n 's/^NOTE \(body-[a-z0-9-]*: the body is missing .*\)/\1/p' "$LGSC_OUT"
  sed -n 's/^NOTE \(callers-not-ported: .*\)/\1/p' "$LGSC_OUT"
  sed -n 's/^NOTE \(project-21-upgrade: .*\)/\1/p' "$LGSC_OUT"
}

# The hold marker state/lead-review-enqueue/selfcheck-<slug_>-<n>-<h12>: its
# ONE writer (BH-11103 folded the repair's writes in here). Creates it with the
# first-sight epoch as line 1, appends <line> when given; prints its path.
_lgsc_mark() {
  local st="$1/state/lead-review-enqueue" psf
  psf="$st/selfcheck-$(_lgsc_safe "$2")-$3-$4"
  mkdir -p "$st" 2>/dev/null
  [ -e "$psf" ] || date +%s > "$psf" 2>/dev/null
  [ -z "${5:-}" ] || echo "$5" >> "$psf"
  printf '%s\n' "$psf"
}

lgsc_repair() {
  local slug="$1" n="$2" head="$3" h12="${3:0:12}" root="${HARNESS:-${H:-}}" st safe psf psh d rb ids rc
  # shellcheck source=bin/lib/psc-body-repair.sh
  command -v pbr_build >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/psc-body-repair.sh" 2>/dev/null || return 1
  command -v pbr_build >/dev/null 2>&1 || return 1
  command -v lgk_load >/dev/null 2>&1 && lgk_load
  [ "${LGK_PSCREPAIR:-1}" = 1 ] || return 1
  [ -n "$root" ] && [ -r "$LGSC_OUT" ] && [ -r "$LGSC_BODY" ] && [ -n "$LGSC_REPO" ] || return 1
  # Once per head per process: gate 8 after gate 7 never tries again.
  [ -z "${_lgsc_repair_tried[$slug#$n@$head]+x}" ] || return 1
  _lgsc_repair_tried[$slug#$n@$head]=1
  st="$root/state/lead-review-enqueue"; safe=$(_lgsc_safe "$slug")
  psf="$st/selfcheck-$safe-$n-$h12"
  psh=$(cksum < "$LGSC_BODY" 2>/dev/null | cut -d' ' -f1)
  [ -n "$psh" ] || return 1
  grep -qxE "(repaired|repair-failed) $psh" "$psf" 2>/dev/null && return 1
  d=$(lgs_dir 2>/dev/null) || return 1
  rb="$d/psc-repair-$safe-$n"
  ids=$(pbr_build "$LGSC_REPO" "$LGSC_BASE" "$head" "$LGSC_BODY" "$(lgsc_refusals all)" "$rb") || return 1
  _lgsc_mark "$root" "$slug" "$n" "$h12" >/dev/null
  if ! gh_rest PATCH "repos/$slug/pulls/$n" -F "body=@$rb" >/dev/null 2>&1; then
    _lgsc_mark "$root" "$slug" "$n" "$h12" "repair-failed $psh" >/dev/null
    _lgt_log "$slug#$n @$h12: the self-check body repair did not post (HTTP ${GH_REST_STATUS:-000}); the hold stands, no retry for this body"
    return 1
  fi
  _lgsc_mark "$root" "$slug" "$n" "$h12" "repaired $psh" >/dev/null
  _lgt_log "$slug#$n @$h12: self-check repaired the body ($(printf '%s' "$ids" | tr '\n' ',' | sed 's/,$//')) from the plan in the diff; checking again"
  _LGSC_RECHECK_BODY="$rb"
  lgsc_run "$slug" "$n" "$head"; rc=$?
  _LGSC_RECHECK_BODY=""
  # The check cannot run on the new body: hold nothing, as lgsc_run rc 2 does.
  [ "$rc" = 2 ] && LGSC_OUT=""
  return 0
}

lgsc_hold() {
  local slug="$1" n="$2" head="$3" h12="${3:0:12}" out="$4" root="${HARNESS:-${H:-}}" st safe psf psh ps0 age d cf
  [ -n "$root" ] || { _lgt_log "$slug#$n @$h12: no harness root; self-check hold not kept"; return 11; }
  st="$root/state/lead-review-enqueue"; safe=$(_lgsc_safe "$slug")
  psf="$st/selfcheck-$safe-$n-$h12"
  psh=$(cksum < "$LGSC_BODY" 2>/dev/null | cut -d' ' -f1)
  _lgsc_mark "$root" "$slug" "$n" "$h12" >/dev/null
  ps0=$(head -1 "$psf" 2>/dev/null)
  if ! grep -qx "commented $psh" "$psf" 2>/dev/null; then
    d=$(lgs_dir 2>/dev/null) || d="${TMPDIR:-/tmp}"
    cf="$d/psc-comment-$safe-$n"
    if [ "$LGK_PSCMAX" -eq 0 ]; then
      # BH-5905: a 0-minute wait requests the review on this same tick.
      printf 'The pre-review self-check (`bin/pr-self-check.sh`, BH-5798) refused this PR body on head `%s`:\n\n%s\n\nThe lead review is requested now; the findings ride in its scope note.\n' \
        "$h12" "$(printf '%s\n' "$out" | sed 's/^/- /')" > "$cf"
    else
      printf 'The pre-review self-check (`bin/pr-self-check.sh`, BH-5798) refused this PR body on head `%s`, so no lead review is requested yet:\n\n%s\n\nFix the body (or the branch) and the next tick checks again. After %s minutes the lead review is requested anyway, with these findings in its notes.\n' \
        "$h12" "$(printf '%s\n' "$out" | sed 's/^/- /')" "$LGK_PSCMAX" > "$cf"
    fi
    # BH-8935: one marker line (head, body cksum) the merge conductor on the
    # hub reads, so no queue path clears this head while the refusal is open.
    # GitHub does not render it. Without the lib the comment posts as before.
    command -v psc_refusal_mark >/dev/null 2>&1 && printf '\n%s\n' "$(psc_refusal_mark "$head" "$psh")" >> "$cf"
    # BH-11452: gh_rest_comment (bin/lib/gh-rest.sh) sends the same POST. A
    # plain command, never $( ), so GH_REST_STATUS reaches the log line below.
    if gh_rest_comment "$slug" "$n" "$cf" 2>/dev/null; then
      _lgsc_mark "$root" "$slug" "$n" "$h12" "commented $psh" >/dev/null
    else
      _lgt_log "$slug#$n @$h12: the self-check comment did not post (HTTP ${GH_REST_STATUS:-000}); next tick retries"
    fi
  fi
  # BH-11103: a first line that is not a number fails open to the request. It
  # never reaches $(( )): under set -u a word there is an unbound variable.
  age=0
  [[ "$ps0" =~ ^[0-9]+$ ]] && age=$(( $(date +%s) - ps0 ))
  if [[ "$ps0" =~ ^[0-9]+$ ]] && [ "$age" -lt $((LGK_PSCMAX * 60)) ]; then
    lgs_skip_once "$slug" "$n" "$head" selfcheck \
      "not requested: self-check refused ($(printf '%s' "$out" | tr '\n' ';' | cut -c1-300)) — held ${age}s of ${LGK_PSCMAX}m"
    return 11
  fi
  # Gates 7 and 8 both pass here when both kinds of rule refused: one line.
  _lgt_once "psc-bound-$safe-$n-$h12" "$slug#$n @$h12: self-check still refused after ${LGK_PSCMAX}m; starting anyway with the findings in the job notes"
  return 0
}
