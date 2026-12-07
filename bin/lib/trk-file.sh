#!/bin/bash
# bin/lib/trk-file.sh — BH-7923 (wave 5 of #7916): the ONE filer seam. A lane
# that files a ticket calls trk_file_once: it searches the project's tracker
# first and creates the ticket only when no open ticket already answers the
# search. A filer never calls tracker_create without it.
#
# Sourced, never executed: no `set -e`, no `exit`, no output and no write at
# source time, safe under the caller's `set -u`. Sourcing it twice is inert.
# It sources bin/lib/tracker.sh and bin/lib/gh-rest.sh (beside this file
# first, then $HARNESS/bin/lib) only when their functions are not defined yet,
# so a test's gh_rest fake that is already defined stays in place.
#
#   trk_file_once <slug> <query> <titlefile> <bodyfile> [--exact] [--marker <text>] [--any-state] [--label <l>]...
#
# 1. KIND. bin/project-of.sh --repo <slug> ($HARNESS/bin first, then beside
#    this lib) names the fleet project. A project that resolves gets
#    tracker_context <project> trk-file; a context that fails is rc 1 with
#    `trk-file: <slug>: no tracker context (<TRK_CTX_MISSING>)`, and nothing
#    is sent: a resolved project never falls back to GitHub. On github-issues
#    TRK_SLUG is <slug>. A slug outside fleet.conf is github-issues with
#    TRK_SLUG=<slug> (the path every filer took before this seam).
# 2. SEARCH. tracker_search <query>. rc 75 is 75, any other failure is rc 1.
#    Nothing is filed on either.
# 3. MATCH. The rows whose state is open and whose title holds <query>
#    (case-insensitive). With --exact, the rows whose state is open and whose
#    title EQUALS <query> (case-sensitive, the query trimmed of leading and
#    trailing whitespace the way tracker_search trims it). With --marker,
#    each such row is read (tracker_read) and kept only when its body holds
#    the marker. A read that fails is rc 1
#    (75 when the read was rate-limited), and nothing is filed.
#    --any-state (needs --marker) keeps closed rows too: a caller whose marker
#    names one unit of work forever (roadmap-file's wave/slice) reuses the
#    closed issue instead of filing that work a second time.
# 4. CAP. No match, and the search answered exactly trk_search.max_rows rows:
#    rc 1, `trk-file: search full at <n> rows; a duplicate is not ruled out`.
# 5. EXISTING. The first match prints {"action":"existing",id,key,url}, rc 0.
# 6. DRY RUN. TRK_DRY=1 and no match prints {"action":"would-create"}, rc 0,
#    and sends no create. Steps 1 to 4 still run as reads, with TRK_DRY off
#    for them: under TRK_DRY=1 tracker_adapter reads no settings row and
#    answers fleet.conf column 4, which is `-` (GitHub) for a Linear or Jira
#    project. A dry run must search the tracker a live run would file on.
# 7. CREATE. tracker_create <titlefile> <bodyfile> [--label <l>]... once.
#    rc 75 is 75, any other failure is rc 1. rc 0 means the ticket EXISTS,
#    even with a non-empty relationErrors (one stderr line names them; never
#    a second create).
# 8. LABELS. Each requested label the read-back does not carry gets ONE
#    tracker_label_add. A failure adds it to labelsMissing; the rc stays 0.
# 9. It prints {"action":"created",id,key,url,relationErrors:[…],labelsMissing:[…]}, rc 0.
#
# RETURN CODES: 0 a ticket exists (existing or created; would-create on a dry
# run), 1 no ticket and the caller retries next tick, 75 rate-limited (retry
# later; never read as "absent"). stdout is the one JSON line on rc 0 and
# nothing otherwise. The body and any token never reach stdout, stderr or a log.
# Tests: tests/trk-file.bh-7923-test.sh, tests/filers-dedupe-create-test.sh,
# tests/filers-dedupe-create.bh-11450-test.sh (--exact, up10, staff).

if ! command -v tracker_search >/dev/null 2>&1; then
  if [ -r "$(dirname "${BASH_SOURCE[0]}")/tracker.sh" ]; then
    # shellcheck source=bin/lib/tracker.sh
    . "$(dirname "${BASH_SOURCE[0]}")/tracker.sh"
  elif [ -n "${HARNESS:-}" ] && [ -r "$HARNESS/bin/lib/tracker.sh" ]; then
    # shellcheck source=/dev/null
    . "$HARNESS/bin/lib/tracker.sh"
  fi
