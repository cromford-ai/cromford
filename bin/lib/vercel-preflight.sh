# shellcheck shell=bash
# bin/lib/vercel-preflight.sh — the Vercel preflight of bin/load-project.sh
# (BH-10979, slice C2 of #9211). Sourced, never executed: functions only, no
# output, no `set` change and no trap on source.
#
# WHY. #9211: four repos were loaded, and 11 of their PRs died red because
# Vercel refused to deploy commits whose author was not a member of the Vercel
# team. Nothing in the load checked that the deploy host accepts the fleet's
# commit identity. This preflight pushes ONE empty commit, authored and
# committed as THE row (GI_NAME / GI_EMAIL, bin/lib/git-identity.sh), on a
# scratch branch, and waits for Vercel to make a deployment of that sha.
#
#   vp_target <project> <flag> <conf>
#       Prints `<team> <pid>`: from <flag> (`team_.../prj_...`) when it is set,
#       else from the exact-name, uncommented row of <project> in <conf>
#       (vercel.conf: `<project> <teamId> <projectId> <domain>`). rc 1 when
#       neither names a Vercel project (the load then skips the preflight).
#   vp_run <slug> <base> <team> <pid>
#       1. GET repos/<slug>/git/ref/heads/<base>  -> the parent sha
#       2. GET repos/<slug>/git/commits/<parent>  -> its tree (so the commit is empty)
#       3. POST repos/<slug>/git/commits          -> the commit, author AND committer
#          = the row; an empty row email is refused before any write
#       4. POST repos/<slug>/git/refs             -> refs/heads/harness-vercel-preflight-<epoch>-<rand4>
#       5. polls the seam bin/lib/vendor/vercel-api.sh every POLL_S seconds, up
#          to WAIT_S seconds, for a deployment of that sha (any state).
#       The scratch branch is deleted exactly once (vp_cleanup), on every exit
#       after step 4: found, refused, Ctrl-C (rc 130) or SIGTERM (rc 143).
#       rc 0 found | 3 refused (no deployment, Vercel unreadable, no token,
#       empty row, a GitHub step failed) | 2 bad arguments or a knob out of range.
#   vp_cleanup
#       DELETE repos/<VP_SLUG>/git/refs/heads/<VP_BRANCH>, once. A failed
#       delete prints one WARN line with the exact command to run by hand and
#       does not change the exit code.
#   vp_vercel_texts <slug> <sha>
#       Each Vercel commit status `description` and each Vercel check-run
#       `output.title` / `output.summary` on <sha>, verbatim, one
#       `vercel says: ` line each. Vercel = a status context or a check-run app
#       slug or name that holds `vercel` (any case).
#
# Knobs (catalog/lanes.d/_lib.vercel-preflight.json, read through
# lib_env_apply vercel-preflight in a subshell; the code fallbacks
# equal the registry defaults):
#   VERCEL_PREFLIGHT_WAIT_S  default 300 (the ticket's 5 min), 1..1800
#   VERCEL_PREFLIGHT_POLL_S  default 15, 1..120
#   VERCEL_PREFLIGHT_SINCE_SKEW_S  default 60, 0..3600 (the since= lookback
#     before the push, for clock skew)
# and VERCEL_API_TIMEOUT_S (default 20, 1..120) and VERCEL_API_LIST_LIMIT
# (default 20, 1..100) (catalog/lanes.d/_lib.vendor-vercel-api.json). A value out of range is refused (rc 2), never clamped.
_VP_LIB="${BASH_SOURCE[0]%/*}"
# shellcheck source=bin/lib/gh-rest.sh
command -v gh_rest >/dev/null 2>&1 || . "$_VP_LIB/gh-rest.sh" || return 1
# shellcheck source=bin/lib/git-identity.sh
command -v gi_resolve >/dev/null 2>&1 || . "$_VP_LIB/git-identity.sh" || return 1
# shellcheck source=bin/lib/vendor/vercel-api.sh
. "$_VP_LIB/vendor/vercel-api.sh" || return 1

VP_SLUG="" VP_BRANCH="" VP_CLEANED=1

