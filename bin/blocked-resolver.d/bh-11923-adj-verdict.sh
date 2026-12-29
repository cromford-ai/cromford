# shellcheck shell=bash
# bin/blocked-resolver.d/bh-11923-adj-verdict.sh — what an adjudication
# answered: ACCEPT, REJECT, no verdict, or not asked (BH-11923 item 4).
# Sourced by the driver's blocked-resolver.d block; functions only, no exit.
#
# WHY. The adjudicator wrote `**ACCEPT**` two times on #11867 and the parser
# took only a bare word, so both answers were lost. The third call was refused
# before a model ran, and it was counted as one more silent answer.
#
# THE FORMAT. The answer ends with one JSON object:
#   {"verdict": "ACCEPT" or "REJECT", "reason": "<text>"}
# Code validates it. Until every open run uses it, a last line of ACCEPT or
# REJECT with Markdown marks around it counts too. Anything else is no verdict.
#
# Knob: BR_ADJ_NOTASKED_MAX (catalog/lanes.d/blocked-resolver.knobs.d/
# BR_ADJ_NOTASKED_MAX.json, row lane.blocked-resolver.br_adj_notasked_max).

# _br_adj_json <file> — reads the JSON verdict. Prints one line:
#   ok<TAB>ACCEPT|REJECT<TAB>reason   the last object is a valid verdict
#   bad                               a `verdict` object is there, not valid
#   absent                            no object with a `verdict` key
#   $o is one balanced {...} text; braces inside a JSON string do not count. An
#   object that does not parse is skipped, unless it names a verdict. rc 1 when
#   jq cannot run.
_br_adj_json() {
  # shellcheck disable=SC2016  # $t, $ms and the rest are jq variables
  jq -rRs '
    "(?<o>\\{(?>[^{}\"]+|\"(?>[^\"\\\\]+|\\\\.)*\"|\\g<o>)*+\\})" as $re
    | . as $t
    | [match($re; "g") | {s: .string, e: (.offset + .length)}
       | . + {j: (.s | try fromjson catch null)}
       | select(.j != null or (.s | test("\"verdict\"")))] as $ms
    | ($ms | last) as $l
    | if ($t | test("\\{[^{}]*\"verdict\"") | not) and ([$ms[] | select((.j | type) == "object" and (.j | has("verdict")))] | length) == 0 then "absent"
      elif $l == null or ($l.j | type) != "object" or ($t[$l.e:] | test("\\{[^{}]*\"verdict\"")) then "bad"
      elif ($l.j.verdict == "ACCEPT" or $l.j.verdict == "REJECT")
           and ($l.j.reason | type) == "string" and ($l.j.reason | test("\\S")) then
        "ok\t\($l.j.verdict)\t\($l.j.reason | gsub("\\s+"; " ") | ltrimstr(" ") | rtrimstr(" "))"
      else "bad" end' "$1" 2>/dev/null
}

# _br_adj_word <file> — the old format: prints ACCEPT or REJECT when the last
#   line that holds more than Markdown marks is exactly that word, with marks
#   around it and an optional `ADJUDICATION:` in front. Prints nothing otherwise.
_br_adj_word() {
  sed -E 's/\r$//; s/^[][:space:]*_`~#>-]+//; s/[][:space:]*_`~#>-]+$//; s/^ADJUDICATION[*_`]*:[[:space:]*_`]*//' "$1" 2>/dev/null \
    | awk 'NF {l = $0} END {if (l == "ACCEPT" || l == "REJECT") print l}'
}

