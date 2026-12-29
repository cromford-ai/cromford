#!/bin/bash
# bin/ticket-branch-sweep.sh [--dry-run] — delete finished rebuild branches
# (BH-11921). Hub, daily at 05:50Z (cron/lanes/792-ticket-branch-sweep.cron,
# behind the hub lease). No LLM call.
#
# A `ticket/<key>-rN` branch of a github-issues project goes only when ALL hold:
#   - its ticket is closed (tks_state; an open or unreadable ticket keeps it)
#   - it is not the head and not the base of an open PR (a deleted base closes
#     the PR stacked on it, BH-1483)
#   - it is not the head of a PR merged in the last merged_keep_days days
#   - it still points at the sha this run listed (a leased push)
# Any other name is never a candidate. An answer nobody can read keeps the
# branch. The decisions are in bin/lib/ticket-branch-sweep.sh.
#
# READS, per project: one `git ls-remote`, one open-PR list, one ticket read
# per TICKET, one PR read per branch that would go. Tickets are walked by
# number from (UTC day * reads_max) mod count, so a read cap covers other
# tickets each day and no state file is necessary. rc 75 from GitHub (a rate
# limit, or a read nobody can verify) ends the reads of the run.
#
# Settings rows (setting_get; a missing row, an outage or a bad value uses the
# code fallback, which for dry_run is 1):
#   ticket_branch_sweep.dry_run           1    1 = list only; --dry-run forces 1
#   ticket_branch_sweep.merged_keep_days  14   days a merged head stays
#   ticket_branch_sweep.reads_max         400  tickets read per project and run
#   ticket_branch_sweep.deletes_max       200  branches per project and run
# To delete for real, an operator reads one dry-run log and sets dry_run to 0.
#
# logs/ticket-branch-sweep.log, one line per run:
#   <ts> run dry=<0|1> read=<ticket/* refs listed> deleted=<n> would_delete=<n>
#   kept_open_pr=<n> kept_open_ticket=<n> kept_recent_merge=<n>
#   kept_unreadable=<n> other_name=<n> skipped_projects=<n> capped=<0|1> errors=<n>
# and, before it, one line per branch: `deleted|would-delete <slug> <branch>
# <sha>`. Restore: git push <remote> <sha>:refs/heads/<branch>.
# Branches past a cap are in `read` only, and capped=1.
#
# Exit 0 on every path but a wrong argument (2) and an empty fleet.conf (1).
# Env (test seams, not settable): TICKET_BRANCH_SWEEP_NOW (epoch seconds),
# TICKET_BRANCH_SWEEP_REMOTE_DIR (the remote of <slug> is <dir>/<slug>.git).
# OFF: flags/lane-off-ticket-branch-sweep (bin/harness-ctl.sh off ticket-branch-sweep).
# Doc: docs/notes/2026-12-27-BH-11921-delivery-numbers.md.
set -uo pipefail
H="${HARNESS:-/root/harness}"
SELF="$(cd "$(dirname "$0")" && pwd)"
FORCE_DRY=0
case "${1:-}" in
  '') ;;
  --dry-run) FORCE_DRY=1 ;;
  *) echo "usage: ticket-branch-sweep.sh [--dry-run]" >&2; exit 2 ;;
esac

. "$H/bin/lib/env-path.sh" 2>/dev/null || . "$SELF/lib/env-path.sh" 2>/dev/null \
  || harness_env_dir() { printf '%s\n' "${1:-$H}/env"; }
HENV=$(harness_env_dir "$H")
# shellcheck disable=SC1091
[ -r "$HENV/global.env" ] && { set -a; . "$HENV/global.env" 2>/dev/null; set +a; }

# shellcheck disable=SC1091
. "$H/bin/lib/lane-gate.sh" 2>/dev/null || . "$SELF/lib/lane-gate.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit ticket-branch-sweep
command -v lane_env_apply >/dev/null 2>&1 && lane_env_apply ticket-branch-sweep

mkdir -p "$H/logs" "$H/locks" 2>/dev/null
LOG="$H/logs/ticket-branch-sweep.log"
line() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$1" >> "$LOG"; }
exec 8>>"$H/locks/ticket-branch-sweep.lock"
flock -n 8 || { line "already running"; exit 0; }

# shellcheck source=bin/lib/ticket-branch-sweep.sh
. "$SELF/lib/ticket-branch-sweep.sh" || { line "run failed (bin/lib/ticket-branch-sweep.sh is missing)"; exit 0; }
# shellcheck source=bin/lib/ticket-state.sh
. "$SELF/lib/ticket-state.sh" || { line "run failed (bin/lib/ticket-state.sh is missing)"; exit 0; }
# shellcheck source=bin/lib/gh-app-auth.sh
. "$SELF/lib/gh-app-auth.sh" 2>/dev/null || true
# shellcheck source=bin/lib/gh-rest-list.sh
. "$SELF/lib/gh-rest-list.sh" || { line "run failed (bin/lib/gh-rest-list.sh is missing)"; exit 0; }
# shellcheck source=bin/lib/preplan-lib.sh
. "$SELF/lib/preplan-lib.sh" || { line "run failed (bin/lib/preplan-lib.sh is missing)"; exit 0; }
# shellcheck source=bin/jobs-client.sh
. "$SELF/jobs-client.sh" >/dev/null 2>&1 || true
set -uo pipefail
export GH_REST_OPTIONAL=1   # the shared quota reserve refuses this lane first

