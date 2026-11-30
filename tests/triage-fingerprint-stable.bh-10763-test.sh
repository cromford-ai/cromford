#!/bin/bash
# tests/triage-fingerprint-stable.bh-10763-test.sh — BH-10763: the triage
# shard's call fingerprint is STABLE for equal inputs and MOVES for a real one.
#
# The ticket read #9126's "project-3 triage repeats" as an fp that changes
# between calls. The live cost rows say otherwise: the fp was the same, and the
# "repeat" was the $0 failed claude rung plus the paid codex rung of ONE call.
# The one real defect: the call fp (AGENT_CALL_FP, bin/triage-shard.sh) was the
# dispatcher's board-state stamp only, so a model-route change inside the
# ledger window replayed the OLD model's answer (triage-shard is a replay
# stage). This suite pins both halves:
#   S1  two triage_shard_fp builds 2 min apart (fake clock) -> same stamp
#   S2  the REAL bin/triage-shard.sh twice, same stamp + model -> same call fp
#   C1  a new comment -> another stamp -> another call fp
#   B1  a body edit (updatedAt only) -> another stamp
#   M1  same stamp, another model -> another call fp   (fails before BH-10763)
#   N1  near misses: same model twice, an ISO-only queue edit -> no change
#   N2  no stamp -> no caller fp (agent-call keys on its own)
#   R1  acl_precall on a fake ledger: 2nd equal call is a REPLAY, no model call
#   R2  the other model's fp is a RUN, never the old model's answer
#   Z1  0 network calls
#
# Run from anywhere: tests/triage-fingerprint-stable.bh-10763-test.sh (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "ok: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v python3 >/dev/null || { echo "python3 missing — skipping"; exit 0; }

# --- fake network + fake clock on PATH ---------------------------------------
FB="$T/fakebin"; mkdir -p "$FB"
: > "$T/net.log"
for v in curl gh wget; do
  printf '#!/bin/sh\necho "%s $*" >> "%s"\nexit 7\n' "$v" "$T/net.log" > "$FB/$v"
done
REAL_DATE=$(command -v date)
T0=1795000000   # fixture clock: one fixed epoch, so no test picks its own day
echo "$T0" > "$T/clock"
cat > "$FB/date" <<EOF
#!/bin/bash
# The fake clock: epoch from $T/clock; every other format renders that epoch.
now=\$(cat "$T/clock")
case "\${1:-}" in
  +%s) echo "\$now" ;;
  -u) shift; exec "$REAL_DATE" -u -d "@\$now" "\$@" ;;
  *)  exec "$REAL_DATE" -d "@\$now" "\$@" ;;
esac
EOF
chmod +x "$FB/"*
tick() { echo $(( $(cat "$T/clock") + ${1:-120} )) > "$T/clock"; }
iso()  { "$REAL_DATE" -u -d "@$(cat "$T/clock")" '+%Y-%m-%dT%H:%M:%SZ'; }

# --- the stamp fixture: a GitHub-Issues board, key 563 -----------------------
H="$T/h"; P=fixproj; K=563
mkdir -p "$H/state" "$H/builds" "$H/logs"
pending() { # pending <comments> <updatedAt>
  printf '{"issues":[{"number":%s,"state":"OPEN","title":"Fix the discount toggle","comments":%s,"updatedAt":"%s"}]}\n' \
    "$K" "$1" "$2" > "$H/state/$P.gate.pending"
}
units() { # units <queue-iso>
  printf '%s\tboard\tboard %s: CHANGED %s Fix the discount toggle %s\n' "$K" "$P" "$K" "$(iso)" > "$H/units"
  printf '%s\tqueue\tREADY %s project=%s [open/none] re-read %s\n' "$K" "$K" "$P" "$1" >> "$H/units"
}
stamp() {
  ( PATH="$FB:$PATH"; . "$DIR/bin/lib/triage-shards-lib.sh"
    triage_shard_fp "$H" "$P" "$K" 1 "$H/units" )
}

