#!/bin/bash
# tests/unblock-shadow-to-act.bh-11148-test.sh — BH-11148: an act tick on a key
# whose ledger row is a shadow `would`. Driven through the SHIPPED entry point
# `bin/unblock.sh tick` on its in-process path (UNBLOCK_TIMED=1), with the
# jobs API as a fixture.
#
#   L1  the claim answers 200 {claimed:true, id:42, from_shadow:true,
#       shadow_would_at}: 1 claim, 1 ub_act call, 1 RECORD; the log has
#       `claim <key>: took the shadow key of row 42 (shadow would at <ts>)`;
#       the tick line has `claimed=1 rows=1`
#   L2  the claim answers 409 {outcome:"would"} (an act-mode would): the
#       `held by row` line, 0 ub_act, 0 RECORD, no `took the shadow key` line
#   L3  a plain 200 (no from_shadow): 1 ub_act, no `took the shadow key` line
#   B   budget (BH-7563): 0 curl calls and 0 gh calls in every case
#
# MUTATIONS (D1), each tried once against bin/unblock.sh: drop the takeover
# line -> L1 red; log it on every 200 -> L3 red.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/unblock-shadow-to-act.bh-11148-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null 2>&1 && command -v flock >/dev/null 2>&1 || { echo "SKIP: jq or flock missing"; exit 0; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3] got [$2]"; }
has() { grep -qF -- "$3" "$2" 2>/dev/null && ok || bad "$1: [$3] not in $2: $(head -c 1200 "$2" 2>/dev/null)"; }
hasnt() { grep -qF -- "$3" "$2" 2>/dev/null && bad "$1: [$3] in $2" || ok; }
cnt() { if [ -f "$2" ]; then grep -c -- "$1" "$2"; else echo 0; fi; }

H="$T/h"; FXT="$T/fx"; FB="$T/fakebin"; COL="$T/collectors"
mkdir -p "$H/bin" "$H/env" "$FB" || exit 1
: > "$H/env/global.env"
printf 'project-6-os example-org/project-6 - - 3 hub 192.0.2.10\n' > "$H/fleet.conf"
for S in bin/unblock.sh bin/fleet-conf.sh bin/jobs-client.sh; do
  ( cd "$REPO" && scratch_install_closure "$S" "$H" ) >/dev/null || { echo "setup: closure $S"; exit 1; }
done
rm -f "$H/bin/lane-alert.sh"
printf '#!/bin/bash\nprintf "ALERT %%s\\n" "$*" >> "$FXT/seq.log"\nexit 0\n' > "$H/bin/lane-alert.sh"
chmod +x "$H/bin/lane-alert.sh"
for b in curl gh; do
  printf '#!/bin/bash\necho "%s $*" >> "%s/net.log"\nexit 7\n' "$b" "$T" > "$FB/$b"
  chmod +x "$FB/$b"
done

# The fixture: $FXT/claim.body is the claim answer, $FXT/claim.rc its rc.
cat > "$T/fx.sh" <<'SH'
seq_log() { printf '%s\n' "$*" >> "$FXT/seq.log"; }
setting_get() { seq_log "SETTING $1"; [ "$1" = unblock.enabled ] && { echo 1; return 0; }; return 2; }
lane_gate_or_exit() { return 0; }
lane_env_apply() { return 0; }
_jobs_req() {
  seq_log "JOBS $1 $2 ${3:-}"
  case "$1 $2" in
    "POST /api/unblock/decisions/claim") cat "$FXT/claim.body"; return "$(cat "$FXT/claim.rc")" ;;
    "POST /api/unblock/decisions/record") printf '{"ok":true}'; return 0 ;;
  esac
  return 1
}
ub_rules_eval() { cat >/dev/null; cat "$FXT/decisions.jsonl"; }
ub_act() { seq_log "ACT $(jq -r .decision_key <<<"$1")"; UB_ACT_OUTCOME=done; UB_ACT_DETAIL=UPDATED_BRANCH; return 0; }
SH

