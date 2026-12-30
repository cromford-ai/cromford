#!/bin/bash
# tests/soak-groups.bh-12035-test.sh — BH-12035: the new-test soak runs as a
# matrix. bin/soak-gate.sh --plan counts the groups, --group runs one of them,
# --judge is the fan-in in the required lint job. The pure functions are in
# bin/lib/soak-groups.sh.
#
#   P*  the plan: 0, 1, 6, 7 and 26 changed suites; its output file; it runs
#       no suite
#   G*  26 suites: the union of the groups is the selection, each suite once;
#       a red suite in each group in turn; a count mismatch; a bad --group
#   K*  the ci.soak.jobs row
#   J*  the judge table
#   B*  no new flag: the gate's output is what it was
#   W*  the workflow: needs, if, matrix; the three scripts taken from the
#       workflow and run; bin/ci-local-plan.py still runs the soak step
#
# Scratch repos and a fake settings client: 0 network.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/soak-groups.bh-12035-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
GATE="$DIR/bin/soak-gate.sh"
WF="${SG_WORKFLOW:-$DIR/.github/workflows/harness-ci.yml}"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: soak-groups: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: got [$2] want [$3]"; }
has() { grep -qE -- "$2" <<<"$OUT" && ok || bad "$1: no line /$2/ in: $OUT"; }
hasnt() { grep -qE -- "$2" <<<"$OUT" && bad "$1: unexpected /$2/ in: $OUT" || ok; }

