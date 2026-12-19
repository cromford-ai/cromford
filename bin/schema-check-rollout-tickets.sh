#!/bin/bash
# gh-identity: app-token
# bin/schema-check-rollout-tickets.sh — file one "Add the schema check to CI"
# ticket per project repo, project-3 first (BH-11781, the rollout of BH-9928).
# Operator-run, no cron line. Idempotent: a second run files nothing new.
# OPERATOR-TOOL: an operator, by hand, files the schema-check rollout ticket for each project repo (project-3 first)
#
# usage: schema-check-rollout-tickets.sh [--dry-run] <project>|--all
#
# THE ROWS are catalog/schema-check-rollout.d/<project>.json: project, order
# (1 = first), after (optional: a project whose rollout must be on its default
# branch first), acceptance (optional array of checklist lines), note
# (optional). --all walks them by order, then by file name. Per row:
#   1 .schema-check/config.json on the repo's default branch, over REST.
#     200 = ALREADY_DONE (nothing filed); 404 = go on; any other = UNREADABLE.
#   2 a row with `after`: the same path on that project's default branch.
#     200 = go on; 404 = WAITING <after> (nothing filed, no alert); any other
#     = UNREADABLE. A failed read is never WAITING and never a go.
#   3 the sha of the last commit of bin/schema-check in this checkout. None =
#     FAILED, nothing filed.
#   4 tracker_search "Add the schema check to CI" on the project's tracker. A
#     row whose title is that text exactly (case-blind, open or closed) = SKIP
#     <url>. A longer title is not a match. A failed search = UNREADABLE.
#   5 tracker_create with the body rendered from
#     catalog/schema-check-rollout.d/ticket-body.md ({{PROJECT}} {{SHA}}
#     {{ACCEPTANCE}} {{NOTE}}). The body goes to a client board. A body with
#     an HTML comment marker is FAILED and nothing is filed. No label: a
#     person starts each build.
# --dry-run sets TRK_DRY=1: the reads run, the create prints DRYRUN and sends
# nothing.
#
# One line per project: `<project> FILED <url>`, `SKIP <url>`, `ALREADY_DONE`,
# `WAITING <after>`, `DRYRUN <title>`, `UNREADABLE <why>`, `FAILED <why>`.
# FILED comes only from the URL tracker_create returned. rc 0 every project
# filed, skipped, done, waiting or dry; rc 1 any UNREADABLE or FAILED (one
# ALERTS line each); rc 2 usage or a bad row.
set -uo pipefail

SELF=$(cd "$(dirname "$0")/.." && pwd)
export HARNESS="${HARNESS:-/root/harness}"
ROWS="$SELF/catalog/schema-check-rollout.d"
TPL="$ROWS/ticket-body.md"
TITLE="Add the schema check to CI"
CONFIG_PATH=".schema-check/config.json"

usage() { sed -n 's/^# usage: //p' "$0" >&2; exit 2; }
alert() { "$SELF/bin/alert-line.sh" --project "$1" "schema-check-rollout-tickets: $1: $2" >/dev/null 2>&1 || true; }

DRY=0 TARGET=""
for a in "$@"; do
  case "$a" in
    --dry-run) DRY=1 ;;
    --all) [ -z "$TARGET" ] || usage; TARGET=--all ;;
    -*|"") usage ;;
    *) [ -z "$TARGET" ] || usage; TARGET="$a" ;;
  esac
done
[ -n "$TARGET" ] || usage
[ -r "$TPL" ] || { echo "schema-check-rollout-tickets: $TPL is not readable" >&2; exit 2; }

