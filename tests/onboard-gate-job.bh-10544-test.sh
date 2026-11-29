#!/bin/bash
# tests/onboard-gate-job.bh-10544-test.sh — BH-10544 (BH-9442 item 4): the pool
# machine half of the onboarding builder gate, bin/lib/onboard-gate-job.sh.
#
# ogj_run <warm-clone> <project> <job.json> <result-file> clones the warm
# clone's DEFAULT branch fresh, runs install, typecheck, database setup and the
# unit suite one at a time, and writes ONE RESULT line 1:
#   OGATE_DONE <sha40> install=<v> typecheck=<v> db=<v> unit=<v>
#   OGATE_BOX_FAILED <name> <detail>
# Each case uses a fixture origin + warm clone, stub npm / npx / corepack (the
# OGJ_NPM / OGJ_NPX / OGJ_COREPACK seams), a `timeout` stub that logs its
# seconds, stub pgt_* / dh_* / rebase_tsc_heap functions and a gh tripwire.
#
#   J1  all ok (package-lock, tsconfig, Postgres on, test:unit); the unit suite
#       gets the throwaway DATABASE_URL; pgt_stop runs
#   J2  Postgres off -> db=off, and `test` is the script when there is no test:unit
#   J3  no package.json -> install/typecheck/unit off, db per knob
#   J4  pnpm-lock.yaml -> corepack pnpm install, never npm ci
#   J5  npm ci rc 1 -> install fault, typecheck and unit no-install; no temp left
#   J6  install rc 124 -> install-timeout; the timeout is the knob's value
#   J7  tsc rc 2 -> typecheck=fail:2 (a code red, NOT a fault)
#   J8  tsc rc 134 -> typecheck-oom    J9 "heap out of memory" rc 1 -> typecheck-oom
#   J10 pgt_start rc 2/3/1 -> pg-low-disk/pg-locale/pg-start, unit no-db
#   J11 pgt_setup fails -> pg-setup, the suite does not run; no temp left
#   J12 no test script -> no-test-script   J13 unit rc 1 -> unit=fail:1 (red)
#   J14 unit rc 1 with ENOSPC -> enospc    J15 no tsconfig -> typecheck=off
#   J16 low disk -> OGATE_BOX_FAILED low-disk, no npm call, no temp left
#   J17 no default branch ref -> OGATE_BOX_FAILED no-default-branch
#   J18 the gate runs the default branch even when the warm clone has a ticket
#       branch checked out
#   N1  no gh call in any case (the job holds no GitHub write path)
#   E1  the lib run as a script answers the same RESULT
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/onboard-gate-job.bh-10544-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
for c in git jq; do command -v "$c" >/dev/null 2>&1 || { echo "SKIP: $c missing"; exit 0; }; done
LIB="$DIR/bin/lib/onboard-gate-job.sh"
[ -f "$LIB" ] || { echo "FAIL: bin/lib/onboard-gate-job.sh is missing"; echo "onboard-gate-job.bh-10544-test: 0 pass, 1 fail"; exit 1; }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
unset ONBOARD_GATE_INSTALL_TIMEOUT_S ONBOARD_GATE_TSC_TIMEOUT_S ONBOARD_GATE_UNIT_TIMEOUT_S POOL_TEST_POSTGRES

mkdir -p "$T/sbin" "$T/ctl"
CALLS="$T/calls.log"
# The stubs log "<tool> <argv>" and answer from $T/ctl: <name>.rc and <name>.out.
cat > "$T/sbin/npm" <<EOF
#!/bin/bash
printf 'npm %s | DB=%s\n' "\$*" "\${DATABASE_URL:-}" >> "$CALLS"
n=npm-\$1; [ "\$1" = run ] && n=npm-run
[ -f "$T/ctl/\$n.out" ] && cat "$T/ctl/\$n.out"
[ -f "$T/ctl/\$n.rc" ] && exit "\$(cat "$T/ctl/\$n.rc")"
exit 0
EOF
cat > "$T/sbin/npx" <<EOF
#!/bin/bash
printf 'npx %s | heap=%s | pwd-has=%s\n' "\$*" "\${NODE_OPTIONS:-}" "\$(ls | tr '\n' ',')" >> "$CALLS"
[ -f "$T/ctl/tsc.out" ] && cat "$T/ctl/tsc.out"
[ -f "$T/ctl/tsc.rc" ] && exit "\$(cat "$T/ctl/tsc.rc")"
exit 0
EOF
cat > "$T/sbin/corepack" <<EOF
#!/bin/bash
printf 'corepack %s\n' "\$*" >> "$CALLS"
[ -f "$T/ctl/corepack.rc" ] && exit "\$(cat "$T/ctl/corepack.rc")"
exit 0
EOF
cat > "$T/sbin/timeout" <<EOF
#!/bin/bash
printf 'timeout %s\n' "\$1" >> "$CALLS"
shift; exec "\$@"
EOF
printf '#!/bin/bash\nprintf "gh %%s\\n" "$*" >> "%s"\nexit 1\n' "$CALLS" > "$T/sbin/gh"
chmod +x "$T/sbin/"*

