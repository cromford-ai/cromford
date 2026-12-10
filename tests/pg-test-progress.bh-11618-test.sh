#!/bin/bash
# tests/pg-test-progress.bh-11618-test.sh — BH-11618: the throwaway Postgres
# setup and each file of a one-file-at-a-time run follow the progress rule
# (BH-11582). No fixed `timeout 300`, no total budget: a stop only after the
# stall window with no progress (bin/lib/suite-progress.sh, sgp_run).
#
#   P1  a silent `npm run <s>` setup is stopped: rc 4, the HARNESS_PG_SETUP
#       (rc=124) and HARNESS_FAULT lines, one HARNESS_PG_STALL: setup: line
#   P2  a setup that writes the side file each half second for 5 s is not
#       stopped (rc 0): no total limit
#   P3  a silent `prisma db push` setup is stopped: rc 0 (its rc is evidence),
#       `HARNESS_PG_SETUP: prisma db push (rc=124)` and a stall line
#   P4  `timeout` is never called by pgt_setup or pgt_run_files
#   P5  a clock jump of 1100 s after file 1 with POOL_TEST_PG_SERIAL_BUDGET_S=60
#       set: every file runs, rc 0, no `budget spent`
#   P6  file 2 of 3 is silent: rc 125, `HARNESS_PG_FILE: tests/b.test.ts (rc=124)`,
#       file 3 still runs, PGT_RUN_WHY names the stall, PGT_DIR empty
#   P7  the P6 out file has no line that starts `HARNESS_STALL:`
#   P8  file 2 exits 1 fast: rc 1 (red stays red)
#   P9  no suite-progress.sh next to pg-test.sh: no limit, a 3 s silent setup is
#       rc 0, no stall line
#   P10 a file that prints `PASS <file> (1 s)` lines for 4 s is not stopped
#
# The windows come from env HARNESS_SGP_ROWS (no setting_get here): a 2 s stall
# window, CPU work not counted. initdb/pg_ctl/postgres, setpriv, npm, npx, df,
# date and timeout are stubs under $T. No network, nothing written outside $T.
# No case asserts on elapsed time.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/pg-test-progress.bh-11618-test.sh  (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/wait-for.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
unset DATABASE_URL DIRECT_URL POSTGRES_URL PGPASSWORD SUPABASE_DB_URL POOL_TEST_POSTGRES POOL_TEST_SETUP_CMD \
  POOL_TEST_POSTGRES_MAJOR POOL_TEST_POSTGRES_MIN_FREE_MB POOL_TEST_POSTGRES_SERIAL POOL_TEST_PG_RERUN_MAX_FILES \
  POOL_TEST_PG_SERIAL_BUDGET_S PGT_BIN_DIR PGT_ROOTS HARNESS_SGP_LIB
NOW=1760140800
export HARNESS_SGP_ROWS='suite_stall_s=2 suite_stall_cpu_s=0 suite_stall_cpu_only_s=0'

mkdir -p "$T/h/state" "$T/h2/state" "$T/fakebin" "$T/pgbin" "$T/tmp" "$T/shm" "$T/mode"
scratch_install_closure bin/lib/pg-test.sh "$T/h" > /dev/null || bad "cannot install bin/lib/pg-test.sh into the scratch harness"
scratch_install_closure bin/lib/pg-test.sh "$T/h2" > /dev/null || bad "cannot install bin/lib/pg-test.sh into the second scratch harness"
[ -r "$T/h/bin/lib/suite-progress.sh" ] && ok || bad "the closure of bin/lib/pg-test.sh does not bring bin/lib/suite-progress.sh"
# P9's harness: the same closure with no progress lib.
rm -f "$T/h2/bin/lib/suite-progress.sh"
for h in h h2; do printf '{"fetched_at":%s,"values":{},"seeded":{}}\n' "$NOW" > "$T/$h/state/settings-cache.json"; done