NOW=1790000000
reset() {
  local d
  for d in "$H/state" "$H/logs" "$H/locks" "$FXT" "$COL" "$T/net.log"; do scratch_rm "$d" || exit 1; done
  mkdir -p "$FXT" "$COL" "$H/state"
  : > "$FXT/seq.log"
  jq -nc --argjson fa "$NOW" '{fetched_at: $fa, values: {"unblock.project.project-6-os.mode": "act"}, seeded: {}}' \
    > "$H/state/settings-cache.json"
  cat > "$COL/queue.sh" <<'SH'
ub_collect_queue() { printf '%s\n' '{"id":"r1","kind":"behind","pr":1,"head":"aaaaaaaaaaaa","labels":[]}'; }
SH
  jq -cn '{decision_key: "u15-k1", project: "project-6-os", repo: "example-org/project-6", subject_kind: "pr",
    subject: "example-org/project-6#1", pr: 1, head: ("a" * 40), stall_class: "behind", rule_id: "U15-BEHIND",
    cites: ["G1"], class: "queue-requeue", decision: "act", action: {name: "update_branch", args: {pr: 1}},
    judge: null, evidence: {pr: 1}}' > "$FXT/decisions.jsonl"
}
tick() {
  env HARNESS="$H" FLEET_CONF="$H/fleet.conf" FXT="$FXT" UNBLOCK_FIXTURE="$T/fx.sh" UNBLOCK_COLLECTORS_DIR="$COL" HARNESS_TEST_SANDBOX=1 \
    LANE_GATE_DISABLE=1 LANE_GATE_NOW=$NOW LANE_GATE_CACHE_S=60 UNBLOCK_ACT=1 UNBLOCK_TIMED=1 JOBS_URL= HARNESS_SECRET= \
    PATH="$FB:$PATH" bash "$H/bin/unblock.sh" tick >"$T/out.txt" 2>&1
}
LOG="$H/logs/unblock.log"
claims() { cnt '^JOBS POST /api/unblock/decisions/claim' "$FXT/seq.log"; }
acts() { cnt '^ACT ' "$FXT/seq.log"; }
records() { cnt '^JOBS POST /api/unblock/decisions/record' "$FXT/seq.log"; }
budget() { eq "$1 B curl/gh calls" "$( [ -f "$T/net.log" ] && grep -c . "$T/net.log" || echo 0)" 0; }

# ═════ L1: a takeover claim ══════════════════════════════════════════════════
reset
printf '%s' '{"claimed":true,"id":42,"from_shadow":true,"shadow_would_at":"2026-11-30T10:00:00Z"}' > "$FXT/claim.body"
echo 0 > "$FXT/claim.rc"
tick; eq "L1 rc" "$?" 0
eq "L1 claims" "$(claims)" 1
eq "L1 the claim is mode act" "$(grep '^JOBS POST /api/unblock/decisions/claim' "$FXT/seq.log" | sed 's/^JOBS POST [^ ]* //' | jq -r .mode)" act
eq "L1 ub_act calls" "$(acts)" 1
eq "L1 records" "$(records)" 1
eq "L1 the record is ub_act's outcome" "$(grep '^JOBS POST /api/unblock/decisions/record' "$FXT/seq.log" | sed 's/^JOBS POST [^ ]* //' | jq -r .outcome)" done
has "L1 takeover line" "$LOG" "claim u15-k1: took the shadow key of row 42 (shadow would at 2026-11-30T10:00:00Z)"
eq "L1 one takeover line" "$(cnt 'took the shadow key' "$LOG")" 1
has "L1 tick line counts" "$LOG" "tick project-6-os mode=act collectors=1 unwired=0 failed=0 records=1 decisions=1 claimed=1 rows=1 deferred=0"
budget L1

# ═════ L2: an act-mode would holds the key (409) ═════════════════════════════
reset
printf '%s' '{"claimed":false,"id":43,"outcome":"would","decision":"act"}' > "$FXT/claim.body"
echo 9 > "$FXT/claim.rc"
tick; eq "L2 rc" "$?" 0
eq "L2 claims" "$(claims)" 1
eq "L2 ub_act calls" "$(acts)" 0
eq "L2 records" "$(records)" 0
has "L2 held line" "$LOG" "claim u15-k1: held by row 43 (would); skipped"
hasnt "L2 no takeover line" "$LOG" "took the shadow key"
has "L2 tick line" "$LOG" "claimed=0 rows=0"
budget L2

# ═════ L3: a plain claim logs no takeover ════════════════════════════════════
reset
printf '%s' '{"claimed":true,"id":44}' > "$FXT/claim.body"
echo 0 > "$FXT/claim.rc"
tick; eq "L3 rc" "$?" 0
eq "L3 ub_act calls" "$(acts)" 1
eq "L3 records" "$(records)" 1
hasnt "L3 no takeover line" "$LOG" "took the shadow key"
has "L3 tick line" "$LOG" "claimed=1 rows=1"
budget L3

echo "unblock-shadow-to-act.bh-11148: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
