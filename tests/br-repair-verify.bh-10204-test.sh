#!/bin/bash
# tests/br-repair-verify.bh-10204-test.sh — BH-10204: the blocked-resolver fix
# round verifies with bin/verify-repair.sh (the tied tests), stores the failed
# list of the earlier head, and names the wrapper in the agent prompt.
#
#   B1 brrv_failed_list merges the BH-9472 repro list and a CI log tail with a
#      vitest and a playwright line; nothing listed -> no file
#   B2 brrv_unit runs the wrapper with --failed and prints `UNIT_EXIT: 0`
#   B3 the wrapper could not run (rc 3) -> rc 1, no UNIT_EXIT (the caller runs full)
#   B4 REPAIR_SELECT=0 -> rc 1 and no list, no prompt note
#   B5 the fragment's function names do not collide with the driver's
#   B6 the REAL unit step of br_fix_round (lifted from the driver) calls
#      brrv_unit, and falls back to the whole suite when it returns 1
#   B7 brrv_prompt_note names the wrapper, the base and the failed list; the
#      driver adds it to the prompt
#   B8 (r2) the fix-agent env holds HARNESS_REPAIR_ROUND=1 through gienv, and
#      the agent call line keeps main's text
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
unset REPAIR_SELECT VERIFY_REPAIR_TIMEOUT_S TEST_SELECT_NODE
NOW=1795651200
export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.com GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.com
export GIT_AUTHOR_DATE="2026-11-26T10:00:00Z" GIT_COMMITTER_DATE="2026-11-26T10:00:00Z" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
FRAG=bin/blocked-resolver.d/bh-10204-repair-verify.sh

H="$T/h"; ST="$T/state"; mkdir -p "$H/state" "$ST/px" "$T/fakebin"
for f in bin/verify-repair.sh bin/lib/lane-gate.sh "$FRAG"; do
  scratch_install_closure "$f" "$H" > /dev/null || bad "setup: cannot install $f"
done
rm -f "$H/bin/lib/ci-env.sh" "$H/bin/lib/pg-test.sh"
mkdir -p "$H/catalog/lanes.d"; cp "$DIR/catalog/lanes.d/_lib.repair-tests.json" "$H/catalog/lanes.d/"
HARNESS_TEST_SANDBOX=1 "$DIR/bin/lanes-build.sh" --root "$DIR" > "$T/lanes.json" 2>/dev/null && ok || bad "setup: lanes registry"
export LANE_REGISTRY="$T/lanes.json" LANE_GATE_NOW="$NOW"
printf '{"fetched_at":%s,"values":{},"seeded":{}}\n' "$NOW" > "$H/state/settings-cache.json"
printf '#!/bin/bash\nprintf "%%s\\n" "npm $*" >> "%s/npm.log"\nexit "${STUB_RC:-0}"\n' "$T" > "$T/fakebin/npm"; chmod +x "$T/fakebin/npm"

# The fix-round worktree: a project with a map; the repair changed src/a.ts.
WT="$T/wt"; mkdir -p "$WT"; git -C "$WT" init -q -b main
mkdir -p "$WT/src" "$WT/tests" "$WT/e2e" "$WT/node_modules"
printf 'node_modules\n' > "$WT/.gitignore"
printf '{"scripts":{"test:unit":"vitest run"}}\n' > "$WT/package.json"
printf '{"src/a.ts":["tests/a.test.ts"]}\n' > "$WT/tests/impact-map.json"
for f in src/a.ts tests/a.test.ts tests/b.test.ts tests/c.test.ts e2e/x.spec.ts; do echo 1 > "$WT/$f"; done
git -C "$WT" add -A; git -C "$WT" -c commit.gpgsign=false commit -qm base; LEASE=$(git -C "$WT" rev-parse HEAD)
echo 2 > "$WT/src/a.ts"; git -C "$WT" -c commit.gpgsign=false commit -qam fix

