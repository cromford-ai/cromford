#!/bin/bash
# tests/unblock-per-project-limit.bh-11321-test.sh — BH-11321 (slice C1 of
# BH-11148, items 9, 10, 11): the cron path of bin/unblock.sh tick gives each
# project its own time limit.
#
# Every case runs the SHIPPED bin/unblock.sh tick on the cron path (no
# UNBLOCK_TIMED) over 3 fixture projects p1 p2 p3 in shadow. The collector of
# p2 sleeps past its limit when $FXT/slow exists. A PATH `timeout` shim logs
# its argv (TIMEOUT ...) and runs the real timeout. Limits: 2 s, grace 1 s.
#   P1  p1 and p3 write ` tick <p> mode=shadow collectors=1 ... deferred=0
#       wall=<n>s`; unblock.enabled is read once (stage 0, in the parent only).
#   P2  p2 sleeps: parent rc 0; 1 ` tick p2: stopped by the time limit after 2s
#       at collect`; 0 ` tick p2 mode=` lines; p1 and p3 tick; run < 10 s; no
#       `sleep <marker>` survives; 3 TIMEOUT lines, `TIMEOUT -k 1 2 `; 0 alerts.
#   P3  p1's child exits 1 and p3's lock is held: 0 stopped lines,
#       `tick p3: lock held`, p2 ticks with wall=.
#   P4  alert-after 3: runs 1, 2 send 0; run 3 sends 1 warn alert with id
#       unblock-time-limit-p2 and the text; run 4 sends a 2nd; no other id;
#       0 resolves. A broken streak (stop, done, stop, stop) sends 0.
#   P5  the first completed p2 tick after the streak sends 1 resolve; the next
#       sends 0 more; p1 sends 0 resolves.
#   P6  UNBLOCK_PROJECT_TIMEOUT_S=abc and 600: one warn line each, and
#       `TIMEOUT -k 10 540` x3; UNBLOCK_TIME_LIMIT_ALERT_AFTER=0: one warn line,
#       3 used; UNBLOCK_MAX_RECORDS=5: ONE warn line for 3 projects.
#   P7  UNBLOCK_TIMED=1 UNBLOCK_DISPATCHED=act and no --project: the in-process
#       path, 3 tick lines, 0 TIMEOUT lines.
#   P8  3 ` tick p2x: stopped ...` and 1 ` tick p20: stopped ...` lines before
#       one real p2 stop, alert-after 2: 0 alerts.
#   B   0 curl and 0 gh calls in every case.
#
# Mutations tried once by hand on a scratch copy of bin/unblock.sh, each one
# turns this suite red:
#   - one process under one limit (the old `exec timeout 540`): P2, P6
#   - no stopped line (drop the ubt_log in the rc 124|137 arm): P2, P4
#   - alert at streak 1 (compare -ge 1): P2, P4
#   - no resolve (drop the --resolve send): P5
#   - no knob check (use the env value raw): P6
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/unblock-per-project-limit.bh-11321-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null 2>&1 && command -v flock >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1 \
  || { echo "SKIP: jq, flock or timeout missing"; exit 0; }
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok   $1"; }
no() { FAIL=$((FAIL + 1)); echo "FAIL $1"; [ -n "${2:-}" ] && printf '     %s\n' "${2:0:2000}"; return 0; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1" "want '$3' got '$2'"; fi; }
cnt() { if [ -f "$2" ]; then grep -c -- "$1" "$2"; else echo 0; fi; }
cnte() { if [ -f "$2" ]; then grep -cE -- "$1" "$2"; else echo 0; fi; }

REAL_TIMEOUT=$(command -v timeout)
NOW=$(date -u -d '2026-12-02T12:00:00Z' +%s)
MARK="30.$$"
mkdir -p "$T/pathbin"
for s in curl gh; do printf '#!/bin/bash\necho "%s $*" >> "%s/vendor.log"\nexit 7\n' "$s" "$T" > "$T/pathbin/$s"; done
printf '#!/bin/bash\necho "TIMEOUT $*" >> "$FXT/timeout.log"\nexec %q "$@"\n' "$REAL_TIMEOUT" > "$T/pathbin/timeout"
chmod +x "$T/pathbin/"*
: > "$T/vendor.log"

# mkcase <name> — a scratch harness with 3 projects p1 p2 p3, all shadow.
N=0
mkcase() {
  local C="$T/$1" S
  N=$((N + 1))
  mkdir -p "$C/h/env" "$C/h/state" "$C/h/logs" "$C/h/locks" "$C/fx" "$C/col"
  for S in bin/unblock.sh bin/fleet-conf.sh bin/jobs-client.sh bin/lib/unblock/collect.sh bin/lib/unblock/scope.sh; do
    ( cd "$SRC" && scratch_install_closure "$S" "$C/h" ) >/dev/null || { echo "setup: closure $S" >&2; return 1; }
  done
  : > "$C/h/env/global.env"
  printf 'p1 example-org/p1 - - 3 hub 192.0.2.10\np2 example-org/p2 - - 3 hub 192.0.2.10\np3 example-org/p3 - - 3 hub 192.0.2.10\n' > "$C/h/fleet.conf"
  rm -f "$C/h/bin/lane-alert.sh"
  printf '#!/bin/bash\necho "ALERT $*" >> "$FXT/alerts.log"\nexit 0\n' > "$C/h/bin/lane-alert.sh"
  chmod +x "$C/h/bin/lane-alert.sh"
  cat > "$C/fx.sh" <<'SH'
setting_get() { echo "SETTING $1" >> "$FXT/settings.log"; case "$1" in unblock.enabled) printf 1; return 0 ;; esac; return 2; }
lane_gate_or_exit() { return 0; }
lane_env_apply() { return 0; }
lane_role_model() { printf 'model-fixture\n'; }
_jobs_req() { echo "JOBS $1 $2" >> "$FXT/jobs.log"; return 1; }
[ -n "${PROJECTS:-}" ] && [ "$PROJECTS" = "$(cat "$FXT/exit1" 2>/dev/null)" ] && exit 1
SH
  printf 'ub_collect_fixture() { if [ "$1" = p2 ] && [ -f "$FXT/slow" ]; then sleep "%s%s"; fi; return 0; }\n' "$MARK" "$N" > "$C/col/fixture.sh"
  jq -nc --argjson fa "$NOW" '{fetched_at: $fa, values: {"unblock.project.p1.mode": "shadow",
    "unblock.project.p2.mode": "shadow", "unblock.project.p3.mode": "shadow", "unblock.enabled": "1"}, seeded: {}}' \
    > "$C/h/state/settings-cache.json"
  printf '%s' "$C"
}
# tick <case> [ENV=VAL ...] — the cron path: no UNBLOCK_TIMED.
tick() {
  local C="$1"; shift
  local t0=$SECONDS
  RC=0
  ( env HARNESS="$C/h" FXT="$C/fx" UNBLOCK_FIXTURE="$C/fx.sh" FLEET_CONF="$C/h/fleet.conf" REGISTRY_SOURCE=file \
      UNBLOCK_COLLECTORS_DIR="$C/col" HARNESS_TEST_SANDBOX=1 LANE_GATE_DISABLE=1 LANE_GATE_NOW=$NOW LANE_GATE_CACHE_S=60 \
      JOBS_URL= HARNESS_SECRET= GH_TOKEN=tok-fixture-11321 PATH="$T/pathbin:$PATH" GH_ETAG=0 TMPDIR="$C" \
      UNBLOCK_PROJECT_TIMEOUT_S=2 UNBLOCK_PROJECT_KILL_GRACE_S=1 \
      UNBLOCK_NOW="$NOW" UB_NOW="$NOW" "$@" bash "$C/h/bin/unblock.sh" tick ) > "$C/tick.out" 2>&1 || RC=$?
  DUR=$((SECONDS - t0))
}
LOGF() { printf '%s/h/logs/unblock.log' "$1"; }
alerts() { cnt "$2" "$1/fx/alerts.log"; }
survivors() { pgrep -f "sleep $MARK" | wc -l; }

