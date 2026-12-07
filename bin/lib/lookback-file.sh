#!/bin/bash
# bin/lib/lookback-file.sh — BH-1795.3: lookback_file_harness, the filer
# bin/lookback.sh calls for each cluster whose target is `harness`. Sourced,
# never executed; defining functions is its only effect. The cluster and ledger
# shapes and the rc convention are the ones in bin/lib/lookback-common.sh.
#
# lookback_file_harness <cluster_json> <run_dir> files ONE `ai-build` issue per
# cluster on $LOOKBACK_HARNESS_REPO, or comments on the open one already there.
# Every ticket read, search, create and comment goes through the tracker
# contract (BH-11512): the repo's fleet project picks the tracker (GitHub
# Issues, Linear, ...), and a repo outside fleet.conf is GitHub.
#   1. ledger row lookback_cluster/<fingerprint>, read FIRST. An outage returns
#      75 and the driver stops all filing (never file blind). A row on this
#      repo whose ticket (detail.issue_id, else detail.issue) tracker_read
#      calls open gets a comment; a closed one (or a GitHub 404) is remembered
#      as prior_issue and the walk goes on. Any other read answer is rc 1.
#   2. and 3. trk_file_once (bin/lib/trk-file.sh): tracker_search for the
#      cluster title, then an OPEN title hit whose body holds the marker
#      `<!-- lookback-cluster: <fingerprint> -->` gets a comment and the row is
#      written (that is how a row lost after a create heals). With no hit,
#      ONE tracker_create with the label ai-build, and only a create that
#      answered a ticket id writes the row (on GitHub only a 201 with a
#      number, TRK_GH_CREATE_STRICT). A search page that is full
#      (settings row trk_search.max_rows) with no hit files nothing.
# A seam failure is rc 1 for this cluster alone, a rate limit included: the
# driver reads 75 as a ledger outage and stops all filing, which a GitHub rate
# limit must not do. A failed create writes nothing.
# The row's detail: issue is the GitHub issue NUMBER (#N), else the tracker key;
# issue_id is the tracker id (a string). Readers use issue_id // issue.
# A comment lists only item ids the row (or, with no row, the ticket body) does
# not already list; with none new nothing is posted (rc 4). Links are printed
# verbatim from the bundle or the tracker answer, never built. Every posted
# title and body has its em dashes replaced by hyphens.
#
# lookback_issue_comment <repo> <id> <textfile> — one comment on ticket <id> of
# <repo>'s tracker through tracker_comment: 0 posted, 75 rate-limited, 1 any
# other failure. bin/lib/lookback-followup.sh posts a harness row through it.
#
# gh-rest: no-graphql
[ "$(type -t gh_rest)" = function ] || . "$(dirname "${BASH_SOURCE[0]}")/gh-rest.sh" 2>/dev/null
# The filer seam (it sources tracker.sh). Only when it is not loaded yet, so a
# test's stubs stay in place.
if [ "$(type -t trk_file_once)" != function ]; then
  if [ -r "$(dirname "${BASH_SOURCE[0]}")/trk-file.sh" ]; then
    # shellcheck source=bin/lib/trk-file.sh
    . "$(dirname "${BASH_SOURCE[0]}")/trk-file.sh"
  elif [ -n "${HARNESS:-}" ] && [ -r "$HARNESS/bin/lib/trk-file.sh" ]; then
    # shellcheck source=/dev/null
    . "$HARNESS/bin/lib/trk-file.sh"
  fi
fi
# BH-4080: HARNESS_REPO's default lives in the deployment defaults home.
# shellcheck source=bin/lib/deployment.sh
. "${HARNESS_DEPLOYMENT_FILE-$(dirname "${BASH_SOURCE[0]}")/deployment.sh}" || return 1
LOOKBACK_HARNESS_REPO="${LOOKBACK_HARNESS_REPO:-$HARNESS_REPO}"

_lookback_dash() { sed 's/—/-/g'; }

