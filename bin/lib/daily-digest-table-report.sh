# shellcheck shell=bash
# bin/lib/daily-digest-table-report.sh — BH-11259 (BH-9925 slice C2): the
# "Table report (weekly)" block of the daily digest. bin/daily-digest.sh
# sources it and appends the block to the rendered text, before the cut, the
# way it appends the human-gates section (BH-9581). No second channel.
#
#   dg_table_report_section [now-epoch]
#     The block on stdout, or nothing. It reads
#     GET /api/table-report/summary?since=<the day before now, 00:00Z>, so the
#     block appears on the day after the weekly run (bin/table-report.sh, in
#     the hot-files lane on TABLE_REPORT_WEEKDAY) and on no other day:
#       - one line per project with at least one section that is not
#         not-configured: the count of each ok section, the state of each
#         other one ("idle crons: timeout");
#       - then one line "not configured: a, b" for the projects whose four
#         sections are all not-configured;
#       - nothing when no project stored a report in the window;
#       - a 404 or any failed read: no block, one note line.
#     rc 0 always. `note` is the caller's note function when it exists. Needs
#     _jobs_req (bin/jobs-client.sh, library mode).

_dgtr_note() { command -v note >/dev/null 2>&1 && note "$*"; return 0; }

dg_table_report_section() {
  local now="${1:-$(date -u +%s)}" since f rc
  command -v _jobs_req >/dev/null 2>&1 || return 0
  since=$(date -u -d "@$((now - 86400))" +%Y-%m-%dT00:00:00Z 2>/dev/null) || return 0
  f=$(mktemp "${TMPDIR:-/tmp}/dgtr.XXXXXX") || return 0
  _jobs_req GET "/api/table-report/summary?since=$since" > "$f" 2>/dev/null; rc=$?
  if [ "$rc" = 2 ] && [ "${JOBS_HTTP:-}" = 404 ]; then
    rm -f "$f"; _dgtr_note "table-report: GET /api/table-report/summary answered 404 (not deployed yet); no block"; return 0
  fi
  if [ "$rc" != 0 ] || ! jq -e '(.projects | type) == "array"' "$f" >/dev/null 2>&1; then
    rm -f "$f"; _dgtr_note "table-report: GET /api/table-report/summary failed (rc $rc http=${JOBS_HTTP:-none}); no block"; return 0
  fi
  jq -r '
    def part($s; $one; $many):
      (.sections[$s] // {state: "not-configured"}) as $x
      | if $x.state == "ok" then "\($x.found) \(if $x.found == 1 then $one else $many end)"
        elif $x.state == "not-configured" then empty
        else "\($many): \($x.state)" end;
    def nc: [.sections[]?.state] | (length > 0 and all(. == "not-configured"));
    (.projects | map(select(nc | not))) as $m
    | (.projects | map(select(nc)) | map(.project)) as $n
    | if ($m | length) == 0 and ($n | length) == 0 then empty else
        "Table report (weekly)",
        ($m[] | "- \(.project): " + ([part("empty-table"; "empty table older than the age limit"; "empty tables older than the age limit"),
                                      part("wide-table"; "wide table"; "wide tables"),
                                      part("idle-cron"; "idle cron"; "idle crons"),
                                      part("dry-run-retention"; "retention job in dry run"; "retention jobs in dry run")] | join(", "))),
        (if ($n | length) > 0 then "not configured: \($n | join(", "))" else empty end)
      end' "$f" 2>/dev/null
  rm -f "$f"
  return 0
}
