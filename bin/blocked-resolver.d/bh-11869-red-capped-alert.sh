# shellcheck shell=bash
# bin/blocked-resolver.d/bh-11869-red-capped-alert.sh — one warn alert for a PR
# that is red and has no fix rounds left (BH-11869).
#
# 2026-12-20..24: #11851, #11850 and #11845 were red on "Syntax + shellcheck +
# config integrity", #11852 and #11818 were red only in the merge queue. No
# round was left to run and nothing named them. The alert names the PR, the
# head, the failing check and its first error line, so a person can own it.
#
# It is a NOTE, never a rung: no counter, no outcome and no ladder state
# changes here. Call sites, one line each, all behind `command -v`:
#   br_fix_terminal   a round cannot answer this park             (terminal)
#   br_one            the ladder's rung is rebuild-fresh          (terminal)
#   br_one            the CI repair cap parked or abandoned it    (ci-cap)
#   br_prepass        an ABANDONED row leaves the candidate list  (abandoned)
#
# Fields on the ticket's record (br_cap_key), both written here only:
#   .red_capped_alert  the last 20 `<pr>@<head>` that were alerted
#   .red_capped_look   {<pr>: <epoch of the last GitHub look>}
#
# Knobs (catalog/lanes.d/blocked-resolver.knobs.d/):
#   BR_RED_CAPPED_ALERT       1      0 = off
#   BR_RED_CAPPED_RECHECK_S   21600  shortest time between two looks at one PR
#   BR_RED_CAPPED_TEXT_CHARS  240    longest error line in the alert
# Sourced by the driver's blocked-resolver.d block; functions only, no exit.

# brca_knob <name> <value> <default> <min> <max> — a whole number in range.
#   Anything else is the default.
brca_knob() {
  case "$2" in ''|*[!0-9]*|??????????*) printf '%s' "$3"; return 0 ;; esac
  if [ "$((10#$2))" -lt "$4" ]; then printf '%s' "$4"
  elif [ "$((10#$2))" -gt "$5" ]; then printf '%s' "$5"
  else printf '%s' "$((10#$2))"; fi
}

# brca_first_error — stdin: the output of `gh run view --log-failed`. Prints
#   `<check>TAB<first error line>`; with no error line, the first check and
#   "no error line in the log"; nothing when no check name is in the text.
#   Two shapes: gh's `job TAB step TAB timestamp text`, and the REST shim's
#   `=== job ===` header with raw lines under it. A `##[group]` holds the text
#   of the step, not its output, so it is skipped. All of stdin is read, so the
#   writer never gets a SIGPIPE. PURE.
brca_first_error() {
  awk '
    { line = $0; sub(/\r$/, "", line) }
    line ~ /^=== .* ===$/ { job = substr(line, 5, length(line) - 8); shim = 1; grp = 0; if (first == "") first = job; next }
    {
      t = line
      if (!shim) {
        if (split(line, f, "\t") < 3) next
        if (f[1] != job) grp = 0
        job = f[1]; t = substr(line, length(f[1]) + length(f[2]) + 3)
        if (first == "") first = job
      }
      sub(/^\357\273\277/, "", t)
      sub(/^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9:.]+Z ?/, "", t)
      gsub(/\033\[[0-9;]*[A-Za-z]/, "", t)
      if (index(t, "##[group]") == 1) { grp = 1; next }
      if (index(t, "##[endgroup]") == 1) { grp = 0; next }
      if (grp || got) next
      if (t ~ /Process completed with exit code [0-9]+/) next
      if (t ~ /(^|[^0-9])0 ([Ee]rrors?|[Ff]ail(ed|ures?|s)?)([^A-Za-z]|$)/ || t ~ /FAIL(ED)?=0([^0-9]|$)/) next
      if (index(t, "##[error]") == 0 && index(t, "\342\234\227") == 0 \
          && t !~ /(^|[^A-Za-z0-9_=\/.-])([Ee]rror|ERROR)([^A-Za-z0-9_=\/-]|$)/ && t !~ /[A-Za-z]Error:/ \
          && t !~ /(^|[^A-Za-z0-9_])FAIL(ED|URE)?([^A-Za-z0-9_=]|$)/ \
          && t !~ /(^|[^A-Za-z])not ok([^A-Za-z]|$)/ && t !~ /(^|[^A-Za-z0-9_])BAD([^A-Za-z0-9_=]|$)/) next
      sub(/^[ \t]*##\[error\]/, "", t); gsub(/[ \t]+/, " ", t); sub(/^ /, "", t); sub(/ $/, "", t)
      if (t == "") next
      got = 1; printf "%s\t%s\n", job, t
    }
    END { if (!got && first != "") printf "%s\tno error line in the log\n", first }'
}

# brca_red_run <slug> <num> <head> — the id of the red run: of the PR's head,
#   else of its newest red merge-queue batch. Empty: the PR is not red.
brca_red_run() {
  local id
  id=$(br_failed_runs "$1" "$3" | grep -E '^[0-9]+$')
  id="${id%%$'\n'*}"
  [ -n "$id" ] || { id=$(br_queue_red_batch "$1" "$2"); id="${id##* }"; }
  case "$id" in ''|*[!0-9]*) return 0 ;; esac
  printf '%s' "$id"
}

# brca_note <p> <rkey> <reason> <pr-url> <record> <ticket-key> <why>
#   One alert per PR and head. Always rc 0 and nothing on stdout, so no caller's
#   answer can change. The body runs in a subshell: it arms its own GitHub
#   token and leaks none of its state.
brca_note() {
  ( brca_note_body "$@" ) >/dev/null 2>&1 </dev/null || true
  return 0
}

