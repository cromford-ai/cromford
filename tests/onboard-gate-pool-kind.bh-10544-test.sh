#!/bin/bash
# tests/onboard-gate-pool-kind.bh-10544-test.sh — BH-10544 (BH-9442 item 4):
# the `onboard_gate` Fly pool job kind. An OG-<yyyymmddhhmmss> row runs the
# builder gate on a pool machine and is never a ticket build.
#
#   P1  the hub's own meta (bin/onboard-canary.sh bg_meta) through
#       queue_row_job_file: job.json carries onboard_gate {kind, slug}
#   P2  refusals both ways: onboard_gate meta on a ticket key, an OG key with
#       no / other meta, a bad slug, a bad key: rc 3, row closed failed, one
#       alert, no file
#   P3  pool_vm_kind_for_key OG- = onboard_gate, class compute
#   P4  fly/builder-runner.sh _run_job sends an onboard_gate job to
#       run_onboard_gate_job (ogj_run) and never to the build path; warm-up
#       failure and a missing lib are OGATE_BOX_FAILED
#   P5  bin/fly-pool.sh's reap: an OGATE word on an OG key closes the row done
#       with line 1; a CPV word on an OG key and an OGATE word on a ticket key
#       are FAILED with one alert line and never read as a build
#   P6  a stand-down (BUILD_DEFERRED) closes an OG row FAILED, no requeue
#   P7  a dead OG machine closes the row FAILED, no requeue, no queue file
#   P8  the ticket-only libs answer an OG key the way they answer a CP key
#   P9  dm_job_admit admits an onboard_gate job in hotfix-only mode
#   P10 hotfix_first puts an OG file with the short lane rows, ahead of builds;
#       pool_spawn_decision passes it with no ticket gate
#   P11 OGATE_ is a RESULT word (bin/result-prefix-ok.sh)
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/onboard-gate-pool-kind.bh-10544-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
for c in git jq flock; do command -v "$c" >/dev/null 2>&1 || { echo "SKIP: $c missing"; exit 0; }; done
SLUG=o/gate-fixture
OKEY=OG-20261128040000
SHA40=$(printf 'd%.0s' $(seq 1 40))

# ── P1: the hub's meta becomes the job member ─────────────────────────────────
mkdir -p "$T/oc/bin/lib" "$T/oc/logs"
cp "$DIR/bin/onboard-canary.sh" "$T/oc/bin/"
OMETA=$( ONBOARD_CANARY_LIB_ONLY=1 HARNESS="$T/oc" ONBOARD_CANARY_NOW=1800000000 ONBOARD_CANARY_JOBS_CLIENT=/bin/false
         . "$T/oc/bin/onboard-canary.sh" >/dev/null 2>&1; bg_meta "$SLUG" 1800000000 )
[ "$(jq -r '.kind' <<<"$OMETA" 2>/dev/null)" = onboard_gate ] && ok || bad "P1 bg_meta prints the onboard_gate meta: '$OMETA'"
qrj() { # qrj <dest> <key> <ticket> <meta> -> rc of queue_row_job_file
  ( mkdir -p "$T/hq/bin"
    printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s"\n' "$T/qrj-alerts" > "$T/hq/bin/alert-line.sh"; chmod +x "$T/hq/bin/alert-line.sh"
    queue_done() { printf '%s\n' "$*" >> "$T/qdone"; }
    # shellcheck source=bin/lib/queue-row-job.sh
    . "$DIR/bin/lib/queue-row-job.sh"
    HARNESS="$T/hq" queue_row_job_file tproj "$1" "$2" "$3" 0 "$4" >/dev/null )
}
mkdir -p "$T/m"
qrj "$T/m/job.json" "$OKEY" "$OKEY" "$OMETA"; rc=$?
[ "$rc" = 0 ] && [ "$(jq -r '.onboard_gate.kind' "$T/m/job.json" 2>/dev/null)" = onboard_gate ] \
  && [ "$(jq -r '.onboard_gate.slug' "$T/m/job.json")" = "$SLUG" ] && [ "$(jq -r '.key' "$T/m/job.json")" = "$OKEY" ] && ok \
  || bad "P1 THE POINT: the row becomes an onboard_gate job: rc=$rc $(cat "$T/m/job.json" 2>/dev/null)"
