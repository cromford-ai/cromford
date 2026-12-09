#!/bin/bash
# tests/mc-closed-unmerged-reoffer.bh-11379-test.sh — BH-11379 W3 (#9557 item
# 8): a harness PR closed without a merge while its issue is open releases the
# ticket's custody lease and re-offers the ticket, once per PR. Before this the
# settle sent one alert "rebuild or close the issue" and nothing else.
# The code: bin/merge-conductor.d/bh-11379-closed-reoffer.sh (mc_closed_reoffer),
# the call in fragment 5200 of config/merge-conductor.d/ (rendered into
# bin/merge-conductor.sh), knob MC_CLOSED_REOFFER.
#
# Part A (the fragment sourced; custody, comments and the PR probe are stubs;
# bin/queue-line-put.sh is the real script in a scratch harness):
#   C1 closed unmerged, row owned by a lane -> custody release `reoffer`
#      --deadline-min 0, 1 queue line (key, ticket id, size, kind from the
#      record), the attempt row, CLOSED_REOFFERED, rc 0
#   C2 the second call -> rc 0, no custody write, still 1 queue line
#   C3 an open successor (open list, or a probe) -> no re-offer, custody next
#      wait --pr <successor>, CLOSED_SUPERSEDED; a closed successor -> re-offer;
#      an unread successor -> rc 1, no attempt row
#   C4 a pr-owner-sweep guard close -> custody settle closed, no queue line,
#      CLOSED_GUARD; a stale close by the same sweep is not a guard
#   C5 MC_CLOSED_REOFFER=0 -> rc 1, no call at all
#   C6 custody row unread / release rc 1 / comments unread / queue-line-put
#      refuses / release rc 9 (another writer holds the lease) -> rc 1, no
#      attempt row, no queue line; a custodian-owned row still re-offers; no
#      key -> rc 1
#   C9 the harness closed the PR itself -> rc 1 (today's alert), no queue line,
#      no custody write: the row was ABANDONED, the record holds a
#      .blocked-resolver-abandoned/-superseded marker, or a comment is a
#      bin/blocked-resolver.sh close (ladder abandon, ABANDON hold, rebuild
#      fresh, cirepair and stale re-plan); an unread closer -> rc 1; an open PR
#      on a branch of the same key -> superseded
#   C7 the real bin/board-closeout.sh, stub in-app board: PR_CREATED -> in_progress
#      (review-probe gate on) or review (gate off), never done; PR_MERGED -> done
#   C8 the knob row exists, default 1, read in the fragment
# Part B (the WHOLE bin/merge-conductor.sh tick, gh stubbed, custody stubbed
# by a scratch fragment):
#   E1 #901 closed unmerged, issue #77 open -> row CLOSED, 1 queue line for
#      DM-77, custody release, 0 "rebuild or close" alerts
#   E2 the next tick -> no new queue line, no new custody write, 0 alerts
#   E3 MC_CLOSED_REOFFER=0, #902 / issue #78 -> the alert of today, no queue line
#   E5 a row the blocked-resolver ABANDONED, #904 / issue #80 -> CLOSED, the
#      alert of today, no queue line, no lease release
#   E4 observe mode (no flags/merge-conductor-actions), #903 / issue #79 -> the
#      alert of today, no queue line (the re-offer is a write)
# Run: HARNESS_TEST_SANDBOX=1 bash tests/mc-closed-unmerged-reoffer.bh-11379-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "ok: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: closed-reoffer-11379: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v flock >/dev/null || { echo "FAIL: flock missing"; exit 1; }
unset MC_CLOSED_REOFFER MC_CLOSER_TXT
FRAG_REL=bin/merge-conductor.d/bh-11379-closed-reoffer.sh
[ -r "$DIR/$FRAG_REL" ] && ok "the fragment exists" || bad "missing $FRAG_REL"