# mkrepo <name> <file=content>... — an origin with one commit on main and a warm
# clone of it (refs/remotes/origin/HEAD -> origin/main). Prints the clone path.
mkrepo() {
  local n="$1" w="$T/repos/$1.work" o="$T/repos/$1.git" c="$T/repos/$1" kv; shift
  mkdir -p "$w"
  git init -q -b main "$w"
  for kv in "$@"; do mkdir -p "$(dirname "$w/${kv%%=*}")"; printf '%s\n' "${kv#*=}" > "$w/${kv%%=*}"; done
  echo "fixture $n" > "$w/README.md"
  git -C "$w" add -A && git -C "$w" commit -qm base
  git init -q --bare -b main "$o" && git -C "$w" push -q "$o" main
  git clone -q "$o" "$c"
  printf '%s' "$c"
}
PKG_UNIT='package.json={"name":"x","scripts":{"test:unit":"vitest run","test":"vitest"}}'
PKG_TEST='package.json={"name":"x","scripts":{"test":"vitest run"}}'
PKG_NONE='package.json={"name":"x","scripts":{"build":"tsc"}}'
LOCK='package-lock.json={}'
TSC='tsconfig.json={}'

# run <case> <repo> [env assignments...] — ogj_run with the stubs; RES = line 1.
# ctl files: pg.on (pgt_enabled), pg-start.rc, pg-setup.rc, disk.mb.
run() {
  local c="$1" repo="$2"; shift 2
  local d="$T/run/$c"; mkdir -p "$d/tmp"
  : > "$CALLS"
  jq -nc '{key:"OG-20261128040000",ticket_id:"OG-20261128040000",onboard_gate:{kind:"onboard_gate",slug:"o/r",requested_at:1800000000}}' > "$d/job.json"
  ( export PATH="$T/sbin:$PATH" TMPDIR="$d/tmp" HARNESS="$T/noharness" OGJ_NPM="$T/sbin/npm" OGJ_NPX="$T/sbin/npx" OGJ_COREPACK="$T/sbin/corepack"
    for a in "$@"; do export "${a?}"; done
    # shellcheck source=bin/lib/onboard-gate-job.sh
    . "$LIB"
    pgt_enabled() { [ -f "$T/ctl/pg.on" ]; }
    pgt_start() { local rc=0; [ -f "$T/ctl/pg-start.rc" ] && rc=$(cat "$T/ctl/pg-start.rc")
      printf 'pgt_start\n' >> "$CALLS"
      [ "$rc" = 0 ] || { echo "HARNESS_PG: could-not-start (stub rc $rc)" >> "$1"; return "$rc"; }
      PGT_URL="postgresql://harness@127.0.0.1:54321/postgres"; PGT_DIR="$TMPDIR/pgtest.stub00"; echo "HARNESS_PG: up" >> "$1"; return 0; }
    pgt_setup() { local rc=0; [ -f "$T/ctl/pg-setup.rc" ] && rc=$(cat "$T/ctl/pg-setup.rc")
      printf 'pgt_setup in %s\n' "$(pwd)" >> "$CALLS"; return "$rc"; }
    pgt_env() { PGT_ENV=(env "DATABASE_URL=$PGT_URL"); }
    pgt_stop() { printf 'pgt_stop\n' >> "$CALLS"; PGT_DIR=""; PGT_URL=""; return 0; }
    dh_free_mb() { cat "$T/ctl/disk.mb" 2>/dev/null || echo 99999; }
    dh_knob() { echo "$2"; }
    rebase_tsc_heap() { echo "4096 stub"; }
    ogj_run "$repo" qa "$d/job.json" "$d/RESULT"; echo "rc=$?" > "$d/rc" ) > "$d/out" 2>&1
  RES=$(head -1 "$d/RESULT" 2>/dev/null)
  RTMP="$d/tmp"
}
ctl_reset() { scratch_rm "$T/ctl"; mkdir -p "$T/ctl"; }
called() { grep -q -- "$1" "$CALLS"; }
notemp() { [ -z "$(ls -A "$RTMP" 2>/dev/null)" ]; }
tok() { printf '%s\n' "$RES" | tr ' ' '\n' | grep -x -- "$1" >/dev/null; }
SHA() { git -C "$1" rev-parse refs/remotes/origin/main; }

