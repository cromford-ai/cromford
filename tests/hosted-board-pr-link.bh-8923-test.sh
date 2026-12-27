#!/bin/bash
# hub-load: L1 drives the real bin/wake-loop.sh end to end, which claims and acks wake rows through bin/jobs-client.sh; the claim, launch and ack are in the run, not in one library function (bin/fleet-conf.sh is a stub)
# tests/hosted-board-pr-link.bh-8923-test.sh — BH-8923 T6: the box side of the
# inbound PR link of the hosted board.
#
# The worker (T5, worker/jobs/src/lib/hosted-board-pr-link.js) writes the link
# comment, the pr_linked event and one wake row: kind hosted-board-pr, key
# `<KEY>.pr<n>`, event hosted-board.pr.<opened|merged>. The armed hub claims
# the kind for every repo; bin/lib/wake-class-hosted-board-pr.sh launches
# bin/hosted-board-pr-link.sh <project> <KEY> <n> <action>, which runs the REAL
# bin/board-closeout.sh in pr-link mode (a `pr-link` file in the record dir).
# The close-out is the only mover.
#
#   L1  the REAL bin/wake-loop.sh on the tests/lib/wake-claim-stub.sh worker:
#       the row text P3 wrote -> one launch `p A-1 7 opened`; the same row
#       twice -> one launch; a bad key or event -> none; a non-hub box acks
#       and launches nothing; the per-drain cap WAKE_HOSTED_BOARD_PR_MAX and
#       its `held N` line, with the held move queued for `--deferred` (cap 0
#       queues nothing); the armed hub's claim names the kind.
#       An open and a merge of one PR and key in one drain -> the merge only.
#   L2  `hosted-board-pr-link.sh p A-1 7 opened`, review-probe gate off ->
#       the board stub sees 0 comment POSTs and exactly 1 move POST
#       {toStatus:"review"}; gate on -> 1 move POST `in_progress`. The
#       triage-gate stub answers BLOCKED: pr-link mode skips the client-court
#       guard (plan A3).
#   L3  `merged` -> 1 move POST `done`; run twice -> the stub (which keeps the
#       status) records 1 status change.
#   L4  the close-out answers rc 1 (no board token) -> one alert-line call with
#       id hosted-board-pr-p-A-1-7-opened, no board request.
#   L6  merged while production is red -> no move, no alert, a deferred file;
#       `--deferred` still red -> no move; after green -> `done` and no file.
#   L7  the board refuses the move -> one alert with the stable id.
#   L8  `--deferred` makes the moves held over the drain cap; a waiting open
#       move of a merged PR is dropped.
#   L5  a record dir WITHOUT `pr-link` -> the close-out posts its comment, then
#       moves; the request log is byte-identical to main's bin/board-closeout.sh
#       on the same fixture (regression pin).
#   M1-M3 D1 self-check: mutants of the class, the script and the close-out
#       each turn their case red.
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/hosted-board-pr-link.bh-8923-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$(dirname "$0")/lib/wake-claim-stub.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

CLASS="$DIR/bin/lib/wake-class-hosted-board-pr.sh"
SCRIPT="$DIR/bin/hosted-board-pr-link.sh"
CLOSE="$DIR/bin/board-closeout.sh"
for f in "$CLASS" "$SCRIPT" "$DIR/catalog/lanes.d/wake-loop.knobs.d/WAKE_HOSTED_BOARD_PR_MAX.json"; do
  [ -f "$f" ] && ok || bad "missing $f"
done
grep -q 'PR LINK MODE (BH-8923)' "$CLOSE" && ok || bad "bin/board-closeout.sh has no PR LINK MODE paragraph"

CLASS_SRC="$CLASS"; SCRIPT_SRC="$SCRIPT"; CLOSE_SRC="$CLOSE"

# The closures, resolved once: a walk takes seconds, a copy does not. Each case
# still gets its own fresh tree.
mkdir -p "$T/tpl-loop" "$T/tpl-close"
for s in bin/wake-loop.sh bin/jobs-client.sh; do
  scratch_install_closure "$s" "$T/tpl-loop" >/dev/null || { echo "FAIL: scratch_install_closure $s"; exit 1; }
