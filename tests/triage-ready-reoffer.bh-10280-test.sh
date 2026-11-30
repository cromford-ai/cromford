#!/bin/bash
# tests/triage-ready-reoffer.bh-10280-test.sh — BH-10280: an in-app ticket that
# is todo + waitingOn team + triageVerdict ready, and that nothing ever built,
# is offered to triage again (bin/lib/ready-reoffer.sh).
#
# WHY. On project-3 (2026-11-26) TK-751, TK-752, TK-757 and TK-885 sat ready for
# 2 to 7 days with no build: `skip unchanged:*` in the triage state, SKIP at the
# change gate, a rc=1 shard and a rate-limit defer that never came back.
#
#   R1a the REAL rt_gate scan + the REAL bin/triage-gate.sh answer RUN ready-unbuilt
#   R1b the REAL rt_scope puts the `board gate: REOFFER <id>` line in TICK_SCOPE,
#       with the READY_REOFFER log line and one offers row
#   R1c triage_shard_key places the line on the ticket id
#   R1d ts_tick on a ready-unbuilt tick leaves ts_unit_skip at rc 1 (observe-only)
#   R1e the REAL bin/run-triage.sh with TRIAGE_SHARDS=1 writes the shard prompt
#   R2  29 minutes: not offered
#   R3  queue row, open PR, plan_blocked, HOLD comment, lock 409 (+ extras): dropped
#   R4  a shard that ended rc=1 (REAL bin/triage-shard.sh): offered on this tick
#   R5  a rate-limit defer: not at 59m, offered at 61m, no board change
#   R6  the 5th offer in 24h: none, 1 alert; a 6th tick: no second alert
#   R7  TRIAGE_READY_REOFFER=0: gate output and project log byte-equal to no lib
#   R8  the 4 project-3 shapes: TK-751, TK-752, TK-757, TK-885 all offered
#   K1  code fallbacks == registry defaults
#   K2  a stale keys.tsv is deleted by the gate, which answers its old answer
#   K3  a GitHub-Issues project: nothing written
#   K4  rro_take_lines on another tick reason: nothing printed, keys.tsv kept
#   K5  an offers ledger that cannot be written: no line, no READY_REOFFER
#   V1  0 vendor calls
#
# No vendor call: the jobs client, open_pr_for_key, tl_*, lane-alert.sh,
# agent-call.sh and the gate's --buildable-strict / --thread answers are stubs.
# Every case resets its own scratch state.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/triage-ready-reoffer.bh-10280-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/model-route-stub.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3] got [$2]"; fi; }
command -v jq >/dev/null 2>&1 || { echo "FAIL: jq is required"; exit 1; }
export HARNESS_TEST_SANDBOX=1 LANE_GATE_DISABLE=1 JOBS_URL= BOX_NAME=test-box
unset TRIAGE_READY_REOFFER TRIAGE_READY_REOFFER_MIN TRIAGE_READY_REOFFER_MAX \
      TRIAGE_READY_REOFFER_RL_WAIT_MIN TRIAGE_READY_REOFFER_PROBE_MAX GATE_REASON RRO_NOW READY_REOFFER_LIB

NOW=$(date +%s)
H="$T/h"; FX="$T/fx"; P=x-os
RD="$H/state/ready-reoffer/$P"
mkdir -p "$T/rbin" "$FX" "$H/bin/lib/rt" "$H/state" "$H/logs" "$H/locks" "$H/flags" "$H/builds" "$H/env"
for v in gh claude curl; do
  printf '#!/bin/bash\nprintf "%%s\\n" "%s $*" >> "%s/vendor-calls"\nexit 1\n' "$v" "$T" > "$T/rbin/$v"
done
chmod +x "$T/rbin/"*
export PATH="$T/rbin:$PATH" HARNESS="$H" FX
: > "$H/env/global.env"
export FR_API_BASE=https://board.example FR_INTERNAL_API_TOKEN=fixture-token-not-real
printf 'FR_API_BASE=https://board.example\nFR_INTERNAL_API_TOKEN=fixture-token-not-real\n' > "$H/env/$P.env"

# --- stubs that must win over the closure -------------------------------------
cat > "$H/bin/fleet-conf.sh" <<'SH'
#!/bin/bash
case "$1/${2:-}" in
  x-os/board_prefix) echo FR ;;
  x-os/repo) echo Example/x-os ;;
  gh-os/board_prefix) echo - ;;
  gh-os/repo) echo Example/gh-os ;;
  *) exit 1 ;;
esac
SH
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$FX/alerts"\nexit 0\n' > "$H/bin/lane-alert.sh"
printf '#!/bin/bash\necho "$*" >> "$FX/agent-calls"\nexit 0\n' > "$H/bin/agent-call.sh"
chmod +x "$H/bin/"*.sh
for s in bin/triage-gate.sh bin/lib/rt/gate.sh bin/lib/rt/scope.sh bin/lib/ready-reoffer.sh \
         bin/lib/triage-state.sh bin/lib/triage-shards-lib.sh bin/lib/hold.sh bin/lib/shard-building.sh; do
  [ -f "$DIR/$s" ] || continue
  scratch_install_closure "$s" "$H" >/dev/null 2>&1 || bad "setup: install $s"
