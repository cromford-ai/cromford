#!/bin/bash
# hub-load: K6 reads the `harness pr probe` block of the rendered bin/merge-conductor.sh to drive the real call site; the hub never runs, the logic under test is the bin/merge-conductor.d fragment
# tests/mc-not-harness-scopes.bh-11804-test.sh — BH-11804: the conductor's
# NOT_HARNESS_UNQUEUED alert. A PR that is not a harness PR gets no Mergify
# scopes from the conductor, so on a parallel queue it waits at
# scopes-available. When its head carries a queue clearance (lead-verdict
# success, or harness-verdict success with no lead failure) older than the knob
# MC_NH_SCOPES_ALERT_MIN (fallback 60 min) and it is not in the queue, the
# conductor sends ONE alert per (PR, head) that names bin/queue-scopes-put.sh.
#
#   K1  the alert, its dedup per (PR, head), a new head, the knob (default, 0, 30)
#   K2  no clearance, a lead failure: nothing
#   K3  queued / merging / paused: nothing
#   K3r the REAL mc_queue_state (bin/lib/mc/): a merge-queue label with an idle
#       check, and a check that only waits for queue conditions, still alert; a
#       PR Mergify holds and a failed check read do not
#   K4  unknown queue state, a failed status read: nothing
#   K5  a conf with no queue_mode=, a serial conf: nothing, 0 status reads
#   K6  the REAL call site (the `# >>> harness pr probe` block of
#       bin/merge-conductor.sh, extracted verbatim): not-harness alerts,
#       not-harness-unread does not, and the existing log line is unchanged
#   K7  observe mode: one WOULD line, no alert, no mark
#   K8  3 qualifying PRs: 3 alerts on tick 1, 0 on tick 2
#
# Stubs: gh_rest (the status read), mc_queue_state, mc_alert, mc_attempt_*,
# lane_knob, setting_get; the clock is MC_NOW_EPOCH. No network.
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/mc-not-harness-scopes.bh-11804-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

FRAG_REL=bin/merge-conductor.d/bh-11804-not-harness-scopes.sh
[ -r "$REPO/$FRAG_REL" ] || { echo "FAIL: $REPO/$FRAG_REL does not exist (BH-11804 not built)"; echo "PASS=0 FAIL=1"; exit 1; }

H="$T/h"; mkdir -p "$H/config/mergify/repos" "$T/s"
scratch_install_closure "$FRAG_REL" "$H" >/dev/null || { echo "FAIL: closure of $FRAG_REL"; exit 1; }
scratch_install_closure bin/lib/verdict-status.sh "$H" >/dev/null || { echo "FAIL: closure of verdict-status.sh"; exit 1; }
for f in classify queue; do scratch_install_closure "bin/lib/mc/$f.sh" "$H" >/dev/null || { echo "FAIL: closure of mc/$f.sh"; exit 1; }; done
SLUG=example-org/cromford
CONF="$H/config/mergify/repos/cromford.conf"
HEAD1=aaaaaaaa11111111111111111111111111111111
HEAD2=bbbbbbbb22222222222222222222222222222222
NOW=$(date -u -d 2026-12-15T12:00:00Z +%s)
S="$T/s"

