#!/bin/bash
# shellcheck shell=bash
# bin/lib/onboard-gate-job.sh — BH-10544 (BH-9442 item 4): the onboarding
# builder gate, the pool machine half. fly/builder-runner.sh sources it for a
# job whose job.json carries `onboard_gate:{kind:"onboard_gate",...}` (an
# OG-<yyyymmddhhmmss> row the hub's bin/onboard-canary.sh queued) and calls
# ogj_run. It also runs as a script: bash onboard-gate-job.sh <repo> <project>
# <job.json> <result-file>. OGJ_LIB_ONLY=1 defines the functions and runs nothing.
#
# WHY. A repo onboarded with a box or repo setup fault (no node_modules, a red
# Postgres setup, a typecheck that runs out of heap) makes EVERY build
# `could-not-run` (2026-11-10: project-12, project-13, project-14 merged 0 of 16 PRs).
# The CI canary (bin/onboard-canary.sh) checks the repo's own CI only. This runs
# the harness's own builder steps once, on the pool image, before any ticket.
#
# WHAT. ogj_run <warm-clone> <project> <job.json> <result-file>:
#   box checks  free MB under ${TMPDIR:-/tmp} below the disk-guard row
#               DISK_HEADROOM_MIN_FREE_MB (fallback 8192) -> low-disk; no warm
#               clone -> no-repo; no default branch ref -> no-default-branch;
#               no temp dir -> no-tmp; the fresh clone fails -> clone.
#   clone       a fresh shallow fetch (file://, no network) of the warm clone's
#               DEFAULT branch: refs/remotes/origin/HEAD, else origin/$BASE_BRANCH,
#               else origin/main. Never the branch the warm clone has checked out.
#   4 steps, in the foreground, one at a time (BH-9288):
#     install    off: no package.json. pnpm-lock.yaml: corepack pnpm install
#                --frozen-lockfile; package-lock.json: npm ci --prefer-offline
#                --no-audit --no-fund; else npm install --no-audit --no-fund.
#                rc 124 install-timeout, "no space left on device" enospc, other
#                rc install.
#     typecheck  off: no package.json, or no tsconfig.build.json / tsconfig.json.
#                install not ok: no-install. npx tsc --noEmit [-p
#                tsconfig.build.json] at --max-old-space-size=<rebase_tsc_heap>.
#                rc 124 typecheck-timeout, rc 134/137 or "heap out of memory"
#                typecheck-oom, other rc fail:<rc> (a code red, not a fault).
#     db         off: pgt_enabled is false (fly-pool knob POOL_TEST_POSTGRES).
#                pgt_start rc 2 pg-low-disk, rc 3 pg-locale, other pg-start;
#                pgt_setup not 0: pg-setup.
#     unit       off: no package.json. no test:unit / test script:
#                no-test-script; install not ok: no-install; db on and not ok:
#                no-db. npm run <test:unit|test> with CI=1 (and the throwaway
#                DATABASE_URL when the db is up). rc 124 unit-timeout,
#                "no space left on device" enospc, other rc fail:<rc>.
#   RESULT line 1, written last (after pgt_stop and the temp dir removal):
#     OGATE_DONE <sha40> install=<v> typecheck=<v> db=<v> unit=<v>
#       <v> = ok | off | fail:<rc> | could-not-run:<name>
#     OGATE_BOX_FAILED <name> <detail>
#   Lines 2+ are `STEP <step> <v> <secs>s: <last output line>`, for a person.
#   rc 0 for OGATE_DONE, 1 for OGATE_BOX_FAILED. It never pushes, never
#   comments and never opens a PR: no GitHub CLI call and no push are made here.
#
# Knobs (rows lane.onboard-canary.<project>.<env lowercased>, then the env,
# then the fallback): ONBOARD_GATE_INSTALL_TIMEOUT_S (900),
# ONBOARD_GATE_TSC_TIMEOUT_S (900), ONBOARD_GATE_UNIT_TIMEOUT_S (1500).
# Test seams: OGJ_NPM, OGJ_NPX, OGJ_COREPACK (the command run for npm, npx and
# corepack), OGJ_LIB_ONLY.