done
for s in bin/board-closeout.sh bin/hosted-board-pr-link.sh; do
  scratch_install_closure "$s" "$T/tpl-close" >/dev/null || { echo "FAIL: scratch_install_closure $s"; exit 1; }
done

# ══ L1 — the wake class through the real wake loop ═════════════════════════
H="$T/h"
export HARNESS="$H" WAKE_LOOP_CYCLES=1 WAKE_LOOP_INTERVAL_S=0
unset WAKE_CLAIM_LIMIT HUB_BOX_NAME CLAIM_ALL COOL_MODE CLAIM_MODE CURSOR_PUT_MODE CURSOR_GET_MODE \
  WAKE_HOSTED_BOARD_PR_MAX WAKE_EVENT_STARTS
LOOP="$DIR/bin/wake-loop.sh"
LANES="merge-conductor deploy-train postmerge-qa run-triage review-prs rebase-train reconcile-prs
  check-migration-prs alerts-groom alerts-resolve-closed-prs alerts-merge-resolve pipeline-health
  fly-pool-tick fly-dispatch blocked-resolver launch-fastpath client-approval-notify hosted-board-pr-link"

fresh() {
  scratch_rm "$H"; rm -f "$T/settings.json"
  mkdir -p "$H/bin/lib/jobs" "$H/env" "$H/logs" "$H/locks" "$H/state/wcs" "$H/flags" "$H/calls"
  printf 'HARNESS_SECRET=s\nJOBS_URL=https://jobs.test\n' > "$H/env/global.env"
  cp -a "$T/tpl-loop/." "$H/" || { echo "FAIL: copy of the wake-loop closure"; exit 1; }
  if [ -f "$CLASS_SRC" ]; then
    # scratch-closure-allow: this suite unit-tests the wake class lib directly and lays its M* mutant over the closure copy
    cp "$CLASS_SRC" "$H/bin/lib/wake-class-hosted-board-pr.sh"
  fi
  wcs_install "$H/bin"
  cat > "$H/bin/curl" <<SH
#!/bin/bash
"\$(dirname "\$0")/wcs-routes" "\$@" && exit 0
for a in "\$@"; do case "\$a" in http*://*/api/settings)
  if [ -f "$T/settings.json" ]; then cat "$T/settings.json"; else printf '{"settings":[]}'; fi
  printf '\n200'; exit 0 ;; esac; done
printf '{}\n200'
SH
  chmod +x "$H/bin/curl"
  wcs_identity "$H/bin" || { echo "wcs_identity failed"; exit 1; }
  cat > "$H/bin/fleet-conf.sh" <<'SH'
#!/bin/bash
[ "$1" = "--projects" ] && { printf 'p\ncromford\n'; exit 0; }
case "$1/$2" in
  p/repo)             echo example-org/acme ;;
  cromford/repo) echo example-org/cromford ;;
  p/box)              echo box-acme ;;
  cromford/box)  echo box-small ;;
  p/board_prefix)     echo /api/hosted-board/p ;;
  */board_prefix)     echo /api/board ;;
  *) exit 1 ;;
esac
SH
  for s in $LANES; do
    printf '#!/bin/bash\necho "$*" >> "$HARNESS/calls/%s"\n' "$s" > "$H/bin/$s.sh"
  done
  printf '#!/bin/bash\nexit 1\n' > "$H/bin/unblocked-children.sh"
  printf '#!/bin/bash\necho "[]"\n' > "$H/bin/gh"
  printf '#!/bin/bash\nexec "$@"\n' > "$H/bin/setsid"
  chmod +x "$H/bin/"*.sh "$H/bin/gh" "$H/bin/setsid"
  : > "$T/wakes.json"
}
export WCS_WAKES="$T/wakes.json"
OLDPATH="$PATH"
export PATH="$H/bin:$PATH"

