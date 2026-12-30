#!/bin/bash
# bin/merge-record.sh — BH-11926: read and settle the merge records (the ledger
# rows of kind merge_record, built by bin/lib/merge-record.sh).
#
#   show <owner/repo>#<pr>@<head40>
#       the record: the decision, and per gate the result, the rule and the
#       evidence it names. rc 1 = no such row.
#   report <owner/repo> [--days N]   (default 7)
#       the count per status, then each row where the record and the conductor
#       differ, with its blockers. This is the list to work through in shadow.
#   explain <key> "<reason>"
#       a person's reason for one difference: diff-X becomes explained-diff-X.
#       rc 1 when the row is no difference, rc 2 with no reason.
#   arm <owner/repo>
#       sets merge_record.mode.<owner>.<name> to enforce. Refuses (rc 1, and says
#       why) when the rows can not be read whole, there is no row, the first row
#       is younger than merge_record.shadow_days, or a row is pending or an
#       unexplained difference. To go back: harness settings, value shadow or off.
#
# Every read is a list by kind (idx_ledgers_kind_updated) or a key read.
# rc 1 = refused, not found or not read; rc 2 = usage. MR_NOW (epoch) pins the
# clock in tests.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
H="${HARNESS:-$(cd "$HERE/.." && pwd)}"
export HARNESS="$H"
# shellcheck source=bin/jobs-client.sh
. "$H/bin/jobs-client.sh" || { echo "merge-record: bin/jobs-client.sh does not load" >&2; exit 1; }
# shellcheck source=bin/lib/merge-record.sh
. "$H/bin/lib/merge-record.sh" || { echo "merge-record: bin/lib/merge-record.sh does not load" >&2; exit 1; }

