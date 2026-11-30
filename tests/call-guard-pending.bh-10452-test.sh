#!/bin/bash
# tests/call-guard-pending.bh-10452-test.sh — BH-10452 (BH-9555.2): a
# call-guard refusal while ready work is pending is a failure, not a skip.
#
# THE DEFECT (live 2026-11-11: project-6-os, project-8, project-6,
# project-21). A `RUN queue-pending` triage tick handed bin/agent-call.sh no
# AGENT_CALL_FP, so the guard keyed every call on its HEAD+prompt fallback. An
# unchanged queue repeated it, the third call was refused rc 74, and
# bin/lib/rt/launch.sh logged `rc=skip` with an rc 0 beat. Work waited; nothing
# said so.
#
#   F1/F1b/F2  cg_pending_hash: keys + age bucket, never the line bytes
#   F3   cg_box_health_vec from seeded box_cred_health rows, cached for the TTL
#   F4   three run-triage ticks on an unchanged queue: the 3rd is refused; a
#        queue change gives a new fp and the 4th is allowed
#   F5   the AGENT_CALL_FP shape on queue-pending; none on RUN forced
#   P2   (REPRO) a refused queue-pending tick with BH-12 pending: rc=74 line,
#        no rc=skip, beat rc 74, lane tick failed, 1 counter row per tick,
#        gate.fail +1, ONE alert after two refused ticks
#   P3   queue-pending with only merged lines: rc=skip, beat 0, 0 rows, 0 alerts
#   P4   CALL_GUARD_PENDING_FAIL=0 with pending work: rc=skip, 0 rows, 0 alerts,
#        no AGENT_CALL_FP (the spend rollback)
#   P5   the counter POST fails: `counter row not written`, the alert still fires
#   G1-G7 cg_work_pending gate table
#   K1   knob defaults in catalog/lanes.d/_lib.call-guard.knobs.d/ and the seeded rows
#   D1-D10 the queue line table (cg_pending_keys / cg_line_pending)
#   S1   a stamped shard's AGENT_CALL_FP is <KEY>:<fp>:q<8hex>:h<8hex>
#   S4   CALL_GUARD_PENDING_FAIL=0: the shard fp is <KEY>:<fp> (no tag), no row
#   S2   a shard repeat refusal with a ready line: `shard KEY rc=74 :: call-guard
#        refused with work pending`, 1 row with key=KEY, 1 alert, and the
#        BH-3949 park looks up the `:` fp (no early return)
#   H1-H3 bin/lib/ph-cg-pending.sh fires / retracts / ignores plain skips
#   H4   its window, fire minimum and TTL are pipeline-health knobs
#   V1   0 vendor calls
#
# The jobs worker is the REAL worker on node:sqlite (tests/lib/ledger-worker-fake.bh-9064.mjs)
# behind a stub _jobs_req; agent-call.sh is a stub with a fake call-guard.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/call-guard-pending.bh-10452-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/jobs-schema.sh" || exit 1
unset HARNESS H HARNESS_CHECKOUT AGENT_CALL_FP CALL_GUARD_PENDING_FAIL CALL_GUARD_PENDING_ALERT_S TRIAGE_CG_AGE_BUCKET_S CG_HEALTH_TTL_S
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3] got [$2]"; fi; }
command -v jq      >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v node    >/dev/null || { echo "node missing — skipping"; exit 0; }
node -e "require('node:sqlite')" 2>/dev/null || { echo "node:sqlite missing — skipping"; exit 0; }
jobs_schema_render "$DIR" || exit 1
bash "$DIR/bin/compose-test-catalogs.sh" >/dev/null || { echo "FAIL: compose-test-catalogs"; exit 1; }
export LANE_GATE_DISABLE=1 LWF_SECRET=tok-fixture-bh10452 LWF_MJS="$DIR/tests/lib/ledger-worker-fake.bh-9064.mjs"
export BOX_NAME=box-cgt CG_NOW=1800000000
P=cgp-one; P2N=cgp-two

# The vendors: every call is logged and fails (V1).
mkdir -p "$T/vbin"
for v in gh claude codex curl; do
  printf '#!/bin/bash\nprintf "%%s\\n" "%s $*" >> "%s/vendor.calls"\nexit 1\n' "$v" "$T" > "$T/vbin/$v"
done
chmod +x "$T/vbin/"*
export PATH="$T/vbin:$PATH"

printf '%s example-org/%s https://one.example /api/board 2 box-a 192.0.2.1\n%s example-org/%s https://two.example /api/board 4 box-b 192.0.2.2\n' \
  "$P" "$P" "$P2N" "$P2N" > "$T/fleet.conf"
export FLEET_CONF="$T/fleet.conf"

