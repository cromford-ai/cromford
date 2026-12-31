#!/bin/bash
# shellcheck shell=bash
# bin/lib/console-preview-job.sh — the MACHINE side of a console preview pool
# row (BH-8030). Sourced, never executed: no `set -e`, no `exit`, nothing runs
# at source time. fly/builder-runner.sh run_console_preview_job is its one
# production caller.
#
# WHY. The hub ran at load 55-60, and the console preview lane
# (bin/console-preview-deploy.sh, cron 727) ran `npm ci` and `vite build` for
# each console PR head on it. Under the settings row
# lane_placement.console-preview-deploy = fly the hub queues ONE pool row per
# head instead, and a short-lived Fly pool machine runs the build and the Pages
# preview upload. PR selection, the state files, the preview binding check, QA
# and the PR comment stay on the hub.
#
# THE JOB (job.json, carried from the row meta by bin/lib/queue-row-job.sh):
#   {"key":"CP-<pr>-<head8>-<job>", ...,
#    "console_preview":{"kind":"console_preview","slug":"owner/repo","pr":<n>,
#      "head":"<40 hex>","alias":"<pages branch alias>","acct":"<account id>",
#      "project":"<pages project>","wrangler":"<x.y.z>"}}
#
# THE RESULT, line 1 one of (bin/result-prefix-ok.sh admits CPV_):
#   CPV_DEPLOYED <head>
#   CPV_HEAD_FAILED <why>          the head's own fault (npm ci, vite build, a
#                                  dist the lane or Pages refused)
#   CPV_BOX_FAILED <stage>: <why>  not the head's fault (job, repo, github,
#                                  fetch, config, token, build isolation, an
#                                  upload box error)
# then PR:, HEAD:, ALIAS:, STRIPPED: (only when cpv_copy_dist removed a file)
# and TIMINGS: total=<s>. The pool reap closes the row `done` with line 1, and
# the hub lane reads that line.
#
# THE SAME UNPRIVILEGED BUILD AS THE HUB. cpv_build_deploy (bin/lib/console-
# preview.sh) is the hub's own body: the head's tree is built as
# CONSOLE_PREVIEW_BUILD_USER (default nobody) with `npm ci --ignore-scripts`, a
# clean env and its own PID namespace; the deploy tree holds only the built
# dist/ and origin/main's Functions; wrangler is pinned.
#
# THE ROW DECIDES NOTHING (BH-11957). A row with alias `main` put a PR's build
# on the production console. So the machine reads the PR from GitHub: the head
# repo must be the base repo and the job's slug, the head sha must be the job's,
# and the alias is cpv_alias of the head branch. The project is
# console_pages_project and the account is the hub's cloudflare.env line, else
# origin/main's wrangler.jsonc. A row value that differs refuses the job, and so
# does a read that failed.
# The Pages token is /run/harness-env/cloudflare.env, pushed by bin/fly-pool.sh
# for this row only (mode 0600, root); the runner removes it after the job.
#
# Root: ${HARNESS:-/data/harness}.

_CPVJ_LIB=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)
declare -F cpv_build_deploy >/dev/null || . "$_CPVJ_LIB/console-preview.sh" || return 1

# _cpvj_field <job> <name> — one string field of .console_preview, or "".
_cpvj_field() { jq -r --arg f "$2" '(.console_preview // {})[$f] // "" | tostring' "$1" 2>/dev/null; }