knob() { # knob <key> <fallback> <pattern>
  local v=""
  command -v setting_get >/dev/null 2>&1 && v=$(setting_get "$1" 2>/dev/null | tr -d '[:space:]')
  if [[ $v =~ $3 ]]; then KNOB="$v"; else KNOB="$2"; fi
}
# Each number here is the documented fallback of the settings row it names.
knob ticket_branch_sweep.dry_run 1 '^[01]$'; DRY="$KNOB"
knob ticket_branch_sweep.merged_keep_days 14 '^[1-9][0-9]{0,3}$'; KEEP_DAYS="$KNOB"
knob ticket_branch_sweep.reads_max 400 '^[1-9][0-9]{0,4}$'; READS_MAX="$KNOB"
knob ticket_branch_sweep.deletes_max 200 '^[1-9][0-9]{0,4}$'; DELETES_MAX="$KNOB"
[ "$FORCE_DRY" = 1 ] && DRY=1
NOW="${TICKET_BRANCH_SWEEP_NOW:-}"
[[ $NOW =~ ^[0-9]+$ ]] || NOW=$(date -u +%s)

PROJECTS=$("$SELF/fleet-projects-or-alert.sh" ticket-branch-sweep) || exit 1
WORK=$(mktemp -d "${TMPDIR:-/tmp}/ticket-branch-sweep-XXXXXX") || { line "run failed (mktemp)"; exit 0; }
trap 'rm -rf "$WORK"' EXIT
git init -q --bare "$WORK/git" >/dev/null 2>&1 || { line "run failed (git init)"; exit 0; }

READ=0; DELETED=0; WOULD=0; K_PR=0; K_TICKET=0; K_MERGE=0; K_UNREAD=0; OTHER=0; SKIPPED=0; CAPPED=0; ERRS=0
STOP=0   # 1 = GitHub refused a read: no more reads in this run

# with_auth <cmd...> — run a git command with the App token in the environment
# of a subshell. The token is in no argv, URL or log.
with_auth() (
  if [ -n "$TOK" ]; then
    export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.extraHeader
    GIT_CONFIG_VALUE_0="Authorization: Basic $(printf 'x-access-token:%s' "$TOK" | base64 -w 0)"
    export GIT_CONFIG_VALUE_0
  fi
  export GIT_TERMINAL_PROMPT=0
  "$@"
)

# sweep_branch <slug> <remote> <branch> <sha> — the last PR read, then delete.
sweep_branch() {
  local slug="$1" remote="$2" b="$3" sha="$4" rc=0
  GH_REASON=backstop gh_rest GET "repos/$slug/pulls?state=all&head=${slug%%/*}:$b&per_page=100" > "$WORK/head.json" || rc=$?
  if [ "$rc" = 75 ]; then STOP=1; K_UNREAD=$((K_UNREAD + 1)); return 0; fi
  [ "$rc" = 0 ] || { K_UNREAD=$((K_UNREAD + 1)); return 0; }
  case "$(tbs_verdict "$WORK/head.json" "$NOW" "$KEEP_DAYS")" in
    open-pr) K_PR=$((K_PR + 1)); return 0 ;;
    recent-merge) K_MERGE=$((K_MERGE + 1)); return 0 ;;
    delete) ;;
    *) K_UNREAD=$((K_UNREAD + 1)); return 0 ;;
  esac
  DONE=$((DONE + 1))
  if [ "$DRY" = 1 ]; then
    WOULD=$((WOULD + 1)); line "would-delete $slug $b $sha"
  elif with_auth tbs_delete "$WORK/git" "$remote" "$b" "$sha"; then
    DELETED=$((DELETED + 1)); line "deleted $slug $b $sha"
  else
    ERRS=$((ERRS + 1)); line "delete refused $slug $b $sha (it moved, or the push failed)"
  fi
}

