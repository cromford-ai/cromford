#!/bin/bash
# bin/lib/drain-doctor-mainred.sh — the drain doctor's main-red check
# (BH-11225 slice 4). Sourced by bin/drain-doctor.sh, never executed. Plain
# function definitions only: no exit, no output and no read at source time.
#
# gh-identity: app-token
# gh-rest: no-graphql
#
# WHY. On 2026-12-01 main was red on two suites for hours; every batch that
# selected them failed, and no monitor said so until a person found it.
#
# DETECT (ddm_suites, ddm_main). In one run, a suite is a candidate when at
# least DRAIN_DOCTOR_MAIN_RED_MIN_PRS distinct PRs, or that many distinct red
# merge-queue batch records, failed or were held on it inside the last
# DRAIN_DOCTOR_MAIN_RED_WINDOW_MIN minutes:
#   PRs: logs/merge-conductor.log lines for a PR of HARNESS_REPO that carry a
#     cause word (PREQUEUE_RED, MAIN_RED_SUITE_HOLD, queue-ejected, ejected,
#     HOLD_REASON, BLOCKED_) and name tests/<x>.sh (a comma list too).
#   Drafts: state/ci-batch-red/runs/<run_id> records (bin/ci-batch-red-report.sh
#     RECORD FORMAT): `concl red`, created in the window, `fail TAB <suite>`.
# A candidate is main-red only when the conductor's own main-red probe says so:
# the selection-gate baseline store (state/selection-gate/baseline/<sha>/,
# written by bin/selection-gate-prime.sh on the main tip each hour, and
# prime.tsv), the store the conductor's MAIN_RED_SUITE_HOLD gate reads
# (bin/merge-conductor.d/bh-9919-main-red-suite-hold.sh). The main head is the
# newest primed sha (`primed <utc>` on line 1 of its .primed). The suite must
# read `red` there. Green or not recorded: nothing. No gate run, no network.
#
# FIRST BAD COMMIT. The primed shas in stamp order are the recorded main
# results. From the main head back: the oldest recorded red after the newest
# recorded green is the first main head where the suite fails; the newest
# green is named beside it. The prime records one result per main head it saw,
# not per commit, so both heads are named and the range between them holds the
# culprit.
#
# THE FAILING LINE (ddm_fail_line). The newest builder base runs
# (builds/*/selection-gate/baseline-run.txt: the suite run on main), section
# `===== <suite> (rc N) =====` with N not 0: its first FAIL / not ok / error
# line. Else the conductor evidence line.
#
# ACT (ddm_act). Once per (suite, main head): once-ledger kind
# drain_doctor_main_red, key "<suite> <main12>", claimed `filing` (stale 3600 s,
# terminal `filed`) BEFORE anything is sent. Then ONE alert through
# bin/lane-alert.sh at severity critical (Telegram now, not the digest) and ONE
# hotfix issue through the tracker seam (tracker_create, bin/lib/tracker.sh;
# labels DRAIN_DOCTOR_MAIN_RED_LABELS). A filed issue is put `filed` with its
# URL. A failed create leaves `filing`, so a run an hour later files again.
# NEVER: pause the queue, revert a commit, push, comment or label a PR.
#
#   ddm_suites <log> <tail-lines> <since-stamp> <slug> <runs-dir> <since-epoch>
#       suite TAB n-prs TAB n-drafts TAB prs-csv TAB drafts-csv TAB evidence,
#       one line per suite, sorted by suite.
#   ddm_main <baseline-dir> <prime-tsv> <suite>
#       main-sha TAB verdict (red|green|none) TAB first-red TAB newest-green
#       (`-` for none). rc 1 when no sha is primed.
#   ddm_fail_line <builds-dir> <suite> <max-files>
#       The first failing line of the suite in the newest base runs; rc 1 none.
#   ddm_act <harness> <slug> <suite> <main> <first-red> <newest-green>
#       <prs> <drafts> <failing-line> <labels>
#       Sets DDM_RES (never printed, so the create is not inside $( )): sent
#       <url> | already | ledger-down | file-failed. Spends one of DD_GH_LEFT
#       on the create.

