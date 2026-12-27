#!/bin/bash
# tests/pool-closed-ticket.bh-11902-test.sh — BH-11902: the closed-ticket sweep
# reads an issue with the hold read's cut (POOL_HOLD_READ_TIMEOUT_S), and that
# cut does not leak into the pull-request reads of the same tick.
#
#   A1  hold cut 37, pool cut 11: the issue read runs under `timeout 37`, a
#       pull-request read of the same tick under `timeout 11`; the row closes
#   A2  the issue read is cut (rc 124): the row stays, one line says so
#   A3  POOL_HOLD_READ_TIMEOUT_S unset: the issue read runs under `timeout 45`
#
# The real bin/fly-pool.sh against a scratch HARNESS, a fake flyctl, a fake gh
# and a fake `timeout` that records its limit. No network.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/pool-closed-ticket.bh-11902-test.sh
# hub-load: a whole real pool tick; the limit is what the tick itself passes to `timeout`.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
SRC_LIB="$DIR/bin/lib/pool-closed-ticket.sh"   # impact: the sweep under test
[ -f "$SRC_LIB" ] || bad "setup: bin/lib/pool-closed-ticket.sh does not exist"

H="$T/h"
QD="$H/state/build-queue/project-5"
LOG="$H/logs/fly-pool.log"
mkdir -p "$H/bin/lib/jobs" "$H/logs" "$H/flags" "$H/locks" "$H/env" "$H/fly" \
         "$H/state/fly" "$H/state/fly-pool/project-5" "$QD" "$H/state/pool/project-5" "$H/builds" "$T/fakebin"
: > "$H/env/fly.env"; : > "$H/env/global.env"
printf 'project-5 example-org/project-5 - - 0 local\n' > "$H/fleet.conf"
printf 'pool-project-5\n' > "$H/flags/fly-pool-app-project-5"
printf '0\n' > "$H/flags/fly-pool-project-5"
printf '{"app":"pool-project-5"}\n' > "$H/state/fly/project-5.json"
printf 'registry.fly.io/pool-project-5:deploy-01\n' > "$H/state/fly/project-5.image"
for L in bin/fly-pool.sh bin/lib/flags.sh bin/fleet-conf.sh bin/pool-cap.sh bin/result-prefix-ok.sh; do
  scratch_install_closure "$L" "$H" >/dev/null || { echo "closure install of $L failed"; exit 1; }
done
printf '#!/bin/bash\nexit 0\n' > "$H/bin/beat.sh"
printf '#!/bin/bash\nmkdir -p "$2"; : > "$2/global.env"; : > "$2/$1.env"; exit 0\n' > "$H/bin/fly-envbundle.sh"
printf '#!/bin/bash\nexit 0\n' > "$H/bin/alert-line.sh"
printf '#!/bin/bash\nexit 0\n' > "$T/fakebin/flock"
printf '#!/bin/bash\nexit 0\n' > "$T/fakebin/sleep"
cat > "$H/bin/jobs-client.sh" <<JC
[ "\${BASH_SOURCE[0]}" = "\$0" ] && exit 1
queue_put()  { echo queued; }
queue_done() { printf 'done %s\n' "\$*" >> "$T/q.log"; return 0; }
JOBS_HARNESS="$H"; JOBS_BOX=fixture-box
_jobs_req() { return 1; }
_jobs_log() { :; }
. "$H/bin/lib/jobs/flags.sh"
JC
cat > "$T/fakebin/fly" <<'FLY'
#!/bin/bash
case "$*" in
  *"machine status"*) echo "State: started" ;;
  *"machines list"*) echo '[]' ;;
  *"machine run"*) printf 'Machine ID: 1234567890abcd\n' ;;
esac
exit 0
FLY
# timeout: records "<limit> <command>". The options before the limit are
# dropped. With $T/cut-issue, a read of one issue is cut (rc 124).
cat > "$T/fakebin/timeout" <<TO
#!/bin/bash
while :; do case "\$1" in -k|-s) shift 2 ;; -*) shift ;; *) break ;; esac; done
printf '%s\n' "\$*" >> "$T/timeout-calls"
shift
[ -e "$T/cut-issue" ] && case "\$*" in *issues/1016) exit 124 ;; esac
exec "\$@"
TO
# gh: issue 1016 is closed and is not in the open ai-build listing. BH-890 has an open PR.
cat > "$T/fakebin/gh" <<'GH'
#!/bin/bash
PR890='[{"number":890,"state":"open","html_url":"https://github.com/example-org/project-5/pull/890","body":"","draft":false,"head":{"ref":"ticket/bh-890","sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","repo":{"full_name":"example-org/project-5"}},"base":{"ref":"main"}}]'
say200() { [ "$hdr" = 1 ] && printf 'HTTP/1.1 200 OK\n\n'; printf '%s\n' "$1"; exit 0; }
hdr=0; case "$*" in *" -i "*) hdr=1 ;; esac
case "$*" in
  *"/comments"*) say200 '[]' ;;
  *"issues?state=open"*) say200 '[{"number":1017,"state":"open","updated_at":"2026-12-24T00:00:00Z","comments":0,"labels":[{"name":"ai-build"}],"title":"x","body":""}]' ;;
  *"pulls?state=open"*"ticket/bh-890"*) say200 "$PR890" ;;
  *"pulls?state=open"*"head="*) say200 '[]' ;;
  *"pulls?state=open"*) say200 "$PR890" ;;
  *"issues/1016") say200 '{"number":1016,"state":"closed","labels":[{"name":"ai-build"}],"title":"x","body":""}' ;;
  *"issues/1017") say200 '{"number":1017,"state":"open","labels":[{"name":"ai-build"}],"title":"x","body":""}' ;;
  *"repos/example-org/project-5") say200 '{"full_name":"example-org/project-5"}' ;;
