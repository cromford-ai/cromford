# shellcheck shell=bash
# bin/lib/red-twice-cause.sh — why did a head go RED_TWICE? (BH-9425). Sourced,
# never executed. Pure: no gh, no file write, no harness root.
#
# Two readers share the ONE decision rule below:
#   bin/red-twice-report.sh                        the daily cause report
#   bin/merge-conductor.d/bh-9425-red-excuse.sh    the conductor's excuse gate
#
#   rtc_mark <main_failed_same_job> <passed_same_tree> <all_failing_tests_known_flake>
#       -> main-red | flaky | real
#     main-red  main failed the same job (same workflow) at that time
#     flaky     the same tree passed elsewhere, or every failing test is a
#               known flake (the ci_flakes ledger, docs/FLAKY-TESTS.md)
#     real      anything else
#     Precedence main-red > flaky > real. Only the literal `1` counts: an empty
#     argument (a read that failed) or any other word is `0`, so "we could not
#     read it" is never an excuse.
#
#   rtc_parse_line  stdin: merge-conductor.log lines. stdout, one TSV row per
#     `<stamp> <slug>#<n> <PREV> -> RED_TWICE head=<h8> ...` transition line
#     (bin/lib/mc/settle.sh mc_transition):
#       stamp  slug  pr  prev  head8  reqchecks  reason
#     reqchecks is the text after `failing required checks: ` (BH-9210) or
#     `failing checks: ` (BH-7241), else `-`. PREV must not be RED_TWICE.
#
#   rtc_norm <name>  lower case, trimmed, every run of blanks is one `_`.
#     Workflow and job names are compared through it.
[ -n "${RTC_LIB:-}" ] && return 0 2>/dev/null
RTC_LIB=1

rtc_mark() {
  if [ "${1:-}" = 1 ]; then printf 'main-red'
  elif [ "${2:-}" = 1 ] || [ "${3:-}" = 1 ]; then printf 'flaky'
  else printf 'real'; fi
}

rtc_parse_line() {
  LC_ALL=C awk '
    match($0, /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z [^ #]+#[0-9]+ [A-Za-z_-]+ -> RED_TWICE head=[0-9a-f]+( |$)/) {
      if ($4 == "RED_TWICE") next
      stamp = $1 " " $2
      key = $3; n = index(key, "#"); slug = substr(key, 1, n - 1); pr = substr(key, n + 1)
      head = $7; sub(/^head=/, "", head)
      reason = "-"; p = index($0, " reason="); if (p) reason = substr($0, p + 8)
      req = "-"
      if ((p = index(reason, "failing required checks: ")) > 0) req = substr(reason, p + 25)
      else if ((p = index(reason, "failing checks: ")) > 0) req = substr(reason, p + 16)
      gsub(/\t/, " ", reason); gsub(/\t/, " ", req)
      if (req == "") req = "-"
      printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\n", stamp, slug, pr, $4, head, req, reason
    }'
}

rtc_norm() {
  printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]' | tr -s ' \t' '__' | sed -E 's/^_+//; s/_+$//'
}
