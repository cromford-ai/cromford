#!/bin/bash
# tests/pool-closed-ticket.bh-11869-test.sh — BH-11869 fault 4: a `queued` pool
# row whose ticket is closed is closed too, and a row that waits is not
# under-used work.
#
# 2026-12-24: cromford had `queued` rows for 5 closed tickets. The closed
# check sat behind the wait gates and the spawn budget, so a row that waited on
# a predecessor never reached it. The pool paged "under-used for 7899m: queued
# 6, building 0" about work that nobody could build.
#
#   P1   a row that waits on BH-890 (open PR), its own issue closed: the row is
#        FAILED, the file and the wait clock are gone, one log line, no page
#   P2   a spawn hold does not stop the sweep
#   P3   near misses keep the row: 200 open, 404, 502, a read that was cut, a
#        closed answer that is a pull request
#   P4   a ticket in the open listing costs no single read
#   P5   lane jobs (RB-), board ids and .failed.json parks are never read
#   P6   POOL_CLOSED_SWEEP_MAX=2 reads 2 per tick and rotates: two unreadable
#        rows do not hide the closed one behind them
#   P7   POOL_CLOSED_SWEEP_MAX=0 is off: the row stays, no read
#   P8   POOL_HOLD_CACHE_TTL_S=0: no listing read, the single read decides
#   U1   rows on a HOLD (.held) and rows that wait (.after + clock) are not
#        counted; the page says how many; a row with both counts once
#   U2   all rows held: no page
#   U3   near misses count: a .held not seen for 2 h, an .after with no clock
#   U4   no held row: the text is the old one, byte for byte
#
# The real bin/fly-pool.sh against a scratch HARNESS, a fake flyctl, a fake gh
# and a recording jobs client. The .held and after-since markers are written by
# the pool itself in a first tick, never by hand. No network.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/pool-closed-ticket.bh-11869-test.sh
# hub-load: a whole real pool tick (fly-pool, fleet-conf, jobs-client); the sweep reads the queue and marks of the tick itself.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
SRC_LIB="$DIR/bin/lib/pool-closed-ticket.sh"   # impact: the sweep under test
[ -f "$SRC_LIB" ] || bad "setup: bin/lib/pool-closed-ticket.sh does not exist"
NOW=$(date -u +%s)   # one clock read for the file

H="$T/h"
QD="$H/state/build-queue/project-5"; PD="$H/state/pool/project-5"
mkdir -p "$H/bin/lib/jobs" "$H/logs" "$H/flags" "$H/locks" "$H/env" "$H/fly" \
         "$H/state/fly" "$H/state/fly-pool/project-5" "$QD" "$PD" "$H/builds" "$T/fakebin"
: > "$H/env/fly.env"; : > "$H/env/global.env"
printf 'project-5 example-org/project-5 - - 0 local\n' > "$H/fleet.conf"
printf 'pool-project-5\n' > "$H/flags/fly-pool-app-project-5"
printf '{"app":"pool-project-5"}\n' > "$H/state/fly/project-5.json"
printf 'registry.fly.io/pool-project-5:deploy-01\n' > "$H/state/fly/project-5.image"
for L in bin/fly-pool.sh bin/lib/flags.sh bin/fleet-conf.sh bin/pool-cap.sh bin/result-prefix-ok.sh; do
  scratch_install_closure "$L" "$H" >/dev/null || { echo "closure install of $L failed"; exit 1; }
