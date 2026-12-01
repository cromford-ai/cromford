#!/bin/bash
# Owner: BH-9417.2 (full event coverage). Sourced by bin/lib/gh-cache.sh.
# bin/lib/gh-cache-scope.sh — the scope seam of the gh shim cache: which tag an
# endpoint's entry carries, and which entries a wake (or a write on this box)
# makes stale. gh-cache.sh defines an inline default (the BH-8066 delete), so a
# box without this file behaves as before BH-9452.
# No `set -e`, no `exit`, no side effect at source time.
if [ -n "${GH_CACHE_SCOPE_LIB:-}" ]; then return 0 2>/dev/null; fi
GH_CACHE_SCOPE_LIB=1

# ghc_scope_tag <bare endpoint> — prints a tag (`<repo>~<obj>`) to use instead
# of ghc_tag's own, or nothing for "use the default tag". The default prints
# nothing.
ghc_scope_tag() { return 0; }

# ghc_wake_drop <dir> <repo_tag> <kind> <key> — make stale what a wake (or a
# write) of <kind> for <key> on <repo_tag> can change: the repo's list entries
# (<repo>~r~*), plus n-<N> for a number key or s-<sha12> for a hex key. The set
# ignores <kind>: unknown is never "drop less".
#
# EXPIRE, NOT DELETE (BH-9452). A deleted entry loses its ETag, so the next read
# is a full request that GitHub counts against the quota, even when nothing
# changed. On 2026-12-01 the hub saw about 330 wake rows an hour, and each one
# deleted the repo's lists and every sub-resource of the PR (pulls/N, files,
# reviews, commits, comments), when one of them had changed. So with
# GHC_EXPIRE=1 (knob GH_CACHE_WAKE_EXPIRE, default 1) the entry stays and its
# fetch time becomes 0. ghc_main then never serves it from the cache: the next
# read is a conditional request. A changed answer comes back as a 200 with the
# new body; an unchanged one as a 304, which GitHub does not count.
# GHC_EXPIRE=0 deletes, as before.
ghc_wake_drop() {
  local dir="${1:-}" repo="${2:-}" key fn=ghc_expire
  [ -n "$dir" ] && [ -n "$repo" ] || return 0
  [ -n "${GHC_EXPIRE:-}" ] || ghc_knobs "$dir" >/dev/null 2>&1
  [ "${GHC_EXPIRE:-1}" = 0 ] && fn=ghc_drop
  "$fn" "$dir/$repo~r~*"
  key=$(printf '%s' "${4:-}" | tr 'A-Z' 'a-z')
  if [[ "$key" =~ ^[0-9]{1,9}$ ]]; then "$fn" "$dir/$repo~n-$((10#$key))~*"
  elif [[ "$key" =~ ^[0-9a-f]{7,64}$ ]]; then "$fn" "$dir/$repo~s-${key:0:12}~*"
  fi
  return 0
}

# ghc_expire <glob…> — set the fetch time of each entry the glob names to 0,
# with the same ETag, rc, status and body (tmp + mv in the same dir). An entry
# that is not a v1 entry is removed. A glob of a repo's lists first writes the
# .rdrop stamp, as ghc_drop does, so ghc_sweep_covers never vouches for it.
ghc_expire() {
  local g f b r v at et rc st tmp
  for g in "$@"; do
    b="${g##*/}"; r=""
    case "$b" in *'~r~*') r="${b%'~r~*'}"; [[ "$r" =~ ^[a-z0-9._-]+__[a-z0-9._-]+$ ]] || r="" ;; esac
    if [ -n "$r" ] && [ -d "${g%/*}" ]; then
      { printf '%s\n' "$(ghc_now)" > "${g%/*}/.rdrop.$r.$$" && mv -f "${g%/*}/.rdrop.$r.$$" "${g%/*}/.rdrop.$r"; } 2>/dev/null
      rm -f "${g%/*}/.rdrop.$r.$$" 2>/dev/null
    fi
    for f in $g; do   # unquoted on purpose: $g is the glob
      [ -f "$f" ] || continue
      v=""; at=""; et=""; rc=""; st=""
      IFS=$'\t' read -r v at et rc st < "$f" 2>/dev/null
      if [ "$v" != v1 ] || [[ ! "$at" =~ ^[0-9]+$ ]] || [[ ! "$rc" =~ ^[0-9]+$ ]] \
         || [[ ! "$et" =~ ^(W/)?\"[^\"]*\"$ ]]; then
        rm -f "$f" 2>/dev/null; continue
      fi
      [ "$at" = 0 ] && continue
      tmp="${f%/*}/_tmp.${f##*~}.x${BASHPID:-$$}"
      if ! { { printf 'v1\t0\t%s\t%s\t%s\n' "$et" "$rc" "$st" && tail -n +2 "$f"; } > "$tmp" 2>/dev/null \
             && mv -f "$tmp" "$f" 2>/dev/null; }; then
        rm -f "$tmp" "$f" 2>/dev/null
      fi
    done
  done
  return 0
}
