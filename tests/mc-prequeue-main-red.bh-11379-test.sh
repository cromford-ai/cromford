#!/bin/bash
# tests/mc-prequeue-main-red.bh-11379-test.sh — BH-11379 W1 (#9557 item 5): a
# pre-queue red is compared with one main-only run on the same main. A suite
# red there too is quarantined (one suite-quarantine row, one repair ticket),
# the gate drops it, and every row parked on it goes back to READY. A suite red
# only with the diff parks the row as before.
# The code: bin/lib/mc-prequeue.d/main-red-split.sh, the drop in
# bin/lib/mc-prequeue.sh, the call in fragment 3500 of bin/merge-conductor.sh.
#
# Part A (the hook file sourced through bin/lib/mc-prequeue.sh; the real
# attempts ledger of bin/lib/mc/locks.sh; the real suite-quarantine-list verb
# behind a stub _jobs_req; the real hub lib sqh_file behind stub
# gh_rest_issue_list / tracker_create):
#   Q1 head red, main run red on the suite        -> on_main, one put, split
#      (the dispatch argv and the run title it reads)
#   Q2 main run green -> diff_only; mixed a,b with b red on main -> a diff, b on
#      main; head red on a, main red on b only -> a diff_only
#   Q3 main run pending -> hold, one dispatch only; deadline / refused dispatch
#      -> diff_only; an older main's store is not used; protected, changed and
#      unread file list -> diff_only with no dispatch
#   Q4 the drop: quarantined -> proceed + PQ_QDROP; partial; near misses (.bak,
#      another repo's row, truncated list, unreadable list, protected suite);
#      one list read per tick
#   Q5 3 PRs on one suite red on main -> exactly 1 put, 1 repair issue, the 2
#      parked rows back to READY and the asking row not parked; again -> 0 more
#   Q6 a diff-only red keeps `prequeue-red: <suites> on main <m12> — …`, and
#      br_ladder_class / dd_cause_of still read prequeue-red
#   Q7 `prequeue-requeue: …` is no ladder class, no drain-doctor prequeue-red,
#      and not resolver-owned
#   Q8 each knob at 0 = the path before BH-11379
# Part B (the WHOLE bin/merge-conductor.sh, the BH-9694 fixture):
#   E1 a cached red on tests/a.sh, the main store red on it -> no BLOCKED_HUMAN,
#      ready-why prequeue-pending, 1 quarantine POST, the parked #42 -> READY
#   E2 the next tick, the list holds tests/a.sh -> #41 enqueued
#   E3 the main store green on it -> BLOCKED_HUMAN prequeue-red (today's path)
#   E4 no store -> one main-only dispatch with pr=0 head=main, held
# Run: HARNESS_TEST_SANDBOX=1 bash tests/mc-prequeue-main-red.bh-11379-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "ok: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: prequeue-main-red-11379: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v git >/dev/null || { echo "git missing — skipping"; exit 0; }
HOOK_REL=bin/lib/mc-prequeue.d/main-red-split.sh
[ -r "$DIR/$HOOK_REL" ] && ok "the hook file exists" || bad "missing $HOOK_REL"

HSLUG=example-org/demo-harness
MAIN=$(printf '1%.0s' $(seq 40))
MOLD=$(printf '2%.0s' $(seq 40))
HD=$(printf 'a%.0s' $(seq 40))