ddm_suites() {
  local log="${1:-}" n="${2:-}" since="${3:-}" slug="${4:-}" runs="${5:-}" se="${6:-0}" f
  [[ "$n" =~ ^[0-9]+$ ]] || n=200000
  [[ "$se" =~ ^[0-9]+$ ]] || se=0
  [ -n "$slug" ] || return 1
  {
    if [ -r "$log" ]; then
      tail -n "$n" "$log" | awk -v since="$since" -v slug="$(printf '%s' "$slug" | tr '[:upper:]' '[:lower:]')" '
        {
          ts = $1 " " substr($2, 1, 8); if (ts < since) next
          if ($0 !~ /PREQUEUE_RED|MAIN_RED_SUITE_HOLD|queue-ejected| ejected |HOLD_REASON|BLOCKED_/) next
          if ($0 ~ / STUCK /) next
          k = ""
          for (i = 3; i <= NF && i <= 5; i++) { w = tolower($i); if (index(w, slug "#") == 1 && substr(w, length(slug) + 2) ~ /^[0-9]+$/) { k = w; break } }
          if (k == "") next
          line = $0; ev = substr($2, 1, 5) "Z " substr($0, length($1) + length($2) + 3)
          while (match(line, /tests\/[A-Za-z0-9_.\/-]+\.sh/)) {
            s = substr(line, RSTART, RLENGTH); line = substr(line, RSTART + RLENGTH)
            if (s ~ /\.\./) continue
            printf "P\t%s\t%s\t%s\n", s, k, substr(ev, 1, 240)
          }
        }'
    fi
    if [ -d "$runs" ]; then
      for f in "$runs"/[0-9]*; do
        case "$f" in *.strikes|*.tmp) continue ;; esac
        [ -f "$f" ] || continue
        awk -v se="$se" '
          FNR == 1 { split($0, h, " "); ok = (h[1] == "run" && h[5] == "created" && h[6] + 0 >= se && h[7] == "concl" && h[8] == "red" && $0 !~ / unread$/); id = h[2]; next }
          ok { split($0, x, "\t"); if (x[1] == "fail" && x[2] ~ /^tests\/[A-Za-z0-9_.\/-]+\.sh$/ && x[2] !~ /\.\./) printf "D\t%s\t%s\t-\n", x[2], id }' "$f" 2>/dev/null
      done
    fi
  } | awk -F'\t' -v OFS='\t' '
    !(($2 SUBSEP $3) in seen) { seen[$2, $3] = 1
      if ($1 == "P") { np[$2]++; pl[$2] = pl[$2] (pl[$2] == "" ? "" : ",") $3; if (!($2 in ev)) ev[$2] = $4 }
      else { nd[$2]++; dl[$2] = dl[$2] (dl[$2] == "" ? "" : ",") $3 }
      all[$2] = 1 }
    END { for (s in all) print s, np[s] + 0, nd[s] + 0, (s in pl ? pl[s] : "-"), (s in dl ? dl[s] : "-"), (s in ev ? ev[s] : "-") }' \
    | LC_ALL=C sort
}

ddm_main() {
  local bd="${1:-}" tsv="${2:-}" s="${3:-}" d sha st v main="" verdict=none red="-" green="-"
  [ -d "$bd" ] && [ -n "$s" ] || return 1
  while IFS=$'\t' read -r st sha; do
    [ -n "$sha" ] || continue
    v=""; { read -r v < "$bd/$sha/${s//\//_}"; } 2>/dev/null
    if [ "$v" != red ] && [ "$v" != green ] && [ -r "$tsv" ]; then
      v=$(awk -F'\t' -v a="$sha" -v b="$s" '$1 == a && $2 == b && ($3 == "red" || $3 == "green") { r = $3 } END { print r }' "$tsv")
    fi
    # Newest first: the first sha is the main head.
    if [ -z "$main" ]; then main="$sha"; case "$v" in red|green) verdict="$v" ;; esac; fi
    [ "$verdict" = red ] || break
    case "$v" in
      red) red="$sha" ;;
      green) green="$sha"; break ;;
    esac
  done < <(for d in "$bd"/*/; do
             d="${d%/}"; sha="${d##*/}"
             [[ "$sha" =~ ^[0-9a-f]{40}$ ]] && [ -f "$d/.primed" ] || continue
             st=$(awk 'NR == 1 && $1 == "primed" { print $2 }' "$d/.primed" 2>/dev/null)
             [ -n "$st" ] && printf '%s\t%s\n' "$st" "$sha"
           done | LC_ALL=C sort -r)
  [ -n "$main" ] || return 1
  printf '%s\t%s\t%s\t%s\n' "$main" "$verdict" "$red" "$green"
}