# Stubs (as in tests/pool-test-postgres-serial.bh-8499-test.sh).
cat > "$T/pgbin/initdb" <<EOF
#!/bin/bash
d=""; while [ \$# -gt 0 ]; do [ "\$1" = -D ] && { d="\$2"; shift; }; shift; done
mkdir -p "\$d"
EOF
cat > "$T/pgbin/pg_ctl" <<EOF
#!/bin/bash
d=""; verb=""; while [ \$# -gt 0 ]; do case "\$1" in -D) d="\$2"; shift ;; start|stop) verb="\$1" ;; esac; shift; done
case "\$verb" in start) echo 1 > "\$d/postmaster.pid" ;; stop) rm -f "\$d/postmaster.pid" ;; esac
EOF
printf '#!/bin/bash\necho "postgres (PostgreSQL) 16.14"\n' > "$T/pgbin/postgres"
cat > "$T/fakebin/setpriv" <<'EOF'
#!/bin/bash
while [ $# -gt 0 ] && [ "${1#--}" != "$1" ]; do shift; done
exec "$@"
EOF
cat > "$T/fakebin/df" <<'EOF'
#!/bin/bash
echo "Filesystem 1048576-blocks Used Available Capacity Mounted on"
echo "fake 100000 1 90000 1% ${@: -1}"
EOF
# date: `date +%s` is the real clock plus the offset in $T/clockoff (P5's jump).
cat > "$T/fakebin/date" <<EOF
#!/bin/bash
if [ "\${1:-}" = +%s ]; then echo \$(( \$(/bin/date +%s) + \$(cat "$T/clockoff" 2>/dev/null || echo 0) )); exit 0; fi
exec /bin/date "\$@"
EOF
# timeout: logs that it was called, then runs the command with no limit.
cat > "$T/fakebin/timeout" <<EOF
#!/bin/bash
echo "timeout \$*" >> "$T/timeout.log"
shift; exec "\$@"
EOF
# act <mode> — what a stub run does. silent: no output, no CPU (tests/lib/wf-hold).
# side: a side-file line each half second for 5 s. pass-lines: a jest result line
# each half second for 4 s. red: exit 1. hold3: silent for 3 s, then exit 0.
# jump: move the clock 1100 s on, exit 0. Anything else: exit 0.
cat > "$T/fakebin/act" <<EOF
#!/bin/bash
case "\$1" in
  silent) exec "\$WF_HOLD" 20 ;;
  side) for i in 1 2 3 4 5 6 7 8 9 10; do echo "done step \$i" >> "\$HARNESS_SUITE_PROGRESS_FILE"; sleep 0.5; done; exit 0 ;;
  pass-lines) for i in 1 2 3 4 5 6 7 8; do echo "PASS tests/a.test.ts (1 s)"; sleep 0.5; done; exit 0 ;;
  red) echo "expected 1 to be 2"; exit 1 ;;
  hold3) "\$WF_HOLD" 3; exit 0 ;;
  jump) echo 1100 > "$T/clockoff"; exit 0 ;;
  *) exit 0 ;;
esac
EOF
# npm: `npm run s` acts on $T/setup-mode; `npm run test -- <file>` on $T/mode/<base>.
cat > "$T/fakebin/npm" <<EOF
#!/bin/bash
echo "\$*" >> "$T/order.log"
[ "\$1" = run ] || exit 0
case "\$2" in
  s) exec act "\$(cat "$T/setup-mode" 2>/dev/null)" ;;
  test) exec act "\$(cat "$T/mode/\$(basename "\${4:-x}")" 2>/dev/null)" ;;
esac
exit 0
EOF
# npx: `npx prisma db push ...` acts on $T/setup-mode.
cat > "$T/fakebin/npx" <<EOF
#!/bin/bash
echo "npx \$*" >> "$T/order.log"
exec act "\$(cat "$T/setup-mode" 2>/dev/null)"
EOF
chmod +x "$T/pgbin/"* "$T/fakebin/"*

