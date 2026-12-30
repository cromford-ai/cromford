#!/bin/bash
# shellcheck shell=bash
# bin/lib/gate-registry.sh — the only reader of catalog/gates.d/*.json
# (BH-11938). Sourced, never executed. Nothing runs on sourcing.
#
# Each file is a JSON array of gate rows. A new gate adds its own file. A row:
#   id              [a-z0-9][a-z0-9._-]*, unique over all files
#   source          rules-pack | guardrails | checks | prepush | self-check
#   class           security | secrets | migration | money | quality
#   mode            enforce | watch
#   watch_since     YYYY-MM-DD: required with watch, refused with enforce
#   enforce_reason  optional: why a new gate does not start in watch
#   good, bad       repo paths of the two examples; both must exist
#   expect_bad_rc   optional, 1..123, default 1: the exit code for `bad`
#   cmd             optional shell command that contains {example}. Default for
#                   guardrails: bash guardrails/<id>/check.sh {example}. A
#                   rules-pack row with no cmd goes to gp_run_rules_pack
#                   (bin/lib/gate-prove.d/rules-pack.sh). Other sources need it.
#
#   gr_rows       one compact JSON object per row, in file name order, with
#                 expect_bad_rc and cmd filled in ("" for a rules-pack row with
#                 no cmd). rc 2 with a reason on stderr and nothing on stdout
#                 when any file or row is invalid: a bad row is never skipped.
#   gr_mode <id>  prints enforce or watch. rc 1 unknown id, rc 2 as gr_rows.
#
# Root: ${GR_ROOT:-$HARNESS}.

_GR_JQ='
def date_ok: type == "string" and test("\\A[0-9]{4}-[0-9]{2}-[0-9]{2}\\z")
  and (. as $d | try (strptime("%Y-%m-%d") | mktime | strftime("%Y-%m-%d") == $d) catch false);
def path_ok: type == "string" and test("\\A[A-Za-z0-9._-][A-Za-z0-9._/-]*\\z") and (split("/") | index("..") | not);
def one_of($l): . as $v | $l | index([$v]) != null;
def problem:
  if type != "object" then "is not an object"
  elif (keys - ["id","source","class","mode","watch_since","enforce_reason","good","bad","expect_bad_rc","cmd"]) != []
    then "has an unknown field"
  elif (.id | type == "string" and test("\\A[a-z0-9][a-z0-9._-]*\\z") | not) then "has a bad id"
  elif (.source | one_of(["rules-pack","guardrails","checks","prepush","self-check"]) | not) then "has a bad source"
  elif (.class | one_of(["security","secrets","migration","money","quality"]) | not) then "has a bad class"
  elif (.mode | one_of(["enforce","watch"]) | not) then "has a bad mode"
  elif .mode == "watch" and (.watch_since | date_ok | not) then "is in watch with no valid watch_since"
  elif .mode == "enforce" and has("watch_since") then "has watch_since with mode enforce"
  elif has("enforce_reason") and (.enforce_reason | type != "string") then "has a bad enforce_reason"
  elif has("expect_bad_rc") and (.expect_bad_rc | type != "number" or . != floor or . < 1 or . > 123)
    then "has an expect_bad_rc outside 1..123"
  elif (.good | path_ok | not) then "has a bad good path"
  elif (.bad | path_ok | not) then "has a bad bad path"
  elif has("cmd") and (.cmd | type != "string" or (contains("{example}") | not)) then "has a cmd with no {example}"
  elif (has("cmd") or (.source | one_of(["guardrails","rules-pack"])) | not) then "needs a cmd"
  else null end;
if length != 1 or (.[0] | type) != "array" then error("is not one JSON array") else .[0][] end
| . as $r | problem as $p
| if $p != null then error("row \($r | if type == "object" then .id else . end | tojson) \($p)") else . end
| .expect_bad_rc //= 1
| .cmd //= (if .source == "guardrails" then "bash guardrails/\(.id)/check.sh {example}" else "" end)'

gr_rows() {
  local root="${GR_ROOT:-${HARNESS:-}}" f one rows="" p dup
  [ -n "$root" ] || { echo "gate-registry: no root (GR_ROOT or HARNESS)" >&2; return 2; }
  for f in "$root"/catalog/gates.d/*.json; do
    [ -f "$f" ] || { echo "gate-registry: no file in $root/catalog/gates.d" >&2; return 2; }
    one=$(jq -cs "$_GR_JQ" "$f" 2>&1) || { echo "gate-registry: ${f##*/}: $one" >&2; return 2; }
    [ -z "$one" ] || rows+="$one"$'\n'
  done
  dup=$(jq -rs 'group_by(.id) | map(select(length > 1) | .[0].id) | join(" ")' <<<"$rows") || return 2
  [ -z "$dup" ] || { echo "gate-registry: duplicate id: $dup" >&2; return 2; }
  while IFS= read -r p; do
    [ -z "$p" ] || [ -e "$root/$p" ] || { echo "gate-registry: example $p does not exist" >&2; return 2; }
  done < <(jq -r '.good, .bad' <<<"$rows")
  printf '%s' "$rows"
}

gr_mode() {
  local rows m
  rows=$(gr_rows) || return 2
  m=$(jq -r --arg i "${1:-}" 'select(.id == $i) | .mode' <<<"$rows")
  [ -n "$m" ] || return 1
  printf '%s\n' "$m"
}