wakes() { printf '{"wakes":[%s]}' "$(printf '%s,' "$@" | sed 's/,$//')" > "$T/wakes.json"; }
W() { # W <id> <repo> <kind> <key> <event>
  jq -nc --argjson i "$1" --arg r "$2" --arg k "$3" --arg key "$4" --arg e "$5" \
    '{id:$i,repo:$r,kind:$k,key:$key,event:$e,at:"2026-12-15T12:00:00Z"}'
}
ACME=example-org/acme
# The row text P3 (worker/jobs/test/hosted-board-pr-link.bh-8923.test.js) writes.
HP() { W "$1" "${4:-$ACME}" hosted-board-pr "$2" "hosted-board.pr.${3:-opened}"; } # HP <id> <key> [action] [repo]
settle() {
  local prev="" cur i
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
    sleep 0.25
    cur=$(cat "$H/calls/"* 2>/dev/null | wc -c | tr -d ' ')
    [ "$cur" = "$prev" ] && [ "$i" -ge 3 ] && return 0
    prev="$cur"
  done
}
HUB=box-hub
run_as() { BOX_NAME="$1" "$H/bin/wake-loop.sh"; RC=$?; settle; return "$RC"; }
calls() { if [ -f "$H/calls/$1" ]; then wc -l < "$H/calls/$1" | tr -d " "; else echo 0; fi; }
LOG() { cat "$H/logs/wake-loop.log" 2>/dev/null; }
REQ() { wcs_log; }
acked() { local a; a=$(REQ | awk '$1=="POST" && $2=="/api/wakes/ack"'); jq -e --argjson i "$1" 'any(.ids[]?; . == $i)' <<<"${a#POST /api/wakes/ack }" >/dev/null 2>&1; }
claim_kinds() { REQ | awk '$1=="POST" && $2=="/api/wakes/claim"' | head -1 | sed 's#^POST /api/wakes/claim ##' | jq -c '.kinds_all_repos'; }
NL=hosted-board-pr-link