REPO="$T/repo"; mkdir -p "$REPO/tests" "$REPO/prisma"
printf '{"scripts":{"test":"x","s":"y"}}\n' > "$REPO/package.json"
: > "$REPO/prisma/schema.prisma"
for f in a b c; do : > "$REPO/tests/$f.test.ts"; done
O="$T/o.txt"
n() { grep -c -x -F -- "$1" "$2"; }
reset() { rm -f "$T/mode/"* "$T/setup-mode" "$T/clockoff" "$T/timeout.log" "$T/order.log"; : > "$O"; }
# lib <harness> <VAR=val...> -- <bash snippet> — the snippet in the repo, with the lib sourced.
lib() {
  local h="$1"; shift
  local vars=(); while [ "$1" != -- ]; do vars+=("$1"); shift; done; shift
  ( cd "$REPO" || exit 1
    export PATH="$T/fakebin:$PATH" HARNESS="$T/$h" PROJECT=project-6-os LANE_GATE_NOW="$NOW" TMPDIR="$T/tmp" \
      PGT_BIN_DIR="$T/pgbin" PGT_ROOTS="$T/shm $T/tmp"
    env ${vars[@]+"${vars[@]}"} bash -c ". \"\$0\"; $1" "$T/$h/bin/lib/pg-test.sh" "$O" )
}
# psetup [h] [VAR=val...] — pgt_start, pgt_setup, pgt_stop; prints "rc=N".
psetup() {
  local h=h; case "${1:-}" in h|h2) h="$1"; shift ;; esac
  lib "$h" "$@" -- 'pgt_start "$1" || { echo "start-rc=$?"; exit 0; }; pgt_setup "$1"; r=$?; pgt_stop "$1"; echo "rc=$r"'
}
# prun [VAR=val...] -- <file>... — pgt_run_files; prints "rc=N dir=<PGT_DIR>|<PGT_RUN_WHY>".
prun() {
  local vars=(); while [ "$1" != -- ]; do vars+=("$1"); shift; done; shift
  lib h ${vars[@]+"${vars[@]}"} -- "pgt_run_files \"\$1\" test $* ; r=\$?; echo \"rc=\$r dir=\${PGT_DIR:-}|\$PGT_RUN_WHY\""
}

# --- P1: a silent npm setup is stopped, a fault --------------------------------
reset; echo silent > "$T/setup-mode"
v=$(psetup POOL_TEST_SETUP_CMD='npm run s')
[ "$v" = rc=4 ] && ok || bad "P1: a stalled setup is rc 4 (a fault): '$v' $(cat "$O")"
[ "$(n 'HARNESS_PG_SETUP: npm run s (rc=124)' "$O")" = 1 ] && ok || bad "P1: HARNESS_PG_SETUP: npm run s (rc=124): $(cat "$O")"
[ "$(n 'HARNESS_FAULT: pg-setup (npm run s rc=124)' "$O")" = 1 ] && ok || bad "P1: HARNESS_FAULT line: $(cat "$O")"
[ "$(grep -c '^HARNESS_PG_STALL: setup: no progress for [0-9]*s (window 2s, row run_build.verify.suite_stall_s)' "$O")" = 1 ] && ok \
  || bad "P1: one HARNESS_PG_STALL: setup: line with the 2 s window: $(cat "$O")"
grep -q '^HARNESS_STALL:' "$O" && bad "P1: a setup stall must not write a HARNESS_STALL: line: $(cat "$O")" || ok

# --- P2: a setup with progress runs past the window ------------------------------
reset; echo side > "$T/setup-mode"
v=$(psetup POOL_TEST_SETUP_CMD='npm run s')
[ "$v" = rc=0 ] && ok || bad "P2: a setup that makes progress for 5 s is not stopped: '$v' $(cat "$O")"
[ "$(n 'HARNESS_PG_SETUP: npm run s (rc=0)' "$O")" = 1 ] && ok || bad "P2: HARNESS_PG_SETUP rc=0: $(cat "$O")"
grep -q '^HARNESS_PG_STALL:' "$O" && bad "P2: no stall line for a setup with progress: $(cat "$O")" || ok

# --- P3: a silent prisma db push is stopped, its rc is evidence ------------------
reset; echo silent > "$T/setup-mode"
v=$(psetup POOL_TEST_SETUP_CMD='prisma db push')
[ "$v" = rc=0 ] && ok || bad "P3: prisma db push stays rc 0 (evidence, not a stop): '$v' $(cat "$O")"
[ "$(n 'HARNESS_PG_SETUP: prisma db push (rc=124)' "$O")" = 1 ] && ok || bad "P3: HARNESS_PG_SETUP: prisma db push (rc=124): $(cat "$O")"
grep -q '^HARNESS_PG_STALL: setup: no progress' "$O" && ok || bad "P3: a stall line for the prisma setup: $(cat "$O")"