qrj - "$OKEY" "$OKEY" "$OMETA"; rc=$?
[ "$rc" = 0 ] && ok || bad "P1 validate-only admits the row: rc=$rc"

# ── P2: refusals ──────────────────────────────────────────────────────────────
: > "$T/qdone"; : > "$T/qrj-alerts"
qrj "$T/m/b1.json" TK-21 21 "$OMETA"; rc=$?
[ "$rc" = 3 ] && [ ! -e "$T/m/b1.json" ] && grep -q "^tproj TK-21 failed onboard gate meta rejected (key)" "$T/qdone" && ok \
  || bad "P2 onboard_gate meta on a ticket key is refused: rc=$rc $(cat "$T/qdone")"
qrj "$T/m/b2.json" "$OKEY" "$OKEY" '{"hotfix":true}'; rc=$?
[ "$rc" = 3 ] && [ ! -e "$T/m/b2.json" ] && grep -q "^tproj $OKEY failed onboard gate meta rejected (kind)" "$T/qdone" && ok \
  || bad "P2 an OG key with no onboard_gate meta is refused (never a build): rc=$rc $(cat "$T/qdone")"
qrj "$T/m/b3.json" "$OKEY" "$OKEY" ''; rc=$?
[ "$rc" = 3 ] && [ ! -e "$T/m/b3.json" ] && ok || bad "P2 an OG key with no meta at all is refused: rc=$rc"
qrj "$T/m/b4.json" "$OKEY" "$OKEY" '{"kind":"rebase","slug":"o/r","pr":1,"branch":"b","base":"main","head":"abc"}'; rc=$?
[ "$rc" = 3 ] && [ ! -e "$T/m/b4.json" ] && ok || bad "P2 an OG key with rebase meta is refused: rc=$rc"
qrj "$T/m/b5.json" "$OKEY" "$OKEY" "$(jq -c '.slug = "x;rm -rf /"' <<<"$OMETA")"; rc=$?
[ "$rc" = 3 ] && grep -q "onboard gate meta rejected (slug)" "$T/qdone" && ok || bad "P2 a bad slug is refused: rc=$rc"
qrj "$T/m/b6.json" OG-1 OG-1 "$OMETA"; rc=$?
[ "$rc" = 3 ] && grep -q "OG-1 failed onboard gate meta rejected (key)" "$T/qdone" && ok || bad "P2 a key that is not OG-<14 digits> is refused: rc=$rc"
[ "$(wc -l < "$T/qrj-alerts")" = 6 ] && ok || bad "P2 one alert line per refusal: $(wc -l < "$T/qrj-alerts")"

# ── P3: vm kind ───────────────────────────────────────────────────────────────
P3=$( unset VM_CLASS; . "$DIR/bin/lib/pool-vm-size.sh" 2>/dev/null; k=$(pool_vm_kind_for_key "$OKEY"); printf '%s %s' "$k" "$(pool_vm_class_for "$k")" )
[ "$P3" = "onboard_gate compute" ] && ok || bad "P3 OG- is kind onboard_gate, class compute: '$P3'"

# ── P4: builder-runner ────────────────────────────────────────────────────────
HR="$T/hr"; mkdir -p "$HR/bin/lib"
cat > "$HR/bin/lib/onboard-gate-job.sh" <<EOF
ogj_run() { printf 'ogj_run %s %s %s\n' "\$1" "\$2" "\$3" >> "\$SINK"; printf 'OGATE_DONE %s install=ok typecheck=ok db=off unit=ok\n' "$SHA40" > "\$4"; return 0; }
EOF
awk '/^_run_job\(\) \{/,/^\}/; /^run_onboard_gate_job\(\) \{/,/^\}/; /^onboard_gate_setup_result\(\) \{/,/^\}/' \
  "$DIR/fly/builder-runner.sh" > "$T/runner-fns.sh"