# _lookback_evidence <run_dir> <ids_json> — one line per id, from bundle.json.
_lookback_evidence() {
  { cat "$1/bundle.json" 2>/dev/null || echo '{}'; } | jq -r --argjson ids "$2" '
    (.items // []) as $all | $ids[] as $id | ([$all[] | select(.id == $id)][0]) as $x
    | if $x == null then "- `\($id)` (not in this week'"'"'s bundle)"
      else "- `\($id)` " + ([ $x.project,
          (if $x.ticket != null then "ticket: \($x.ticket)" else empty end),
          (if $x.pr != null then "PR: \($x.pr)" else empty end),
          (if ($x.files // []) != [] then "files: \($x.files | join(", "))" else empty end),
          (if $x.lane != null then "lane: \($x.lane)" else empty end),
          (if $x.reason != null then "reason: \($x.reason)" else empty end),
          (if ($x.comment // null) != null then "client comment: \($x.comment.author) (\($x.comment.at)): \($x.comment.text)" else empty end)
        ] | map(select(. != null)) | join(", ")) end'
}

# lookback_issue_comment <repo> <id> <textfile> — see the header.
lookback_issue_comment() {
  local repo="${1:-}" id="${2:-}" f="${3:-}" rc=0
  [ -n "$repo" ] && [ -n "$id" ] && [ -r "$f" ] || return 1
  [ "$(type -t _trkf_kind)" = function ] || return 1
  _trkf_kind "$repo" || return 1
  tracker_comment "$id" "$f" >/dev/null || rc=$?
  case "$rc" in 0) return 0 ;; 75) return 75 ;; *) return 1 ;; esac
}

# _lookback_ref <issue json value> — `#N` for a GitHub number, else the key.
_lookback_ref() { jq -r 'if type == "number" then "#\(.)" else tostring end' <<<"$1"; }

# _lookback_comment <id> <issue_json> <known_ids_json> <filed_at_fallback> — the
# comment path. Reads the caller's locals (repo fp title ids detail status run tmp mark).
_lookback_comment() {
  local id="$1" iss="$2" known="$3" new k lw="" d ref rc=0
  ref=$(_lookback_ref "$iss")
  new=$(jq -nc --argjson a "$ids" --argjson k "$known" '[$a[] | select(. as $x | $k | index($x) | not)]')
  k=$(jq 'length' <<<"$new")
  if [ "$k" = 0 ]; then echo "$ref already lists every item"; return 4; fi
  { printf 'This cluster came back this week with %s new item%s.\n\nEvidence:\n' "$k" "$([ "$k" = 1 ] || echo s)"
    _lookback_evidence "$run" "$new"
    printf '\n%s\n' "$mark"; } | _lookback_dash > "$tmp/comment"
  lookback_issue_comment "$repo" "$id" "$tmp/comment" || rc=$?
  if [ "$rc" != 0 ]; then echo "comment failed $ref (rc $rc)"; return 1; fi
  d=$(jq -c --arg r "$repo" --argjson n "$iss" --arg id "$id" --argjson all "$(jq -nc --argjson k "$known" --argjson w "$new" '$k + $w')" \
        --argjson c "$cluster" --arg at "$4" '
      {key_kind: $c.key_kind, key_value: $c.key_value, project: $c.project, target: $c.target, filed_at: $at}
      + . + {repo: $r, issue: $n, issue_id: $id, item_ids: $all, items: ($all | length)}' <<<"$detail")
  job_ledger_put lookback_cluster "$fp" "${status:-filed}" "$d" || lw=" (ledger write failed)"
  echo "$ref $title +$k item$([ "$k" = 1 ] || echo s)$lw"
  return 3
}

lookback_file_harness() {
  local tmp rc=0
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/lookback-file.XXXXXX") || { echo "no temp dir"; return 1; }
  _lookback_file_harness "$tmp" "$@" || rc=$?
  rm -rf "$tmp"
  return "$rc"
}

# _lookback_seam_err <errfile> — the seam's own words for a failure, one line.
_lookback_seam_err() {
  local a b
  a=$(grep -m1 '^trk-file: ' "$1" 2>/dev/null); b=$(grep -m1 '^tracker: ' "$1" 2>/dev/null)
  printf '%s%s' "${a:-no answer}" "${b:+ ($b)}"
}

_lookback_file_harness() { # <tmp> <cluster_json> <run_dir>
  local tmp="$1" cluster="${2:-}" run="${3:-}" repo="$LOOKBACK_HARNESS_REPO"
  local fp title ids row="" rrc=0 detail='{}' status="" id="" iss="" prior="" rc st known url d lw="" mark now
  local ans act key num
  fp=$(jq -r '.fingerprint // ""' <<<"$cluster" 2>/dev/null) || fp=""
  title=$(jq -r '.title // ""' <<<"$cluster" 2>/dev/null | _lookback_dash) || title=""
  ids=$(jq -c 'if (.item_ids | type) == "array" then .item_ids else empty end' <<<"$cluster" 2>/dev/null) || ids=""
  if ! [[ "$fp" =~ ^[A-Za-z0-9_-]+$ ]] || [ -z "$title" ] || [ -z "$ids" ]; then echo "bad cluster $fp"; return 4; fi
  if [ "$(type -t trk_file_once)" != function ] || [ "$(type -t tracker_read)" != function ]; then
    echo "tracker seam missing"; return 1
  fi
  if [ "$(type -t job_ledger_row)" != function ]; then echo "ledger client missing"; return 75; fi
  mark="<!-- lookback-cluster: $fp -->"
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)

  # 1. the ledger row, first; an outage is never "no row"
  row=$(job_ledger_row lookback_cluster "$fp") || rrc=$?
  case "$rrc" in
    0) status=$(jq -r '.status // ""' <<<"$row" 2>/dev/null) || status=""
       detail=$(jq -c '.detail | if type == "string" then (fromjson? // {}) else . end
                       | if type == "object" then . else {} end' <<<"$row" 2>/dev/null) || detail='{}'
       [ -n "$detail" ] || detail='{}' ;;
    2) ;;
    *) echo "ledger read failed $fp"; return 75 ;;
  esac
  if [ "$(jq -r '.repo // ""' <<<"$detail")" = "$repo" ]; then
    id=$(jq -r '(.issue_id // .issue) | if type == "number" or type == "string" then tostring else empty end' <<<"$detail")
    if [ -n "$id" ]; then
      iss=$(jq -c --arg id "$id" '.issue // $id' <<<"$detail")
      _trkf_kind "$repo" 2>/dev/null || { echo "no tracker context for $repo"; return 1; }
      # In THIS shell, so GH_REST_STATUS is the read's own.
      rc=0; GH_REST_STATUS=""
      tracker_read "$id" > "$tmp/read" 2>/dev/null || rc=$?
      st=$(jq -r '.state // ""' "$tmp/read" 2>/dev/null)
      if [ "$rc" = 0 ] && [ "$st" = open ]; then
        _lookback_comment "$id" "$iss" "$(jq -c '.item_ids // [] | if type == "array" then . else [] end' <<<"$detail")" "$now"
        return
      elif { [ "$rc" = 0 ] && [ "$st" = closed ]; } \
           || { [ "$rc" = 1 ] && [ "${TRK_ADAPTER:-}" = github-issues ] && [ "${GH_REST_STATUS:-}" = 404 ]; }; then
        prior=$iss
      else
        echo "issue state unverifiable $(_lookback_ref "$iss") (rc $rc)"; return 1
      fi
    fi
  fi

  # 2. and 3. search, then create once, through the seam
  printf '%s\n' "$title" > "$tmp/title"
  { jq -r '.cause // ""' <<<"$cluster"
    printf '\nEvidence:\n'
    _lookback_evidence "$run" "$ids"
    printf '\nProposed fix:\n'
    jq -r '.proposed_fix // ""' <<<"$cluster"
    printf '\n%s\n' "$mark"; } | _lookback_dash > "$tmp/body"
  # TRK_GH_CREATE_STRICT: on GitHub only a 201 is a create (the rule this filer
  # always had); the context var reaches the seam's create and nothing else.
  rc=0
  TRK_GH_CREATE_STRICT=1 trk_file_once "$repo" "$title" "$tmp/title" "$tmp/body" --marker "$mark" --label ai-build > "$tmp/ans" 2> "$tmp/err" || rc=$?
  if [ "$rc" != 0 ]; then echo "file failed: $(_lookback_seam_err "$tmp/err")"; return 1; fi
  ans=$(head -n 1 "$tmp/ans")
  act=$(jq -r '.action // ""' <<<"$ans" 2>/dev/null)
  id=$(jq -r '.id // "" | tostring' <<<"$ans" 2>/dev/null)
  key=$(jq -r '.key // "" | tostring' <<<"$ans" 2>/dev/null)
  url=$(jq -r '.url // ""' <<<"$ans" 2>/dev/null)
  if [ -z "$id" ] || [ -z "$key" ]; then echo "create answered no ticket"; return 1; fi
  if [[ "$key" =~ ^#([0-9]+)$ ]]; then num="${BASH_REMATCH[1]}"; iss="$num"; else iss=$(jq -nc --arg k "$key" '$k'); fi

  if [ "$act" = existing ]; then
    # A lost row heals: the ids the ticket body already lists are known.
    _trkf_kind "$repo" 2>/dev/null || { echo "no tracker context for $repo"; return 1; }
    rc=0; tracker_read "$id" > "$tmp/read" 2>/dev/null || rc=$?
    if [ "$rc" != 0 ]; then echo "issue state unverifiable $(_lookback_ref "$iss") (rc $rc)"; return 1; fi
    known=$(jq -c --argjson d "$detail" --argjson ids "$ids" '
      (($d.item_ids // []) | if type == "array" then . else [] end) as $row
      | [(.body // "") | scan("`([^`]+)`")[0] | select(. as $x | $ids | index($x))] as $body
      | reduce ($row + $body)[] as $x ([]; if index($x) then . else . + [$x] end)' "$tmp/read")
    _lookback_comment "$id" "$iss" "$known" "$now"
    return
  fi
  if [ "$act" != created ]; then echo "create answered no ticket"; return 1; fi
  d=$(jq -c --arg r "$repo" --argjson n "$iss" --arg id "$id" --arg u "$url" --arg at "$now" --argjson prior "${prior:-null}" --argjson ids "$ids" '
      {repo: $r, issue: $n, issue_id: $id, url: (if $u == "" then null else $u end), filed_at: $at,
       key_kind, key_value, project, target, items: ($ids | length), item_ids: $ids}
      + (if $prior == null then {} else {prior_issue: $prior} end)' <<<"$cluster")
  job_ledger_put lookback_cluster "$fp" filed "$d" || lw=" (ledger write failed, the marker search heals next run)"
  echo "$(_lookback_ref "$iss") $title ($(jq 'length' <<<"$ids") items) $url$lw"
  return 0
}
