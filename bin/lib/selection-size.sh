#!/bin/bash
# bin/lib/selection-size.sh — the size of a test selection and its top cause,
# and the tripwire on one changed file that selects too many suites (BH-11460).
# Sourced, never executed. Functions only; no work at the top level.
#
# THE INPUT is the --why rows of bin/test-impact.sh select:
#   <suite> TAB <kind> TAB <changed path>[#<function>]
# A row of kind `always`, or with the path `*`, is not caused by the diff and
# is never counted. A row of kind `full` (the corpus, column 3 is its reason
# text) counts as selected and is never a cause. A `#<function>` suffix is dropped, so a suite with a
# `source` row and a `named` row for one path counts once for that path.
#
#   ss_counts <why>               `<m> TAB <path>` per path, m = distinct
#                                 suites; m desc, then path asc
#   ss_selected <why>             distinct suites with a row that is not always
#   ss_line <why> <total>         `selected <n> of <total>; top cause <path> (<m>)`
#                                 (`top cause none (0)` when nothing counts)
#   ss_note <n> <files> <note_suites> <note_files>
#                                 rc 0 and the `[NOTE] wide selection` line when
#                                 n > note_suites and files < note_files; else rc 1
#   ss_tripwire <why> <project> <limit>
#                                 one warn alert per path with m > limit, once per
#                                 path per ISO week (the once-ledger, kind
#                                 selection_tripwire, key "<path> <GGGG-Www>")
#
# Every function returns 0 (ss_note: 1 = no note). An unreadable why file counts
# as no rows. The tripwire never stops a caller: it claims the ledger row FIRST
# and sends after, so a lost send loses one week's alert and never sends two.
# A ledger outage, a route that is not deployed or no ledger client sends
# nothing and prints one `skipped` line.
#
# Seams: SS_ALERT_BIN (the alert writer, default bin/alert-line.sh beside this
# lib), SS_JOBS_CLIENT (the ledger client loaded when job_ledger_claim is not
# defined, default bin/jobs-client.sh beside this lib), SS_WEEK (default
# `date -u +%G-W%V`).

ss_counts() {
  local why="${1:-}"
  [ -r "$why" ] || return 0
  awk -F'\t' 'NF >= 3 && $2 != "always" && $2 != "full" && $3 != "*" && $3 != "" {
      p = $3; sub(/#.*$/, "", p)
      if (!(($1, p) in seen)) { seen[$1, p] = 1; n[p]++ } }
    END { for (p in n) printf "%d\t%s\n", n[p], p }' "$why" 2>/dev/null \
    | LC_ALL=C sort -t"$(printf '\t')" -k1,1nr -k2,2
  return 0
}

ss_selected() {
  local why="${1:-}"
  [ -r "$why" ] || { echo 0; return 0; }
  awk -F'\t' 'NF >= 3 && $2 != "always" && $3 != "*" && $3 != "" && !($1 in s) { s[$1] = 1; n++ }
    END { print n + 0 }' "$why" 2>/dev/null || echo 0
  return 0
}

ss_line() {
  local why="${1:-}" total="${2:-0}" n top m p
  n=$(ss_selected "$why")
  top=$(ss_counts "$why" | head -1)
  if [ -n "$top" ]; then m="${top%%$'\t'*}"; p="${top#*$'\t'}"; else m=0; p=none; fi
  printf 'selected %s of %s; top cause %s (%s)\n' "${n:-0}" "$total" "$p" "$m"
  return 0
}

ss_note() {
  local n="${1:-0}" files="${2:-0}" ns="${3:-}" nf="${4:-}"
  [[ $n =~ ^[0-9]+$ && $files =~ ^[0-9]+$ && $ns =~ ^[0-9]+$ && $nf =~ ^[0-9]+$ ]] || return 1
  [ "$n" -gt "$ns" ] && [ "$files" -lt "$nf" ] || return 1
  printf '[NOTE] wide selection: %s suites for %s changed file(s) (over %s suites for under %s files)\n' "$n" "$files" "$ns" "$nf"
  return 0
}

# _ss_claim <key> — the ledger claim's rc. The client, when it is not loaded,
# is loaded in a subshell, so the caller's shell gains nothing from it.
_ss_claim() {
  local key="$1" client
  if command -v job_ledger_claim >/dev/null 2>&1; then
    job_ledger_claim selection_tripwire "$key" alerted 86400 alerted >/dev/null 2>&1
    return $?
  fi
  client="${SS_JOBS_CLIENT:-$(dirname "${BASH_SOURCE[0]}")/../jobs-client.sh}"
  [ -r "$client" ] || return 1
  (
    # shellcheck source=/dev/null
    . "$client" >/dev/null 2>&1 || exit 1
    command -v job_ledger_claim >/dev/null 2>&1 || exit 1
    job_ledger_claim selection_tripwire "$key" alerted 86400 alerted >/dev/null 2>&1
  )
}

ss_tripwire() {
  local why="${1:-}" project="${2:-}" limit="${3:-}" week bin m p rc
  [[ $limit =~ ^[0-9]+$ ]] || return 0
  week="${SS_WEEK:-$(date -u +%G-W%V)}"
  bin="${SS_ALERT_BIN:-$(dirname "${BASH_SOURCE[0]}")/../alert-line.sh}"
  while IFS=$'\t' read -r m p; do
    [ -n "$p" ] && [ "$m" -gt "$limit" ] || continue
    _ss_claim "$p $week"; rc=$?
    case "$rc" in
      0) ;;
      3) continue ;;
      *) echo "selection-tripwire: skipped (ledger unreachable: $p)"; continue ;;
    esac
    if [ -x "$bin" ] && "$bin" --severity warn --id "selection-tripwire:$p:$week" ${project:+--project "$project"} \
         "$p selects $m suites (over $limit). Move the logic it holds into a smaller library, or load it on demand (BH-11460)." \
         >/dev/null 2>&1; then
      echo "selection-tripwire: alerted ($p selects $m suites, over $limit)"
    else
      echo "selection-tripwire: alert writer failed ($p, ${bin:-none}); this week's alert for it is not sent"
    fi
  done < <(ss_counts "$why")
  return 0
}