mrun() { # mrun <case> [warm_up rc] — the runner on $T/m/job.json
  local d="$T/$1"; mkdir -p "$d"
  ( JOB="$T/m/job.json" RESULT_FILE="$d/RESULT" HARNESS="$HR" PROJECT=tproj REPO="$T/warm" SINK="$d/sink" WRC="${2:-0}"
    export SINK
    log() { printf 'log %s\n' "$*" >> "$SINK"; }; beat() { printf 'beat %s\n' "$*" >> "$SINK"; }
    load_env() { :; }; model_routes_warm() { :; }; start_heartbeat() { :; }; stop_heartbeat() { :; }
    warm_up() { printf 'warm_up\n' >> "$SINK"; return "$WRC"; }
    run_rebase_job() { printf 'run_rebase_job\n' >> "$SINK"; return 0; }
    run_rereview_job() { printf 'run_rereview_job\n' >> "$SINK"; return 0; }
    run_console_preview_job() { printf 'run_console_preview_job\n' >> "$SINK"; return 0; }
    run_fixround_job() { printf 'run_fixround_job\n' >> "$SINK"; return 0; }
    run_leadreview_job() { printf 'run_leadreview_job\n' >> "$SINK"; return 0; }
    slot_preflight() { printf 'build path\n' >> "$SINK"; return 1; }
    # shellcheck source=/dev/null
    . "$T/runner-fns.sh"
    _run_job; echo "rc=$?" >> "$SINK" )
}
mrun p4
[ "$(head -1 "$T/p4/RESULT" 2>/dev/null)" = "OGATE_DONE $SHA40 install=ok typecheck=ok db=off unit=ok" ] && ok \
  || bad "P4 THE POINT: the machine runs ogj_run: $(cat "$T/p4/RESULT" 2>/dev/null) $(cat "$T/p4/sink" 2>/dev/null)"
grep -q "^ogj_run $T/warm tproj $T/m/job.json" "$T/p4/sink" && ok || bad "P4 ogj_run gets the warm clone, the project and the job: $(cat "$T/p4/sink")"
grep -q 'build path\|run_rebase_job\|run_rereview_job\|run_console_preview_job\|run_fixround_job\|run_leadreview_job' "$T/p4/sink" \
  && bad "P4 an onboard_gate job never reaches another path: $(cat "$T/p4/sink")" || ok
grep -q 'beat .*onboard_gate_done' "$T/p4/sink" && ok || bad "P4 one beat with stage onboard_gate_done: $(cat "$T/p4/sink")"
mrun p4b 1
case "$(head -1 "$T/p4b/RESULT" 2>/dev/null)" in "OGATE_BOX_FAILED warm-up "*) ok ;; *) bad "P4 a warm-up failure is OGATE_BOX_FAILED warm-up: $(cat "$T/p4b/RESULT" 2>/dev/null)" ;; esac
grep -q '^ogj_run' "$T/p4b/sink" && bad "P4 nothing runs after a failed warm-up" || ok
rm -f "$HR/bin/lib/onboard-gate-job.sh"; mrun p4c
case "$(head -1 "$T/p4c/RESULT" 2>/dev/null)" in "OGATE_BOX_FAILED no-lib "*) ok ;; *) bad "P4 no lib is OGATE_BOX_FAILED no-lib: $(cat "$T/p4c/RESULT" 2>/dev/null)" ;; esac
grep -q 'build path' "$T/p4c/sink" && bad "P4 no lib never falls through to a build" || ok
awk '/^pool_record_write\(\) \{/,/^\}/' "$DIR/fly/builder-runner.sh" | grep -q 'RB-\*|CP-\*|OG-\*\|OG-\*' && ok || bad "P4 pool_record_write posts no build record for an OG row"

# ── P11: OGATE_ is a RESULT word ──────────────────────────────────────────────
bash "$DIR/bin/result-prefix-ok.sh" "OGATE_DONE $SHA40 install=ok" && bash "$DIR/bin/result-prefix-ok.sh" "OGATE_BOX_FAILED clone x" && ok \
  || bad "P11 OGATE_DONE and OGATE_BOX_FAILED are RESULT words (else the reap reads a finished gate as a mexec miss)"
