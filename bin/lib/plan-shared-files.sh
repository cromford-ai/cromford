#!/bin/bash
# shellcheck shell=bash
# bin/lib/plan-shared-files.sh — item 2 of BH-10004 (BH-11476): a plan that
# names one of the project's hot files must give the reason, or use the folder.
# Sourced, functions only; nothing runs at source time. Safe under `set -u`.
#
#   psf_hot_join <project> <hotlist>   T1: add the project's stored hot files
#                                      (GET /api/hot-files, kind "file") to the
#                                      plan gate's hotlist; sets PSF_STATE; rc 0
#   psf_repair_on <project>            T2: rc 0 = the repair pass is on
#   psf_repair_secs <project>          T2: prints the repair call's time limit
#   psf_shared_state <plan-gate.txt>   prints ok | unlisted | unread | off
#   psf_shared_paths <plan-gate.txt>   prints the SHARED_UNLISTED/NOREASON paths
#   psf_repair_prompt <plan.md> <paths>  prints the repair prompt
#
# PSF_STATE after psf_hot_join:
#   joined:<n>    n hot files were in the answer; the hotlist now holds them;
#   none          the answer had no usable file row; the hotlist is unchanged;
#   off           knob PLAN_SHARED_HOT_FILES_TOP is 0 or bad; no request;
#   unread:<why>  no coordination DB, an outage, a wrong shape, a write error;
#                 the hotlist is unchanged.
# Every path is fail-open: the plan gate is a REPORT (plan-contract §11), and a
# read failure here never stops a plan.
#
# The hotlist ($BUILD/hotspots.txt, one path per line) is written by the
# verification-map render (the conflict hotspots) and read by bin/plan-gate.sh
# through PLAN_GATE_HOTSPOTS. After a join it is the sorted unique union.
#
# KNOBS (lib plan-hotspot, catalog/lanes.d/_lib.plan-hotspot.knobs.d/): read as
# the settings row lib.plan-hotspot.<project>.<key> or lib.plan-hotspot.<key>
# (lib_env_apply), then env, then the fallback below.

# The documented fallback of the knob PLAN_SHARED_HOT_FILES_TOP
# (catalog/lanes.d/_lib.plan-hotspot.knobs.d/PLAN_SHARED_HOT_FILES_TOP.json).
PSF_TOP_DEFAULT=50
PSF_TOP_MAX=500
# The documented fallback of the knob PLAN_SHARED_REPAIR (PLAN_SHARED_REPAIR.json).
PSF_REPAIR_DEFAULT=1
# The documented fallback of the knob PLAN_SHARED_REPAIR_S (PLAN_SHARED_REPAIR_S.json).
PSF_REPAIR_S_DEFAULT=600
PSF_REPAIR_S_MIN=60
PSF_REPAIR_S_MAX=1800
PSF_STATE=""

# _psf_knob <project> <ENV> — the knob value: settings row, then env. Empty = unset.
_psf_knob() {
  local p="${1:-}" name="${2:-}" root
  root="${HARNESS:-${H:-}}"
  (
    if ! command -v lib_env_apply >/dev/null 2>&1 && [ -n "$root" ] && [ -r "$root/bin/lib/lane-gate.sh" ]; then
      # shellcheck source=/dev/null
      . "$root/bin/lib/lane-gate.sh" >/dev/null 2>&1 || true
    fi
    command -v lib_env_apply >/dev/null 2>&1 && lib_env_apply plan-hotspot "$p" >/dev/null 2>&1
    printf '%s' "${!name-}"
  )
}

