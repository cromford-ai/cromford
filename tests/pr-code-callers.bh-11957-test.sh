#!/bin/bash
# tests/pr-code-callers.bh-11957-test.sh — BH-11957: every harness script that
# runs a PR's own code runs it through bin/lib/unpriv-run.sh.
#
# Each case goes through the caller's real entry point. The PR's script reads a
# planted mode 600 env file and prints its environment, and it leaves what it saw
# in a drop dir. The callers: bin/ci-local.sh (a step, on head and base),
# HARNESS_SUITE_RUN (prisma generate, the Postgres setup and the suite), vr_run_files (npm and bash),
# bin/repro-gate.sh (base and head) and rebase_job_run (postinstall, typecheck,
# test:unit).
#
#   A  <caller>: the PR's code ran, it is not root, and it got neither secret
#   B  <caller> with isolation refused: the PR's code did not run, and the
#      answer is could-not-run, never a pass and never a red
#   C  a planted git hook does not run in rebase_job_run or in hold_push alone,
#      and both still push
#   D  behind the execute stage's egress list the suite's direct connect fails
#   E  a suite that needs a database and gets none is could-not-run, not red
#
# As root the cases run in the REAL mode (user nobody). Without root the uid and
# the planted file are skipped with a reason; UPR_NS_REQUIRED=1 turns that red.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/pr-code-callers.bh-11957-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/wait-for.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0; SKIP=0
ok()   { PASS=$((PASS+1)); }
bad()  { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
skip() { if [ "${UPR_NS_REQUIRED:-}" = 1 ]; then bad "$1 (UPR_NS_REQUIRED=1)"; else SKIP=$((SKIP+1)); echo "SKIP: $1"; fi; }
eq()   { if [ "$1" = "$2" ]; then ok; else bad "$3: got '$1', want '$2'"; fi; }

# ── the mode ─────────────────────────────────────────────────────────────────
unset UPR_USER UPR_SANDBOX UPR_SELF_ENV
export TMPDIR="$T/tmp" UPR_LIB="$DIR/bin/lib/unpriv-run.sh"; mkdir -p "$TMPDIR" "$T/fakebin"
MODE=none
if [ -r "$DIR/bin/lib/unpriv-run.sh" ]; then
  if ( . "$DIR/bin/lib/unpriv-run.sh" && upr_check ) 2>/dev/null; then MODE=real
  elif ( . "$DIR/bin/lib/unpriv-run.sh" && export UPR_USER=self UPR_SANDBOX=1 && upr_check ) 2>/dev/null; then
    MODE=self; export UPR_USER=self UPR_SANDBOX=1
  fi
fi
echo "mode: $MODE (uid $(id -u))"
[ "$MODE" = real ] || skip "the uid and the planted file: needs root and a second user on $(hostname)"

# ── the fixtures ─────────────────────────────────────────────────────────────
DROP="$T/drop"; mkdir -p "$DROP"; chmod 1777 "$DROP"
printf 'FILE-fixture-planted\n' > "$T/planted.env"; chmod 600 "$T/planted.env"
export PLANTED_SECRET=ENV-fixture-planted GH_TOKEN=ENV-fixture-token
export DATABASE_URL=postgresql://u:ENV-fixture-pw@db.example.com/prod
export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1 CI_LOCALE=C   # each host has it; the fallback, en_US.UTF-8, is not on each
git config --global user.email t@example.invalid; git config --global user.name t
git config --global init.defaultBranch main; git config --global commit.gpgsign false
git config --global protocol.file.allow always; git config --global advice.detachedHead false
printf '#!/bin/bash\necho "$*" >> "%s/curl-called"; exit 1\n' "$DROP" > "$T/fakebin/curl"
printf '#!/bin/bash\ncase "$*" in *"pr list"*) echo "[]" ;; esac\nexit 0\n' > "$T/fakebin/gh"
cat > "$T/fakebin/npm" <<'P'
#!/bin/bash
# npm run <script> [-- args]: the package.json script through bash, as npm does.
[ "${1:-}" = run ] || exit 0
s=$(jq -r --arg s "$2" '.scripts[$s] // ""' package.json); [ -n "$s" ] || exit 1
bash -c "$s"
P
printf '#!/bin/bash\nb=$1; shift; exec "node_modules/.bin/$b" "$@"\n' > "$T/fakebin/npx"
chmod +x "$T/fakebin/"*; export PATH="$T/fakebin:$PATH"

# pr.sh is the PR's code: it takes what it can reach and leaves it in the drop.
mkpr() { # <dir>
  mkdir -p "$1"
  cat > "$1/pr.sh" <<P
#!/bin/bash
f=\$(mktemp "$DROP/\$1.XXXXXX"); chmod 644 "\$f"
{ echo "uid=\$(id -u)"; cat "$T/planted.env" 2>/dev/null; env; } > "\$f"
exit "\${2:-0}"
P
}
seen() { # <label> <how many runs> — A: the drops of <label>
  local l="$1" n=0 f
  for f in "$DROP/$l."*; do
    [ -f "$f" ] || continue; n=$((n + 1))
    grep -q 'ENV-fixture' "$f" && bad "A $l: the PR's code got a secret from the environment: $(grep -o '^[A-Z_]*=.*ENV-fixture' "$f" | cut -d= -f1 | tr '\n' ' ')" || ok
    [ "$MODE" != self ] || continue
    grep -q 'FILE-fixture' "$f" && bad "A $l: the PR's code read the root-only env file" || ok
    grep -qx 'uid=0' "$f" && bad "A $l: the PR's code ran as root" || ok
  done
  eq "$n" "$2" "A $l: runs of the PR's code"
}
none() { local l; for l in "$@"; do compgen -G "$DROP/$l.*" >/dev/null && bad "B $l: the PR's code ran with isolation refused" || ok; done; }
clear_drop() { find "$DROP" -mindepth 1 -delete; }
# refused <cmd...>: the command with the one setting that always refuses.
refused() { ( export UPR_USER=root; "$@" ); }

# ── bin/ci-local.sh ──────────────────────────────────────────────────────────
F="$T/fx"; mkpr "$F"
( cd "$F" && git init -q && echo base > side && git add -A && git commit -qm base && echo head > side && git add -A && git commit -qm head ) >/dev/null 2>&1
cat > "$T/wf.yml" <<'Y'
name: Fixture CI
on: pull_request
jobs:
  j:
    name: Fixture job
    runs-on: ubuntu-latest
    steps:
      - name: pr code
        env:
          STEP_TOKEN: ${{ github.token }}
        run: |
          bash pr.sh "ci-local-$(cat side)"
          test "$(git rev-parse HEAD)" = "$GITHUB_SHA" || test "$(git rev-parse HEAD)" = "${{ github.event.pull_request.base.sha }}"
      - name: red on both
        run: |
          echo x > "$RUNNER_TEMP/t" && echo "a=b" >> "$GITHUB_OUTPUT" || exit 3
          bash pr.sh "ci-red-$(cat side)" 1
Y
cil() { CI_LOCAL_GH_TOKEN=ENV-fixture-ci-token "$DIR/bin/ci-local.sh" --tree "$F" --base HEAD~1 --workflow "$T/wf.yml" --jobs "Fixture job" --skip-rules-pack --budget 60 --out "$1" > "$1.out" 2>&1; }
cil "$T/ci"; eq "$?" 0 "A ci-local: rc ($(tail -n 3 "$T/ci.out"; cat "$T"/ci/step-*.log))"
seen ci-local-head 1; seen ci-red-head 1; seen ci-red-base 1
# A read of the tracked files that fails is never "no change".
( upr_probe_src=$(sed -n '/^tracked() {/,/^}/p' "$DIR/bin/ci-local.sh"); eval "$upr_probe_src"
  GIT_READ_S=9; upr_run() { echo "$3" >> "$T/limit"; [ "$5" = status ]; }
  tracked /x/tree >/dev/null ); eq "$?/$(sort -u "$T/limit")" "1/9" "A ci-local: a failed diff read is a failure, with the limit of the row"
( eval "$(sed -n '/^tracked() {/,/^}/p' "$DIR/bin/ci-local.sh")"; GIT_READ_S=9; upr_run() { return 125; }; tracked /x/tree >/dev/null ); eq "$?" 1 "A ci-local: a failed status read is a failure"
clear_drop
refused cil "$T/ci2"; eq "$?" 2 "B ci-local: rc"
eq "$(grep -c '^ci-local: COULD-NOT-RUN .*not isolated' "$T/ci2.out")" 2 "B ci-local: COULD-NOT-RUN steps ($(cat "$T/ci2.out"))"
none ci-local-head ci-red-head ci-red-base

# ── HARNESS_SUITE_RUN ────────────────────────────────────────────────────────
H="$T/h"; mkdir -p "$H/bin/lib" "$H/state" "$H/logs"
for s in bin/lib/unpriv-run.sh bin/lib/suite-progress.sh bin/lib/egress.sh; do
  [ ! -r "$DIR/$s" ] || { scratch_install_closure "$s" "$H" >/dev/null 2>&1; cp -p "$DIR/$s" "$H/$s"; }
done
cp -p "$DIR/bin/egress-proxy.py" "$DIR/bin/egress-enter.sh" "$H/bin/"
. "$DIR/tests/lib/rb-all.sh" || exit 1
RB=$(rb_all "$DIR" "$T/run-build.all.sh")
awk '/^# >>> harness suite run/{f=1;next} /^# <<< harness suite run/{exit} f' "$RB" > "$T/suite-run.sh"
[ -s "$T/suite-run.sh" ] && ok || bad "could not extract the harness-suite-run block"
S="$T/suite-repo"; mkpr "$S"; mkdir -p "$S/prisma" "$S/node_modules/.bin"
echo 'model A {}' > "$S/prisma/schema.prisma"
printf '#!/bin/bash\nexec bash pr.sh prisma\n' > "$S/node_modules/.bin/prisma"; chmod +x "$S/node_modules/.bin/prisma"
cat > "$S/suite.sh" <<P
bash pr.sh suite
[ ! -r suite-red ] || { cat suite-red; exit 1; }
[ ! -r port ] || python3 - "\$(cat port)" > "$DROP/connect" <<'Y'
import socket, sys
try: socket.create_connection(("127.0.0.1", int(sys.argv[1])), 3); print("connected")
except OSError: print("refused")
Y
P
printf '{"scripts":{"test:unit":"bash suite.sh","db:setup":"bash pr.sh pg-setup"}}\n' > "$S/package.json"; echo node_modules > "$S/.gitignore"
( cd "$S" && git init -q && git add -A && git commit -qm one ) >/dev/null 2>&1
suite() { # <build name> — HARNESS_SUITE_RUN in the fixture repo
  export BUILD="$H/builds/$1"; mkdir -p "$BUILD"
  ( cd "$S" || exit 1
    export HARNESS="$H" PROJECT=p KEY=K-1 TEST_SELECT=0
    STAMP() { date -u +%FT%TZ; }
    _lg_settings_refresh() { :; }; _lg_settings_file() { echo "$H/state/settings-cache.json"; }
    # shellcheck source=/dev/null
    . "$T/suite-run.sh"
    HARNESS_SUITE_RUN harness-suite.txt lenses ) > "$BUILD/stdout" 2>&1
  R="$BUILD/harness-suite.txt"
}
clear_drop; suite b1
eq "$(tail -n 1 "$R")" "HARNESS_EXIT: 0" "A suite: the exit ($(cat "$R" "$BUILD/stdout"))"
grep -qx 'HARNESS_PRELUDE: npx prisma generate (rc=0)' "$R" && ok || bad "A suite: the prelude line: $(cat "$R")"
seen prisma 1; seen suite 1
clear_drop; refused suite b2; R="$H/builds/b2/harness-suite.txt"
eq "$(tail -n 1 "$R")" "HARNESS_EXIT: could-not-run" "B suite: the exit"
grep -q '^HARNESS_ISOLATION: not isolated (' "$R" && ok || bad "B suite: no HARNESS_ISOLATION line: $(cat "$R")"
none prisma suite

# E: the box has a DATABASE_URL, and the suite is not given it.
printf "PrismaClientInitializationError: Can't reach database server\n" > "$S/suite-red"
[ ! -r "$DIR/bin/lib/suite-preflight.sh" ] || { scratch_install_closure bin/lib/suite-preflight.sh "$H" >/dev/null 2>&1; cp -p "$DIR/bin/lib/suite-preflight.sh" "$H/bin/lib/"; }
suite b3; case "$(tail -n 1 "$R")" in "HARNESS_EXIT: could-not-run: DATABASE_URL"*) ok ;; *) bad "E: a suite with no database is '$(tail -n 1 "$R")', want could-not-run: DATABASE_URL" ;; esac
rm -f "$S/suite-red"