# stub_jobs <harness> — bin/jobs-client.sh: _jobs_req to the real worker on
# $CGT_DB; the ready rows from $CGT_ROWS when CGT_ROWS_ON=1.
stub_jobs() {
  cat > "$1/bin/jobs-client.sh" <<'STUB'
ready_queue_rows_on() { [ "${CGT_ROWS_ON:-0}" = 1 ]; }
queue_ready_list() { cat "${CGT_ROWS:-/dev/null}" 2>/dev/null; }
_jobs_req() {
  local m="$1" p="$2" b="${3:-}" bf="" out rc code
  printf '%s %s\n' "$m" "$p" >> "$CGT_CALLS"
  case "$p" in /api/cg-pending-refusals*) [ "${CGT_POST_FAIL:-0}" = 1 ] && return 1 ;; esac
  case "$p" in /api/box-read-failures*) [ "${CGT_HEALTH_FAIL:-0}" = 1 ] && return 1 ;; esac
  if [ -n "$b" ]; then bf=$(mktemp "$CGT_TMP/body.XXXXXX"); printf '%s' "$b" > "$bf"; fi
  out=$(node "$LWF_MJS" "$CGT_DB" "$m" "https://jobs.test$p" ${bf:+"$bf"}); rc=$?
  [ -n "$bf" ] && rm -f "$bf"
  [ "$rc" = 0 ] || return 1
  code=${out##*$'\n'}
  case "$code" in 2*) printf '%s' "${out%$'\n'*}"; return 0 ;; *) return 1 ;; esac
}
STUB
}
sql() { node "$LWF_MJS" "$CGT_DB" --sql "$@"; }
nrows() { sql "SELECT count(*) AS n FROM cg_pending_refusals WHERE project=?" "${1:-$P}" | jq -r '.n'; }
export CGT_TMP="$T/tmp"; mkdir -p "$CGT_TMP"

# ── the lib harness ───────────────────────────────────────────────────────
LH="$T/lh"
mkdir -p "$LH/bin/lib" "$LH/logs" "$LH/state" "$LH/prompts"
scratch_install_closure bin/lib/cg-pending.sh "$LH" >/dev/null || bad "install bin/lib/cg-pending.sh"
scratch_install_closure bin/alert-line.sh "$LH" >/dev/null || bad "install bin/alert-line.sh"
scratch_install_closure bin/fleet-conf.sh "$LH" >/dev/null || bad "install bin/fleet-conf.sh"
printf '#!/bin/sh\nexit 0\n' > "$LH/bin/beat.sh"; chmod +x "$LH/bin/beat.sh"
stub_jobs "$LH"
export CGT_DB="$T/lh.db" CGT_CALLS="$T/lh.calls"; : > "$CGT_CALLS"
Q="$LH/logs/READY-QUEUE.log"
lib() { ( export HARNESS="$LH"; . "$LH/bin/lib/cg-pending.sh" || exit 99; "$@" ) 2>/dev/null; }

# ── F1 / F1b / F2 cg_pending_hash ─────────────────────────────────────────
printf 'BH-12 1 size=S kind=bug :: waiting on build project=%s\nBH-13 :: waiting on plan project=%s\n' "$P" "$P" > "$Q"
H1=$(lib cg_pending_hash "$LH" "$P")
[[ "$H1" =~ ^[0-9a-f]{8}$ ]] && ok || bad "F1: hash is 8 hex: [$H1]"
check "F1 same keys, same hash" "$(lib cg_pending_hash "$LH" "$P")" "$H1"
printf 'BH-14 :: waiting on review project=%s\n' "$P" >> "$Q"
H2=$(lib cg_pending_hash "$LH" "$P")
[ "$H2" != "$H1" ] && ok || bad "F1: a new key must give a new hash"
printf 'BH-13 :: re-checked 2026-11-28T05:00Z, still waiting project=%s\nBH-12 1 size=S kind=bug :: restamped 2026-11-28T06:00Z project=%s\n' "$P" "$P" > "$Q"
check "F1b restamped line text, same keys" "$(lib cg_pending_hash "$LH" "$P")" "$H1"
check "F1b .seen holds the current keys" "$(awk '{print $1}' "$LH/state/cg-pending/$P.seen" | paste -sd, -)" "BH-12,BH-13"
H3=$(CG_NOW=$((CG_NOW + 3600)) lib cg_pending_hash "$LH" "$P")
[ "$H3" != "$H1" ] && ok || bad "F2: the next age bucket must give a new hash"
check "F2 .seen keeps the first-seen epoch" "$(awk '$1=="BH-12"{print $2}' "$LH/state/cg-pending/$P.seen")" "$CG_NOW"
check "F2 same bucket, same hash" "$(CG_NOW=$((CG_NOW + 3599)) lib cg_pending_hash "$LH" "$P")" "$H1"
check "F2 TRIAGE_CG_AGE_BUCKET_S=7200 keeps +3600 in bucket 0" "$(CG_NOW=$((CG_NOW + 3600)) TRIAGE_CG_AGE_BUCKET_S=7200 lib cg_pending_hash "$LH" "$P")" "$H1"

