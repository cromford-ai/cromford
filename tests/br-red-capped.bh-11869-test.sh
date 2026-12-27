#!/bin/bash
# tests/br-red-capped.bh-11869-test.sh — BH-11869 fault 2: a red PR with no fix
# rounds left gets ONE alert that names the check and the first error line.
#
# 2026-12-24: #11851, #11850 and #11845 were red on "Syntax + shellcheck +
# config integrity", #11852 and #11818 were red only in the merge queue. Their
# fix rounds were spent, no round ran, and nothing named them for 4 days.
#
#   Part W  the REAL bin/blocked-resolver.sh, one or more conductor rows:
#     W1  ci-red row, 2 of 2 rounds used: one alert, with the check, the first
#         error line, the PR url and the head
#     W2  the next tick: none, and no second log read inside the look window
#     W3  the look window at 0: the log is not read again and no alert is sent,
#         because the mark holds the head; a NEW head alerts once more
#     W4  a review row, 2 of 2 used (br_fix_terminal): one alert
#     W5  1 of 2 used: no alert
#     W6  the PR's own head is green and its queue batch is red: one alert
#     W7  that batch red, then a later batch green: no alert. No red run: none
#     W8  the CI repair cap parks the PR: one alert (ci-cap), then none
#     W9  an ABANDONED record on an open red PR: one alert (abandoned), from the
#         pre-pass that retires the row (br_one never sees it)
#     W10 the log cannot be read: no alert, no mark, one say line; it is
#         readable after the window: one alert
#     W11 BR_RED_CAPPED_ALERT=0: no alert and no mark
#     W12 observe mode: one WOULD line, no alert, no mark, nothing written
#     W13 3 red PRs, 2 ticks: exactly 3 alerts
#     W14 a closed PR: no alert
#   Part P  brca_first_error, the first-error-line rule: a table of matches and
#           near misses, in both log shapes the readers of this fleet print
#   K   the knobs are registered with the defaults the code uses
# Run: HARNESS_TEST_SANDBOX=1 bash tests/br-red-capped.bh-11869-test.sh
# hub-load: part W runs the whole resolver tick, which reads fleet-conf and the jobs client; the four call sites are only reachable there.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
FRAG="$DIR/bin/blocked-resolver.d/bh-11869-red-capped-alert.sh"
[ -r "$FRAG" ] || bad "setup: bin/blocked-resolver.d/bh-11869-red-capped-alert.sh does not exist"

# shellcheck source=tests/lib/fixture-harness.sh
. "$DIR/tests/lib/fixture-harness.sh" || exit 1
H="$T/h"; mkdir -p "$H/bin"
cp "$DIR/bin/blocked-resolver.sh" "$DIR/bin/fly-pool.sh" "$DIR/bin/merge-sweep.sh" "$DIR/bin/merge-conductor.sh" \
   "$DIR/bin/fleet-conf.sh" "$DIR/bin/project-of.sh" "$DIR/bin/box-for.sh" "$H/bin/" || exit 1
fx_br_harness "$DIR" "$T" || exit 1
scratch_install_closure bin/lib/br/opt/cirepair.sh "$H" >/dev/null || exit 1
cp "$DIR/bin/blocked-resolver.d/bh-9437-red-sig.sh" "$DIR/bin/blocked-resolver.d/bh-11152-fix-family.sh" \
   "$DIR/bin/blocked-resolver.d/bh-8339-pr-record.sh" "$H/bin/blocked-resolver.d/" || exit 1