FILES=()
if [ "$TARGET" = --all ]; then
  for f in "$ROWS"/*.json; do [ -f "$f" ] && FILES+=("$f"); done
else
  [ -f "$ROWS/$TARGET.json" ] || { echo "schema-check-rollout-tickets: no row for $TARGET in catalog/schema-check-rollout.d/" >&2; exit 2; }
  FILES=("$ROWS/$TARGET.json")
fi
[ "${#FILES[@]}" -gt 0 ] || { echo "schema-check-rollout-tickets: no rows in catalog/schema-check-rollout.d/" >&2; exit 2; }
for f in "${FILES[@]}"; do
  jq -e '(.project | type == "string" and length > 0) and (.order | type == "number")
         and ((.after // "") | type == "string") and ((.note // "") | type == "string")
         and ((.acceptance // []) | type == "array" and all(.[]; type == "string"))' "$f" >/dev/null 2>&1 \
    || { echo "schema-check-rollout-tickets: $f is not a row (project, order, after, acceptance, note)" >&2; exit 2; }
done
# By order, then by file name (the glob is already in file-name order).
SORTED=()
while IFS=$'\t' read -r _ f; do SORTED+=("$f"); done < <(
  i=0; for f in "${FILES[@]}"; do printf '%s\t%06d\t%s\n' "$(jq -r .order "$f")" "$i" "$f"; i=$((i+1)); done \
    | sort -t $'\t' -k1,1n -k2,2n | cut -f2-)
FILES=("${SORTED[@]}")

. "$SELF/bin/lib/gh-rest.sh" || { echo "schema-check-rollout-tickets: cannot load bin/lib/gh-rest.sh" >&2; exit 2; }
. "$SELF/bin/lib/tracker.sh" || { echo "schema-check-rollout-tickets: cannot load bin/lib/tracker.sh" >&2; exit 2; }
# The harness repo name in the sha line below: HARNESS_REPO from the deployment
# defaults home, never a literal (BH-11432).
# shellcheck source=bin/lib/deployment.sh
. "${HARNESS_DEPLOYMENT_FILE-$SELF/bin/lib/deployment.sh}" || { echo "schema-check-rollout-tickets: cannot load bin/lib/deployment.sh" >&2; exit 2; }
# The App token where this box mints one; the caller's own credential if not.
[ -r "$SELF/bin/lib/gh-app-auth.sh" ] && . "$SELF/bin/lib/gh-app-auth.sh"
[ "$DRY" = 1 ] && export TRK_DRY=1

S=$(mktemp -d "${TMPDIR:-/tmp}/schema-check-rollout-tickets.XXXXXX") || { echo "schema-check-rollout-tickets: mktemp failed" >&2; exit 2; }
trap 'rm -rf "$S"' EXIT

# config_state <project> — PRESENT, ABSENT or "UNREADABLE <why>" for
# .schema-check/config.json on the project's default branch.
config_state() {
  local p="$1" slug rc=0 br
  slug=$("$SELF/bin/fleet-conf.sh" "$p" repo 2>/dev/null) || slug=""
  [ -n "$slug" ] || { echo "UNREADABLE no repo for $p in fleet.conf"; return 0; }
  command -v gh_auth_for >/dev/null 2>&1 && { gh_auth_for "$slug" || true; }
  GH_REASON=backstop gh_rest GET "repos/$slug" > "$S/repo.json" || rc=$?
  if [ "$rc" != 0 ]; then
    command -v gh_auth_reset >/dev/null 2>&1 && gh_auth_reset
    echo "UNREADABLE $slug repo read HTTP $GH_REST_STATUS${GH_REST_REASON:+ ($GH_REST_REASON)}"; return 0
  fi
  br=$(jq -er '.default_branch | select(type == "string" and length > 0)' "$S/repo.json" 2>/dev/null) \
    || { command -v gh_auth_reset >/dev/null 2>&1 && gh_auth_reset; echo "UNREADABLE no default branch for $slug"; return 0; }
  rc=0
  GH_REASON=backstop gh_rest GET "repos/$slug/contents/$CONFIG_PATH?ref=$br" > "$S/config.json" || rc=$?
  command -v gh_auth_reset >/dev/null 2>&1 && gh_auth_reset
  case "$rc" in
    0) echo PRESENT ;;
    44) echo ABSENT ;;
    *) echo "UNREADABLE $slug $CONFIG_PATH read HTTP $GH_REST_STATUS${GH_REST_REASON:+ ($GH_REST_REASON)}" ;;
  esac
}

# file_one <row.json> — prints the project's line; rc 0 good, 1 not.
file_one() {
  local row="$1" p after note acc sha st rc=0 url body
  p=$(jq -r .project "$row"); after=$(jq -r '.after // ""' "$row"); note=$(jq -r '.note // ""' "$row")
  acc=$(jq -r '(.acceptance // [])[] | "- [ ] " + .' "$row")

  # 1. the project's own rollout. The status line is read through a file so
  # GH_REST_* stay in this shell.
  config_state "$p" > "$S/st"; st=$(cat "$S/st")
  case "$st" in
    ABSENT) ;;
    PRESENT) echo "$p ALREADY_DONE $CONFIG_PATH is on the default branch"; return 0 ;;
    *) echo "$p $st"; alert "$p" "${st#UNREADABLE }; no schema-check ticket filed"; return 1 ;;
  esac

  # 2. the order gate.
  if [ -n "$after" ]; then
    config_state "$after" > "$S/st"; st=$(cat "$S/st")
    case "$st" in
      PRESENT) ;;
      ABSENT) echo "$p WAITING $after"; return 0 ;;
      *) echo "$p UNREADABLE $after: ${st#UNREADABLE }"; alert "$p" "$after: ${st#UNREADABLE }; no schema-check ticket filed"; return 1 ;;
    esac
  fi

  # 3. the cromford sha the copy names.
  sha=$(git -C "$SELF" log -1 --format=%H -- bin/schema-check 2>/dev/null)
  if ! [[ "$sha" =~ ^[0-9a-f]{40}$ ]]; then
    echo "$p FAILED no ${HARNESS_REPO##*/} sha for bin/schema-check"; alert "$p" "no ${HARNESS_REPO##*/} sha for bin/schema-check; no schema-check ticket filed"; return 1
  fi

  # 4. one ticket ever: search the tracker by title, then compare exactly.
  if ! tracker_context "$p" schema-check-rollout-tickets 2>/dev/null; then
    if ! { [ "$DRY" = 1 ] && [ "${TRK_CTX_MISSING:-}" = token ]; }; then
      echo "$p UNREADABLE no tracker context ($TRK_CTX_MISSING)"; alert "$p" "no tracker context ($TRK_CTX_MISSING); no schema-check ticket filed"; return 1
    fi
  fi
  rc=0
  tracker_search "$TITLE" > "$S/search.json" 2>"$S/search.err" || rc=$?
  if [ "$rc" != 0 ]; then
    echo "$p UNREADABLE tracker search rc $rc"; alert "$p" "tracker search rc $rc; no schema-check ticket filed"; return 1
  fi
  url=$(jq -r --arg t "$TITLE" '[.[] | select((.title | ascii_downcase) == ($t | ascii_downcase))][0] | .url // .key // .id // empty' "$S/search.json" 2>/dev/null)
  [ -z "$url" ] || { echo "$p SKIP $url"; return 0; }

  # 5. file it.
  body=$(cat "$TPL")
  body="${body//"{{PROJECT}}"/$p}"; body="${body//"{{SHA}}"/$sha}"
  body="${body//"{{ACCEPTANCE}}"/$acc}"; body="${body//"{{NOTE}}"/$note}"
  printf '%s\n' "$TITLE" > "$S/title"
  printf '%s\n' "$body" | cat -s > "$S/body.md"
  if grep -qF '<!--' "$S/body.md"; then
    echo "$p FAILED body holds an HTML comment marker"
    alert "$p" "the ticket body holds an HTML comment marker; no schema-check ticket filed"
    return 1
  fi
  rc=0
  tracker_create "$S/title" "$S/body.md" > "$S/created.json" 2>"$S/create.err" || rc=$?
  if [ "$DRY" = 1 ]; then
    [ "$rc" = 0 ] || { echo "$p FAILED dry run create rc $rc"; return 1; }
    echo "$p DRYRUN $TITLE"
    return 0
  fi
  if [ "$rc" != 0 ]; then
    echo "$p FAILED tracker create rc $rc: $(head -n 1 "$S/create.err")"
    alert "$p" "tracker create rc $rc for '$TITLE'; search the tracker before a re-run"
    return 1
  fi
  url=$(jq -r '.url // empty' "$S/created.json" 2>/dev/null)
  if [ -z "$url" ]; then
    echo "$p FAILED the create returned no URL"; alert "$p" "the create for '$TITLE' returned no URL; the ticket may exist"; return 1
  fi
  echo "$p FILED $url"
  return 0
}

RC=0
for f in "${FILES[@]}"; do
  file_one "$f" </dev/null || RC=1
done
exit "$RC"
