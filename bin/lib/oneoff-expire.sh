#!/bin/bash
# bin/lib/oneoff-expire.sh — the weekly expiry step for bin/oneoff/ scripts
# (BH-10666). Sourced by bin/hotspot-split-ticket.sh, never executed.
#
# oneoff_expire_run <slug> <harness-root> [dry-run 0|1]
#   1. Local only: `<root>/bin/test-impact.sh --root <root> orphans --callers
#      --expired` (the rule: bin/lib/orphans-callers.py). A tree with no file
#      under bin/oneoff/ has no expired script and runs nothing. 0 rows = the
#      summary line and return: no GitHub call on this path.
#   2. The suite of an expired bin/oneoff/<x>.<ext> is every tests/ file whose
#      name starts with <x> and whose text names oneoff/<x>.<ext>. A shared
#      suite that only mentions it is never deleted.
#   3. GitHub, through gh_rest (bin/lib/gh-rest.sh, the caller sources it):
#      (a) GET pulls?state=open&per_page=100: an open PR whose head ref starts
#          `oneoff-expire/` = pr=exists, stop (at most 1 open PR). A full page
#          of 100 cannot prove there is none: pr=failed, no POST.
#      (b) GET git/ref/heads/main  (c) GET git/commits/<sha>
#      (d) POST git/trees, one `sha: null` entry per deleted file
#      (e) POST git/commits  (f) POST git/refs refs/heads/oneoff-expire/<today>
#      (g) POST pulls (base main). The body: a table (script, lines, EXPIRES,
#          reason) and one `TEST-CHANGE:` line per deleted suite. Never merges.
#   Any non-2xx stops the step: pr=failed and one warn alert, id oneoff-expire,
#   naming the step and the HTTP status (and a stray branch when (f) worked and
#   (g) did not). A run that ends pr=none, pr=exists or pr=<url> resolves it.
#   dry-run 1: (a) only, then `would: open …`; no POST and no alert.
#
# Summary line, in the caller's log:
#   oneoff-expire repo=<slug> expired=<n> pr=<url|none|exists|failed> dry_run=<0|1>
#
# Knob ONEOFF_EXPIRE_ENABLED (catalog/lanes.d/hotspot-split-ticket.knobs.d/
# ONEOFF_EXPIRE_ENABLED.json; fallback 1): 0 = `oneoff-expire: off`, nothing
# else. A value other than 0 or 1 is one log line and the step does not run.
# TI_TODAY (YYYY-MM-DD) pins the date for tests; empty = today, UTC.
# The step never changes the caller's exit code: it always returns 0.

_oe_log() { if declare -F log >/dev/null; then log "$*"; else printf '%s\n' "$*" >&2; fi; }

_oe_alert() { # _oe_alert <lane-alert args...>
  [ "${_OE_DRY:-0}" = 1 ] && return 0
  "$_OE_ROOT/bin/lane-alert.sh" "$@" >/dev/null 2>&1 || true
}

# _oe_fail <step> <detail> — pr=failed and the one warn alert.
_oe_fail() {
  _OE_PR=failed
  _oe_log "oneoff-expire: $1 failed: $2"
  _oe_alert --severity warn --id oneoff-expire hotspot-split-ticket \
    "One-off expiry PR not opened: $1 failed ($2). See logs/hotspot-split-ticket.log."
}