# ============================================================================
# Part A — the fragment, sourced. Own subshell; exits its fail count.
# ============================================================================
(
  PASS=0; FAIL=0
  A="$T/a"; H="$A/h"; MC_H="$H"; FX="$A/fx"
  mkdir -p "$H/bin" "$H/logs" "$H/builds" "$FX" || exit 91
  cp "$DIR/bin/queue-line-put.sh" "$H/bin/" || exit 92
  export HARNESS="$H" LANE_GATE_DISABLE=1
  SLUG=example-org/demo-os; LOG="$A/mc.log"; MC_ATTEMPTS="$A/attempts.txt"; : > "$MC_ATTEMPTS"
  Q="$H/logs/READY-QUEUE.log"
  mc_log() { echo "$*" >> "$LOG"; }
  mc_attempt_has() { grep -qxF "$1" "$MC_ATTEMPTS"; }
  mc_attempt_put() { echo "$1" >> "$MC_ATTEMPTS"; }
  mc_issue_of() { basename "${1:-x}" | sed -nE 's/^.*-[A-Za-z]+-([0-9]+)-[0-9]+$/\1/p'; }
  # FX/pr-<n>: OPEN|CLOSED (rc 0); missing file: rc 75.
  mc_rest_pr_json() { echo "$2" >> "$FX/probes"
    local s; s=$(cat "$FX/pr-$2" 2>/dev/null) || return 75; jq -nc --arg s "$s" '{STATE: $s}'; }
  # FX/comments.json, rc from FX/comments-rc.
  mc_issue_comments_read() { [ "$(cat "$FX/comments-rc" 2>/dev/null || echo 0)" = 0 ] || return 75
    cat "$FX/comments.json" 2>/dev/null || echo '[]'; }
  # Custody: every call recorded; row body from FX/row.json; rc from FX/<verb>-rc.
  _cs() { local v="$1"; shift; printf '%s %s\n' "$v" "$*" >> "$FX/custody"; return "$(cat "$FX/$v-rc" 2>/dev/null || echo 0)"; }
  custody_row()     { _cs row "$@"; local r=$?; [ "$r" = 0 ] && cat "$FX/row.json"; return "$r"; }
  custody_release() { _cs release "$@"; }
  custody_next()    { _cs next "$@"; }
  custody_settle()  { _cs settle "$@"; }
  # shellcheck source=/dev/null
  . "$DIR/$FRAG_REL" || exit 93
  declare -F mc_closed_reoffer >/dev/null || { echo "FAIL: mc_closed_reoffer not defined"; exit 94; }
  declare -f custody_row | grep -q '_cs row' || { echo "FAIL: the fragment replaced the custody stub"; exit 95; }

  okA()  { PASS=$((PASS+1)); echo "ok: $1"; }
  badA() { FAIL=$((FAIL+1)); echo "FAIL: closed-reoffer-11379: $1"; }
  REC="$H/builds/demo-os-DM-77-202612050001"
  mkdir -p "$REC" && printf '{"ticket_id":"77","key":"DM-77"}\n' > "$REC/job.json" \
    && printf 'KIND_HINT: feature\nKIND: bug\n' > "$REC/kind.txt" && printf '## Size\nSIZE: S\n' > "$REC/plan.md" || exit 96
  owned() { printf '{"ok":true,"owned":true,"row":{"owner_lane":"%s","settled_at":null,"next_action":null}}' "$1" > "$FX/row.json"; }
  reset() { : > "$LOG"; : > "$MC_ATTEMPTS"; rm -f "$Q" "$FX"/*; unset MC_CLOSED_REOFFER; MC_CLOSER_TXT=""; owned pool; }
  calls() { if [ -f "$FX/custody" ]; then cut -d' ' -f1 "$FX/custody" | tr '\n' ' '; fi; }
  qlines() { if [ -f "$Q" ]; then grep -c "^${1:-DM-77} " "$Q"; else echo 0; fi; }
  att() { grep -c '^closedreoffer ' "$MC_ATTEMPTS"; }

  # ---- C1 ------------------------------------------------------------------
  reset
  mc_closed_reoffer demo-os "$SLUG" 501 "$REC" ticket/dm-77 "600 601"; rc=$?
  [ "$rc" = 0 ] && okA "C1: rc 0 (handled, no alert)" || badA "C1: rc $rc, want 0"
  [ "$(calls)" = "row release " ] && okA "C1: custody row then release" || badA "C1: custody calls '$(calls)'"
  grep -qx 'release demo-os DM-77 pool reoffer --deadline-min 0 --evidence closed-unmerged example-org/demo-os#501, issue open' "$FX/custody" \
    && okA "C1: release by the owner lane, next_action reoffer, deadline now" || badA "C1: release argv: $(grep release "$FX/custody")"
  [ "$(qlines)" = 1 ] && okA "C1: one queue line" || badA "C1: queue lines $(qlines)"
  grep -q '^DM-77 77 size=S kind=bug :: closed-unmerged: example-org/demo-os#501 .* project=demo-os$' "$Q" \
    && okA "C1: the line carries the record's ticket id, size and kind" || badA "C1: queue line: $(cat "$Q" 2>/dev/null)"
  grep -qx "closedreoffer $SLUG#501 DM-77" "$MC_ATTEMPTS" && okA "C1: the attempt row" || badA "C1: attempts: $(cat "$MC_ATTEMPTS")"
  grep -q 'CLOSED_REOFFERED DM-77 lease released by pool' "$LOG" && okA "C1: CLOSED_REOFFERED line" || badA "C1: log: $(cat "$LOG")"

  # ---- C2 ------------------------------------------------------------------
  : > "$FX/custody"
  mc_closed_reoffer demo-os "$SLUG" 501 "$REC" ticket/dm-77 ""; rc=$?
  [ "$rc" = 0 ] && okA "C2: second call rc 0" || badA "C2: rc $rc"
  [ -z "$(calls)" ] && okA "C2: no custody call" || badA "C2: custody calls '$(calls)'"
  [ "$(qlines)" = 1 ] && [ "$(att)" = 1 ] && okA "C2: still 1 queue line, 1 attempt row" || badA "C2: lines $(qlines) attempts $(att)"

  # ---- C3 ------------------------------------------------------------------
  reset; MC_CLOSER_TXT="closed by operator; successor https://github.com/example-org/demo-os/pull/88"
  mc_closed_reoffer demo-os "$SLUG" 501 "$REC" ticket/dm-77 "12 88 90"; rc=$?
  [ "$rc" = 0 ] && okA "C3: open successor rc 0" || badA "C3: rc $rc"
  [ "$(qlines)" = 0 ] && okA "C3: no re-offer" || badA "C3: queue lines $(qlines)"
  [ ! -f "$FX/probes" ] && okA "C3: a successor on the open list costs no probe" || badA "C3: probes $(cat "$FX/probes")"
  grep -qx 'next demo-os DM-77 pool wait --state pr_open --pr 88 --evidence closed-unmerged example-org/demo-os#501; successor #88 open' "$FX/custody" \
    && okA "C3: custody next pr_open --pr 88" || badA "C3: custody: $(cat "$FX/custody" 2>/dev/null)"
  grep -q 'CLOSED_SUPERSEDED DM-77 successor=#88' "$LOG" && [ "$(att)" = 1 ] && okA "C3: CLOSED_SUPERSEDED + attempt row" || badA "C3: log $(cat "$LOG")"
  reset; MC_CLOSER_TXT="closed by operator; successor https://github.com/example-org/demo-os/pull/88"; echo OPEN > "$FX/pr-88"
  mc_closed_reoffer demo-os "$SLUG" 501 "$REC" ticket/dm-77 ""; rc=$?
  [ "$rc" = 0 ] && [ "$(qlines)" = 0 ] && [ "$(cat "$FX/probes")" = 88 ] && okA "C3: a probe that answers OPEN is superseded" || badA "C3: probe OPEN rc $rc lines $(qlines)"
  reset; MC_CLOSER_TXT="closed by operator; successor https://github.com/example-org/demo-os/pull/88"; echo CLOSED > "$FX/pr-88"
  mc_closed_reoffer demo-os "$SLUG" 501 "$REC" ticket/dm-77 ""; rc=$?
  [ "$rc" = 0 ] && [ "$(qlines)" = 1 ] && grep -q CLOSED_REOFFERED "$LOG" && okA "C3: a closed successor -> re-offer" || badA "C3: closed successor rc $rc lines $(qlines)"
  reset; MC_CLOSER_TXT="closed by operator; successor https://github.com/example-org/demo-os/pull/88"
  mc_closed_reoffer demo-os "$SLUG" 501 "$REC" ticket/dm-77 ""; rc=$?
  [ "$rc" = 1 ] && [ "$(att)" = 0 ] && [ "$(qlines)" = 0 ] && okA "C3: an unread successor -> rc 1, no attempt row" || badA "C3: unread successor rc $rc att $(att)"
  reset; MC_CLOSER_TXT="closed by operator; successor https://github.com/Other/repo/pull/88"
  mc_closed_reoffer demo-os "$SLUG" 501 "$REC" ticket/dm-77 "88"; rc=$?
  [ "$rc" = 0 ] && [ "$(qlines)" = 1 ] && okA "C3: another repo's PR is not a successor" || badA "C3: other repo rc $rc lines $(qlines)"

  # ---- C4 ------------------------------------------------------------------
  reset
  jq -nc '[{body:"Looks fine"},{body:"Closing this one: #612 is the PR for DM-77 that we are landing, so this one is a duplicate. If it has something #612 does not, reopen it and say so.\n\n_bin/pr-owner-sweep.sh_\n"}]' > "$FX/comments.json"
  mc_closed_reoffer demo-os "$SLUG" 501 "$REC" ticket/dm-77 ""; rc=$?
  [ "$rc" = 0 ] && okA "C4: guard close rc 0" || badA "C4: rc $rc"
  [ "$(qlines)" = 0 ] && okA "C4: no re-offer" || badA "C4: queue lines $(qlines)"
  grep -q '^settle demo-os DM-77 merge-conductor closed --evidence closed-unmerged guard example-org/demo-os#501: Closing this one: #612' "$FX/custody" \
    && okA "C4: custody settled closed with the reason" || badA "C4: custody: $(cat "$FX/custody" 2>/dev/null)"
  grep -q 'CLOSED_GUARD DM-77' "$LOG" && [ "$(att)" = 1 ] && okA "C4: CLOSED_GUARD + attempt row" || badA "C4: log $(cat "$LOG")"
  reset; echo 1 > "$FX/settle-rc"
  jq -nc '[{body:"Closing this one: DM-77 already shipped in #612.\n\n_bin/pr-owner-sweep.sh_"}]' > "$FX/comments.json"
  mc_closed_reoffer demo-os "$SLUG" 501 "$REC" ticket/dm-77 ""; rc=$?
  [ "$rc" = 1 ] && [ "$(att)" = 0 ] && [ "$(qlines)" = 0 ] && okA "C4: a failed settle -> rc 1, no attempt row" || badA "C4: failed settle rc $rc att $(att)"
  reset
  jq -nc '[{body:"Closing this. Nothing has moved on it for 20 days: no new commits and no new review.\n\n_bin/pr-owner-sweep.sh_"}]' > "$FX/comments.json"
  mc_closed_reoffer demo-os "$SLUG" 501 "$REC" ticket/dm-77 ""; rc=$?
  [ "$rc" = 0 ] && [ "$(qlines)" = 1 ] && ! grep -q '^settle' "$FX/custody" && okA "C4: a stale close is not a guard -> re-offer" || badA "C4: stale close rc $rc lines $(qlines)"

  # ---- C5 ------------------------------------------------------------------
  reset
  MC_CLOSED_REOFFER=0 mc_closed_reoffer demo-os "$SLUG" 501 "$REC" ticket/dm-77 ""; rc=$?
  [ "$rc" = 1 ] && [ -z "$(calls)" ] && [ "$(qlines)" = 0 ] && [ "$(att)" = 0 ] && okA "C5: knob 0 -> rc 1, nothing called" \
    || badA "C5: rc $rc calls '$(calls)' lines $(qlines)"

  # ---- C6 ------------------------------------------------------------------
  reset; echo 1 > "$FX/row-rc"
  mc_closed_reoffer demo-os "$SLUG" 501 "$REC" ticket/dm-77 ""; rc=$?
  [ "$rc" = 1 ] && [ "$(att)" = 0 ] && [ "$(qlines)" = 0 ] && okA "C6: custody row unread -> rc 1, no attempt, no line" || badA "C6: row unread rc $rc att $(att) lines $(qlines)"
  reset; echo 1 > "$FX/release-rc"
  mc_closed_reoffer demo-os "$SLUG" 501 "$REC" ticket/dm-77 ""; rc=$?
  [ "$rc" = 1 ] && [ "$(att)" = 0 ] && [ "$(qlines)" = 0 ] && okA "C6: release rc 1 -> rc 1, no attempt, no line" || badA "C6: release fail rc $rc att $(att) lines $(qlines)"
  reset; echo 1 > "$FX/comments-rc"
  mc_closed_reoffer demo-os "$SLUG" 501 "$REC" ticket/dm-77 ""; rc=$?
  [ "$rc" = 1 ] && [ "$(att)" = 0 ] && [ -z "$(calls)" ] && okA "C6: comments unread -> rc 1, no custody write" || badA "C6: comments unread rc $rc calls '$(calls)'"
  reset
  mc_closed_reoffer demo-os "$SLUG" 501 "" "feature/x" ""; rc=$?
  [ "$rc" = 1 ] && [ "$(att)" = 0 ] && okA "C6: no key -> rc 1" || badA "C6: no key rc $rc"
  reset; mkdir -p "$Q" 2>/dev/null   # a directory: queue-line-put.sh cannot append
  mc_closed_reoffer demo-os "$SLUG" 501 "$REC" ticket/dm-77 ""; rc=$?
  rmdir "$Q" 2>/dev/null
  [ "$rc" = 1 ] && [ "$(att)" = 0 ] && okA "C6: queue-line-put refuses -> rc 1, no attempt" || badA "C6: queue put fail rc $rc att $(att)"
  reset; owned custodian
  mc_closed_reoffer demo-os "$SLUG" 501 "$REC" ticket/dm-77 ""; rc=$?
  [ "$rc" = 0 ] && [ "$(calls)" = "row " ] && [ "$(qlines)" = 1 ] && okA "C6: custodian-owned row -> no release, re-offered" || badA "C6: custodian rc $rc calls '$(calls)'"
  reset; echo 2 > "$FX/row-rc"
  mc_closed_reoffer demo-os "$SLUG" 501 "" ticket/dm-77 ""; rc=$?
  [ "$rc" = 0 ] && [ "$(calls)" = "row " ] && grep -q '^DM-77 - size=M kind=feature ' "$Q" && okA "C6: no custody row, no record -> the branch key, defaults" \
    || badA "C6: no row rc $rc calls '$(calls)' q $(cat "$Q" 2>/dev/null)"
  reset; echo 9 > "$FX/release-rc"
  mc_closed_reoffer demo-os "$SLUG" 501 "$REC" ticket/dm-77 ""; rc=$?
  [ "$rc" = 1 ] && [ "$(qlines)" = 0 ] && [ "$(att)" = 0 ] && grep -q 'another writer holds the custody lease of DM-77' "$LOG" \
    && okA "C6: release rc 9 (another writer holds the lease) -> rc 1, no re-offer" || badA "C6: rc 9 rc $rc lines $(qlines) att $(att)"

  # ---- C9 the harness closed the PR itself: no re-offer, today's alert -----
  # declined <label>: rc 1, no queue line, no attempt row, no custody write.
  declined() {
    local rc="$1"
    if [ "$rc" = 1 ] && [ "$(qlines)" = 0 ] && [ "$(att)" = 0 ] && [ -z "$(calls)" ] && grep -q 'CLOSED_REOFFER declined for DM-77' "$LOG"; then
      okA "C9: $2 -> declined (rc 1, no line, no attempt, no custody write)"
    else
      badA "C9: $2: rc $rc lines $(qlines) att $(att) calls '$(calls)' log $(cat "$LOG")"
    fi
  }
  reset
  MC_CLOSED_PREV_STATE=ABANDONED mc_closed_reoffer demo-os "$SLUG" 501 "$REC" ticket/dm-77 ""; declined $? "the conductor row was ABANDONED"
  reset; : > "$REC/.blocked-resolver-abandoned"
  mc_closed_reoffer demo-os "$SLUG" 501 "$REC" ticket/dm-77 ""; declined $? "record .blocked-resolver-abandoned"
  rm -f "$REC/.blocked-resolver-abandoned"
  reset; : > "$REC/.blocked-resolver-superseded"
  mc_closed_reoffer demo-os "$SLUG" 501 "$REC" ticket/dm-77 ""; declined $? "record .blocked-resolver-superseded"
  rm -f "$REC/.blocked-resolver-superseded"
  for cb in 'Abandoned by `bin/blocked-resolver.sh` after its ladder was exhausted. What was tried:\n- rebuild 2 of 2' \
            'Closing this PR because #77 says ABANDON.\n\nThe ticket is left as it is.' \
            'Superseded by a fresh build against current main (blocked-resolver: conflict, rebuild 1 of 2). This branch is left in place.' \
            'Superseded by #612 (narrower re-plan): https://github.com/example-org/demo-os/pull/612. This PR was parked.' \
            'Superseded by #613 (re-plan after no movement): https://github.com/example-org/demo-os/pull/613.'; do
    reset; jq -nc --arg b "$(printf '%b' "$cb")" '[{body:"Looks fine"},{body:$b}]' > "$FX/comments.json"
    mc_closed_reoffer demo-os "$SLUG" 501 "$REC" ticket/dm-77 ""; declined $? "resolver close comment '${cb:0:40}'"
  done
  reset; jq -nc '[{body:"We might say ABANDON later. Closing this PR because I want to."}]' > "$FX/comments.json"
  mc_closed_reoffer demo-os "$SLUG" 501 "$REC" ticket/dm-77 ""; rc=$?
  [ "$rc" = 0 ] && [ "$(qlines)" = 1 ] && okA "C9: a comment that only mentions ABANDON is not a resolver close -> re-offer" || badA "C9: mention rc $rc lines $(qlines)"
  reset; MC_CLOSER_TXT="closer unread (HTTP 502)"
  mc_closed_reoffer demo-os "$SLUG" 501 "$REC" ticket/dm-77 ""; rc=$?
  [ "$rc" = 1 ] && [ "$(qlines)" = 0 ] && [ "$(att)" = 0 ] && [ -z "$(calls)" ] && okA "C9: closer unread -> rc 1, no re-offer" || badA "C9: closer unread rc $rc lines $(qlines)"
  # An open PR whose head branch names the same key is a successor (the
  # re-plan or rebuild PR), even when the closed PR's timeline does not cite it.
  reset
  MC_OPEN_HEADS=$'501\tticket/dm-77\n600\tticket/dm-12\n640\tticket/dm-77-r2' mc_closed_reoffer demo-os "$SLUG" 501 "$REC" ticket/dm-77 "600 640"; rc=$?
  [ "$rc" = 0 ] && [ "$(qlines)" = 0 ] && grep -q 'CLOSED_SUPERSEDED DM-77 successor=#640' "$LOG" && [ "$(att)" = 1 ] \
    && grep -q '^next demo-os DM-77 pool wait --state pr_open --pr 640 ' "$FX/custody" \
    && okA "C9: an open PR on a branch of the same key -> superseded, no re-offer" || badA "C9: open head rc $rc lines $(qlines) log $(cat "$LOG")"
  reset
  MC_OPEN_HEADS=$'600\tticket/dm-12\n601\tagent/DM-770' mc_closed_reoffer demo-os "$SLUG" 501 "$REC" ticket/dm-77 "600 601"; rc=$?
  [ "$rc" = 0 ] && [ "$(qlines)" = 1 ] && okA "C9: open PRs of other keys (DM-12, DM-770) -> re-offer" || badA "C9: other keys rc $rc lines $(qlines)"
  exit "$FAIL"
) ; FA=$?
[ "$FA" = 0 ] && ok "Part A: all cases" || bad "Part A: $FA failure(s) (rc $FA)"

# ---- C8 the knob row -------------------------------------------------------
K="$DIR/catalog/lanes.d/merge-conductor.knobs.d/MC_CLOSED_REOFFER.json"
jq -e --arg r "$FRAG_REL" '.env == "MC_CLOSED_REOFFER" and .default == 1 and .min == 0 and .max == 1 and .read_in == $r' "$K" >/dev/null 2>&1 \
  && ok "C8: knob row" || bad "C8: knob row $K: env MC_CLOSED_REOFFER, default 1, 0..1, read in $FRAG_REL"
grep -q 'mc_closed_reoffer' "$DIR/config/merge-conductor.d/5200-never-on-a-lane-run-machine-bh-6890-the.txt" \
  && ok "C8: fragment 5200 calls mc_closed_reoffer" || bad "C8: fragment 5200 does not call mc_closed_reoffer"

# ---- C7 in-app `done` only at merge (#9557 acceptance) ---------------------
# The real bin/board-closeout.sh against a stub in-app board (curl fake, 0
# network). The board contract: `done` MEANS MERGED. PR_CREATED goes to
# `in_progress` (review-probe gate on, BH-9987) or `review` (gate off), never
# `done`. PR_MERGED goes to `done`.
C7H="$T/c7/h"; C7B="$T/c7/fakebin"; C7R="$C7H/builds/c7"
mkdir -p "$C7H/state" "$C7H/flags" "$C7H/env" "$C7H/catalog" "$C7H/logs" "$C7R" "$C7B" || exit 1
if scratch_install_closure bin/board-closeout.sh "$C7H" >/dev/null; then
  cat > "$C7H/bin/fleet-conf.sh" <<'SH'
#!/bin/bash
case "$2" in prod) echo "https://app.example.test" ;; board_prefix) echo "/api/board" ;; *) exit 1 ;; esac
SH
  printf '#!/bin/bash\necho tok-fixture-board\n' > "$C7H/bin/internal-token-for.sh"
  printf '#!/bin/bash\necho OK\n' > "$C7H/bin/triage-gate.sh"
  cat > "$C7B/curl" <<'STUB'
#!/bin/bash
URL="${!#}"; BODY=""
for a in "$@"; do [ "${prev:-}" = -d ] && BODY="$a"; prev="$a"; done
case "$URL" in
  https://app.example.test/*/comments) echo '{"comment":{"id":"c1"}}' ;;
  https://app.example.test/*/move) printf '%s\n' "$BODY" >> "$C7_MOVES"
    printf '{"ticket":{"status":"%s"}}\n' "$(printf '%s' "$BODY" | jq -r .toStatus)" ;;
  *) exit 7 ;;