fi
if ! command -v gh_rest >/dev/null 2>&1; then
  if [ -r "$(dirname "${BASH_SOURCE[0]}")/gh-rest.sh" ]; then
    # shellcheck source=bin/lib/gh-rest.sh
    . "$(dirname "${BASH_SOURCE[0]}")/gh-rest.sh"
  elif [ -n "${HARNESS:-}" ] && [ -r "$HARNESS/bin/lib/gh-rest.sh" ]; then
    # shellcheck source=/dev/null
    . "$HARNESS/bin/lib/gh-rest.sh"
  fi
fi

_trkf_dir() { dirname "${BASH_SOURCE[0]}"; }

# _trkf_kind <slug> — step 1. Sets the tracker context in this shell. rc 1 and
# one stderr line when a resolved project has no context.
_trkf_kind() {
  local slug="$1" root="${HARNESS:-${H:-}}" pof="" p=""
  [ -n "$root" ] && [ -x "$root/bin/project-of.sh" ] && pof="$root/bin/project-of.sh"
  [ -n "$pof" ] || { [ -x "$(_trkf_dir)/../project-of.sh" ] && pof="$(_trkf_dir)/../project-of.sh"; }
  [ -n "$pof" ] && p=$("$pof" --repo "$slug" 2>/dev/null) || p=""
  p="${p%%$'\n'*}"
  if [ -n "$p" ]; then
    if ! tracker_context "$p" trk-file; then
      printf 'trk-file: %s: no tracker context (%s)\n' "$slug" "${TRK_CTX_MISSING:-unknown}" >&2
      return 1
    fi
    [ "${TRK_ADAPTER:-}" = github-issues ] && TRK_SLUG="$slug"
    return 0
  fi
  tracker_load github-issues || { printf 'trk-file: %s: the github-issues adapter did not load\n' "$slug" >&2; return 1; }
  TRK_SLUG="$slug"
  return 0
}