[ -r "$FRAG" ] && { cp "$FRAG" "$H/bin/blocked-resolver.d/" || exit 1; }
cat > "$H/bin/lib/hold.sh" <<'EOF'
hold_check() { printf 'clear\tno hold on this ticket\n'; return 0; }
hold_check_thread() { printf 'clear\tno-hold\n'; return 0; }
hold_is_pause()   { return 1; }
hold_is_abandon() { return 1; }
EOF
cat > "$H/bin/jobs-client.sh" <<EOF
queue_put() { printf '%s\n' "\$*" >> "$T/queue.txt"; echo queued; }
queue_done() { return 0; }
queue_list() { return 1; }
EOF
touch "$H/flags/fly-pool-tproj"
# gh: the actions reads answer from files, a PR with its own dir $T/pr<n> is
# answered from that dir, everything else is the shared stub.
mv "$T/fakebin/gh" "$T/fakebin/gh-base"
cat > "$T/fakebin/gh" <<EOF
#!/bin/bash
all="\$*"
case "\$all" in
  *"actions/runs?head_sha="*)
    printf '%s\n' "\$all" >> "$T/looks.txt"
    sha="\${all#*head_sha=}"; sha="\${sha%%&*}"
    cat "$T/runs-\$sha" 2>/dev/null; exit 0 ;;
  *"actions/runs?event=pull_request"*) cat "$T/batch.json" 2>/dev/null || echo '{"workflow_runs":[]}'; exit 0 ;;
  "run view "*"--log-failed"*)
    printf '%s\n' "\$all" >> "$T/logreads.txt"; id="\${all#run view }"; id="\${id%% *}"
    [ -e "$T/log-\$id" ] || { echo "HTTP 410: log expired" >&2; exit 1; }
    cat "$T/log-\$id"; exit 0 ;;
  *"-i -X "*"/pulls/"[0-9]*)
    n="\${all#*/pulls/}"; n="\${n%%[!0-9]*}"
    [ -d "$T/pr\$n" ] && { GHT="$T/pr\$n"; . "$DIR/tests/lib/gh-rest-stub.sh"; gh_rest_stub "\$@"; exit 0; } ;;
esac
exec "$T/fakebin/gh-base" "\$@"
EOF
chmod +x "$T/fakebin/gh"

LOGF="$H/logs/blocked-resolver.log"
URL="https://github.com/o/tproj/pull/9"
RECF="$H/state/blocked-resolver/tproj/tproj-TK-9.json"
H1=1111111111111111111111111111111111111111; H2=2222222222222222222222222222222222222222
CHECK="Syntax + shellcheck + config integrity"
REDWHY="red-twice: still red on 11111111 after its failed jobs were re-run once"
LOGLINES() { # LOGLINES <check> <error line> — a failed job's log as gh prints it
  local ts='2026-12-24T01:00:00.1234567Z' e; e=$(printf '\033')
  printf '%s\tshellcheck\t%s %s\n' \
    "$1" "$ts" '##[group]Run bash -n on every script' "$1" "$ts" 'echo "error: this is the step text"' \
    "$1" "$ts" 'shell: /usr/bin/bash -e {0}' "$1" "$ts" '##[endgroup]' \
    "$1" "$ts" "checked 812 scripts, 0 errors" "$1" "$ts" "$e[31m$2$e[0m" \
    "$1" "$ts" 'FAIL: a later line' "$1" "$ts" '##[error]Process completed with exit code 1.'
}
SEED() { # SEED <jq edit on a fresh record>
  mkdir -p "${RECF%/*}"
  jq -nc '{project:"tproj",rkey:"tproj-TK-9",mechanicals:1,regens:1,fixrounds:2,rebuilds:0,outcome:"",attempts:[]}' | jq -c "$1" > "$RECF"
}
BASEENV=(BR_MAX_FIXROUNDS=2 BR_REGEN_RUNG=0 BR_CI_REPAIR_ROUNDS=0 BR_SUPERSEDE_SETTLE_SECS=0)
FRESH() {
  local f
  for f in "$H/state/blocked-resolver" "$H/state/merge-conductor/handoff" "$H/state/merge-conductor/handoff-released" \
           "$T/looks.txt" "$T/logreads.txt" "$T/batch.json" "$T/log-501" "$T/log-601" "$T/runs-$H1" "$T/runs-$H2" "$T/st-pr"; do
    [ -e "$f" ] && scratch_rm "$f"
  done
  : > "$T/lane-alert.txt"; : > "$LOGF"; : > "$T/closed.txt"; : > "$T/queue.txt"; : > "$T/comments.txt"
  printf '%s' "$H1" > "$T/prhead"; echo OPEN > "$T/prstate"
  echo 501 > "$T/runs-$H1"; LOGLINES "$CHECK" '##[error]tests/x.sh: line 5: unexpected token' > "$T/log-501"
  ROWST "o/tproj#9" RED_TWICE "$REDWHY" "$URL"
  BRENV=("${BASEENV[@]}")
}
RCA() { grep -- '--id red-capped-' "$T/lane-alert.txt" 2>/dev/null; }
NA() { RCA | grep -c . || true; }
NL() { [ -f "$T/logreads.txt" ] && grep -c . "$T/logreads.txt" || echo 0; }
MARK() { jq -r '(.red_capped_alert // []) | join(" ")' "$RECF" 2>/dev/null; }
REOPEN() { : > "$T/closed.txt"; scratch_rm "$H/state/merge-conductor/handoff" 2>/dev/null; ROWST "o/tproj#9" RED_TWICE "$REDWHY" "$URL"; }