esac
STUB
  chmod +x "$C7H/bin/fleet-conf.sh" "$C7H/bin/internal-token-for.sh" "$C7H/bin/triage-gate.sh" "$C7B/curl"
  printf '## QA screens\n- /clients\n' > "$C7R/plan.md"
  c7() { # c7 <RESULT line> [env ...] -> C7_RC, C7_MOVED
    local r="$1"; shift; : > "$T/c7/moves"; echo "$r" > "$C7R/RESULT"
    env PATH="$C7B:$PATH" HARNESS="$C7H" C7_MOVES="$T/c7/moves" BUILDER_DIRECT=1 LANE_GATE_DISABLE=1 JOBS_ALERT=0 "$@" \
      "$C7H/bin/board-closeout.sh" demo-os T77 DM-77 "$C7R" >/dev/null 2>"$T/c7/err"; C7_RC=$?
    C7_MOVED=$(jq -r .toStatus "$T/c7/moves" 2>/dev/null | tr '\n' ' ' | sed 's/ $//')
  }
  c7 "PR_CREATED https://github.com/example-org/demo-os/pull/501"
  [ "$C7_RC" = 0 ] && [ "$C7_MOVED" = in_progress ] && ok "C7: PR_CREATED (gate on) -> in_progress, not done" \
    || bad "C7: PR_CREATED gate on: rc $C7_RC moved '$C7_MOVED' ($(tail -2 "$T/c7/err"))"
  c7 "PR_CREATED https://github.com/example-org/demo-os/pull/501" REVIEW_PROBE_REQUIRE=0
  [ "$C7_RC" = 0 ] && [ "$C7_MOVED" = review ] && ok "C7: PR_CREATED (gate off) -> review, not done" \
    || bad "C7: PR_CREATED gate off: rc $C7_RC moved '$C7_MOVED' ($(tail -2 "$T/c7/err"))"
  c7 "PR_MERGED https://github.com/example-org/demo-os/pull/501"
  [ "$C7_RC" = 0 ] && [ "$C7_MOVED" = done ] && ok "C7: PR_MERGED -> done" \
    || bad "C7: PR_MERGED: rc $C7_RC moved '$C7_MOVED' ($(tail -2 "$T/c7/err"))"
