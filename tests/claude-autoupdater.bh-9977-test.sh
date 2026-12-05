#!/bin/bash
# tests/claude-autoupdater.bh-9977-test.sh — BH-9977 item 2: while the claude
# pin is on (claude_cli.pin.enabled=1), the Claude Code auto-updater is off on
# every box and in the pool image. The switch is the managed-settings drop-in
# file 50-harness-cli-pin.json = {"env":{"DISABLE_AUTOUPDATER":"1"}}, so
# ~/.claude/settings.json stays byte-equal to rules/settings.json (the
# rules-drift check). Pin off: no file.
#
#   A1 ccp_autoupdater_apply on  -> the file holds .env.DISABLE_AUTOUPDATER "1", mode 644, "added"
#   A2 ccp_autoupdater_apply off -> the file is gone, "removed"
#   A3 a second apply on         -> "unchanged"; a write failure -> rc 1, old state kept
#   A4 bin/update-runners.sh `# >>> claude autoupdater (BH-9977)` block, as
#      shipped, real jobs client + lib against a fake worker: pin on -> file
#      present + one log line; pin off -> absent; worker down after an on
#      read -> kept
#   A5 bin/bootstrap-machine.sh block, under set -euo pipefail: pin on ->
#      present; pin off -> absent; the line after the block runs
#   A6 bin/fly-image-build.sh: pin on -> deploy argv carries
#      CLAUDE_DISABLE_AUTOUPDATER=1; pin off -> =0
#   A7 fly/Dockerfile `# >>> claude-autoupdater` RUN against a scratch dir:
#      arg 1 -> the file present; arg 0 -> absent
# Zero network, zero vendor calls: the worker and fly are file-backed fakes.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/claude-autoupdater.bh-9977-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/claude-cli-pin-fakes.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "FAIL: jq missing"; exit 1; }
FILE=50-harness-cli-pin.json

block() { # block <file> <open marker line> <close marker prefix>
  awk -v o="$2" -v c="$3" 'index($0,o)==1{f=1} f{print} f&&index($0,c)==1{exit}' "$1"
}
mode_of() { stat -c %a "$1" 2>/dev/null; }
dis_val() { jq -r '.env.DISABLE_AUTOUPDATER // empty' "$1" 2>/dev/null; }

# --- A1-A3: the lib -----------------------------------------------------------
lib_run() { # lib_run <args...> -> OUT, RC (lib sourced without a jobs client)
  OUT=$(env -i PATH=/usr/bin:/bin HARNESS="$T/libh" bash -c '. "$1/bin/lib/claude-cli-pin.sh" >/dev/null 2>&1 || exit 9; shift; ccp_autoupdater_apply "$@"' _ "$DIR" "$@" 2>&1); RC=$?
}
MD="$T/a1/managed-settings.d"
lib_run on "$MD"
[ "$RC" = 0 ] && [ "$OUT" = added ] && ok || bad "A1 apply on: rc $RC out '$OUT'"
[ "$(dis_val "$MD/$FILE")" = 1 ] && ok || bad "A1 the file does not hold .env.DISABLE_AUTOUPDATER \"1\": $(cat "$MD/$FILE" 2>&1)"
[ "$(mode_of "$MD/$FILE")" = 644 ] && ok || bad "A1 mode $(mode_of "$MD/$FILE"), want 644"
[ "$(find "$MD" -mindepth 1 | wc -l)" = 1 ] && ok || bad "A1 a temp file is left: $(ls -A "$MD")"
echo "A1 done"

lib_run on "$MD"
[ "$RC" = 0 ] && [ "$OUT" = unchanged ] && ok || bad "A3 second apply on: rc $RC out '$OUT'"
printf '{"env":{"DISABLE_AUTOUPDATER":"0"}}\n' > "$MD/$FILE"
lib_run on "$MD"
[ "$OUT" = added ] && [ "$(dis_val "$MD/$FILE")" = 1 ] && ok || bad "A3 other bytes must be rewritten: out '$OUT', $(cat "$MD/$FILE")"
RO="$T/a3ro"; mkdir -p "$RO"; printf 'x' > "$RO/blocker"
lib_run on "$RO/blocker/sub"
[ "$RC" = 1 ] && ok || bad "A3 a write failure must be rc 1, got rc $RC out '$OUT'"
lib_run sideways "$MD"
[ "$RC" = 1 ] && [ -f "$MD/$FILE" ] && ok || bad "A3 an unknown mode must be rc 1 and touch nothing: rc $RC"
echo "A3 done"