# ============================================================================
# Part A — the hook file, sourced. Own subshell; exits its fail count.
# ============================================================================
(
  A="$T/a"; R="$A/h"; FXD="$A/fx"; FB="$A/fakebin"
  mkdir -p "$R/bin/lib/mc-prequeue.d" "$R/bin/lib/mc" "$R/bin/jobs-client.d" "$R/catalog" "$FXD" "$FB"
  ( cd "$DIR" && scratch_install_closure bin/lib/mc/locks.sh "$R" >/dev/null ) || exit 91
  ( cd "$DIR" && for f in bin/lib/mc-prequeue.sh bin/lib/mc-prequeue.d/*.sh bin/lib/test-protected.sh bin/lib/suite-quarantine-hub.sh; do
      scratch_install_closure "$f" "$R" >/dev/null || exit 1; done ) || exit 92
  cp "$DIR/bin/jobs-client.d/bh-9697-suite-quarantine-list.sh" "$R/bin/jobs-client.d/" || exit 92
  : > "$R/catalog/test-quarantine-protected.txt"
  # The jobs-client stub: the REAL list verb over a stub _jobs_req (list.json,
  # rc from list-rc); a put appends an active row to list.json (rc from put-rc);
  # an issue link sets repair_issue.
  cat > "$R/bin/jobs-client.sh" <<EOF
#!/bin/bash
FXD="$FXD"
case "\$1" in
  suite-quarantine-list)
    echo "\$2" >> "\$FXD/list-calls"
    _jobs_req() { [ "\$(cat "\$FXD/list-rc" 2>/dev/null || echo 0)" = 0 ] || return 1
      # The worker filters by repo (?repo=): the rows belong to $HSLUG only.
      case "\$2" in *"repo=${HSLUG//\//%2F}&"*) cat "\$FXD/list.json" 2>/dev/null || echo '{"rows":[],"truncated":false}' ;; *) echo '{"rows":[],"truncated":false}' ;; esac; }
    . "$R/bin/jobs-client.d/bh-9697-suite-quarantine-list.sh" || exit 1
    jc_verb_suite_quarantine_list "\$2"; exit \$? ;;
  suite-quarantine-put)
    printf '%s\n' "\$2" >> "\$FXD/puts.jsonl"
    rc=\$(cat "\$FXD/put-rc" 2>/dev/null || echo 0); [ "\$rc" = 0 ] || exit "\$rc"
    [ -s "\$FXD/list.json" ] || echo '{"rows":[],"truncated":false}' > "\$FXD/list.json"
    jq --argjson b "\$2" '.rows += [{suite: \$b.suite, repair_issue: null, main_sha_red: \$b.main_sha_red, created_at: "2026-12-05T00:00:00Z", repo: \$b.repo}]' "\$FXD/list.json" > "\$FXD/l.tmp" && mv "\$FXD/l.tmp" "\$FXD/list.json"
    exit 0 ;;
  suite-quarantine-issue)
    printf '%s\n' "\$2" >> "\$FXD/links"
    jq --argjson b "\$2" '.rows |= map(if .suite == \$b.suite then .repair_issue = \$b.repair_issue else . end)' "\$FXD/list.json" > "\$FXD/l.tmp" && mv "\$FXD/l.tmp" "\$FXD/list.json"
    echo '{"updated":1}' ;;
esac
EOF
  cat > "$FB/gh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$FXD/dispatch.txt"
exit "\$(cat "$FXD/gh-rc" 2>/dev/null || echo 0)"
EOF
  chmod +x "$FB/gh"
  export PATH="$FB:$PATH" HARNESS="$R" H="$R" HARNESS_TEST_SANDBOX=1
  unset MC_PREQUEUE_MAIN_SPLIT MC_PREQUEUE_QUARANTINE_READ MC_PREQUEUE_RERUN MC_PREQUEUE_DEADLINE_S SUITE_QUARANTINE_MAX_NEW MC_TICK_ID MC_TICK_DIR
  MC_H="$R"; MC_STATE_DIR="$R/state/merge-conductor"; MC_ATTEMPTS="$FXD/attempts"; MC_ROWS="$FXD/rows.tsv"
  # shellcheck source=bin/lib/mc/locks.sh
  . "$R/bin/lib/mc/locks.sh" || exit 93
  lane_knob() { [ -f "$FXD/knob.$2" ] && cat "$FXD/knob.$2"; return 0; }
  mc_log() { printf '%s\n' "$*" >> "$FXD/log"; }
  mc_safe_name() { printf '%s' "${1//[^A-Za-z0-9._-]/_}"; }
  mc_pr_files() { [ -s "$FXD/files" ] && cat "$FXD/files"; }
  mc_transition() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" >> "$FXD/transitions"; }
  gh_rest_issue_list() { cat "$FXD/issues.json" 2>/dev/null || echo '[]'; }
  tracker_load() { return 0; }
  tracker_create() { echo "$TRK_SLUG" >> "$FXD/created"; printf '{"number":%s}\n' "$((900 + $(grep -c . "$FXD/created")))" > "$2"; }
  # shellcheck source=bin/lib/mc-prequeue.sh
  . "$R/bin/lib/mc-prequeue.sh" || exit 94
  # The run reader: the test writes the parsed line pq_read_run would print.
  pq_read_run() { printf '%s|%s\n' "$2" "${PQ_RUN_FLOOR:-}" >> "$FXD/reads"; cat "$FXD/run-result" 2>/dev/null; return 0; }
  F=0; no() { F=$((F+1)); echo "FAIL: prequeue-main-red-11379: $1"; }
  yes() { echo "ok: $1"; }
  n() { if [ -f "$1" ]; then grep -c -- "${2:-.}" "$1"; else echo 0; fi; }
  reset() {
    scratch_rm "$FXD"; scratch_rm "$R/state"; mkdir -p "$FXD" "$MC_STATE_DIR"; : > "$MC_ATTEMPTS"
    printf 'bin/x.sh\n' > "$FXD/files"
    unset PQ_SPLIT PQ_ON_MAIN PQ_DIFF_ONLY PQ_SPLIT_WHY PQ_QDROP MC_TICK_ID MC_TICK_DIR
  }
  split() { # split <suites> [main] [num] — one split call
    declare -F pq_main_red_split >/dev/null || { PQ_SPLIT=undefined; return 127; }
    pq_main_red_split "$HSLUG" "${2:-$MAIN}" "$1" "${3:-41}" "https://github.com/$HSLUG/pull/${3:-41}" "$HD"
  }
  store() { awk '{print $1"="$2}' "$MC_STATE_DIR/prequeue/main_${HSLUG//\//_}_${1:-$MAIN}" 2>/dev/null | paste -sd' ' -; }

  # Q3 first (the dispatch): no store, a pending main run.
  reset; split tests/a.sh
  [ "${PQ_SPLIT:-}" = hold ] && [[ "${PQ_SPLIT_WHY:-}" == *"main-only run on main ${MAIN:0:12}"* ]] \
    && yes "Q3 no main verdict yet: hold, the why names the main" || no "Q3 hold (split '${PQ_SPLIT:-}' why '${PQ_SPLIT_WHY:-}')"
  D=$(cat "$FXD/dispatch.txt" 2>/dev/null)
  [ "$D" = "workflow run prequeue-gate.yml -R $HSLUG --ref main -f pr=0 -f head=$MAIN -f main=$MAIN -f suites=tests/a.sh" ] \
    && yes "Q3 one main-only dispatch: pr=0, head=main, the red suite" || no "Q3 dispatch argv '$D'"
  [ "$(n "$MC_ATTEMPTS" "^pqmain $HSLUG $MAIN$")" = 1 ] && yes "Q3 attempt row pqmain <slug> <main>" || no "Q3 attempts $(cat "$MC_ATTEMPTS")"
  split tests/a.sh; split tests/a.sh "$MAIN" 42
  [ "$(n "$FXD/dispatch.txt")" = 1 ] && [ "${PQ_SPLIT:-}" = hold ] \
    && yes "Q3 pending: held again, no second dispatch (another PR too)" || no "Q3 dispatches $(n "$FXD/dispatch.txt")"
  RD=$(tail -1 "$FXD/reads" 2>/dev/null); AT=$(awk '{print $2}' "$MC_STATE_DIR/prequeue/main_${HSLUG//\//_}_$MAIN.run" 2>/dev/null)
  [ "${RD%%|*}" = "prequeue pr=0 head=$MAIN main=$MAIN" ] && [ -n "$AT" ] && [ "${RD##*|}" = "$AT" ] \
    && yes "Q3 the reader asks the exact main-only title, floored at the dispatch" || no "Q3 read '$RD' at '$AT'"

  # Q1 — the run finished red on the suite: on_main, one put.
  echo "red 77 tests/a.sh" > "$FXD/run-result"; split tests/a.sh
  [ "${PQ_SPLIT:-}" = split ] && [ "${PQ_ON_MAIN:-}" = tests/a.sh ] && [ -z "${PQ_DIFF_ONLY:-}" ] \
    && yes "Q1 red on head and on main: on_main" || no "Q1 (split '${PQ_SPLIT:-}' on '${PQ_ON_MAIN:-}' diff '${PQ_DIFF_ONLY:-}' log $(cat "$FXD/log"))"
  [ "$(n "$FXD/puts.jsonl")" = 1 ] && [ "$(jq -r .suite "$FXD/puts.jsonl")" = tests/a.sh ] \
    && [ "$(jq -r .main_sha_red "$FXD/puts.jsonl")" = "$MAIN" ] && [[ "$(jq -r .reason "$FXD/puts.jsonl")" == prequeue-main-red:* ]] \
    && yes "Q1 one suite-quarantine put: suite, main_sha_red, reason prequeue-main-red" || no "Q1 puts $(cat "$FXD/puts.jsonl" 2>/dev/null)"
  [ "$(store)" = "tests/a.sh=red" ] && [ ! -e "$MC_STATE_DIR/prequeue/main_${HSLUG//\//_}_$MAIN.run" ] \
    && yes "Q1 the store holds the verdict, the run is settled" || no "Q1 store '$(store)'"
  [ "$(n "$FXD/log" "PREQUEUE_MAIN_SPLIT head=${HD:0:12} main=${MAIN:0:12} on_main=tests/a.sh diff_only=-")" = 1 ] \
    && yes "Q1 one PREQUEUE_MAIN_SPLIT line" || no "Q1 split line (log $(cat "$FXD/log"))"

  # Q2 — main green; mixed; red on another suite only.
  reset; mkdir -p "$MC_STATE_DIR/prequeue"; printf 'pending %s tests/a.sh\n' "$(date +%s)" > "$MC_STATE_DIR/prequeue/main_${HSLUG//\//_}_$MAIN.run"
  echo "green 78 -" > "$FXD/run-result"; split tests/a.sh
  [ "${PQ_SPLIT:-}" = split ] && [ -z "${PQ_ON_MAIN:-}" ] && [ "${PQ_DIFF_ONLY:-}" = tests/a.sh ] && [ "$(n "$FXD/puts.jsonl")" = 0 ] \
    && yes "Q2 main green: diff_only, no put" || no "Q2 green (split '${PQ_SPLIT:-}' on '${PQ_ON_MAIN:-}' diff '${PQ_DIFF_ONLY:-}')"
  reset; echo "red 79 tests/b.sh" > "$FXD/run-result"; split tests/a.sh,tests/b.sh; split tests/a.sh,tests/b.sh
  [ "${PQ_ON_MAIN:-}" = tests/b.sh ] && [ "${PQ_DIFF_ONLY:-}" = tests/a.sh ] && [ "$(n "$FXD/puts.jsonl")" = 1 ] \
    && yes "Q2 mixed: b on main, a diff only" || no "Q2 mixed (on '${PQ_ON_MAIN:-}' diff '${PQ_DIFF_ONLY:-}')"
  reset; echo "red 80 tests/b.sh" > "$FXD/run-result"
  mkdir -p "$MC_STATE_DIR/prequeue"; printf 'pending %s tests/a.sh\n' "$(date +%s)" > "$MC_STATE_DIR/prequeue/main_${HSLUG//\//_}_$MAIN.run"
  split tests/a.sh
  [ "${PQ_DIFF_ONLY:-}" = tests/a.sh ] && [ -z "${PQ_ON_MAIN:-}" ] && [ "$(store)" = "tests/a.sh=green" ] \
    && yes "Q2 head red on a, main red on b only: a diff_only" || no "Q2 other suite (diff '${PQ_DIFF_ONLY:-}' store '$(store)')"

  # Q3 — the exits that never quarantine on missing evidence.
  reset; echo 0 > "$FXD/knob.MC_PREQUEUE_DEADLINE_S"; split tests/a.sh; split tests/a.sh
  [ "${PQ_SPLIT:-}" = split ] && [ "${PQ_DIFF_ONLY:-}" = tests/a.sh ] && [ "$(store)" = "tests/a.sh=cnr" ] && [ "$(n "$FXD/puts.jsonl")" = 0 ] \
    && yes "Q3 a run past its deadline: could-not-run, diff_only" || no "Q3 deadline (split '${PQ_SPLIT:-}' diff '${PQ_DIFF_ONLY:-}' store '$(store)')"
  reset; echo 1 > "$FXD/gh-rc"; split tests/a.sh
  [ "${PQ_SPLIT:-}" = split ] && [ "${PQ_DIFF_ONLY:-}" = tests/a.sh ] && [ "$(store)" = "tests/a.sh=cnr" ] \
    && yes "Q3 a refused dispatch: could-not-run, diff_only" || no "Q3 refused (split '${PQ_SPLIT:-}' store '$(store)')"
  reset; mkdir -p "$MC_STATE_DIR/prequeue"; echo "tests/a.sh red" > "$MC_STATE_DIR/prequeue/main_${HSLUG//\//_}_$MOLD"; split tests/a.sh
  [ "${PQ_SPLIT:-}" = hold ] && [ "$(n "$FXD/puts.jsonl")" = 0 ] && yes "Q3 an older main's verdict is not used" || no "Q3 older main (split '${PQ_SPLIT:-}')"
  reset; split "tests/x-lint.sh,tests/y-ratchet.sh"
  [ "${PQ_SPLIT:-}" = split ] && [ "${PQ_DIFF_ONLY:-}" = "tests/x-lint.sh,tests/y-ratchet.sh" ] && [ "$(n "$FXD/dispatch.txt")" = 0 ] \
    && yes "Q3 protected suites: diff_only, no main run" || no "Q3 protected (split '${PQ_SPLIT:-}' diff '${PQ_DIFF_ONLY:-}')"
  reset; printf 'tests/a.sh\nbin/x.sh\n' > "$FXD/files"; split tests/a.sh
  [ "${PQ_DIFF_ONLY:-}" = tests/a.sh ] && [ "$(n "$FXD/dispatch.txt")" = 0 ] && yes "Q3 a suite the diff changes: diff_only" || no "Q3 changed"
  reset; rm -f "$FXD/files"; split tests/a.sh
  [ "${PQ_DIFF_ONLY:-}" = tests/a.sh ] && [ "$(n "$FXD/dispatch.txt")" = 0 ] && yes "Q3 an unread file list: diff_only" || no "Q3 unread files"

  # Q4 — the drop.
  row() { jq -cn --arg s "$1" --arg m "${2:-$MAIN}" '{suite: $s, repair_issue: null, main_sha_red: $m, created_at: "2026-12-05T00:00:00Z"}'; }
  lst() { local r=() s; for s in "$@"; do r+=("$(row "$s")"); done; printf '{"rows":[%s],"truncated":%s}\n' "$(IFS=,; echo "${r[*]}")" "${TRUNC:-false}" > "$FXD/list.json"; }
  drop() { PQ_VERDICT=red; PQ_SUITES="$1"; PQ_QDROP=""; declare -F pq_quarantine_drop >/dev/null || return 127; pq_quarantine_drop "${2:-$HSLUG}"; }
  reset; lst tests/a.sh; drop tests/a.sh
  [ "$PQ_VERDICT" = proceed ] && [ "$PQ_QDROP" = tests/a.sh ] && [ -z "$PQ_SUITES" ] \
    && yes "Q4 every red suite quarantined: proceed, PQ_QDROP" || no "Q4 drop (verdict $PQ_VERDICT drop '${PQ_QDROP:-}')"
  [ "$(n "$FXD/log" "PREQUEUE_QUARANTINE_DROP dropped=tests/a.sh left=- verdict=proceed")" = 1 ] && yes "Q4 one DROP line" || no "Q4 drop line"
  reset; lst tests/a.sh; drop tests/a.sh,tests/b.sh
  [ "$PQ_VERDICT" = red ] && [ "$PQ_SUITES" = tests/b.sh ] && [ "$PQ_QDROP" = tests/a.sh ] && yes "Q4 partial: red on the rest" || no "Q4 partial ($PQ_VERDICT '$PQ_SUITES')"
  reset; lst tests/a.sh.bak; drop tests/a.sh
  [ "$PQ_VERDICT" = red ] && [ -z "$PQ_QDROP" ] && yes "Q4 near miss tests/a.sh.bak: no drop" || no "Q4 .bak"
  reset; lst tests/a.sh; drop tests/a.sh.bak
  [ "$PQ_VERDICT" = red ] && yes "Q4 near miss: a red tests/a.sh.bak, tests/a.sh quarantined: no drop" || no "Q4 prefix"
  reset; lst tests/a.sh; drop tests/a.sh example-org/other
  [ "$PQ_VERDICT" = red ] && [ "$(tail -1 "$FXD/list-calls")" = example-org/other ] && yes "Q4 the list asked is the PR's repo" || no "Q4 repo"
  reset; TRUNC=true lst tests/a.sh; drop tests/a.sh
  [ "$PQ_VERDICT" = red ] && yes "Q4 a truncated list drops nothing" || no "Q4 truncated"
  reset; lst tests/a.sh; echo 1 > "$FXD/list-rc"; drop tests/a.sh
  [ "$PQ_VERDICT" = red ] && yes "Q4 an unreadable list drops nothing" || no "Q4 unreadable"
  reset; lst tests/x-lint.sh; drop tests/x-lint.sh
  [ "$PQ_VERDICT" = red ] && yes "Q4 a protected suite is never dropped" || no "Q4 protected"
  reset; export MC_TICK_ID=t1 MC_TICK_DIR="$FXD/tick"; lst tests/a.sh; drop tests/a.sh; drop tests/a.sh
  [ "$PQ_VERDICT" = proceed ] && [ "$(n "$FXD/list-calls")" = 1 ] && yes "Q4 one list read per tick and repo" || no "Q4 memo (calls $(n "$FXD/list-calls"))"
  unset MC_TICK_ID MC_TICK_DIR
  # The drop is wired into the gate: a cached red on a quarantined suite proceeds.
  reset; lst tests/a.sh
  ( P=bh; PQ_P=$(pq_key "$HSLUG" 41 "$HD" "$MAIN"); pq_cache_put "$PQ_P" red "$(date +%s)" 9 tests/a.sh
    mc_rest_var() { printf -v "$1" '{"sha":"%s"}' "$MAIN"; }
    pq_restamp() { :; }; pq_mignum_wanted() { return 1; }; pq_clash_wanted() { return 1; }; pq_fastlint_wanted() { return 1; }
    pq_hotfix_skip() { return 1; }; pq_status_gate() { echo "$PQ_VERDICT $PQ_QDROP" >> "$FXD/status"; }
    MC_PREQUEUE_CALL_BUDGET_S=0 pq_gate "$HSLUG" 41 u "$HD" main >/dev/null; echo "$PQ_VERDICT" > "$FXD/gate" )
  [ "$(cat "$FXD/gate" 2>/dev/null)" = proceed ] && [ "$(cat "$FXD/status" 2>/dev/null)" = "proceed tests/a.sh" ] \
    && yes "Q4 pq_gate: a cached red on a quarantined suite answers proceed (status says why)" \
    || no "Q4 pq_gate (gate '$(cat "$FXD/gate" 2>/dev/null)' status '$(cat "$FXD/status" 2>/dev/null)' log $(tail -3 "$FXD/log"))"

  # Q5 — three PRs on one suite red on main.
  reset; : > "$FXD/list.json"; rm -f "$FXD/list.json"
  M12=${MAIN:0:12}
  {
    printf '%s#41\tBLOCKED_HUMAN\t1\t%s\t%s\t-\tprequeue-red: tests/a.sh on main %s — the head merged onto current main fails them\tu41\n' "$HSLUG" "$HD" "$HD" "$M12"
    printf '%s#42\tBLOCKED_HUMAN\t1\t%s\t%s\t-\tprequeue-red: tests/a.sh on main %s — the head merged onto current main fails them\tu42\n' "$HSLUG" "$HD" "$HD" "$M12"
    printf '%s#44\tBLOCKED_HUMAN\t1\t%s\t%s\t-\tprequeue-red: tests/a.sh,tests/b.sh on main %s — x\tu44\n' "$HSLUG" "$HD" "$HD" "$M12"
    printf 'example-org/other#45\tBLOCKED_HUMAN\t1\t%s\t%s\t-\tprequeue-red: tests/a.sh on main %s — x\tu45\n' "$HD" "$HD" "$M12"
    printf '%s#46\tBLOCKED_HUMAN\t1\t%s\t%s\t-\tred-twice: tests/a.sh\tu46\n' "$HSLUG" "$HD" "$HD"
  } > "$MC_ROWS"
  mkdir -p "$MC_STATE_DIR/prequeue"; echo "tests/a.sh red" > "$MC_STATE_DIR/prequeue/main_${HSLUG//\//_}_$MAIN"
  split tests/a.sh "$MAIN" 43
  declare -F pq_rerun_quarantined >/dev/null && [ -n "${PQ_ON_MAIN:-}" ] && pq_rerun_quarantined "$HSLUG"
  [ "$(n "$FXD/puts.jsonl")" = 1 ] && yes "Q5 exactly 1 quarantine put" || no "Q5 puts $(n "$FXD/puts.jsonl")"
  [ "$(n "$FXD/created")" = 1 ] && [ "$(jq -r '.rows[0].repair_issue' "$FXD/list.json" 2>/dev/null)" = 901 ] \
    && yes "Q5 exactly 1 repair issue, linked to the row" || no "Q5 issues $(n "$FXD/created") list $(cat "$FXD/list.json" 2>/dev/null)"
  TR=$(cut -f1,2,3 "$FXD/transitions" 2>/dev/null)
  EXP=$(printf '%s#41\tREADY\tprequeue-requeue: tests/a.sh quarantined (red on main %s)\n%s#42\tREADY\tprequeue-requeue: tests/a.sh quarantined (red on main %s)' "$HSLUG" "$M12" "$HSLUG" "$M12")
  [ "$TR" = "$EXP" ] && yes "Q5 the 2 parked rows on the suite -> READY; #44 (b not quarantined), #45 (other repo), #46 (other reason) untouched" \
    || no "Q5 transitions '$TR'"
  [ "${PQ_SPLIT:-}" = split ] && [ -z "${PQ_DIFF_ONLY:-}" ] && yes "Q5 the asking PR #43 is not parked (no diff-only suite)" || no "Q5 #43 (diff '${PQ_DIFF_ONLY:-}')"
  [ "$(n "$FXD/log" "PREQUEUE_RERUN head=${HD:0:12} suites=tests/a.sh main=$M12")" = 2 ] && yes "Q5 two RERUN lines" || no "Q5 rerun lines"
  split tests/a.sh "$MAIN" 47; pq_rerun_quarantined "$HSLUG"
  [ "$(n "$FXD/puts.jsonl")" = 1 ] && [ "$(n "$FXD/created")" = 1 ] && [ "$(n "$FXD/transitions")" = 2 ] \
    && yes "Q5 a fourth PR on the same suite and main: 0 more puts, issues or re-runs" || no "Q5 again (puts $(n "$FXD/puts.jsonl") created $(n "$FXD/created") tr $(n "$FXD/transitions"))"
  printf '[{"number":555,"state":"open","body":"<!-- harness-suite-quarantine: tests/c.sh -->"}]' > "$FXD/issues.json"
  echo "tests/c.sh red" >> "$MC_STATE_DIR/prequeue/main_${HSLUG//\//_}_$MAIN"; split tests/c.sh "$MAIN" 48
  [ "$(n "$FXD/created")" = 1 ] && grep -q '"repair_issue":555' "$FXD/links" && yes "Q5 an open issue with the marker is reused, not filed again" || no "Q5 marker reuse ($(cat "$FXD/links"))"
  reset; mkdir -p "$MC_STATE_DIR/prequeue"; printf 'tests/a.sh red\ntests/b.sh red\n' > "$MC_STATE_DIR/prequeue/main_${HSLUG//\//_}_$MAIN"
  echo 1 > "$FXD/knob.SUITE_QUARANTINE_MAX_NEW"; split tests/a.sh,tests/b.sh
  [ "$(n "$FXD/puts.jsonl")" = 0 ] && [ "${PQ_DIFF_ONLY:-}" = tests/a.sh,tests/b.sh ] && yes "Q5 over SUITE_QUARANTINE_MAX_NEW: none put, diff_only" || no "Q5 cap"
  reset; mkdir -p "$MC_STATE_DIR/prequeue"; echo "tests/a.sh red" > "$MC_STATE_DIR/prequeue/main_${HSLUG//\//_}_$MAIN"
  echo 1 > "$FXD/put-rc"; split tests/a.sh
  [ "${PQ_DIFF_ONLY:-}" = tests/a.sh ] && [ -z "${PQ_ON_MAIN:-}" ] && [ "$(n "$MC_ATTEMPTS" '^pqmq ')" = 0 ] \
    && yes "Q5 a failed put: left to the PR's red, no mark" || no "Q5 put failed (diff '${PQ_DIFF_ONLY:-}')"

  # Q6 / Q7 — the reason readers.
  ( . "$DIR/bin/lib/br/ladder.sh" >/dev/null 2>&1 || exit 9
    W="prequeue-red: tests/a.sh on main $MAIN — the head merged onto current main fails them"
    [ "$(br_ladder_class "${W%%:*}")" = prequeue-red ] || exit 1
    [ -z "$(br_ladder_class prequeue-requeue)" ] || exit 2 ); RC=$?
  [ "$RC" = 0 ] && yes "Q6/Q7 br_ladder_class: prequeue-red stays, prequeue-requeue is no class" || no "Q6/Q7 ladder rc $RC"
  ( . "$DIR/bin/lib/drain-doctor.sh" >/dev/null 2>&1 || exit 9
    [ "$(dd_cause_of "prequeue-red: tests/a.sh on main x")" = prequeue-red ] || exit 1
    [ "$(dd_cause_of "prequeue-requeue: tests/a.sh quarantined (red on main x)")" != prequeue-red ] || exit 2 ); RC=$?
  [ "$RC" = 0 ] && yes "Q6/Q7 dd_cause_of: prequeue-red stays, prequeue-requeue is not prequeue-red" || no "Q6/Q7 drain-doctor rc $RC"
  ( grep -n '^mc_resolver_owns()' -A20 "$DIR/bin/lib/mc/classify.sh" | sed -n '2,$p' | sed '/^[0-9]*-}/q' | sed 's/^[0-9]*-//' > "$FXD/own.sh"
    printf 'mc_resolver_owns() {\n' | cat - "$FXD/own.sh" > "$FXD/own2.sh"; . "$FXD/own2.sh" || exit 9
    mc_resolver_owns "prequeue-red: tests/a.sh" || exit 1
    ! mc_resolver_owns "prequeue-requeue: tests/a.sh quarantined" || exit 2 ); RC=$?
  [ "$RC" = 0 ] && yes "Q7 prequeue-requeue is not resolver-owned (no fix round)" || no "Q7 resolver-owns rc $RC"

  # Q8 — the knobs at 0.
  reset; mkdir -p "$MC_STATE_DIR/prequeue"; echo "tests/a.sh red" > "$MC_STATE_DIR/prequeue/main_${HSLUG//\//_}_$MAIN"
  echo 0 > "$FXD/knob.MC_PREQUEUE_MAIN_SPLIT"; split tests/a.sh
  [ "${PQ_SPLIT:-}" = off ] && [ "${PQ_DIFF_ONLY:-}" = tests/a.sh ] && [ "$(n "$FXD/puts.jsonl")" = 0 ] && [ "$(n "$FXD/dispatch.txt")" = 0 ] \
    && yes "Q8 MC_PREQUEUE_MAIN_SPLIT=0: off, the whole red is the PR's" || no "Q8 split off (split '${PQ_SPLIT:-}')"
  reset; lst tests/a.sh; echo 0 > "$FXD/knob.MC_PREQUEUE_QUARANTINE_READ"; drop tests/a.sh
  [ "$PQ_VERDICT" = red ] && [ "$(n "$FXD/list-calls")" = 0 ] && yes "Q8 MC_PREQUEUE_QUARANTINE_READ=0: no read, no drop" || no "Q8 drop off"
  reset; lst tests/a.sh
  printf '%s#41\tBLOCKED_HUMAN\t1\t%s\t%s\t-\tprequeue-red: tests/a.sh on main x — y\tu\n' "$HSLUG" "$HD" "$HD" > "$MC_ROWS"
  echo 0 > "$FXD/knob.MC_PREQUEUE_RERUN"; pq_rerun_quarantined "$HSLUG"
  [ "$(n "$FXD/transitions")" = 0 ] && yes "Q8 MC_PREQUEUE_RERUN=0: no re-run" || no "Q8 rerun off"
  rm -f "$FXD/knob.MC_PREQUEUE_RERUN"; pq_rerun_quarantined "$HSLUG"
  [ "$(n "$FXD/transitions")" = 1 ] && yes "Q8 control: the knob on re-runs" || no "Q8 control"

  echo "part A: $F failed"
  exit "$F"
)
PA=$?; FAIL=$((FAIL + PA))

# ============================================================================
# Part B — the WHOLE bin/merge-conductor.sh (the BH-9694 fixture).
# ============================================================================
# shellcheck source=tests/lib/gh-list-bridge.sh
. "$DIR/tests/lib/gh-list-bridge.sh" || exit 1
# shellcheck source=tests/lib/verdict-fixture.sh
. "$DIR/tests/lib/verdict-fixture.sh" || exit 1
vpf_export || exit 1
NOW=$(date +%s)
SLUG=example-org/demo-harness
U="https://github.com/$SLUG/pull"
NUM=41
export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.email t@example.com
git config --global user.name  t
git config --global init.defaultBranch main
git config --global commit.gpgsign false
S="$T/seed"; git init -q "$S"
printf 'one\n' > "$S/x.txt"; git -C "$S" add -A; git -C "$S" commit -qm A; MA=$(git -C "$S" rev-parse HEAD)
echo y > "$S/y.txt"; git -C "$S" add -A; git -C "$S" commit -qm head; HNEW=$(git -C "$S" rev-parse HEAD)

export HARNESS="$T/h"
mkdir -p "$T/h/bin/lib" "$T/h/logs" "$T/h/state" "$T/h/flags" "$T/h/locks" "$T/h/builds" \
         "$T/h/env" "$T/h/tmp" "$T/fakebin" "$T/repos" "$T/h/tests" "$T/h/catalog"
cat > "$T/h/bin/lib/ticket-ownership.sh" <<EOF
to_lane_hold() { return 1; }
to_lane_lead_fence() { TO_LEAD_CLEARED=0; return 1; }
to_lead_merge_hold() { return 1; }
EOF
cat > "$T/h/bin/lib/block-gate.sh" <<EOF
bg_enforce() { return 0; }
bg_scan_read() { return 0; }
bg_scan() { return 0; }
bg_why() { echo "BLOCK by operator"; }
bg_reason() { echo "BLOCK by operator"; }
bg_refuse() { return 0; }
EOF
: > "$T/h/bin/lib/pr-snapshot.sh"
scratch_install_closure bin/merge-conductor.sh "$T/h" >/dev/null || exit 1
scratch_install_closure bin/jobs-client.sh "$T/h" >/dev/null || exit 1
for v in put list issue; do scratch_install_closure "bin/jobs-client.d/bh-9697-suite-quarantine-$v.sh" "$T/h" >/dev/null || exit 1; done
scratch_install_closure bin/test-impact.sh "$T/h" >/dev/null || exit 1
for f in bin/lib/mc-prequeue.d/*.sh bin/merge-conductor.d/*.sh bin/lib/test-protected.sh bin/lib/suite-quarantine-hub.sh bin/lib/gh-rest-list.sh; do
  ( cd "$DIR" && scratch_install_closure "$f" "$T/h" >/dev/null ) || bad "setup: cannot install $f"
done
: > "$T/h/catalog/test-quarantine-protected.txt"
mkdir -p "$T/h/bin/lib/mc-prequeue.d"
cat > "$T/h/bin/lib/mc-prequeue.d/zz-test-red-comment.sh" <<EOF
pq_red_comment() { printf '%s\n' "\$*" >> "$T/red-comment.txt"; }
EOF
scratch_rm "$T/h/bin/lib/gh-limit-logger.sh"
cp "$DIR/bin/fleet-conf.sh" "$T/h/bin/" || exit 1
cp "$DIR/tests/lib/rest-emit.sh" "$T/fakebin/restpr" && chmod +x "$T/fakebin/restpr" || exit 1
for s in agent-call beat deploy-request pre-arm-guards codegraph-ensure; do printf '#!/bin/bash\nexit 0\n' > "$T/h/bin/$s.sh"; chmod +x "$T/h/bin/$s.sh"; done
printf '#!/bin/bash\necho "[lane-alert] $*" >> "%s/h/logs/ALERTS.log"\n' "$T" > "$T/h/bin/lane-alert.sh"; chmod +x "$T/h/bin/lane-alert.sh"
printf 'harness %s - - 2 box-h\n' "$SLUG" > "$T/h/fleet.conf"; export FLEET_CONF="$T/h/fleet.conf"
: > "$T/h/env/global.env"
for s in a other; do printf '#!/bin/bash\nexit 0\n' > "$T/h/tests/$s.sh"; done
printf 'tests/a.sh\tdocs/\ntests/other.sh\tdocs/\n' > "$T/map"
REC="$T/h/builds/pool-harness-BH-20-202610050001"; mkdir -p "$REC"
MGFY_YML=$(printf 'queue_rules:\n  - name: default\n    merge_method: squash\n' | base64 | tr -d '\n')
MCD="$T/h/state/merge-conductor"

cat > "$T/fakebin/gh" <<EOF
#!/bin/bash
N=$NUM; HD=\$(cat "$T/head"); MN=\$(cat "$T/main")
printf '%s\n' "\$*" >> "$T/gh-all.log"
case "\$*" in
  *"auth token"*) echo faketoken-fixture ;;
  *"api rate_limit"*) echo '{"resources":{"core":{"remaining":5000,"limit":5000,"reset":2000000000},"graphql":{"remaining":5000,"limit":5000,"reset":2000000000}}}' ;;
  "workflow run prequeue-gate.yml"*) printf '%s\n' "\$*" >> "$T/dispatch.txt"; exit 0 ;;
  *"api -i -X GET repos/$SLUG/actions/workflows/prequeue-gate.yml/runs?"*) restpr --raw 200 '{"workflow_runs":[]}' ;;
  *"api -i -X GET repos/$SLUG/actions/workflows/prequeue-gate.yml"|*"api -i -X GET repos/$SLUG/actions/workflows/prequeue-gate.yml "*)
    restpr --raw 200 '{"id":5,"path":".github/workflows/prequeue-gate.yml"}' ;;
  *"api -i -X GET repos/$SLUG/commits/main"|*"api -i -X GET repos/$SLUG/commits/main "*) restpr --raw 200 "{\"sha\":\"\$MN\"}" ;;
  *"api -i -X GET repos/$SLUG/compare/"*) restpr --raw 200 '{"status":"ahead","ahead_by":1}' ;;
  *"api -i -X GET repos/$SLUG/rulesets"*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/$SLUG/contents/.mergify.yml"*) restpr --raw 200 '{"content":"$MGFY_YML"}' ;;
  *"actions/runs?head_sha="*) restpr --raw 200 '{"workflow_runs":[{"id":1,"name":"CI","status":"completed","conclusion":"success","run_started_at":"2026-10-05T01:00:00Z"}]}' ;;
  *"check-runs?check_name="*) restpr --raw 200 '{"check_runs":[{"name":"Build + Unit tests","status":"completed","conclusion":"success","started_at":"2026-10-05T01:00:00Z"}]}' ;;
  *"api -i -X GET repos/"*"/commits/"*"/check-runs"*) restpr --raw 200 '{"total_count":1,"check_runs":[{"name":"Build + Unit tests","status":"completed","conclusion":"success","started_at":"2026-10-05T01:00:00Z"}]}' ;;
  *"api -i -X POST repos/$SLUG/issues/\$N/comments -f body=@mergifyio"*) printf '%s\n' "\$*" >> "$T/c-enq.txt"; restpr --raw 201 '{"id":901}' ;;
  *"/issues/"*"/labels"*) printf '%s\n' "\$*" >> "$T/c-enq.txt" ;;
  *"api -X POST repos/"*"/issues/"*"/comments"*) case "\$*" in *mergifyio*) printf '%s\n' "\$*" >> "$T/c-enq.txt" ;; esac ;;
  *"pr merge"*) printf '%s\n' "\$*" >> "$T/c-enq.txt"; exit 0 ;;
  *"/pulls/"*"/merge"|*"/pulls/"*"/merge "*) printf '%s\n' "\$*" >> "$T/c-enq.txt"; restpr --raw 200 '{"merged":true}' ;;
  *"api -i -X POST repos/"*"/issues/"*"/comments"*) restpr --raw 201 '{"id":1}' ;;
  *"api -i -X GET repos/"*"/issues/"*"/comments"*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/"*"/pulls -f state="*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/$SLUG/pulls/\$N"*"v3.diff"*) restpr --diff ;;
  *"api -i -X GET repos/"*"/pulls/"*"/files"*) restpr --raw 200 '[{"filename":"bin/x.sh","status":"modified"}]' ;;
  *"api -i -X GET repos/$SLUG/pulls/\$N"*) restpr OPEN "\$HD" ticket/bh-20 main "" MERGEABLE CLEAN operator "" "Closes #20" ;;
  *"api repos/$SLUG -q .id"*) echo 1 ;;
  *"pr list -R $SLUG --state open"*)
    printf '[{"number":%s,"url":"$U/%s","headRefOid":"%s","headRefName":"ticket/bh-20","baseRefName":"main","isDraft":false,"mergeStateStatus":"CLEAN","mergeable":"MERGEABLE","state":"OPEN","isInMergeQueue":false,"labels":[]}]\n' "\$N" "\$N" "\$HD" ;;
  *"pr list"*"--state closed"*) : ;;
esac
exit 0
EOF
chmod +x "$T/fakebin/gh"
# The worker: a put stores the row; the active list reads it back.
cat > "$T/fakebin/curl" <<EOF
#!/bin/bash
URL="\${!#}"; M=GET
while [ \$# -gt 0 ]; do case "\$1" in -X) M="\$2"; shift 2 ;; *) shift ;; esac; done
printf '%s %s\n' "\$M" "\$URL" >> "$T/curl-all.log"
case "\$M \$URL" in
  "POST "*/api/suite-quarantine) printf '%s\n' "\$URL" >> "$T/sq-posts.txt"
    printf '{"rows":[{"suite":"tests/a.sh","repair_issue":null,"main_sha_red":"%s","created_at":"2026-12-05T00:00:00Z"}],"truncated":false}\n' "\$(cat "$T/main")" > "$T/sq-rows.json"
    printf '{"ok":true}\n200\n' ;;
  "GET "*/api/suite-quarantine\?*) printf '%s\n200\n' "\$(cat "$T/sq-rows.json" 2>/dev/null || echo '{"rows":[],"truncated":false}')" ;;
  "PUT "*) printf '{"ok":true}\n200\n' ;;
  "GET "*/api/verdicts\?*) printf '{"standing":null}\n200\n' ;;
  *) printf '{"error":"not found"}\n404\n' ;;