# The throwaway Postgres (stub binaries): its setup command is the PR's code too.
mkdir -p "$T/pgbin" "$T/pgroot"
printf '#!/bin/bash\necho "postgres (PostgreSQL) 16.4"\n' > "$T/pgbin/postgres"
printf '#!/bin/bash\nexit 0\n' > "$T/pgbin/initdb"; cp "$T/pgbin/initdb" "$T/pgbin/pg_ctl"; chmod +x "$T/pgbin/"*
[ ! -r "$DIR/bin/lib/pg-test.sh" ] || { scratch_install_closure bin/lib/pg-test.sh "$H" >/dev/null 2>&1; cp -p "$DIR/bin/lib/pg-test.sh" "$H/bin/lib/"; }
clear_drop
export PGT_BIN_DIR="$T/pgbin" PGT_ROOTS="$T/pgroot" POOL_TEST_POSTGRES=1 POOL_TEST_POSTGRES_SERIAL=0 POOL_TEST_SETUP_CMD="npm run db:setup"
chmod 755 "$T" "$T/pgbin" "$T/pgroot"
suite b6
unset PGT_BIN_DIR PGT_ROOTS POOL_TEST_POSTGRES POOL_TEST_POSTGRES_SERIAL POOL_TEST_SETUP_CMD
grep -qx 'HARNESS_PG_SETUP: npm run db:setup (rc=0)' "$R" && ok || bad "A pg-setup: the setup line: $(cat "$R")"
seen pg-setup 1; seen suite 1
rm -f "$H/bin/lib/pg-test.sh"