# ═════ P1: three projects, all quick ═════════════════════════════════════════
C=$(mkcase p1) || { echo "FAIL: setup"; exit 1; }
tick "$C"
check "P1 rc 0" "$RC" 0
for p in p1 p2 p3; do
  check "P1 $p tick line with wall=" "$(cnte " tick $p mode=shadow collectors=1 .* deferred=0 wall=[0-9]+s$" "$(LOGF "$C")")" 1
done
check "P1 unblock.enabled read once" "$(cnt 'SETTING unblock.enabled' "$C/fx/settings.log")" 1
check "P1 3 TIMEOUT lines (one per project)" "$(cnt '^TIMEOUT ' "$C/fx/timeout.log")" 3
check "P1 0 stopped lines" "$(cnt 'stopped by the time limit' "$(LOGF "$C")")" 0

# ═════ P2: p2 sleeps past its limit ══════════════════════════════════════════
C=$(mkcase p2) || exit 1
touch "$C/fx/slow"
tick "$C"
check "P2 parent rc 0" "$RC" 0
N2=$(cnt ' tick p2: stopped by the time limit after 2s at collect$' "$(LOGF "$C")")
[ "$N2" = 1 ] && ok "P2 1 stopped line at collect" || no "P2 1 stopped line at collect" "got $N2; log: $(cat "$(LOGF "$C")"); out: $(cat "$C/tick.out")"
check "P2 0 p2 tick lines" "$(cnt ' tick p2 mode=' "$(LOGF "$C")")" 0
check "P2 p1 ticks" "$(cnte ' tick p1 mode=shadow .* wall=[0-9]+s$' "$(LOGF "$C")")" 1
check "P2 p3 ticks" "$(cnte ' tick p3 mode=shadow .* wall=[0-9]+s$' "$(LOGF "$C")")" 1
[ "$DUR" -lt 10 ] && ok "P2 run < 10 s ($DUR s)" || no "P2 run < 10 s" "took $DUR s"
check "P2 no sleep survivor" "$(survivors)" 0
check "P2 3 TIMEOUT lines" "$(cnt '^TIMEOUT ' "$C/fx/timeout.log")" 3
check "P2 TIMEOUT -k 1 2" "$(cnt '^TIMEOUT -k 1 2 ' "$C/fx/timeout.log")" 3
check "P2 0 alerts after 1 stop" "$(alerts "$C" .)" 0

