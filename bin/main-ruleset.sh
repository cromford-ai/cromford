#!/bin/bash
# bin/main-ruleset.sh plan|apply|check [--repo <owner/repo>] — BH-11957 (F37,
# F101): the GitHub ruleset that lets nothing onto main without a
# `merge-verdict` status written by our App.
#
# WHY. .mergify.yml accepts any status NAMED lead-verdict or harness-verdict,
# whoever wrote it, so a builder token could post one on its own PR. A ruleset
# pins the status to one App (integration_id), and GitHub enforces it for every
# merge, Mergify's included. bin/lib/verdict-status.sh (vs_publish) is the one
# writer of merge-verdict.
#
#   plan    prints the ruleset `apply` would create or update. Writes nothing.
#   apply   a person with repo admin runs it once, on a box that holds the
#           App's key (the hub), with GH_TOKEN set to their own token. It
#           refuses while no open PR with the merge-queue label carries a
#           merge-verdict from the App: no PR could merge then. It creates the
#           ruleset, or updates the one with the same name, then runs check.
#   check   rc 0  an active ruleset on refs/heads/main requires merge-verdict
#                 from the App, and has no bypass actor
#           rc 1  no such ruleset, or it is inactive, unpinned or bypassed
#           rc 75 unreadable. GitHub sends bypass_actors only to a credential
#                 with write access to the ruleset, so an App token or a plain
#                 PAT reads 75 on a good ruleset, never 0.
#
# Every verb prints one `main-ruleset: ...` line. rc 2 is usage. The ruleset
# body is config/github/main-ruleset.json; its integration_id is null and is
# filled from GitHub: GET /app names the App that writes statuses here
# (vs_app_name), and GET /apps/<slug> gives its id. It is never a literal.
# The caller's own gh auth is used for every call: `apply` needs a repo admin,
# and no App of ours is one.
# gh-rest: no-graphql
set -uo pipefail
SELF_DIR="$(cd "$(dirname "$0")" && pwd)"
HARNESS="${HARNESS:-$(cd "$SELF_DIR/.." && pwd)}"   # vs_app_name finds bin/gh-token.sh by it
CONF="$SELF_DIR/../config/github/main-ruleset.json"
# shellcheck source=bin/lib/gh-rest.sh
. "$SELF_DIR/lib/gh-rest.sh" || exit 75
# shellcheck source=bin/lib/verdict-status.sh
. "$SELF_DIR/lib/verdict-status.sh" || exit 75
# shellcheck source=bin/lib/deployment.sh
. "${HARNESS_DEPLOYMENT_FILE-$SELF_DIR/lib/deployment.sh}" || exit 75  # BH-4080: HARNESS_REPO

usage() { echo "usage: main-ruleset.sh plan|apply|check [--repo <owner/repo>]" >&2; exit 2; }
mr_say() { echo "main-ruleset: $*"; }
unreadable() { mr_say "unreadable — $* (HTTP ${GH_REST_STATUS:-000}${GH_REST_MESSAGE:+, $GH_REST_MESSAGE})"; }

VERB="${1:-}"; [ $# -gt 0 ] && shift
SLUG="$HARNESS_REPO"
while [ $# -gt 0 ]; do
  case "$1" in --repo) SLUG="${2:-}"; shift 2 || usage ;; *) usage ;; esac