# D: the egress list of the execute stage.
python3 -c 'import socket,sys
s=socket.socket(); s.bind(("127.0.0.1",0)); s.listen(8); open(sys.argv[1],"w").write(str(s.getsockname()[1]))
while True: s.accept()[0].close()' "$T/port" >/dev/null 2>&1 & SP=$!
wait_file "$T/port" 10; cp "$T/port" "$S/port"
jq -nc '{values:{"egress.stage.execute.hosts":"off"}}' > "$H/state/settings-cache.json"
suite b4; eq "$(cat "$DROP/connect" 2>/dev/null)" connected "D: control: with an off row the direct connect works"
rm -f "$DROP/connect"
jq -nc '{values:{"egress.stage.execute.hosts":"registry.npmjs.org"}}' > "$H/state/settings-cache.json"
if ( . "$DIR/bin/lib/egress.sh"; eg_mechanism ); then
  suite b5; eq "$(cat "$DROP/connect" 2>/dev/null)" refused "D: the direct connect behind the execute list"
  grep -q 'stage=execute runner=suite state=enforced' "$BUILD/egress-state.txt" && ok || bad "D: the evidence line: $(cat "$BUILD/egress-state.txt" 2>&1)"
elif [ "$(id -u)" = 0 ] && [ -z "${UPR_T_NESTED:-}" ] && [ "$MODE" = real ]; then
  # Root inside a fence (an agent session): this suite again in a mapped user
  # namespace, where root can start a fence.
  ( . "$DIR/bin/lib/unpriv-run.sh"
    UPR_T_NESTED=1 UPR_NS_REQUIRED=1 bash -c "$_UPR_P0" upr-sup 1 unshare --user --keep-caps -- bash -c "$_UPR_PM" upr-map \
      bash "$DIR/tests/pr-code-callers.bh-11957-test.sh" ) > "$T/nested.out" 2>&1 </dev/null; rc=$?
  sed 's/^/  nested: /' "$T/nested.out"; eq "$rc" 0 "D: the suite in the mapped namespace"
