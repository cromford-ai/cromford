# shellcheck shell=bash
# bin/lib/daily-digest-hot-files.sh — BH-11258 (BH-9925 slice C1): the "Hot
# files" section of the daily digest. bin/daily-digest.sh sources it and
# appends the section to the rendered text, before the cut, after the
# human-gates (BH-9581) and table-report (BH-11259) blocks, so it rides the one
# existing send. No second channel.
#
#   dg_hot_files_section
#     The section on stdout, or nothing. It reads
#     GET /api/hot-files/digest?top=<TOP> (worker/jobs/src/routes/hot-files-digest.js)
#     once. TOP is the knob DAILY_DIGEST_HOT_FILES_TOP (lane daily-digest,
#     catalog/lanes.d/daily-digest.knobs.d/DAILY_DIGEST_HOT_FILES_TOP.json):
#     default 3, 0 = off (no request, one note line); outside 0..10 or not a
#     number = one note line and the default 3.
#       - 404: no section, one note line (the route is not deployed yet);
#       - any other failure, or a body off the contract: the one line
#         "Hot files: n/a (read failed, http=<code>)", never a 0;
#       - no project with a run: no section;
#       - else a header from the first ok run, one line per project with hot
#         rows (its top TOP rows, "+<k> more" past them), then one line per
#         project whose run is not ok. A project with an ok run and 0 rows is
#         only counted. Control characters in a name or a status print as a
#         space, so each entry stays on one line.
#     rc 0 always: the section never stops the digest send. `note` is the
#     caller's note function when it exists. Needs _jobs_req
#     (bin/jobs-client.sh, library mode) and lane_knob (bin/lib/lane-gate.sh);
#     without lane_knob the env DAILY_DIGEST_HOT_FILES_TOP is read.

_dghf_note() { command -v note >/dev/null 2>&1 && note "$*"; return 0; }

# _dghf_top — the TOP knob, validated. Prints the value to send, or 0 for off.
_dghf_top() {
  local v
  if command -v lane_knob >/dev/null 2>&1; then
    v=$(lane_knob daily-digest DAILY_DIGEST_HOT_FILES_TOP 2>/dev/null)
  else
    v=${DAILY_DIGEST_HOT_FILES_TOP:-}
  fi
  # Code fallback of the knob row DAILY_DIGEST_HOT_FILES_TOP (default 3).
  [ -n "$v" ] || { printf 3; return 0; }
  if ! [[ "$v" =~ ^[0-9]+$ ]] || [ "${#v}" -gt 2 ] || [ "$v" -gt 10 ]; then
    _dghf_note "hot-files: DAILY_DIGEST_HOT_FILES_TOP=$v is outside 0..10; using 3"
    printf 3; return 0
  fi
  printf '%d' "$((10#$v))"
}

dg_hot_files_section() {
  local top f rc code out
  command -v _jobs_req >/dev/null 2>&1 || return 0
  top=$(_dghf_top)
  if [ "$top" = 0 ]; then
    _dghf_note "hot-files: DAILY_DIGEST_HOT_FILES_TOP is 0 (off); no section"; return 0
  fi
  f=$(mktemp "${TMPDIR:-/tmp}/dghf.XXXXXX") || return 0
  JOBS_HTTP=""
  _jobs_req GET "/api/hot-files/digest?top=$top" > "$f" 2>/dev/null; rc=$?
  code=${JOBS_HTTP:-none}
  if [ "$rc" = 2 ] && [ "$code" = 404 ]; then
    rm -f "$f"; _dghf_note "hot-files: GET /api/hot-files/digest answered 404 (not deployed yet); no section"; return 0
  fi
  if [ "$rc" != 0 ] || ! jq -e '(.projects | type) == "array"
        and all(.projects[]; (type == "object") and ((.rows // []) | type) == "array")' "$f" >/dev/null 2>&1; then
    rm -f "$f"
    _dghf_note "hot-files: GET /api/hot-files/digest failed (rc $rc http=$code)"
    printf 'Hot files: n/a (read failed, http=%s)\n' "$code"
    return 0
  fi
  out=$(jq -r --argjson top "$top" '
    def clean: tostring | gsub("[\u0000-\u001f]"; " ");
    def pct($c; $p): if ($p // 0) > 0 then (($c * 100 / $p) | round) else 0 end;
    def rule: "more than \(.run.share_pct)% of merged PRs in \(.run.window_days) days";
    def entry: "\(.name | clean) \(.changed_prs) of \(.pr_merges) (\(pct(.changed_prs; .pr_merges))%), day \(.days_on_list)"
               + (if (.ticket | type) == "object" and (.ticket.key // "") != "" then ", ticket \(.ticket.key | clean)" else "" end);
    (.projects | map(select((.run | type) == "object"))) as $p
    | ($p | map(select(.run.status == "ok"))) as $okp
    | ($okp | map(select((.rows // []) | length > 0))) as $hot
    | if ($p | length) == 0 then empty else
        (if ($okp | length) > 0 then $okp[0] else null end) as $first
        | (if $first then "Hot files (\($first | rule)): \($hot | length) of \($p | length) projects"
           else "Hot files: \($hot | length) of \($p | length) projects" end),
          ($hot[] | ((.total // (.rows | length)) as $t
            | "- \(.project | clean): \($t) hot"
              + (if $first and (.run.share_pct != $first.run.share_pct or .run.window_days != $first.run.window_days)
                 then " (more than \(.run.share_pct)% in \(.run.window_days) days)" else "" end)
              + ". " + ([.rows[:$top][] | entry] | join("; "))
              + (if $t > ([.rows[:$top][]] | length) then "; +\($t - ([.rows[:$top][]] | length)) more" else "" end))),
          ($p[] | select(.run.status != "ok")
            | "- \(.project | clean): not measured since \((.run.last_ok_at // "never") | clean | .[0:10]) (\(.run.status | clean))")
      end' "$f" 2>/dev/null) || {
    rm -f "$f"
    _dghf_note "hot-files: the GET /api/hot-files/digest body did not render"
    printf 'Hot files: n/a (read failed, http=%s)\n' "$code"
    return 0
  }
  rm -f "$f"
  [ -n "$out" ] && printf '%s\n' "$out"
  return 0
}