sweep_project() {
  local p="$1" slug prefix remote sha ref b n rc st i at reads=0
  local -a tickets=()
  local -A open=() branches=()
  slug=$("$SELF/fleet-conf.sh" "$p" repo 2>/dev/null) || slug=""
  prefix=$(preplan_key_prefix "$H" "$p" 2>/dev/null) || prefix=""
  if ! [[ $slug =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || [ -z "$prefix" ]; then
    SKIPPED=$((SKIPPED + 1)); line "skip $p: no repo or no key prefix"; return 0
  fi
  if [ -n "${TICKET_BRANCH_SWEEP_REMOTE_DIR:-}" ]; then remote="$TICKET_BRANCH_SWEEP_REMOTE_DIR/$slug.git"
  else remote="https://github.com/$slug.git"; fi
  TOK=""
  if [ -x "$H/bin/gh-token.sh" ]; then
    if [ "$DRY" = 1 ]; then TOK=$("$H/bin/gh-token.sh" --read "$slug" 2>/dev/null); else TOK=$("$H/bin/gh-token.sh" "$slug" 2>/dev/null); fi
  fi
  command -v gh_auth_for >/dev/null 2>&1 && gh_auth_for "$slug"

  if ! with_auth git ls-remote --heads "$remote" 'refs/heads/ticket/*' > "$WORK/refs" 2>/dev/null; then
    ERRS=$((ERRS + 1)); line "skip $p: the branches of $slug could not be listed"; return 0
  fi
  while IFS=$'\t' read -r sha ref; do
    b="${ref#refs/heads/}"; READ=$((READ + 1))
    if n=$(tbs_candidate "$b" "$prefix"); then branches[$n]+="$b $sha"$'\n'; else OTHER=$((OTHER + 1)); fi
  done < "$WORK/refs"
  [ "${#branches[@]}" -gt 0 ] || return 0

  # 1,000 is the most gh_rest_pr_list_all returns: a full answer may be cut.
  rc=0; GH_REASON=backstop gh_rest_pr_list_all "$slug" open 1000 > "$WORK/open.json" || rc=$?
  [ "$rc" = 75 ] && [ "${GH_REST_REASON:-}" != empty ] && STOP=1
  if [ "$rc" != 0 ] || ! jq -e 'type == "array" and length < 1000' "$WORK/open.json" >/dev/null 2>&1 \
     || ! jq -r '.[] | .head.ref, .base.ref' "$WORK/open.json" > "$WORK/open.refs" 2>/dev/null; then
    ERRS=$((ERRS + 1)); line "skip $p: the open PRs of $slug could not be read in full"; return 0
  fi
  while IFS= read -r b; do [ -n "$b" ] && open[$b]=1; done < "$WORK/open.refs"

  mapfile -t tickets < <(printf '%s\n' "${!branches[@]}" | sort -n)
  DONE=0
  at=$(( (NOW / 86400 * READS_MAX) % ${#tickets[@]} ))
  for ((i = 0; i < ${#tickets[@]}; i++)); do
    if [ "$STOP" = 1 ] || [ "$reads" -ge "$READS_MAX" ] || [ "$DONE" -ge "$DELETES_MAX" ]; then CAPPED=1; return 0; fi
    n="${tickets[$(( (at + i) % ${#tickets[@]} ))]}"
    local -a todo=()
    while read -r b sha; do
      [ -n "$b" ] || continue
      if [ -n "${open[$b]:-}" ]; then K_PR=$((K_PR + 1)); else todo+=("$b $sha"); fi
    done <<<"${branches[$n]}"
    [ "${#todo[@]}" -gt 0 ] || continue
    reads=$((reads + 1)); rc=0
    st=$(tks_state "$H" "$p" "$n") || rc=$?
    [ "$rc" = 75 ] && STOP=1
    case "$rc:$st" in
      0:closed) ;;
      0:open) K_TICKET=$((K_TICKET + ${#todo[@]})); continue ;;
      *) K_UNREAD=$((K_UNREAD + ${#todo[@]})); continue ;;
    esac
    for b in "${todo[@]}"; do
      if [ "$STOP" = 1 ] || [ "$DONE" -ge "$DELETES_MAX" ]; then CAPPED=1; return 0; fi
      sweep_branch "$slug" "$remote" "${b% *}" "${b##* }"
    done
  done
  [ "$STOP" = 0 ] || CAPPED=1
}

# project-loop-ok: one daily pass; a GitHub rate limit ends the reads of the whole run (STOP), and the one count line covers every project. pl_dispatch would start every project against the same quota at the same time.
for P in $PROJECTS; do
  if [ "$STOP" = 1 ]; then CAPPED=1; break; fi
  # A board key does not say which board ticket it is, so only GitHub issues.
  if [ "$(tracker_adapter "$P" 2>/dev/null)" != github-issues ]; then SKIPPED=$((SKIPPED + 1)); continue; fi
  sweep_project "$P"
done
line "run dry=$DRY read=$READ deleted=$DELETED would_delete=$WOULD kept_open_pr=$K_PR kept_open_ticket=$K_TICKET kept_recent_merge=$K_MERGE kept_unreadable=$K_UNREAD other_name=$OTHER skipped_projects=$SKIPPED capped=$CAPPED errors=$ERRS"
exit 0