case_L1a() { # one row -> one launch with the project, key, PR number and action
  # TEST-CHANGE (BH-8923 lead review): the merge row is another ticket's; the
  # same ticket's open and merge in one drain is L1g.
  fresh; wakes "$(HP 1 A-1.pr7)" "$(HP 2 A-2.pr7 merged)"
  run_as $HUB
  [ "$(calls $NL)" = 2 ] || { echo "L1a launches=$(calls $NL): $(LOG)"; return 1; }
  grep -qx 'p A-1 7 opened' "$H/calls/$NL" || { echo "L1a argv: $(cat "$H/calls/$NL")"; return 1; }
  grep -qx 'p A-2 7 merged' "$H/calls/$NL" || { echo "L1a argv: $(cat "$H/calls/$NL")"; return 1; }
  [ "$(calls run-triage)" = 0 ] || { echo "L1a a triage started"; return 1; }
  grep -q "unknown kind" <<<"$(LOG)" && { echo "L1a unknown kind line"; return 1; }
  acked 1 && acked 2 || { echo "L1a not acked"; return 1; }
}
case_L1b() { # the same row twice in one drain -> one launch
  fresh; wakes "$(HP 3 A-1.pr7)" "$(HP 4 A-1.pr7)"
  run_as $HUB
  [ "$(calls $NL)" = 1 ] || { echo "L1b launches=$(calls $NL)"; return 1; }
  # The cooldown alone also stops a second launch; the dedupe is what keeps a
  # duplicate out of the cap's count.
  fresh; wakes "$(HP 3 A-1.pr7)" "$(HP 4 A-1.pr7)" "$(HP 5 A-2.pr8)"
  WAKE_HOSTED_BOARD_PR_MAX=1 run_as $HUB
  [ "$(calls $NL)" = 1 ] || { echo "L1b cap launches=$(calls $NL)"; return 1; }
  [ "$(LOG | grep -c 'hosted-board-pr: held 1 ')" = 1 ] || { echo "L1b held: $(LOG | grep held)"; return 1; }
}
case_L1c() { # a bad key or event -> nothing, still acked
  fresh; wakes "$(HP 5 A-1)" "$(HP 6 'A 1.pr7')" "$(HP 7 A-1.prx)" "$(HP 8 A-1.pr7 closed)" \
    "$(W 9 $ACME hosted-board-pr A-1.pr7 board.approval.decided)" "$(W 10 $ACME issue A-1.pr7 hosted-board.pr.opened)"
  run_as $HUB
  [ "$(calls $NL)" = 0 ] || { echo "L1c launches: $(cat "$H/calls/$NL")"; return 1; }
  acked 5 && acked 8 || { echo "L1c not acked"; return 1; }
}
case_L1d() { # a non-hub box acks and launches nothing
  fresh; wakes "$(HP 11 A-1.pr7)"
  run_as box-acme
  [ "$(calls $NL)" = 0 ] || { echo "L1d a box launched"; return 1; }
  grep -q "unknown kind" <<<"$(LOG)" && { echo "L1d unknown kind line: $(LOG)"; return 1; }
  acked 11 || { echo "L1d not acked: $(REQ)"; return 1; }
}
queue() { ls "$H/state/hosted-board-pr-deferred" 2>/dev/null; }
case_L1e() { # the per-drain cap and the kill switch
  fresh; wakes "$(HP 21 A-1.pr7)" "$(HP 22 A-2.pr8)" "$(HP 23 A-3.pr9)"
  WAKE_HOSTED_BOARD_PR_MAX=2 run_as $HUB
  [ "$(calls $NL)" = 2 ] || { echo "L1e launches=$(calls $NL): $(LOG)"; return 1; }
  [ "$(LOG | grep -c 'hosted-board-pr: held 1 ')" = 1 ] || { echo "L1e held lines: $(LOG)"; return 1; }
  # The acked row is never seen again: the held move waits for --deferred.
  [ "$(queue)" = p.A-3.9.opened ] || { echo "L1e queue: $(queue)"; return 1; }
  fresh; wakes "$(HP 27 A-1.pr7)" "$(HP 28 A-2.pr8 merged)"
  WAKE_HOSTED_BOARD_PR_MAX=1 run_as $HUB
  [ "$(queue)" = p.A-2.8 ] || { echo "L1e merged queue: $(queue)"; return 1; }
  fresh; wakes "$(HP 24 A-1.pr7)"
  WAKE_HOSTED_BOARD_PR_MAX=0 run_as $HUB
  [ "$(calls $NL)" = 0 ] || { echo "L1e cap 0 launched"; return 1; }
  [ -z "$(queue)" ] || { echo "L1e cap 0 queued: $(queue)"; return 1; }
  fresh; wakes "$(HP 25 A-1.pr7)"
  WAKE_HOSTED_BOARD_PR_MAX=ten run_as $HUB
  [ "$(calls $NL)" = 1 ] || { echo "L1e a bad cap launched nothing: $(LOG)"; return 1; }
  grep -q "WAKE_HOSTED_BOARD_PR_MAX='ten' is not a number — using 10" <<<"$(LOG)" || { echo "L1e no bad-cap line"; return 1; }
  fresh; touch "$H/flags/wake-lanes-off"; wakes "$(HP 26 A-1.pr7)"
  run_as $HUB
  [ "$(calls $NL)" = 0 ] || { echo "L1e wake-lanes-off launched"; return 1; }
  claim_kinds | grep -q hosted-board-pr && { echo "L1e the claim asked for the kind: $(claim_kinds)"; return 1; }
  return 0
}
case_L1f() { # the armed hub claims the kind for every repo
  fresh; wakes "$(HP 31 A-1.pr7)"
  run_as $HUB
  claim_kinds | jq -e 'index("hosted-board-pr")' >/dev/null || { echo "L1f kinds_all_repos: $(claim_kinds)"; return 1; }
}