g() { local r="$1"; shift; git -C "$r" -c user.name=t -c user.email=t@t "$@" >/dev/null 2>&1; }
# mkrepo <case> <n suites> [red index] — a PR branch that adds n suites; each
# one adds its name to ran.log and passes (the red one fails).
mkrepo() {
  local r="$T/$1" i rc; mkdir -p "$r/tests"; g "$r" init -q -b base
  echo x > "$r/README.txt"; g "$r" add -A; g "$r" commit -q -m base; g "$r" checkout -q -b pr
  for ((i=1; i<=$2; i++)); do
    rc=0; [ "$i" = "${3:-}" ] && rc=1
    printf 'echo s%02d >> "$(dirname "$0")/../ran.log"; exit %s\n' "$i" "$rc" > "$r/tests/s$(printf %02d "$i").sh"
  done
  g "$r" add -A; g "$r" commit -q --allow-empty -m pr
  echo "$r"
}
FJC="$T/fake-jobs-client.sh"
cat > "$FJC" <<'FAKE'
#!/bin/bash
[ "$1" = setting-get ] && [ -f "$KNOB_DIR/$2" ] || exit 2
cat "$KNOB_DIR/$2"
FAKE
chmod +x "$FJC"
KD="$T/knobs"; mkdir -p "$KD"
knobs() { rm -f "$KD"/*; local kv; for kv in "$@"; do printf '%s\n' "${kv#*=}" > "$KD/${kv%%=*}"; done; }
FAST="ci.soak.runs=1 ci.soak.parallel=0"
# gate <repo> [args...] — the real gate with the fake client; OUT, RC.
gate() { local r="$1"; shift
  OUT=$(cd "$r" && HARNESS_TEST_SANDBOX=1 SOAK_GATE_JOBS_CLIENT="$FJC" KNOB_DIR="$KD" bash "$GATE" "$@" 2>&1); RC=$?; }
# plan <repo> — run --plan; the output file's values land in P_state, P_n,
# P_count and P_groups.
plan() { rm -f "$T/plan.out"; gate "$1" --plan --base base --out "$T/plan.out"
  local k v; P_state=""; P_n=""; P_count=""; P_groups=""
  while IFS='=' read -r k v; do case "$k" in state) P_state=$v ;; n) P_n=$v ;; count) P_count=$v ;; groups) P_groups=$v ;; esac; done < "$T/plan.out"; }

# ---- P + G: 26 suites, each exactly once ----
# shellcheck disable=SC2086
knobs $FAST
R26=$(mkrepo r26 26); plan "$R26"
eq "P26 rc" "$RC" 0
eq "P26 outputs" "$P_state $P_n $P_count $P_groups" 'planned 6 26 ["1","2","3","4","5","6"]'
eq "P26 one plan line" "$(grep -c '^soak: plan ' <<<"$OUT")" 1
has "P26 lists the suites of a group" '^soak: plan .*group 1: tests/s01\.sh tests/s07\.sh tests/s13\.sh tests/s19\.sh tests/s25\.sh;'
[ ! -e "$R26/ran.log" ] && ok || bad "P26 the plan ran a suite"
while read -r i; do
  : > "$T/before"; [ -e "$R26/ran.log" ] && cp "$R26/ran.log" "$T/before"
  gate "$R26" --group "$i/$P_n" --expect-count "$P_count" --base base
  eq "G26 group $i rc" "$RC" 0
  c=$(( $(wc -l < "$R26/ran.log") - $(wc -l < "$T/before") ))
  [ "$c" = 4 ] || [ "$c" = 5 ] && ok || bad "G26 group $i ran $c suites, want 4 or 5"
done < <(jq -r '.[]' <<<"$P_groups")
eq "G26 each suite ran once" "$(sort "$R26/ran.log" | tr '\n' ' ')" "$(for ((i=1; i<=26; i++)); do printf 's%02d ' "$i"; done)"
rm -f "$R26/ran.log"
gate "$R26" --group 1/6 --expect-count 25 --base base
eq "G mismatch rc" "$RC" 1; has "G mismatch line" '^soak: plan mismatch \(26 selected here, 25 in the plan\)'
gate "$R26" --group 1/6 --base base
eq "G no --expect-count is a mismatch, never a warning" "$RC" 1
for b in 0/6 7/6 1 a/b 1/ /6 01/6 1/0 ''; do
  gate "$R26" --group "$b" --expect-count 26 --base base
  eq "G bad group '$b' rc" "$RC" 2
done
gate "$R26" --plan --base base; eq "P no --out rc" "$RC" 2
gate "$R26" --plan --base nosuchref --out "$T/x.out"; eq "P bad base rc" "$RC" 2
gate "$R26" --plan --base base --out "$T/no-dir/x.out"; eq "P unwritable --out rc" "$RC" 2
[ ! -e "$R26/ran.log" ] && ok || bad "G a refused call ran a suite"

R0=$(mkrepo r0 0); plan "$R0"; eq "P0" "$RC $P_state $P_n $P_count $P_groups" '0 none 0 0 []'
gate "$R0" --group 1/2 --expect-count 3 --base base; eq "G nothing selected but 3 planned is red" "$RC" 1
R1=$(mkrepo r1 1); plan "$R1"; eq "P1" "$RC $P_state $P_n $P_count $P_groups" '0 planned 1 1 ["1"]'
R6=$(mkrepo r6 6); plan "$R6"; eq "P6" "$RC $P_n $P_count" '0 6 6'
R7=$(mkrepo r7 7); plan "$R7"; eq "P7" "$RC $P_n $P_count" '0 6 7'

# ---- K: the row ci.soak.jobs ----
for kv in 3:3 1:1 7:7 99:7 0:6 abc:6 100:6 -1:6 03:6; do
  knobs "ci.soak.jobs=${kv%%:*}"; plan "$R7"; eq "K jobs=${kv%%:*}" "$P_n" "${kv##*:}"
done
knobs; plan "$R7"; eq "K no row" "$P_n" 6; has "K source" '^soak: plan .*jobs=6 source=fallback'
OUT=$(cd "$R7" && HARNESS_TEST_SANDBOX=1 bash "$GATE" --plan --base base --out "$T/nc.out" 2>&1); RC=$?
eq "K no client" "$RC $(grep '^n=' "$T/nc.out")" '0 n=6'
knobs ci.soak.enabled.cromford=0; plan "$R7"
eq "K off" "$RC $P_state $P_n $P_count $P_groups" '0 none 0 0 []'; has "K off line" '^soak: off \(ci\.soak\.enabled\.cromford=0\)'

# ---- G: a red suite in each group in turn ----
# shellcheck disable=SC2086
knobs $FAST ci.soak.jobs=3
for red in 1 2 3; do
  r=$(mkrepo "red$red" 4 "$red"); plan "$r"; got=""
  for i in 1 2 3; do gate "$r" --group "$i/$P_n" --expect-count "$P_count" --base base; got="$got$RC"; done
  want=000; want="${want:0:red-1}1${want:red}"
  eq "G red suite in group $red" "$got" "$want"
done

# ---- B: no new flag ----
# shellcheck disable=SC2086
knobs $FAST
r=$(mkrepo plain 2); gate "$r" --base base
eq "B rc" "$RC" 0
eq "B output" "$OUT" 'soak: knobs runs=1 parallel=0 source=row
soak: selected tests/s01.sh
soak: selected tests/s02.sh
soak: 1/1 passed tests/s01.sh
soak: 1/1 passed tests/s02.sh'

# ---- J: the judge table ----  plan|state|n|soak|rc|line
JT="$T/judge.tsv"
cat > "$JT" <<'ROWS'
success|planned|6|success|0|^soak: passed 
success|none|0|skipped|0|^soak: no suite ran 
success|could-not-run|0|skipped|0|^::warning title=new-test soak::
success|planned|6|failure|1|^soak: red 
success|planned|6|cancelled|1|^soak: red 
success|planned|6|skipped|1|^soak: red 
success|planned|6||1|^soak: red 
failure|planned|6|success|1|^soak: red 
failure||||1|^soak: red 
cancelled||||1|^soak: red 
skipped||||1|^soak: red 
success|planned|0|skipped|1|^soak: red 
success|planned||skipped|1|^soak: red 
success|planned|abc|success|1|^soak: red 
success|none|6|success|1|^soak: red 
success|none|0|success|1|^soak: red 
success|could-not-run|6|success|1|^soak: red 
success|||skipped|1|^soak: red 
ROWS
while IFS='|' read -r p s n k rc line; do
  gate "$R0" --judge "$p" "$s" "$n" "$k"
  eq "J $p,$s,$n,$k rc" "$RC" "$rc"; has "J $p,$s,$n,$k line" "$line"
  [ "$rc" = 1 ] && hasnt "J $p,$s,$n,$k" 'passed'
done < "$JT"
gate "$R0" --judge success planned 6 failure; has "J red names the group jobs" 'New-test soak \(group'
gate "$R0" --judge success planned; eq "J too few arguments is red" "$RC" 1

# ---- L: the pure functions ----
# shellcheck source=bin/lib/soak-groups.sh
. "$DIR/bin/lib/soak-groups.sh" || bad "L bin/lib/soak-groups.sh does not load"
eq "L count" "$(soak_group_count 0 6) $(soak_group_count 1 6) $(soak_group_count 6 6) $(soak_group_count 26 6) $(soak_group_count 26 40)" "0 1 6 6 26"
eq "L json" "$(soak_groups_json 0) $(soak_groups_json 2)" '[] ["1","2"]'
soak_in_group 0 1 6 && soak_in_group 6 1 6 && ! soak_in_group 1 1 6 && soak_in_group 5 6 6 && ok || bad "L round robin"

# ---- W: the workflow ----
if ! python3 -c 'import yaml' 2>/dev/null; then
  [ -n "${CI:-}" ] && bad "W PyYAML missing on a CI runner" || echo "W: SKIP (no PyYAML on this machine)"
  echo "soak-groups.bh-12035: $PASS passed, $FAIL failed"; [ "$FAIL" = 0 ]; exit
fi
python3 - "$WF" "$T" > "$T/w.out" 2>&1 <<'PY'
import sys, yaml
wf, out = sys.argv[1:3]
jobs = yaml.safe_load(open(wf))["jobs"]
def c(ok, why): print("OK" if ok else "BAD " + why)
def find(j, name):
    s = [x for x in jobs.get(j, {}).get("steps", []) if x.get("name") == name]
    return s[0] if len(s) == 1 else {}
plan, soak, lint = (jobs.get(j) or {} for j in ("soak-plan", "soak", "lint"))
PR = "github.event_name == 'pull_request' && !startsWith(github.head_ref, 'mergify/merge-queue/')"
c(plan.get("name") == "New-test soak plan", "soak-plan name %r" % plan.get("name"))
c(plan.get("if") == PR, "soak-plan if %r" % plan.get("if"))
c("needs" not in plan, "soak-plan must need nothing")
c(plan.get("permissions") == {"contents": "read"}, "soak-plan permissions %r" % plan.get("permissions"))
c(sorted(plan.get("outputs") or {}) == ["count", "groups", "n", "state"], "soak-plan outputs %r" % plan.get("outputs"))
c(soak.get("name") == "New-test soak (group ${{ matrix.group }}/${{ needs.soak-plan.outputs.n }})", "soak name %r" % soak.get("name"))
c(soak.get("needs") == ["ci-image", "soak-plan"], "soak needs %r" % soak.get("needs"))
c(soak.get("if") == "needs.soak-plan.outputs.n != '' && needs.soak-plan.outputs.n != '0'", "soak if %r" % soak.get("if"))
st = soak.get("strategy") or {}
c(st.get("fail-fast") is False, "soak fail-fast %r" % st.get("fail-fast"))
c(st.get("matrix") == {"group": "${{ fromJSON(needs.soak-plan.outputs.groups) }}"}, "soak matrix %r" % st.get("matrix"))
c("timeout-minutes" not in soak, "the soak has no total time limit")
c(soak.get("container") == lint.get("container") and soak.get("container"), "soak container is the lint job's")
c(soak.get("permissions") == {"contents": "read", "packages": "read"}, "soak permissions %r" % soak.get("permissions"))
c(lint.get("needs") == ["ci-image", "soak-plan", "soak"], "lint needs %r" % lint.get("needs"))
c(lint.get("if") == "${{ !cancelled() && needs.ci-image.result == 'success' }}", "lint if %r" % lint.get("if"))
def depth(j): return [(s.get("with") or {}).get("fetch-depth") for s in j.get("steps", []) if str(s.get("uses", "")).startswith("actions/checkout@")]
c(depth(plan) == [2], "soak-plan checkout depth %r" % depth(plan))
c(depth(soak) == [0], "soak checkout depth %r" % depth(soak))
fan = find("lint", "new-test soak (BH-11757)")
c(fan.get("if") == PR, "fan-in if %r" % fan.get("if"))
env = fan.get("env") or {}
c({k: env.get(k) for k in ("SOAK_PLAN_RESULT", "SOAK_STATE", "SOAK_N", "SOAK_RESULT")} == {
    "SOAK_PLAN_RESULT": "${{ needs.soak-plan.result }}", "SOAK_STATE": "${{ needs.soak-plan.outputs.state }}",
    "SOAK_N": "${{ needs.soak-plan.outputs.n }}", "SOAK_RESULT": "${{ needs.soak.result }}"}, "fan-in env %r" % env)
def script(j, sid): return [s for s in jobs.get(j, {}).get("steps", []) if "bin/soak-gate.sh" in str(s.get("run", ""))]
for j, f in (("soak-plan", "plan"), ("soak", "group"), ("lint", "fan")):
    s = script(j, f); c(len(s) == 1, "%s must have one step that calls the gate" % j)
    r = s[0]["run"] if s else "exit 99"
    c("${{" not in r, "%s: an expression inside run: (use env)" % j)
    open("%s/%s.sh" % (out, f), "w").write(r)
s = script("soak-plan", "plan")
c(bool(s) and all((plan.get("outputs") or {}).get(k) == "${{ steps.%s.outputs.%s }}" % (s[0].get("id"), k) for k in ("state", "n", "count", "groups")), "soak-plan outputs come from the plan step")
PY
while IFS= read -r l; do case "$l" in OK) ok ;; *) bad "W $l" ;; esac; done < "$T/w.out"

# The scripts from the workflow, run as Actions runs them (bash -e).
STUB="$T/stub"; mkdir -p "$STUB/bin"
cat > "$STUB/bin/soak-gate.sh" <<'S'
#!/bin/bash
printf '%s\n' "$*" >> "$STUB_ARGS"
exit "$STUB_RC"
S
chmod +x "$STUB/bin/soak-gate.sh"
wrun() { # wrun <script> <stub rc> [ENV=V...] — OUT, RC; argv in $T/args
  local s="$1" rc="$2"; shift 2; : > "$T/args"; : > "$T/gho"
  OUT=$(cd "$STUB" && env GITHUB_OUTPUT="$T/gho" RUNNER_TEMP="$T" STUB_ARGS="$T/args" STUB_RC="$rc" "$@" bash -e "$T/$s.sh" 2>&1); RC=$?; }
wrun plan 0; eq "W plan rc 0" "$RC [$(cat "$T/args")]" "0 [--plan --base HEAD^1 --project cromford --out $T/gho]"
wrun plan 2; eq "W plan rc 2 is a warning" "$RC [$(tr '\n' ' ' < "$T/gho")]" '0 [state=could-not-run n=0 count=0 groups=[] ]'; has "W plan rc 2 line" '^::warning '
wrun plan 1; eq "W plan rc 1 is red" "$RC" 1
wrun plan 127; eq "W plan rc 127 is red" "$RC" 127
GE=(SOAK_GROUP=2 SOAK_N=6 SOAK_COUNT=26)
wrun group 0 "${GE[@]}"; eq "W group argv" "$RC [$(cat "$T/args")]" "0 [--group 2/6 --expect-count 26 --base HEAD^1 --project cromford]"
wrun group 1 "${GE[@]}"; eq "W group red" "$RC" 1
wrun group 2 "${GE[@]}"; eq "W group could-not-run is a warning" "$RC" 0; has "W group rc 2 line" '^::warning '
# The fan-in with the real gate gives the judge table's rc.
while IFS='|' read -r p s n k rc line; do
  OUT=$(cd "$DIR" && env BASE_REF=main RUNNER_TEMP="$T" SOAK_PLAN_RESULT="$p" SOAK_STATE="$s" SOAK_N="$n" SOAK_RESULT="$k" bash -e "$T/fan.sh" 2>&1); RC=$?
  eq "W fan-in $p,$s,$n,$k rc" "$RC" "$rc"; has "W fan-in $p,$s,$n,$k line" "$line"
done < "$JT"
# No plan result (bin/ci-local.sh): the whole gate, as before.
FE=(BASE_REF=main SOAK_PLAN_RESULT= SOAK_STATE= SOAK_N= SOAK_RESULT=)
wrun fan 0 "${FE[@]}"; eq "W fan-in local" "$RC [$(cat "$T/args")]" "0 [--base origin/main --project cromford]"
wrun fan 1 "${FE[@]}"; eq "W fan-in local red" "$RC" 1
wrun fan 2 "${FE[@]}"; eq "W fan-in local could-not-run" "$RC" 0; has "W fan-in local rc 2 line" '^::warning '

# bin/ci-local-plan.py: the soak step runs locally, with empty results.
LJ="Syntax + shellcheck + config integrity"; mkdir -p "$T/noskip"
python3 "$DIR/bin/ci-local-plan.py" "$WF" "$LJ" "$T/noskip" '{"event_name":"pull_request","base_ref":"main","head_ref":"ticket/bh-1"}' > "$T/clp.json" 2>&1
eq "W ci-local runs the soak step" "$(jq -r '.[] | select(.step == "new-test soak (BH-11757)") | "\(.action) [\(.env.SOAK_PLAN_RESULT)\(.env.SOAK_STATE)\(.env.SOAK_N)\(.env.SOAK_RESULT)]"' "$T/clp.json" 2>&1)" "run []"
# Only the two soak families read as empty: another needs. stays unsupported.
python3 - "$DIR/bin/ci-local-plan.py" > "$T/lk.out" 2>&1 <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("clp", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
c = m.Ctx({}, "x"); r = []
for p in ("needs.soak.result", "needs.soak-plan.outputs.n", "needs.ci-image.outputs.ref", "needs.soakx.result", "needs.soak.other"):
    try: r.append("[%s]" % c.lookup(p))
    except m.Unsupported: r.append("U")
print(" ".join(r))
PY
eq "W lookup" "$(cat "$T/lk.out")" "[] [] U U U"

echo "soak-groups.bh-12035: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