oneoff_expire_run() {
  local slug="${1:-}" root="${2:-}" dry="${3:-0}" today w n rc f t s stem bname lines exp
  local base_sha tree_sha new_tree new_commit branch url title
  _OE_ROOT="$root"; _OE_DRY="$dry"; _OE_PR=none
  if [ -z "$slug" ] || [ -z "$root" ] || [ ! -d "$root/bin" ]; then
    _oe_log "oneoff-expire: no repo slug or no harness root; skipped"; return 0
  fi
  case "${ONEOFF_EXPIRE_ENABLED:-1}" in
    1) ;;
    0) _oe_log "oneoff-expire: off (ONEOFF_EXPIRE_ENABLED=0)"; return 0 ;;
    *) _oe_log "oneoff-expire: ONEOFF_EXPIRE_ENABLED='$(printf '%s' "$ONEOFF_EXPIRE_ENABLED" | tr -cd '[:print:]' | cut -c1-20)' is not 0 or 1; skipped"
       return 0 ;;
  esac
  today="${TI_TODAY:-$(date -u +%F)}"
  w=$(mktemp -d "${TMPDIR:-/tmp}/oneoff-expire.XXXXXX") || { _oe_fail list "no temp dir"; _oe_summary "$slug" 0 "$dry"; return 0; }

  # ── 1. the expired list, local ──
  : > "$w/expired"
  if [ -n "$(find "$root/bin/oneoff" -type f 2>/dev/null | head -1)" ]; then
    rc=0; TI_TODAY="$today" "$root/bin/test-impact.sh" --root "$root" orphans --callers --expired > "$w/expired" 2> "$w/expired.err" || rc=$?
    if [ "$rc" != 0 ]; then
      _oe_fail "the expired list" "test-impact.sh rc=$rc: $(head -c 200 "$w/expired.err" | tr '\n' ' ')"
      _oe_summary "$slug" 0 "$dry"; rm -rf "$w"; return 0
    fi
  fi
  n=$(grep -c . "$w/expired")
  if [ "$n" = 0 ]; then
    _oe_summary "$slug" 0 "$dry"
    _oe_alert --resolve --id oneoff-expire hotspot-split-ticket "One-off expiry runs again."
    rm -rf "$w"; return 0
  fi

  # ── 2. scripts and their suites ──
  : > "$w/paths"; : > "$w/table"; : > "$w/testchange"
  while IFS=$'\t' read -r f t; do
    [ -f "$root/$f" ] || continue
    exp=${t#expired:}
    lines=$(wc -l < "$root/$f" | tr -d ' ')
    printf '%s\n' "$f" >> "$w/paths"
    printf '| `%s` | %s | %s | expired |\n' "$f" "$lines" "$exp" >> "$w/table"
    bname=$(basename "$f"); stem=${bname%.*}
    while IFS= read -r s; do
      [ -n "$s" ] || continue
      grep -qF "oneoff/$bname" "$root/$s" 2>/dev/null || continue
      printf '%s\n' "$s" >> "$w/paths"
      printf 'TEST-CHANGE: `%s`: the source is deleted in this PR\n' "$s" >> "$w/testchange"
    # The stem then '.' or '-': tests/run-product-test.sh is not run.sh's suite.
    done < <(cd "$root" && find tests -type f \( -name "$stem.*" -o -name "$stem-*" \) 2>/dev/null | LC_ALL=C sort)
  done < "$w/expired"

  # ── 3a. at most 1 open PR ──
  # The lane's own auth (the App identity when the box has it), as step 6 of
  # bin/hotspot-split-ticket.sh arms it.
  command -v gh_default_auth_for_slug >/dev/null 2>&1 && { gh_default_auth_for_slug "$slug" >/dev/null 2>&1 || true; }
  rc=0; GH_REASON=backstop GH_ETAG=0 gh_rest GET "repos/$slug/pulls?state=open&per_page=100" > "$w/pulls.json" || rc=$?
  if [ "$rc" != 0 ] || ! jq -e 'type == "array"' "$w/pulls.json" >/dev/null 2>&1; then
    _oe_fail "GET pulls" "HTTP ${GH_REST_STATUS:-000}"; _oe_summary "$slug" "$n" "$dry"; rm -rf "$w"; return 0
  fi
  if [ -n "$(jq -r '[.[] | select((.head.ref // "") | startswith("oneoff-expire/")) | .number][0] // empty' "$w/pulls.json")" ]; then
    _OE_PR=exists; _oe_log "oneoff-expire: an oneoff-expire/ PR is already open; nothing opened"
    _oe_summary "$slug" "$n" "$dry"
    _oe_alert --resolve --id oneoff-expire hotspot-split-ticket "One-off expiry runs again."
    rm -rf "$w"; return 0
  fi
  if [ "$(jq length "$w/pulls.json")" -ge 100 ]; then
    _oe_fail "GET pulls" "a full page of 100 open PRs cannot prove there is no open oneoff-expire/ PR"
    _oe_summary "$slug" "$n" "$dry"; rm -rf "$w"; return 0
  fi
  branch="oneoff-expire/$today"
  title="Delete $n expired bin/oneoff/ script(s)"
  if [ "$dry" = 1 ]; then
    _oe_log "would: open '$title' from $branch, deleting: $(tr '\n' ' ' < "$w/paths")"
    _oe_summary "$slug" "$n" "$dry"; rm -rf "$w"; return 0
  fi

  # ── 3b-3g. one commit on a new branch, one PR ──
  rc=0; GH_REASON=backstop GH_ETAG=0 gh_rest GET "repos/$slug/git/ref/heads/main" > "$w/ref.json" || rc=$?
  base_sha=$(jq -r '.object.sha // empty' "$w/ref.json" 2>/dev/null)
  if [ "$rc" != 0 ] || [ -z "$base_sha" ]; then
    _oe_fail "GET git/ref/heads/main" "HTTP ${GH_REST_STATUS:-000}"; _oe_summary "$slug" "$n" "$dry"; rm -rf "$w"; return 0; fi
  rc=0; GH_REASON=backstop GH_ETAG=0 gh_rest GET "repos/$slug/git/commits/$base_sha" > "$w/commit.json" || rc=$?
  tree_sha=$(jq -r '.tree.sha // empty' "$w/commit.json" 2>/dev/null)
  if [ "$rc" != 0 ] || [ -z "$tree_sha" ]; then
    _oe_fail "GET git/commits" "HTTP ${GH_REST_STATUS:-000}"; _oe_summary "$slug" "$n" "$dry"; rm -rf "$w"; return 0; fi

  : > "$w/entries"
  while IFS= read -r f; do
    if [ -x "$root/$f" ]; then t=100755; else t=100644; fi
    jq -nc --arg p "$f" --arg m "$t" '{path: $p, mode: $m, type: "blob", sha: null}' >> "$w/entries"
  done < "$w/paths"
  jq -s --arg b "$tree_sha" '{base_tree: $b, tree: .}' "$w/entries" > "$w/tree.in" || {
    _oe_fail "POST git/trees" "the request body could not be built"; _oe_summary "$slug" "$n" "$dry"; rm -rf "$w"; return 0; }
  rc=0; gh_rest POST "repos/$slug/git/trees" --input "$w/tree.in" > "$w/tree.json" || rc=$?
  new_tree=$(jq -r '.sha // empty' "$w/tree.json" 2>/dev/null)
  if [ "$rc" != 0 ] || [ -z "$new_tree" ]; then
    _oe_fail "POST git/trees" "HTTP ${GH_REST_STATUS:-000}"; _oe_summary "$slug" "$n" "$dry"; rm -rf "$w"; return 0; fi

  jq -n --arg m "$title (hotspot-split-ticket, BH-10666)" --arg t "$new_tree" --arg p "$base_sha" \
    '{message: $m, tree: $t, parents: [$p]}' > "$w/commit.in"
  rc=0; gh_rest POST "repos/$slug/git/commits" --input "$w/commit.in" > "$w/newcommit.json" || rc=$?
  new_commit=$(jq -r '.sha // empty' "$w/newcommit.json" 2>/dev/null)
  if [ "$rc" != 0 ] || [ -z "$new_commit" ]; then
    _oe_fail "POST git/commits" "HTTP ${GH_REST_STATUS:-000}"; _oe_summary "$slug" "$n" "$dry"; rm -rf "$w"; return 0; fi

  jq -n --arg r "refs/heads/$branch" --arg s "$new_commit" '{ref: $r, sha: $s}' > "$w/ref.in"
  rc=0; gh_rest POST "repos/$slug/git/refs" --input "$w/ref.in" > "$w/newref.json" || rc=$?
  if [ "$rc" != 0 ]; then
    _oe_fail "POST git/refs" "HTTP ${GH_REST_STATUS:-000}"; _oe_summary "$slug" "$n" "$dry"; rm -rf "$w"; return 0; fi

  {
    printf 'The weekly hotspot-split-ticket lane deletes the bin/oneoff/ scripts whose `# EXPIRES:` date is past (BH-10666).\n\n'
    printf '| script | lines | EXPIRES | reason |\n|---|---|---|---|\n'
    cat "$w/table"
    printf '\n'
    if [ -s "$w/testchange" ]; then cat "$w/testchange"; else printf 'No suite names these scripts.\n'; fi
    printf '\nOpened by bin/lib/oneoff-expire.sh. It never merges.\n'
  } > "$w/body.md"
  # >>> pr trailers (BH-3987)
  [ -r "${BASH_SOURCE[0]%/*}/pr-trailers.sh" ] && . "${BASH_SOURCE[0]%/*}/pr-trailers.sh"
  if command -v pr_trailers_apply >/dev/null 2>&1; then
    pr_trailers_apply "$w/body.md" lane:hotspot-split-ticket none \
      || _oe_log "oneoff-expire: pr trailers: could not write the body file; the PR opens without trailers"
  fi
  jq -n --arg t "$title" --arg h "$branch" --rawfile b "$w/body.md" '{title: $t, head: $h, base: "main", body: $b}' > "$w/pr.in"
  rc=0; gh_rest POST "repos/$slug/pulls" --input "$w/pr.in" > "$w/pr.json" || rc=$?
  # <<< pr trailers
  url=$(jq -r '.html_url // empty' "$w/pr.json" 2>/dev/null)
  if [ "$rc" != 0 ] || [ -z "$url" ]; then
    _oe_fail "POST pulls" "HTTP ${GH_REST_STATUS:-000}; the branch $branch exists with no PR, delete it by hand"
    _oe_summary "$slug" "$n" "$dry"; rm -rf "$w"; return 0
  fi
  _OE_PR=$url
  _oe_log "oneoff-expire: opened $url ($n script(s))"
  _oe_summary "$slug" "$n" "$dry"
  _oe_alert --resolve --id oneoff-expire hotspot-split-ticket "One-off expiry runs again."
  rm -rf "$w"; return 0
}

_oe_summary() { _oe_log "oneoff-expire repo=$1 expired=$2 pr=$_OE_PR dry_run=$3"; }
