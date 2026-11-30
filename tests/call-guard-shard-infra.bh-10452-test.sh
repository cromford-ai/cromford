#!/bin/bash
# tests/call-guard-shard-infra.bh-10452-test.sh — BH-10452 (BH-9555.2): a
# triage shard refused by the call-guard right after a could-not-read skip
# clears its spend stamp (REARM_UNOWNED), so the ticket is offered again. Any
# other last verdict keeps the stamp (REARM), as before.
#
# The last verdict is the newest `[<p>] ... <KEY> :: <action> :: <reason>` line
# of logs/decisions.log (bin/lib/cg-pending.sh cg_last_outcome); the reason is
# classified by the BH-9594 contract (bin/lib/could-not-read.sh cnr_classify_text).
#
#   I1  `skip :: gh returns 401 on this box`  -> stamp cleared, fp_fresh 1
#   I2  `skip :: rate limit exceeded`         -> cleared
#   I3  `skip :: waiting on client reply`     -> kept, fp_fresh 0
#   I4  `skip :: blocked by #401`             -> kept
#   I5  `triaged :: gh 401` (not a skip)      -> kept
#   I6  no decisions.log line for the key     -> kept
#   I9  CALL_GUARD_PENDING_FAIL=0 and the I1 line -> kept (the kill row)
#   I7  another project's 401 skip for the same key -> kept
#   V1  0 vendor calls
#
# Drives the REAL bin/triage-shard.sh with agent-call stubbed to answer the
# call-guard repeat mark (the BH-10274 rig).
# Run: HARNESS_TEST_SANDBOX=1 bash tests/call-guard-shard-infra.bh-10452-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
unset HARNESS H HARNESS_CHECKOUT AGENT_CALL_FP CALL_GUARD_PENDING_FAIL TSH_QUEUE
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null 2>&1 || { echo "jq missing — skipping"; exit 0; }
command -v python3 >/dev/null 2>&1 || { echo "python3 missing — skipping"; exit 0; }
export LANE_GATE_DISABLE=1 BOX_NAME=box-cgi
# ONE clock read for the whole suite: the stamp's epoch, so fp_fresh reads it fresh.
NOW=$(date +%s)
P=cgi-proj

mkdir -p "$T/vbin"
for v in gh claude codex curl; do
  printf '#!/bin/bash\nprintf "%%s\\n" "%s $*" >> "%s/vendor.calls"\nexit 1\n' "$v" "$T" > "$T/vbin/$v"
done
chmod +x "$T/vbin/"*
export PATH="$T/vbin:$PATH"

S="$T/s"; FX="$T/fx"
mkdir -p "$S/bin/lib" "$S/logs" "$S/locks" "$S/env" "$S/state" "$FX"
scratch_install_closure bin/triage-shard.sh "$S" >/dev/null 2>&1 || bad "install bin/triage-shard.sh"
rm -f "$S/bin/lib/triage-state.sh"
printf '#!/bin/sh\necho "CONTRACT: end with DECISION lines."\n' > "$S/bin/triage-contract.sh"
printf '#!/bin/sh\nexit 0\n' > "$S/bin/decision-log.sh"
printf '#!/bin/sh\nexit 0\n' > "$S/bin/beat.sh"
printf '#!/bin/sh\nexit 0\n' > "$S/bin/lane-alert.sh"
printf '#!/bin/sh\nexit 0\n' > "$S/bin/alert-line.sh"
printf '#!/bin/bash\n[ "${1:-}" = --projects-on-box ] && echo onlyone\nexit 0\n' > "$S/bin/fleet-conf.sh"
cat > "$S/bin/jobs-client.sh" <<'STUB'
job_open() { return 1; }
call_guard_list() { return 1; }
_jobs_req() { return 1; }
STUB
printf 'triage_park_on_refusal() { :; }\ntriage_park_note() { :; }\n' > "$S/bin/lib/triage-park.sh"
printf 'trp_on_repeat() { :; }\n' > "$S/bin/lib/triage-repeat-park.sh"
cat > "$S/bin/agent-call.sh" <<'STUB'
#!/bin/bash
echo 'AGENT_CALL_REFUSED call-guard repeat triage-shard BH-12 paid=2/2' > "$5"; exit 74
STUB
chmod +x "$S/bin/"*.sh
: > "$S/logs/READY-QUEUE.log"
FPF="$S/state/triage-shards/$P/BH-12.fp"
STAMP_FP=0123456789abcdef