else
  bad "C7: cannot install the bin/board-closeout.sh closure"
fi

# ============================================================================
# Part B — the whole tick.
# ============================================================================
# shellcheck source=tests/lib/fixture-harness.sh
. "$DIR/tests/lib/fixture-harness.sh" || exit 1
export HARNESS="$T/h"
unset LANE_GATE_DISABLE
fx_mc_harness "$DIR" "$T" || exit 1
fx_conductor_tick "$DIR" "$T" || exit 1
mkdir -p "$T/h/bin/merge-conductor.d" || exit 1
[ -f "$DIR/$FRAG_REL" ] && cp "$DIR/$FRAG_REL" "$T/h/bin/merge-conductor.d/"
cp "$DIR/bin/queue-line-put.sh" "$T/h/bin/" || exit 1
# The PR comment list (gh_rest_issue_comments) the guard read uses; a box has it.
( cd "$DIR" && scratch_install_closure bin/lib/gh-rest-list.sh "$T/h" >/dev/null ) || exit 1
# Custody is a scratch fragment loaded after the one under test: every call
# recorded, the row owned by the lane `pool`.
cat > "$T/h/bin/merge-conductor.d/zz-test-custody.sh" <<EOF
_tcs() { printf '%s\n' "\$*" >> "$T/custody.txt"; }
custody_row()     { _tcs row "\$@"; printf '{"ok":true,"owned":true,"row":{"owner_lane":"pool","settled_at":null}}'; }
custody_release() { _tcs release "\$@"; }
custody_next()    { _tcs next "\$@"; }
custody_settle()  { _tcs settle "\$@"; }
EOF
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/alerts.txt"\nexit 0\n' "$T" > "$T/h/bin/lane-alert.sh"; chmod +x "$T/h/bin/lane-alert.sh"
printf '#!/bin/bash\necho "" > "$4"; exit 0\n' > "$T/h/bin/agent-call.sh"; chmod +x "$T/h/bin/agent-call.sh"
printf 'demo example-org/demo https://demo.example - 2 box-demo\n' > "$T/h/fleet.conf"
: > "$T/h/env/global.env"
echo '[]' > "$T/open.json"
cat > "$T/fakebin/gh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$T/gh-calls.txt"
A="\$*"
case "\$A" in
  *"auth token"*) echo faketoken ;;
  *"pr merge"*|*"push"*|*"pr comment"*|*"issue close"*|*"issue comment"*|*"pr review"*|*"pr edit"*|*"-X PATCH"*|*"-X POST"*)
    echo "WRITE: \$A" >> "$T/gh-writes.txt"; exit 1 ;;
  *"pr list -R example-org/demo --state open"*) cat "$T/open.json" ;;
  *"repos/example-org/demo/pulls/"*"/"*) restpr --raw 200 '[]' ;;
  *"repos/example-org/demo/pulls/"*)
    n=\${A#*demo/pulls/}; n=\${n%% *}
    restpr CLOSED deadbee "ticket/dm-\$n" main ;;
  *"repos/example-org/demo/issues/"*"/timeline"*) restpr --raw 200 '[]' ;;
  *"repos/example-org/demo/issues/"*"/comments"*) restpr --raw 200 '[]' ;;
  *"repos/example-org/demo/issues/77"*|*"repos/example-org/demo/issues/78"*|*"repos/example-org/demo/issues/79"*|*"repos/example-org/demo/issues/80"*) restpr --raw 200 '{"number":77,"state":"open"}' ;;
  *"repos/example-org/demo/issues/"*) restpr --raw 200 '{"state":"closed","closed_by":{"login":"operator"}}' ;;
  *"pr list"*) echo "[]" ;;
  *"api rate_limit"*) echo '{"resources":{"core":{"remaining":5000,"limit":5000,"reset":2000000000},"graphql":{"remaining":5000,"limit":5000,"reset":2000000000}}}' ;;
  *) echo "" ;;