# ── F3 cg_box_health_vec ──────────────────────────────────────────────────
sql "INSERT INTO box_cred_health (box, cred_class, consecutive, updated_at) VALUES ('box-cgt','gh-pat',2,'2026-11-28T00:00:00Z')"
sql "INSERT INTO box_cred_health (box, cred_class, consecutive, updated_at) VALUES ('box-cgt','gh-app',0,'2026-11-28T00:00:00Z')"
: > "$CGT_CALLS"
check "F3 health vec" "$(lib cg_box_health_vec "$LH")" "gh-app=ok,gh-pat=failing"
check "F3 one GET" "$(grep -c 'GET /api/box-read-failures?box=box-cgt' "$CGT_CALLS")" 1
check "F3 within the TTL, from the cache" "$(CG_NOW=$((CG_NOW + 30)) lib cg_box_health_vec "$LH")" "gh-app=ok,gh-pat=failing"
check "F3 within the TTL, 0 more GETs" "$(grep -c 'box-read-failures' "$CGT_CALLS")" 1
check "F3 cache file" "$(jq -r '.vec' "$LH/state/box-health.json")" "gh-app=ok,gh-pat=failing"
sql "UPDATE box_cred_health SET consecutive=0 WHERE cred_class='gh-pat'"
check "F3 past the TTL, read again" "$(CG_NOW=$((CG_NOW + 61)) lib cg_box_health_vec "$LH")" "gh-app=ok,gh-pat=ok"
check "F3 a failed read keeps the cached vec" "$(CG_NOW=$((CG_NOW + 999)) CGT_HEALTH_FAIL=1 lib cg_box_health_vec "$LH")" "gh-app=ok,gh-pat=ok"
rm -f "$LH/state/box-health.json"
check "F3 a failed read, no cache: -" "$(CGT_HEALTH_FAIL=1 lib cg_box_health_vec "$LH")" "-"
TAG=$(lib cg_fp_tag "$LH" "$P")
[[ "$TAG" =~ ^q[0-9a-f]{8}:h[0-9a-f]{8}$ ]] && ok || bad "F3: cg_fp_tag shape: [$TAG]"

# ── D1-D10 the queue line table ───────────────────────────────────────────
dk() { printf '%s\n' "$2" > "$Q"; check "$1" "$(lib cg_pending_keys "$LH" "$P" | paste -sd, -)" "$3"; }
dk D1 "BH-12 1 size=S kind=bug :: waiting on build project=$P" BH-12
dk D2 "BH-12 1 size=S kind=bug :: PR #45 merged, close-out owed project=$P" ""
dk D3 "BH-12 :: merged as #45" ""
dk D4 "BH-12 :: unmerged PR #45 needs rebase" BH-12
dk D5 "BH-12 :: PR #45 not merged yet" BH-12
dk D6 "BH-12 :: awaiting merge queue" BH-12
dk D7 "BH-99 1 size=S :: waiting on build project=$P2N" ""
dk D9 "2026-11-11T10:00Z BH-12 waiting" BH-12
: > "$Q"; check "D10 empty queue" "$(lib cg_pending_keys "$LH" "$P")" ""
printf '%s\tBH-31\t31\t-\n' "$P" > "$T/rows.tsv"
check "D8 a ready row with no file line" "$(CGT_ROWS_ON=1 CGT_ROWS="$T/rows.tsv" lib cg_pending_keys "$LH" "$P")" "BH-31"
lib cg_line_pending "BH-12 :: waiting" && ok || bad "D1: cg_line_pending"
lib cg_line_pending "BH-12 :: PR 45 was merged" && bad "D2: cg_line_pending 'PR 45 was merged'" || ok
lib cg_line_pending "BH-12 :: merge-ready" && ok || bad "D6: cg_line_pending merge-ready"
printf 'BH-12 :: waiting project=%s\nBH-13 :: waiting project=%s\n' "$P" "$P" > "$Q"
check "D key filter" "$(lib cg_pending_keys "$LH" "$P" BH-13)" "BH-13"
check "D key filter, absent key" "$(lib cg_pending_keys "$LH" "$P" BH-77)" ""

# ── G1-G7 cg_work_pending ─────────────────────────────────────────────────
g() { lib cg_work_pending "$LH" "$P" "$2"; check "$1" "$?" "$3"; }
g G1 "RUN queue-pending" 0
g G2 "RUN ts-deferred" 0
g G4 "RUN forced" 1
g G5 "RUN board-changed" 1
g G6 "RUN results-sweep" 1
( export CALL_GUARD_PENDING_FAIL=0; g G7 "RUN queue-pending" 1 )
: > "$Q"; g G3 "RUN ts-deferred" 1
printf 'BH-12 :: PR #45 merged project=%s\n' "$P" > "$Q"; g G3b "RUN queue-pending" 1
printf 'BH-12 :: waiting project=%s\n' "$P" > "$Q"
lib cg_key_pending "$LH" "$P" BH-12; check "G8 cg_key_pending BH-12" "$?" 0
lib cg_key_pending "$LH" "$P" BH-13; check "G8 cg_key_pending BH-13 (no line)" "$?" 1
( export CALL_GUARD_PENDING_FAIL=0; lib cg_key_pending "$LH" "$P" BH-12; check "G8 kill row" "$?" 1 )