fresh() { ( . "$S/bin/lib/triage-shards-lib.sh" 2>/dev/null; triage_shard_fp_fresh "$S" "$P" BH-12 "$STAMP_FP" ); echo $?; }
shard() { # shard <decisions.log line or empty>
  mkdir -p "${FPF%/*}"
  printf '%s\n%s\n' "$STAMP_FP" "$NOW" > "$FPF"
  printf '{"tickets":[{"id":"BH-12"}]}' > "$S/state/$P.gate.json"
  if [ -n "$1" ]; then printf '%s\n' "$1" > "$S/logs/decisions.log"; else : > "$S/logs/decisions.log"; fi
  : > "$S/logs/$P.log"
  ( export HARNESS="$S" TSH_MODEL=m TSH_RUNNER=codex TSH_GH=0 TSH_GATE=queue-pending
    printf 'TICK SCOPE (triage shard)\n\nWhat moved for BH-12:\nboard: BH-12 changed\n' > "$S/prompt.txt"
    bash "$S/bin/triage-shard.sh" "$P" BH-12 "$S/prompt.txt" >/dev/null 2>&1 )
}
DL="2026-11-28 05:00:00Z [$P] gate=queue-pending scope=shard"
cleared() { # cleared <case> <decisions line>
  shard "$2"
  [ ! -e "$FPF" ] && ok || bad "$1: the stamp must be cleared: $(cat "$FPF" 2>/dev/null)"
  [ "$(fresh)" = 1 ] && ok || bad "$1: triage_shard_fp_fresh must answer 1 after the clear"
  grep -q "last verdict was a could-not-read skip — stamp cleared, ticket left in scope" "$S/logs/$P.log" && ok \
    || bad "$1: the clear line: $(cat "$S/logs/$P.log")"
  grep -q '"BH-12"' "$S/state/$P.gate.json" && bad "$1: the ticket is re-armed" || ok
}
kept() { # kept <case> <decisions line>
  shard "$2"
  [ "$(head -1 "$FPF" 2>/dev/null)" = "$STAMP_FP" ] && ok || bad "$1: the stamp must be kept"
  [ "$(fresh)" = 0 ] && ok || bad "$1: triage_shard_fp_fresh must answer 0 (stamp kept)"
  grep -q "stamp kept, ticket left in scope" "$S/logs/$P.log" && ok || bad "$1: today's line: $(cat "$S/logs/$P.log")"
  grep -q "stamp cleared" "$S/logs/$P.log" && bad "$1: no clear line" || ok
}

cleared I1 "$DL BH-12 :: skip :: gh returns 401 on this box"
cleared I2 "$DL BH-12 :: skip :: API rate limit exceeded"
kept    I3 "$DL BH-12 :: skip :: waiting on client reply"
kept    I4 "$DL BH-12 :: skip :: blocked by #401"
kept    I5 "$DL BH-12 :: triaged :: gh 401"
kept    I6 ""
kept    I7 "2026-11-28 05:00:00Z [other-proj] gate=queue-pending scope=shard BH-12 :: skip :: gh returns 401 on this box"
# The NEWEST line for the key wins: an infra skip followed by a real verdict keeps the stamp.
kept    I8 "$DL BH-12 :: skip :: gh returns 401 on this box
$DL BH-12 :: skip :: waiting on client reply"

# The kill row at 0 restores today's behaviour: an infra skip keeps the stamp.
CALL_GUARD_PENDING_FAIL=0 kept I9 "$DL BH-12 :: skip :: gh returns 401 on this box"

[ "$(cat "$T/vendor.calls" 2>/dev/null | grep -c . || true)" = 0 ] && ok || bad "V1: vendor calls: $(cat "$T/vendor.calls")"

echo "pass=$PASS fail=$FAIL"
[ "$FAIL" -eq 0 ]