# B1 the failed list.
printf 'head %s\nfile tests/b.test.ts\nfile ../escape.test.ts\n' "$LEASE" > "$ST/px/ck1.repro.txt"
CILOG=$' FAIL  tests/c.test.ts > breaks\n  ✘  1 [chromium] › e2e/x.spec.ts:3:1 › logs in (1.0s)\n FAIL  tests/absent.test.ts > x'
OUT=$(env PATH="$T/fakebin:$PATH" H="$H" HARNESS="$H" ST="$ST" PROJECT=px bash --norc -c 'set -uo pipefail; . "$H/'"$FRAG"'"; brrv_failed_list px ck1 "$0" "$1"; cat "$ST/px/ck1.failed-tests.txt"' "$WT" "$CILOG" 2>&1)
[ "$OUT" = $'e2e/x.spec.ts\ntests/b.test.ts\ntests/c.test.ts' ] && ok || bad "B1 failed list: [$OUT]"
rm -f "$ST/px/ck2.repro.txt"
env H="$H" HARNESS="$H" ST="$ST" PROJECT=px bash --norc -c '. "$H/'"$FRAG"'"; brrv_failed_list px ck2 "$0" ""' "$WT" >/dev/null 2>&1
[ ! -e "$ST/px/ck2.failed-tests.txt" ] && ok || bad "B1 nothing listed must write no file"

# B2 brrv_unit runs the wrapper with --failed; the tied tests run, not the whole suite.
: > "$T/npm.log"
OUT=$(env PATH="$T/fakebin:$PATH" H="$H" HARNESS="$H" ST="$ST" PROJECT=px TMPDIR="$T" bash --norc -c '. "$H/'"$FRAG"'"; brrv_unit "$0" "$1" px ck1 600; echo "rc=$?"' "$WT" "$LEASE" 2>&1)
[ "$(tail -n 2 <<<"$OUT")" = $'UNIT_EXIT: 0\nrc=0' ] && ok || bad "B2 UNIT_EXIT/rc: $OUT"
[ "$(cat "$T/npm.log")" = "npm run test:unit -- tests/a.test.ts tests/b.test.ts tests/c.test.ts" ] && ok || bad "B2 argv: $(cat "$T/npm.log") / $OUT"
grep -qxF "verify-repair: base ${LEASE:0:12}, failed list 3 path(s)" <<<"$OUT" && ok || bad "B2 base/failed line: $OUT"
grep -qxF 'verify-repair: e2e spec left to CI: e2e/x.spec.ts' <<<"$OUT" && ok || bad "B2 e2e line: $OUT"
: > "$T/npm.log"
OUT=$(env PATH="$T/fakebin:$PATH" H="$H" HARNESS="$H" ST="$ST" PROJECT=px TMPDIR="$T" STUB_RC=1 bash --norc -c '. "$H/'"$FRAG"'"; brrv_unit "$0" "$1" px ck1 600; echo "rc=$?"' "$WT" "$LEASE" 2>&1)
grep -qx 'UNIT_EXIT: 1' <<<"$OUT" && grep -qx 'rc=0' <<<"$OUT" && ok || bad "B2 red: $OUT"

# B2b (r3) the kill grace is the knob, never a literal: the 6th argument (the
# driver's vkg), else FRC_KILL_GRACE (row lane.fix-round-claim.FIX_ROUND_KILL_GRACE_S).
mkdir -p "$T/tobin"
printf '#!/bin/bash\nprintf "%%s %%s\\n" "$1" "$2" >> "%s/timeout.log"\nshift 3; exec "$@"\n' "$T" > "$T/tobin/timeout"; chmod +x "$T/tobin/timeout"
: > "$T/timeout.log"
env PATH="$T/tobin:$T/fakebin:$PATH" H="$H" HARNESS="$H" ST="$ST" PROJECT=px TMPDIR="$T" bash --norc -c '. "$H/'"$FRAG"'"; brrv_unit "$0" "$1" px ck1 600 7' "$WT" "$LEASE" >/dev/null 2>&1
[ "$(head -n 1 "$T/timeout.log")" = "-k 7" ] && ok || bad "B2b the 6th argument must set the kill grace: [$(cat "$T/timeout.log")]"
: > "$T/timeout.log"
env PATH="$T/tobin:$T/fakebin:$PATH" H="$H" HARNESS="$H" ST="$ST" PROJECT=px TMPDIR="$T" FRC_KILL_GRACE=9 bash --norc -c '. "$H/'"$FRAG"'"; brrv_unit "$0" "$1" px ck1 600' "$WT" "$LEASE" >/dev/null 2>&1
[ "$(head -n 1 "$T/timeout.log")" = "-k 9" ] && ok || bad "B2b no argument must read FRC_KILL_GRACE: [$(cat "$T/timeout.log")]"
! grep -qE 'timeout -k [0-9]' "$DIR/$FRAG" && ok || bad "B2b the fragment holds a literal kill grace"