# ── J1: all ok ────────────────────────────────────────────────────────────────
ctl_reset; : > "$T/ctl/pg.on"
R1=$(mkrepo r1 "$PKG_UNIT" "$LOCK" "$TSC")
run j1 "$R1"
[ "$RES" = "OGATE_DONE $(SHA "$R1") install=ok typecheck=ok db=ok unit=ok" ] && ok || bad "J1 THE POINT: all four steps ok: '$RES' $(cat "$T/run/j1/out")"
called '^npm ci --prefer-offline --no-audit --no-fund' && ok || bad "J1 npm ci from the lock: $(cat "$CALLS")"
called '^npx tsc --noEmit' && called 'heap=.*--max-old-space-size=4096' && ok || bad "J1 tsc --noEmit at the tsc heap: $(cat "$CALLS")"
called '^npm run test:unit | DB=postgresql://harness@127.0.0.1:54321/postgres' && ok || bad "J1 the unit suite runs test:unit with the throwaway URL: $(cat "$CALLS")"
called '^pgt_setup in ' && called '^pgt_stop' && ok || bad "J1 the setup runs and the throwaway is stopped: $(cat "$CALLS")"
[ "$(grep -n . "$CALLS" | grep -E 'npm ci|npx tsc|pgt_start|npm run' | cut -d: -f2- | cut -c1-7 | tr '\n' ' ')" = "npm ci  npx tsc pgt_sta npm run " ] && ok \
  || bad "J1 the order is install, typecheck, database, unit: $(cat "$CALLS")"
notemp && ok || bad "J1 the temp dir is removed: $(ls -A "$RTMP")"
[ "$(cat "$T/run/j1/rc")" = rc=0 ] && ok || bad "J1 rc 0: $(cat "$T/run/j1/rc")"

# ── J2: db off, `test` script ─────────────────────────────────────────────────
ctl_reset
R2=$(mkrepo r2 "$PKG_TEST" "$LOCK" "$TSC")
run j2 "$R2"
tok db=off && tok unit=ok && ok || bad "J2 db=off unit=ok: '$RES'"
called '^npm run test | DB= *$' && ok || bad "J2 the suite is \`npm run test\`, with no database URL: $(cat "$CALLS")"
called pgt_start && bad "J2 no Postgres when the knob is off" || ok

# ── J3: no package.json ───────────────────────────────────────────────────────
ctl_reset; : > "$T/ctl/pg.on"
R3=$(mkrepo r3 "$TSC")
run j3 "$R3"
tok install=off && tok typecheck=off && tok unit=off && tok db=ok && ok || bad "J3 no package.json: install/typecheck/unit off, db per knob: '$RES'"
called '^np[mx] ' && bad "J3 no npm or npx call without package.json: $(cat "$CALLS")" || ok

# ── J4: pnpm ──────────────────────────────────────────────────────────────────
ctl_reset
R4=$(mkrepo r4 "$PKG_UNIT" 'pnpm-lock.yaml=lockfileVersion: 9' "$TSC")
run j4 "$R4"
tok install=ok && called '^corepack pnpm install --frozen-lockfile' && ok || bad "J4 corepack pnpm install --frozen-lockfile: '$RES' $(cat "$CALLS")"
called '^npm ci' && bad "J4 npm ci is never called with a pnpm lock" || ok

# ── J5: install fault ─────────────────────────────────────────────────────────
ctl_reset; : > "$T/ctl/pg.on"; echo 1 > "$T/ctl/npm-ci.rc"
R5=$(mkrepo r5 "$PKG_UNIT" "$LOCK" "$TSC")
run j5 "$R5"
tok install=could-not-run:install && tok typecheck=could-not-run:no-install && tok unit=could-not-run:no-install && ok \
  || bad "J5 install fault, typecheck and unit no-install: '$RES'"
