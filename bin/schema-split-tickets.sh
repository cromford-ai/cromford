#!/bin/bash
# gh-identity: app-token
# bin/schema-split-tickets.sh — file one "Split or generate <path>" ticket per
# project whose schema is one hot file (BH-11260, slice C3 of BH-9925 scope 6).
# Operator-run, no cron line. Idempotent: a second run files nothing.
# OPERATOR-TOOL: an operator, by hand, to file the schema-split tickets for a project
#
# usage: schema-split-tickets.sh [--dry-run] <project>|--all
#
# THE ROWS are catalog/schema-split-tickets.d/<project>.json: project, path,
# models, note. --all walks them in file-name order. Per row:
#   1 the schema path on the repo's default branch, over REST. HTTP 404 =
#     ALREADY_SPLIT (nothing filed); any other failure = UNREADABLE.
#   2 tracker_search "Split or generate <path>" on the project's tracker
#     (bin/lib/tracker.sh). A row whose title is that text exactly (case-blind,
#     open or closed) = SKIP <url>. A longer title that holds it is not a
#     match. A search that fails = UNREADABLE, nothing filed.
#   3 tracker_create with that title and the body rendered from
#     catalog/schema-split-tickets.d/ticket-body.md ({{PATH}} {{MODELS}}
#     {{NOTE}} {{PROJECT}}). The body goes to a client board, so it is not a
#     lane prompt and holds no lane block. A rendered body that holds an HTML
#     comment marker is FAILED and nothing is filed (a marked lane block must
#     never reach a client). --all reads only *.json, never ticket-body.md.
#     No label: the split merges in a quiet window, so a person starts it.
# --dry-run sets TRK_DRY=1: the reads run, the create prints DRYRUN and sends
# nothing.
#
# One line per project: `<project> FILED <url>`, `SKIP <url>`, `ALREADY_SPLIT`,
# `DRYRUN <title>`, `UNREADABLE <why>`, `FAILED <why>`. FILED comes only from
# the URL tracker_create returned. rc 0 every project filed, skipped, split or
# dry; rc 1 any UNREADABLE or FAILED (one ALERTS line each); rc 2 usage.
set -uo pipefail

SELF=$(cd "$(dirname "$0")/.." && pwd)
export HARNESS="${HARNESS:-/root/harness}"
ROWS="$SELF/catalog/schema-split-tickets.d"
TPL="$ROWS/ticket-body.md"

usage() { sed -n 's/^# usage: //p' "$0" >&2; exit 2; }
alert() { "$SELF/bin/alert-line.sh" --project "$1" "schema-split-tickets: $1: $2" >/dev/null 2>&1 || true; }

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
[ -r "$TPL" ] || { echo "schema-split-tickets: $TPL is not readable" >&2; exit 2; }