vp_target() {
  local p="${1:-}" flag="${2:-}" conf="${3:-}" row
  if [ -n "$flag" ]; then
    [[ "$flag" =~ ^(team_[A-Za-z0-9]+)/(prj_[A-Za-z0-9]+)$ ]] || return 2
    printf '%s %s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
    return 0
  fi
  [ -n "$p" ] && [ -r "$conf" ] || return 1
  row=$(awk -v p="$p" '$1 == p { print $2, $3; exit }' "$conf" 2>/dev/null) || return 1
  [[ "$row" =~ ^team_[A-Za-z0-9]+\ prj_[A-Za-z0-9]+$ ]] || return 1
  printf '%s\n' "$row"
}

# _vp_knob <name> <value> <min> <max> [unit] — rc 0 when <value> is an integer in range.
_vp_knob() {
  { [[ "$2" =~ ^[0-9]{1,5}$ ]] && [ "$2" -ge "$3" ] && [ "$2" -le "$4" ]; } && return 0
  echo "vercel preflight: $1 '$2' is not $3..$4 ${5:-seconds}; nothing was written"
  return 1
}

# _vp_gh <out-file> <method> <path> [args...] — gh_rest into a file, so the
# status stays in this shell. Fresh reads only (no ETag replay).
_vp_gh() {
  local f="$1" rc=0; shift
  GH_ETAG=0 gh_rest "$@" > "$f" || rc=$?
  return "$rc"
}

vp_cleanup() {
  local t rc=0
  [ "$VP_CLEANED" = 1 ] && return 0
  VP_CLEANED=1
  [ -n "$VP_SLUG" ] && [ -n "$VP_BRANCH" ] || return 0
  t=$(mktemp "${TMPDIR:-/tmp}/vp-del.XXXXXX") || t=/dev/null
  _vp_gh "$t" DELETE "repos/$VP_SLUG/git/refs/heads/$VP_BRANCH" || rc=$?
  [ "$t" = /dev/null ] || rm -f "$t"
  if [ "$rc" = 0 ]; then
    echo "vercel preflight: deleted scratch branch $VP_BRANCH"
  else
    echo "WARN: could not delete scratch branch $VP_BRANCH (HTTP ${GH_REST_STATUS:-000}); delete the ref refs/heads/$VP_BRANCH of $VP_SLUG by hand"
  fi
  return 0
}