lib_run off "$MD"
[ "$RC" = 0 ] && [ "$OUT" = removed ] && [ ! -e "$MD/$FILE" ] && ok || bad "A2 apply off: rc $RC out '$OUT', file $(ls -A "$MD")"
lib_run off "$MD"
[ "$RC" = 0 ] && [ "$OUT" = unchanged ] && ok || bad "A2 second apply off: rc $RC out '$OUT'"
echo "A2 done"

# --- shared box case for A4/A5 -------------------------------------------------
new_case() {
  C="$T/$1"; mkdir -p "$C/logs" "$C/state" "$C/env"
  scratch_install_closure bin/lib/claude-cli-pin.sh "$C" >/dev/null || bad "$1: closure"
  scratch_install_closure bin/jobs-client.sh "$C" >/dev/null || bad "$1: closure"
  ccpf_new "$C/f"
  MD="$C/etc/claude-code/managed-settings.d"
}
box_env() { # the env both blocks run under
  printf '%s\n' PATH="$C/f/fakebin:/usr/bin:/bin" HOME="$C" HARNESS="$C" JOBS_URL=https://jobs.test \
    HARNESS_SECRET=tok-fixture-bh9977 CCPF_W="$C/f/w" JOBS_RETRY_SLEEP=0 JOBS_SETTINGS_CACHE_S=0 \
    CLAUDE_MANAGED_DIR="$MD"
}

# --- A4: update-runners block -------------------------------------------------
UR="$DIR/bin/update-runners.sh"
URB=$(block "$UR" '# >>> claude autoupdater (BH-9977)' '# <<< claude autoupdater')
[ -n "$URB" ] && ok || bad "A4 no '# >>> claude autoupdater (BH-9977)' block in update-runners.sh"
grep -q '^CLAUDE_MANAGED_DIR=.*/etc/claude-code/managed-settings.d' "$UR" && ok || bad "A4 update-runners does not set CLAUDE_MANAGED_DIR=/etc/claude-code/managed-settings.d"
sl=$(grep -n 'settings.json applied from repo' "$UR" | head -1 | cut -d: -f1)
al=$(grep -n '^# >>> claude autoupdater (BH-9977)' "$UR" | head -1 | cut -d: -f1)
[ -n "$sl" ] && [ -n "$al" ] && [ "$al" -gt "$sl" ] && ok || bad "A4 the block (line $al) is not after the settings.json block (line $sl)"
run_ur() { # -> OUT, RC; the log is $C/ur.log
  printf 'STAMP() { date -u "+%%Y-%%m-%%d %%H:%%M:%%SZ"; }\nLOG="%s/ur.log"; H="%s"; CHECKOUT="%s/nocheckout"\n%s\necho AFTER\n' \
    "$C" "$C" "$C" "$URB" > "$C/ur-block.sh"
  mapfile -t E < <(box_env)
  OUT=$(env -i "${E[@]}" bash -c 'set -uo pipefail; . "$1"' _ "$C/ur-block.sh" 2>&1); RC=$?
}
new_case a4on; ccpf_set "$C/f" claude_cli.pin.enabled 1
run_ur
[ "$RC" = 0 ] && [ "$OUT" = AFTER ] && ok || bad "A4 pin on: rc $RC out '$OUT'"
[ "$(dis_val "$MD/$FILE")" = 1 ] && ok || bad "A4 pin on: no drop-in file: $(ls -A "$MD" 2>&1)"
[ "$(grep -c 'claude autoupdater: added' "$C/ur.log" 2>/dev/null)" = 1 ] && ok || bad "A4 pin on: want one 'added' log line: $(cat "$C/ur.log" 2>&1)"
# worker down after an on read: the box stays frozen
touch "$C/f/w/down"
run_ur
[ "$(dis_val "$MD/$FILE")" = 1 ] && ok || bad "A4 worker down after an on read: the file must be kept: $(ls -A "$MD" 2>&1)"
[ "$(grep -c 'claude autoupdater:' "$C/ur.log")" = 1 ] && ok || bad "A4 worker down: no new log line expected: $(cat "$C/ur.log")"
# pin back to off: removed
rm -f "$C/f/w/down"; ccpf_set "$C/f" claude_cli.pin.enabled 0
run_ur
[ ! -e "$MD/$FILE" ] && ok || bad "A4 pin off after on: the file must be removed"
grep -q 'claude autoupdater: removed' "$C/ur.log" && ok || bad "A4 pin off: no 'removed' log line: $(cat "$C/ur.log")"
new_case a4off; ccpf_set "$C/f" claude_cli.pin.enabled 0
run_ur
[ "$RC" = 0 ] && [ "$OUT" = AFTER ] && [ ! -e "$MD/$FILE" ] && ok || bad "A4 pin off: rc $RC out '$OUT', file $(ls -A "$MD" 2>&1)"
[ ! -s "$C/ur.log" ] && ok || bad "A4 pin off, nothing to do: want no log line: $(cat "$C/ur.log")"
new_case a4down; touch "$C/f/w/down"
run_ur
[ "$RC" = 0 ] && [ "$OUT" = AFTER ] && [ ! -e "$MD/$FILE" ] && ok || bad "A4 worker down, never on: want no file, rc $RC out '$OUT'"
echo "A4 done"