esac
[ "$hdr" = 1 ] && printf 'HTTP/1.1 404 Not Found\n\n{}\n'
exit 0
GH
chmod +x "$H/bin/"*.sh "$T/fakebin"/*

row() { # row <key> <ticket> [after]
  jq -nc --arg k "$1" --arg t "$2" --arg a "${3:-}" \
    '{ticket_id:$t,key:$k,attempt:1,deferrals:1,deaths:0,enqueued_at:"2026-12-24T00:00:00Z"} + (if $a=="" then {} else {after:$a} end)' > "$QD/$1.json"
}
tick() { # tick [NAME=value...] — one real pool tick
  : > "$LOG"; : > "$T/timeout-calls"; : > "$T/q.log"
  ( unset POOL_HOLD_READ_TIMEOUT_S POOL_GH_READ_TIMEOUT_S
    export PATH="$T/fakebin:$PATH" HARNESS="$H" FLEET_CONF="$H/fleet.conf" FLY_BIN_DIR="$T/fakebin" \
           FLY_API_TOKEN_project-5=fixture-fly-token GH_TOKEN=fixture-gh-token POOL_INFLIGHT_HOLD_READS=0 "$@"
    bash "$DIR/bin/fly-pool.sh" project-5 >/dev/null 2>&1 )
}
limits() { # limits <pattern> — the distinct limits of the recorded reads that match
  awk -v p="$1" 'index($0, p) { print $1 }' "$T/timeout-calls" | sort -u | tr '\n' ' '; }
halt() { : > "$H/flags/pool-halt-project-5"; }   # the tick stops before any spawn

# ── A1: the two cuts of one tick ──────────────────────────────────────────
# No halt here: a halted tick stops before its pull-request reads. BH-1017 waits
# on BH-890 (open PR), so the tick reads pull requests and spawns nothing.
row BH-1016 1016; row BH-1017 1017 BH-890
tick POOL_HOLD_READ_TIMEOUT_S=37 POOL_GH_READ_TIMEOUT_S=11
[ "$(limits 'issues/1016')" = "37 " ] && ok || bad "A1: the sweep's issue read takes the hold cut 37 (got: $(limits 'issues/1016'))"
[ "$(limits '/pulls?')" = "11 " ] && ok || bad "A1: the pull-request reads keep the pool cut 11 (got: $(limits '/pulls?'))"
[ ! -e "$QD/BH-1016.json" ] && grep -q '^done project-5 BH-1016 failed ticket 1016 is closed' "$T/q.log" && ok \
  || bad "A1: the row of the closed ticket goes (q.log: $(tr '\n' '|' < "$T/q.log"))"
[ -e "$QD/BH-1017.json" ] && ok || bad "A1: the open ticket's row stays"

# ── A2: the read is cut ───────────────────────────────────────────────────
halt; scratch_rm "$QD/BH-1017.json"; row BH-1016 1016; : > "$T/cut-issue"
tick POOL_HOLD_READ_TIMEOUT_S=37 POOL_GH_READ_TIMEOUT_S=11
[ "$(limits 'issues/1016')" = "37 " ] && ok || bad "A2: the cut read ran under 37 (got: $(limits 'issues/1016'))"
[ -e "$QD/BH-1016.json" ] && [ ! -s "$T/q.log" ] && ok || bad "A2: a cut read keeps the row (q.log: $(tr '\n' '|' < "$T/q.log"))"
[ "$(grep -c 'the read of issue 1016 did not answer' "$LOG")" = 1 ] && ok || bad "A2: one line says that the read did not answer: $(tail -3 "$LOG")"

# ── A3: the fallback ──────────────────────────────────────────────────────
scratch_rm "$T/cut-issue"
tick
[ "$(limits 'issues/1016')" = "45 " ] && ok || bad "A3: with no hold cut set the limit is 45 (got: $(limits 'issues/1016'))"
[ ! -e "$QD/BH-1016.json" ] && ok || bad "A3: the row of the closed ticket goes"

echo "pool-closed-ticket.bh-11902-test: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