# ═════ P3: a child that exits 1 and a held lock are not stopped ticks ═══════════
C=$(mkcase p3) || exit 1
printf p1 > "$C/fx/exit1"
( flock -n 7 || exit 9; tick "$C"; printf '%s' "$RC" > "$C/rc" ) 7> "$C/h/locks/unblock-p3.lock"
check "P3 parent rc 0" "$(cat "$C/rc" 2>/dev/null)" 0
check "P3 0 stopped lines" "$(cnt 'stopped by the time limit' "$(LOGF "$C")")" 0
check "P3 p3 lock held" "$(cnt ' tick p3: lock held' "$(LOGF "$C")")" 1
check "P3 p2 ticks with wall=" "$(cnte ' tick p2 mode=shadow .* wall=[0-9]+s$' "$(LOGF "$C")")" 1
check "P3 p1 wrote no tick line" "$(cnt ' tick p1 mode=' "$(LOGF "$C")")" 0
check "P3 0 alerts, 0 resolves" "$(alerts "$C" .)" 0

# ═════ P4: the streak alert ═══════════════════════════════════════════════════
C=$(mkcase p4) || exit 1
touch "$C/fx/slow"
TXT='[unblock-time-limit] tick p2 stopped by the time limit 3 ticks in a row (limit 2s, last step collect)'
tick "$C" UNBLOCK_TIME_LIMIT_ALERT_AFTER=3; check "P4 run 1: 0 alerts" "$(alerts "$C" .)" 0
tick "$C" UNBLOCK_TIME_LIMIT_ALERT_AFTER=3; check "P4 run 2: 0 alerts" "$(alerts "$C" .)" 0
tick "$C" UNBLOCK_TIME_LIMIT_ALERT_AFTER=3; check "P4 run 3: 1 alert" "$(alerts "$C" .)" 1
check "P4 run 3: the alert argv" "$(cat "$C/fx/alerts.log")" "ALERT --severity warn --id unblock-time-limit-p2 unblock $TXT"
tick "$C" UNBLOCK_TIME_LIMIT_ALERT_AFTER=3; check "P4 run 4: 2 sends" "$(alerts "$C" 'id unblock-time-limit-p2 ')" 2
check "P4 no other id" "$(grep -v -c 'id unblock-time-limit-p2 ' "$C/fx/alerts.log")" 0
check "P4 0 resolves" "$(alerts "$C" '--resolve')" 0
check "P4 4 stopped lines" "$(cnt ' tick p2: stopped by the time limit' "$(LOGF "$C")")" 4
# a broken streak: stop, done, stop, stop
C=$(mkcase p4b) || exit 1
touch "$C/fx/slow"; tick "$C" UNBLOCK_TIME_LIMIT_ALERT_AFTER=3
rm -f "$C/fx/slow"; tick "$C" UNBLOCK_TIME_LIMIT_ALERT_AFTER=3
touch "$C/fx/slow"; tick "$C" UNBLOCK_TIME_LIMIT_ALERT_AFTER=3; tick "$C" UNBLOCK_TIME_LIMIT_ALERT_AFTER=3
check "P4 broken streak: 0 alerts" "$(alerts "$C" '--severity warn')" 0
check "P4 broken streak: 1 resolve (done after stop)" "$(alerts "$C" '--resolve')" 1