ddm_fail_line() {
  local b="${1:-}" s="${2:-}" max="${3:-20}" f l
  [ -d "$b" ] && [ -n "$s" ] || return 1
  [[ "$max" =~ ^[0-9]+$ ]] || max=20
  while IFS= read -r f; do
    [ -r "$f" ] || continue
    l=$(awk -v h="===== $s (rc " '
      index($0, h) == 1 { on = ($0 !~ /\(rc 0\) =====$/); next }
      /^===== / { on = 0 }
      on && /FAIL|not ok|[Ee]rror/ { sub(/^[[:space:]]+/, ""); print; exit }' "$f" 2>/dev/null)
    [ -n "$l" ] && { printf '%s' "${l:0:300}"; return 0; }
  done < <(ls -t "$b"/*/selection-gate/baseline-run.txt 2>/dev/null | head -n "$max")
  return 1
}

ddm_act() {
  local h="${1:-}" slug="${2:-}" s="${3:-}" main="${4:-}" fr="${5:--}" ng="${6:--}" prs="${7:--}" drafts="${8:--}" line="${9:--}" labels="${10:-}"
  local key rc w first text url
  [ -n "$h" ] && [ -n "$slug" ] && [ -n "$s" ] && [[ "$main" =~ ^[0-9a-f]{40}$ ]] || { DDM_RES=ledger-down; return 0; }
  key="$s ${main:0:12}"
  command -v job_ledger_claim >/dev/null 2>&1 || { DDM_RES=ledger-down; return 0; }
  rc=0; job_ledger_claim drain_doctor_main_red "$key" filing 3600 filed >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0) ;;
    3) DDM_RES=already; return 0 ;;
    *) DDM_RES=ledger-down; return 0 ;;
  esac
  if [ "$fr" != "-" ]; then
    first="first recorded red main head ${fr:0:12}"
    if [ "$ng" != "-" ]; then first="$first; newest recorded green main head ${ng:0:12} (the culprit is in ${ng:0:12}..${fr:0:12})"
    else first="$first; no green main head is recorded for it"; fi
  else first="no red main head recorded"; fi
  text="drain-doctor MAIN-RED: $s fails on main ${main:0:12} and held or failed PRs ${prs:0:200} and batches ${drafts:0:120}. Failing line: ${line:0:300}. First bad commit: $first. Filing one fix-main-red hotfix issue. Nothing was paused, reverted or pushed."
  "$h/bin/lane-alert.sh" --severity critical --id "drain-doctor-main-red-${s//[^A-Za-z0-9]/_}-${main:0:12}" drain-doctor "$text" >/dev/null 2>&1 || true
  if ! command -v tracker_create >/dev/null 2>&1 || [ "${DD_GH_LEFT:-0}" -le 0 ] 2>/dev/null; then DDM_RES=file-failed; return 0; fi
  DD_GH_LEFT=$((DD_GH_LEFT - 1))
  w=$(mktemp -d "${TMPDIR:-/tmp}/ddm.XXXXXX") || { DDM_RES=file-failed; return 0; }
  {
    printf '## Main is red on `%s`\n\n' "$s"
    printf -- '- Main head: `%s` (selection-gate baseline store, `state/selection-gate/baseline/`).\n' "$main"
    printf -- '- First bad commit: %s.\n' "$first"
    printf -- '- Failing line: `%s`\n' "${line//\`/\'}"
    printf -- '- PRs held or failed on it: %s\n' "$prs"
    printf -- '- Red merge-queue batches (run ids): %s\n\n' "$drafts"
    printf 'Fix the suite or the code it tests on main. Run `%s` on main before and after the fix. Never weaken the test or raise a ratchet bound.\n\n' "$s"
    printf '<!-- drain-doctor-main-red: %s -->\nFiled by bin/drain-doctor.sh (BH-11225 slice 4).\n' "$key"
  } > "$w/body.md"
  jq -n --arg t "fix-main-red: $s fails on main ${main:0:12}" --rawfile b "$w/body.md" --arg l "$labels" \
    '{title: $t, body: $b, labels: ($l | split(",") | map(select(. != "")))}' > "$w/issue.json" 2>/dev/null \
    || { rm -rf "$w"; DDM_RES=file-failed; return 0; }
  rc=0; TRK_SLUG="$slug" tracker_create "$w/issue.json" "$w/created.json" >/dev/null 2>&1 || rc=$?
  url=$(jq -r '.html_url // empty' "$w/created.json" 2>/dev/null)
  rm -rf "$w"
  if [ "$rc" = 0 ] && [ -n "$url" ]; then
    command -v job_ledger_put >/dev/null 2>&1 && job_ledger_put drain_doctor_main_red "$key" filed "$url" >/dev/null 2>&1
    DDM_RES="sent $url"; return 0
  fi
  DDM_RES=file-failed
}