FILES=()
if [ "$TARGET" = --all ]; then
  for f in "$ROWS"/*.json; do [ -f "$f" ] && FILES+=("$f"); done
else
  [ -f "$ROWS/$TARGET.json" ] || { echo "schema-split-tickets: no row for $TARGET in catalog/schema-split-tickets.d/" >&2; exit 2; }
  FILES=("$ROWS/$TARGET.json")
fi
[ "${#FILES[@]}" -gt 0 ] || { echo "schema-split-tickets: no rows in catalog/schema-split-tickets.d/" >&2; exit 2; }
for f in "${FILES[@]}"; do
  jq -e '(.project | type == "string") and (.path | type == "string") and (.models | type == "number") and ((.note // "") | type == "string")' "$f" >/dev/null 2>&1 \
    || { echo "schema-split-tickets: $f is not a row (project, path, models, note)" >&2; exit 2; }
done

. "$SELF/bin/lib/gh-rest.sh" || { echo "schema-split-tickets: cannot load bin/lib/gh-rest.sh" >&2; exit 2; }
. "$SELF/bin/lib/tracker.sh" || { echo "schema-split-tickets: cannot load bin/lib/tracker.sh" >&2; exit 2; }
# The App token where this box mints one; the caller's own credential if not.
[ -r "$SELF/bin/lib/gh-app-auth.sh" ] && . "$SELF/bin/lib/gh-app-auth.sh"
[ "$DRY" = 1 ] && export TRK_DRY=1

S=$(mktemp -d "${TMPDIR:-/tmp}/schema-split-tickets.XXXXXX") || { echo "schema-split-tickets: mktemp failed" >&2; exit 2; }
trap 'rm -rf "$S"' EXIT

# path_state <slug> <path> — OK, ALREADY_SPLIT or "UNREADABLE <why>".
path_state() {
  local slug="$1" path="$2" rc=0 br
  command -v gh_auth_for >/dev/null 2>&1 && { gh_auth_for "$slug" || true; }
  GH_REASON=backstop gh_rest GET "repos/$slug" > "$S/repo.json" || rc=$?
  if [ "$rc" != 0 ]; then
    command -v gh_auth_reset >/dev/null 2>&1 && gh_auth_reset
    echo "UNREADABLE repo read HTTP $GH_REST_STATUS${GH_REST_REASON:+ ($GH_REST_REASON)}"; return 0
  fi
  br=$(jq -er '.default_branch | select(type == "string" and length > 0)' "$S/repo.json" 2>/dev/null) \
    || { command -v gh_auth_reset >/dev/null 2>&1 && gh_auth_reset; echo "UNREADABLE no default branch for $slug"; return 0; }
  rc=0
  GH_REASON=backstop gh_rest GET "repos/$slug/contents/$path?ref=$br" > "$S/path.json" || rc=$?
  command -v gh_auth_reset >/dev/null 2>&1 && gh_auth_reset
  case "$rc" in
    0) echo OK ;;
    44) echo ALREADY_SPLIT ;;
    *) echo "UNREADABLE $path read HTTP $GH_REST_STATUS${GH_REST_REASON:+ ($GH_REST_REASON)}" ;;
  esac
}

# file_one <row.json> — prints the project's line; rc 0 good, 1 not.
file_one() {
  local row="$1" p path models note slug st title rc=0 url body
  p=$(jq -r .project "$row"); path=$(jq -r .path "$row"); models=$(jq -r .models "$row"); note=$(jq -r '.note // ""' "$row")
  title="Split or generate $path"
  slug=$("$SELF/bin/fleet-conf.sh" "$p" repo 2>/dev/null) || slug=""
  [ -n "$slug" ] || { echo "$p UNREADABLE no repo for $p in fleet.conf"; alert "$p" "no repo in fleet.conf; no split ticket filed"; return 1; }

  # 1. the hot file must still be there. path_state's status lines are its own
  # stdout, read through a file so GH_REST_* stay in this shell.
  path_state "$slug" "$path" > "$S/path-st"
  st=$(cat "$S/path-st")
  case "$st" in
    OK) ;;
    ALREADY_SPLIT) echo "$p ALREADY_SPLIT $path is not on the default branch of $slug"; return 0 ;;
    *) echo "$p $st"; alert "$p" "${st#UNREADABLE }; no split ticket filed"; return 1 ;;
  esac

  # 2. one ticket ever: search the tracker by title, then compare exactly.
  if ! tracker_context "$p" schema-split-tickets 2>/dev/null; then
    if ! { [ "$DRY" = 1 ] && [ "${TRK_CTX_MISSING:-}" = token ]; }; then
      echo "$p UNREADABLE no tracker context ($TRK_CTX_MISSING)"; alert "$p" "no tracker context ($TRK_CTX_MISSING); no split ticket filed"; return 1
    fi
  fi
  tracker_search "$title" > "$S/search.json" 2>"$S/search.err" || rc=$?
  if [ "$rc" != 0 ]; then
    echo "$p UNREADABLE tracker search rc $rc"; alert "$p" "tracker search rc $rc; no split ticket filed"; return 1
  fi
  url=$(jq -r --arg t "$title" '[.[] | select((.title | ascii_downcase) == ($t | ascii_downcase))][0] | .url // .key // .id // empty' "$S/search.json" 2>/dev/null)
  [ -z "$url" ] || { echo "$p SKIP $url"; return 0; }

  # 3. file it.
  body=$(cat "$TPL")
  body="${body//"{{PATH}}"/$path}"; body="${body//"{{MODELS}}"/$models}"
  body="${body//"{{NOTE}}"/$note}"; body="${body//"{{PROJECT}}"/$p}"
  printf '%s\n' "$title" > "$S/title"
  printf '%s\n' "$body" > "$S/body.md"
  if grep -qF '<!--' "$S/body.md"; then
    echo "$p FAILED body holds an HTML comment marker"
    alert "$p" "the ticket body holds an HTML comment marker; no split ticket filed"
    return 1
  fi
  rc=0
  tracker_create "$S/title" "$S/body.md" > "$S/created.json" 2>"$S/create.err" || rc=$?
  if [ "$DRY" = 1 ]; then
    [ "$rc" = 0 ] || { echo "$p FAILED dry run create rc $rc"; return 1; }
    echo "$p DRYRUN $title"
    return 0
  fi
  if [ "$rc" != 0 ]; then
    echo "$p FAILED tracker create rc $rc: $(head -n 1 "$S/create.err")"
    alert "$p" "tracker create rc $rc for '$title'; search the tracker before a re-run"
    return 1
  fi
  url=$(jq -r '.url // empty' "$S/created.json" 2>/dev/null)
  if [ -z "$url" ]; then
    echo "$p FAILED the create returned no URL"; alert "$p" "the create for '$title' returned no URL; the ticket may exist"; return 1
  fi
  echo "$p FILED $url"
  return 0
}

RC=0
for f in "${FILES[@]}"; do
  file_one "$f" </dev/null || RC=1
done
exit "$RC"