# W1-W3
FRESH; SEED .; RUN
[ "$(NA)" = 1 ] && ok || bad "W1: THE BUG: one alert for a red PR with 2 of 2 rounds used, got $(NA): $(tail -4 "$LOGF")"
RCA | grep -qF -- "$CHECK: tests/x.sh: line 5: unexpected token" && ok || bad "W1: the check and its first error line: $(RCA)"
RCA | grep -qF -- "$URL @11111111" && RCA | grep -qF -- '--severity warn' && ok || bad "W1: the PR, the head and severity warn: $(RCA)"
[ "$(MARK)" = "9@$H1" ] && ok || bad "W1: the record is marked with the PR and the head, got '$(MARK)'"
REOPEN; RUN
[ "$(NA)" = 1 ] && [ "$(NL)" = 1 ] && ok || bad "W2: the second tick sends none and reads no log (alerts $(NA), log reads $(NL))"
BRENV+=(BR_RED_CAPPED_RECHECK_S=0); REOPEN; RUN
[ "$(NA)" = 1 ] && [ "$(NL)" = 1 ] && ok || bad "W3: the mark stops a repeat when the look window is over (alerts $(NA), log reads $(NL))"
printf '%s' "$H2" > "$T/prhead"; echo 601 > "$T/runs-$H2"; LOGLINES unit 'BAD: d1' > "$T/log-601"; REOPEN; RUN
[ "$(NA)" = 2 ] && RCA | tail -1 | grep -qF 'unit: BAD: d1' && ok || bad "W3: a new head alerts once more (alerts $(NA)): $(RCA | tail -1)"

# W4 the review family goes through br_fix_terminal
FRESH; SEED '.fixrounds_review = 2 | .mechanicals = 0'; ROW "o/tproj#9" "review-changes-requested" "$URL"; RUN
grep -q 'the fix round already ran 2 time(s) of 2' "$LOGF" && ok || bad "W4 fixture: the row must reach the fix terminal: $(tail -4 "$LOGF")"
[ "$(NA)" = 1 ] && ok || bad "W4: the fix terminal alerts on a red PR, got $(NA): $(tail -4 "$LOGF")"

# W5
FRESH; SEED '.fixrounds = 1'; RUN
[ "$(NA)" = 0 ] && [ -z "$(MARK)" ] && ok || bad "W5: 1 of 2 rounds used is not the end ($(RCA))"
# The same count at the fix terminal itself: this head's round answered nothing,
# so the rung is over for the head, but one round of the ticket is left. (The
# shared gh stub names the head aaaa... to br_pr_ref.)
FRESH; SEED ".fixrounds = 1 | .fixrounds_review = 1 | .mechanicals = 0 | .noop_heads = [\"$(printf 'a%.0s' $(seq 40))\"]"; ROW "o/tproj#9" "review-changes-requested" "$URL"
git init -q "$T/repos/tproj"; RUN; scratch_rm "$T/repos/tproj"
grep -q 'fix-round-noop already stands' "$LOGF" && ok || bad "W5 fixture: the row must reach the fix terminal: $(tail -4 "$LOGF")"
[ "$(NA)" = 0 ] && [ -z "$(MARK)" ] && [ "$(NL)" = 0 ] && ok || bad "W5: the fix terminal with a round left sends no alert ($(RCA))"

# W6, W7
BATCH() { jq -nc --argjson g "$1" '{workflow_runs: ([{id:601,head_branch:"mergify/merge-queue/x1",status:"completed",conclusion:"failure",created_at:"2026-12-24T01:00:00Z",display_title:"merge queue: checking main and #9"}] + (if $g then [{id:602,head_branch:"mergify/merge-queue/x2",status:"completed",conclusion:"success",created_at:"2026-12-24T02:00:00Z",display_title:"merge queue: checking main and #9"}] else [] end))}' > "$T/batch.json"; }
FRESH; SEED .; : > "$T/runs-$H1"; BATCH false; LOGLINES "suite shard 3" 'not ok 4 - the thing' > "$T/log-601"; RUN
[ "$(NA)" = 1 ] && RCA | grep -qF 'suite shard 3: not ok 4 - the thing' && ok || bad "W6: a red queue batch is a red PR (alerts $(NA)): $(RCA)"
FRESH; SEED .; : > "$T/runs-$H1"; BATCH true; RUN
[ "$(NA)" = 0 ] && [ -z "$(MARK)" ] && ok || bad "W7: a later green batch means the PR is not red: $(RCA)"
FRESH; SEED .; : > "$T/runs-$H1"; RUN
[ "$(NA)" = 0 ] && ok || bad "W7: no red run, no alert: $(RCA)"

