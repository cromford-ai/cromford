# shellcheck shell=bash
# bin/lib/mc-dequeue-report.sh — ONE READER FOR MERGIFY'S DEQUEUE REPORT
# (BH-11923). Sourced by bin/lib/mc-batch-eject.sh, mc-failed-batch.sh and
# mc-foreign-red.sh, never executed. No side effect at source time, no network.
#
# WHY. Mergify's queue comment no longer has the text those libs scan for ("on
# draft #N", "Left the queue … at `<sha>`", a "Failing checks:" list). It has
# one line `<!-- mergify:report {json} -->` and a table. On the live comments
# of #11807 and #11813 (2026-12-27, batch draft #11919) every parser answered
# "no dequeue for this head", so no ejection could be attributed to a PR.
#
# dqr_jq prints one jq definition, `dqr`. Its input is a comment body. It gives
#   {draft, named, sha, checks, links, count}
# or null when the body has no report it can read (no such line, bad JSON, not a
# dequeue, or no left head). Each caller then scans the text, as before.
#   draft   the draft number of the last timeline step that names one, or ""
#   named   true only when a note says "The failure is in this pull request"
#   sha     the head in the last "Left the queue" step, lower case
#   checks  the failing check names; links the run URL of each, "-" without one
#   count   how many checks Mergify says failed. More than the list holds means
#           that the list is not complete.
# MC_SAME_HEAD_RULE=0 turns the report off with the rule: `dqr` is null.
dqr_jq() {
  local on=1
  # The settings row is read by mc_shr_on (bin/lib/mc/queue.sh). A caller that
  # has not loaded it has the env var, else the fallback 1.
  if declare -F mc_shr_on >/dev/null 2>&1; then mc_shr_on || on=0
  elif [ "${MC_SAME_HEAD_RULE:-1}" = 0 ]; then on=0; fi
  if [ "$on" = 0 ]; then printf 'def dqr: null; '; return 0; fi
  # shellcheck disable=SC2016  # jq text, not shell
  printf '%s ' '
    def dqr:
      "<!-- mergify:report " as $mark
      | def arr: if type == "array" then . else [] end;
        def str: if type == "string" then . else "" end;
        ([split("\n")[] | select(startswith($mark))] | first // "") as $line
      | ($line | ltrimstr($mark) | sub("[[:space:]]*-->[[:space:]]*$"; "") | fromjson?) // null
      | if type != "object" or .state != "dequeued" then null else
          ([.timeline | arr[] | objects | {t: (.title | str), d: (.detail | str)}]) as $tl
          | ([$tl[] | select(.t == "Left the queue") | .d | scan("`([0-9a-fA-F]{7,40})`") | .[0]] | last // "") as $sha
          | ([.failing_checks | arr[] | objects | {c: (.name | str), u: (.url | str)} | select(.c != "")]) as $fc
          | if $sha == "" then null else
              { draft: ([$tl[].d | scan("draft #([0-9]+)") | .[0]] | last // ""),
                named: any(.notes | arr[] | objects | .lines | arr[] | strings; contains("The failure is in this pull request")),
                sha: ($sha | ascii_downcase),
                checks: [$fc[].c],
                links: [$fc[].u | if test("^https?://[^,[:space:]]+$") then . else "-" end],
                count: (.failing_checks_count | if type == "number" then . else ($fc | length) end) }
            end
        end;'
}