# ── K1 knob defaults and seeded rows ──────────────────────────────────────
# A new knob is its own file (BH-4987): catalog/lanes.d/_lib.call-guard.knobs.d/<ENV>.json.
kd() { jq -r --arg e "$1" 'select(.env == $e) | "\(.default) \(.read_in)"' "$DIR/catalog/lanes.d/_lib.call-guard.knobs.d/$1.json"; }
check "K1 CALL_GUARD_PENDING_FAIL" "$(kd CALL_GUARD_PENDING_FAIL)" "1 bin/lib/cg-pending.sh"
check "K1 CALL_GUARD_PENDING_ALERT_S" "$(kd CALL_GUARD_PENDING_ALERT_S)" "3600 bin/lib/cg-pending.sh"
check "K1 TRIAGE_CG_AGE_BUCKET_S" "$(kd TRIAGE_CG_AGE_BUCKET_S)" "3600 bin/lib/cg-pending.sh"
check "K1 CG_HEALTH_TTL_S" "$(kd CG_HEALTH_TTL_S)" "60 bin/lib/cg-pending.sh"
sv() { sql "SELECT value FROM settings WHERE key=?" "$1" | jq -r '.value'; }
check "K1 row call_guard_pending_fail" "$(sv lib.call-guard.call_guard_pending_fail)" 1
check "K1 row call_guard_pending_alert_s" "$(sv lib.call-guard.call_guard_pending_alert_s)" 3600
check "K1 row triage_cg_age_bucket_s" "$(sv lib.call-guard.triage_cg_age_bucket_s)" 3600
check "K1 row cg_health_ttl_s" "$(sv lib.call-guard.cg_health_ttl_s)" 60
check "K1 row retention days" "$(sv retention.cg_pending_refusals.days)" 30
check "K1 row recent_max" "$(sv cg_pending_refusals.recent_max)" 50

