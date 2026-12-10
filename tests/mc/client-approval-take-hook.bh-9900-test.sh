#!/bin/bash
# tests/mc/client-approval-take-hook.bh-9900-test.sh — BH-9900 (BH-9887 slice
# C1): the poll on each conductor tick. mc_nhv_gate (bin/lib/mc/classify.sh)
# calls mc_ca_withheld (bin/merge-conductor.d/bh-9887-client-approval.sh) on a
# withheld head; once the head's request is settled, that calls mc_ca_take
# (bin/merge-conductor.d/bh-9900-client-approval-take.sh), which spawns ONE
# detached bin/client-approval-take.sh per head per client_approval_board.poll_s.
#
# WHAT IS DRIVEN. The real classify.sh and BOTH real fragments, sourced in a
# fresh bash with a stub la_decide / la_human_needed / setting_get, and stub
# request and take scripts that record their argv
# (tests/client-approval-take.bh-9900-test.sh drives the real take script).
#   M1 withheld head, marker done: one take spawn (project slug pr head), one
#      `client-approval take spawned` line, no request spawn
#   M2 take_at inside poll_s: no spawn; past the poll_s ROW (not the fallback): spawn
#   M3 terminal takes: approved+published=1, hold+posted, cap-spent, off: no spawn
#   M3b take approved with published=no-standing / hold with the comment
#       pending: spawned again (the retry)
#   M4 KILL=1: a WOULD line, no spawn
#   M5 marker failed (request not settled): the request spawn, no take spawn
#   M6 switch off: no spawn of either
#   M7 la_decide rc 0 (the approval stands): no spawn of either
#   M8 with both fragments the C0 cases hold: cap-spent / no-ticket /
#      not-board / a fresh absent-route marker spawn nothing; sent spawns the
#      request only
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/mc/client-approval-take-hook.bh-9900-test.sh
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/../lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/../.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

U="$T/u"; ROWS="$T/rows"
mkdir -p "$U/bin/lib/mc" "$U/bin/merge-conductor.d" "$U/logs" "$U/state" "$U/builds/project-3-TK-7-1" "$ROWS"
scratch_install_closure bin/lib/mc/classify.sh "$U" >/dev/null || { echo "FAIL: closure of classify.sh"; exit 1; }
scratch_install_closure bin/lib/client-approval.sh "$U" >/dev/null || { echo "FAIL: closure of client-approval.sh"; exit 1; }
cp "$DIR/bin/merge-conductor.d/bh-9887-client-approval.sh" "$U/bin/merge-conductor.d/"
[ -r "$DIR/bin/merge-conductor.d/bh-9900-client-approval-take.sh" ] && cp "$DIR/bin/merge-conductor.d/bh-9900-client-approval-take.sh" "$U/bin/merge-conductor.d/"
REC="$U/builds/project-3-TK-7-1"
printf '{"ticket_id":"tk_77"}\n' > "$REC/job.json"
for s in request take; do
  cat > "$U/bin/client-approval-$s.sh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$T/spawns-$s.txt"
EOF
  chmod +x "$U/bin/client-approval-$s.sh"
done

HA=aaaaaaaa11aaaaaaaaaaaaaaaaaaaaaaaaaaaa01
PATHS="app/members/page.tsx, lib/mail/send.ts"
SW="client_approval_board.example-org.project-3"