_OGJ_SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The libs beside this file; no root is assumed. A synced harness carries all
# three. With one missing: no pg-test.sh reads db as off, no tsc-heap.sh runs
# tsc at 4096 MB, no disk-headroom.sh skips the disk check.
# shellcheck source=bin/lib/pg-test.sh
command -v pgt_start >/dev/null 2>&1 || . "$_OGJ_SELF/pg-test.sh" 2>/dev/null || true
# shellcheck source=bin/lib/tsc-heap.sh
command -v rebase_tsc_heap >/dev/null 2>&1 || . "$_OGJ_SELF/tsc-heap.sh" 2>/dev/null || true
# shellcheck source=bin/lib/disk-headroom.sh
command -v dh_free_mb >/dev/null 2>&1 || . "$_OGJ_SELF/disk-headroom.sh" 2>/dev/null || true

# _ogj_knob <ENV> <fallback> <project> — a positive whole number: the
# onboard-canary lane row (per project, then lane-wide), else the env, else the
# fallback. Resolved in a subshell so lane-gate.sh's globals stay out.
_ogj_knob() {
  local v="" lg root="${HARNESS:-${H:-}}"
  for lg in ${root:+"$root/bin/lib/lane-gate.sh"} "$_OGJ_SELF/lane-gate.sh"; do
    [ -r "$lg" ] || continue
    v=$( . "$lg" 2>/dev/null && lane_knob onboard-canary "$1" "${3:-}" 2>/dev/null )
    break
  done
  [[ "$v" =~ ^[1-9][0-9]{0,6}$ ]] || v="${!1:-}"
  [[ "$v" =~ ^[1-9][0-9]{0,6}$ ]] || v="$2"
  printf '%s' "$v"
}

# _ogj_tail <file> — the last non-empty line, one line, 200 chars.
_ogj_tail() { tr -d '\r' < "$1" 2>/dev/null | sed '/^[[:space:]]*$/d' | tail -1 | tr -s '[:space:]' ' ' | cut -c1-200; }

_ogj_enospc() { grep -qi 'no space left on device' "$1" 2>/dev/null; }

# _ogj_step <name> <v> <t0> <outfile> — one STEP line for the RESULT trailer.
_ogj_step() { OGJ_STEPS+=("STEP $1 $2 $(( $(date +%s) - $3 ))s: $(_ogj_tail "$4")"); }

# _ogj_box <result> <name> <detail> — the box-failure answer. rc 1.
_ogj_box() { printf 'OGATE_BOX_FAILED %s %s\n' "$2" "$(printf '%s' "$3" | tr -s '[:space:]' ' ' | cut -c1-200)" > "$1"; return 1; }