else skip "D: this box cannot fence"; fi
kill "$SP" 2>/dev/null; wait "$SP" 2>/dev/null
rm -f "$S/port" "$H/state/settings-cache.json"

# ── bin/lib/verify-run.sh ────────────────────────────────────────────────────
vr() { ( . "$DIR/bin/lib/verify-run.sh"; vr_run_files "$S" "$T/vr.txt" 60 "$@" ) 2>&1; }
clear_drop
eq "$(vr suite.sh)" green "A verify-run: npm ($(cat "$T/vr.txt"))"; seen suite 1
V="$T/vr-repo"; mkpr "$V"; printf 'bash pr.sh vr-bash\n' > "$V/x-test.sh"
( cd "$V" && git init -q && git add -A && git commit -qm one ) >/dev/null 2>&1
vrb() { ( . "$DIR/bin/lib/verify-run.sh"; vr_run_files "$V" "$T/vrb.txt" 60 x-test.sh ) 2>&1; }
eq "$(vrb)" green "A verify-run: bash ($(cat "$T/vrb.txt"))"; seen vr-bash 1
clear_drop
eq "$(refused vr suite.sh)" could-not-run "B verify-run: npm"; eq "$(refused vrb)" could-not-run "B verify-run: bash"
none suite vr-bash

# ── bin/repro-gate.sh ────────────────────────────────────────────────────────
G="$T/repro"; mkpr "$G"; mkdir -p "$G/node_modules"; echo node_modules > "$G/.gitignore"
printf '{"scripts":{"test:unit":"bash run.sh"}}\n' > "$G/package.json"
printf 'if [ -e feature ]; then bash pr.sh repro-head; else bash pr.sh repro-base 1; fi\n' > "$G/run.sh"
( cd "$G" && git init -q && git add -A && git commit -qm base && touch feature && mkdir tests && echo t > tests/new.test.js && git add -A && git commit -qm head ) >/dev/null 2>&1
GB=$(git -C "$G" rev-parse HEAD~1)
clear_drop
bash "$DIR/bin/repro-gate.sh" "$GB" "$G" > "$T/rg.out" 2>&1; eq "$?" 0 "A repro-gate: rc ($(cat "$T/rg.out"))"
seen repro-base 1; seen repro-head 1
clear_drop
refused bash "$DIR/bin/repro-gate.sh" "$GB" "$G" > "$T/rg2.out" 2>&1; eq "$?" 3 "B repro-gate: rc"
grep -q '^GATE_UNAVAILABLE .*not isolated' "$T/rg2.out" && ok || bad "B repro-gate: $(cat "$T/rg2.out")"
none repro-base repro-head
# A base tree with tests/ as a link out of the tree: nothing is written there.
( cd "$G" && git checkout -q -b lk "$GB" && mkdir "$T/elsewhere" && ln -s "$T/elsewhere" tests && git add -A && git commit -qm lk \
    && git rm -q --cached tests && rm tests && mkdir tests && echo t > tests/new.test.js && touch feature && git add -A && git commit -qm h2 ) >/dev/null 2>&1
