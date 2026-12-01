#!/bin/bash
# Owner: BH-10460 (the prr-sweep stamp vouches). Sourced by bin/lib/gh-cache.sh.
# bin/lib/gh-cache-sweep.sh — the sweep seam of the gh shim cache. ghc_main asks
# it whether the missed-webhook backstop re-validated an entry that is older
# than GH_CACHE_EVENT_MAX_S (an n-<N> entry), or older than GH_CACHE_TTL_S (a
# repo list or search entry, tag <repo>~r). gh-cache.sh defines an inline
# default that always answers rc 1.
#
# The backstop is bin/prr-sweep.sh (BH-9939). It reads each repo's open PRs from
# GitHub once per PRR_SWEEP_INTERVAL_MIN, compares them with the PR record and
# repairs each difference. This seam reads the files that lane and the wake
# mirror already keep. It makes 0 network calls and writes no file.
#
# READS (each one missing, unreadable or malformed gives rc 1):
#   state/prr-sweep/sweeps.tsv   `<T0>\t<owner>_<name>` (lowercase), one row per
#                                COMPLETE sweep (bin/prr-sweep.sh, the case 0 arm
#                                at the end of the file). T0 is the sweep start.
#   state/prr-sweep/fixes.tsv    `<T0>\t<owner>/<name>\t<n>\t<field>`, one row per
#                                repaired field (ledger_add). T0 is the start of
#                                the sweep that made the fix. A missing file is
#                                "no fix": prr-sweep writes it on its first fix.
#   state/pr-snapshot/<Owner>_<name>/wakes.state and changed.tsv, the wake mirror
#                                (bin/lib/pr-snapshot-wakes.sh, read through its
#                                own _prsw_state). This seam never refreshes it.
#   state/gh-cache/.knobs        field 5 is PR_RECORD_LIST_MAX_AGE_S (ghc_knobs).
#
# A process that sources this file and later sources bin/lib/pr-snapshot.sh
# still gets the real prs_wake_seen: the include guard of the wake lib is unset
# again below, so pr-snapshot.sh re-sources it over its own default.
# No `set -e`, no `exit`, no side effect at source time.
if [ -n "${GH_CACHE_SWEEP_LIB:-}" ]; then return 0 2>/dev/null; fi
GH_CACHE_SWEEP_LIB=1

if ! command -v _prsw_state >/dev/null 2>&1; then
  # shellcheck source=bin/lib/pr-snapshot-wakes.sh
  [ -r "$(dirname "${BASH_SOURCE[0]}")/pr-snapshot-wakes.sh" ] \
    && . "$(dirname "${BASH_SOURCE[0]}")/pr-snapshot-wakes.sh" 2>/dev/null
  unset PR_SNAPSHOT_WAKES_LIB
fi