# cpv_pool_job_run <repo> <job.json> <result-file> — rc 0 only on CPV_DEPLOYED.
cpv_pool_job_run() {
  local repo="${1:-}" job="${2:-}" out="${3:-}" slug pr head alias acct proj wr origin lo lsl t0 rc=0 why="" word stage
  local tmp="" hrepo brepo hsha href want
  local -
  set -uo pipefail
  t0=$(date -u +%s)
  slug=$(_cpvj_field "$job" slug); pr=$(_cpvj_field "$job" pr); head=$(_cpvj_field "$job" head)
  alias=$(_cpvj_field "$job" alias); acct=$(_cpvj_field "$job" acct); proj=$(_cpvj_field "$job" project)
  wr=$(_cpvj_field "$job" wrangler)
  CPV_B=""; CPV_D=""; CPV_STRIPPED=""
  stage=job
  if ! [[ "$slug" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then why="slug '$slug' is not owner/repo"
  elif ! [[ "$pr" =~ ^[0-9]+$ ]]; then why="pr '$pr' is not a number"
  elif ! [[ "$head" =~ ^[0-9a-f]{40}$ ]]; then why="head '$head' is not 40 hex"
  elif ! [[ "$alias" =~ ^[a-z0-9][a-z0-9-]{0,27}$ ]]; then why="alias '$alias' is not a Pages branch alias"
  elif ! [[ "$acct" =~ ^[0-9a-zA-Z-]{6,64}$ ]]; then why="acct is not an account id"
  elif ! [[ "$proj" =~ ^[a-z0-9][a-z0-9-]{0,57}$ ]]; then why="project '$proj' is not a Pages project name"
  elif ! [[ "$wr" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then why="wrangler '$wr' is not an exact version"
  fi
  if [ -z "$why" ]; then
    stage=repo
    origin=$(git -C "$repo" config --get remote.origin.url 2>/dev/null)
    origin=${origin%.git}; origin=${origin%/}
    if [ -z "$origin" ]; then why="no repo at $repo"
    else
      lo=$(printf '%s' "$origin" | tr '[:upper:]' '[:lower:]'); lsl=$(printf '%s' "$slug" | tr '[:upper:]' '[:lower:]')
      case "$lo" in
        */"$lsl"|*:"$lsl") ;;
        *) why="the slug $slug of the job is not the repo of this machine ($origin)" ;;
      esac
    fi
  fi
  if [ -z "$why" ]; then
    stage=github
    # One line per value, so an empty one keeps its place.
    tmp=$(mktemp -d "${TMPDIR:-/tmp}/cpvj.XXXXXX") || tmp=""
    if [ -z "$tmp" ]; then why="no temp dir"
    elif ! GH_REASON=backstop gh_rest GET "repos/$slug/pulls/$pr" > "$tmp/pr.json"; then why="PR #$pr did not read (HTTP ${GH_REST_STATUS:-000})"
    elif ! jq -er '(.head.repo.full_name // ""), .base.repo.full_name, .head.sha, .head.ref' "$tmp/pr.json" > "$tmp/pr.txt" 2>/dev/null; then
      why="the answer for PR #$pr did not parse"
    else
      { read -r hrepo; read -r brepo; read -r hsha; read -r href; } < "$tmp/pr.txt"
      want=$(cpv_alias "$href") || want=""
      if [ -z "$hrepo" ] || [ "${hrepo,,}" != "${brepo,,}" ] || [ "${hrepo,,}" != "${slug,,}" ]; then
        why="the head repo '${hrepo:-deleted}' of PR #$pr is not $slug"
      elif [ "$hsha" != "$head" ]; then why="head ${head:0:12} is not the head of PR #$pr (${hsha:0:12})"
      elif [ -z "$want" ] || [ "$alias" != "$want" ]; then
        why="the alias '$alias' of the job is not the alias of branch '$href' (${want:-reserved})"
      fi
    fi
  fi
  if [ -z "$why" ]; then
    stage=fetch
    # Explicit destinations: a --depth clone is single-branch, and a bare fetch
    # of main would land in FETCH_HEAD only (bin/lib/rebase-job.sh step 3).
    if ! git -C "$repo" fetch -q --no-write-fetch-head origin "+refs/heads/main:refs/remotes/origin/main" "refs/pull/$pr/head" >/dev/null 2>&1; then
      why="git fetch of main and refs/pull/$pr/head failed"
    elif ! git -C "$repo" cat-file -e "$head^{commit}" 2>/dev/null; then
      why="head ${head:0:12} is not refs/pull/$pr/head any more"
    fi
  fi
  CPV_CFENV="${CPV_POOL_CFENV:-/run/harness-env/cloudflare.env}"
  if [ -z "$why" ]; then
    stage=config
    # The account as bin/console-preview-deploy.sh reads it on the hub.
    want=$( unset CLOUDFLARE_ACCOUNT_ID; set -a; . "$CPV_CFENV" >/dev/null 2>&1; set +a; printf '%s' "${CLOUDFLARE_ACCOUNT_ID:-}" )
    if [ -z "$want" ]; then
      mkdir -p "$tmp/worker/jobs"
      git -C "$repo" show origin/main:worker/jobs/wrangler.jsonc > "$tmp/worker/jobs/wrangler.jsonc" 2>/dev/null
      want=$(CLOUDFLARE_ACCOUNT_ID="" console_pages_account_id "$tmp") || want=""
    fi
    if [ "$proj" != "$(console_pages_project)" ]; then why="the project '$proj' of the job is not this machine's ($(console_pages_project))"
    elif [ -z "$want" ]; then why="no Cloudflare account id in $CPV_CFENV or origin/main's worker/jobs/wrangler.jsonc"
    elif [ "$acct" != "$want" ]; then why="the account of the job is not the configured account"
    fi
  fi
  if [ -z "$why" ]; then
    stage=token
    CPV_TOKV=$( set -a; . "$CPV_CFENV" >/dev/null 2>&1; set +a; printf '%s' "${CLOUDFLARE_API_TOKEN:-}" )
    [ -n "$CPV_TOKV" ] || why="no CLOUDFLARE_API_TOKEN in $CPV_CFENV"
  fi
  if [ -n "$why" ]; then
    word="CPV_BOX_FAILED $stage: $why"
  else
    CPV_CO="$repo"; CPV_BT="${CONSOLE_PREVIEW_BUILD_TMP:-/tmp}"; CPV_SNAP_DIR="${CPV_POOL_SNAP_DIR:-${TMPDIR:-/tmp}}"
    CPV_ACCT="$acct"; CPV_WRANGLER="$wr"
    cpv_build_deploy "$pr" "$alias" "$head" "-" || rc=$?
    case "$rc" in
      0) word="CPV_DEPLOYED $head" ;;
      1) word="CPV_HEAD_FAILED ${CPV_HEAD_WHY:-the build of the head failed}" ;;
      *) word="CPV_BOX_FAILED ${BOX_STAGE:-build}: ${BOX_WHY:-no reason}" ;;
    esac
  fi
  case "$CPV_B" in */console-preview-build.?*) rm -rf -- "$CPV_B" ;; esac
  case "$CPV_D" in */console-preview-snap.?*) rm -rf -- "$CPV_D" ;; esac
  case "$tmp" in */cpvj.??????) rm -rf -- "$tmp" ;; esac
  CPV_B=""; CPV_D=""; CPV_TOKV=""
  word=$(printf '%s' "$word" | tr '\n\t\r' '   ' | cut -c1-400)
  {
    printf '%s\nPR: %s\nHEAD: %s\nALIAS: %s\n' "$word" "${pr:--}" "${head:--}" "${alias:--}"
    [ -z "${CPV_STRIPPED:-}" ] || printf 'STRIPPED:%s\n' "$CPV_STRIPPED"
    printf 'TIMINGS: total=%s\n' "$(( $(date -u +%s) - t0 ))"
  } > "$out"
  [ "${word%% *}" = CPV_DEPLOYED ]
}