bash "$DIR/bin/result-prefix-ok.sh" "OGATEX_DONE" && bad "P11 OGATEX_ is not a RESULT word" || ok

# ── P8: the ticket-only libs ──────────────────────────────────────────────────
( . "$DIR/bin/lib/pool-lifecycle.sh" >/dev/null 2>&1; _plc_ticket_key "$OKEY" ) && bad "P8 _plc_ticket_key: an OG key is no ticket" || ok
P8=$( . "$DIR/bin/lib/pool-orphan-rows.sh"; pool_orphan_row_verdict claimed fly pool-x pool-x "$OKEY" 9999 60 0 0 0 "" )
[ "$P8" = "$(printf 'keep\tonboard-gate')" ] && ok || bad "P8 pool-orphan-rows keeps an OG row: '$P8'"
( . "$DIR/bin/lib/docker-pool-host.sh" >/dev/null 2>&1; dph_key_ok "$OKEY" ) && bad "P8 the docker pool refuses OG-*" || ok
P8=$( . "$DIR/bin/lib/pool-stall.sh"; pool_inflight_hold_due 21 "$OKEY" ok 1 "a|1" "b|1" 0 4 )
[ "$P8" = "$(printf 'skip\tonboard-gate')" ] && ok || bad "P8 pool-stall skips an OG row: '$P8'"
P8=$( SINK="$T/p8sink"; export SINK; : > "$SINK"; P=tproj; HARNESS="$T"
  . "$DIR/bin/lib/pool-ticket-lock.sh" 2>/dev/null
  tl_acquire() { printf 'tl_acquire\n' >> "$SINK"; return 1; }
  pool_ticket_lock_gate "$OKEY"; echo "lock=$?"
  . "$DIR/bin/lib/pool-actor-gate.sh" 2>/dev/null
  ta_gate() { printf 'ta_gate\n' >> "$SINK"; return 1; }
  pool_actor_gate /dev/null "$OKEY" "$OKEY"; echo "actor=$?"
  . "$DIR/bin/lib/plan-blocked-stop.sh" 2>/dev/null
  pool_phase_get() { printf 'pool_phase_get\n' >> "$SINK"; printf 'plan_blocked\t1\n'; return 0; }
  HARNESS="$T" pbs_stop_check tproj "$OKEY" "$OKEY"; echo "pbs=$?"
  . "$DIR/bin/lib/ticket-ownership.sh" 2>/dev/null
  to_issue_repo() { printf 'to_issue_repo\n' >> "$SINK"; echo o/r; }
  to_hold_verdict() { printf 'to_hold_verdict\n' >> "$SINK"; return 0; }
  to_build_hold tproj "$OKEY" "$OKEY" >/dev/null; echo "hold=$?"
  . "$DIR/bin/blocked-resolver.d/bh-9943-phase-uneject.sh" 2>/dev/null
  _jobs_req() { printf '_jobs_req\n' >> "$SINK"; return 1; }
  br_phase_uneject tproj "$OKEY" x; echo "uneject=$?" )
[ "$(printf '%s' "$P8" | tr '\n' ' ')" = "lock=0 actor=0 pbs=0 hold=1 uneject=0" ] && ok || bad "P8 lock/actor/plan-blocked/hold/uneject answer the lane-row answer: $P8"
[ ! -s "$T/p8sink" ] && ok || bad "P8 no ticket read is made for an OG key: $(tr '\n' ' ' < "$T/p8sink")"
P8=$( . "$DIR/bin/lib/pool-decide.sh" 2>/dev/null; type pdc_start >/dev/null 2>&1 && declare -f pdc_start pdc_prime )
grep -q 'OG-\*' <<<"$P8" && ok || bad "P8 pool-decide counts an OG row as a lane row (pdc_prime, pdc_start)"