done
printf '#!/bin/bash\nexit 0\n' > "$H/bin/beat.sh"
printf '#!/bin/bash\nmkdir -p "$2"; : > "$2/global.env"; : > "$2/$1.env"; exit 0\n' > "$H/bin/fly-envbundle.sh"
printf '#!/bin/bash\necho "$*" >> "%s/alert-calls"\nexit 0\n' "$T" > "$H/bin/alert-line.sh"
printf '#!/bin/bash\nshift; exec "$@"\n' > "$T/fakebin/timeout"
printf '#!/bin/bash\nexit 0\n' > "$T/fakebin/flock"
printf '#!/bin/bash\nexit 0\n' > "$T/fakebin/sleep"
cat > "$H/bin/jobs-client.sh" <<JC
[ "\${BASH_SOURCE[0]}" = "\$0" ] && exit 1
queue_put()  { printf 'put %s\n' "\$*" >> "$T/q.log"; echo queued; }
queue_done() { printf 'done %s\n' "\$*" >> "$T/q.log"; return 0; }
JOBS_HARNESS="$H"; JOBS_BOX=fixture-box
_jobs_req() { return 1; }
_jobs_log() { :; }
. "$H/bin/lib/jobs/flags.sh"
JC
cat > "$T/fakebin/fly" <<FLY
#!/bin/bash
echo "\$*" >> "$T/fly-calls"
case "\$*" in
  *"machine status"*) echo "State: started" ;;
  *"machines list"*) echo '[]' ;;
  *"machine run"*) printf 'Machine ID: 1234567890abcd\\n' ;;
esac
exit 0
FLY
# gh. $T/issue-<n> says how the read of issue <n> answers: closed, open, 502,
# cut (rc 124, what \`timeout\` gives), pr (a closed pull request), hold (open,
# with a HOLD body). No file is 404. $T/listing is the open ai-build listing.
# BH-890 has an open PR. Any write is recorded in $T/gh-writes.
cat > "$T/fakebin/gh" <<GH
#!/bin/bash
printf '%s\n' "\$*" >> "$T/gh-calls"
a="\$*"
case "\$a" in *"-X POST"*|*"-X PATCH"*|*"-X DELETE"*|*"--method"*) printf '%s\n' "\$a" >> "$T/gh-writes"; exit 0 ;; esac
PR890='[{"number":890,"state":"open","html_url":"https://github.com/example-org/project-5/pull/890","body":"","draft":false,"head":{"ref":"ticket/bh-890","sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","repo":{"full_name":"example-org/project-5"}},"base":{"ref":"main"}}]'
hdr=0; case "\$a" in *" -i "*) hdr=1 ;; esac
say200() { [ "\$hdr" = 1 ] && printf 'HTTP/1.1 200 OK\n\n'; printf '%s\n' "\$1"; exit 0; }
case "\$a" in
  *"/comments"*) say200 '[]' ;;
  *"issues?state=open"*) say200 "\$(cat "$T/listing")" ;;
  *"pulls?state=open"*"ticket/bh-890"*) say200 "\$PR890" ;;
  *"pulls?state=open"*"head="*) say200 '[]' ;;
  *"pulls?state=open"*) say200 "\$PR890" ;;
  *"repos/example-org/project-5/issues/"*)
    n="\${a##*repos/example-org/project-5/issues/}"; n="\${n%%[!0-9]*}"
    case "\$(cat "$T/issue-\$n" 2>/dev/null)" in
      closed) say200 "{\"number\":\$n,\"state\":\"closed\",\"labels\":[{\"name\":\"ai-build\"}],\"title\":\"x\",\"body\":\"\"}" ;;
      pr)     say200 "{\"number\":\$n,\"state\":\"closed\",\"labels\":[],\"title\":\"x\",\"body\":\"\",\"pull_request\":{\"url\":\"x\"}}" ;;
      open)   say200 "{\"number\":\$n,\"state\":\"open\",\"labels\":[],\"title\":\"x\",\"body\":\"\"}" ;;
      hold)   say200 "{\"number\":\$n,\"state\":\"open\",\"labels\":[{\"name\":\"ai-build\"}],\"title\":\"x\",\"body\":\"HOLD: waiting on the client\"}" ;;
      502)    [ "\$hdr" = 1 ] && printf 'HTTP/1.1 502 Bad Gateway\n\n{}\n'; exit 1 ;;
      cut)    exit 124 ;;
    esac
    [ "\$hdr" = 1 ] && printf 'HTTP/1.1 404 Not Found\n\n{}\n'; exit 1 ;;
  *"repos/example-org/project-5"*) say200 '{"full_name":"example-org/project-5"}' ;;