done
[ -f "$H/bin/lib/ready-reoffer.sh" ] || bad "bin/lib/ready-reoffer.sh must exist"
# The gate answers --buildable-strict / --thread from fixtures; every other mode
# is the REAL gate.
mv "$H/bin/triage-gate.sh" "$H/bin/triage-gate.real.sh"
cat > "$H/bin/triage-gate.sh" <<'SH'
#!/bin/bash
case "${2:-}" in
  --buildable-strict) cat "$FX/strict-$3" 2>/dev/null || echo OK; exit 0 ;;
  --thread) f="$FX/thread-$3"; [ -e "$f" ] || f="$FX/thread-default"
            [ "$(cat "$f")" = FAIL ] && exit 1; cat "$f"; exit 0 ;;
  --pending) cp "$HARNESS/state/$1.gate.json" "$HARNESS/state/$1.gate.pending" 2>/dev/null; exit 0 ;;
esac
exec bash "$HARNESS/bin/triage-gate.real.sh" "$@"
SH
chmod +x "$H/bin/triage-gate.sh"
for s in orphan-reconcile hotfix-seen gate-diff unblocked-children merged-ticket-advance decompose-parent-close; do
  printf '#!/bin/bash\ncat >/dev/null 2>&1 </dev/null; exit 0\n' > "$H/bin/$s.sh"; chmod +x "$H/bin/$s.sh"
done
printf '#!/bin/bash\nexit 2\n' > "$H/bin/gate-diff.sh"

# --- the jobs client, the PR read and the lock service, stubbed ---------------
job_builds_running() { echo "$1" >> "$FX/census-calls"; [ -e "$FX/census-fail" ] && return 1; cat "$FX/running.tsv" 2>/dev/null; return 0; }
_jobs_req() { local k="${2##*key=}"; k="${k%%&*}"; echo "$k" >> "$FX/queue-calls"; [ -e "$FX/queue-$k" ] || return 2; cat "$FX/queue-$k"; }
open_pr_for_key() { echo "$2" >> "$FX/pr-calls"; [ -e "$FX/pr-$2" ] || return 1; cat "$FX/pr-$2"; return 0; }
tl_ns() { case "${1:-}" in x-os) echo x ;; *) return 1 ;; esac; }
tl_acquire() { if [ -e "$FX/lock409-$2" ]; then echo other-harness; return 3; fi; printf 'x:%s\nlease\n' "$2" > "$3"; echo "$2" >> "$FX/tl-acq"; return 0; }
tl_release() { echo "${2:-}" >> "$FX/tl-rel"; rm -f "$1"; return 0; }
export LOCKS_URL=https://locks.example LOCKS_TOKEN=fixture-token-not-real

THREAD='{"kind":"inapp","self_actors":"System Harness","self_identities":"agent:build-harness","self_apps":[],"doc":{"id":"X","title":"t","description":"please build it","comments":[{"id":"c1","author":{"name":"Client"},"body":"Looks right, go ahead.","createdAt":"2026-11-19T16:00:00Z"}]}}'