# ═════ P5: the resolve ════════════════════════════════════════════════════════
C=$(mkcase p5) || exit 1
touch "$C/fx/slow"
tick "$C" UNBLOCK_TIME_LIMIT_ALERT_AFTER=2; tick "$C" UNBLOCK_TIME_LIMIT_ALERT_AFTER=2
check "P5 streak alert sent" "$(alerts "$C" '--severity warn --id unblock-time-limit-p2 ')" 1
rm -f "$C/fx/slow"
tick "$C" UNBLOCK_TIME_LIMIT_ALERT_AFTER=2
check "P5 1 resolve after the streak" "$(alerts "$C" '--resolve --id unblock-time-limit-p2 unblock')" 1
tick "$C" UNBLOCK_TIME_LIMIT_ALERT_AFTER=2
check "P5 0 more resolves on the next done" "$(alerts "$C" '--resolve')" 1
check "P5 p1 0 resolves" "$(alerts "$C" 'unblock-time-limit-p1')" 0

# ═════ P6: knob validation ════════════════════════════════════════════════════
for v in abc 600; do
  C=$(mkcase "p6-$v") || exit 1
  tick "$C" UNBLOCK_PROJECT_TIMEOUT_S="$v" UNBLOCK_PROJECT_KILL_GRACE_S=
  check "P6 timeout=$v: one warn line" "$(cnt "warn: UNBLOCK_PROJECT_TIMEOUT_S='$v' is not 1..560; 540 used" "$(LOGF "$C")")" 1
  check "P6 timeout=$v: TIMEOUT -k 10 540 x3" "$(cnt '^TIMEOUT -k 10 540 ' "$C/fx/timeout.log")" 3
done
C=$(mkcase p6-alert) || exit 1
touch "$C/fx/slow"
tick "$C" UNBLOCK_TIME_LIMIT_ALERT_AFTER=0
check "P6 alert-after 0: one warn line" "$(cnt "warn: UNBLOCK_TIME_LIMIT_ALERT_AFTER='0' is not 1..100; 3 used" "$(LOGF "$C")")" 1
tick "$C" UNBLOCK_TIME_LIMIT_ALERT_AFTER=0
check "P6 alert-after 0 uses 3: 0 alerts after 2 stops" "$(alerts "$C" '--severity warn')" 0
tick "$C" UNBLOCK_TIME_LIMIT_ALERT_AFTER=0
check "P6 alert-after 0 uses 3: 1 alert after 3 stops" "$(alerts "$C" '--severity warn')" 1
C=$(mkcase p6-max) || exit 1
tick "$C" UNBLOCK_MAX_RECORDS=5
check "P6 UNBLOCK_MAX_RECORDS=5: ONE warn line for 3 projects" "$(cnt "warn: UNBLOCK_MAX_RECORDS='5'" "$(LOGF "$C")")" 1
check "P6 UNBLOCK_MAX_RECORDS=5: 3 tick lines" "$(cnt ' tick p[123] mode=' "$(LOGF "$C")")" 3

# ═════ P7: UNBLOCK_TIMED=1 with UNBLOCK_DISPATCHED and no --project ═════════════
C=$(mkcase p7) || exit 1
tick "$C" UNBLOCK_TIMED=1 UNBLOCK_DISPATCHED=act
check "P7 rc 0" "$RC" 0
check "P7 in-process: 3 tick lines" "$(cnte ' tick p[123] mode=shadow .* wall=[0-9]+s$' "$(LOGF "$C")")" 3
check "P7 in-process: 0 TIMEOUT lines" "$(cnt '^TIMEOUT ' "$C/fx/timeout.log")" 0

# ═════ P8: another project's stopped lines are not p2's streak ═══════════════════
C=$(mkcase p8) || exit 1
for i in 1 2 3; do printf '2026-12-02T11:0%s:00Z tick p2x: stopped by the time limit after 2s at collect\n' "$i" >> "$(LOGF "$C")"; done
printf '2026-12-02T11:04:00Z tick p20: stopped by the time limit after 2s at collect\n' >> "$(LOGF "$C")"
touch "$C/fx/slow"
tick "$C" UNBLOCK_TIME_LIMIT_ALERT_AFTER=2
check "P8 1 real p2 stop" "$(cnt ' tick p2: stopped' "$(LOGF "$C")")" 1
check "P8 0 alerts" "$(alerts "$C" .)" 0

# ═════ B: no vendor call ═════════════════════════════════════════════════════
check "B 0 curl and 0 gh calls" "$(grep -c . "$T/vendor.log")" 0
check "B no sleep survivor at the end" "$(survivors)" 0

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