esac
exit 0
EOF
chmod +x "$T/fakebin/gh"
. "$DIR/tests/lib/gh-list-bridge.sh" || exit 1
printf '#!/bin/bash\nprintf "{\\"error\\":\\"not found\\"}\\n404\\n"\n' > "$T/fakebin/curl"; chmod +x "$T/fakebin/curl"

ROWS="$T/h/state/merge-conductor/pr-state.tsv"
QB="$T/h/logs/READY-QUEUE.log"
seed() { # seed <pr> <issue> [row state, default WAIT_CI]
  mkdir -p "$T/h/state/merge-conductor" "$T/h/builds/demo-DM-$2-202612050001" || return 1
  printf 'example-org/demo#%s\t%s\t%s\t-\t-\t-\t-\thttps://github.com/example-org/demo/pull/%s\n' "$1" "${3:-WAIT_CI}" "$(date -u +%s)" "$1" >> "$ROWS"
  echo "PR_CREATED https://github.com/example-org/demo/pull/$1" > "$T/h/builds/demo-DM-$2-202612050001/RESULT"
}
state_of() { awk -F'\t' -v k="example-org/demo#$1" '$1==k {print $2}' "$ROWS" | tail -1; }
qcount() { if [ -f "$QB" ]; then grep -c "^$1 " "$QB"; else echo 0; fi; }
ccount() { if [ -f "$T/custody.txt" ]; then grep -c "^$1 " "$T/custody.txt"; else echo 0; fi; }
acount() { if [ -f "$T/alerts.txt" ]; then grep -c "$1" "$T/alerts.txt"; else echo 0; fi; }
run_tick() {
  ( cd "$T" && PATH="$T/fakebin:$PATH" HARNESS="$T/h" HARNESS_SECRET=x MC_PR_PARALLEL=1 \
    MC_MERGE_SETTLE=0 MC_MERGE_TREE=0 MC_DETACHED_REBASE=0 "$@" bash "$T/h/bin/merge-conductor.sh" >/dev/null 2>"$T/tick.err" ) \
    || { echo "tick rc=$? stderr:"; tail -5 "$T/tick.err"; }
}