# W8 the CI cap
A() { jq -nc --arg a "$1" --arg d "$2" --arg r "$REDWHY" '{at:"2026-12-24 01:00:00Z",action:$a,reason:$r,detail:$d}'; }
FRESH; SEED ".fixrounds = 0 | .ci_lineage_url = \"$URL\" | .ci_lineage_from = \"0\" | .attempts = [$(A mechanical "merged origin/main into ticket/TK-9 and pushed bbbbbbbb (mc_rebase rc=0)"),$(A regen "regenerated ticket/TK-9: pushed 11111111 over head8=bbbbbbbb (mc_rebase rc=0)")]"
BRENV=(BR_CI_REPAIR_ROUNDS=2 BR_SUPERSEDE_SETTLE_SECS=0 BR_RED_CAPPED_RECHECK_S=0); RUN
[ "$(jq -r .outcome "$RECF")" = CI_PARKED ] && ok || bad "W8 fixture: the CI cap must park: $(tail -4 "$LOGF")"
[ "$(NA)" = 1 ] && RCA | grep -qF 'fix rounds used up (ci-cap)' && ok || bad "W8: the CI cap park alerts, got $(NA): $(RCA)"
RUNGS() { grep ' tick: candidates=' "$LOGF" | tail -n 1 | grep -oE '[[:space:]]rungs=[0-9]+' | tr -d ' '; }
[ "$(RUNGS)" = "rungs=1" ] && ok || bad "W8: the tick that parks takes one rung: $(RUNGS)"
RUN; [ "$(NA)" = 1 ] && ok || bad "W8: a parked PR alerts once, got $(NA)"
[ "$(RUNGS)" = "rungs=0" ] && ok || bad "W8: a PR that is parked already takes no rung: $(RUNGS)"

# W9
FRESH; SEED '.outcome = "ABANDONED"'; RUN
[ "$(NA)" = 1 ] && RCA | grep -qF 'fix rounds used up (abandoned)' && ok || bad "W9: an abandoned record on an open red PR alerts, got $(NA): $(tail -3 "$LOGF")"

# W10
FRESH; SEED .; scratch_rm "$T/log-501"; RUN
[ "$(NA)" = 0 ] && [ -z "$(MARK)" ] && ok || bad "W10: an unreadable log makes no claim (alerts $(NA), mark '$(MARK)')"
[ "$(grep -c 'the failed log of run 501 could not be read' "$LOGF")" = 1 ] && ok || bad "W10: one say line names the run: $(tail -4 "$LOGF")"
LOGLINES "$CHECK" '##[error]tests/x.sh: line 5: unexpected token' > "$T/log-501"; REOPEN; RUN
[ "$(NA)" = 0 ] && ok || bad "W10: inside the look window there is no second look"
BRENV+=(BR_RED_CAPPED_RECHECK_S=0); REOPEN; RUN
[ "$(NA)" = 1 ] && ok || bad "W10: the alert is sent when the log can be read, got $(NA)"

# W11, W12
FRESH; SEED .; BRENV+=(BR_RED_CAPPED_ALERT=0); RUN
[ "$(NA)" = 0 ] && [ -z "$(MARK)" ] && [ "$(NL)" = 0 ] && ok || bad "W11: the knob at 0 is today's path: $(RCA)"
FRESH; SEED '.outcome = "ABANDONED"'; before=$(cat "$RECF"); : > "$H/flags/blocked-resolver-observe"; RUN; rm -f "$H/flags/blocked-resolver-observe"
[ "$(NA)" = 0 ] && [ "$(cat "$RECF")" = "$before" ] && ok || bad "W12: observe writes nothing ($(RCA))"
[ "$(grep -c "WOULD alert.*$CHECK" "$LOGF")" = 1 ] && ok || bad "W12: observe prints one WOULD alert line: $(tail -4 "$LOGF")"

