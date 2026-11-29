#!/bin/bash
# tests/gate-impacted-project.bh-10204-test.sh — BH-10204 T10: bin/gate.sh
# --impacted on a PROJECT directory (no bin/test-impact.sh) prints the test plan
# of the real bin/lib/test-select.sh and runs nothing.
#
# The gate and the selector are copies in $T/h/bin (gate.sh, lib/test-select.sh),
# so SELF_DIR/lib/test-select.sh is the real selector. The remote gate and
# test-impact are stubs, through REMOTE_GATE_BIN and GATE_IMPACT_BIN.
#
#   G1  an uncommitted mapped change: `selected` and tests/a.test.ts, exit 0,
#       the run line; git status and the stash list are unchanged
#   G2  an untracked unmapped source file: `all: `, exit 0
#   G3  a dir with an executable bin/test-impact.sh still uses GATE_IMPACT_BIN
#   G4  a bad dir is rc 2
#   G5  GATE_BASH that reports bash 3 is rc 125 and the bash-4 message
#   G6  --local on a project dir is rc 2 and the run line
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/gate-impacted-project.bh-10204-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }

mkdir -p "$T/h" "$T/tmp" "$T/stub" "$T/out"
export TMPDIR="$T/tmp"
scratch_install_closure bin/gate.sh "$T/h" > /dev/null || { echo "FAIL install gate.sh"; exit 1; }
scratch_install_closure bin/lib/test-select.sh "$T/h" > /dev/null || { echo "FAIL install test-select.sh"; exit 1; }
GATE="$T/h/bin/gate.sh"
gate() {
  if command -v timeout > /dev/null 2>&1; then timeout 30 "$GATE" "$@"; else "$GATE" "$@"; fi
}

cat > "$T/stub/remote" <<'EOF'
#!/bin/bash
echo "$*" > "$STUB_OUT/remote.argv"
exit 0
EOF
cat > "$T/stub/impact" <<'EOF'
#!/bin/bash
echo "$*" > "$STUB_OUT/impact.argv"
echo tests/x-test.sh
EOF
printf '#!/bin/sh\necho 3\n' > "$T/stub/bash3"
chmod +x "$T/stub/"*
export STUB_OUT="$T/out" REMOTE_GATE_BIN="$T/stub/remote" GATE_IMPACT_BIN="$T/stub/impact"
unset GATE_BASH GATE_LOCAL_BIN

# The fixture project: base on main, one feature commit, then a working-tree
# change. tests/impact-map.json maps src/a.ts to tests/a.test.ts.
P="$T/proj"
mkdir -p "$P/src" "$P/tests" "$P/docs"
g() { git -C "$P" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false "$@"; }
printf '{"src/a.ts":["tests/a.test.ts"]}\n' > "$P/tests/impact-map.json"
echo 'export const a = 1;' > "$P/src/a.ts"
echo 'import { a } from "../src/a";' > "$P/tests/a.test.ts"
echo 'notes' > "$P/docs/notes.md"
g init -q -b main && g add -A && g commit -qm base && g update-ref refs/remotes/origin/main HEAD
g checkout -q -b feature
echo 'notes 2' > "$P/docs/notes.md"; g commit -qam feature
echo 'export const a = 2;' > "$P/src/a.ts"   # uncommitted
st_before=$(g status --porcelain); stash_before=$(g stash list)
head_before=$(g rev-parse HEAD); refs_before=$(g for-each-ref)

echo "G1 an uncommitted mapped change selects its test"
gate --impacted "$P" > "$T/out/o" 2> "$T/out/e"; rc=$?
o=$(cat "$T/out/o")
[ "$rc" = 0 ] && ok "G1 rc 0" || bad "G1 rc $rc: $(cat "$T/out/e")"
case "$o" in "gate: plan for $P (base "*"): selected 1 test file(s): "*) ok "G1 plan line says selected" ;;
  *) bad "G1 plan line: $o" ;; esac
grep -qx 'tests/a.test.ts' "$T/out/o" && ok "G1 lists tests/a.test.ts" || bad "G1 no tests/a.test.ts line: $o"
grep -qx "gate: run it with: bin/verify-repair.sh --repo $P --base $(g merge-base origin/main HEAD)" "$T/out/o" \
  && ok "G1 run line with the merge-base" || bad "G1 run line: $o"
[ "$(g status --porcelain)" = "$st_before" ] && ok "G1 git status unchanged" || bad "G1 git status changed: $(g status --porcelain)"
[ "$(g stash list)" = "$stash_before" ] && ok "G1 stash list unchanged" || bad "G1 stash list changed"
[ "$(g rev-parse HEAD)" = "$head_before" ] && [ "$(g for-each-ref)" = "$refs_before" ] \
  && ok "G1 HEAD and refs unchanged" || bad "G1 HEAD or refs changed"
