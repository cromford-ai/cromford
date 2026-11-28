# tests/lib/fake-flow-world.d/6.sh: fake-world additions for the blocker causes (#9957).
# owner: BH-9924.6
#   ffw_fake_fastpath <h> [prefix]   <h>/bin/launch-fastpath.sh: one line per
#                  call in $T/ffw-fastpath.log (`<p> <n> base=<..> parent=<..>
#                  pr=<..>`), then the `FASTPATH <PFX>-<n> (issue #<n>) —
#                  launched` line in <h>/logs/<p>.log and exit 0. $T/ffw-fastpath.rc
#                  (when present) is the exit code instead, with no log line.
#   ffw_pr <repo> <n> <head> <sha> <green|red|pending|merged>   the PR of a
#                  branch: the pulls?head= list, the PR itself and its check runs
#   ffw_edge <p> <child-n> <parent-n> <hard|soft>   one ticket_edges row
#   ffw_fake_block <h>   bg_scan_read in <h>'s block-gate.sh answers 1 (a
#                  standing BLOCK) for a PR number with $T/ffw-block.<n>, else 0
ffw_fake_fastpath() {
  local pfx="${2:-FX}"
  mkdir -p "$1/bin" "$1/logs"; : > "$T/ffw-fastpath.log"
  cat > "$1/bin/launch-fastpath.sh" <<FP
#!/bin/bash
echo "\$1 \$2 base=\${FASTPATH_STACK_BASE:-} parent=\${FASTPATH_STACK_PARENT:-} pr=\${FASTPATH_STACK_PARENT_PR:-}" >> "$T/ffw-fastpath.log"
if [ -f "$T/ffw-fastpath.rc" ]; then echo "$pfx-\$2 declined"; exit "\$(cat "$T/ffw-fastpath.rc")"; fi
echo "\$(date -u +%FT%TZ) FASTPATH $pfx-\$2 (issue #\$2) — launched" >> "$1/logs/\$1.log"
exit 0
FP
  chmod +x "$1/bin/launch-fastpath.sh"
}
ffw_pr() {
  local repo="$1" n="$2" head="$3" sha="$4" st="$5" f="$T/ffw-fix/pr-${1//\//_}-$2"
  mkdir -p "$T/ffw-fix"
  jq -nc --argjson n "$n" --arg h "$head" --arg s "$sha" --arg st "$st" --arg r "$repo" '
      {number: $n, state: (if $st == "merged" then "closed" else "open" end), merged_at: (if $st == "merged" then "2026-11-01T00:00:00Z" else null end),
       head: {ref: $h, sha: $s}, html_url: ("https://github.example/" + $r + "/pull/" + ($n | tostring))}' > "$f.json"
  jq -c '[.]' "$f.json" > "$f.list.json"
  case "$st" in
    green) jq -nc '{total_count: 2, check_runs: [{status: "completed", conclusion: "success"}, {status: "completed", conclusion: "success"}]}' ;;
    red) jq -nc '{total_count: 2, check_runs: [{status: "completed", conclusion: "success"}, {status: "completed", conclusion: "failure"}]}' ;;
    pending) jq -nc '{total_count: 2, check_runs: [{status: "completed", conclusion: "success"}, {status: "in_progress", conclusion: null}]}' ;;
    *) jq -nc '{total_count: 0, check_runs: []}' ;;
  esac > "$f.checks.json"
  ffw_gh_path "repos/$repo/pulls?state=all&head=${repo%%/*}:$head&per_page=10" 200 "$f.list.json"
  ffw_gh_path "repos/$repo/pulls/$n" 200 "$f.json"
  ffw_gh_path "repos/$repo/commits/$sha/check-runs*" 200 "$f.checks.json"
}
ffw_edge() {
  ffw_sql "INSERT INTO ticket_edges (project, parent, child, kind, source, at) VALUES (?,?,?,?,'human',?)" "$1" "$3" "$2" "$4" "${FFW_NOW_ISO:-2026-11-01T00:00:00Z}" >/dev/null
}
ffw_fake_block() {
  printf '\n# fixture (tests/lib/fake-flow-world.d/6.sh)\nbg_scan_read() { [ -f "%s/ffw-block.$2" ] && return 1; [ -f "%s/ffw-block-unread.$2" ] && return 2; return 0; }\n' "$T" "$T" \
    >> "$1/bin/lib/block-gate.sh"
}