case_L1g() { # the open and the merge of one PR in one drain: only the merge, in either order
  fresh; wakes "$(HP 41 A-1.pr7)" "$(HP 42 A-1.pr7 merged)" "$(HP 43 A-1.pr8)"
  run_as $HUB
  [ "$(sort "$H/calls/$NL" | paste -sd, -)" = 'p A-1 7 merged,p A-1 8 opened' ] || { echo "L1g launches: $(cat "$H/calls/$NL")"; return 1; }
  fresh; wakes "$(HP 44 A-1.pr7 merged)" "$(HP 45 A-1.pr7)"
  run_as $HUB
  [ "$(cat "$H/calls/$NL")" = 'p A-1 7 merged' ] || { echo "L1g reversed: $(cat "$H/calls/$NL")"; return 1; }
}

check() { local out; if out=$("$1" 2>&1); then ok; else bad "$1 — $out"; fi; }
for c in L1a L1b L1c L1d L1e L1f L1g; do check "case_$c"; done
export PATH="$OLDPATH"

# ══ L2-L5 — the script and the real close-out on a stub board ════════════════
B="$T/b"          # the stub board's state: status file, request log
CH="$T/c/h"
cfresh() { # cfresh [status] — a fresh harness with the real script and close-out
  scratch_rm "$T/c"; scratch_rm "$B"
  mkdir -p "$CH/state" "$CH/flags" "$CH/env" "$CH/logs" "$B" "$T/c/fb" "$T/c/tmp"
  cp -a "$T/tpl-close/." "$CH/" || { echo "FAIL: copy of the close-out closure"; exit 1; }
  cp "$CLOSE_SRC" "$CH/bin/board-closeout.sh"  # scratch-closure-allow: lays the M* mutant or main's copy over the closure
  [ -f "$SCRIPT_SRC" ] && cp "$SCRIPT_SRC" "$CH/bin/hosted-board-pr-link.sh"  # scratch-closure-allow: the script under test (or its mutant)
  cat > "$CH/bin/fleet-conf.sh" <<'SH'
#!/bin/bash
case "$1/$2" in
  p/repo)         echo example-org/acme ;;
  p/prod)         echo https://jobs.test ;;
  p/board_prefix) echo /api/hosted-board/p ;;
  *) exit 1 ;;
esac
SH
  printf '#!/bin/bash\necho tok-fixture-hosted\n' > "$CH/bin/internal-token-for.sh"
  # The newest comment is the worker's system link comment, so the guard would
  # refuse: pr-link mode must not ask it.
  printf '#!/bin/bash\necho "$*" >> "%s/triage-gate.calls"\necho "BLOCKED newest comment is from the system"\n' "$B" > "$CH/bin/triage-gate.sh"
  printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/alerts"\nexit 0\n' "$B" > "$CH/bin/alert-line.sh"
  chmod +x "$CH/bin/"*.sh
  printf '%s\n' "${1:-todo}" > "$B/status"; : > "$B/req"; : > "$B/changes"
  # The board: comments answer a comment object; a move keeps the status and
  # records a change only when the status differs (hosted-board.js: a move to
  # the same status writes nothing).
  cat > "$T/c/fb/curl" <<STUB
#!/bin/bash
URL="\${!#}"; BODY=""; M=GET
for a in "\$@"; do [ "\${prev:-}" = -d ] && BODY="\$a"; [ "\${prev:-}" = -X ] && M="\$a"; prev="\$a"; done
printf '%s %s %s\n' "\$M" "\$URL" "\$BODY" >> "$B/req"
case "\$URL" in
  https://jobs.test/api/hosted-board/p/tickets/*/comments) echo '{"comment":{"id":"c1"}}' ;;
  https://jobs.test/api/hosted-board/p/tickets/*/move)
    [ -e "$B/refuse" ] && { echo '{"error":"boom"}'; exit 0; }
    s=\$(jq -r .toStatus <<<"\$BODY")
    [ "\$s" = "\$(cat "$B/status")" ] || { printf '%s\n' "\$s" > "$B/status"; echo "\$s" >> "$B/changes"; }
    printf '{"ticket":{"status":"%s"}}\n' "\$s" ;;
  *) exit 7 ;;