# --- A5: bootstrap block ------------------------------------------------------
BM="$DIR/bin/bootstrap-machine.sh"
BMB=$(block "$BM" '# >>> claude autoupdater (BH-9977)' '# <<< claude autoupdater')
[ -n "$BMB" ] && ok || bad "A5 no '# >>> claude autoupdater (BH-9977)' block in bootstrap-machine.sh"
pl=$(grep -n '^# <<< claude cli pin' "$BM" | head -1 | cut -d: -f1)
bl=$(grep -n '^# >>> claude autoupdater (BH-9977)' "$BM" | head -1 | cut -d: -f1)
[ -n "$pl" ] && [ -n "$bl" ] && [ "$bl" -gt "$pl" ] && ok || bad "A5 the block (line $bl) is not after the claude cli pin block (line $pl)"
run_bm() {
  printf '%s\necho AFTER\n' "$BMB" > "$C/bm-block.sh"
  mapfile -t E < <(box_env)
  OUT=$(env -i "${E[@]}" HERE="$C/bin" bash -c 'set -euo pipefail; . "$1"' _ "$C/bm-block.sh" 2>&1); RC=$?
}
new_case a5on; ccpf_set "$C/f" claude_cli.pin.enabled 1
run_bm
[ "$RC" = 0 ] && grep -q '^AFTER$' <<<"$OUT" && ok || bad "A5 pin on: rc $RC out '$OUT'"
[ "$(dis_val "$MD/$FILE")" = 1 ] && ok || bad "A5 pin on: no drop-in file"
new_case a5off; ccpf_set "$C/f" claude_cli.pin.enabled 0
run_bm
[ "$RC" = 0 ] && [ "$OUT" = AFTER ] && [ ! -e "$MD/$FILE" ] && ok || bad "A5 pin off: rc $RC out '$OUT', file $(ls -A "$MD" 2>&1)"
new_case a5fail; ccpf_set "$C/f" claude_cli.pin.enabled 1
mkdir -p "$C/etc"; printf x > "$C/etc/claude-code"   # the dir cannot be made
run_bm
[ "$RC" = 0 ] && grep -q '^AFTER$' <<<"$OUT" && grep -q '^WARN: claude autoupdater' <<<"$OUT" && ok || bad "A5 a write failure must WARN and go on: rc $RC out '$OUT'"
echo "A5 done"

# --- A6: fly-image-build build arg --------------------------------------------
FB="$T/fakebin"; mkdir -p "$FB"
cat > "$FB/fly" <<'STUB'
#!/bin/bash
case "$1 ${2:-}" in
  "apps list") echo "[{\"Name\":\"${STUB_APP:-builder-demo}\"}]" ;;
  "apps create") exit 0 ;;
  deploy*) echo "$*" >> "${DEPLOY_ARGS_SINK:-/dev/null}"
           echo "image: registry.fly.io/${STUB_APP:-builder-demo}:deployment-01TEST" ;;
esac
exit 0
STUB
printf '#!/bin/bash\nexit 1\n' > "$FB/gh"
printf '#!/bin/bash\nexit 0\n' > "$FB/npm"
printf '#!/bin/bash\n[ "$1" = --version ] && echo "2.1.200 (Claude Code)"\n' > "$FB/claude"
printf '#!/bin/bash\n[ "$1" = --version ] && echo "codex-cli 0.150.0"\n' > "$FB/codex"
cat > "$FB/curl" <<'CURL'
#!/bin/bash
URL="${!#}"; METHOD=GET
while [ $# -gt 0 ]; do case "$1" in -X) METHOD="$2"; shift 2 ;; *) shift ;; esac; done
case "$METHOD $URL" in
  "GET "*"/api/settings/bake."*) printf '{"setting":{"value":"1.0.0"}}\n200\n' ;;
  "GET "*"/api/settings/"*) k="${URL##*/api/settings/}"
    if [ -f "$ROWS/$k" ]; then printf '{"setting":{"value":"%s"}}\n200\n' "$(cat "$ROWS/$k")"
    else printf '{}\n404\n'; fi ;;
  *) printf '{}\n200\n' ;;