called '^npx ' && bad "J5 no typecheck after a failed install" || ok
called '^pgt_stop' && notemp && ok || bad "J5 pgt_stop runs and no temp dir is left: $(ls -A "$RTMP")"

# ── J6: install timeout, the knob ─────────────────────────────────────────────
ctl_reset; echo 124 > "$T/ctl/npm-ci.rc"
run j6 "$R5" ONBOARD_GATE_INSTALL_TIMEOUT_S=77
tok install=could-not-run:install-timeout && ok || bad "J6 rc 124 is install-timeout: '$RES'"
called '^timeout 77$' && ok || bad "J6 the install timeout is the knob ONBOARD_GATE_INSTALL_TIMEOUT_S: $(cat "$CALLS")"
ctl_reset; run j6b "$R5"
called '^timeout 900$' && ok || bad "J6 the install timeout fallback is 900: $(cat "$CALLS")"

# ── J7-J9: typecheck ──────────────────────────────────────────────────────────
ctl_reset; echo 2 > "$T/ctl/tsc.rc"; echo "src/a.ts(1,1): error TS2322" > "$T/ctl/tsc.out"
run j7 "$R5"
tok typecheck=fail:2 && ok || bad "J7 tsc rc 2 is a code red: '$RES'"
case "$RES" in *could-not-run*) bad "J7 a code red is never a could-not-run fault: '$RES'" ;; *) ok ;; esac
ctl_reset; echo 134 > "$T/ctl/tsc.rc"
run j8 "$R5"
tok typecheck=could-not-run:typecheck-oom && ok || bad "J8 tsc rc 134 is typecheck-oom: '$RES'"
ctl_reset; echo 1 > "$T/ctl/tsc.rc"; echo "FATAL ERROR: Reached heap limit Allocation failed - JavaScript heap out of memory" > "$T/ctl/tsc.out"
run j9 "$R5"
tok typecheck=could-not-run:typecheck-oom && ok || bad "J9 heap out of memory in the output is typecheck-oom: '$RES'"

# ── J10: Postgres start ───────────────────────────────────────────────────────
for pair in 2:pg-low-disk 3:pg-locale 1:pg-start; do
  ctl_reset; : > "$T/ctl/pg.on"; echo "${pair%%:*}" > "$T/ctl/pg-start.rc"
  run "j10-${pair%%:*}" "$R5"
  tok "db=could-not-run:${pair#*:}" && tok unit=could-not-run:no-db && ok || bad "J10 pgt_start rc ${pair%%:*} is ${pair#*:} and unit no-db: '$RES'"
  called '^npm run' && bad "J10 the suite does not run without the database: $(cat "$CALLS")" || ok
done

# ── J11: setup fault ──────────────────────────────────────────────────────────
ctl_reset; : > "$T/ctl/pg.on"; echo 4 > "$T/ctl/pg-setup.rc"
run j11 "$R5"
tok db=could-not-run:pg-setup && tok unit=could-not-run:no-db && ok || bad "J11 pgt_setup fails: db pg-setup, unit no-db: '$RES'"
called '^npm run' && bad "J11 the suite never runs on a half-set-up database" || ok
called '^pgt_stop' && notemp && ok || bad "J11 pgt_stop and no temp dir: $(cat "$CALLS") $(ls -A "$RTMP")"

# ── J12-J14: unit ─────────────────────────────────────────────────────────────
ctl_reset
R12=$(mkrepo r12 "$PKG_NONE" "$LOCK" "$TSC")
run j12 "$R12"
tok unit=could-not-run:no-test-script && ok || bad "J12 no test script: '$RES'"
ctl_reset; echo 1 > "$T/ctl/npm-run.rc"; echo "Tests: 1 failed" > "$T/ctl/npm-run.out"
run j13 "$R5"
tok unit=fail:1 && ok || bad "J13 a red suite is unit=fail:1: '$RES'"
case "$RES" in *could-not-run*) bad "J13 a red suite is never a fault: '$RES'" ;; *) ok ;; esac
ctl_reset; echo 1 > "$T/ctl/npm-run.rc"; echo "Error: ENOSPC: no space left on device, write" > "$T/ctl/npm-run.out"
run j14 "$R5"
tok unit=could-not-run:enospc && ok || bad "J14 ENOSPC in the suite output is enospc: '$RES'"