# ---- E1 ----------------------------------------------------------------------
# The actions mode: the re-offer is a write, so an observe tick never makes it (E4).
touch "$T/h/flags/merge-conductor-actions" || exit 1
seed 901 77 || exit 1
run_tick env LANE_GATE_DISABLE=1
[ "$(state_of 901)" = CLOSED ] && ok "E1: #901 settles CLOSED" || bad "E1: #901 state '$(state_of 901)' (tick.err: $(tail -3 "$T/tick.err"))"
[ "$(qcount DM-77)" = 1 ] && ok "E1: one queue line for DM-77" || bad "E1: queue lines for DM-77: $(qcount DM-77) ($(cat "$QB" 2>/dev/null))"
grep -q '^release demo DM-77 pool reoffer --deadline-min 0' "$T/custody.txt" 2>/dev/null \
  && ok "E1: the lease is released (reoffer)" || bad "E1: custody calls: $(cat "$T/custody.txt" 2>/dev/null)"
[ "$(acount 'rebuild or close the issue')" = 0 ] && ok "E1: no 'rebuild or close' alert" || bad "E1: alerts: $(cat "$T/alerts.txt")"
grep -q 'CLOSED_REOFFERED DM-77' "$T/h/logs/merge-conductor.log" && ok "E1: CLOSED_REOFFERED in the conductor log" \
  || bad "E1: no CLOSED_REOFFERED line ($(grep -i 'closed' "$T/h/logs/merge-conductor.log" | tail -3))"