# ghc_list_max_age <cache dir> — prints the trust window in seconds. Order: env
# PR_RECORD_LIST_MAX_AGE_S; then field 5 of <dir>/.knobs while that file is
# younger than LANE_GATE_CACHE_S (the window ghc_knobs uses); then 3900. A value
# that is not a whole number is 3900. 0 = off: the stamp vouches for nothing.
ghc_list_max_age() {
  local dir="${1:-}" v="${PR_RECORD_LIST_MAX_AGE_S:-}" fa="" fl="" now win
  if [ -z "$v" ] && [ -n "$dir" ] && [ -r "$dir/.knobs" ]; then
    read -r _ _ fa _ fl _ < "$dir/.knobs" 2>/dev/null
    win="${LANE_GATE_CACHE_S:-60}"
    case "$win" in ''|*[!0-9]*) win=60 ;; esac
    now=$(ghc_now 2>/dev/null)
    if [[ "$fa" =~ ^[0-9]{1,12}$ ]] && [[ "$now" =~ ^[0-9]+$ ]] \
       && [ $((now - 10#$fa)) -ge 0 ] && [ $((now - 10#$fa)) -lt "$win" ]; then
      v="$fl"
    fi
  fi
  # fallback for the settings row lib.pr-record.pr_record_list_max_age_s
  # (catalog/lanes.d/_lib.pr-record.knobs.d/PR_RECORD_LIST_MAX_AGE_S.json)
  [[ "$v" =~ ^[0-9]{1,9}$ ]] || v=3900
  printf '%s' "$((10#$v))"
}

# ghc_sweep_covers <dir> <tag> <fetched_epoch> — rc 0 only when ALL hold:
#   C1 the tag is <repo>~n-<N> or <repo>~r, and <repo> is owner__name. An
#      s-<sha12> entry is never covered: a commit status or check run is not a
#      field every sweep compares.
#   C2 GHC_LPATH (ghc_main sets it to the bare request path) is not the bare PR
#      read repos/<o>/<r>/pulls/<N> (any query string). Its mergeable and
#      mergeable_state change with no field a sweep compares (a merge to main),
#      so it keeps the GH_CACHE_EVENT_MAX_S bound (lead review of #9597).
#      Nor is it an issue comment list repos/<o>/<r>/issues/<N>/comments (any
#      query string, BH-11135). A comment edit by the fleet's own App writes no
#      wake (BH-9934 self-echo), the PATCH to issues/comments/<id> drops only
#      the repo tag, and no sweep compares a comment body. So this entry also
#      keeps the GH_CACHE_EVENT_MAX_S bound; after it, one conditional request.
#   C3 W = ghc_list_max_age <dir> is above 0.
#   C4 sweeps.tsv holds a row of this repo. S1 = its largest T0, S0 = its
#      largest T0 at or below fetched (0 when none). S1 > fetched and
#      0 <= now - S1 < W.
#   C5 fixes.tsv holds no row of this repo with T0 >= S0 for this PR (an n tag)
#      or for any PR (an r tag). A fix row carries its sweep's start, so a sweep
#      that ran across the fetch writes rows at or above S0; without that floor
#      the next clean sweep would vouch for the stale entry.
#   C6 exactly one wake mirror dir whose lowercase name is owner_name, with
#      complete = 1, feed_fresh = 1, 0 < cov <= fetched, read > fetched,
#      0 <= now - read < W and now - fetched < PRSW_KEEP_S. Its changed.tsv has
#      no row whose minute bucket end (at - at%60 + 60) is above fetched, with
#      key N (an n tag) or with any key (an r tag). A row of this PR (or repo)
#      with an epoch that is not a number counts as a fix or a wake.
#   C7 for an r tag: fetched > each of <dir>/.rdrop.<repo> and <dir>/.rdrop._all
#      (the time ghc_drop last dropped the repo lists; a missing file is 0).
# Any other case is rc 1. now is ghc_now (GH_CACHE_NOW is the test clock).
ghc_sweep_covers() {
  local dir="${1:-}" tag="${2:-}" fetched="${3:-}" repo obj num="" own nam key slug st w now
  local s0 s1 f d n m keep b
  [ -n "$dir" ] || return 1
  [[ "$fetched" =~ ^[0-9]{1,12}$ ]] || return 1
  fetched=$((10#$fetched))
  repo="${tag%%~*}"; obj="${tag#*~}"
  [ "$tag" = "$repo~$obj" ] || return 1
  [[ "$repo" =~ ^[a-z0-9._-]+__[a-z0-9._-]+$ ]] || return 1
  [[ "$obj" =~ ^(r|n-[0-9]{1,9})$ ]] || return 1
  [ "$obj" = r ] || num=$((10#${obj#n-}))
  [[ "${GHC_LPATH:-}" =~ ^repos/[^/]+/[^/]+/pulls/[0-9]+(\?.*)?$ ]] && return 1
  [[ "${GHC_LPATH:-}" =~ ^repos/[^/]+/[^/]+/issues/[0-9]+/comments(\?.*)?$ ]] && return 1
  command -v _prsw_state >/dev/null 2>&1 || return 1
  own="${repo%%__*}"; nam="${repo#*__}"
  key="${own}_${nam}"; slug="$own/$nam"
  st="${dir%/}"; st="${st%/*}"
  w=$(ghc_list_max_age "$dir")
  [[ "$w" =~ ^[0-9]+$ ]] && [ "$w" -gt 0 ] || return 1
  now=$(ghc_now 2>/dev/null) || return 1
  [[ "$now" =~ ^[0-9]+$ ]] || return 1
  # C4 the prr-sweep stamp
  f="$st/prr-sweep/sweeps.tsv"
  [ -f "$f" ] && [ -r "$f" ] || return 1
  read -r s1 s0 < <(awk -F'\t' -v k="$key" -v t="$fetched" '
    NF == 2 && $2 == k && $1 ~ /^[0-9]+$/ { v = $1 + 0; if (v > a) a = v; if (v <= t && v > b) b = v }
    END { printf "%d %d\n", a, b }' "$f" 2>/dev/null)
  [[ "${s1:-}" =~ ^[0-9]+$ ]] && [[ "${s0:-}" =~ ^[0-9]+$ ]] || return 1
  [ "$s1" -gt "$fetched" ] || return 1
  [ $((now - s1)) -ge 0 ] && [ $((now - s1)) -lt "$w" ] || return 1
  # C5 no prr-sweep fix since S0
  f="$st/prr-sweep/fixes.tsv"
  if [ -e "$f" ]; then
    [ -f "$f" ] && [ -r "$f" ] || return 1
    awk -F'\t' -v r="$slug" -v n="${num:--}" -v s="$s0" '
      tolower($2) == r && (n == "-" || ($3 ~ /^[0-9]+$/ && ($3 + 0) == (n + 0))) && ($1 !~ /^[0-9]+$/ || ($1 + 0) >= s) { f = 1; exit }
      END { exit f ? 0 : 1 }' "$f" 2>/dev/null && return 1
  fi
  # C6 the wake mirror: exactly one dir of this repo, any case
  m=""; n=0
  for d in "$st/pr-snapshot"/*/; do
    [ -d "$d" ] || continue
    d="${d%/}"; b="${d##*/}"
    [ "${b,,}" = "$key" ] || continue
    m="$d"; n=$((n + 1))
  done
  [ "$n" = 1 ] || return 1
  [ -r "$m/wakes.state" ] || return 1
  _prsw_state "$m"
  [ "$PRSW_COMPLETE" = 1 ] && [ "$PRSW_FRESH" = 1 ] || return 1
  [ "$PRSW_COV" -gt 0 ] && [ "$PRSW_COV" -le "$fetched" ] && [ "$PRSW_READ" -gt "$fetched" ] || return 1
  [ $((now - PRSW_READ)) -ge 0 ] && [ $((now - PRSW_READ)) -lt "$w" ] || return 1
  keep="${PRSW_KEEP_S:-}"   # the mirror's own row horizon, set by pr-snapshot-wakes.sh
  [[ "$keep" =~ ^[0-9]+$ ]] && [ $((now - fetched)) -lt "$keep" ] || return 1
  if [ -e "$m/changed.tsv" ]; then
    [ -r "$m/changed.tsv" ] || return 1
    awk -F'\t' -v y="${num:--}" -v s="$fetched" '
      NF >= 4 && (y == "-" || $2 == y) && ($4 !~ /^[0-9]+$/ || $4 - $4 % 60 + 60 > s) { f = 1; exit }
      END { exit f ? 0 : 1 }' "$m/changed.tsv" 2>/dev/null && return 1
  fi
  # C7 a list drop at or after the fetch
  if [ "$obj" = r ]; then
    for f in "${dir%/}/.rdrop.$repo" "${dir%/}/.rdrop._all"; do
      d=0
      [ -r "$f" ] && { d=""; read -r d _ < "$f" 2>/dev/null; }   # an unreadable stamp is not 0
      [[ "$d" =~ ^[0-9]{1,12}$ ]] || return 1
      [ "$fetched" -gt $((10#$d)) ] || return 1
    done
  fi
  return 0
}