PAGE=1000   # the largest page GET /api/ledger gives (worker/jobs/src/routes/ledger.js)
usage() { sed -n '4,20p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
fail() { echo "merge-record: $*" >&2; exit 1; }
iso_ago() { date -u -d "@$(( ${MR_NOW:-$(date -u +%s)} - $1 ))" +%FT%TZ; }
is_repo() { [[ "$1" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; }

# rows <repo> [since-iso] — the merge_record rows of <repo>, one JSON per line,
# newest first; with <since>, those updated at or after it. rc 1 = not whole.
rows() {
  local q="kind=merge_record&limit=$PAGE" cur="" page last
  while :; do
    page=$(_jobs_req GET "/api/ledger?$q$cur") || return 1
    jq -e '(.ledgers | type) == "array"' <<<"$page" >/dev/null 2>&1 || return 1
    jq -c --arg r "$1#" --arg s "${2:-}" '.ledgers[] | select((.key | startswith($r)) and .updated_at >= $s)' <<<"$page"
    [ "$(jq '.ledgers | length' <<<"$page")" -ge "$PAGE" ] || return 0
    last=$(jq -r '.ledgers[-1] | "&before=\(.updated_at | @uri)&before_key=\(.key | @uri)"' <<<"$page")
    [ "$last" != "$cur" ] || return 1
    [ -z "${2:-}" ] || [[ ! "$(jq -r '.ledgers[-1].updated_at' <<<"$page")" < "$2" ]] || return 0
    cur="$last"
  done
}
# one <key> — the row as JSON; rc 1 = not there or not read (says which).
one() {
  local out rc=0
  out=$(_jobs_req GET "/api/ledger?kind=merge_record&key=$(jq -rn --arg v "$1" '$v | @uri')") || rc=$?
  [ "$rc" != 2 ] || { echo "merge-record: no record for $1" >&2; return 1; }
  [ "$rc" = 0 ] && jq -ce '.ledger' <<<"$out" 2>/dev/null || { echo "merge-record: the row of $1 could not be read" >&2; return 1; }
}
# shellcheck disable=SC2016 # a jq program
LINE='(.detail // "" | try fromjson catch {}) as $d
  | "\(.status)\t\(.key)\trecord=\($d.decision // "?") live=\($d.live // "?")\tblockers=\($d.blockers // [] | join(","))"
    + (if $d.explained then "\treason=\($d.explained)" else "" end)'

cmd_show() {
  local row
  [ "$#" = 1 ] || usage
  row=$(one "$1") || exit 1
  # shellcheck disable=SC2016
  jq -r '(.detail // "" | try fromjson catch {}) as $d
    | "\(.key)  \(.status)  (first \(.created_at), last \(.updated_at))",
      "decision: \($d.decision // "?"); the conductor did: \($d.live // "?")" + (if $d.explained then "; reason: \($d.explained)" else "" end),
      "risk: \($d.risk.level // "?") (\($d.risk.rule // "?"))",
      "verdict: \($d.verdict.word // "?") by \($d.verdict.source // "?")",
      ($d.gates[]? | "\(.result)\t\(.id)\t\(.rule // "-")\t\(.ev // "-")")' <<<"$row"
}

cmd_report() {
  local repo="${1:-}" days=7 all
  is_repo "$repo" || usage
  if [ "$#" -gt 1 ]; then [ "$#" = 3 ] && [ "$2" = --days ] && [[ "$3" =~ ^[1-9][0-9]{0,3}$ ]] || usage; days="$3"; fi
  all=$(rows "$repo" "$(iso_ago $((days * 86400)))") || fail "the rows of $repo could not be read whole; no report"
  echo "$repo, $days day(s): $(grep -c . <<<"$all") record(s)"
  [ -n "$all" ] || return 0
  jq -rs 'group_by(.status)[] | "  \(.[0].status): \(length)"' <<<"$all"
  jq -r "select(.status | contains(\"diff-\")) | $LINE" <<<"$all"
}

cmd_explain() {
  local row st tmp rc=0
  [ "$#" = 2 ] && [[ "$2" =~ [^[:space:]] ]] || usage
  row=$(one "$1") || exit 1
  st=$(jq -r .status <<<"$row")
  case "$st" in diff-*) ;; *) fail "$1 is '$st', not an open difference; nothing written" ;; esac
  tmp=$(mktemp) || fail "no temp file"
  jq -c --arg w "${2:0:400}" '.detail | fromjson | .explained = $w' <<<"$row" > "$tmp" 2>/dev/null && [ -s "$tmp" ] \
    && mr_put "$tmp" "explained-$st" || rc=1
  rm -f "$tmp"
  [ "$rc" = 0 ] || fail "$1 was not written"
  echo "$1 explained-$st"
}

cmd_arm() {
  local repo="${1:-}" all days first open key
  [ "$#" = 1 ] && is_repo "$repo" || usage
  all=$(rows "$repo") || fail "the rows of $repo could not be read whole; not armed"
  [ -n "$all" ] || fail "$repo has no record; not armed"
  days=$(mr_knob shadow_days)
  first=$(jq -rs 'map(.created_at) | min' <<<"$all")
  [[ ! "$first" > "$(iso_ago $((days * 86400)))" ]] || fail "the first record of $repo is of $first, less than $days day(s) ago; not armed"
  open=$(jq -r "select(.status | test(\"^(agree-merge|agree-hold|explained-.*)\$\") | not) | $LINE" <<<"$all")
  [ -z "$open" ] || { printf '%s\n' "$open"; fail "$(grep -c . <<<"$open") row(s) of $repo are pending or an unexplained difference; not armed"; }
  key="merge_record.mode.$(printf '%s' "$repo" | tr 'A-Z/' 'a-z.')"
  setting_set "$key" enforce "BH-11926: armed by bin/merge-record.sh arm" || fail "$key was not written; not armed"
  echo "$key = enforce: a no-merge record now holds the enqueue"
}

verb="${1:-}"; [ "$#" = 0 ] || shift
case "$verb" in
  show|report|explain|arm) "cmd_$verb" "$@" ;;
  *) usage ;;
esac
