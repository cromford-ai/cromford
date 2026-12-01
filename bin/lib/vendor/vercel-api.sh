# shellcheck shell=bash
# bin/lib/vendor/vercel-api.sh — the Vercel REST seam (BH-10979, iron law
# BH-7563 rule 1). Sourced only: no output, no `set` change and no trap on
# source.
#
#   vercel_api_token
#       Sets VERCEL_API_TOKEN (never printed, never exported) from, in order:
#       the env VERCEL_TOKEN; else the file LOAD_PROJECT_VERCEL_AUTH (a test
#       seam: when set it is the ONLY file tried); else the Vercel CLI auth
#       files $HOME/.local/share/com.vercel.cli/auth.json,
#       "$HOME/Library/Application Support/com.vercel.cli/auth.json" and
#       $HOME/.vercel/auth.json (`.token`). rc 0 found, rc 1 none.
#   vercel_api_deployments <base> <team> <pid> <since_ms>
#       One GET <base>/v6/deployments?projectId=<pid>&teamId=<team>
#       &since=<since_ms>&limit=20 with the Bearer VERCEL_API_TOKEN. Prints the
#       body, then the HTTP code on the last line (000 = transport), the
#       ssw_vapi shape (bin/lib/served-sha-watch.sh). rc 0 on 2xx, 1 on any
#       other answer, 2 on bad arguments or a bad fake switch, 70 an unseeded
#       fake. The header rides curl's `-K -` config on stdin, so the token is
#       in no argv. Fake mode (HARNESS_VENDOR_FAKE=1): the answer is
#       `vendor_fake vercel-api deployments <pid>` from
#       tests/fixtures/vendor-fake/vercel-api.json plus `200`, and no call is
#       made. Real mode writes one `vendor_call_log vercel-api deployments`.
#   vercel_api_sha_verdict <sha>
#       Pure. Reads one vercel_api_deployments answer (body, then the code on
#       the last line) on stdin. Prints `found <uid> <state>` when a deployment
#       in the list has `meta.githubCommitSha` or `gitSource.sha` equal to
#       <sha> (a stored prefix counts at 8 chars or more; any state), `none`
#       when the list is readable and has no such row, `unread` when the code
#       is not 2xx, the body is not JSON or `.deployments` is not an array.
#
# Knobs (catalog/lanes.d/_lib.vendor-vercel-api.json):
#   VERCEL_API_TIMEOUT_S (row lib.vendor-vercel-api.vercel_api_timeout_s),
#     curl --max-time. A value that is not an integer in 1..120 is the
#     fallback 20 here.
#   VERCEL_API_LIST_LIMIT (row lib.vendor-vercel-api.vercel_api_list_limit),
#     limit= of the list read. A value that is not an integer in 1..100 is
#     the fallback 20 here.
# The caller (bin/lib/vercel-preflight.sh) refuses either out of range
# before it calls.
# Contract suite: tests/contract/vercel-api.bh-10979.contract-test.sh.
# shellcheck source=seam.sh
. "${BASH_SOURCE[0]%/*}/seam.sh" || return 1

vercel_api_token() {
  local f t
  local -a files
  VERCEL_API_TOKEN=""
  if [ -n "${VERCEL_TOKEN:-}" ]; then
    VERCEL_API_TOKEN="$VERCEL_TOKEN"
    return 0
  fi
  if [ -n "${LOAD_PROJECT_VERCEL_AUTH:-}" ]; then
    files=("$LOAD_PROJECT_VERCEL_AUTH")
  else
    files=("${HOME:-}/.local/share/com.vercel.cli/auth.json"
           "${HOME:-}/Library/Application Support/com.vercel.cli/auth.json"
           "${HOME:-}/.vercel/auth.json")
  fi
  for f in "${files[@]}"; do
    [ -r "$f" ] && [ -s "$f" ] || continue
    t=$(jq -r '.token // empty' "$f" 2>/dev/null) || t=""
    [ -n "$t" ] && { VERCEL_API_TOKEN="$t"; return 0; }
  done
  return 1
}

vercel_api_deployments() {
  local base="${1:-}" team="${2:-}" pid="${3:-}" since="${4:-}" mode out code body="" tmo lim
  [ -n "$base" ] && [[ "$team" =~ ^team_[A-Za-z0-9]+$ ]] && [[ "$pid" =~ ^prj_[A-Za-z0-9]+$ ]] \
    && [[ "$since" =~ ^[0-9]{1,16}$ ]] \
    || { echo "vercel-api: deployments takes <base> <team_...> <prj_...> <since_ms>" >&2; printf '\n000\n'; return 2; }
  mode=$(vendor_mode) || { printf '\n000\n'; return 2; }
  if [ "$mode" = fake ]; then
    body=$(vendor_fake vercel-api deployments "$pid") || return 70
    printf '%s\n200\n' "$body"
    return 0
  fi
  [ -n "${VERCEL_API_TOKEN:-}" ] || { echo "vercel-api: no token (call vercel_api_token first)" >&2; printf '\n000\n'; return 1; }
  vendor_call_log vercel-api deployments
  tmo="${VERCEL_API_TIMEOUT_S:-20}"
  { [[ "$tmo" =~ ^[0-9]{1,3}$ ]] && [ "$tmo" -ge 1 ] && [ "$tmo" -le 120 ]; } || tmo=20
  lim="${VERCEL_API_LIST_LIMIT:-20}"
  { [[ "$lim" =~ ^[0-9]{1,3}$ ]] && [ "$lim" -ge 1 ] && [ "$lim" -le 100 ]; } || lim=20
  out=$(printf 'header = "Authorization: Bearer %s"\n' "$VERCEL_API_TOKEN" \
    | curl -sS -K - --max-time "$tmo" -w '\n%{http_code}' \
        "$base/v6/deployments?projectId=$pid&teamId=$team&since=$since&limit=$lim" 2>/dev/null)
  code="${out##*$'\n'}"
  case "$out" in *$'\n'*) body="${out%$'\n'*}" ;; esac
  case "$code" in [0-9][0-9][0-9]) ;; *) code=000 ;; esac
  printf '%s\n%s\n' "${body//"$VERCEL_API_TOKEN"/<token>}" "$code"
  case "$code" in 2??) return 0 ;; *) return 1 ;; esac
}

vercel_api_sha_verdict() {
  local sha="${1:-}" in code body v
  sha=$(printf '%s' "$sha" | tr '[:upper:]' '[:lower:]')
  in=$(cat)
  code="${in##*$'\n'}"
  body=""
  case "$in" in *$'\n'*) body="${in%$'\n'*}" ;; esac
  [[ "$sha" =~ ^[0-9a-f]{8,40}$ ]] || { echo unread; return 0; }
  case "$code" in 2[0-9][0-9]) ;; *) echo unread; return 0 ;; esac
  v=$(jq -er --arg h "$sha" '
    if (.deployments | type) != "array" then error("no list") else . end
    | [ .deployments[]
        | . as $d
        | [ ($d.meta.githubCommitSha? // ""), ($d.gitSource.sha? // "") ]
        | map(select(type == "string") | ascii_downcase
              | select(length >= 8 and (. as $s | ($h | startswith($s)) or ($s | startswith($h)))))
        | select(length > 0)
        | "found \($d.uid // $d.id // "-") \($d.state // $d.readyState // "-")" ]
    | if length > 0 then .[0] else "none" end' <<<"$body" 2>/dev/null) || v=unread
  printf '%s\n' "${v:-unread}"
}