trk_file_once() {
  local slug="${1:-}" q="${2:-}" tf="${3:-}" bf="${4:-}" marker="" rows rc=0 max n ids id full out rel lm='[]' l dry=0 exact=0 qt anys=0
  local -a labels=() largs=()
  [ $# -ge 4 ] || { printf 'trk-file: usage: trk_file_once <slug> <query> <titlefile> <bodyfile> [--exact] [--marker <text>] [--any-state] [--label <l>]...\n' >&2; return 1; }
  command -v tracker_search >/dev/null 2>&1 || { printf 'trk-file: bin/lib/tracker.sh is not loaded\n' >&2; return 1; }
  [[ "$slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || { printf 'trk-file: %s is not an owner/repo slug\n' "$(_trk_sq "$slug")" >&2; return 1; }
  [ -f "$tf" ] && [ -r "$tf" ] && [ -f "$bf" ] && [ -r "$bf" ] || { printf 'trk-file: the title or body file is not readable\n' >&2; return 1; }
  shift 4
  while [ $# -gt 0 ]; do
    case "$1" in
      --exact)  exact=1; shift; continue ;;
      --any-state) anys=1; shift; continue ;;
      --marker) [ $# -ge 2 ] && [ -n "$2" ] || { printf 'trk-file: --marker needs a value\n' >&2; return 1; }
                marker="$2" ;;
      --label)  [ $# -ge 2 ] && [ -n "$2" ] || { printf 'trk-file: --label needs a value\n' >&2; return 1; }
                labels+=("$2"); largs+=(--label "$2") ;;
      *) printf 'trk-file: trk_file_once does not take %s\n' "$(_trk_sq "$1")" >&2; return 1 ;;
    esac
    shift 2
  done
  [ "$anys" = 0 ] || [ -n "$marker" ] || { printf 'trk-file: --any-state needs --marker\n' >&2; return 1; }
  # Step 6: the caller's dry flag decides only the write; every read is live.
  [ "${TRK_DRY:-0}" = 1 ] && dry=1
  local TRK_DRY=0

  _trkf_kind "$slug" || return 1

  # 2. search. The cap is read in THIS shell so the search's subshell reuses it.
  _trk_search_max >/dev/null
  max=$(_trk_search_max 2>/dev/null)
  rows=$(tracker_search "$q") || rc=$?
  if [ "$rc" != 0 ]; then
    [ "$rc" = 75 ] && { printf 'trk-file: %s search was rate-limited; nothing filed\n' "$slug" >&2; return 75; }
    printf 'trk-file: %s search failed (rc %s); nothing filed\n' "$slug" "$rc" >&2
    return 1
  fi
  n=$(printf '%s' "$rows" | jq 'length' 2>/dev/null)
  [[ "$n" =~ ^[0-9]+$ ]] || { printf 'trk-file: %s search answered no list; nothing filed\n' "$slug" >&2; return 1; }

  # 3. match: open, the title holds (--exact: equals) the query, then the
  # marker in the body.
  if [ "$exact" = 1 ]; then
    qt="${q#"${q%%[![:space:]]*}"}"; qt="${qt%"${qt##*[![:space:]]}"}"
    ids=$(printf '%s' "$rows" | jq -r --arg q "$qt" --argjson a "$anys" \
      '.[] | select((.state == "open" or $a == 1) and (.title // "") == $q) | .id' 2>/dev/null)
  else
    ids=$(printf '%s' "$rows" | jq -r --arg q "$q" --argjson a "$anys" \
      '.[] | select((.state == "open" or $a == 1) and ((.title // "") | ascii_downcase | contains($q | ascii_downcase))) | .id' 2>/dev/null)
  fi
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    if [ -n "$marker" ]; then
      rc=0; full=$(tracker_read "$id") || rc=$?
      if [ "$rc" != 0 ]; then
        printf 'trk-file: %s read of %s failed (rc %s); nothing filed\n' "$slug" "$id" "$rc" >&2
        [ "$rc" = 75 ] && return 75
        return 1
      fi
      printf '%s' "$full" | jq -e --arg m "$marker" '(.body // "") | contains($m)' >/dev/null 2>&1 || continue
    fi
    # 5. existing: the first match.
    printf '%s' "$rows" | jq -c --arg id "$id" \
      'first(.[] | select(.id == $id)) | {action: "existing", id, key, url: (.url // null)}'
    return 0
  done <<<"$ids"

  # 4. cap: a full page with no match does not rule a duplicate out.
  if [ "$n" -ge "$max" ]; then
    printf 'trk-file: search full at %s rows; a duplicate is not ruled out\n' "$n" >&2
    return 1
  fi

  # 6. a dry run stops before the write.
  if [ "$dry" = 1 ]; then printf '{"action":"would-create"}\n'; return 0; fi

  # 7. create, once.
  rc=0; out=$(tracker_create "$tf" "$bf" "${largs[@]}") || rc=$?
  if [ "$rc" != 0 ]; then
    [ "$rc" = 75 ] && { printf 'trk-file: %s create was rate-limited; nothing filed\n' "$slug" >&2; return 75; }
    printf 'trk-file: %s create failed (rc %s); nothing filed\n' "$slug" "$rc" >&2
    return 1
  fi
  id=$(printf '%s' "$out" | jq -r '.id // empty' 2>/dev/null)
  [ -n "$id" ] || { printf 'trk-file: %s create answered rc 0 with no id\n' "$slug" >&2; return 1; }
  rel=$(printf '%s' "$out" | jq -c '.relationErrors // [] | if type == "array" then . else [tostring] end' 2>/dev/null) || rel='[]'
  [ "$rel" = '[]' ] || printf 'trk-file: %s created %s with relation errors: %s\n' "$slug" "$id" "$(printf '%s' "$rel" | jq -r 'join("; ")')" >&2

  # 8. labels the read-back does not carry: one label_add each.
  for l in ${labels[@]+"${labels[@]}"}; do
    printf '%s' "$out" | jq -e --arg l "$l" 'any((.labels // [])[]?; (tostring | ascii_downcase) == ($l | ascii_downcase))' >/dev/null 2>&1 && continue
    if ! tracker_label_add "$id" "$l" >/dev/null 2>&1; then
      lm=$(jq -c --arg l "$l" '. + [$l]' <<<"$lm")
      printf 'trk-file: %s label %s was not added to %s\n' "$slug" "$l" "$id" >&2
    fi
  done

  # 9. the one line.
  printf '%s' "$out" | jq -c --argjson r "$rel" --argjson lm "$lm" \
    '{action: "created", id, key, url: (.url // null), relationErrors: $r, labelsMissing: $lm}'
  return 0
}