conf() { printf 'slug=%s\ncheck=x\n%s\n' "$SLUG" "$1" > "$CONF"; }
# status <age-min> <context>=<state> ... — the head's combined status, updated <age-min> ago.
status() {
  local age="$1" a out='[]' at; shift
  at=$(date -u -d "@$((NOW - age * 60))" +%Y-%m-%dT%H:%M:%SZ)
  for a in "$@"; do out=$(jq -c --arg c "${a%%=*}" --arg s "${a#*=}" --arg t "$at" '. + [{context:$c, state:$s, updated_at:$t, description:"fixture"}]' <<<"$out"); done
  jq -c '{state:"pending", statuses:.}' <<<"$out" > "$S/status.json"
}
reset() { rm -f "$S"/*; : > "$S/attempts"; printf 'nowitness' > "$S/qstate"; conf 'queue_mode=parallel'; }
# count <file> — its lines, 0 for an empty or missing file.
count() { local n; n=$(grep -c . "$1" 2>/dev/null) || true; printf '%s' "${n:-0}"; }
alerts() { count "$S/alerts"; }
reads() { count "$S/reads"; }

# The stubs, shared by the direct calls and the call-site run.
cat > "$T/stubs.sh" <<EOF
gh_rest() { printf '%s %s\n' "\$1" "\$2" >> "$S/reads"; [ -f "$S/status-fail" ] && { GH_REST_STATUS=500; return 75; }; cat "$S/status.json"; }
mc_queue_state() { printf '%s %s\n' "\$1" "\$2" >> "$S/qreads"; cat "$S/qstate"; }
mc_alert() { printf '%s\t%s\t%s\n' "\$1" "\$2" "\$3" >> "$S/alerts"; }
mc_attempt_has() { grep -qxF "\$1" "$S/attempts"; }
mc_attempt_put() { printf '%s\n' "\$1" >> "$S/attempts"; }
mc_log() { printf '%s\n' "\$*" >> "$S/log"; }
mc_rest_status() { printf 500; }
lane_knob() { [ "\$1 \$2" = "merge-conductor MC_NH_SCOPES_ALERT_MIN" ] && [ -f "$S/knob" ] && cat "$S/knob"; return 0; }
setting_get() { [ "\$1" = queue_partition.lanes ] && { printf on; return 0; }; return 2; }
EOF

# The real queue-state functions over stubbed REST reads: the PR ($S/labels, one
# per line) and its check runs ($S/check: `status|conclusion|title` lines).
grep -v '^mc_queue_state()' "$T/stubs.sh" > "$T/stubs-base.sh"
cat > "$T/realq.sh" <<EOF
. "$H/bin/lib/mc/classify.sh"; . "$H/bin/lib/mc/queue.sh"
. "$T/stubs-base.sh"
mc_queue_provider() { printf mergify; }
gh_rest() {
  printf '%s %s\n' "\$1" "\$2" >> "$S/reads"
  case "\$2" in
    */status) cat "$S/status.json" ;;
    */check-runs) [ -f "$S/check-fail" ] && return 75
      jq -R -s '{check_runs: (split("\n") | map(select(length > 0) | split("|") | {name:"Mergify Merge Queue", status:.[0], conclusion:.[1], output:{title:.[2]}}))}' "$S/check" ;;
    */pulls/*) jq -R -s --arg h "$HEAD1" '{state:"open", merged:false, head:{sha:\$h, ref:"mac/bh-1-x"}, base:{ref:"main"}, labels:(split("\n") | map(select(length > 0) | {name:.}))}' "$S/labels" ;;
    *) return 75 ;;
  esac
}
EOF

# tick <num> <head> [NHKEY] — one direct call of the fragment, as pr_worker's
# not-harness arm makes it (P SLUG NUM KEY URL HEAD BR ACTIONS KILL in scope).
tick() {
  ( export HARNESS="$H" MC_NOW_EPOCH="$NOW" P=cromford SLUG="$SLUG" NUM="$1" KEY="$SLUG#$1" \
      URL="https://github.com/$SLUG/pull/$1" HEAD="$2" BR=mac/bh-1-x ACTIONS="${ACTIONS:-1}" KILL="${KILL:-0}" NHKEY="${3:-not-harness}"
    bash -c '. "$1"; . "$2"; . "$3"; . "$4"; mc_nhs_alert' bash \
      "$H/bin/lib/verdict-status.sh" "$H/$FRAG_REL" "$T/stubs.sh" "${REALQ:-/dev/null}" ) 2>>"$S/err"
}

# ── K1: the alert, the dedup, a new head, the knob ──────────────────────────
reset; status 61 lead-verdict=success
tick 41 "$HEAD1"
[ "$(alerts)" = 1 ] && ok || bad "K1 one alert at 61 min with the default knob (alerts $(alerts), err $(cat "$S/err" 2>/dev/null))"
A=$(cat "$S/alerts" 2>/dev/null)
grep -q "NOT_HARNESS_UNQUEUED" <<<"$A" && grep -q "bin/queue-scopes-put.sh $SLUG 41" <<<"$A" && ok \
  || bad "K1 the alert names the supported path: $A"
grep -q "https://github.com/$SLUG/pull/41 head ${HEAD1:0:12}" <<<"$A" && grep -q 'branch mac/bh-1-x' <<<"$A" && ok || bad "K1 the alert names the PR, head and branch: $A"
[ "$(cut -f3 <<<"$A" | head -1 | wc -c)" -le 501 ] && ok || bad "K1 the text is cut to 500 chars"
grep -qx "nhscopes $SLUG#41 $HEAD1" "$S/attempts" && ok || bad "K1 the mark is the attempts line: $(cat "$S/attempts")"
: > "$S/reads"
tick 41 "$HEAD1"
[ "$(alerts)" = 1 ] && ok || bad "K1 0 alerts on the next tick for the same (PR, head) (alerts $(alerts))"
[ "$(reads)" = 0 ] && ok || bad "K1 the next tick makes 0 status reads (reads $(reads))"
tick 41 "$HEAD2"
[ "$(alerts)" = 2 ] && ok || bad "K1 a new head alerts again (alerts $(alerts))"
grep -q "repos/$SLUG/commits/$HEAD2/status" "$S/reads" && ok || bad "K1 the status read is per head: $(cat "$S/reads")"
# the default knob: 59 min is too early
reset; status 59 lead-verdict=success
tick 42 "$HEAD1"
[ "$(alerts)" = 0 ] && ok || bad "K1 59 min under the default 60: 0 alerts (alerts $(alerts))"
[ ! -s "$S/attempts" ] && ok || bad "K1 too early writes no mark: $(cat "$S/attempts")"
# knob 0 = off
reset; status 600 lead-verdict=success; echo 0 > "$S/knob"
tick 43 "$HEAD1"
[ "$(alerts)" = 0 ] && [ "$(reads)" = 0 ] && ok || bad "K1 knob 0 is off: 0 alerts, 0 reads (alerts $(alerts), reads $(reads))"
# knob 30 at 45 min
reset; status 45 lead-verdict=success; echo 30 > "$S/knob"
tick 44 "$HEAD1"
[ "$(alerts)" = 1 ] && ok || bad "K1 knob 30 at 45 min: 1 alert (alerts $(alerts))"
grep -q 'for 45m' "$S/alerts" && ok || bad "K1 the age in minutes is in the text: $(cat "$S/alerts")"
# a bad knob value reads as the fallback 60
reset; status 45 lead-verdict=success; echo 'x1' > "$S/knob"
tick 44 "$HEAD1"
[ "$(alerts)" = 0 ] && ok || bad "K1 a non-integer knob reads as 60: 0 alerts at 45 min (alerts $(alerts))"
# harness-verdict success alone is a clearance
reset; status 61 harness-verdict=success
tick 45 "$HEAD1"
[ "$(alerts)" = 1 ] && grep -q 'harness-verdict success' "$S/alerts" && ok || bad "K1 harness-verdict success alone alerts (alerts $(alerts)): $(cat "$S/alerts" 2>/dev/null)"

# ── K2: no clearance, a lead failure ────────────────────────────────────────
reset; status 61
tick 46 "$HEAD1"
[ "$(alerts)" = 0 ] && [ ! -s "$S/attempts" ] && ok || bad "K2 no status: 0 alerts, no mark (alerts $(alerts))"
reset; status 61 lead-verdict=failure harness-verdict=success
tick 46 "$HEAD1"
[ "$(alerts)" = 0 ] && [ ! -s "$S/attempts" ] && ok || bad "K2 a lead failure vetoes: 0 alerts, no mark (alerts $(alerts))"
reset; status 61 lead-verdict=pending
tick 46 "$HEAD1"
[ "$(alerts)" = 0 ] && ok || bad "K2 a pending lead-verdict: 0 alerts (alerts $(alerts))"

# ── K3: in the queue ────────────────────────────────────────────────────────
for st in queued merging merged paused; do
  reset; status 61 lead-verdict=success; printf '%s' "$st" > "$S/qstate"
  tick 47 "$HEAD1"
  [ "$(alerts)" = 0 ] && [ ! -s "$S/attempts" ] && ok || bad "K3 state $st: 0 alerts, no mark (alerts $(alerts))"
done
reset; status 61 lead-verdict=success; printf 'ejected' > "$S/qstate"
tick 47 "$HEAD1"
[ "$(alerts)" = 1 ] && ok || bad "K3 state ejected is not in the queue: 1 alert (alerts $(alerts))"

# ── K3r: the real mc_queue_state: `queued` is not always a place in the queue ─
IDLE='completed|neutral|Merge queue is ready'
WAITING='in_progress||Waiting for queue conditions to match'
# realq <want alerts> <name> <check lines> [label...] — one tick on a head cleared 4 days ago.
realq() {
  local want="$1" name="$2" st; reset; status 5760 lead-verdict=success
  printf '%s\n' "$3" > "$S/check"; shift 3; printf '%s\n' "$@" > "$S/labels"
  [ "$name" = unread ] && touch "$S/check-fail"
  REALQ="$T/realq.sh" tick 47 "$HEAD1"
  grep -q '/check-runs' "$S/reads" && ok || bad "K3r $name premise: the real state function read the checks: $(cat "$S/reads")"
  [ "$(alerts)" = "$want" ] && ok || bad "K3r $name: want $want alert(s), got $(alerts) (err $(cat "$S/err" 2>/dev/null))"
  st=$(count "$S/attempts"); [ "$st" = "$want" ] && ok || bad "K3r $name: want $want mark(s), got $st"
}
realq 1 'no label, idle check' "$IDLE"
realq 1 'merge-queue label, idle check' "$IDLE" merge-queue
realq 1 'merge-queue label, no check' '' merge-queue
realq 1 'waiting for queue conditions, no label' "$WAITING"
realq 1 'waiting for queue conditions, merge-queue label' "$WAITING" merge-queue
realq 0 'in merge queue' 'in_progress||In merge queue' merge-queue
realq 0 'waiting beside a running check' "$WAITING"$'\n''in_progress||Running merge queue checks' merge-queue
realq 0 'Mergify queued label' "$IDLE" merge-queue queued
realq 0 'Mergify checking label' "$WAITING" checking
realq 0 unread "$IDLE" merge-queue

# ── K4: an unknown queue state, a failed status read ────────────────────────
reset; status 61 lead-verdict=success; printf 'unknown' > "$S/qstate"
tick 48 "$HEAD1"
[ "$(alerts)" = 0 ] && [ ! -s "$S/attempts" ] && ok || bad "K4 unknown: 0 alerts, no mark (alerts $(alerts))"
reset; status 61 lead-verdict=success; touch "$S/status-fail"
tick 48 "$HEAD1"
[ "$(alerts)" = 0 ] && [ ! -s "$S/attempts" ] && ok || bad "K4 a failed status read: 0 alerts, no mark (alerts $(alerts))"
[ ! -s "$S/qreads" ] && ok || bad "K4 no queue read after a failed status read"
reset; printf '{"message":"not a status"}' > "$S/status.json"
tick 48 "$HEAD1"
[ "$(alerts)" = 0 ] && [ ! -s "$S/attempts" ] && ok || bad "K4 a body with no statuses array: 0 alerts (alerts $(alerts))"
# An empty updated_at: GNU `date -d ""` answers today's 00:00Z, so an unguarded
# parse would read a stamp nobody wrote as hours old and alert.
# TEST-CHANGE BH-6052: the day stamp below is read here and again by the fragment's date -d ""; never straddle 00:00Z.
. "$(dirname "$0")/lib/day-boundary.sh" || exit 1
clear_boundary 86400 30 || exit 1
reset; printf '{"state":"success","statuses":[{"context":"lead-verdict","state":"success","updated_at":"","description":""}]}' > "$S/status.json"
# The clock is 2 hours after today's 00:00Z, so that misread is 120 minutes old.
NOW_SAVED=$NOW; NOW=$(( $(date -u -d "$(date -u +%F)T00:00:00Z" +%s) + 7200 ))
tick 48 "$HEAD1"; NOW=$NOW_SAVED
[ "$(alerts)" = 0 ] && [ ! -s "$S/attempts" ] && ok || bad "K4 an empty updated_at: 0 alerts, no mark (alerts $(alerts))"

# ── K5: the repo does not read scopes ───────────────────────────────────────
reset; status 61 lead-verdict=success; conf 'merge_method=merge'
tick 49 "$HEAD1"
[ "$(alerts)" = 0 ] && [ "$(reads)" = 0 ] && ok || bad "K5 no queue_mode=: 0 alerts, 0 reads (alerts $(alerts), reads $(reads))"
reset; status 61 lead-verdict=success; conf 'queue_mode=serial'
tick 49 "$HEAD1"
[ "$(alerts)" = 0 ] && [ "$(reads)" = 0 ] && ok || bad "K5 queue_mode=serial: 0 alerts, 0 reads (alerts $(alerts), reads $(reads))"
# the root .mergify.yml decides first: a serial live file holds a parallel conf to serial
reset; status 61 lead-verdict=success; printf 'merge_queue:\n  max_parallel_checks: 3\n' > "$H/.mergify.yml"
tick 49 "$HEAD1"
[ "$(alerts)" = 0 ] && [ "$(reads)" = 0 ] && ok || bad "K5 a serial live .mergify.yml: 0 alerts (alerts $(alerts), reads $(reads))"
rm -f "$H/.mergify.yml"

# ── K6: the REAL call site, extracted verbatim from bin/merge-conductor.sh ──
awk '/^  # >>> harness pr probe/{f=1;next} /^  # <<< harness pr probe/{exit} f' "$REPO/bin/merge-conductor.sh" > "$T/probe.sh"
[ -s "$T/probe.sh" ] && ok || bad "K6 could not extract the harness pr probe block"
{ printf 'arm() {\n'; cat "$T/probe.sh"; printf '  printf "KEPT\\n"\n}\n'; } > "$T/probe-arm.sh"
# arm_run <num> <head> [unread] — the block with mc_is_harness_pr saying "not ours".
arm_run() {
  ( export HARNESS="$H" MC_NOW_EPOCH="$NOW" P=cromford SLUG="$SLUG" NUM="$1" KEY="$SLUG#$1" \
      URL="https://github.com/$SLUG/pull/$1" HEAD="$2" BR=mac/bh-1-x REC="" ACTIONS=1 KILL=0 TMPDIR="$T" UNREAD="${3:-}"
    bash -c '. "$1"; . "$2"; . "$3"
      mc_is_harness_pr() { [ -n "$UNREAD" ] && : > "$5"; return 1; }
      pr_body_read() { return 0; }
      . "$4"; arm' bash "$H/bin/lib/verdict-status.sh" "$H/$FRAG_REL" "$T/stubs.sh" "$T/probe-arm.sh" ) 2>>"$S/err"
}
reset; status 61 lead-verdict=success
OUT=$(arm_run 50 "$HEAD1")
[ -z "$OUT" ] && ok || bad "K6 the not-harness arm still returns before the rest of the worker: $OUT"
grep -qx "$SLUG#50 not a harness PR (branch mac/bh-1-x, no record, no marker) — ignored" "$S/log" && ok \
  || bad "K6 the not-harness log line is unchanged: $(cat "$S/log" 2>/dev/null)"
[ "$(alerts)" = 1 ] && grep -q "bin/queue-scopes-put.sh $SLUG 50" "$S/alerts" && ok \
  || bad "K6 the real call site sends the alert (alerts $(alerts), err $(cat "$S/err" 2>/dev/null))"
reset; status 61 lead-verdict=success
OUT=$(arm_run 51 "$HEAD1" unread)
[ "$(alerts)" = 0 ] && [ "$(reads)" = 0 ] && ok || bad "K6 not-harness-unread: 0 alerts, 0 reads (alerts $(alerts), reads $(reads))"
grep -q "body unread" "$S/log" && ok || bad "K6 premise: the unread arm ran: $(cat "$S/log" 2>/dev/null)"
# the fragment's own guard, without the call site's
reset; status 61 lead-verdict=success
tick 51 "$HEAD1" not-harness-unread
[ "$(alerts)" = 0 ] && [ "$(reads)" = 0 ] && ok || bad "K6 a direct call with NHKEY=not-harness-unread: 0 alerts, 0 reads (alerts $(alerts), reads $(reads))"

# ── K7: observe mode ────────────────────────────────────────────────────────
reset; status 61 lead-verdict=success
ACTIONS=0 tick 52 "$HEAD1"; ACTIONS=0 tick 52 "$HEAD1"
[ "$(alerts)" = 0 ] && ok || bad "K7 observe mode sends nothing (alerts $(alerts))"
[ "$(grep -c 'WOULD alert NOT_HARNESS_UNQUEUED' "$S/log" 2>/dev/null)" = 1 ] && ok || bad "K7 one WOULD line on 2 ticks: $(cat "$S/log" 2>/dev/null)"
grep -qx "nhscopes $SLUG#52 $HEAD1" "$S/attempts" && bad "K7 observe mode writes no nhscopes mark" || ok
KILL=1 tick 53 "$HEAD1"
[ "$(alerts)" = 0 ] && ok || bad "K7 KILL=1 sends nothing (alerts $(alerts))"
# after observe mode, an acting tick still alerts once
tick 52 "$HEAD1"
[ "$(alerts)" = 1 ] && ok || bad "K7 an acting tick after observe alerts once (alerts $(alerts))"

# ── K8: three PRs ───────────────────────────────────────────────────────────
reset; status 61 lead-verdict=success
for n in 61 62 63; do tick "$n" "$HEAD1"; done
[ "$(alerts)" = 3 ] && ok || bad "K8 3 alerts on tick 1 (alerts $(alerts))"
for n in 61 62 63; do tick "$n" "$HEAD1"; done
[ "$(alerts)" = 3 ] && ok || bad "K8 0 more alerts on tick 2 (alerts $(alerts))"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