# br_adj_verdict <answer-file> <agent-call rc> — sets
#   ADJ_V    ACCEPT | REJECT | none | notasked
#   ADJ_WHY  the ruling's reason (empty for the old format), or why there is none
#   notasked: the call failed (rc not 0) or was refused before a model ran, so
#   the file is not an answer, whatever it holds. Always rc 0.
br_adj_verdict() {
  local f="$1" rc="${2:-0}" first="" out=""
  ADJ_V=none; ADJ_WHY="no answer"
  first=$(head -n 1 "$f" 2>/dev/null | tr -d '\000' | cut -c1-200)
  case "$first" in
    AGENT_CALL_REFUSED*|AGENT_CALL_NO_MODEL_ROUTE*|AGENT_CALL_NO_HEADROOM*)
      ADJ_V=notasked; ADJ_WHY="rc $rc: $first"; return 0 ;;
  esac
  [ "$rc" = 0 ] || { ADJ_V=notasked; ADJ_WHY="the call failed, rc $rc"; return 0; }
  [ -s "$f" ] || return 0
  out=$(_br_adj_json "$f") || out=bad
  case "$out" in
    ok$'\t'*) out="${out#*$'\t'}"; ADJ_V="${out%%$'\t'*}"; ADJ_WHY="${out#*$'\t'}" ;;
    absent)
      out=$(_br_adj_word "$f")
      if [ -n "$out" ]; then ADJ_V="$out"; ADJ_WHY=""; else ADJ_WHY="no JSON verdict and no last line of ACCEPT or REJECT"; fi ;;
    *) ADJ_WHY="the JSON verdict is not valid" ;;
  esac
  return 0
}

# br_adj_reason <answer-file> — prints the reason of a JSON ruling, one line. rc
#   1 and no output for the old format: the caller then quotes the answer text.
#   It reads the file, not ADJ_WHY: a ruling is also quoted on a later tick,
#   when ADJ_WHY can belong to another PR.
br_adj_reason() {
  local ADJ_V="" ADJ_WHY=""
  br_adj_verdict "$1" 0
  case "$ADJ_V" in ACCEPT|REJECT) [ -n "$ADJ_WHY" ] && printf '%s\n' "$ADJ_WHY" ;; *) return 1 ;; esac
}

# br_adj_notasked <p> <rkey> <reason> <url> <ticket-key> <head|-> — nobody ruled
#   and nobody was asked: no PR comment, no counter, no silent answer. The next
#   tick asks again. The attempts in a row on this head are counted from the
#   record. At BR_ADJ_NOTASKED_MAX there is one warn alert, and after it no more
#   attempts are recorded, so a long refusal does not grow the record. An alert
#   that was not sent is not recorded either, so the next tick sends it again.
br_adj_notasked() {
  local p="$1" rkey="$2" reason="$3" url="${4:--}" tkey="${5:--}" head="${6:--}" max n
  max="${BR_ADJ_NOTASKED_MAX:-3}"   # fallback 3 of the row lane.blocked-resolver.br_adj_notasked_max; 0 = no alert
  [[ $max =~ ^[0-9]{1,3}$ ]] && [ "$((10#$max))" -le 100 ] || max=3
  max=$((10#$max))
  # shellcheck disable=SC2016  # $h is a jq variable
  n=$(br_load "$p" "$rkey" | jq -r --arg h "head $head: " '
    [.attempts[]? | select((.action // "") | startswith("adjudicate"))] | reverse
    | (map(.action == "adjudicate-notasked" and ((.detail // "") | startswith($h))) | index(false)) // length' 2>/dev/null)
  [[ $n =~ ^[0-9]+$ ]] || n=0
  say "$p/$rkey [$reason]: adjudication was not asked (${ADJ_WHY:-unknown}) — no comment, no silent answer counted, retried next tick (BH-11923)"
  [ "$n" -lt "$((max > 0 ? max : 1))" ] || return 0
  if [ "$((n + 1))" = "$max" ]; then
    "$H/bin/lane-alert.sh" --id "adj-notasked:$p:$rkey:${head:0:12}" --severity warn blocked-resolver \
      "$p/$tkey [$reason]: $max adjudication calls in a row did not run on $url (head ${head:0:12}). Last cause: ${ADJ_WHY:-unknown}. The PR stays held and the resolver asks again on each tick. Remove the cause, or push a head without the flagged lines." >/dev/null 2>&1 \
      || { say "$p/$rkey [$reason]: the not-asked alert was not sent — sent again next tick (BH-11923)"; return 0; }
  fi
  br_record "$p" "$rkey" adjudicate-notasked "$reason" "head $head: ${ADJ_WHY:-unknown}"
  return 0
}