# ── J15: no tsconfig ──────────────────────────────────────────────────────────
ctl_reset
R15=$(mkrepo r15 "$PKG_UNIT" "$LOCK")
run j15 "$R15"
tok typecheck=off && tok install=ok && ok || bad "J15 no tsconfig is typecheck=off: '$RES'"
called '^npx ' && bad "J15 no tsc without a tsconfig" || ok

# ── J16: low disk ─────────────────────────────────────────────────────────────
ctl_reset; echo 100 > "$T/ctl/disk.mb"
run j16 "$R5"
case "$RES" in "OGATE_BOX_FAILED low-disk "*) ok ;; *) bad "J16 low disk is OGATE_BOX_FAILED low-disk: '$RES'" ;; esac
called '^np[mx] \|^corepack ' && bad "J16 no install on a full disk: $(cat "$CALLS")" || ok
notemp && ok || bad "J16 no temp dir: $(ls -A "$RTMP")"
[ "$(cat "$T/run/j16/rc")" = rc=1 ] && ok || bad "J16 rc 1: $(cat "$T/run/j16/rc")"

# ── J17: no default branch ────────────────────────────────────────────────────
ctl_reset
R17=$(mkrepo r17 "$PKG_UNIT")
git -C "$R17" remote set-head origin -d
git -C "$R17" update-ref -d refs/remotes/origin/main
run j17 "$R17"
case "$RES" in "OGATE_BOX_FAILED no-default-branch"*) ok ;; *) bad "J17 no default branch ref: '$RES'" ;; esac
run j17b "$T/repos/nothing-here"
case "$RES" in "OGATE_BOX_FAILED no-repo"*) ok ;; *) bad "J17 no warm clone is no-repo: '$RES'" ;; esac

# ── J18: the default branch, never the checked-out ticket branch ─────────────
ctl_reset
R18=$(mkrepo r18 "$PKG_UNIT" "$LOCK" "$TSC")
git -C "$R18" checkout -q -b ticket/bh-1
echo broken > "$R18/ticket-only.txt"; git -C "$R18" add -A; git -C "$R18" commit -qm ticket
run j18 "$R18"
[ "$(printf '%s' "$RES" | cut -d' ' -f2)" = "$(SHA "$R18")" ] && ok || bad "J18 THE SHA is the default branch's: '$RES' main=$(SHA "$R18") head=$(git -C "$R18" rev-parse HEAD)"
grep -q 'ticket-only.txt' <<<"$(grep '^npx tsc' "$CALLS")" && bad "J18 the typecheck ran on the ticket branch: $(cat "$CALLS")" || ok

# ── N1: no GitHub ─────────────────────────────────────────────────────────────
ls "$T/run"/*/out >/dev/null 2>&1
grep -rh '^gh ' "$T/calls.log" && bad "N1 no gh call" || ok
grep -l 'git push\|gh pr' "$DIR/bin/lib/onboard-gate-job.sh" >/dev/null && bad "N1 the lib holds no push and no PR call" || ok

# ── E1: run as a script ───────────────────────────────────────────────────────
ctl_reset
d="$T/run/e1"; mkdir -p "$d/tmp"; cp "$T/run/j1/job.json" "$d/job.json"
( export PATH="$T/sbin:$PATH" TMPDIR="$d/tmp" HARNESS="$T/noharness" OGJ_NPM="$T/sbin/npm" OGJ_NPX="$T/sbin/npx" OGJ_COREPACK="$T/sbin/corepack" POOL_TEST_POSTGRES=0 DISK_HEADROOM_MIN_FREE_MB=1
  bash "$LIB" "$R2" qa "$d/job.json" "$d/RESULT" ) > "$d/out" 2>&1
case "$(head -1 "$d/RESULT" 2>/dev/null)" in "OGATE_DONE $(SHA "$R2") install=ok "*) ok ;; *) bad "E1 the lib as a script: '$(head -1 "$d/RESULT" 2>/dev/null)' $(cat "$d/out")" ;; esac
d="$T/run/e2"; mkdir -p "$d"
( OGJ_LIB_ONLY=1 bash "$LIB" "$R2" qa "$T/run/j1/job.json" "$d/RESULT" ) > /dev/null 2>&1
[ -e "$d/RESULT" ] && bad "E1 OGJ_LIB_ONLY=1 defines the functions and runs nothing" || ok

echo "onboard-gate-job.bh-10544-test: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
