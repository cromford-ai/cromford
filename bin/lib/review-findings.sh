#!/bin/bash
# shellcheck shell=bash
# bin/lib/review-findings.sh — BH-11926: the findings of a review report as
# rows, and the rule for which of them can stop a merge. Sourced, never run.
#
# THE LINE (prompts/lead-review.md, prompts/stages/review.md):
#   - [BLOCK <class>] path:line: what breaks. severity: critical|high; proof: <...>
#   - [NOTE] path:line: what. severity: medium|low
# severity and proof are the last two fields. A `main-cause:`, `own-cause:` or
# `missed-because:` field of the re-review rules ends the proof.
#
# rf_parse <report>
#   One TSV line per finding line: tag, class, severity, path:line, stops (1|0),
#   proof, what. An empty field is `-`. No severity = the class default of
#   catalog/review-finding-severity.tsv (a NOTE: low). Text that only mentions a
#   tag is no finding: the tag must open the line.
# rf_stops <severity> <path:line|-> <proof|->
#   rc 0 only for critical or high, with a place and a proof. The proof words
#   none, n/a, not verified, not run, tbd, todo and unknown are no proof.
# rf_record <owner/repo> <head40> <verdict> <report>
#   Writes the ledger row merge_gate `<repo>@<head>:findings`, status fail (one
#   or more stops) or pass, detail {v, verdict, count, stopping, first[3]}. The
#   reader is mr_build (bin/lib/merge-record.sh). A BLOCK with no BLOCK finding
#   line writes no row, so the record reads could-not-run and never a pass.
#   Always rc 0: a row that is not written is one log line, not a failed review.
#   It files no ticket and calls no tracker.

_rf_root() { printf '%s' "${HARNESS:-${H:-}}"; }

_RF_AWK='
function trim(s) { gsub(/^[ \t]+|[ \t.;,]+$/, "", s); return s }
function field(s, k,  p) { p = match(tolower(s), "(^|[ ;.(])" k ":[ \t]*"); if (!p) return ""; return substr(s, RSTART + RLENGTH) }
FILENAME == CAT { if ($0 !~ /^#/ && NF >= 2) sev[$1] = $2; next }
{
  s = $0; gsub(/\*\*|`/, "", s); sub(/\r$/, "", s)
  if (s !~ /^[ \t]*[-*][ \t]+\[(BLOCK|NOTE)( [a-z][a-z-]*)?\]/) next
  tag = (s ~ /^[ \t]*[-*][ \t]+\[BLOCK/) ? "BLOCK" : "NOTE"
  c = s; sub(/^[^[]*\[(BLOCK|NOTE) ?/, "", c); sub(/\].*$/, "", c)
  s = substr(s, index(s, "]") + 1); sub(/^[ \t:]+/, "", s)
  loc = "-"
  if (match(s, /^[^ \t:]+:[0-9]+(-[0-9]+)?/)) { loc = substr(s, RSTART, RLENGTH); s = substr(s, RSTART + RLENGTH); sub(/^[:, \t]+/, "", s) }
  v = tolower(field(s, "severity")); sub(/[^a-z].*$/, "", v)
  if (v !~ /^(critical|high|medium|low)$/) v = (tag == "NOTE") ? "low" : ((c in sev) ? sev[c] : (("*" in sev) ? sev["*"] : "high"))
  p = field(s, "proof")
  if (match(p, /(^|[ \t;])(main-cause|own-cause|missed-because|severity):/)) p = substr(p, 1, RSTART - 1)
  p = trim(p)
  if (tolower(p) ~ /^(-|none|n\/a|na|not verified|not run|tbd|todo|unknown)?$/) p = "-"
  w = s; if (match(tolower(w), /(^|[ ;.])(severity|proof):/)) w = substr(w, 1, RSTART - 1)
  w = trim(w)
  stops = (tag == "BLOCK" && (v == "critical" || v == "high") && loc != "-" && p != "-") ? 1 : 0
  printf "%s\t%s\t%s\t%s\t%d\t%s\t%s\n", tag, (c == "" ? "-" : c), v, loc, stops, p, (w == "" ? "-" : w)
}'

rf_parse() {
  local root cat; root=$(_rf_root); cat="$root/catalog/review-finding-severity.tsv"
  [ -r "${1:-}" ] || return 1
  [ -n "$root" ] && [ -r "$cat" ] || cat=/dev/null
  LC_ALL=C awk -F'\t' -v CAT="$cat" "$_RF_AWK" "$cat" "$1"
}

rf_stops() { # the rule of rf_parse, for one finding; the severity is a known word here
  case "${1:-}" in critical|high) ;; *) return 1 ;; esac
  [ "$(rf_parse <(printf -- '- [BLOCK x] %s: x. severity: %s; proof: %s\n' "${2:--}" "${1:-low}" "${3:-}") | cut -f5)" = 1 ]
}

rf_record() {
  local repo="${1:-}" head="${2:-}" verdict="${3:-}" report="${4:-}" rows detail
  [[ "$head" =~ ^[0-9a-f]{40}$ && "$repo" == */* ]] || return 0
  rows=$(rf_parse "$report") || return 0
  if [ "$verdict" = BLOCK ] && ! grep -q '^BLOCK' <<<"$rows"; then
    _rf_log "$repo@${head:0:12}: a BLOCK with no finding line; no findings row"; return 0
  fi
  # Only the first three, each field cut: the ledger cuts a detail at 4000.
  detail=$(jq -Rnc --arg v "$verdict" '[inputs | select(. != "") | split("\t")] | map(select(.[0] == "BLOCK")) as $b
    | {v: 1, verdict: $v, count: ($b | length), stopping: ($b | map(select(.[4] == "1")) | length),
       first: ($b | sort_by(.[4] != "1") | .[0:3] | map({class: .[1][0:40], severity: .[2], loc: .[3][0:160], stops: (.[4] == "1"), proof: .[5][0:300], what: .[6][0:300]}))}' <<<"$rows") || return 0
  command -v job_ledger_put >/dev/null 2>&1 \
    && job_ledger_put merge_gate "$repo@$head:findings" "$(jq -r 'if .stopping > 0 then "fail" else "pass" end' <<<"$detail")" "$detail" \
    || _rf_log "$repo@${head:0:12}: the findings row was not written"
  return 0
}

_rf_log() { if command -v log >/dev/null 2>&1; then log "$*"; else echo "review-findings: $*" >&2; fi; return 0; }