# ── the run-triage rig (F4, F5, P2-P5) ────────────────────────────────────
mkrig() { # mkrig <root> <gate>
  local h="$1" s
  mkdir -p "$h/bin/lib/rt" "$h/logs" "$h/state" "$h/locks" "$h/env" "$h/flags" "$h/prompts" "$h/builds" "$h/catalog" "$h/fixture"
  . "$DIR/tests/lib/model-route-stub.sh" || exit 1; model_routes_fixture "$h" "$P" || exit 1
  : > "$h/env/global.env"; : > "$h/logs/READY-QUEUE.log"; : > "$h/flags/triage-shards-off"
  echo "SOP for $P. Fetch the thread. Do the work." > "$h/prompts/$P.md"
  for s in run-triage.sh triage-shard.sh; do
    sed -e "s|/root/harness|$h|g" -e "s|/root/repos|$T/repos|g" "$DIR/bin/$s" > "$h/bin/$s"; chmod +x "$h/bin/$s"
  done
  for s in "$DIR"/bin/lib/rt/*.sh; do
    sed -e "s|/root/harness|$h|g" -e "s|/root/repos|$T/repos|g" "$s" > "$h/bin/lib/rt/$(basename "$s")"
  done
  # scratch-closure-allow: run-triage is installed sed-rewritten (/root/harness -> scratch), so the closure cannot install it; this lib is its one plain dependency
  cp "$DIR/bin/lib/triage-shards-lib.sh" "$h/bin/lib/triage-shards-lib.sh"
  scratch_install_closure bin/lib/cg-pending.sh "$h" >/dev/null || bad "rig: install bin/lib/cg-pending.sh"
  scratch_install_closure bin/alert-line.sh "$h" >/dev/null || bad "rig: install bin/alert-line.sh"
  for s in fleet-conf.sh project-of.sh decision-log.sh queue-line-drop.sh; do
    [ -e "$h/bin/$s" ] || ln -sf "$DIR/bin/$s" "$h/bin/$s"
  done
  stub_jobs "$h"
  printf '#!/bin/sh\necho %s\n' "$BOX_NAME" > "$h/bin/box-name.sh"
  printf '{"issues":[{"number":561,"state":"OPEN","title":"a"}],"prs":[]}' > "$h/fixture/pending.json"
  printf 'OLD-BOARD-STATE' > "$h/state/$P.gate.json"
  echo "$((CG_NOW - 600))" > "$h/state/$P.gate-meta"
  cat > "$h/bin/triage-gate.sh" <<STUB
#!/bin/bash
cp "$h/fixture/pending.json" "$h/state/\$1.gate.pending"
[ "\${2:-}" = "--pending" ] && exit 0
echo "$2"
exit 0
STUB
  printf '#!/bin/sh\nexit 2\n' > "$h/bin/gate-diff.sh"
  printf '#!/bin/sh\nexit 0\n' > "$h/bin/unblocked-children.sh"
  printf '#!/bin/sh\necho "CONTRACT: end with DECISION lines."\n' > "$h/bin/triage-contract.sh"
  printf '#!/bin/sh\nprintf "%%s\\n" "$1" >> "%s/fixture/beats"\nexit 0\n' "$h" > "$h/bin/beat.sh"
  printf '#!/bin/sh\nexit 0\n' > "$h/bin/lane-alert.sh"
  # The fake call-guard: refused (rc 74) at 2 paid calls of one AGENT_CALL_FP,
  # or always with fixture/refuse.
  cat > "$h/bin/agent-call.sh" <<STUB
#!/bin/bash
fp="\${AGENT_CALL_FP:-}"
printf 'FP=%s\n' "\$fp" >> "$h/fixture/fps"
n=\$(grep -cxF -- "\$fp" "$h/fixture/paid" 2>/dev/null || true)
if [ -f "$h/fixture/refuse" ] || [ "\${n:-0}" -ge 2 ]; then
  echo "AGENT_CALL_REFUSED call-guard repeat triage paid=2/2 fp=\${fp:-fallback}" > "\$5"; exit 74
fi
printf '%s\n' "\$fp" >> "$h/fixture/paid"
echo "tickets=1 triage ran" > "\$5"; exit 0
STUB
  chmod +x "$h/bin/"*.sh
}
HR=""
tick()    { ( unset AGENT_CALL_FP; HARNESS="$HR" "$HR/bin/run-triage.sh" "$P" ) >/dev/null 2>&1; }
plog()    { cat "$HR/logs/$P.log" 2>/dev/null; }
beat_rc() { tail -1 "$HR/fixture/beats" 2>/dev/null | jq -r '.rc' 2>/dev/null; }
nalert()  { grep -c "\[call-guard\] $P: refused a paid call with" "$HR/logs/ALERTS.log" 2>/dev/null || true; }
lastfp()  { tail -1 "$HR/fixture/fps" 2>/dev/null | sed 's/^FP=//'; }

# ── F4 / F5 the fingerprint moves with the queue ──────────────────────────
HR="$T/f4"; mkrig "$HR" "RUN queue-pending"
export CGT_DB="$T/f4.db" CGT_CALLS="$T/f4.calls"; : > "$CGT_CALLS"
printf 'BH-12 1 size=S kind=bug :: waiting on build project=%s\n' "$P" > "$HR/logs/READY-QUEUE.log"
tick; tick; tick
check "F4 3 calls made" "$(grep -c . "$HR/fixture/fps")" 3
check "F4 2 paid" "$(grep -c . "$HR/fixture/paid")" 2
grep -q 'rc=74 :: call-guard refused with work pending' <<<"$(plog)" && ok || bad "F4: the 3rd tick is refused with work pending: $(plog | tail -2)"
FP1=$(lastfp)
[[ "$FP1" =~ ^triage:$P:q[0-9a-f]{8}:h[0-9a-f]{8}:p[0-9a-f]{16}$ ]] && ok || bad "F5: AGENT_CALL_FP shape on queue-pending: [$FP1]"
printf 'BH-15 :: waiting on plan project=%s\n' "$P" >> "$HR/logs/READY-QUEUE.log"
tick
[ "$(lastfp)" != "$FP1" ] && ok || bad "F4: a changed queue must change the fp"
check "F4 the 4th tick is allowed (3 paid)" "$(grep -c . "$HR/fixture/paid")" 3
grep -q '\] rc=0 :: tickets=1' <<<"$(plog | tail -1)" && ok || bad "F4: the 4th tick logs rc=0: $(plog | tail -1)"
HR="$T/f5"; mkrig "$HR" "RUN forced"
printf 'BH-12 :: waiting project=%s\n' "$P" > "$HR/logs/READY-QUEUE.log"
tick
check "F5 no AGENT_CALL_FP on RUN forced" "$(lastfp)" ""

# ── P2 (REPRO) a refusal with work pending is a failure ───────────────────
HR="$T/p2"; mkrig "$HR" "RUN queue-pending"
export CGT_DB="$T/p2.db" CGT_CALLS="$T/p2.calls"; : > "$CGT_CALLS"
printf 'BH-12 1 size=S kind=bug :: waiting on build project=%s\n' "$P" > "$HR/logs/READY-QUEUE.log"
: > "$HR/fixture/refuse"
tick
grep -q "\[$P\] rc=74 :: call-guard refused with work pending — AGENT_CALL_REFUSED call-guard repeat" <<<"$(plog)" && ok \
  || bad "P2: the project log must carry 'rc=74 :: call-guard refused with work pending': $(plog | tail -3)"
grep -q '\] rc=skip ::' <<<"$(plog)" && bad "P2: no rc=skip line with work pending: $(plog | tail -3)" || ok
check "P2 beat rc" "$(beat_rc)" 74
check "P2 counter rows after tick 1" "$(nrows)" 1
check "P2 the row's gate" "$(sql "SELECT gate FROM cg_pending_refusals WHERE project=?" "$P" | jq -r .gate)" "queue-pending"
case "$(sql "SELECT fp FROM cg_pending_refusals WHERE project=?" "$P" | jq -r .fp)" in "triage:$P:q"*) ok ;; *) bad "P2: the row carries the triage fp" ;; esac
check "P2 gate.fail count" "$(sed -n 2p "$HR/state/$P.gate.fail" 2>/dev/null)" 1
check "P2 1 alert after tick 1" "$(nalert)" 1
grep -q 'triage run exited rc=74' "$HR/logs/ALERTS.log" && bad "P2: no raw 'triage run exited' ALERTS line" || ok
tick
check "P2 counter rows after tick 2" "$(nrows)" 2
check "P2 still 1 alert after 2 refused ticks" "$(nalert)" 1
check "P2 gate.fail count after tick 2" "$(sed -n 2p "$HR/state/$P.gate.fail" 2>/dev/null)" 2
CG_NOW=$((CG_NOW + 3600)) tick
check "P2 the dedupe window passed: 2 alerts" "$(nalert)" 2
# LANE_TICK failed: rt_launch calls lane_tick with `failed`.
HR2="$HR"; cat >> "$HR2/bin/jobs-client.sh" <<'STUB'
lane_tick() { printf '%s\n' "$2" >> "$CGT_TMP/lane-ticks"; }
STUB
: > "$CGT_TMP/lane-ticks"
tick
grep -qx failed "$CGT_TMP/lane-ticks" && ok || bad "P2: lane tick failed: [$(paste -sd' ' "$CGT_TMP/lane-ticks")]"
grep -qx skip "$CGT_TMP/lane-ticks" && bad "P2: no lane tick skip with work pending" || ok

# ── P3 only merged lines: still a skip ────────────────────────────────────
HR="$T/p3"; mkrig "$HR" "RUN queue-pending"
export CGT_DB="$T/p3.db" CGT_CALLS="$T/p3.calls"; : > "$CGT_CALLS"
printf 'BH-12 :: PR #45 merged, close-out owed project=%s\n' "$P" > "$HR/logs/READY-QUEUE.log"
: > "$HR/fixture/refuse"
tick
grep -q '\] rc=skip :: call-guard repeat (no new input)' <<<"$(plog)" && ok || bad "P3: rc=skip: $(plog | tail -2)"
check "P3 beat rc" "$(beat_rc)" 0
check "P3 rows" "$(nrows)" 0
check "P3 alerts" "$(nalert)" 0

# ── P4 the kill row ───────────────────────────────────────────────────────
HR="$T/p4"; mkrig "$HR" "RUN queue-pending"
export CGT_DB="$T/p4.db" CGT_CALLS="$T/p4.calls"; : > "$CGT_CALLS"
printf 'BH-12 :: waiting on build project=%s\n' "$P" > "$HR/logs/READY-QUEUE.log"
echo CALL_GUARD_PENDING_FAIL=0 > "$HR/env/global.env"
: > "$HR/fixture/refuse"
tick
grep -q '\] rc=skip :: call-guard repeat (no new input)' <<<"$(plog)" && ok || bad "P4: rc=skip: $(plog | tail -2)"
check "P4 beat rc" "$(beat_rc)" 0
check "P4 rows" "$(nrows)" 0
check "P4 alerts" "$(nalert)" 0
# The kill row is the spend rollback too: no queue fingerprint, so the call
# keys on agent-call.sh's own fallback, as before BH-10452.
check "P4 no AGENT_CALL_FP with the kill row at 0" "$(lastfp)" ""

# ── P5 the counter POST fails: the alert still fires ──────────────────────
HR="$T/p5"; mkrig "$HR" "RUN queue-pending"
export CGT_DB="$T/p5.db" CGT_CALLS="$T/p5.calls"; : > "$CGT_CALLS"
printf 'BH-12 :: waiting on build project=%s\n' "$P" > "$HR/logs/READY-QUEUE.log"
: > "$HR/fixture/refuse"
CGT_POST_FAIL=1 tick
grep -q "\[$P\] cg-pending: counter row not written (rc 1)" <<<"$(plog)" && ok || bad "P5: counter row not written: $(plog | tail -3)"
check "P5 rows" "$(nrows)" 0
check "P5 alerts" "$(nalert)" 1
grep -q 'rc=74 :: call-guard refused with work pending' <<<"$(plog)" && ok || bad "P5: rc=74 line"

# ── S1 / S2 the shard ─────────────────────────────────────────────────────
S="$T/s"; FX="$T/sfx"
mkdir -p "$S/bin/lib" "$S/logs" "$S/locks" "$S/env" "$S/state" "$FX"
scratch_install_closure bin/triage-shard.sh "$S" >/dev/null || bad "install bin/triage-shard.sh"
scratch_install_closure bin/alert-line.sh "$S" >/dev/null || bad "install bin/alert-line.sh"
scratch_install_closure bin/fleet-conf.sh "$S" >/dev/null || bad "install bin/fleet-conf.sh"
rm -f "$S/bin/lib/triage-state.sh"
printf '#!/bin/sh\necho "CONTRACT: end with DECISION lines."\n' > "$S/bin/triage-contract.sh"
printf '#!/bin/sh\nexit 0\n' > "$S/bin/decision-log.sh"
printf '#!/bin/sh\nexit 0\n' > "$S/bin/beat.sh"
printf '#!/bin/sh\nexit 0\n' > "$S/bin/lane-alert.sh"
stub_jobs "$S"
cat >> "$S/bin/jobs-client.sh" <<'STUB'
job_open() { return 1; }
# The BH-3949 park's reads: a call-guard row for exactly the fp it is handed.
call_guard_list() { jq -nc --arg fp "$(cat "$FX/cg-row-fp" 2>/dev/null)" '{rows:[{fp:$fp, refused_since_reset:1, paid:2}]}'; }
triage_state_get() { echo '{}'; }
triage_state_put() { return 0; }
STUB
printf 'trp_on_repeat() { :; }\n' > "$S/bin/lib/triage-repeat-park.sh"
cat > "$S/bin/agent-call.sh" <<'STUB'
#!/bin/bash
printf '%s\n' "${AGENT_CALL_FP:-}" >> "$FX/fps"
cat "$FX/out" > "$5"; exit "$(cat "$FX/rc")"
STUB
chmod +x "$S/bin/"*.sh
export FX
STAMP_FP=0123456789abcdef
shard() { # shard <name> [VAR=value ...]
  : > "$FX/fps"
  mkdir -p "$S/state/triage-shards/$P"
  printf '%s\n%s\n' "$STAMP_FP" "$CG_NOW" > "$S/state/triage-shards/$P/BH-12.fp"
  printf '{"tickets":[{"id":"BH-12"}]}' > "$S/state/$P.gate.json"
  ( export HARNESS="$S" TSH_MODEL=m TSH_RUNNER=codex TSH_GH=0 TSH_GATE=queue-pending TRIAGE_REFUSED_PARK_AFTER=1
    for kv in "${@:2}"; do export "${kv?}"; done
    printf 'TICK SCOPE (triage shard)\n\nWhat moved for BH-12:\nqueue: BH-12\n' > "$S/prompt-$1.txt"
    bash "$S/bin/triage-shard.sh" "$P" BH-12 "$S/prompt-$1.txt" >/dev/null 2>&1 )
}
slog() { grep " shard BH-12 rc=" "$S/logs/$P.log" 2>/dev/null | tail -1; }
export CGT_DB="$T/s.db" CGT_CALLS="$T/s.calls"; : > "$CGT_CALLS"
printf 'BH-12 1 size=S kind=bug :: waiting on build project=%s\n' "$P" > "$S/logs/READY-QUEUE.log"
echo 0 > "$FX/rc"; echo 'DECISION: BH-12 :: launch :: ready' > "$FX/out"
shard s1
SFP=$(tail -1 "$FX/fps")
# BH-10763 (main): the board fp is sha256("<stamp>\nmodel=<model>\n")[:16];
# the shard runs with TSH_MODEL=m. The queue tag follows it.
SBASE=$(printf '%s\nmodel=%s\n' "$STAMP_FP" m | sha256sum | cut -c1-16)
[[ "$SFP" =~ ^BH-12:$SBASE:q[0-9a-f]{8}:h[0-9a-f]{8}$ ]] && ok || bad "S1: shard AGENT_CALL_FP shape: [$SFP]"
check "S1 rc 0 keeps today's line" "$(slog | grep -c 'rc=0 :: DECISION: BH-12 :: launch')" 1
# S2: a repeat refusal with BH-12's ready line.
echo 74 > "$FX/rc"; echo 'AGENT_CALL_REFUSED call-guard repeat triage-shard BH-12 paid=2/2' > "$FX/out"
printf '%s' "BH-12:${SFP#BH-12:}" > "$FX/cg-row-fp"
shard s2
case "$(slog)" in *"[$P] shard BH-12 rc=74 :: call-guard refused with work pending (AGENT_CALL_REFUSED call-guard repeat"*) ok ;;
  *) bad "S2: shard line: [$(slog)]" ;; esac
check "S2 1 row with key BH-12" "$(sql "SELECT count(*) AS n FROM cg_pending_refusals WHERE project=? AND key='BH-12'" "$P" | jq -r .n)" 1
check "S2 the row's fp is the call's" "$(sql "SELECT fp FROM cg_pending_refusals WHERE project=?" "$P" | jq -r .fp)" "$SFP"
check "S2 1 alert" "$(grep -c "\[call-guard\] $P: refused a paid call with 1 ready ticket(s) pending (BH-12)" "$S/logs/ALERTS.log" 2>/dev/null || true)" 1
grep -q 'not parked: no call-guard row' "$S/logs/$P.log" && bad "S2: the park must find the row for the ':' fp: $(grep triage-park "$S/logs/$P.log")" || ok
grep -q 'triage-park: BH-12 not parked: no triage_state row\|triage-park: BH-12 not parked: its triage_state row has no input_hash' "$S/logs/$P.log" && ok \
  || bad "S2: the park passed the fp check and the row lookup: $(grep triage-park "$S/logs/$P.log")"
# S3: a refusal with no ready line keeps today's text.
: > "$S/logs/READY-QUEUE.log"
shard s3
case "$(slog)" in *"rc=74 :: call-guard refused with work pending"*) bad "S3: no ready line, today's text: [$(slog)]" ;; *) ok ;; esac
check "S3 no new row" "$(nrows)" 1
# S4: the kill row at 0 is today's shard: the board fp alone, no q/h tag, and
# no refusal row with the ready line back.
printf 'BH-12 1 size=S kind=bug :: waiting on build project=%s\n' "$P" > "$S/logs/READY-QUEUE.log"
shard s4 CALL_GUARD_PENDING_FAIL=0
check "S4 kill row 0: the shard fp has no queue tag" "$(tail -1 "$FX/fps")" "BH-12:$SBASE"
check "S4 kill row 0: no new row" "$(nrows)" 1
case "$(slog)" in *"call-guard refused with work pending"*) bad "S4: kill row 0 keeps today's text: [$(slog)]" ;; *) ok ;; esac

# ── H1-H3 the pipeline-health detector ────────────────────────────────────
PH="$T/ph"; mkdir -p "$PH/logs"
ph() { ( H="$PH"; PROJECTS="$P"; alert() { printf '%s|%s\n' "$2" "$3" >> "$PH/fired"; }
         . "$DIR/bin/lib/ph-cg-pending.sh" ) 2>/dev/null; }
{ for i in 1 2 3 4 5; do echo "2026-11-28 0$i:00:00Z [$P] rc=0 :: tickets=1 [gate=queue-pending]"; done
  echo "2026-11-28 06:00:00Z [$P] shard BH-12 rc=74 :: call-guard refused with work pending (AGENT_CALL_REFUSED call-guard repeat) [gate=queue-pending]"; } > "$PH/logs/$P.log"
: > "$PH/fired"; ph
grep -q "^cgpending:$P|$P: the call-guard refused paid calls with ready work pending (1 of the last 6 ticks)" "$PH/fired" && ok || bad "H1: fired: [$(cat "$PH/fired")]"
for i in 1 2 3 4 5 6; do echo "2026-11-28 07:0$i:00Z [$P] rc=0 :: tickets=1"; done >> "$PH/logs/$P.log"
: > "$PH/fired"; ph
check "H2 the last 6 lines are rc=0: not fired" "$(grep -c . "$PH/fired")" 0
for i in 1 2 3 4 5 6; do echo "2026-11-28 08:0$i:00Z [$P] rc=skip :: call-guard repeat (no new input) — AGENT_CALL_REFUSED"; done >> "$PH/logs/$P.log"
: > "$PH/fired"; ph
check "H3 plain call-guard skips: not fired" "$(grep -c . "$PH/fired")" 0
# H4: the window, the fire minimum and the TTL are knobs (catalog/lanes.d/
# pipeline-health.knobs.d/PH_CGPENDING_*.json), the literals only fallbacks.
ph4() { ( H="$PH"; PROJECTS="$P"; alert() { printf '%s|%s|%s\n' "$1" "$2" "$3" >> "$PH/fired"; }
          for kv in "$@"; do export "${kv?}"; done
          . "$DIR/bin/lib/ph-cg-pending.sh" ) 2>/dev/null; }
phk() { jq -r '"\(.env) \(.default)"' "$DIR/catalog/lanes.d/pipeline-health.knobs.d/$1.json" 2>/dev/null; }
check "H4 knob PH_CGPENDING_WINDOW" "$(phk PH_CGPENDING_WINDOW)" "PH_CGPENDING_WINDOW 6"
check "H4 knob PH_CGPENDING_MIN" "$(phk PH_CGPENDING_MIN)" "PH_CGPENDING_MIN 1"
check "H4 knob PH_CGPENDING_TTL_S" "$(phk PH_CGPENDING_TTL_S)" "PH_CGPENDING_TTL_S 10800"
{ echo "2026-11-28 09:00:00Z [$P] rc=74 :: call-guard refused with work pending — x"
  echo "2026-11-28 09:01:00Z [$P] rc=74 :: call-guard refused with work pending — x"
  for i in 2 3 4 5 6 7; do echo "2026-11-28 09:0$i:00Z [$P] rc=0 :: tickets=1"; done; } >> "$PH/logs/$P.log"
: > "$PH/fired"; ph4
check "H4 defaults: 6-line window holds no refusal" "$(grep -c . "$PH/fired")" 0
: > "$PH/fired"; ph4 PH_CGPENDING_WINDOW=8 PH_CGPENDING_TTL_S=600
grep -q "^600|cgpending:$P|.*(2 of the last 8 ticks)" "$PH/fired" && ok || bad "H4: window 8, ttl 600: [$(cat "$PH/fired")]"
: > "$PH/fired"; ph4 PH_CGPENDING_WINDOW=8 PH_CGPENDING_MIN=3
check "H4 min 3: 2 refusals do not fire" "$(grep -c . "$PH/fired")" 0
: > "$PH/fired"; ph4 PH_CGPENDING_WINDOW=abc PH_CGPENDING_MIN=x PH_CGPENDING_TTL_S=-1
check "H4 bad values: the fallbacks (window 6, no fire)" "$(grep -c . "$PH/fired")" 0
grep -q '^RETRACT_NS=.*|cgpending"' "$DIR/bin/pipeline-health.sh" && ok || bad "H: cgpending in RETRACT_NS"
grep -q '^PH_PROJ_NS=.* cgpending"' "$DIR/bin/pipeline-health.sh" && ok || bad "H: cgpending in PH_PROJ_NS"

# ── V1 0 vendor calls ─────────────────────────────────────────────────────
check "V1 vendor calls" "$(cat "$T/vendor.calls" 2>/dev/null | grep -c . || true)" 0

echo "pass=$PASS fail=$FAIL"
[ "$FAIL" -eq 0 ]