gate() { # gate [extra snippet] — one mc_nhv_gate call (actions=1) in a fresh bash
  T="$T" U="$U" ROWS="$ROWS" REC_DIR="$REC" HEADX="$HA" EXTRA="${1:-}" bash -c '
    H="$U"; MC_H="$U"; MC_LOG="$T/mc.log"
    mc_log() { printf "%s\n" "$*" >> "$MC_LOG"; }
    setting_get() {
      [ -r "$ROWS/$1" ] || return 2
      cat "$ROWS/$1"
    }
    la_decide() {
      LA_REASON="touches member-facing paths; withheld"
      LA_PROTECTED_PATHS="app/members/page.tsx, lib/mail/send.ts"
      return "$(cat "$T/la-rc" 2>/dev/null || echo 1)"
    }
    la_human_needed() { return 0; }
    . "$U/bin/lib/mc/classify.sh" || exit 9
    for f in "$U"/bin/merge-conductor.d/*.sh; do [ -r "$f" ] && . "$f"; done
    P=project-3; REC="$REC_DIR"; KILL=0; MC_LA_MEMO_KEY=""
    eval "$EXTRA"
    mc_nhv_gate example-org/project-3 7 "$HEADX" 1; echo "rc=$?"
  ' 2>"$T/gate.err"
}
n_of() { if [ -r "$T/spawns-$1.txt" ]; then wc -l < "$T/spawns-$1.txt" | tr -d ' '; else echo 0; fi; }
# wait_n <request|take> <n> — wait (max 5 s) for <n> spawns; 0 waits 0.5 s.
wait_n() {
  local i=0 n=0
  while [ "$i" -lt 50 ]; do
    n=$(n_of "$1"); [ "$n" -ge "$2" ] && break
    sleep 0.1; i=$((i + 1))
  done
  if [ "$2" = 0 ]; then sleep 0.5; n=$(n_of "$1"); fi
  echo "$n"
}
reset() {
  rm -f "$T"/spawns-*.txt "$T/mc.log" "$ROWS"/* 2>/dev/null
  scratch_rm "$U/state/client-approval"
  echo 1 > "$T/la-rc"
  printf 'on' > "$ROWS/$SW"
}
# mark <status> [jq-update] — the head's marker
mark() {
  local f="$U/state/client-approval/project-3/7-$HA.json"
  mkdir -p "${f%/*}"
  jq -nc --arg s "$1" --arg h "$HA" --argjson c "$(date -u +%s)" \
    '{v:1,project:"project-3",repo:"example-org/project-3",pr:7,head:$h,ticket_id:"tk_77",status:$s,attempts:0,checked_at:$c,
      request_id:"req_1",approvers:["Dana"],comment:"posted",comment_attempts:0}' | jq -c "${2:-.}" > "$f"
}
ago() { echo $(( $(date -u +%s) - $1 )); }

# ── M1 ──────────────────────────────────────────────────────────────────────
reset; mark done
out=$(gate)
[ "$(wait_n take 1)" = 1 ] && ok || bad "M1: one take spawned (out: $out; err: $(cat "$T/gate.err"); log: $(cat "$T/mc.log" 2>/dev/null))"
[ "$(head -1 "$T/spawns-take.txt" 2>/dev/null)" = "project-3 example-org/project-3 7 $HA" ] && ok || bad "M1: take argv is project slug pr head (got '$(head -1 "$T/spawns-take.txt" 2>/dev/null)')"
[ "$(wait_n request 0)" = 0 ] && ok || bad "M1: a settled request is not asked again"
grep -q "client-approval take spawned for example-org/project-3#7@${HA:0:8}" "$T/mc.log" 2>/dev/null && ok || bad "M1: the spawned log line (log: $(cat "$T/mc.log" 2>/dev/null))"
grep -qi 'approved' "$T/mc.log" 2>/dev/null && bad "M1: the spawn line claims no approval" || ok

# ── M2: the poll interval ───────────────────────────────────────────────────
reset; mark done ".take = \"pending\" | .take_at = $(ago 10)"
gate >/dev/null
[ "$(wait_n take 0)" = 0 ] && ok || bad "M2: a take 10 s ago (poll_s fallback 60) spawns nothing"
reset; mark done ".take = \"pending\" | .take_at = $(ago 90)"
gate >/dev/null
[ "$(wait_n take 1)" = 1 ] && ok || bad "M2b: a take 90 s ago spawns again"
reset; mark done ".take = \"pending\" | .take_at = $(ago 90)"; printf '120' > "$ROWS/client_approval_board.poll_s"
gate >/dev/null
[ "$(wait_n take 0)" = 0 ] && ok || bad "M2c: the interval is the poll_s row (120 s), not the fallback"
reset; mark done ".take = \"absent-route\" | .take_at = $(ago 90)"
gate >/dev/null
[ "$(wait_n take 0)" = 0 ] && ok || bad "M2d: an absent-route take waits absent_recheck_s (3600), not poll_s"

# ── M3: terminal takes ──────────────────────────────────────────────────────
for upd in '.take = "approved" | .published = "1"' '.take = "hold" | .hold_comment = "posted"' \
           '.take = "hold" | .hold_comment = "cap-spent"' '.take = "cap-spent"' '.take = "off"'; do
  reset; mark done "$upd | .take_at = $(ago 4000)"
  gate >/dev/null
  [ "$(wait_n take 0)" = 0 ] && ok || bad "M3: a terminal take ($upd) spawns nothing"
done
for upd in '.take = "approved" | .published = "no-standing"' '.take = "hold" | .hold_comment = "pending"' '.take = "failed"' '.take = "mismatch"'; do
  reset; mark done "$upd | .take_at = $(ago 4000)"
  gate >/dev/null
  [ "$(wait_n take 1)" = 1 ] && ok || bad "M3b: a take that is not terminal ($upd) is retried"
done

# ── M4: kill switch ─────────────────────────────────────────────────────────
reset; mark done
gate 'KILL=1' >/dev/null
[ "$(wait_n take 0)" = 0 ] && ok || bad "M4: the kill switch spawns nothing"
grep -q "WOULD spawn a client-approval take for ${HA:0:8}" "$T/mc.log" 2>/dev/null && ok || bad "M4: a WOULD line (log: $(cat "$T/mc.log" 2>/dev/null))"

# ── M5: request not settled ─────────────────────────────────────────────────
reset; mark failed
gate >/dev/null
[ "$(wait_n request 1)" = 1 ] && ok || bad "M5: a failed marker spawns the request"
[ "$(wait_n take 0)" = 0 ] && ok || bad "M5: and no take"

# ── M6: switch off ──────────────────────────────────────────────────────────
reset; mark done; printf 'off' > "$ROWS/$SW"
gate >/dev/null
[ "$(wait_n take 0)" = 0 ] && [ "$(n_of request)" = 0 ] && ok || bad "M6: switch off spawns nothing"

# ── M7: la_decide rc 0 ──────────────────────────────────────────────────────
reset; mark done; echo 0 > "$T/la-rc"
gate >/dev/null
[ "$(wait_n take 0)" = 0 ] && [ "$(n_of request)" = 0 ] && ok || bad "M7: an approval that stands (rc 0) spawns nothing"

# ── M8: the C0 cases with both fragments ────────────────────────────────────
for s in cap-spent no-ticket not-board absent-route; do
  reset; mark "$s"
  gate >/dev/null
  [ "$(wait_n take 0)" = 0 ] && [ "$(n_of request)" = 0 ] && ok || bad "M8: a $s marker spawns nothing (take $(n_of take), request $(n_of request))"
done
reset; mark sent '.comment = "pending"'
gate >/dev/null
[ "$(wait_n request 1)" = 1 ] && [ "$(n_of take)" = 0 ] && ok || bad "M8: a sent marker with the comment due spawns the request only"
reset
gate >/dev/null
[ "$(wait_n request 1)" = 1 ] && [ "$(n_of take)" = 0 ] && ok || bad "M8: no marker spawns the request only"

echo "client-approval-take-hook.bh-9900-test: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