# ── P9: dispatch mode ─────────────────────────────────────────────────────────
P9=$( . "$DIR/bin/lib/dispatch-mode.sh" 2>/dev/null; DM_MODE=hotfix-only; DM_ALLOW=""
      dm_job_admit "$T/m/job.json"; echo "og=$?"
      jq -c 'del(.onboard_gate)' "$T/m/job.json" > "$T/m/plain.json"; dm_job_admit "$T/m/plain.json"; echo "plain=$?" )
[ "$(printf '%s' "$P9" | tr '\n' ' ')" = "og=0 plain=1" ] && ok || bad "P9 hotfix-only admits an onboard_gate job and holds a plain one: $P9"

# ── P10: hotfix_first and the spawn decision ──────────────────────────────────
mkdir -p "$T/p10"; for k in TK-1 "$OKEY" TK-2; do echo '{}' > "$T/p10/$k.json"; done
awk '/^hotfix_first\(\) \{/,/^\}/' "$DIR/bin/fly-pool.sh" > "$T/hf.sh"
P10=$( HOTFIX_ON=0; job_is_hot() { return 1; }; job_is_now() { return 1; }
       . "$T/hf.sh"; hotfix_first "$T/p10/TK-1.json" "$T/p10/$OKEY.json" "$T/p10/TK-2.json" | xargs -n1 basename | tr '\n' ' ' )
[ "$P10" = "$OKEY.json TK-1.json TK-2.json " ] && ok || bad "P10 the OG row goes with the short lane rows, ahead of builds: '$P10'"
awk '/^pool_spawn_decision\(\) \{/,/^\}/' "$DIR/bin/fly-pool.sh" > "$T/psd.sh"
P10=$( SINK="$T/p10sink"; export SINK; HARNESS="$T"
  say() { printf '%s\n' "$*"; }
  for f in pool_tick_budget_spent psr_marker_has psr_marker_put psr_marker_clear hold_check pool_hold_check pool_spawn_cap_check; do
    eval "$f() { printf '%s\n' $f >> \"\$SINK\"; return 1; }"
  done
  _POOL_ROWS_DECIDED=1
  # shellcheck source=/dev/null
  . "$T/psd.sh"
  pool_spawn_decision "$T/m/job.json" "$OKEY" "$OKEY"; echo "rc=$?" )
case "$P10" in *"onboard gate row"*"rc=0"*) ok ;; *) bad "P10 an OG row passes with the lane-row line: $P10" ;; esac
[ -s "$T/p10sink" ] && bad "P10 no ticket gate is asked of an OG row: $(tr '\n' ' ' < "$T/p10sink")" || ok

# ════════════════════════════════════════════════════════════════════════════
# P5-P7  bin/fly-pool.sh: the reap, BUILD_DEFERRED and death arms on an OG row
# ════════════════════════════════════════════════════════════════════════════
H="$T/p"
mkdir -p "$H/bin/lib" "$H/logs" "$H/flags" "$H/locks" "$H/env" "$H/builds" "$H/state/fly" \
         "$H/state/fly-pool/tproj" "$H/state/remote-results/tproj" "$H/state/build-queue/tproj" "$T/pbin" "$T/relay"