# S1: equal inputs, 2 min apart on the fake clock, ISO stamps re-written
pending 2 2026-11-24T10:00:00Z
units "$(iso)"; F1=$(stamp)
tick 120
units "$(iso)"; F2=$(stamp)
[[ "$F1" =~ ^[0-9a-f]{16}$ ]] && [ "$F1" = "$F2" ] && ok "S1 same stamp 2 min apart ($F1)" \
  || bad "S1 equal inputs 2 min apart gave '$F1' then '$F2'"

# C1: one new comment (comments+1, updatedAt moves)
pending 3 2026-11-24T10:05:00Z; FC=$(stamp)
[[ "$FC" =~ ^[0-9a-f]{16}$ ]] && [ "$FC" != "$F1" ] && ok "C1 a new comment moves the stamp" \
  || bad "C1 a new comment kept the stamp '$F1' -> '$FC'"
# B1: a body edit (updatedAt only)
pending 2 2026-11-24T10:07:00Z; FB1=$(stamp)
[[ "$FB1" =~ ^[0-9a-f]{16}$ ]] && [ "$FB1" != "$F1" ] && ok "B1 a body edit moves the stamp" \
  || bad "B1 a body edit kept the stamp '$F1' -> '$FB1'"
# N1a: a queue line that differs only in an ISO stamp
pending 2 2026-11-24T10:00:00Z
units "2026-11-24T11:22:33Z"; FN=$(stamp)
[ "$FN" = "$F1" ] && ok "N1a an ISO-only queue edit keeps the stamp" \
  || bad "N1a an ISO-only queue edit moved the stamp '$F1' -> '$FN'"

# --- the REAL bin/triage-shard.sh and its closure, agent-call stubbed ----------
S="$T/shard"; mkdir -p "$S/bin/lib" "$S/logs" "$S/locks" "$S/state/triage-shards/$P" "$S/env"
scratch_install_closure bin/triage-shard.sh "$S" >/dev/null || exit 1
printf '#!/bin/sh\necho "CONTRACT: end with DECISION lines."\n' > "$S/bin/triage-contract.sh"
printf '#!/bin/sh\nexit 0\n' > "$S/bin/decision-log.sh"
printf '#!/bin/sh\nexit 0\n' > "$S/bin/beat.sh"
cat > "$S/bin/agent-call.sh" <<'STUB'
#!/bin/bash
printf '%s\n' "${AGENT_CALL_FP:-}" >> "$SHARD_SINK"
echo "tickets=1 done" > "$5"
STUB
chmod +x "$S/bin/"*.sh
printf 'dummy prompt' > "$S/prompt.txt"
FPF="$S/state/triage-shards/$P/$K.fp"
shard() { # shard <model> [nostamp] -> the AGENT_CALL_FP the shard handed agent-call
  if [ "${2:-}" = nostamp ]; then rm -f "$FPF"; else printf '%s\n1\n' "$F1" > "$FPF"; fi
  : > "$T/shard.sink"
  ( export HARNESS="$S" SHARD_SINK="$T/shard.sink" TSH_MODEL="$1" TSH_RUNNER=claude PATH="$FB:$PATH"
    bash "$S/bin/triage-shard.sh" "$P" "$K" "$S/prompt.txt" >/dev/null 2>&1 )
  cat "$T/shard.sink"
}
MA=claude-fable-5-1; MB=claude-opus-5-5   # fixture data only, passed as TSH_MODEL
C1=$(shard "$MA"); tick 120; C2=$(shard "$MA")
# BH-10452 tags the call fp with the pending queue and the box health
# (:q<8 hex>:h<8 hex>, bin/lib/cg-pending.sh cg_fp_tag); the board+model
# half is still exactly 16 hex and is what M1 compares.
FPRE="^$K:[0-9a-f]{16}(:q[0-9a-f]{8}:h[0-9a-f]{8})?$"
[[ "$C1" =~ $FPRE ]] && [ "$C1" = "$C2" ] && ok "S2 same stamp+model 2 min apart -> same call fp ($C1)" \
  || bad "S2 the shard handed '$C1' then '$C2'"