esac
EOF
chmod +x "$T/fakebin/curl"
MCLOG="$T/h/logs/merge-conductor.log"
# reset [store] — a red pre-queue verdict for (#41, HNEW, MA) on tests/a.sh; the
# main store holds <store> (`red`, `green` or nothing); #42 parked on tests/a.sh.
reset() {
  rm -f "$T/tick.err" "$T/red-comment.txt" "$T/sq-posts.txt" "$T/sq-rows.json"; : > "$T/c-enq.txt"; : > "$T/dispatch.txt"
  scratch_rm "$MCD"; scratch_rm "$T/h/state/tier2-autoenqueue.txt"; scratch_rm "$T/h/tmp/conductor"; scratch_rm "$T/h/state/selection-gate"
  rm -f "$T/h/logs/"*.log; mkdir -p "$MCD/prequeue"
  printf '%s#42\tBLOCKED_HUMAN\t%s\t%s\t%s\t-\tprequeue-red: tests/a.sh on main %s — the head merged onto current main fails them\t%s/42\n' \
    "$SLUG" "$((NOW - 600))" "$HNEW" "$HNEW" "${MA:0:12}" "$U" > "$MCD/pr-state.tsv"
  echo "$HNEW" > "$T/head"; echo "$MA" > "$T/main"
  echo "PR_CREATED $U/$NUM" > "$REC/RESULT"; printf 'findings\nTIER: 2\nVERDICT: APPROVE\n' > "$REC/review.md"
  echo "$HNEW" > "$REC/reviewed-sha"; : > "$REC/pipeline.log"
  touch "$T/h/flags/merge-conductor-actions" "$T/h/flags/merge-conductor-merge"
  ( MC_STATE_DIR="$MCD"; . "$T/h/bin/lib/mc-prequeue.sh" >/dev/null 2>&1 || exit 1
    p=$(pq_key "$SLUG" "$NUM" "$HNEW" "$MA")
    pq_cache_put "$p" red "$((NOW - 300))" 555 tests/a.sh || exit 1
    echo "tests/a.sh: FAIL x" > "$p.fail" ) || bad "fixture: the red verdict"
  [ -n "${1:-}" ] && echo "tests/a.sh $1" > "$MCD/prequeue/main_${SLUG//\//_}_$MA"
  return 0
}
tick() {
  ( cd "$T" && env PATH="$T/fakebin:$PATH" HARNESS="$T/h" HARNESS_SECRET=x JOBS_URL=http://worker.test GH_TOKEN=pat-fixture \
    HARNESS_REPO="$SLUG" HARNESS_TEST_SANDBOX=1 MC_MAIN_RED_SUITE_MAP="$T/map" \
    MC_REPOS="$T/repos" MC_MERGE_BUDGET=5 MC_ENQUEUE_SETTLE=0 MC_MERGE_SETTLE=0 MC_MERGIFY_SETTLE=0 MC_MERGIFY_WAIT_S=0 MC_QUEUE_TTL=0 \
    MC_MAIN_RED_DETECT=0 MC_DETACHED_REBASE=0 PR_DEP_GATE_TICKET=0 "$@" bash "$T/h/bin/merge-conductor.sh" >/dev/null 2>"$T/tick.err" ) \
    || { echo "tick rc=$? stderr:"; tail -5 "$T/tick.err"; }
}
enq()  { grep -c "issues/$NUM/comments\|issues/$NUM/labels\|pulls/$NUM/merge\|pr merge $U/$NUM" "$T/c-enq.txt" 2>/dev/null || true; }
whykind() { awk -F'\t' -v h="$HNEW" '$2==h {print $3}' "$MCD/ready-why/"*"_$NUM" 2>/dev/null | tail -1; }
rowline() { awk -F'\t' -v k="$SLUG#$1" '$1==k' "$MCD/pr-state.tsv" 2>/dev/null | tail -1; }
rowstate() { rowline "$1" | cut -f2; }
lines() { grep -c -- "$1" "$MCLOG" 2>/dev/null || true; }
sqposts() { if [ -f "$T/sq-posts.txt" ]; then grep -c . "$T/sq-posts.txt"; else echo 0; fi; }