[ ! -f "$T/out/remote.argv" ] && [ ! -f "$T/out/impact.argv" ] \
  && ok "G1 no remote gate, no test-impact" || bad "G1 a stub ran"
left=$(find "$T/tmp" -mindepth 1 | wc -l | tr -d ' ')
[ "$left" = 0 ] && ok "G1 no temp file left" || bad "G1 $left temp entries left"

echo "G2 an unmapped source change plans all"
echo 'export const b = 1;' > "$P/src/b.ts"   # untracked, no map entry, no test
gate --impacted --base origin/main "$P" > "$T/out/o" 2> "$T/out/e"; rc=$?
o=$(cat "$T/out/o")
[ "$rc" = 0 ] && ok "G2 rc 0" || bad "G2 rc $rc: $(cat "$T/out/e")"
case "$o" in "gate: plan for $P (base "*"): all: "*) ok "G2 plan line says all" ;; *) bad "G2 plan line: $o" ;; esac
case "$o" in *"gate: run it with: bin/verify-repair.sh --repo $P --base "*) ok "G2 run line" ;; *) bad "G2 no run line: $o" ;; esac
rm -f "$P/src/b.ts"

echo "G3 a harness tree still uses GATE_IMPACT_BIN"
H="$T/harn"
mkdir -p "$H/bin" "$H/tests"
printf '#!/bin/bash\nexit 0\n' > "$H/bin/test-impact.sh"; chmod +x "$H/bin/test-impact.sh"
echo 'echo x' > "$H/bin/x.sh"; printf '#!/bin/bash\n' > "$H/tests/x-test.sh"
echo '{}' > "$H/package.json"
gh() { git -C "$H" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false "$@"; }
gh init -q -b main && gh add -A && gh commit -qm base && gh update-ref refs/remotes/origin/main HEAD
echo 'echo x2' > "$H/bin/x.sh"
gate --impacted "$H" > "$T/out/o" 2> "$T/out/e"; rc=$?
[ "$rc" = 0 ] && ok "G3 rc 0" || bad "G3 rc $rc: $(cat "$T/out/e")"
case "$(cat "$T/out/impact.argv" 2>/dev/null)" in "select --root $H --map-only --changed "*) ok "G3 GATE_IMPACT_BIN called" ;;
  *) bad "G3 impact argv '$(cat "$T/out/impact.argv" 2>/dev/null)'" ;; esac
[ "$(cat "$T/out/remote.argv" 2>/dev/null)" = "$H tests/x-test.sh" ] \
  && ok "G3 remote gate gets the suite" || bad "G3 remote argv '$(cat "$T/out/remote.argv" 2>/dev/null)'"
rm -f "$T/out/impact.argv" "$T/out/remote.argv"

echo "G4 a bad dir"
gate --impacted "$T/no-such-dir" > /dev/null 2>&1; rc=$?
[ "$rc" = 2 ] && ok "G4 rc 2" || bad "G4 rc $rc, want 2"

echo "G5 no bash 4+"
GATE_BASH="$T/stub/bash3" gate --impacted "$P" > "$T/out/o" 2> "$T/out/e"; rc=$?
[ "$rc" = 125 ] && ok "G5 rc 125" || bad "G5 rc $rc, want 125"
grep -q 'gate: --impacted needs bash 4+ for the project selector' "$T/out/e" \
  && ok "G5 bash-4 message" || bad "G5 stderr: $(cat "$T/out/e")"
grep -q 'plan for' "$T/out/o" && bad "G5 printed a plan" || ok "G5 printed no plan"

echo "G6 --local on a project dir"
for args in "--local" "--impacted --local"; do
  # shellcheck disable=SC2086 # the flags split on purpose
  gate $args "$P" > "$T/out/o" 2> "$T/out/e"; rc=$?
  [ "$rc" = 2 ] && ok "G6 '$args' rc 2" || bad "G6 '$args' rc $rc, want 2"
  grep -q "gate: run it with: bin/verify-repair.sh --repo $P --base " "$T/out/e" \
    && ok "G6 '$args' prints the run line" || bad "G6 '$args' stderr: $(cat "$T/out/e")"
done
[ ! -f "$T/out/remote.argv" ] && ok "G6 ran nothing" || bad "G6 the remote gate ran"
[ "$(g status --porcelain)" = "$st_before" ] && [ "$(g stash list)" = "$stash_before" ] \
  && ok "G* the fixture tree is unchanged at the end" || bad "G* the fixture tree changed"

echo "PASS $PASS FAIL $FAIL"
[ "$FAIL" = 0 ]