# ---- E2 ----------------------------------------------------------------------
R1=$(ccount release)
run_tick env LANE_GATE_DISABLE=1
[ "$(qcount DM-77)" = 1 ] && [ "$(ccount release)" = "$R1" ] && ok "E2: the next tick re-offers nothing" \
  || bad "E2: queue $(qcount DM-77), releases $(ccount release) (was $R1)"
[ "$(acount 'rebuild or close the issue')" = 0 ] && ok "E2: still no alert" || bad "E2: alerts: $(cat "$T/alerts.txt")"

# ---- E3 ----------------------------------------------------------------------
seed 902 78 || exit 1
run_tick env LANE_GATE_DISABLE=1 MC_CLOSED_REOFFER=0
[ "$(state_of 902)" = CLOSED ] && ok "E3: #902 settles CLOSED" || bad "E3: #902 state '$(state_of 902)'"
[ "$(qcount DM-78)" = 0 ] && ok "E3: knob 0 -> no queue line" || bad "E3: queue lines for DM-78: $(qcount DM-78)"
[ "$(acount 'demo#902 CLOSED.*rebuild or close the issue')" = 1 ] && ok "E3: knob 0 -> the alert of today" || bad "E3: alerts: $(cat "$T/alerts.txt" 2>/dev/null)"
# ---- E5 ----------------------------------------------------------------------
# The blocked-resolver ABANDONED this PR (br_abandon): ABANDONED is final, so the
# settle sends the alert of today and re-offers nothing.
seed 904 80 ABANDONED || exit 1
R5=$(ccount release)
run_tick env LANE_GATE_DISABLE=1
[ "$(state_of 904)" = CLOSED ] && ok "E5: ABANDONED #904 settles CLOSED" || bad "E5: #904 state '$(state_of 904)'"
[ "$(qcount DM-80)" = 0 ] && [ "$(ccount release)" = "$R5" ] && ok "E5: ABANDONED -> no queue line, no lease release" \
  || bad "E5: queue $(qcount DM-80), releases $(ccount release) (was $R5)"