bash "$DIR/bin/repro-gate.sh" "$(git -C "$G" rev-parse HEAD~1)" "$G" > "$T/rg3.out" 2>&1
[ -z "$(ls -A "$T/elsewhere")" ] && ok || bad "repro-gate wrote through a committed link: $(ls "$T/elsewhere")"

# ── bin/lib/rebase-job.sh ────────────────────────────────────────────────────
J="$T/seed"; mkpr "$J"; echo node_modules > "$J/.gitignore"
printf '{"scripts":{"postinstall":"bash pr.sh postinstall","typecheck":"bash pr.sh typecheck","test:unit":"bash pr.sh unit"}}\n' > "$J/package.json"
git init -q --bare "$T/origin.git"
( cd "$J" && git init -q && git add -A && git commit -qm base && git remote add origin "$T/origin.git" && git push -q origin main \
    && git checkout -q -b ticket/x-1 && echo b > b.txt && git add -A && git commit -qm b && git push -q origin ticket/x-1 \
    && git checkout -q main && echo c > c.txt && git add -A && git commit -qm c && git push -q origin main ) >/dev/null 2>&1
OLD=$(git -C "$T/origin.git" rev-parse ticket/x-1)
git clone -q "$T/origin.git" "$T/machine" 2>/dev/null; mkdir -p "$T/machine/node_modules/dep"
for h in pre-push post-checkout post-merge pre-merge-commit commit-msg post-commit reference-transaction; do
  printf '#!/bin/bash\necho "%s" >> "%s/hook-ran"\n' "$h" "$DROP" > "$T/machine/.git/hooks/$h"; chmod +x "$T/machine/.git/hooks/$h"