# --- P4: no fixed cap: `timeout` is never called ---------------------------------
reset; echo quick > "$T/setup-mode"
psetup POOL_TEST_SETUP_CMD='npm run s' >/dev/null
psetup POOL_TEST_SETUP_CMD='prisma db push' >/dev/null
prun POOL_TEST_SETUP_CMD='npm run s' -- tests/a.test.ts tests/b.test.ts >/dev/null
grep -q 'npx prisma db push' "$T/order.log" && grep -q 'run test -- tests/b.test.ts' "$T/order.log" && ok \
  || bad "P4: the setups and the files ran: $(cat "$T/order.log" 2>/dev/null)"
[ ! -s "$T/timeout.log" ] && ok || bad "P4: timeout was called: $(cat "$T/timeout.log")"

# --- P5: no total budget -----------------------------------------------------------
reset; echo jump > "$T/mode/a.test.ts"
v=$(prun POOL_TEST_PG_SERIAL_BUDGET_S=60 -- tests/a.test.ts tests/b.test.ts tests/c.test.ts)
[ "$v" = 'rc=0 dir=|' ] && ok || bad "P5: a clock jump past a 60 s budget stops nothing: '$v' $(cat "$O")"
[ "$(grep -c '^HARNESS_PG_FILE: tests/[abc].test.ts (rc=0)$' "$O")" = 3 ] && ok || bad "P5: three rc=0 file lines: $(cat "$O")"
grep -q 'budget spent' "$O" && bad "P5: no file is 'budget spent': $(cat "$O")" || ok

# --- P6/P7: a stalled file is could-not-run, the next file still runs ---------------
reset; echo silent > "$T/mode/b.test.ts"
v=$(prun -- tests/a.test.ts tests/b.test.ts tests/c.test.ts)
case "$v" in 'rc=125 dir=|tests/b.test.ts: rc=124'*) ok ;; *) bad "P6: rc 125, PGT_DIR empty, PGT_RUN_WHY names b: '$v' $(cat "$O")" ;; esac
case "$v" in *'(stalled: no progress)') ok ;; *) bad "P6: PGT_RUN_WHY says stalled: '$v'" ;; esac
[ "$(n 'HARNESS_PG_FILE: tests/b.test.ts (rc=124)' "$O")" = 1 ] && ok || bad "P6: HARNESS_PG_FILE b (rc=124): $(cat "$O")"
[ "$(n 'HARNESS_PG_FILE: tests/c.test.ts (rc=0)' "$O")" = 1 ] && ok || bad "P6: file 3 still runs: $(cat "$O")"
[ "$(grep -c '^HARNESS_PG_STALL: tests/b.test.ts: no progress for [0-9]*s (window 2s' "$O")" = 1 ] && ok || bad "P6: one HARNESS_PG_STALL line for b: $(cat "$O")"
grep -q '^HARNESS_STALL:' "$O" && bad "P7: a per-file stall wrote a HARNESS_STALL: line: $(cat "$O")" || ok

# --- P8: a fast red stays red --------------------------------------------------------
reset; echo red > "$T/mode/b.test.ts"
v=$(prun -- tests/a.test.ts tests/b.test.ts tests/c.test.ts)
[ "${v%%|*}" = 'rc=1 dir=' ] && ok || bad "P8: a red file is its rc (1): '$v' $(cat "$O")"
grep -q '^HARNESS_PG_STALL:' "$O" && bad "P8: a red file is not a stall: $(cat "$O")" || ok

# --- P9: no progress lib: no limit ----------------------------------------------------
reset; echo hold3 > "$T/setup-mode"
v=$(psetup h2 POOL_TEST_SETUP_CMD='npm run s')
[ "$v" = rc=0 ] && ok || bad "P9: with no lib a 3 s silent setup is not stopped: '$v' $(cat "$O")"
[ "$(n 'HARNESS_PG_SETUP: npm run s (rc=0)' "$O")" = 1 ] && ok || bad "P9: HARNESS_PG_SETUP rc=0: $(cat "$O")"
grep -q 'HARNESS_PG_STALL' "$O" && bad "P9: no stall line with no lib: $(cat "$O")" || ok
[ ! -s "$T/timeout.log" ] && ok || bad "P9: no timeout with no lib either: $(cat "$T/timeout.log")"

# --- P10: result lines are progress -----------------------------------------------------
reset; echo pass-lines > "$T/mode/a.test.ts"
v=$(prun -- tests/a.test.ts)
[ "$v" = 'rc=0 dir=|' ] && ok || bad "P10: a file printing result lines for 4 s is not stopped: '$v' $(cat "$O")"

echo "pg-test-progress.bh-11618: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