row() { # row <id> <key> [status] [waitingOn] [verdict]
  jq -nc --arg id "$1" --arg k "$2" --arg s "${3:-todo}" --arg w "${4-team}" --arg v "${5:-ready}" \
    '{id:$id,key:$k,status:$s,triageVerdict:$v,title:("Ticket " + $k),commentCount:2,lastActivityAt:null}
     + (if $w == "" then {} else {waitingOn:$w} end)'
}
board() { printf '%s\n' "$@" | jq -sc '{"b1": .}' > "$H/state/$P.gate.json"; }
seen() { # seen <id> <minutes-ago>...
  mkdir -p "$RD"
  while [ $# -gt 1 ]; do printf '%s\t%s\n' "$1" "$((NOW - $2 * 60))" >> "$RD/seen.tsv"; shift 2; done
}
decision() { # decision <id> <key> <decision> <reason>
  mkdir -p "$H/state/triage-state/$P"
  printf '%s\t%s\t%s\t%s\th\t-\t1\t-\t1\n' "$1" "$2" "$3" "$4" >> "$H/state/triage-state/$P/decisions.tsv"
}
reset() {
  local d
  for d in "$H/state" "$H/logs" "$H/locks" "$FX"; do scratch_rm "$d"; done
  mkdir -p "$H/state" "$H/logs" "$H/locks" "$FX"
  printf '%s' "$THREAD" > "$FX/thread-default"
}
scan() { # scan [project] [now]
  ( . "$H/bin/lib/ready-reoffer.sh" && RRO_NOW="${2:-$NOW}" rro_scan "$H" "${1:-$P}" ) </dev/null >"$T/scan.out" 2>&1
}
take() { # take [gate-reason] [now]
  ( . "$H/bin/lib/ready-reoffer.sh" && GATE_REASON="${1:-ready-unbuilt}" RRO_NOW="${2:-$NOW}" rro_take_lines "$H" "$P" ) </dev/null 2>/dev/null
}
keys() { cut -f2 "$RD/keys.tsv" 2>/dev/null | sort | tr '\n' ' ' | sed 's/ $//'; }
has() { [ -e "$1" ] && echo yes || echo no; }
nlog() { local n; n=$(grep -c -- "$1" "$H/logs/$P.log" 2>/dev/null); echo "${n:-0}"; }
gate() { ( bash "$H/bin/triage-gate.sh" "$1" ) </dev/null 2>/dev/null; }
rtgate() { # the REAL rt_gate; prints the gate decision it reached
  ( PROJECT="$P" STAMP=now LOG="$H/logs/$P.log" ALERTS="$H/logs/ALERTS.log" ORPHAN_RECONCILE=0
    export RRO_NOW="$NOW" # the suite's clock, not the wall clock: a slow setup must not age keys.tsv
    LANE_TICK() { :; }
    . "$H/bin/lib/rt/gate.sh"
    rt_gate
    echo "DECISION=$GATE_DECISION" ) </dev/null 2>/dev/null
}

# =============================================================================
# R1 a ready ticket, unchanged:triaged, no build, no PR, seen 31 minutes ago
# =============================================================================
world_r1() { reset; board "$(row 9751 TK-751)"; seen 9751 31; decision 9751 TK-751 skip unchanged:triaged; }
world_r1
OLD=$(gate "$P")
case "$OLD" in "RUN ready-unbuilt") bad "R1 precondition: with no keys file the gate has its old answer" ;; *) ok ;; esac
OUT=$(rtgate)
eq "R1a rt_gate scan + real gate" "$(printf '%s\n' "$OUT" | grep '^DECISION=')" "DECISION=RUN ready-unbuilt"
eq "R1a keys.tsv names TK-751" "$(keys)" TK-751
eq "R1a no model call during the scan" "$(has "$FX/agent-calls")" no
eq "R1a the census was read once" "$(grep -c . "$FX/census-calls" 2>/dev/null)" 1
eq "R1a the lock probe was released" "$(cat "$FX/tl-rel" 2>/dev/null)" reoffer-probe
# R1b — the REAL rt_scope on a ready-unbuilt tick
SC=$( export PROJECT="$P" STAMP=now LOG="$H/logs/$P.log" GATE_REASON=ready-unbuilt PROMPT_TEXT=SOP SCOPE_N=full TICK_SCOPE="" RRO_NOW="$NOW"
      . "$H/bin/lib/rt/scope.sh"; rt_scope; printf '%s' "$TICK_SCOPE" ) 2>/dev/null </dev/null
case "$SC" in 'board gate: REOFFER 9751 "Ticket TK-751" (ready-unbuilt: TK-751 is todo + triageVerdict ready + waitingOn team for 31m'*) ok ;;
  *) bad "R1b rt_scope builds the REOFFER scope: [$SC]" ;; esac
case "$SC" in *'re-offer 1 of 4 in 24h.'*'DECISION: TK-751 :: defer :: <reason>)') ok ;; *) bad "R1b the line carries the count and the defer instruction: [$SC]" ;; esac
eq "R1b READY_REOFFER log line" "$(nlog 'READY_REOFFER TK-751 age=31 last=unchanged:triaged$')" 1
eq "R1b offers/9751 has 1 line" "$(grep -c . "$RD/offers/9751" 2>/dev/null)" 1
eq "R1b keys.tsv consumed" "$(has "$RD/keys.tsv")" no
# R1c
TL=$(printf '%s\n' "$SC" | grep '^board gate: REOFFER' | head -1)
eq "R1c triage_shard_key places the line" "$( . "$H/bin/lib/triage-shards-lib.sh" 2>/dev/null; triage_shard_key board "$P" 0 "$TL" 2>/dev/null)" 9751
# R1d — observe-only on a ready-unbuilt tick: the unchanged key is dispatched
r1d() { # r1d <gate-reason> -> ts_unit_skip rc
  ( triage_state_list() { echo '[]'; }; triage_state_put() { :; }; rt_gate_consume() { :; }; LANE_TICK() { :; }
    . "$H/bin/lib/triage-state.sh" 2>/dev/null
    ts_precheck() { TS_MODE=enforce; TS_READY=1; TS_PR_MODE=off; TS_PR_READY=0; TS_LLM=""; TS_LLM_KEYS=""
                    TS_SKIPSET=" 9751 "; TS_ENQ=""; TS_SUMMARY="x [y]"; }
    ts_rows_unreadable_tick() { return 1; }
    PROJECT="$P" STAMP=now LOG="$H/logs/$P.log" GATE_REASON="$1" TICK_SCOPE="$TL" SCOPE_N=1 PROMPT_TEXT=SOP
    ts_tick >/dev/null 2>&1
    ts_unit_skip "" 9751; echo $? ) </dev/null 2>/dev/null | tail -1
}
eq "R1d ready-unbuilt tick: ts_unit_skip rc" "$(r1d ready-unbuilt)" 1
eq "R1d control: a board-changed tick skips the same key" "$(r1d board-changed)" 0