esac
STUB
  chmod +x "$T/c/fb/curl"
}
# link <action> [rp] — run the real script; rp = the review-probe gate (0/1).
link() {
  env PATH="$T/c/fb:$PATH" HARNESS="$CH" TMPDIR="$T/c/tmp" BUILDER_DIRECT=1 LANE_GATE_DISABLE=1 \
      REVIEW_PROBE_REQUIRE="${2:-0}" bash "$CH/bin/hosted-board-pr-link.sh" p A-1 7 "$1" 2>"$T/c/err"
}
posts()  { grep -c "^POST https://jobs.test/api/hosted-board/p/tickets/A-1/$1 " "$B/req"; }
movedto(){ grep "^POST .*/tickets/A-1/move " "$B/req" | sed 's/^[^{]*//' | jq -r .toStatus | paste -sd, -; }

case_L2() { # open: one move, no comment, review with the gate off and in_progress with it on
  cfresh; link opened 0; local rc=$?
  [ "$rc" = 0 ] || { echo "L2 rc $rc: $(cat "$T/c/err")"; return 1; }
  [ "$(posts comments)" = 0 ] || { echo "L2 comment POSTs: $(cat "$B/req")"; return 1; }
  [ "$(posts move)" = 1 ] && [ "$(movedto)" = review ] || { echo "L2 moves: $(cat "$B/req")"; return 1; }
  [ -s "$B/triage-gate.calls" ] && { echo "L2 the client-court guard was asked"; return 1; }
  grep -q 'moved' "$CH/logs/hosted-board-pr-link.log" || { echo "L2 no log line: $(cat "$CH/logs/hosted-board-pr-link.log" 2>&1)"; return 1; }
  [ -z "$(ls -A "$T/c/tmp")" ] || { echo "L2 the record dir stayed: $(ls "$T/c/tmp")"; return 1; }
  [ ! -s "$B/alerts" ] || { echo "L2 alerts: $(cat "$B/alerts")"; return 1; }
  cfresh; link opened 1 || { echo "L2 gate on rc $?: $(cat "$T/c/err")"; return 1; }
  [ "$(posts move)" = 1 ] && [ "$(movedto)" = in_progress ] || { echo "L2 gate on moves: $(cat "$B/req")"; return 1; }
  [ "$(posts comments)" = 0 ] || { echo "L2 gate on comment POSTs"; return 1; }
}
case_L3() { # merge: done, and twice is one status change
  cfresh review; link merged || { echo "L3 rc $?: $(cat "$T/c/err")"; return 1; }
  [ "$(movedto)" = done ] || { echo "L3 moves: $(cat "$B/req")"; return 1; }
  link merged || { echo "L3 second rc $?: $(cat "$T/c/err")"; return 1; }
  [ "$(grep -c . "$B/changes")" = 1 ] || { echo "L3 changes: $(cat "$B/changes")"; return 1; }
  [ "$(posts comments)" = 0 ] || { echo "L3 comment POSTs"; return 1; }
}
case_L4() { # the close-out cannot post: one alert with the stable id
  cfresh; printf '#!/bin/bash\nexit 1\n' > "$CH/bin/internal-token-for.sh"
  link opened; local rc=$?
  [ "$(grep -c . "$B/alerts")" = 1 ] || { echo "L4 alerts: $(cat "$B/alerts" 2>&1) (rc $rc)"; return 1; }
  grep -q -- '--id hosted-board-pr-p-A-1-7-opened ' "$B/alerts" || { echo "L4 alert: $(cat "$B/alerts")"; return 1; }
  grep -q 'rc 1' "$B/alerts" && grep -q 'no internal board token' "$B/alerts" || { echo "L4 reason: $(cat "$B/alerts")"; return 1; }
  [ ! -s "$B/req" ] || { echo "L4 board requests: $(cat "$B/req")"; return 1; }
}
case_L5() { # no pr-link file: the close-out is byte-identical to main's
  local d out_new out_main
  if ! git -C "$DIR" cat-file -e origin/main:bin/board-closeout.sh 2>/dev/null \
     && ! git -C "$DIR" cat-file -e main:bin/board-closeout.sh 2>/dev/null; then
    echo "L5 no main ref to compare with"; return 1
  fi
  local ref=origin/main; git -C "$DIR" cat-file -e origin/main:bin/board-closeout.sh 2>/dev/null || ref=main
  run_plain() { # run_plain <closeout file> -> request log
    CLOSE_SRC="$1"; cfresh; CLOSE_SRC="$CLOSE"
    printf '#!/bin/bash\necho OK\n' > "$CH/bin/triage-gate.sh"
    d="$T/c/build"; mkdir -p "$d"
    echo "PR_CREATED https://github.com/example-org/acme/pull/7" > "$d/RESULT"
    printf '## QA screens\n- /t/A-1 the ticket\n\n## Size\n' > "$d/plan.md"
    env PATH="$T/c/fb:$PATH" HARNESS="$CH" BUILDER_DIRECT=1 LANE_GATE_DISABLE=1 REVIEW_PROBE_REQUIRE=0 \
      bash "$CH/bin/board-closeout.sh" p A-1 A-1 "$d" >/dev/null 2>&1
    cat "$B/req"
  }
  git -C "$DIR" show "$ref:bin/board-closeout.sh" > "$T/closeout-main.sh"
  out_main=$(run_plain "$T/closeout-main.sh")
  out_new=$(run_plain "$CLOSE_SRC")
  [ "$out_new" = "$out_main" ] || { echo "L5 requests differ:"; diff <(echo "$out_main") <(echo "$out_new"); return 1; }
  [ "$(grep -c '/comments ' <<<"$out_new")" = 1 ] && [ "$(grep -c '/move ' <<<"$out_new")" = 1 ] \
    || { echo "L5 expected one comment then one move: $out_new"; return 1; }
  grep -n . <<<"$out_new" | head -1 | grep -q '/comments ' || { echo "L5 the comment is not first"; return 1; }
}
case_L6() { # production red: the merged move waits, then runs
  local f="$CH/state/hosted-board-pr-deferred/p.A-1.7" now=1793440000
  export MC_PROD_RED_NOW="$now"
  snap6() { jq -nc --arg g "$(date -u -d "@$((now - 60))" '+%Y-%m-%d %H:%M:%SZ')" --argjson r "$1" \
    '{generated_at:$g, projects:{p:{domain:"x.example.test", prod_red:$r}}}' > "$CH/state/vercel-deploy-status.json"; }
  again() { env PATH="$T/c/fb:$PATH" HARNESS="$CH" TMPDIR="$T/c/tmp" BUILDER_DIRECT=1 LANE_GATE_DISABLE=1 \
      REVIEW_PROBE_REQUIRE=0 bash "$CH/bin/hosted-board-pr-link.sh" --deferred 2>"$T/c/err"; }
  cfresh review
  scratch_install_closure bin/merge-conductor.d/bh-8781-prod-red-hold.sh "$CH" >/dev/null || { echo "L6 no reader"; return 1; }
  snap6 '{"since":"2026-10-31T08:00:00Z","sha":"c0ffee12","id":"dpl_fixture_red"}'
  link merged || { echo "L6 rc $?"; return 1; }
  again || { echo "L6 deferred rc $?"; return 1; }
  [ ! -s "$B/req" ] || { echo "L6 requests while red: $(cat "$B/req")"; return 1; }
  [ ! -s "$B/alerts" ] || { echo "L6 alerts: $(cat "$B/alerts")"; return 1; }
  [ -e "$f" ] || { echo "L6 no deferred file: $(cat "$CH/logs/hosted-board-pr-link.log")"; return 1; }
  [ "$(grep -c deferred "$CH/logs/hosted-board-pr-link.log")" = 1 ] || { echo "L6 log: $(cat "$CH/logs/hosted-board-pr-link.log")"; return 1; }
  snap6 null
  again
  [ "$(movedto)" = done ] || { echo "L6 moves after green: $(cat "$B/req")"; return 1; }
  [ ! -e "$f" ] || { echo "L6 the deferred file stayed"; return 1; }
  again
  [ "$(posts move)" = 1 ] || { echo "L6 moved again"; return 1; }
}
case_L7() { # the board refuses the move: one alert with the stable id
  cfresh; touch "$B/refuse"
  link opened || { echo "L7 rc $?"; return 1; }
  [ "$(posts move)" = 1 ] || { echo "L7 moves: $(cat "$B/req")"; return 1; }
  [ "$(grep -c . "$B/alerts" 2>/dev/null)" = 1 ] || { echo "L7 alerts: $(cat "$B/alerts" 2>&1)"; return 1; }
  grep -q -- '--id hosted-board-pr-p-A-1-7-opened .*the move to review was refused' "$B/alerts" || { echo "L7 alert: $(cat "$B/alerts")"; return 1; }
}
case_L8() { # the moves held over the drain cap run from --deferred
  local q="$CH/state/hosted-board-pr-deferred"
  held() { cfresh; mkdir -p "$q"; local n; for n in "$@"; do touch "$q/$n"; done; }
  defer() { env PATH="$T/c/fb:$PATH" HARNESS="$CH" TMPDIR="$T/c/tmp" BUILDER_DIRECT=1 LANE_GATE_DISABLE=1 \
      REVIEW_PROBE_REQUIRE=0 bash "$CH/bin/hosted-board-pr-link.sh" --deferred 2>"$T/c/err"; }
  held p.A-1.7.opened; defer
  [ "$(movedto)" = review ] || { echo "L8 opened: $(cat "$B/req")"; return 1; }
  [ -z "$(ls "$q")" ] || { echo "L8 the file stayed: $(ls "$q")"; return 1; }
  held p.A-1.7.opened p.A-1.7; defer
  [ "$(movedto)" = done ] || { echo "L8 both: $(cat "$B/req")"; return 1; }
  held p.A-1.7.opened; link merged; defer
  [ "$(movedto)" = done ] || { echo "L8 merge first: $(cat "$B/req")"; return 1; }
}
for c in L2 L3 L4 L5 L6 L7 L8; do check "case_$c"; done