# B3 the wrapper could not run -> rc 1, no UNIT_EXIT line.
mv "$WT/package.json" "$T/pkg.save"; printf '{"scripts":{"lint":"x"}}\n' > "$WT/package.json"
OUT=$(env PATH="$T/fakebin:$PATH" H="$H" HARNESS="$H" ST="$ST" PROJECT=px TMPDIR="$T" bash --norc -c '. "$H/'"$FRAG"'"; brrv_unit "$0" "$1" px ck1 600; echo "rc=$?"' "$WT" "$LEASE" 2>&1)
grep -qx 'rc=1' <<<"$OUT" && ! grep -q '^UNIT_EXIT' <<<"$OUT" && ok || bad "B3: $OUT"
mv "$T/pkg.save" "$WT/package.json"

# B4 REPAIR_SELECT=0: no list, no note, rc 1.
OUT=$(env PATH="$T/fakebin:$PATH" H="$H" HARNESS="$H" ST="$ST" PROJECT=px TMPDIR="$T" REPAIR_SELECT=0 bash --norc -c '. "$H/'"$FRAG"'"; brrv_failed_list px ck4 "$0" " FAIL  tests/c.test.ts > x"; [ -e "$ST/px/ck4.failed-tests.txt" ] && echo LIST; printf "[%s]" "$(brrv_prompt_note px ck4 abc)"; brrv_unit "$0" "$1" px ck4 600; echo "rc=$?"' "$WT" "$LEASE" 2>&1)
[ "$OUT" = $'[]rc=1' ] && ok || bad "B4 REPAIR_SELECT=0: [$OUT]"