cat > "$H/bin/jobs-client.sh" <<EOF
queue_done() { printf 'done %s\n' "\$*" >> "$T/psink"; return 0; }
queue_put() { printf 'put %s\n' "\$*" >> "$T/psink"; echo queued; return 0; }
queue_status() { echo claimed; return 0; }
_jobs_req() { printf 'req %s\n' "\$*" >> "$T/psink"; cat "$T/prow.json" 2>/dev/null; }
EOF
cp "$DIR/bin/result-prefix-ok.sh" "$DIR/bin/fleet-conf.sh" "$H/bin/"
scratch_install_closure bin/fly-pool.sh "$H" >/dev/null || { echo "closure install of bin/fly-pool.sh failed"; exit 1; }
scratch_install_closure bin/alert-line.sh "$H" >/dev/null || { echo "closure install of bin/alert-line.sh failed"; exit 1; }
printf 'HARNESS_SECRET=fixture-secret\n' > "$H/env/global.env"
printf 'FLY_API_TOKEN_TPROJ=tok-fixture-1\n' > "$H/env/fly.env"
printf 'tproj %s - - 0 local\n' "$SLUG" > "$H/fleet.conf"
printf '3\n' > "$H/flags/fly-pool-tproj"; printf 'pool-tproj\n' > "$H/flags/fly-pool-app-tproj"
printf '{"app":"pool-tproj"}\n' > "$H/state/fly/tproj.json"
printf '#!/bin/bash\nprintf "%%s\\n" "$1" >> "%s/pbeat"\nexit 0\n' "$T" > "$H/bin/beat.sh"
printf '#!/bin/bash\nshift; exec "$@"\n' > "$T/pbin/timeout"
printf '#!/bin/bash\nexit 0\n' > "$T/pbin/flock"; printf '#!/bin/bash\nexit 0\n' > "$T/pbin/sleep"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/pgh"\nexit 1\n' "$T" > "$T/pbin/gh"
cat > "$T/pbin/fly" <<FLY
#!/bin/bash
echo "\$*" >> "$T/pfly"
case "\$*" in
  *"machine status"*) echo "State: \$(cat "$T/pmstate" 2>/dev/null || echo started)"; exit 0 ;;
  *"ssh console"*"head"*"RESULT"*) head -1 "$T/relay/RESULT" 2>/dev/null; exit 0 ;;
  *"ssh console"*"base64"*"RESULT"*) [ -s "$T/relay/RESULT" ] && base64 -w0 "$T/relay/RESULT"; exit 0 ;;
  *"ssh console"*) exit 0 ;;
  *"machines list"*) echo '[]' ;;