# W13 three PRs, two ticks
FRESH; : > "$H/state/merge-conductor/pr-state.tsv"
for i in 21 22 23; do
  mkdir -p "$T/pr$i"; sha=$(printf '%040d' "$i"); echo "5$i" > "$T/runs-$sha"; LOGLINES "$CHECK" "##[error]pr $i is red" > "$T/log-5$i"
  printf '%s' "$sha" > "$T/pr$i/prhead"; printf 'ticket/ts-%s' "$i" > "$T/pr$i/prbranch"; printf 'TK-%s: a thing' "$i" > "$T/pr$i/prtitle"
  jq -nc --arg k "tproj-TK-$i" '{project:"tproj",rkey:$k,outcome:"ABANDONED",attempts:[]}' > "$T/rec.json"
  mkdir -p "${RECF%/*}"; mv "$T/rec.json" "${RECF%/*}/tproj-TK-$i.json"
  printf 'o/tproj#%s\tRED_TWICE\t%s\t%s\t%s\t-\t%s\t%s\n' "$i" "$(date -u +%s)" "$sha" "$sha" "$REDWHY" "https://github.com/o/tproj/pull/$i" >> "$H/state/merge-conductor/pr-state.tsv"
done
BRENV+=(BR_RED_CAPPED_RECHECK_S=0); RUN; RUN
[ "$(NA)" = 3 ] && [ "$(RCA | grep -oE 'pr 2[123] is red' | sort -u | grep -c .)" = 3 ] && ok || bad "W13: 3 red PRs over 2 ticks are exactly 3 alerts, got $(NA): $(RCA)"

# W14
FRESH; SEED '.outcome = "ABANDONED"'; echo CLOSED > "$T/prstate"; RUN
[ "$(NA)" = 0 ] && ok || bad "W14: a closed PR needs no alert: $(RCA)"

# ── Part P ────────────────────────────────────────────────────────────────
# PE <want "check|line"> <log lines...>
PE() {
  local want="$1" got; shift
  got=$( [ -r "$FRAG" ] && . "$FRAG" >/dev/null 2>&1; printf '%s\n' "$@" | brca_first_error 2>/dev/null )
  [ "$got" = "$(printf '%s' "$want" | tr '|' '\t')" ] && ok || bad "P: want '$want', got '$got'"
}
TS='2026-12-24T01:00:00.1234567Z'
PE 'lint|x.sh: line 5: bad'     "lint	run	$TS ok" "lint	run	$TS ##[error]x.sh: line 5: bad"
PE 'lint|BAD: d1'               "lint	run	$TS BAD: d1"
PE 'lint|FAIL: a thing'         "lint	run	$TS passed" "lint	run	$TS FAIL: a thing"
PE 'lint|✗ the rule'            "lint	run	$TS ✗ the rule"
PE 'lint|TypeError: x is null'  "lint	run	$TS TypeError: x is null"
PE 'lint|src/a.ts(3,1): error TS2304: no name' "lint	run	$TS src/a.ts(3,1): error TS2304: no name"
PE 'unit|not ok 2 - b'          "unit	run	$TS ok 1 - a" "unit	run	$TS not ok 2 - b"
PE 'lint|no error line in the log' "lint	run	$TS ##[error]Process completed with exit code 1."
PE 'lint|no error line in the log' "lint	run	$TS 0 errors" "lint	run	$TS 12 passed, 0 failed" "lint	run	$TS PASS=9 FAIL=0" "lint	run	$TS shellcheck --severity=error a.sh"
PE 'b|FAIL: real'               "a	run	$TS 0 errors, 0 failures" "b	run	$TS FAIL: real"
# the REST shim's shape: a header per job, raw lines under it
PE "$CHECK|FAIL: a thing"       "=== $CHECK ===" "$TS ##[group]Run it" "$TS error: step text" "$TS ##[endgroup]" "$TS FAIL: a thing"
PE '' 'a line with no job name'
PE ''

# ── K ─────────────────────────────────────────────────────────────────────
K() { jq -r .default "$DIR/catalog/lanes.d/blocked-resolver.knobs.d/$1.json" 2>/dev/null; }
[ "$(K BR_RED_CAPPED_ALERT)" = 1 ] && [ "$(K BR_RED_CAPPED_RECHECK_S)" = 21600 ] && [ "$(K BR_RED_CAPPED_TEXT_CHARS)" = 240 ] && ok || bad "K: the 3 knobs are registered with their defaults"

echo "br-red-capped.bh-11869-test: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