# B5 no name collides with the driver or another fragment.
for fn in $(sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)() {.*/\1/p' "$DIR/$FRAG"); do
  case "$fn" in brrv_*|_brrv_*) ok ;; *) bad "B5 $fn has no brrv_ prefix" ;; esac
  n=$(grep -c "^$fn() {" "$DIR/bin/blocked-resolver.sh" "$DIR"/bin/blocked-resolver.d/*.sh | awk -F: '{s+=$NF} END {print s+0}')
  [ "$n" = 1 ] && ok || bad "B5 $fn is defined $n times"
done

# B6 the REAL unit step of br_fix_round: the driver's `== unit ==` line through
# the `fi` that closes its if: the first arm calls the fragment's brrv_unit_step;
# with no fragment loaded the other arms run the whole unit suite, as before
# BH-10204 (a sandbox or box without the fragment keeps the old step, never 127).
awk '/^    echo "== unit =="$/{f=1; print; next} f{print} f&&/; fi$/{exit}' "$DIR/bin/blocked-resolver.sh" > "$T/unit-step.sh"
[ "$(wc -l < "$T/unit-step.sh" | tr -d ' ')" = 6 ] && ok || bad "B6 could not lift the unit step: $(cat "$T/unit-step.sh")"
sed -n 2p "$T/unit-step.sh" | grep -qF 'if command -v brrv_unit_step >/dev/null 2>&1; then brrv_unit_step "$wt" "${lease:-}" "$p" "$ck" "$vkg"' && ok || bad "B6 the driver's unit step does not call brrv_unit_step with its vkg first: $(cat "$T/unit-step.sh")"
grep -qF 'npm run test:unit' "$T/unit-step.sh" && ok || bad "B6 a missing fragment must run the whole unit suite: $(cat "$T/unit-step.sh")"
grep -qF 'elif brrv_unit "$wt" "$base" "$p" "$ck" "$(brvb_left 2>/dev/null || echo 1800)" "$vkg"' "$DIR/$FRAG" && ok || bad "B6 brrv_unit_step must pass its vkg kill grace to brrv_unit"
unit_step() { # unit_step [env...] — the lifted step with the driver's locals; NOFRAG=1 skips the fragment
  : > "$T/npm.log"
  env PATH="$T/fakebin:$PATH" H="$H" HARNESS="$H" ST="$ST" PROJECT=px TMPDIR="$T" wt="${UWT:-$WT}" lease="$LEASE" p=px ck=ck1 vkg=5 "$@" \
    bash --norc -c 'set -uo pipefail; vleft=""; [ "${NOFRAG:-0}" = 1 ] || . "$H/'"$FRAG"'"; [ -n "${SPENT:-}" ] && brvb_spent() { return 0; }; . "$0"' "$T/unit-step.sh" 2>&1
}
OUT=$(unit_step)
[ "$(grep -c '^UNIT_EXIT:' <<<"$OUT")" = 1 ] && grep -qx 'UNIT_EXIT: 0' <<<"$OUT" && grep -qx '== unit ==' <<<"$OUT" && ok || bad "B6 one UNIT_EXIT: $OUT"
[ "$(cat "$T/npm.log")" = "npm run test:unit -- tests/a.test.ts tests/b.test.ts tests/c.test.ts" ] && ok || bad "B6 the step ran [$(cat "$T/npm.log")]"
OUT=$(unit_step REPAIR_SELECT=0)
[ "$(cat "$T/npm.log")" = "npm run test:unit" ] && grep -qx 'UNIT_EXIT: 0' <<<"$OUT" && ok || bad "B6 REPAIR_SELECT=0 must run the whole suite as before: [$(cat "$T/npm.log")] $OUT"
OUT=$(unit_step REPAIR_SELECT=0 STUB_RC=1)
grep -qx 'UNIT_EXIT: 1' <<<"$OUT" && ok || bad "B6 a red whole suite must be UNIT_EXIT: 1: $OUT"
# B6b the step still skips as before: a spent verify budget runs nothing.
OUT=$(unit_step SPENT=1)
[ ! -s "$T/npm.log" ] && grep -qx 'VERIFY_TIMEOUT: unit' <<<"$OUT" && ! grep -q '^UNIT_EXIT:' <<<"$OUT" && ok || bad "B6b spent budget: [$(cat "$T/npm.log")] $OUT"
# B6c the `npm test` and no-test-script arms, with selection off.
UWT2="$T/wt-test"; mkdir -p "$UWT2"; printf '{"scripts":{"test":"jest"}}\n' > "$UWT2/package.json"
OUT=$(UWT="$UWT2" unit_step REPAIR_SELECT=0)
[ "$(cat "$T/npm.log")" = "npm test" ] && grep -qx 'UNIT_EXIT: 0' <<<"$OUT" && ok || bad "B6c npm test arm: [$(cat "$T/npm.log")] $OUT"
printf '{"scripts":{"lint":"eslint"}}\n' > "$UWT2/package.json"
OUT=$(UWT="$UWT2" unit_step REPAIR_SELECT=0)
[ ! -s "$T/npm.log" ] && grep -qx 'UNIT_EXIT: no-test-script' <<<"$OUT" && ok || bad "B6c no-test-script arm: [$(cat "$T/npm.log")] $OUT"
# B6d no fragment on the box: the whole unit suite runs, as before BH-10204,
# and its exit is the record (green and red), never a silent skip.
OUT=$(unit_step NOFRAG=1)
[ "$(cat "$T/npm.log")" = "npm run test:unit" ] && [ "$(grep -c '^UNIT_EXIT:' <<<"$OUT")" = 1 ] && grep -qx 'UNIT_EXIT: 0' <<<"$OUT" && ok || bad "B6d no fragment must run the whole suite: [$(cat "$T/npm.log")] $OUT"
OUT=$(unit_step NOFRAG=1 STUB_RC=1)
grep -qx 'UNIT_EXIT: 1' <<<"$OUT" && ok || bad "B6d no fragment, red whole suite must be UNIT_EXIT: 1: $OUT"
OUT=$(unit_step NOFRAG=1 SPENT=1)
[ ! -s "$T/npm.log" ] && grep -qx 'VERIFY_TIMEOUT: unit' <<<"$OUT" && ok || bad "B6d no fragment, spent budget: [$(cat "$T/npm.log")] $OUT"

# B7 the prompt note and the driver's call sites.
NOTE=$(env H="$H" HARNESS="$H" ST="$ST" PROJECT=px bash --norc -c '. "$H/'"$FRAG"'"; brrv_prompt_note px ck1 "$0"' "$LEASE")
case "$NOTE" in *"\"$H/bin/verify-repair.sh\" --repo . --base $LEASE --failed $ST/px/ck1.failed-tests.txt."*) ok ;; *) bad "B7 note: [$NOTE]" ;; esac
case "$NOTE" in *'Never run the whole suite'*) ok ;; *) bad "B7 note lacks the never sentence: [$NOTE]" ;; esac
BODY=$(awk '/^br_fix_round\(\) \{/{f=1} f{print} f&&/^}$/{exit}' "$DIR/bin/blocked-resolver.sh")
grep -qF 'brrv_round_arm "$p" "$ck" "${lease:-}"' <<<"$BODY" && ok || bad "B7 br_fix_round does not call brrv_round_arm"
grep -qF 'brrv_failed_list "$p" "$ck" "$wt" "${cilog:-}"' <<<"$BODY" && ok || bad "B7 br_fix_round does not write the failed list"
grep -qF 'brrv_unit_step "$wt"' <<<"$BODY" && ok || bad "B7 br_fix_round does not call brrv_unit_step"

# B8 the fix-agent env holds HARNESS_REPAIR_ROUND=1 and the prompt holds the
# note, both through brrv_round_arm, called on its own line after the prompt is
# built and before the agent call; the agent call line itself is not edited
# (open PR #10070 rewrites it), so it carries no BH-10204 text.
ARMLINE=$(grep -nF 'brrv_round_arm "$p"' <<<"$BODY" | head -1)
PROMPTLINE=$(grep -nF 'prompt="FIX ROUND on an open pull request.' <<<"$BODY" | head -1)
CALLLINE=$(grep -nF '"$H/bin/agent-call.sh" execute' <<<"$BODY" | head -1)
[ -n "$ARMLINE" ] && [ -n "$CALLLINE" ] && [ -n "$PROMPTLINE" ] \
  && [ "${PROMPTLINE%%:*}" -lt "${ARMLINE%%:*}" ] && [ "${ARMLINE%%:*}" -lt "${CALLLINE%%:*}" ] && ok \
  || bad "B8 brrv_round_arm must sit after the prompt and before the agent call [${PROMPTLINE%%:*}] [$ARMLINE] [$CALLLINE]"
case "${CALLLINE#*:}" in
  *'env ${gienv[@]+"${gienv[@]}"} '*) ok ;; *) bad "B8 the agent call no longer expands gienv: [$CALLLINE]" ;; esac
case "${CALLLINE#*:}" in *HARNESS_REPAIR_ROUND*) bad "B8 the agent call line must stay main's text: [$CALLLINE]" ;; *) ok ;; esac
# Drive the real arm line inside a function scope like br_fix_round, then the call's env expansion.
printf 'set -u\n. "$H/%s"\nf() {\n  local p=px ck=ck1 lease=%s prompt="BASE PROMPT" gienv=()\n%s\n  printf "%%s\\n" "$prompt" > "$T/prompt.txt"\n  env ${gienv[@]+"${gienv[@]}"} sh -c %s\n}\nf\n' \
  "$FRAG" "$LEASE" "${ARMLINE#*:}" "'printf %s \"\${HARNESS_REPAIR_ROUND:-unset}\"'" > "$T/gienv.sh"
GOT=$(env -u HARNESS_REPAIR_ROUND H="$H" HARNESS="$H" ST="$ST" T="$T" PROJECT=px bash --norc "$T/gienv.sh" 2>&1)
[ "$GOT" = 1 ] && ok || bad "B8 the fix-agent env does not hold HARNESS_REPAIR_ROUND=1: [$GOT]"
[ "$(head -1 "$T/prompt.txt")" = "BASE PROMPT" ] && grep -qF "VERIFY THE REPAIR WITH THE TIED TESTS (BH-10204)" "$T/prompt.txt" && ok || bad "B8 the prompt does not end with the note: [$(cat "$T/prompt.txt")]"

echo "br-repair-verify.bh-10204: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