brca_note_body() {
  local p="$1" rkey="$2" reason="$3" url="${4:--}" tkey="${6:--}" why="$7"
  local ck st n slug num head look now gap id lf rc got check text pst mark max
  # BR_RED_CAPPED_ALERT: catalog/lanes.d/blocked-resolver.knobs.d/BR_RED_CAPPED_ALERT.json (fallback 1)
  [ "$(brca_knob BR_RED_CAPPED_ALERT "${BR_RED_CAPPED_ALERT:-1}" 1 0 1)" = 1 ] || return 0
  case "$reason" in external-*) return 0 ;; esac
  slug=$(br_slug_of_url "$url") && num=$(mc_num_of_url "$url") && [ -n "$slug" ] && [ -n "$num" ] || return 0
  ck=$(br_cap_key "$p" "$rkey" "$tkey"); st=$(br_load "$p" "$ck")
  if [ "$why" = terminal ]; then
    n=$(br_cap_rows "$p" "$rkey" "$reason" "$(br_num "$st" fixrounds)" "$url" fixround fixrounds "$st")
    command -v brff_used >/dev/null 2>&1 && n=$(brff_used "$st" "$reason" "$n")
    [ "$n" -ge "$(br_fix_cap "$st" "$reason" "$p")" ] 2>/dev/null || return 0
  fi
  # BR_RED_CAPPED_RECHECK_S: catalog/lanes.d/blocked-resolver.knobs.d/BR_RED_CAPPED_RECHECK_S.json (fallback 21600)
  gap=$(brca_knob BR_RED_CAPPED_RECHECK_S "${BR_RED_CAPPED_RECHECK_S:-21600}" 21600 0 604800)
  now=$(date -u +%s)
  look=$(printf '%s' "$st" | jq -r --arg n "$num" '(.red_capped_look // {})[$n] // 0' 2>/dev/null)
  case "$look" in ''|*[!0-9]*) look=0 ;; esac
  [ "$(( now - look ))" -ge "$gap" ] || return 0
  # The pre-pass runs before any row armed its project's credential.
  [ "$why" = abandoned ] && command -v br_use_token >/dev/null 2>&1 && br_use_token "$slug"
  pst=$(br_pr_state "$url") && [ "$pst" = open ] || return 0
  head=$(br_pr_field "$url" .head.sha 'head sha' | tr 'A-F' 'a-f')
  [ -n "$head" ] || return 0
  mark="$num@$head"
  printf '%s' "$st" | jq -e --arg m "$mark" '(.red_capped_alert // []) | index($m) != null' >/dev/null 2>&1 && return 0
  if [ "${OBSERVE:-0}" != 1 ]; then
    # shellcheck disable=SC2016  # $n $t are jq variables
    br_json_edit "$p" "$ck" '.red_capped_look = ((.red_capped_look // {}) + {($n): ($t | tonumber)})' --arg n "$num" --arg t "$now" || return 0
  fi
  id=$(brca_red_run "$slug" "$num" "$head"); [ -n "$id" ] || return 0
  lf=$(mktemp) || return 0
  gh run view "$id" -R "$slug" --log-failed 2>/dev/null | brca_first_error > "$lf"; rc=${PIPESTATUS[0]}   # gh-guard-allow: a run log is a text stream; an unread one is said and claims nothing
  got=$(cat "$lf"); rm -f "$lf"
  check="${got%%$'\t'*}"; text="${got#*$'\t'}"
  if [ "$rc" != 0 ] || [ -z "$check" ]; then
    say "$p/$rkey [$reason]: $url is red with its fix rounds used up ($why), but the failed log of run $id could not be read (rc $rc) — no alert, looked at again in ${gap}s (BH-11869)"
    return 0
  fi
  # BR_RED_CAPPED_TEXT_CHARS: catalog/lanes.d/blocked-resolver.knobs.d/BR_RED_CAPPED_TEXT_CHARS.json (fallback 240)
  max=$(brca_knob BR_RED_CAPPED_TEXT_CHARS "${BR_RED_CAPPED_TEXT_CHARS:-240}" 240 40 1000)
  # The cut can split a character; iconv -c drops the part.
  text=$(printf '%s' "${text:0:$max}" | { iconv -c -f utf-8 -t utf-8 2>/dev/null || cat; })
  text="$url @${head:0:8}: fix rounds used up ($why), $check: $text"
  if [ "${OBSERVE:-0}" = 1 ]; then say "$p/$rkey [$reason]: WOULD alert — $text — observe mode"; return 0; fi
  # THE MARK COMES FIRST: an alert that is lost is one alert, a mark that is
  # lost is one alert per window for ever.
  # shellcheck disable=SC2016  # $m is a jq variable
  br_json_edit "$p" "$ck" '.red_capped_alert = (((.red_capped_alert // []) + [$m]) | .[-20:])' --arg m "$mark" \
    && br_load "$p" "$ck" | jq -e --arg m "$mark" '(.red_capped_alert // []) | index($m) != null' >/dev/null 2>&1 \
    || { say "$p/$rkey [$reason]: the red-capped mark for $mark was not written — no alert sent (BH-11869)"; return 0; }
  "$H/bin/lane-alert.sh" --id "red-capped-$p-$num-${head:0:8}" --severity warn blocked-resolver "$text" >/dev/null 2>&1
  say "$p/$rkey [$reason]: alert sent — $text (BH-11869)"
  return 0
}