esac
CURL
chmod +x "$FB"/*
build_run() { # build_run <project> -> OUT, RC; argv in $H/deploy-args
  H=$(mktemp -d "$T/h-XXXXXX")
  mkdir -p "$H/state/fly" "$H/env" "$H/logs" "$H/flags" "$H/rows"
  printf 'HARNESS_SECRET=tok-fixture-bh9977\nJOBS_URL=https://jobs.test\n' > "$H/env/global.env"
  printf '2.1.280' > "$H/rows/cli.claude_code.version"
  printf '0.153.4' > "$H/rows/cli.codex.version"
  printf '%s' "$2" > "$H/rows/claude_cli.pin.enabled"
  printf '2.1.300' > "$H/rows/claude_cli.pinned_version"
  : > "$H/deploy-args"
  OUT=$(env -i PATH="$FB:/usr/bin:/bin" HOME="$T" HARNESS="$H" WARM_BAKE=0 FLY_ORG=stub-org ROWS="$H/rows" \
        JOBS_RETRY_SLEEP=0 JOBS_OVERLOAD_RETRIES=0 JOBS_SETTINGS_CACHE_S=0 \
        DEPLOY_ARGS_SINK="$H/deploy-args" STUB_APP="builder-$1" bash "$DIR/bin/fly-image-build.sh" "$1" 2>&1); RC=$?
}
dis_arg() { grep -oE -- "--build-arg CLAUDE_DISABLE_AUTOUPDATER=[^ ]*" "$H/deploy-args" | head -1 | cut -d= -f2; }
build_run a6on 1
[ "$RC" = 0 ] && [ "$(dis_arg)" = 1 ] && ok || bad "A6 pin on: want CLAUDE_DISABLE_AUTOUPDATER=1, got '$(dis_arg)' rc $RC: $OUT"
build_run a6off 0
[ "$RC" = 0 ] && [ "$(dis_arg)" = 0 ] && ok || bad "A6 pin off: want CLAUDE_DISABLE_AUTOUPDATER=0, got '$(dis_arg)' rc $RC: $OUT"
echo "A6 done"

# --- A7: the Dockerfile block -------------------------------------------------
DF="$DIR/fly/Dockerfile"
DFB=$(block "$DF" '# >>> claude-autoupdater' '# <<< claude-autoupdater')
[ -n "$DFB" ] && ok || bad "A7 no '# >>> claude-autoupdater' block in fly/Dockerfile"
grep -qx 'ARG CLAUDE_DISABLE_AUTOUPDATER=0' <<<"$DFB" && ok || bad "A7 the block must declare 'ARG CLAUDE_DISABLE_AUTOUPDATER=0'"
vl=$(grep -n '^# <<< cli-pin-verify' "$DF" | head -1 | cut -d: -f1)
dl=$(grep -n '^# >>> claude-autoupdater' "$DF" | head -1 | cut -d: -f1)
[ -n "$vl" ] && [ -n "$dl" ] && [ "$dl" -gt "$vl" ] && ok || bad "A7 the block (line $dl) is not after cli-pin-verify (line $vl)"
# The RUN, as the image shell sees it: from the RUN line on, "RUN " cut.
sed -n '/^RUN /,$p' <<<"$DFB" | grep -v '^# ' | sed '1s/^RUN //' > "$T/dfrun.sh"
grep -q DISABLE_AUTOUPDATER "$T/dfrun.sh" && ok || bad "A7 the extracted RUN does not look like the drop-in write: $(cat "$T/dfrun.sh")"
MD="$T/a7on/managed-settings.d"
OUT=$(env -i PATH=/usr/bin:/bin CLAUDE_DISABLE_AUTOUPDATER=1 CLAUDE_MANAGED_DIR="$MD" sh "$T/dfrun.sh" 2>&1); RC=$?
[ "$RC" = 0 ] && [ "$(dis_val "$MD/$FILE")" = 1 ] && [ "$(mode_of "$MD/$FILE")" = 644 ] && ok || bad "A7 arg 1: rc $RC out '$OUT', file $(cat "$MD/$FILE" 2>&1)"
# The image file and the box file are the same bytes.
LM="$T/a7lib"; lib_run on "$LM"
cmp -s "$MD/$FILE" "$LM/$FILE" && ok || bad "A7 the image file differs from the lib's file"
MD="$T/a7off/managed-settings.d"
OUT=$(env -i PATH=/usr/bin:/bin CLAUDE_DISABLE_AUTOUPDATER=0 CLAUDE_MANAGED_DIR="$MD" sh "$T/dfrun.sh" 2>&1); RC=$?
[ "$RC" = 0 ] && [ ! -e "$MD/$FILE" ] && ok || bad "A7 arg 0: rc $RC out '$OUT', file present"
echo "A7 done"

echo "claude-autoupdater.bh-9977-test: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