# ══ M — D1: each mutant must turn its case red ═══════════════════════════════
mutant() { # mutant <name> <class|script|close> <sed> <case>
  local src m
  case "$2" in class) src="$CLASS" ;; script) src="$SCRIPT" ;; close) src="$CLOSE" ;; esac
  [ -f "$src" ] || { bad "$1: no $src"; return; }
  m="$T/mut-$1.sh"
  sed -e "$3" "$src" > "$m"
  if cmp -s "$m" "$src"; then bad "$1: the sed changed nothing"; return; fi
  case "$2" in class) CLASS_SRC="$m" ;; script) SCRIPT_SRC="$m" ;; close) CLOSE_SRC="$m" ;; esac
  [ "$2" = class ] && export PATH="$H/bin:$OLDPATH"
  if "$4" >/dev/null 2>&1; then bad "$1: $4 stayed GREEN on the mutant"; else ok; fi
  export PATH="$OLDPATH"
  CLASS_SRC="$CLASS"; SCRIPT_SRC="$SCRIPT"; CLOSE_SRC="$CLOSE"
}
mutant M1-no-dedupe   class  's/case \$'"'"'\\n'"'"'"\$WC_HBPR_ITEMS" in \*/case x in y/' case_L1b
mutant M2-no-skip-cmt close  's/^\[ "\$PR_LINK" = 1 \] || RESP=/RESP=/' case_L2
mutant M3-no-alert    script 's/"\$BIN\/alert-line\.sh"/true/' case_L4

echo "hosted-board-pr-link (BH-8923): $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
