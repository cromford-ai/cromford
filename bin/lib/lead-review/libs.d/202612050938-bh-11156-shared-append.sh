#!/bin/bash
# shellcheck shell=bash
# bin/lib/lead-review/libs.d/202612050938-bh-11156-shared-append.sh — one optional lib of bin/lead-review.sh (docs/notes/2026-10-19-BH-7455-lead-review-libs.md). Sourced at top level, never run.
# BH-11156 (item 4 of BH-10004): a PR that appends lines at the end of a known
# shared page whose folder exists on the base gets one [NOTE] line in the
# review prompt (rule "Shared pages and lists"). bin/lead-review.sh is not
# edited (the operator #7410437408): this file wraps hc_section (0190 loads it; this
# name sorts after 0190 under LC_ALL=C), so the block ends the prompt's
# `## Conflict hotspots` section. The block reads review_one's locals `sha`
# and `base` (bash dynamic scope: review_one calls hc_section directly) and
# the global WT (the review worktree, origin/<base> fetched).
# tests/shared-append-review.bh-11156-test.sh pins those names (R11).
# Never fails a review: a git error is no line plus one log line.

# The code fallback of the knob LEAD_REVIEW_SHARED_PAGES (settings row
# lane.lead-review.lead_review_shared_pages,
# catalog/lanes.d/lead-review.knobs.d/LEAD_REVIEW_SHARED_PAGES.json):
# space-separated <page>=<folder>/ pairs. `off` = no pair.
LRSA_PAIRS_DEFAULT='docs/API.md=docs/api/ docs/DATABASE.md=docs/database/ docs/verification-map/README.md=docs/verification-map/entries/ docs/recent-changes.md=docs/recent-changes.d/ CHANGELOG.md=changelog.d/'

_lrsa_log() { if declare -F log >/dev/null; then log "shared-append: $*"; else echo "shared-append: $*" >&2; fi; }

# lrsa_pairs — one <page>=<folder>/ pair per line.
lrsa_pairs() {
  local v="${LEAD_REVIEW_SHARED_PAGES:-$LRSA_PAIRS_DEFAULT}" p
  [ "$v" = off ] && return 0
  for p in $v; do
    case "$p" in
      ?*=?*) printf '%s\n' "$p" ;;
      *) _lrsa_log "pair '$p' in LEAD_REVIEW_SHARED_PAGES is not <page>=<folder>/; skipped" ;;
    esac
  done
}

# lrsa_scan <repo-dir> <base-ref> <head-sha> — one [NOTE] line per known
# shared page that the diff appends to at its end while its folder exists at
# the merge base. Prints nothing when there is no hit. rc 0 always.
lrsa_scan() {
  local r="$1" b="$2" h="$3" mb changed pair page folder n hunk ob oc nc nd add=0
  mb=$(git -C "$r" merge-base "$b" "$h" 2>/dev/null) || { _lrsa_log "no merge base of $b and ${h:0:12} in $r; no check"; return 0; }
  changed=$(git -C "$r" -c core.quotepath=off diff --no-ext-diff --name-only "$mb" "$h" 2>/dev/null) \
    || { _lrsa_log "git diff $b...${h:0:12} failed in $r; no check"; return 0; }
  while IFS= read -r pair; do
    page=${pair%%=*}; folder=${pair#*=}; folder=${folder%/}
    [ -n "$page" ] && [ -n "$folder" ] || continue
    grep -qxF -- "$page" <<<"$changed" || continue
    [ -n "$(git -C "$r" ls-tree -d "$mb" -- "$folder" 2>/dev/null)" ] || continue
    git -C "$r" cat-file -e "$h:$page" 2>/dev/null || continue
    # awk counts a last line with no newline too.
    n=$(git -C "$r" cat-file blob "$h:$page" 2>/dev/null | awk 'END{print NR}')
    add=0
    while IFS= read -r hunk; do
      # @@ -ob[,oc] +nb[,nd] @@ ; a missing count is 1.
      [[ $hunk =~ ^@@\ -[0-9]+(,([0-9]+))?\ \+([0-9]+)(,([0-9]+))?\ @@ ]] || continue
      oc=${BASH_REMATCH[2]:-1}; ob=${BASH_REMATCH[3]}; nd=${BASH_REMATCH[5]:-1}
      if [ "$oc" = 0 ] && [ "$nd" -gt 0 ] && [ $((ob + nd - 1)) = "$n" ]; then add=$nd; fi
    done < <(git -C "$r" diff --no-ext-diff --no-color -U0 "$mb" "$h" -- "$page" 2>/dev/null | grep '^@@ ')
    [ "$add" -gt 0 ] || continue
    printf -- '- [NOTE] shared-append: %s gets %s line(s) at its end and its folder %s/ exists on %s. Put the entry in a new file in %s/ (rule "Shared pages and lists", BH-10004).\n' \
      "$page" "$add" "$folder" "$b" "$folder"
  done < <(lrsa_pairs)
  return 0
}

# lrsa_block — the block for the review in progress: WT (global), sha and base
# (review_one's locals). Prints nothing with no finding or a missing input.
lrsa_block() {
  local out
  if [ -z "${WT:-}" ] || [ -z "${sha:-}" ] || [ -z "${base:-}" ]; then
    _lrsa_log "WT, sha or base is empty (WT='${WT:-}' sha='${sha:-}' base='${base:-}'); no shared-append check"
    return 0
  fi
  out=$(lrsa_scan "$WT" "origin/$base" "$sha")
  [ -n "$out" ] || return 0
  printf '\nShared-page appends (BH-10004):\n%s\n' "$out"
}

# The wrap: once, and only when 0190 loaded hc_section. HC_STATE and the rc
# stay the base function's.
if declare -F hc_section >/dev/null; then
  if ! declare -F _lrsa_hc_section_base >/dev/null; then
    eval "$(declare -f hc_section | sed '1s/^hc_section /_lrsa_hc_section_base /')"
    hc_section() { local _lrsa_rc=0; _lrsa_hc_section_base "$@" || _lrsa_rc=$?; lrsa_block; return "$_lrsa_rc"; }
  fi
else
  _lrsa_log "hc_section is not loaded (bin/lib/hotspot-context.sh); the review prompt carries no shared-append notes this tick"
fi