# E1 — red on main too: quarantined, not parked; the parked #42 goes back.
reset red; tick
[ "$(rowstate 41)" != BLOCKED_HUMAN ] && ok "E1 #41 not parked" || bad "E1 #41 parked (row '$(rowline 41)'; err $(tail -3 "$T/tick.err"))"
[ "$(whykind)" = prequeue-pending ] && ok "E1 ready-why prequeue-pending" || bad "E1 ready-why '$(whykind)' (log $(grep PREQUEUE "$MCLOG" 2>/dev/null | tail -5))"
[ "$(sqposts)" = 1 ] && ok "E1 one suite-quarantine POST" || bad "E1 posts $(sqposts)"
[ "$(rowstate 42)" = READY ] && [[ "$(rowline 42 | cut -f7)" == "prequeue-requeue: tests/a.sh quarantined (red on main ${MA:0:12})" ]] \
  && ok "E1 #42 BLOCKED_HUMAN -> READY, reason prequeue-requeue" || bad "E1 #42 row '$(rowline 42)'"
[ "$(enq)" = 0 ] && [ "$(lines PREQUEUE_RED)" = 0 ] && ok "E1 no enqueue, no PREQUEUE_RED line this tick" || bad "E1 enq $(enq)"
# E2 — the next tick: the gate drops the quarantined suite and #41 enqueues.
tick
[ "$(enq)" -ge 1 ] && [ "$(rowstate 41)" != BLOCKED_HUMAN ] && ok "E2 the next tick: the drop lets #41 enqueue" \
  || bad "E2 (enq $(enq); row '$(rowline 41)'; log $(grep -E 'PREQUEUE|41' "$MCLOG" | tail -5))"