# _psf_path_ok <path> — a plain repo path (a copy of _hc_path_ok in
# bin/lib/hotspot-context.sh): no leading /, no .. segment, no whitespace or
# shell metacharacters. A name goes into a model prompt, so it must be plain.
_psf_path_ok() {
  local f="$1"
  [ "${#f}" -ge 1 ] && [ "${#f}" -le 200 ] || return 1
  case "$f" in /*|..|../*|*/..|*/../*) return 1 ;; esac
  printf '%s' "$f" | LC_ALL=C grep -qxE '[]A-Za-z0-9._@()/+[-]+' 2>/dev/null || return 1
  [ "$(printf '%s' "$f" | wc -l | tr -d ' ')" = 0 ]
}

# _psf_top <project> — prints the row limit; rc 1 = off (0, or a bad value).
_psf_top() {
  local v
  v=$(_psf_knob "${1:-}" PLAN_SHARED_HOT_FILES_TOP)
  [ -n "$v" ] || v=$PSF_TOP_DEFAULT
  case "$v" in
    *[!0-9]*) echo "PLAN_SHARED_BADKNOB PLAN_SHARED_HOT_FILES_TOP=$v (off)" >&2; return 1 ;;
  esac
  v=$((10#$v))
  if [ "$v" -gt "$PSF_TOP_MAX" ]; then
    echo "PLAN_SHARED_BADKNOB PLAN_SHARED_HOT_FILES_TOP=$v (over $PSF_TOP_MAX, off)" >&2; return 1
  fi
  [ "$v" -gt 0 ] || return 1
  printf '%s' "$v"
}

psf_hot_join() { # psf_hot_join <project> <hotlist>
  local p="${1:-}" hot="${2:-}" top lib body frc=0 names name n tmp
  PSF_STATE=""
  [ -n "$hot" ] || { PSF_STATE="unread:no hotlist path"; return 0; }
  top=$(_psf_top "$p") || { PSF_STATE=off; return 0; }
  grep -qE '^[A-Za-z0-9._-]{1,64}$' <<<"$p" || { PSF_STATE="unread:project name not usable"; return 0; }
  # Set and EMPTY: no coordination DB here (BH-1957), no request. UNSET goes on
  # to the client, which resolves the fleet worker.
  if [ -n "${JOBS_URL+set}" ] && [ -z "$JOBS_URL" ]; then PSF_STATE="unread:JOBS_URL is empty"; return 0; fi
  lib="$(dirname "${BASH_SOURCE[0]}")/../jobs-client.sh"
  [ -r "$lib" ] || { PSF_STATE="unread:bin/jobs-client.sh is not beside this lib"; return 0; }
  # A subshell: the client's globals and its `set -uo pipefail` stay out of the
  # caller. JOBS_ALERT=0: this read is optional evidence.
  body=$( JOBS_ALERT=0
          # shellcheck source=/dev/null
          . "$lib" >/dev/null 2>&1 || exit 1
          jobs_configured || exit 3
          _jobs_req GET "/api/hot-files?project=$p&limit=$top" 2>/dev/null ) || frc=$?
  if [ "$frc" = 3 ]; then PSF_STATE="unread:JOBS_URL resolved empty"; return 0; fi
  [ "$frc" = 0 ] || { PSF_STATE="unread:the jobs worker did not answer (rc $frc)"; return 0; }
  printf '%s' "$body" | jq -e 'type == "object" and (.hot_files | type == "array")' >/dev/null 2>&1 \
    || { PSF_STATE="unread:the answer is not a hot-files object"; return 0; }
  names=""
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    name=$(printf '%s' "$name" | base64 -d 2>/dev/null) || continue
    _psf_path_ok "$name" || continue
    names="$names$name"$'\n'
  done < <(printf '%s' "$body" | jq -r '.hot_files[] | select(type == "object" and .kind == "file")
            | (.name // "" | tostring | @base64)' 2>/dev/null)
  n=$(printf '%s' "$names" | LC_ALL=C sort -u | grep -c .)
  [ "$n" -gt 0 ] || { PSF_STATE=none; return 0; }
  tmp=$(mktemp "$(dirname "$hot")/.hotspots-join.XXXXXX" 2>/dev/null) \
    || { PSF_STATE="unread:cannot write beside $hot"; return 0; }
  if { [ -f "$hot" ] && cat "$hot"; printf '%s' "$names"; } | sed 's/\r$//' | grep . | LC_ALL=C sort -u > "$tmp" \
     && mv -f "$tmp" "$hot"; then
    PSF_STATE="joined:$n"
  else
    rm -f "$tmp"; PSF_STATE="unread:cannot write $hot"
  fi
  return 0
}

psf_repair_on() { # psf_repair_on <project> — rc 0 = on
  local v
  v=$(_psf_knob "${1:-}" PLAN_SHARED_REPAIR)
  [ -n "$v" ] || v=$PSF_REPAIR_DEFAULT
  case "$(printf '%s' "$v" | tr '[:upper:]' '[:lower:]')" in
    0|false|no|off) return 1 ;;
    1|true|yes|on) return 0 ;;
    *) echo "PLAN_SHARED_BADKNOB PLAN_SHARED_REPAIR=$v (treated as on)" >&2; return 0 ;;
  esac
}

psf_repair_secs() { # psf_repair_secs <project> — prints seconds
  local v
  v=$(_psf_knob "${1:-}" PLAN_SHARED_REPAIR_S)
  [ -n "$v" ] || { printf '%s' "$PSF_REPAIR_S_DEFAULT"; return 0; }
  case "$v" in
    *[!0-9]*) echo "PLAN_SHARED_BADKNOB PLAN_SHARED_REPAIR_S=$v (using $PSF_REPAIR_S_DEFAULT)" >&2
              printf '%s' "$PSF_REPAIR_S_DEFAULT"; return 0 ;;
  esac
  v=$((10#$v))
  if [ "$v" -lt "$PSF_REPAIR_S_MIN" ] || [ "$v" -gt "$PSF_REPAIR_S_MAX" ]; then
    echo "PLAN_SHARED_BADKNOB PLAN_SHARED_REPAIR_S=$v (not in $PSF_REPAIR_S_MIN..$PSF_REPAIR_S_MAX, using $PSF_REPAIR_S_DEFAULT)" >&2
    printf '%s' "$PSF_REPAIR_S_DEFAULT"; return 0
  fi
  printf '%s' "$v"
}

psf_shared_state() { # psf_shared_state <plan-gate.txt>
  local f="${1:-}" v
  [ -r "$f" ] && [ -f "$f" ] || { echo unread; return 0; }
  v=$(sed -n 's/^PLAN_SHARED:[[:space:]]*//p' "$f" | tail -1 | tr -d '[:space:]')
  case "$v" in
    ok|unlisted|unread) echo "$v" ;;
    '') echo off ;;
    *) echo unread ;;
  esac
}