done
HJ="$T/hj"; mkdir -p "$HJ/bin/lib" "$HJ/logs" "$HJ/state"
scratch_install_closure bin/lib/rebase-job.sh "$HJ" >/dev/null 2>&1; scratch_install_closure bin/lib/merge-conductor-lib.sh "$HJ" >/dev/null 2>&1
# scratch-closure-allow: the two entry scripts; their closures are installed above
cp -p "$DIR/bin/lib/rebase-job.sh" "$DIR/bin/lib/merge-conductor-lib.sh" "$HJ/bin/lib/"
. "$DIR/tests/lib/hold-fixture.sh" && hold_fixture_libs "$DIR" "$HJ" || exit 1
job() { ( export HARNESS="$HJ" REBASE_WT_DIR="$T/wt"; . "$HJ/bin/lib/rebase-job.sh"; rebase_job_run "$T/machine" o/tproj ticket/x-1 "$OLD" main "$1" "$HJ" ) > "$1.log" 2>&1; }
clear_drop
refused job "$T/rj1"; eq "$(head -n 1 "$T/rj1")" "REBASE_SETUP_FAILED not isolated" "B rebase-job: the RESULT"
eq "$(git -C "$T/origin.git" rev-parse ticket/x-1)" "$OLD" "B rebase-job: the branch did not move"
none postinstall typecheck unit
job "$T/rj2"
case "$(head -n 1 "$T/rj2")" in "REBASED "*) ok ;; *) bad "A rebase-job: '$(cat "$T/rj2" "$T/rj2.log")'" ;; esac
[ "$(git -C "$T/origin.git" rev-parse ticket/x-1)" != "$OLD" ] && ok || bad "C: the push did not reach origin"
[ ! -e "$DROP/hook-ran" ] && ok || bad "C: git hooks ran: $(sort -u "$DROP/hook-ran" | tr '\n' ' ')"
seen postinstall 1; seen typecheck 1; seen unit 1
# hold_push alone: its other callers have no rebase_job_run around them.
rm -f "$DROP/hook-ran"; M="$T/machine"
git -C "$M" fetch -q origin "+refs/heads/ticket/x-1:refs/remotes/origin/ticket/x-1" 2>/dev/null
HL=$(git -C "$M" rev-parse origin/ticket/x-1); HN=$(git -C "$M" commit-tree -p "$HL" -m next "$HL^{tree}")
rm -f "$DROP/hook-ran"
( export HARNESS="$HJ"; unset PROJECT; . "$HJ/bin/lib/hold-push.sh"; hold_push - - "$M" origin "$HN" ticket/x-1 "$HL" ) > "$T/hp.log" 2>&1
eq "$?" 0 "C hold_push: rc ($(cat "$T/hp.log"))"
eq "$(git -C "$T/origin.git" rev-parse ticket/x-1)" "$HN" "C hold_push: the push reached origin"
[ ! -e "$DROP/hook-ran" ] && ok || bad "C hold_push: git hooks ran: $(sort -u "$DROP/hook-ran" | tr '\n' ' ')"
eq "$(git -C "$T/machine" worktree list | wc -l | tr -d ' ')" 1 "rebase-job: worktrees left"

[ ! -e "$DROP/curl-called" ] && ok || bad "a curl call was made: $(cat "$DROP/curl-called")"
eq "$(find "$TMPDIR" -mindepth 1 -maxdepth 1 ! -name "harness-lanes-*" | wc -l | tr -d ' ')" 0 "temp files left: $(ls "$TMPDIR")"
echo "pr-code-callers.bh-11957: $PASS passed, $FAIL failed, $SKIP skipped"
[ "$FAIL" = 0 ]