[ "$(lines "PREQUEUE_QUARANTINE_DROP dropped=tests/a.sh left=- verdict=proceed")" -ge 1 ] && ok "E2 one DROP line" || bad "E2 drop line"

# E3 — green on main: today's park.
reset green; tick
[ "$(rowstate 41)" = BLOCKED_HUMAN ] && grep -qF "prequeue-red: tests/a.sh on main ${MA:0:12} — the head merged onto current main fails them" <<<"$(rowline 41)" \
  && ok "E3 red only with the diff: BLOCKED_HUMAN prequeue-red, same reason shape" || bad "E3 (row '$(rowline 41)')"
[ "$(sqposts)" = 0 ] && [ "$(rowstate 42)" = BLOCKED_HUMAN ] && ok "E3 no put, #42 stays parked" || bad "E3 posts $(sqposts) #42 $(rowstate 42)"

# E4 — no store: one main-only dispatch, held.
reset; tick
grep -q "^workflow run prequeue-gate.yml -R $SLUG --ref main -f pr=0 -f head=$MA -f main=$MA -f suites=tests/a.sh$" "$T/dispatch.txt" \
  && ok "E4 one main-only dispatch" || bad "E4 dispatch '$(cat "$T/dispatch.txt")'"
[ "$(rowstate 41)" != BLOCKED_HUMAN ] && [ "$(whykind)" = prequeue-pending ] && [ "$(enq)" = 0 ] \
  && ok "E4 held READY while the main run is pending" || bad "E4 (row '$(rowline 41)'; why '$(whykind)')"

OUT=$(awk '{print $2}' "$T/curl-all.log" 2>/dev/null | grep -vE '^https?://[a-z0-9.-]+\.test(/|$)' || true)
[ -z "$OUT" ] && ok "B0 no curl left the fixture hosts" || bad "B0 a curl left the fixture hosts: $OUT"

echo "mc-prequeue-main-red.bh-11379: part B $PASS passed; $FAIL failed in all (part A counted above)"
[ "$FAIL" -eq 0 ]