vp_vercel_texts() {
  local slug="${1:-}" sha="${2:-}" t n=0 lines
  t=$(mktemp "${TMPDIR:-/tmp}/vp-texts.XXXXXX") || return 0
  if _vp_gh "$t" GET "repos/$slug/commits/$sha/statuses"; then
    lines=$(jq -r '.[]? | select((.context // "") | ascii_downcase | contains("vercel"))
                   | (.description // empty) | select(. != "")' "$t" 2>/dev/null) || lines=""
    [ -n "$lines" ] && { printf '%s\n' "$lines" | sed 's/^/vercel says: /'; n=1; }
  fi
  if _vp_gh "$t" GET "repos/$slug/commits/$sha/check-runs"; then
    lines=$(jq -r '.check_runs[]?
                   | select(((.app.slug // "") + " " + (.name // "")) | ascii_downcase | contains("vercel"))
                   | (.output.title // empty), (.output.summary // empty) | select(. != "")' "$t" 2>/dev/null) || lines=""
    [ -n "$lines" ] && { printf '%s\n' "$lines" | sed 's/^/vercel says: /'; n=1; }
  fi
  rm -f "$t"
  [ "$n" = 1 ] || echo "vercel says: (no status on the commit) — see https://vercel.com/kb/guide/why-aren-t-commits-triggering-deployments-on-vercel"
  return 0
}

vp_run() {
  local slug="${1:-}" base="${2:-}" team="${3:-}" pid="${4:-}"
  # The two seam knobs are locals seeded from the caller's env (a bare
  # `local` would hide an env value from the knob read below).
  local VERCEL_API_TIMEOUT_S="${VERCEL_API_TIMEOUT_S-}" VERCEL_API_LIST_LIMIT="${VERCEL_API_LIST_LIMIT-}"
  local knobs wait poll skew mode vbase t parent tree sha body ans verdict
  local n=0 slept=0 start code="000" uid st since saw_read=0 old_traps rc=3 root
  local none="nothing was written"
  { [[ "$slug" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] && [ -n "$base" ] \
    && [[ "$team" =~ ^team_[A-Za-z0-9]+$ ]] && [[ "$pid" =~ ^prj_[A-Za-z0-9]+$ ]]; } \
    || { echo "vercel preflight: vp_run takes <owner/repo> <base> <team_...> <prj_...>"; return 2; }
  # The knobs: rows lib.vercel-preflight.vercel_preflight_wait_s, ...poll_s,
  # ...since_skew_s and lib.vendor-vercel-api.vercel_api_timeout_s,
  # ...list_limit, then env, then the fallbacks 300 / 15 / 60 / 20 / 20,
  # which equal the registry defaults.
  root="$(cd "$_VP_LIB/../.." && pwd)"
  knobs=$(set +eu; export HARNESS="${HARNESS:-$root}"
          . "$root/bin/lib/lane-gate.sh" >/dev/null 2>&1 \
            && { lib_env_apply vercel-preflight; lib_env_apply vendor-vercel-api; } >/dev/null 2>&1
          printf '%s %s %s %s %s' "${VERCEL_PREFLIGHT_WAIT_S:-300}" \
            "${VERCEL_PREFLIGHT_POLL_S:-15}" "${VERCEL_PREFLIGHT_SINCE_SKEW_S:-60}" \
            "${VERCEL_API_TIMEOUT_S:-20}" "${VERCEL_API_LIST_LIMIT:-20}") || knobs=""
  read -r wait poll skew VERCEL_API_TIMEOUT_S VERCEL_API_LIST_LIMIT <<<"$knobs" || :
  wait="${wait:-300}" poll="${poll:-15}" skew="${skew:-60}"
  VERCEL_API_TIMEOUT_S="${VERCEL_API_TIMEOUT_S:-20}" VERCEL_API_LIST_LIMIT="${VERCEL_API_LIST_LIMIT:-20}"
  _vp_knob VERCEL_PREFLIGHT_WAIT_S "$wait" 1 1800 || return 2
  _vp_knob VERCEL_PREFLIGHT_POLL_S "$poll" 1 120 || return 2
  _vp_knob VERCEL_PREFLIGHT_SINCE_SKEW_S "$skew" 0 3600 || return 2
  _vp_knob VERCEL_API_TIMEOUT_S "$VERCEL_API_TIMEOUT_S" 1 120 || return 2
  _vp_knob VERCEL_API_LIST_LIMIT "$VERCEL_API_LIST_LIMIT" 1 100 deployments || return 2

  # Every check that needs no write comes before the first write.
  gi_resolve
  if [ -z "${GI_EMAIL:-}" ] || [ -z "${GI_NAME:-}" ]; then
    echo "REFUSED: the commit identity row is empty (HARNESS_GIT_NAME / HARNESS_GIT_EMAIL); $none"
    return 3
  fi
  mode=$(vendor_mode) || { echo "REFUSED: bad vendor fake switch; $none"; return 2; }
  if [ "$mode" = real ]; then
    vercel_api_token || { echo "REFUSED: no Vercel token: set VERCEL_TOKEN or log in with the Vercel CLI; $none"; return 3; }
    vbase=$(_vp_endpoint) \
      || { echo "REFUSED: no Vercel endpoint (endpoint_url vercel: set ENDPOINT_VERCEL or render catalog/lanes.json); $none"; return 3; }
  else
    vbase="fake://vercel"
  fi

  t=$(mktemp "${TMPDIR:-/tmp}/vp-run.XXXXXX") || { echo "REFUSED: cannot make a temp file; $none"; return 3; }
  if ! _vp_gh "$t" GET "repos/$slug/git/ref/heads/$base" \
     || ! parent=$(jq -er '.object.sha' "$t" 2>/dev/null); then
    echo "REFUSED: could not read $slug $base (HTTP ${GH_REST_STATUS:-000}); $none"; rm -f "$t"; return 3
  fi
  if ! _vp_gh "$t" GET "repos/$slug/git/commits/$parent" \
     || ! tree=$(jq -er '.tree.sha' "$t" 2>/dev/null); then
    echo "REFUSED: could not read commit ${parent:0:8} of $slug (HTTP ${GH_REST_STATUS:-000}); $none"; rm -f "$t"; return 3
  fi
  body=$(jq -n --arg t "$tree" --arg p "$parent" --arg n "$GI_NAME" --arg e "$GI_EMAIL" \
    '{message: "harness: vercel preflight (BH-9211)", tree: $t, parents: [$p],
      author: {name: $n, email: $e}, committer: {name: $n, email: $e}}')
  printf '%s\n' "$body" > "$t.in"
  if ! _vp_gh "$t" POST "repos/$slug/git/commits" --input "$t.in" \
     || ! sha=$(jq -er '.sha' "$t" 2>/dev/null); then
    echo "REFUSED: could not create the preflight commit on $slug (HTTP ${GH_REST_STATUS:-000}); $none"; rm -f "$t" "$t.in"; return 3
  fi
  rm -f "$t.in"

  VP_SLUG="$slug" VP_BRANCH="harness-vercel-preflight-$(date -u +%s)-$(printf '%04x' $((RANDOM % 65536)))" VP_CLEANED=0
  old_traps=$(trap -p EXIT INT TERM)
  trap 'vp_cleanup' EXIT
  trap 'vp_cleanup; exit 130' INT
  trap 'vp_cleanup; exit 143' TERM
  if ! _vp_gh "$t" POST "repos/$slug/git/refs" -f "ref=refs/heads/$VP_BRANCH" -f "sha=$sha"; then
    echo "REFUSED: could not push the scratch branch $VP_BRANCH to $slug (HTTP ${GH_REST_STATUS:-000}); $none"
    rm -f "$t"; vp_cleanup; trap - EXIT INT TERM; eval "$old_traps"; return 3
  fi
  rm -f "$t"
  echo "vercel preflight: pushed empty commit ${sha:0:8} on $VP_BRANCH as $GI_NAME <$GI_EMAIL>; waiting up to $wait s for a Vercel deployment of $pid"

  start=$SECONDS
  since=$(( ($(date -u +%s) - skew) * 1000 ))
  while :; do
    n=$((n + 1))
    ans=$(vercel_api_deployments "$vbase" "$team" "$pid" "$since" 2>/dev/null) || :
    code="${ans##*$'\n'}"
    verdict=$(printf '%s\n' "$ans" | vercel_api_sha_verdict "$sha")
    [ "$verdict" = unread ] || saw_read=1
    echo "vercel preflight: poll $n at ${slept} s: ${verdict%% *}"
    case "$verdict" in found\ *) break ;; esac
    [ "$slept" -ge "$wait" ] || [ $((SECONDS - start)) -ge "$wait" ] && break
    sleep "$poll"
    slept=$((slept + poll))
  done

  case "$verdict" in
    found\ *)
      read -r _ uid st <<<"$verdict"
      echo "vercel preflight: deployment $uid ($st) for ${sha:0:8} on $pid"
      rc=0 ;;
    *)
      if [ "$saw_read" = 1 ]; then
        echo "REFUSED: Vercel made no deployment for $sha (author $GI_EMAIL) in $wait s"
        vp_vercel_texts "$slug" "$sha"
      else
        echo "REFUSED: could not read Vercel deployments for $pid (HTTP ${code:-000})"
      fi
      echo "$none"
      rc=3 ;;
  esac
  vp_cleanup
  trap - EXIT INT TERM
  eval "$old_traps"
  return "$rc"
}

# _vp_endpoint — `endpoint_url vercel` (bin/lib/endpoints.sh, the
# _lib.endpoint-vercel knob ENDPOINT_VERCEL), in a subshell so its lib stays out
# of the caller's shell.
_vp_endpoint() {
  ( . "$_VP_LIB/endpoints.sh" >/dev/null 2>&1 || exit 1; endpoint_url vercel 2>/dev/null )
}