esac
exit 0
FLY
chmod +x "$H/bin/beat.sh" "$H/bin/result-prefix-ok.sh" "$T/pbin"/*
jq -nc --arg m "$OMETA" --arg k "$OKEY" \
  '{queue:[{project:"tproj",ticket_key:$k,ticket_id:$k,status:"claimed",target:"fly",attempt:0,meta:$m}]}' > "$T/prow.json"
preap() { # preap <key> <result-file-or-empty> [machine-state]
  local p
  for p in "$H/builds"/* "$H/state/build-queue/tproj"/* "$H/logs/ALERTS.log" \
           "$T/psink" "$T/pbeat" "$T/pgh" "$T/pfly" "$T/relay/RESULT" "$T/pmstate"; do
    [ -e "$p" ] && scratch_rm "$p"
  done
  [ -n "$2" ] && cp "$2" "$T/relay/RESULT"
  [ -n "${3:-}" ] && printf '%s\n' "$3" > "$T/pmstate"
  : > "$H/logs/fly-pool.log"
  jq -nc --arg k "$1" '{machine:"m1",key:$k,ticket_id:$k,attempt:0}' > "$H/state/fly-pool/tproj/m1.json"
  ( export PATH="$T/pbin:$PATH" HARNESS="$H" FLEET_CONF="$H/fleet.conf" FLY_API_TOKEN_TPROJ=tok-fixture-1 \
           FLY_BIN_DIR="$T/pbin" POOL_SPAWN=0 GH_TOKEN="" POOL_PR_VERIFY_SLEEP=0
    bash "$DIR/bin/fly-pool.sh" tproj >/dev/null 2>&1 )
  PLOCAL=$(ls -d "$H/builds/pool-tproj-$1-"* 2>/dev/null | head -1)
}
OGL="OGATE_DONE $SHA40 install=ok typecheck=fail:2 db=could-not-run:pg-setup unit=could-not-run:no-db"
printf '%s\nSTEP install ok\n' "$OGL" > "$T/r1"
preap "$OKEY" "$T/r1"
grep -qF "done tproj $OKEY done $OGL" "$T/psink" 2>/dev/null && ok || bad "P5 THE POINT: the row is closed done with RESULT line 1: $(cat "$T/psink" 2>/dev/null) $(tail -5 "$H/logs/fly-pool.log")"
[ -f "$PLOCAL/COMMENTED" ] && ok || bad "P5 the dir owes no board close-out (COMMENTED)"
grep -E 'pulls|issues|comments' "$T/pgh" 2>/dev/null && bad "P5 no PR read and no board comment for an OG row: $(cat "$T/pgh")" || ok
ls "$H/state/remote-results/tproj/"* >/dev/null 2>&1 && bad "P5 an OGATE RESULT is never a remote result" || ok
grep -q "reaped onboard gate $OKEY" "$H/logs/fly-pool.log" && ok || bad "P5 the reap line is logged: $(tail -5 "$H/logs/fly-pool.log")"
printf 'CPV_DEPLOYED %s\n' "$SHA40" > "$T/r1b"
preap "$OKEY" "$T/r1b"
grep -q "^done tproj $OKEY failed" "$T/psink" 2>/dev/null && grep -q "$OKEY" "$H/logs/ALERTS.log" 2>/dev/null && ok \
  || bad "P5 a CPV word on an OG key fails the row with one alert: $(cat "$T/psink" 2>/dev/null)"
printf 'PR_CREATED https://github.com/o/gate-fixture/pull/55\n' > "$T/r1c"
preap "$OKEY" "$T/r1c"
grep -q "^done tproj $OKEY failed" "$T/psink" 2>/dev/null && ok || bad "P5 a build word on an OG key fails the row: $(cat "$T/psink" 2>/dev/null)"
ls "$H/state/remote-results/tproj/"* >/dev/null 2>&1 && bad "P5 a build word on an OG key is never read as a build" || ok
jq -nc --arg k TP-21 '{queue:[{project:"tproj",ticket_key:$k,ticket_id:"21",status:"claimed",target:"fly",attempt:0,meta:""}]}' > "$T/prow.json"
preap TP-21 "$T/r1"
grep -q "^done tproj TP-21 failed" "$T/psink" 2>/dev/null && grep -q 'TP-21' "$H/logs/ALERTS.log" 2>/dev/null && ok \
  || bad "P5 an OGATE word on a ticket key fails the row with one alert: $(cat "$T/psink" 2>/dev/null) $(tail -3 "$H/logs/fly-pool.log")"
ls "$H/state/remote-results/tproj/"* >/dev/null 2>&1 && bad "P5 an OGATE word on a ticket key is never read as a build" || ok
jq -nc --arg m "$OMETA" --arg k "$OKEY" \
  '{queue:[{project:"tproj",ticket_key:$k,ticket_id:$k,status:"claimed",target:"fly",attempt:0,meta:$m}]}' > "$T/prow.json"

printf 'BUILD_DEFERRED warm-up failed\n' > "$T/r3"
preap "$OKEY" "$T/r3"
grep -q "^done tproj $OKEY failed" "$T/psink" 2>/dev/null && ok || bad "P6 a stand-down fails the row: $(cat "$T/psink" 2>/dev/null)"
grep -q "^put tproj $OKEY" "$T/psink" 2>/dev/null && bad "P6 THE POINT: a deferred OG row is never requeued (it would lose the onboard_gate object)" || ok
[ -f "$PLOCAL/COMMENTED" ] && ok || bad "P6 COMMENTED is stamped"

preap "$OKEY" "" stopped
grep -q "^done tproj $OKEY failed" "$T/psink" 2>/dev/null && ok || bad "P7 a dead OG machine fails the row: $(cat "$T/psink" 2>/dev/null)"
grep -qE "^done tproj $OKEY failed .*(died|deferred) [0-9]+ times" "$T/psink" 2>/dev/null && bad "P7 the reason is no blocked-resolver trigger" || ok
grep -q "^put tproj $OKEY" "$T/psink" 2>/dev/null && bad "P7 THE POINT: a dead OG row is never requeued (it would be a build)" || ok
ls "$H/state/build-queue/tproj/"* >/dev/null 2>&1 && bad "P7 no queue file and no .failed.json: $(ls "$H/state/build-queue/tproj")" || ok

echo "onboard-gate-pool-kind.bh-10544-test: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