[ "$C1" = "$C2" ] && ok "N1b the same model passed twice keeps the call fp" || bad "N1b same model moved the call fp"
CM=$(shard "$MB")
[[ "$CM" =~ $FPRE ]] && [ "${CM%%:q*}" != "${C1%%:q*}" ] && ok "M1 another model -> another call fp ($CM)" \
  || bad "M1 a model change kept the call fp: '$C1' vs '$CM' — the ledger replays the old model's answer"
CN=$(shard "$MA" nostamp)
[ -z "$CN" ] && ok "N2 no stamp -> no caller fp" || bad "N2 a hand-launched shard handed '$CN'"

# --- R1/R2: acl_precall against a file-backed fake ledger --------------------
LED="$T/ledger"; mkdir -p "$LED"; : > "$T/begin.log"
R=$(
  export HARNESS="$T/rh" JOBS_URL=http://fake.invalid AGENT_CALL_GUARD_STAGE=triage-shard PATH="$FB:$PATH"
  mkdir -p "$HARNESS/logs"
  . "$DIR/bin/lib/agent-call-ledger.sh"
  # The fake worker: keyed on fp. begin -> run (opens a row) or, with replay=1
  # and a stored ok answer, replay. It runs inside acl_precall's $( ), so its
  # state lives in files.
  acl_req_begin() {
    local f; f="$LED/$(printf '%s' "$3" | sha256sum | cut -c1-16)"
    echo "fp=$3 replay=$7" >> "$T/begin.log"
    if [ "$7" = 1 ] && [ -s "$f.answer" ]; then
      jq -nc --rawfile a "$f.answer" '{decision:"replay",status:"ok",rc:0,attempts:1,answer_body:$a}'
    else
      : > "$f.row"; echo '{"decision":"run","status":"running","attempts":1}'
    fi
  }
  settle() { printf '%s' "$2" > "$LED/$(printf '%s' "$1" | sha256sum | cut -c1-16).answer"; }
  r1() { AGENT_CALL_FP="$C1" acl_precall triage "$P" psha1; }
  r1; echo "c1rc=$? dec=$ACL_DECISION src=$ACL_FP_SRC"
  settle "$ACL_FP" "DECISION: hold (model A)"
  r1; echo "c2rc=$? dec=$ACL_DECISION"
  acl_answer_to "$T/replayed.txt" && echo "answer=$(cat "$T/replayed.txt")"
  AGENT_CALL_FP="$CM" acl_precall triage "$P" psha1; echo "c3rc=$? dec=$ACL_DECISION"
)
grep -qx 'c1rc=0 dec=run src=caller' <<<"$R" && ok "R1a first call runs on the caller fp" || bad "R1a got: $R"
grep -qx 'c2rc=1 dec=replay' <<<"$R" && ok "R1b second equal call is a REPLAY (no model call)" || bad "R1b got: $R"
grep -qx 'answer=DECISION: hold (model A)' <<<"$R" && ok "R1c the replay hands back the stored answer" || bad "R1c got: $R"
[ "$(grep -c 'replay=1' "$T/begin.log")" = 3 ] && ok "R1d replay=1 asked on every triage-shard begin" \
  || bad "R1d begin log: $(cat "$T/begin.log")"
grep -qx 'c3rc=0 dec=run' <<<"$R" && ok "R2 the other model's fp runs, no replay of model A" || bad "R2 got: $R"

# --- Z1 ----------------------------------------------------------------------
[ ! -s "$T/net.log" ] && ok "Z1 0 network calls" || bad "Z1 network calls: $(cat "$T/net.log")"

echo "triage-fingerprint-stable: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