esac
[ "\$hdr" = 1 ] && printf 'HTTP/1.1 404 Not Found\n\n{}\n'
exit 0
GH
chmod +x "$H/bin/"*.sh "$T/fakebin"/*

reset() {
  local p
  for p in "$QD"/* "$H/state/fly-pool/project-5"/* "$PD"/* "$H/state/pool-marks" "$H/state/pool-underuse" \
           "$H/state/pool-stall" "$H/builds"/* "$T"/issue-* "$H/flags"/alerted-* "$H/flags/pool-halt-project-5" "$T/q.log" "$T/gh-writes"; do
    [ -e "$p" ] && scratch_rm "$p"
  done
  printf '0\n' > "$H/flags/fly-pool-project-5"; echo '[]' > "$T/listing"
  : > "$T/q.log"
}
tick() {
  : > "$H/logs/fly-pool.log"; : > "$H/logs/ALERTS.log"; : > "$T/gh-calls"; : > "$T/alert-calls"; : > "$T/fly-calls"
  ( export PATH="$T/fakebin:$PATH" HARNESS="$H" FLEET_CONF="$H/fleet.conf" FLY_BIN_DIR="$T/fakebin" \
           FLY_API_TOKEN_project-5=fixture-fly-token GH_TOKEN=fixture-gh-token POOL_INFLIGHT_HOLD_READS=0 "$@"
    bash "$DIR/bin/fly-pool.sh" project-5 >/dev/null 2>&1 )
}
row() { # row <key> <ticket> [after]
  jq -nc --arg k "$1" --arg t "$2" --arg a "${3:-}" \
    '{ticket_id:$t,key:$k,attempt:1,deferrals:1,deaths:0,enqueued_at:"2026-12-24T00:00:00Z"} + (if $a=="" then {} else {after:$a} end)' > "$QD/$1.json"
}
issue() { printf '%s\n' "$2" > "$T/issue-$1"; }
listed() { jq -nc '[$ARGS.positional[] | tonumber | {number:., state:"open", updated_at:"2026-12-24T00:00:00Z", comments:0, labels:[{name:"ai-build"}], title:"x", body:""}]' --args "$@" > "$T/listing"; }
reads() { # reads <n> — single reads of issue <n> this tick
  grep -c "repos/example-org/project-5/issues/$1\$" "$T/gh-calls"; }
LOG="$H/logs/fly-pool.log"
halt() { : > "$H/flags/pool-halt-project-5"; }   # the tick stops after the under-use check, before any spawn
since_ago() { mkdir -p "$H/state/pool-underuse"; jq -nc --argjson s "$((NOW - $1))" '{since:$s}' > "$H/state/pool-underuse/project-5.json"; }

# ── P1: the incident ──────────────────────────────────────────────────────
# Tick 1 (issue open) lets the pool itself write the wait clock.
reset; row BH-1016 1016 BH-890; issue 1016 open; listed 1016
tick
[ -e "$PD/BH-1016.after-since" ] && [ -e "$QD/BH-1016.json" ] && ok || bad "P1 setup: the pool must hold BH-1016 behind BH-890 with a wait clock: $(grep BH-1016 "$LOG" | tail -2)"
issue 1016 closed; listed; since_ago 9000
tick POOL_UNDERUSE_QUEUE_MIN=0
[ ! -e "$QD/BH-1016.json" ] && ok || bad "P1: THE BUG: the queue file of a closed ticket must go: $(grep BH-1016 "$LOG" | tail -2)"
[ "$(grep -c '^done project-5 BH-1016 failed ticket 1016 is closed' "$T/q.log")" = 1 ] && ok || bad "P1: the row is FAILED once with the reason (q.log: $(tr '\n' '|' < "$T/q.log"))"
[ ! -e "$PD/BH-1016.after-since" ] && ok || bad "P1: the wait clock goes with the row"
[ "$(grep -c 'BH-1016: ticket 1016 is closed' "$LOG")" = 1 ] && ok || bad "P1: one log line names the closed row: $(grep BH-1016 "$LOG")"
grep -q 'under-used' "$T/alert-calls" && bad "P1: a closed row is not under-used work: $(cat "$T/alert-calls")" || ok
grep -q 'pool project-5: queued=0' "$LOG" && ok || bad "P1: the tick counts the queue after the sweep: $(grep 'queued=' "$LOG")"
[ ! -e "$T/gh-writes" ] && ok || bad "P1: the sweep writes nothing on GitHub: $(cat "$T/gh-writes")"

# ── P2: a spawn hold still sweeps ─────────────────────────────────────────
reset; row BH-1016 1016; issue 1016 closed
printf '%s fixture lane failure\n' "$((NOW + 3600))" > "$PD/_spawn-hold"
tick
grep -q 'spawn hold' "$LOG" && ok || bad "P2 setup: the hold must stand: $(tail -2 "$LOG")"
[ ! -e "$QD/BH-1016.json" ] && ok || bad "P2: a spawn hold must not keep a closed ticket's row"

# ── P3: near misses keep the row ──────────────────────────────────────────
for kind in open 404 502 cut pr; do
  reset; halt; row BH-1016 1016; [ "$kind" = 404 ] || issue 1016 "$kind"
  tick
  [ -e "$QD/BH-1016.json" ] && ! grep -q '^done' "$T/q.log" && ok || bad "P3: a '$kind' answer must keep the row (q.log: $(tr '\n' '|' < "$T/q.log"))"
  [ "$(reads 1016)" = 1 ] && ok || bad "P3: the '$kind' case must have been read once, got $(reads 1016)"
done

# ── P4: listed as open: no read ───────────────────────────────────────────
reset; halt; row BH-1016 1016; issue 1016 closed; listed 1016
tick
[ "$(reads 1016)" = 0 ] && [ -e "$QD/BH-1016.json" ] && ok || bad "P4: a ticket in the open listing costs no single read (reads $(reads 1016))"

# ── P5: rows the sweep must not touch ─────────────────────────────────────
reset; halt; row RB-1016 1016; row BH-7x abc-7; row BH-1017 1017; mv "$QD/BH-1017.json" "$QD/BH-1017.failed.json"
issue 1016 closed; issue 1017 closed
tick
[ -e "$QD/RB-1016.json" ] && [ -e "$QD/BH-7x.json" ] && [ -e "$QD/BH-1017.failed.json" ] && [ "$(reads 1016)$(reads 1017)" = 00 ] && ok \
  || bad "P5: lane jobs, board ids and parks stay ($(ls "$QD" | tr '\n' ' '); reads $(reads 1016) $(reads 1017))"

# ── P6: the cap rotates ───────────────────────────────────────────────────
reset; halt; for n in 2001 2002 2003; do row "BH-$n" "$n"; done; issue 2001 502; issue 2003 closed
tick POOL_CLOSED_SWEEP_MAX=2
[ "$(( $(reads 2001) + $(reads 2002) + $(reads 2003) ))" = 2 ] && [ -e "$QD/BH-2003.json" ] && ok \
  || bad "P6: tick 1 reads 2 of 3 rows ($(reads 2001) $(reads 2002) $(reads 2003))"
tick POOL_CLOSED_SWEEP_MAX=2
[ ! -e "$QD/BH-2003.json" ] && [ -e "$QD/BH-2001.json" ] && [ -e "$QD/BH-2002.json" ] && ok \
  || bad "P6: tick 2 starts after the last row read and reaches the closed one ($(ls "$QD" | tr '\n' ' '))"

# ── P7: off ───────────────────────────────────────────────────────────────
reset; halt; row BH-1016 1016; issue 1016 closed
tick POOL_CLOSED_SWEEP_MAX=0
[ -e "$QD/BH-1016.json" ] && [ "$(reads 1016)" = 0 ] && ok || bad "P7: 0 is off (reads $(reads 1016))"

# ── P8: the hold cache is off, so no listing read; the single read decides ─
reset; halt; row BH-1016 1016; issue 1016 closed
tick POOL_HOLD_CACHE_TTL_S=0
[ ! -e "$QD/BH-1016.json" ] && ! grep -q 'issues?state=open' "$T/gh-calls" && ok || bad "P8: with the cache off the sweep reads the issue only ($(grep -c 'issues?state=open' "$T/gh-calls") listing reads)"

# ── U: held rows ──────────────────────────────────────────────────────────
# Tick 1 writes the real markers: 301 and 302 on a HOLD, 303 behind BH-890.
held_fixture() {
  reset; row BH-301 301; row BH-302 302; row BH-303 303 BH-890
  issue 301 hold; issue 302 hold; issue 303 open; listed 301 302 303
  # The listing carries the body the hold gate reads.
  jq -c 'map(if .number == 303 then . else .body = "HOLD: waiting on the client" end)' "$T/listing" > "$T/listing.n" && mv "$T/listing.n" "$T/listing"
  tick
  [ -e "$PD/BH-301.held" ] && [ -e "$PD/BH-302.held" ] && [ -e "$PD/BH-303.after-since" ] && return 0
  bad "U setup: the pool must write the markers ($(ls "$PD" | tr '\n' ' '); $(grep -E 'BH-30[123]' "$LOG" | tail -3))"; return 1
}
page() { grep 'under-used' "$T/alert-calls" | head -n 1; }

held_fixture
row BH-304 304; row BH-305 305; listed 301 302 303 304 305; halt; since_ago 1000
row BH-301 301 BH-890; cp "$PD/BH-303.after-since" "$PD/BH-301.after-since"   # both marks on one row
tick POOL_UNDERUSE_QUEUE_MIN=1
case "$(page)" in *"queued 2 (3 held, not counted), building 0 of capacity 2 "*) ok ;; *) bad "U1: 2 buildable of 5, 3 held (got: $(page))" ;; esac
grep -q 'pool project-5: queued=5' "$LOG" && ok || bad "U1: the budget line still counts every row: $(grep 'queued=' "$LOG")"

held_fixture; halt; since_ago 9000
tick POOL_UNDERUSE_QUEUE_MIN=0
[ -z "$(page)" ] && [ ! -e "$H/state/pool-underuse/project-5.json" ] && ok || bad "U2: only held rows is not under-use (got: $(page))"

held_fixture; halt; since_ago 1000
jq -c --arg s "$(date -u -d "@$((NOW - 7200))" '+%Y-%m-%d %H:%M:%SZ' 2>/dev/null || date -u -r "$((NOW - 7200))" '+%Y-%m-%d %H:%M:%SZ')" '.last_seen=$s' "$PD/BH-301.held" > "$T/x" && mv "$T/x" "$PD/BH-301.held"
scratch_rm "$PD/BH-303.after-since"
tick POOL_UNDERUSE_QUEUE_MIN=1
case "$(page)" in *"queued 2 (1 held, not counted), building 0"*) ok ;; *) bad "U3: a stale .held and an .after with no clock are counted (got: $(page))" ;; esac

reset; row BH-304 304; row BH-305 305; listed 304 305; halt; since_ago 1000
tick POOL_UNDERUSE_QUEUE_MIN=1
case "$(page)" in *": queued 2, building 0 of capacity 2 (50% floor)"*) ok ;; *) bad "U4: no held row keeps the text (got: $(page))" ;; esac

echo "pool-closed-ticket.bh-11869-test: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