psf_shared_paths() { # psf_shared_paths <plan-gate.txt> — one plain path per line
  local f="${1:-}" p
  [ -r "$f" ] || return 0
  while IFS= read -r p; do
    _psf_path_ok "$p" && printf '%s\n' "$p"
  done < <(sed -n 's/^  SHARED_\(UNLISTED\|NOREASON\): //p' "$f" | LC_ALL=C sort -u)
}

psf_repair_prompt() { # psf_repair_prompt <plan.md> <paths, one per line>
  local plan="${1:-}" paths="${2:-}" list
  list=$(printf '%s\n' "$paths" | grep . | sed 's/^/`/; s/$/`/' | paste -sd ';' - | sed 's/;/; /g')
  printf '%s' "Repair the plan at $plan IN PLACE (rewrite the file). The plan names these hot files of the project, files that many merged PRs changed lately, with no reason under '## Shared files': $list. For EACH of them do ONE of two things: (a) add one line under a '## Shared files' section (add the section if it is missing): '- \`<path>\`: <the reason this change must edit the shared file and cannot add a new file>'; or (b) move the change to a new file in the folder of that path (one small file per change, BH-10004), and name the new file in the plan instead of the hot file. Change nothing else about the plan's scope, approach or tasks. Keep every 'VALIDATE:' and 'SATISFIES:' line, the '## Acceptance tests', '## QA screens' and '## Size' sections, and the KIND, SLICE and SIZE lines exactly as they are."
}