ogj_run() {
  local src="${1:-}" p="${2:-}" job="${3:-}" res="${4:-}"
  local npm="${OGJ_NPM:-npm}" npx="${OGJ_NPX:-npx}" corepack="${OGJ_COREPACK:-corepack}"
  local free min ref w c sha t0 rc heap flags="" script tins ttsc tunit
  local vi=off vt=off vd=off vu=off
  OGJ_STEPS=()
  [ -n "$res" ] || return 2
  [ -d "$src/.git" ] || { _ogj_box "$res" no-repo "no warm clone at $src"; return 1; }
  # The disk first (the disk-guard row lane.disk-guard.<project>.disk_headroom_min_free_mb;
  # 8192 is its fallback): no clone and no install on a full disk. df unreadable: go on.
  if command -v dh_free_mb >/dev/null 2>&1 && free=$(dh_free_mb "${TMPDIR:-/tmp}") && [[ "$free" =~ ^[0-9]+$ ]]; then
    min=$(PROJECT="$p" dh_knob DISK_HEADROOM_MIN_FREE_MB 8192 2>/dev/null)
    [[ "$min" =~ ^[0-9]+$ ]] || min=8192
    [ "$free" -ge "$min" ] || { _ogj_box "$res" low-disk "$free MB free under ${TMPDIR:-/tmp}, below DISK_HEADROOM_MIN_FREE_MB $min"; return 1; }
  fi
  # The default branch of the warm clone, never its checked-out branch.
  ref=$(git -C "$src" symbolic-ref -q refs/remotes/origin/HEAD 2>/dev/null)
  if [ -z "$ref" ] || ! git -C "$src" show-ref -q --verify "$ref" 2>/dev/null; then
    ref=""
    for c in ${BASE_BRANCH:+"refs/remotes/origin/$BASE_BRANCH"} refs/remotes/origin/main; do
      git -C "$src" show-ref -q --verify "$c" 2>/dev/null && { ref="$c"; break; }
    done
  fi
  [ -n "$ref" ] || { _ogj_box "$res" no-default-branch "no refs/remotes/origin/HEAD and no origin/${BASE_BRANCH:-main} in $src"; return 1; }
  w=$(mktemp -d "${TMPDIR:-/tmp}/ogj-$p.XXXXXX" 2>/dev/null) || { _ogj_box "$res" no-tmp "mktemp under ${TMPDIR:-/tmp} failed"; return 1; }
  if ! { git init -q "$w/clone" \
         && git -C "$w/clone" fetch -q --depth 1 "file://$src" "$ref" \
         && git -C "$w/clone" -c advice.detachedHead=false checkout -q FETCH_HEAD; } > "$w/clone.txt" 2>&1; then
    _ogj_box "$res" clone "$(_ogj_tail "$w/clone.txt")"; rm -rf -- "$w"; return 1
  fi
  sha=$(git -C "$w/clone" rev-parse HEAD 2>/dev/null)
  # The rows lane.onboard-canary.<project>.onboard_gate_{install,tsc,unit}_timeout_s;
  # 900 / 900 / 1500 are their fallbacks (the toolchain probe's npm and tsc
  # timeouts, and the build's suite timeout).
  tins=$(_ogj_knob ONBOARD_GATE_INSTALL_TIMEOUT_S 900 "$p")
  ttsc=$(_ogj_knob ONBOARD_GATE_TSC_TIMEOUT_S 900 "$p")
  tunit=$(_ogj_knob ONBOARD_GATE_UNIT_TIMEOUT_S 1500 "$p")

  # 1. install
  if [ -f "$w/clone/package.json" ]; then
    t0=$(date +%s)
    if [ -f "$w/clone/pnpm-lock.yaml" ]; then
      ( cd "$w/clone" && timeout "$tins" "$corepack" pnpm install --frozen-lockfile ) > "$w/install.txt" 2>&1; rc=$?
    elif [ -f "$w/clone/package-lock.json" ]; then
      ( cd "$w/clone" && timeout "$tins" "$npm" ci --prefer-offline --no-audit --no-fund ) > "$w/install.txt" 2>&1; rc=$?
    else
      ( cd "$w/clone" && timeout "$tins" "$npm" install --no-audit --no-fund ) > "$w/install.txt" 2>&1; rc=$?
    fi
    if [ "$rc" = 0 ]; then vi=ok
    elif [ "$rc" = 124 ]; then vi=could-not-run:install-timeout
    elif _ogj_enospc "$w/install.txt"; then vi=could-not-run:enospc
    else vi=could-not-run:install; fi
    _ogj_step install "$vi" "$t0" "$w/install.txt"
  fi

  # 2. typecheck
  if [ -f "$w/clone/package.json" ] && { [ -f "$w/clone/tsconfig.build.json" ] || [ -f "$w/clone/tsconfig.json" ]; }; then
    if [ "$vi" != ok ]; then vt=could-not-run:no-install
    else
      t0=$(date +%s)
      heap=$(cd "$w/clone" && rebase_tsc_heap "$p" 2>/dev/null); heap="${heap%% *}"
      [[ "$heap" =~ ^[0-9]+$ ]] || heap=4096
      [ -f "$w/clone/tsconfig.build.json" ] && flags="-p tsconfig.build.json"
      # shellcheck disable=SC2086 # flags is empty or two words on purpose
      ( cd "$w/clone" && NODE_OPTIONS="${NODE_OPTIONS:-} --max-old-space-size=$heap" \
          timeout "$ttsc" "$npx" tsc $flags --noEmit ) > "$w/typecheck.txt" 2>&1; rc=$?
      if [ "$rc" = 0 ]; then vt=ok
      elif [ "$rc" = 124 ]; then vt=could-not-run:typecheck-timeout
      elif [ "$rc" = 134 ] || [ "$rc" = 137 ] || grep -qi 'heap out of memory' "$w/typecheck.txt" 2>/dev/null; then vt=could-not-run:typecheck-oom
      else vt="fail:$rc"; fi
      _ogj_step typecheck "$vt" "$t0" "$w/typecheck.txt"
    fi
  fi

  # 3. database setup (the throwaway Postgres stays up for the unit suite)
  if ( PROJECT="$p"; pgt_enabled ) 2>/dev/null; then
    t0=$(date +%s)
    if ! command -v pgt_start >/dev/null 2>&1; then
      vd=could-not-run:pg-start; echo "no bin/lib/pg-test.sh on this box" > "$w/db.txt"
    else
      PROJECT="$p" pgt_start "$w/db.txt"; rc=$?
      case "$rc" in
        0) if ( cd "$w/clone" && PROJECT="$p" pgt_setup "$w/db.txt" ); then vd=ok; else vd=could-not-run:pg-setup; fi ;;
        2) vd=could-not-run:pg-low-disk ;;
        3) vd=could-not-run:pg-locale ;;
        *) vd=could-not-run:pg-start ;;
      esac
    fi
    _ogj_step db "$vd" "$t0" "$w/db.txt"
  fi

  # 4. unit suite
  if [ -f "$w/clone/package.json" ]; then
    script=$(jq -r 'if (.scripts["test:unit"] // "") != "" then "test:unit" elif (.scripts.test // "") != "" then "test" else "" end' \
      "$w/clone/package.json" 2>/dev/null)
    if [ -z "$script" ]; then vu=could-not-run:no-test-script
    elif [ "$vi" != ok ]; then vu=could-not-run:no-install
    elif [ "$vd" != off ] && [ "$vd" != ok ]; then vu=could-not-run:no-db
    else
      t0=$(date +%s)
      local envp=(env CI=1)
      if [ "$vd" = ok ] && command -v pgt_env >/dev/null 2>&1 && pgt_env; then envp=("${PGT_ENV[@]}" CI=1); fi
      ( cd "$w/clone" && "${envp[@]}" timeout "$tunit" "$npm" run "$script" ) > "$w/unit.txt" 2>&1; rc=$?
      if [ "$rc" = 0 ]; then vu=ok
      elif [ "$rc" = 124 ]; then vu=could-not-run:unit-timeout
      elif _ogj_enospc "$w/unit.txt"; then vu=could-not-run:enospc
      else vu="fail:$rc"; fi
      _ogj_step unit "$vu" "$t0" "$w/unit.txt"
    fi
  fi

  # Stop the throwaway and remove the tree on every path, then the answer.
  if [ "$vd" != off ] && command -v pgt_stop >/dev/null 2>&1; then pgt_stop >/dev/null 2>&1; fi
  rm -rf -- "$w"
  { printf 'OGATE_DONE %s install=%s typecheck=%s db=%s unit=%s\n' "$sha" "$vi" "$vt" "$vd" "$vu"
    [ "${#OGJ_STEPS[@]}" -gt 0 ] && printf '%s\n' "${OGJ_STEPS[@]}"
  } > "$res"
  return 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ] && [ "${OGJ_LIB_ONLY:-}" != 1 ]; then
  set -uo pipefail
  ogj_run "$@"
  exit $?
fi