[ "$(acount 'demo#904 CLOSED.*rebuild or close the issue')" = 1 ] && ok "E5: ABANDONED -> the alert of today" || bad "E5: alerts: $(cat "$T/alerts.txt" 2>/dev/null)"
grep -q 'CLOSED_REOFFER declined for DM-80: the conductor row was ABANDONED' "$T/h/logs/merge-conductor.log" \
  && ok "E5: the decline is logged" || bad "E5: log: $(grep -i 'DM-80\|#904' "$T/h/logs/merge-conductor.log" | tail -3)"
# ---- E4 ----------------------------------------------------------------------
rm -f "$T/h/flags/merge-conductor-actions"
seed 903 79 || exit 1
run_tick env LANE_GATE_DISABLE=1
[ "$(state_of 903)" = CLOSED ] && ok "E4: #903 settles CLOSED in observe mode" || bad "E4: #903 state '$(state_of 903)'"
[ "$(qcount DM-79)" = 0 ] && [ "$(acount 'demo#903 CLOSED.*rebuild or close the issue')" = 1 ] \
  && ok "E4: observe mode -> no re-offer, the alert of today" || bad "E4: queue $(qcount DM-79), alerts: $(cat "$T/alerts.txt" 2>/dev/null)"
[ ! -s "$T/gh-writes.txt" ] && ok "V1: no GitHub write" || bad "V1: writes: $(cat "$T/gh-writes.txt")"

echo "mc-closed-unmerged-reoffer: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