done
case "$VERB" in plan|apply|check) ;; *) usage ;; esac
[[ $SLUG =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || usage
command -v jq >/dev/null 2>&1 || { mr_say "unreadable — jq is missing"; exit 75; }
W=$(mktemp -d "${TMPDIR:-/tmp}/main-ruleset.XXXXXX") || exit 75
trap 'rm -rf "${W:?}"' EXIT
CTX=$(vs_merge_context)
APP="" APPID=""

# mr_app — sets APP and APPID; rc 75 when GitHub did not name this App and
#   its id.
mr_app() {
  APP=$(vs_app_name) && [ -n "$APP" ] || { APP=""; return 75; }
  GH_REASON=backstop gh_rest GET "apps/$APP" > "$W/app" || return 75
  APPID=$(jq -er --arg s "$APP" 'select(.slug == $s) | .id | select(type == "number")' "$W/app" 2>/dev/null) || { APPID=""; return 75; }
}

# mr_pages <path with a query> <out> — every page of a list as one array.
#   rc 75 on a failed page, a body that is not a list, or no end at page 30.
mr_pages() {
  local n=1 c
  : > "$2.all"
  while [ "$n" -le 30 ]; do
    GH_REASON=backstop gh_rest GET "$1&per_page=100&page=$n" > "$W/page" || return 75
    c=$(jq -er 'if type == "array" then length else error("not a list") end' "$W/page" 2>/dev/null) || return 75
    cat "$W/page" >> "$2.all"
    if [ "$c" -lt 100 ]; then jq -cs 'add' "$2.all" > "$2"; return $?; fi
    n=$((n + 1))
  done
  return 75
}
mr_list() { mr_pages "repos/$SLUG/rulesets?includes_parents=true" "$W/list"; }

# mr_judge <ruleset.json> — `ok`, `none` (asks for no merge-verdict),
#   `no <why>` or `unread <why>`.
mr_judge() {
  jq -r --arg c "$CTX" --arg i "$APPID" '
    [.rules[]? | select(.type == "required_status_checks") | .parameters.required_status_checks[]? | select(.context == $c)] as $r
    | (.conditions.ref_name // {}) as $ref
    | if (.id == null) or ((.rules | type) != "array") then "unread the ruleset answer has no rules"
      elif ($r | length) == 0 then "none"
      elif .enforcement != "active" then "no it is \(.enforcement // "not active"), not active"
      elif .target != "branch" or ((($ref.include // []) | any(. == "refs/heads/main" or . == "~ALL")) | not)
           or (($ref.exclude // []) | length) > 0 then "no it does not cover refs/heads/main"
      elif all($r[]; .integration_id == null) then "no \($c) is not pinned to an App"
      elif (.bypass_actors | type) == "array" and (.bypass_actors | length) > 0 then "no it has \(.bypass_actors | length) bypass actor(s)"
      elif $i == "" then "unread the id of the App that writes statuses is not known"
      elif all($r[]; (.integration_id | tostring) != $i) then "no \($c) is not pinned to App \($i)"
      elif (.bypass_actors | type) != "array" then "unread the bypass actors are not visible to this credential"
      else "ok" end' "$1" 2>/dev/null || echo "unread the ruleset answer is not JSON"
}

mr_check() {
  local id v no="" un=""
  mr_list || { unreadable "the rulesets of $SLUG"; return 75; }
  mr_app || true
  while read -r id; do
    [ -n "$id" ] || continue
    if GH_REASON=backstop gh_rest GET "repos/$SLUG/rulesets/$id" > "$W/one"; then v=$(mr_judge "$W/one"); else v="unread ruleset #$id was not read"; fi
    case "$v" in
      ok) mr_say "enforced — ruleset #$id on refs/heads/main requires $CTX from $APP ($APPID), with no bypass actor"; return 0 ;;
      none) ;;
      no\ *) no="ruleset #$id: ${v#no }" ;;
      *) un="ruleset #$id: ${v#unread }" ;;
    esac
  done < <(jq -r '.[] | select(.target == "branch") | .id' "$W/list")
  [ -z "$un" ] || { unreadable "$un"; return 75; }
  mr_say "NOT enforced — ${no:-no active ruleset on $SLUG requires $CTX}"
  return 1
}

# mr_want — the body to send into $W/want, and the id of the ruleset with the
#   same name into CUR (empty = none).
mr_want() {
  mr_app || { unreadable "the App that writes statuses here (bin/gh-token.sh --app-slug, then GET /apps/<slug>)"; return 75; }
  mr_list || { unreadable "the rulesets of $SLUG"; return 75; }
  jq --arg c "$CTX" --argjson i "$APPID" '
    (.rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks[] | select(.context == $c) | .integration_id) = $i' \
    "$CONF" > "$W/want" && [ -s "$W/want" ] || { mr_say "config/github/main-ruleset.json is not usable"; return 1; }
  CUR=$(jq -r --slurpfile w "$W/want" '[.[] | select(.name == $w[0].name and (.source_type // "Repository") == "Repository") | .id][0] // empty' "$W/list")
}

# mr_queued_carries — rc 0 when an open PR with the merge-queue label has a
#   merge-verdict from the App on its head, rc 1 when none has, rc 75 when a
#   read failed and none was found.
mr_queued_carries() {
  local h un=0
  mr_pages "repos/$SLUG/pulls?state=open&base=main" "$W/prs" || return 75
  while read -r h; do
    [ -n "$h" ] || continue
    GH_REASON=backstop gh_rest GET "repos/$SLUG/commits/$h/statuses?per_page=100" > "$W/st" || { un=1; continue; }
    case "$(jq -r --arg c "$CTX" --arg a "${APP}[bot]" 'if type == "array" then any(.[]; .context == $c and .creator.login == $a) else "x" end' "$W/st" 2>/dev/null)" in
      true) return 0 ;; false) ;; *) un=1 ;;
    esac
  done < <(jq -r '.[] | select(any(.labels[]?; .name == "merge-queue")) | .head.sha // empty' "$W/prs")
  [ "$un" = 0 ] || return 75
  return 1
}

CUR=""
case "$VERB" in
  check) mr_check || exit $?; exit 0 ;;
  plan)
    mr_want || exit $?
    mr_say "would $([ -n "$CUR" ] && echo "update ruleset #$CUR" || echo "create a ruleset") on $SLUG: $CTX from $APP ($APPID)"
    cat "$W/want" ;;
  apply)
    mr_want || exit $?
    mr_queued_carries; rc=$?
    case "$rc" in
      0) ;;
      1) mr_say "refused — no open PR in the merge queue carries a $CTX status from $APP, so no PR could merge. Nothing was written."; exit 1 ;;
      *) unreadable "the statuses of the queued heads. Nothing was written"; exit 75 ;;
    esac
    if [ -n "$CUR" ]; then gh_rest PUT "repos/$SLUG/rulesets/$CUR" --input "$W/want" > "$W/out"; rc=$?
    else gh_rest POST "repos/$SLUG/rulesets" --input "$W/want" > "$W/out"; rc=$?; fi
    [ "$rc" = 0 ] || { mr_say "NOT written — HTTP ${GH_REST_STATUS:-000}${GH_REST_MESSAGE:+, $GH_REST_MESSAGE}"; exit 1; }
    mr_check || exit $?; exit 0 ;;
esac