# =============================================================================
# R1e the REAL driver with TRIAGE_SHARDS=1 writes the shard prompt
# =============================================================================
world_r1
DH="$T/dh"; mkdir -p "$DH/bin/lib/rt" "$DH/logs" "$DH/state" "$DH/locks" "$DH/env" "$DH/flags" "$DH/prompts" "$DH/builds" "$DH/catalog" "$T/repos"
: > "$DH/env/global.env"
model_routes_fixture "$DH" "$P" >/dev/null 2>&1 || bad "R1e setup: model routes fixture"
echo "SOP for $P. Fetch the thread. Do the work." > "$DH/prompts/$P.md"
if [ -f "$DIR/bin/run-triage.sh" ]; then
  sed -e "s|/root/harness|$DH|g" -e "s|/root/repos|$T/repos|g" "$DIR/bin/run-triage.sh" > "$DH/bin/run-triage.sh"
  for s in "$DIR"/bin/lib/rt/*.sh; do
    sed -e "s|/root/harness|$DH|g" -e "s|/root/repos|$T/repos|g" "$s" > "$DH/bin/lib/rt/$(basename "$s")"
  done
fi
for s in bin/lib/triage-shards-lib.sh bin/lib/ready-reoffer.sh bin/lib/hold.sh bin/lib/shard-building.sh bin/lib/tracker.sh; do
  [ -f "$DIR/$s" ] && cp "$DIR/$s" "$DH/$s"  # scratch-closure-allow: the rt-split-layout rig, with the lib under test
done
cp "$H/bin/fleet-conf.sh" "$DH/bin/fleet-conf.sh"
for s in project-of.sh decision-log.sh queue-line-drop.sh; do ln -sf "$DIR/bin/$s" "$DH/bin/$s"; done
printf '#!/bin/sh\necho box-x\n' > "$DH/bin/box-name.sh"
cat > "$DH/bin/triage-gate.sh" <<SH
#!/bin/bash
cp "$DH/state/\$1.gate.json" "$DH/state/\$1.gate.pending" 2>/dev/null
case "\${2:-}" in --pending) exit 0 ;; --buildable*) echo OK; exit 0 ;; --thread) cat "$FX/thread-default"; exit 0 ;; esac
echo "RUN ready-unbuilt"
SH
for s in gate-diff unblocked-children; do printf '#!/bin/sh\nexit 2\n' > "$DH/bin/$s.sh"; done
printf '#!/bin/sh\nexit 0\n' > "$DH/bin/unblocked-children.sh"
for s in beat triage-shard overlap-guard orphan-reconcile hotfix-seen; do printf '#!/bin/sh\nexit 0\n' > "$DH/bin/$s.sh"; done
printf '#!/bin/sh\necho "CONTRACT: end with DECISION lines."\n' > "$DH/bin/triage-contract.sh"
printf '#!/bin/bash\necho "$*" >> "%s/agent-calls"\necho tickets=0 > "$5"\nexit 0\n' "$FX" > "$DH/bin/agent-call.sh"
chmod +x "$DH/bin/"*.sh
# The scan runs inside the driver's rt_gate: the jobs client and the PR read
# answer "no build, no row, no PR"; no lock service is configured.
printf 'job_builds_running() { return 0; }\n_jobs_req() { return 2; }\n' > "$DH/bin/jobs-client.sh"
printf 'open_pr_for_key() { return 1; }\n' > "$DH/bin/lib/open-pr-precheck.sh"
mkdir -p "$DH/state/ready-reoffer/$P" "$DH/state/triage-state/$P"
printf '9751\t%s\n' "$((NOW - 31 * 60))" > "$DH/state/ready-reoffer/$P/seen.tsv"
cp "$H/state/triage-state/$P/decisions.tsv" "$DH/state/triage-state/$P/decisions.tsv"
cp "$H/state/$P.gate.json" "$DH/state/$P.gate.json"
( export FLEET_CONF="$DIR/fleet.conf" TRIAGE_SHARDS=1 HARNESS="$DH"; unset LOCKS_URL LOCKS_TOKEN
  bash ${RRO_DEBUG:+-x} "$DH/bin/run-triage.sh" "$P" ) </dev/null >/dev/null 2>"$T/r1e.err"; [ -n "${RRO_DEBUG:-}" ] && cp "$T/r1e.err" /tmp/r1e.err
SPF="$DH/state/triage-shards/$P/9751.prompt"
if [ -s "$SPF" ] && grep -q 'ready-unbuilt: TK-751' "$SPF"; then ok
else bad "R1e the driver writes the shard prompt for 9751 with ready-unbuilt: $(ls "$DH/state/triage-shards/$P" 2>&1 | head -3); log: $(tail -3 "$DH/logs/$P.log" 2>/dev/null)"; fi

# =============================================================================
# R2 29 minutes: not offered, no READY_REOFFER line
# =============================================================================
reset; board "$(row 9751 TK-751)"; seen 9751 29; decision 9751 TK-751 skip unchanged:triaged
scan
eq "R2 no keys.tsv" "$(has "$RD/keys.tsv")" no
eq "R2 the gate keeps its old answer" "$(gate "$P")" "$OLD"
eq "R2 no READY_REOFFER line" "$(nlog 'READY_REOFFER ')" 0
eq "R2 the first-seen clock is kept" "$(cut -f2 "$RD/seen.tsv")" "$((NOW - 29 * 60))"

# =============================================================================
# R3 the drop rules, each in its own world
# =============================================================================
r3() { # r3 <name> <want-why-regex>  (the world is already set up)
  scan
  eq "R3 $1: not offered" "$(has "$RD/keys.tsv")" no
  if grep -qE -- "READY_REOFFER_DROP TK-751 $2" "$H/logs/$P.log" 2>/dev/null; then ok
  else bad "R3 $1: the drop line names [$2]: $(grep READY_REOFFER "$H/logs/$P.log" 2>/dev/null)"; fi
}
w3() { reset; board "$(row 9751 TK-751)"; seen 9751 31; }
w3; echo '{"queue":[{"project":"x-os","ticket_key":"TK-751","status":"queued","phase":null}]}' > "$FX/queue-TK-751"; r3 queue-row 'queue-row:queued$'
w3; echo '#12' > "$FX/pr-TK-751"; r3 open-pr 'open-pr:#12$'
w3; echo '{"queue":[{"project":"x-os","ticket_key":"TK-751","status":"done","phase":"plan_blocked"}]}' > "$FX/queue-TK-751"; r3 plan_blocked 'phase:plan_blocked$'
w3; jq -c '.doc.comments += [{"id":"c2","author":{"name":"the operator"},"body":"HOLD","createdAt":"2026-11-20T10:00:00Z"}]' <<<"$THREAD" > "$FX/thread-9751"; r3 hold-comment 'held:'
w3; : > "$FX/lock409-TK-751"; r3 lock-409 'lock:409 other-harness$'
# extras
for ph in abandoned ejected in_queue; do
  w3; echo "{\"queue\":[{\"project\":\"x-os\",\"ticket_key\":\"TK-751\",\"status\":\"done\",\"phase\":\"$ph\"}]}" > "$FX/queue-TK-751"; r3 "phase-$ph" "phase:$ph\$"
done
w3; echo '{"queue":[{"project":"x-os","ticket_key":"TK-751","status":"claimed"}]}' > "$FX/queue-TK-751"; r3 queue-claimed 'queue-row:claimed$'
w3; jq -c '.doc.labels = [{"name":"hold"}]' <<<"$THREAD" > "$FX/thread-9751"; r3 hold-label 'held:hold:label hold'
w3; echo 'BLOCKED waitingOn=client' > "$FX/strict-9751"; r3 client-court 'client-court:BLOCKED waitingOn=client$'
w3; printf '77\tFR-751\t9751\tfly-pool\tbuild\n' > "$FX/running.tsv"; r3 running-build 'building:jobs ledger: build 77 on fly-pool$'
w3; : > "$FX/census-fail"; scan
eq "R3 census unreadable: no key offered" "$(has "$RD/keys.tsv")" no
eq "R3 census unreadable: one log line" "$(nlog 'jobs ledger census is unreadable')" 1
w3; echo FAIL > "$FX/thread-9751"; r3 thread-unreadable 'unreadable:hold$'
w3; ( exec 9>"$H/locks/build-key-$P-TK-751.lock"; flock -n 9; scan; exit 0 ) 9>"$H/locks/build-key-$P-TK-751.lock"
eq "R3 build-key lock held: not offered" "$(has "$RD/keys.tsv")" no
eq "R3 build-key lock held: drop line" "$(nlog 'READY_REOFFER_DROP TK-751 building:local build-key lock held$')" 1
# near miss: a self-actor comment quoting HOLD is not a hold
w3; jq -c '.doc.comments += [{"id":"c3","author":{"name":"System Harness"},"body":"HOLD","createdAt":"2026-11-21T10:00:00Z"}]' <<<"$THREAD" > "$FX/thread-9751"; scan
eq "R3 a HOLD in our own comment is not a drop" "$(keys)" TK-751
# E1 near misses: none of these is a candidate
reset; board "$(row 9001 TK-1 in_progress)" "$(row 9002 TK-2 todo client)" "$(row 9003 TK-3 todo team needs_clarification)" "$(row 9004 TK-4 todo '')"
seen 9001 60 9002 60 9003 60 9004 60; scan
eq "E1 near misses: no keys" "$(has "$RD/keys.tsv")" no
eq "E1 near misses: no seen rows" "$(grep -c . "$RD/seen.tsv" 2>/dev/null)" 0
reset; board "$(jq -c '.status="TODO" | .triageVerdict="Ready" | .waitingOn="TEAM"' <<<"$(row 9751 TK-751)")"; seen 9751 31; scan
eq "E1 case variants count" "$(keys)" TK-751
# a ticket that left the set and came back starts a new clock
reset; board "$(row 9751 TK-751 in_progress)"; seen 9751 60; scan
board "$(row 9751 TK-751)"; scan
eq "E2 a returning ticket resets its age" "$(cut -f2 "$RD/seen.tsv")" "$NOW"
eq "E2 a returning ticket is not offered at once" "$(has "$RD/keys.tsv")" no

# =============================================================================
# R4 a shard that ended rc=1 (the REAL bin/triage-shard.sh) is offered again
# =============================================================================
reset; board "$(row 9757 TK-757)"; seen 9757 31; decision 9757 TK-757 skip unchanged:triaged
mkdir -p "$RD/offers"; echo "$((NOW - 300))" > "$RD/offers/9757"
S="$T/s"; mkdir -p "$S/bin/lib" "$S/logs" "$S/locks" "$S/env" "$S/state"
cp "$H/bin/fleet-conf.sh" "$S/bin/fleet-conf.sh"
printf '#!/bin/sh\necho "CONTRACT: end with DECISION lines."\n' > "$S/bin/triage-contract.sh"
for s in decision-log beat lane-alert alert-line; do printf '#!/bin/sh\nexit 0\n' > "$S/bin/$s.sh"; done
cat > "$S/bin/jobs-client.sh" <<'STUB'
job_open() { return 1; }
call_guard_list() { return 1; }
_jobs_req() { echo '{"queue":[]}'; }
STUB
printf '#!/bin/bash\necho "runner broke" > "$5"; exit 1\n' > "$S/bin/agent-call.sh"
chmod +x "$S/bin/"*.sh
scratch_install_closure bin/triage-shard.sh "$S" >/dev/null 2>&1 || bad "R4 install bin/triage-shard.sh"
rm -f "$S/bin/lib/triage-state.sh"
printf 'TICK SCOPE (triage shard)\n\nWhat moved for 9757:\nboard b1: CHANGED 9757\n' > "$S/prompt.txt"
( export HARNESS="$S" TSH_MODEL=m TSH_RUNNER=claude TSH_GH=0
  printf '#!/bin/bash\nexec "$@"\n' > "$T/rbin/setsid"; chmod +x "$T/rbin/setsid"
  bash "$S/bin/triage-shard.sh" "$P" 9757 "$S/prompt.txt" ) </dev/null >/dev/null 2>&1
rm -f "$T/rbin/setsid"
SFM="$S/state/ready-reoffer/$P/9757.shardfail"
eq "R4 the real shard rc=1 path writes the marker" "$(cut -f2 "$SFM" 2>/dev/null)" 1
mkdir -p "$RD"; cp "$SFM" "$RD/9757.shardfail" 2>/dev/null
scan
eq "R4 the key is in keys.tsv despite an offer 5m ago" "$(keys)" TK-757
take >/dev/null
eq "R4 the take consumes the marker" "$(has "$RD/9757.shardfail")" no
eq "R4 offers/9757 now has 2 lines" "$(grep -c . "$RD/offers/9757")" 2
# a pr-<n> shard writes no marker
( . "$H/bin/lib/ready-reoffer.sh" && rro_mark_shard_fail "$H" "$P" pr-12 1 ) 2>/dev/null
eq "R4 no marker for a pr shard" "$(has "$RD/pr-12.shardfail")" no

# =============================================================================
# R5 a rate-limit defer: after the window, never before, no board change
# =============================================================================
r5() { # r5 <minutes since triaged_at>
  reset; board "$(row 9885 TK-885)"; seen 9885 3000; decision 9885 TK-885 skip unchanged:queued
  jq -n --arg t "$(date -u -d "@$((NOW - $1 * 60))" '+%Y-%m-%dT%H:%M:%SZ')" \
    '[{ticket_key:"9885", verdict:"queued", waiting_on:"team", verdict_hash:"h", triaged_at:$t,
       reason:"DECISION defer: GitHub rate limit stopped the check of PR #1387"}]' > "$H/state/triage-state/$P/rows.json"
  scan
}
r5 59; B59=$(sha256sum < "$H/state/$P.gate.json")
eq "R5 59m: not offered" "$(has "$RD/keys.tsv")" no
r5 61; B61=$(sha256sum < "$H/state/$P.gate.json")
eq "R5 61m: offered" "$(keys)" TK-885
eq "R5 the board view is byte-identical" "$B61" "$B59"
# past the window, an offer 5m ago still spaces the key (the stale queued row is not a re-offer every tick)
r5 61 >/dev/null; mkdir -p "$RD/offers"; echo "$((NOW - 300))" > "$RD/offers/9885"; scan
eq "R5 61m with an offer 5m ago: not offered" "$(has "$RD/keys.tsv")" no
r5 61 >/dev/null; mkdir -p "$RD/offers"; echo "$((NOW - 31 * 60))" > "$RD/offers/9885"; scan
eq "R5 61m with an offer 31m ago: offered" "$(keys)" TK-885
# a defer with another reason: the plain rule (offered after the spacing)
reset; board "$(row 9886 TK-886)"; seen 9886 31
mkdir -p "$H/state/triage-state/$P"
jq -n '[{ticket_key:"9886", verdict:"queued", triaged_at:"2026-11-26T20:00:00Z", reason:"DECISION defer: waits on the client call"}]' > "$H/state/triage-state/$P/rows.json"
scan; eq "R5 a plain defer is offered after the minimum" "$(keys)" TK-886

# =============================================================================
# R6 the cap: 4 offers in 24h -> none on the 5th tick, 1 alert; no second alert
# =============================================================================
reset; board "$(row 9751 TK-751)"; seen 9751 600; decision 9751 TK-751 skip unchanged:triaged
mkdir -p "$H/state/triage-state/$P"
jq -n '[{ticket_key:"9751", verdict:"triaged", reason:"DECISION skip: nothing new"}]' > "$H/state/triage-state/$P/rows.json"
mkdir -p "$RD/offers"; printf '%s\n' $((NOW - 20000)) $((NOW - 15000)) $((NOW - 10000)) $((NOW - 5000)) > "$RD/offers/9751"
scan
eq "R6 5th tick: not offered" "$(has "$RD/keys.tsv")" no
eq "R6 5th tick: one alert" "$(grep -c -- '--id ready-reoffer-x-os-TK-751 --severity warn triage' "$FX/alerts" 2>/dev/null)" 1
grep -q 'Last decision: DECISION skip: nothing new' "$FX/alerts" 2>/dev/null && ok || bad "R6 the alert names the last decision: $(cat "$FX/alerts" 2>/dev/null)"
scan
eq "R6 6th tick: no second alert" "$(grep -c . "$FX/alerts" 2>/dev/null)" 1
# 24h later the count drops under the cap: the marker goes and it is offered again
scan "$P" "$((NOW + 86400))"
eq "R6 after 24h: offered again" "$(keys)" TK-751
eq "R6 after 24h: the alert marker is gone" "$(has "$RD/9751.alerted")" no

# =============================================================================
# R7 TRIAGE_READY_REOFFER=0: byte-equal to the tree without the lib
# =============================================================================
r7() { # r7 <tag>
  reset; board "$(row 9751 TK-751)"; decision 9751 TK-751 skip unchanged:triaged; : > "$H/logs/$P.log"
  rtgate > "$T/r7-$1.gate"
  cp "$H/logs/$P.log" "$T/r7-$1.log"
  has "$H/state/ready-reoffer" > "$T/r7-$1.dir"
}
mv "$H/bin/lib/ready-reoffer.sh" "$T/rro.away"; r7 nolib; mv "$T/rro.away" "$H/bin/lib/ready-reoffer.sh"
export TRIAGE_READY_REOFFER=0; r7 off; take > "$T/r7-take"; unset TRIAGE_READY_REOFFER
cmp -s "$T/r7-nolib.gate" "$T/r7-off.gate" && ok || bad "R7 gate output differs: [$(cat "$T/r7-nolib.gate")] vs [$(cat "$T/r7-off.gate")]"
cmp -s "$T/r7-nolib.log" "$T/r7-off.log" && ok || bad "R7 project log differs"
eq "R7 no state/ready-reoffer" "$(cat "$T/r7-off.dir")" no
eq "R7 no scope line" "$(cat "$T/r7-take")" ""
# and a knob-0 gate ignores a leftover keys file
world_r1; mkdir -p "$RD"; printf '9751\tFR-751\tt\t31\tx\n' > "$RD/keys.tsv"
eq "R7 knob 0: the gate ignores keys.tsv" "$(TRIAGE_READY_REOFFER=0 gate "$P")" "$OLD"

# =============================================================================
# R8 the 4 project-3 shapes
# =============================================================================
reset
board "$(row 9751 TK-751)" "$(row 9752 TK-752)" "$(row 9757 TK-757)" "$(row 9885 TK-885)"
seen 9751 10080 9752 10080 9757 10080 9885 2880
decision 9751 TK-751 skip unchanged:triaged; decision 9752 TK-752 skip unchanged:triaged
decision 9757 TK-757 skip unchanged:triaged; decision 9885 TK-885 skip unchanged:queued
mkdir -p "$RD/offers"; printf '%s\t1\n' "$((NOW - 600))" > "$RD/9757.shardfail"; echo "$((NOW - 300))" > "$RD/offers/9757"
jq -n --arg t "$(date -u -d "@$((NOW - 2880 * 60))" '+%Y-%m-%dT%H:%M:%SZ')" \
  '[{ticket_key:"9885", verdict:"queued", triaged_at:$t, reason:"DECISION defer: GitHub rate limit stopped the check of PR #1387"}]' \
  > "$H/state/triage-state/$P/rows.json"
scan
eq "R8 all four in keys.tsv" "$(keys)" "TK-751 TK-752 TK-757 TK-885"
L8=$(take)
eq "R8 four REOFFER lines" "$(grep -c '^board gate: REOFFER ' <<<"$L8")" 4
eq "R8 four READY_REOFFER log lines" "$(nlog 'READY_REOFFER TK-7[0-9]* age=\|READY_REOFFER TK-885 age=')" 4
eq "R8 TK-885 last state" "$(nlog 'READY_REOFFER TK-885 age=2880 last=unchanged:queued$')" 1

# =============================================================================
# K1-K5
# =============================================================================
REG="$DIR/catalog/lanes.d/_lib.ready-reoffer.json"
WANT=$(jq -r '[.libs[0].knobs[] | (.default | tostring)] | join(" ")' "$REG" 2>/dev/null)
GOT=$( lib_env_apply() { return 0; }; . "$H/bin/lib/ready-reoffer.sh" 2>/dev/null && _rro_knobs "$P" \
       && echo "$RRO_ON $RRO_MIN $RRO_MAX $RRO_RLW $RRO_PROBE" )
eq "K1 fallbacks == registry defaults" "$GOT" "${WANT:-missing registry}"
eq "K1 registry defaults" "$WANT" "1 30 4 60 10"
# K2 a stale keys file is deleted unread by the gate
world_r1; mkdir -p "$RD"; printf '9751\tFR-751\tt\t31\tx\n' > "$RD/keys.tsv"; touch -d "@$((NOW - 31 * 60))" "$RD/keys.tsv"
eq "K2 the gate answers its old answer" "$(gate "$P")" "$OLD"
eq "K2 the stale file is deleted" "$(has "$RD/keys.tsv")" no
# K3 a GitHub-Issues project
reset; mkdir -p "$H/state"; printf '{"b1":[%s]}\n' "$(row 9751 TK-751)" > "$H/state/gh-os.gate.json"
mkdir -p "$H/state/ready-reoffer/gh-os"; printf '9751\t%s\n' "$((NOW - 3600))" > "$H/state/ready-reoffer/gh-os/seen.tsv"
scan gh-os
eq "K3 GitHub-Issues: no keys.tsv" "$(has "$H/state/ready-reoffer/gh-os/keys.tsv")" no
eq "K3 GitHub-Issues: seen.tsv untouched" "$(cut -f1 "$H/state/ready-reoffer/gh-os/seen.tsv")" 9751
eq "K3 GitHub-Issues: no queue read" "$(has "$FX/queue-calls")" no
# K4 another tick reason: nothing printed, keys.tsv kept
world_r1; scan
eq "K4 another reason prints nothing" "$(take queue-pending)" ""
eq "K4 keys.tsv kept" "$(keys)" TK-751
# K5 an offers ledger that cannot be written
scratch_rm "$T/h/state/ready-reoffer/$P/offers"; : > "$RD/offers"
eq "K5 no line when the ledger write fails" "$(take)" ""
eq "K5 no READY_REOFFER line" "$(nlog 'READY_REOFFER TK-751 age=')" 0
eq "K5 one skip line" "$(nlog 'READY_REOFFER_SKIP TK-751')" 1
rm -f "$RD/offers"
# probe cap: 3 eligible keys, cap 2
reset; board "$(row 9001 TK-1)" "$(row 9002 TK-2)" "$(row 9003 TK-3)"; seen 9001 90 9002 80 9003 70
TRIAGE_READY_REOFFER_PROBE_MAX=2 scan
eq "K6 probe cap: the 2 oldest offered" "$(keys)" "TK-1 TK-2"
eq "K6 probe cap: one log line" "$(nlog 'READY_REOFFER probe cap 2: TK-3 left for the next tick')" 1

# V1 no vendor call in the whole suite
eq "V1 0 vendor calls" "$(grep -c . "$T/vendor-calls" 2>/dev/null || echo 0)" 0

echo "triage-ready-reoffer.bh-10280: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
