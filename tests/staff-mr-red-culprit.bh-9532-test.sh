#!/bin/bash
# tests/staff-mr-red-culprit.bh-9532-test.sh — BH-9540 (BH-9532.1): Mr Red lever
# 1 (culprit) and lever 5 (main-side), bin/staff/mr-red.d/10-culprit.sh and
# bin/lib/mr-red-map.sh.
#
# The world is the contract suite's: the REAL jobs worker on the composed
# schema (tests/lib/mr-red-world.bh-9532.mjs), a fake `gh` on PATH that answers
# per-case fixture files and records every call and every write (method, path,
# body), and a curl wrapper that records every URL. The proof runs real `git`
# and real `bash`/`node --test` on a synthetic file:// remote this suite builds:
# the failing suites are tiny stand-ins under the real failing names, and its
# bin/test-impact.sh prints the captured select rows for the matching file list.
# So the proof OUTCOMES are source: assumed (plan A8). The draft bodies and the
# job logs are source: assumed too (the execute sandbox denied api.github.com);
# the members' file lists and the select rows are real (git
# history and a real `TI_BATCH_SELECT=1 bin/test-impact.sh select` at the
# draft's checking_base_sha). Each fixture file names its source in a header.
# The draft head is real git too: mkdraft merges the members' synthetic heads
# onto the base (Mergify merge_method merge), and each member's pull carries
# its synthetic head, with a box MERGE verdicts row in the real worker.
# Merge conductor: bin/lib/merge-conductor-lib.sh is replaced in the scratch
# tree by a stub with mc_requeue_mergify (posts `@mergifyio requeue` through
# the fake gh), mc_requeued_mark/record and mc_attempt_has on a per-case
# ledger file.
#
#   map-log-*       mrm_failing_suites: every row of decision table (1)
#   map-members-*   mrm_members: yaml list, its end, title fallback, none
#   map-select-*    mrm_signal_rows / mrm_candidates: decision table (2)
#   map-verdict-*   mrm_verdict: decision table (3)
#   map-proof-*     mrm_proof_run (timeout = 124, isolated, norun, a real worker
#                   suite of this tree green with npm stubbed, prep fails = norun),
#                   mrm_tree (conflict)
#   base-not-main   a checking_base_sha off main: no tree, no selector, no suite
#   match-*         other class, other repo, culprit_repos -, bad head, worker down
#   approach-*      in flight, stale, proof tries spent, verdict retry, tries spent, done
#   AT1-tick1       #9399: 1 proof row dispatched, 1 lane-run row, 0 GitHub writes, 0 suite runs
#   AT1             work -> verdict culprit #9106 for both suites; tick 2 posts 1
#                   comment and 2 requeues; tick 3 replays
#   AT2             #9428: main-side, 1 hotfix issue, 3 requeues, 0 comments
#   AT2-again       a second batch on the same main-red suites files 0 issues
#   proof-flaky     a member red then green on its own tree: flaky, requeue all, no comment
#   requeue-*       decision table (4), with the head binding: head-moved,
#                   no batch head, no MERGE row, a lead BLOCK, unreadable verdicts
#   evidence-bound  401 failing suites: the proof row still fits EVIDENCE_MAX
#   head-bound-*    a member pushed after the batch (stage B) or between B and C
#   map-*-dotdot    a suite path with a `..` segment is never read or run
#   comment-*, issue-*, issue-cap   decision table (5) and the daily cap
#   tracker-seam    the two writes go through bin/lib/tracker/github-issues.sh (BH-7919)
#   work-exit-*     killed, read 500, budget low, clone fails, proof isolation, select timeout, PATCH fails
#   knobs           every row of the fragment through the real worker
#   net-budget      0 non-local URLs, 0 git remotes other than file://
#
# Run from anywhere: tests/staff-mr-red-culprit.bh-9532-test.sh (exit 0 = pass)
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/worker-catalogs.sh" || exit 1
worker_catalogs "$DIR" || exit 1
SRV="$DIR/tests/lib/mr-red-world.bh-9532.mjs"
FX="$DIR/tests/fixtures/mr-red"
MAP="$DIR/bin/lib/mr-red-map.sh"
FRAG="$DIR/worker/jobs/schema.d/202611292233-bh-9532-1-mr-red-culprit.sql"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
eq()  { [ "$2" = "$3" ] && ok "$1" || bad "$1: got '$2' want '$3'"; }
has() { grep -qF -- "$2" <<<"$3" && ok "$1" || bad "$1: no '$2' in: $3"; }
command -v node >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 && command -v curl >/dev/null 2>&1 \
  && command -v sha256sum >/dev/null 2>&1 && command -v flock >/dev/null 2>&1 && command -v git >/dev/null 2>&1 \
  || { echo "SKIP: node, jq, curl, sha256sum, flock or git missing"; exit 0; }
SLUG=example-org/cromford
S1=tests/stage-iron-laws.bh-6557-test.sh
S2=tests/worker-node-catalog-compose.bh-6452-test.sh
S3=tests/prequeue-invariants-real.bh-5429-test.sh
S4=worker/jobs/test/d1-overload-giveup.bh-7541.test.js
mapf() { ( . "$MAP" || exit 1; "$@" ); }

# --- map-log-* ---------------------------------------------------------------------
eq "map-log-live-shapes: the 9399 shard logs (rc=1 lines only)" \
  "$(mapf mrm_failing_suites "$FX/9399/jobs/130019395421.log" "$FX/9399/jobs/130019395819.log" | tr '\n' ' ')" "$S1 $S2 "
eq "map-log-live-shapes: 9428 shard rc=1 581s and the TAP location" \
  "$(mapf mrm_failing_suites "$FX"/9428/jobs/*.log | tr '\n' ' ')" "$S3 $S4 "
eq "map-log-assumed: selection-gate FAIL (rc N) and vitest FAIL" \
  "$(mapf mrm_failing_suites "$FX/map-cases/log-yes-assumed.log" | tr '\n' ' ')" "src/x.test.ts tests/a.bh-9540-test.sh "
eq "map-log-near-miss: rc=0, FAIL:, nested, echo, ok, Subtest, ##[error], no rc, no .test: 0 suites" \
  "$(mapf mrm_failing_suites "$FX/map-cases/log-no-near-miss.log" 2>&1)" ""
eq "map-log-ok-next-to-fail: only the rc=1 line of 130019395421" \
  "$(mapf mrm_failing_suites "$FX/9399/jobs/130019395421.log")" "$S1"
out=$(mapf mrm_failing_suites "$FX/map-cases/log-tap-no-location.log" 2>"$T/unparsed")
eq "map-log-tap-no-location: no suite" "$out" ""
eq "map-log-tap-no-location: counted unparsed" "$(cat "$T/unparsed")" "mrm: unparsed=1"
eq "map-log-ansi: an escape-coloured echo line is still no suite" \
  "$(mapf mrm_failing_suites "$FX/9399/jobs/130019395819.log")" "$S2"
printf -- '--- tests/../../x.sh rc=1 1s\n--- tests/a/../b.sh rc=1 1s\nFAIL tests/../y.sh (rc 1)\n--- tests/ok.sh rc=1 1s\n' > "$T/dotdot.log"
eq "map-log-dotdot: a path with a .. segment is no suite" "$(mapf mrm_failing_suites "$T/dotdot.log" | tr '\n' ' ')" "tests/ok.sh "

# --- map-members-* -------------------------------------------------------------------
eq "map-members-yaml: 9399" "$(mapf mrm_members "$FX/9399/draft.json" | tr '\n' ' ')" \
  "9144 9106 9350 base=6b956fc66453cd828d9f6eb6411a96d05461e367 "
jq '.body |= sub("pull_requests:\n"; "pull_requests:\n  - number: 9144\n") + "\nother_key:\n  - number: 7777\n"' "$FX/9399/draft.json" > "$T/d-dup.json"
eq "map-members-stop: a duplicate counts once; a list under the next key is not members" \
  "$(mapf mrm_members "$T/d-dup.json" | grep -v base= | tr '\n' ' ')" "9144 9106 9350 "
jq '.body = "no metadata"' "$FX/9428/draft.json" > "$T/d-title.json"
eq "map-members-title: the title fallback, no base" "$(mapf mrm_members "$T/d-title.json" | tr '\n' ' ')" "9381 9302 9278 base= "
jq '.body = "" | .title = "merge queue: embarking main together"' "$FX/9428/draft.json" > "$T/d-none.json"
mapf mrm_members "$T/d-none.json" >/dev/null; eq "map-members-none: rc 1" "$?" 1

# --- map-select-* --------------------------------------------------------------------
eq "map-select-self: #9106 selects $S1 by self (live)" "$(mapf mrm_signal_rows "$FX/9399/why/9106.tsv" "$S1" | cut -f2)" self
eq "map-select-always: #9144 has always and source rows for $S2, no signal (live)" \
  "$(cut -f1,2 "$FX/9399/why/9144.tsv" | grep -c "^$S2"$'\t'"\(always\|source\)") $(mapf mrm_signal_rows "$FX/9399/why/9144.tsv" "$S2" | grep -c .)" "5 0"
eq "map-select-kinds: only self, reads, named" \
  "$(mapf mrm_signal_rows "$FX/map-cases/kinds.tsv" tests/kinds.bh-9540-test.sh | cut -f2 | tr '\n' ' ')" "self reads named "
eq "map-select-prefix: a suite name that is a prefix is no row" \
  "$(mapf mrm_signal_rows "$FX/map-cases/prefix.tsv" tests/lanes-registry.bh-2205-test.sh | grep -c .)" 0
eq "map-select-candidates: $S1 -> 9106 only" "$(mapf mrm_candidates "$S1" "$FX/9399/why" | tr '\n' ' ')" "9106 "
eq "map-select-candidates: $S2 -> none (the zero-candidate fallback proves every member)" \
  "$(mapf mrm_candidates "$S2" "$FX/9399/why" | grep -c .)" 0
eq "map-select-candidates: 9428 -> none for both" \
  "$(mapf mrm_candidates "$S3" "$FX/9428/why" | grep -c .) $(mapf mrm_candidates "$S4" "$FX/9428/why" | grep -c .)" "0 0"

# --- map-verdict-* --------------------------------------------------------------------
verdict() { printf '%s\n' "$@" > "$T/proofs.jsonl"; mapf mrm_verdict "$T/proofs.jsonl"; }
M_OK='{"suite":"s1","pr":"main","runs":[0,0],"result":"green"}'
v=$(verdict "$M_OK" '{"suite":"s1","pr":7,"runs":[1,1],"result":"culprit"}' '{"suite":"s1","pr":8,"runs":[0,0],"result":"innocent"}')
eq "map-verdict-culprit" "$(jq -r '"\(.verdict) \(.culprit) \(.culprits.s1 | join(","))"' <<<"$v")" "culprit #7 7"
v=$(verdict '{"suite":"s1","pr":"main","runs":[1],"result":"main-red"}')
eq "map-verdict-main-side" "$(jq -r '"\(.verdict) \(.main_red | join(",")) \(.culprit)"' <<<"$v")" "main-side s1 null"
v=$(verdict '{"suite":"s1","pr":"main","runs":[124],"result":"main-slow"}')
eq "map-verdict-main-slow counts as main-side" "$(jq -r .verdict <<<"$v")" main-side
v=$(verdict "$M_OK" '{"suite":"s1","pr":7,"runs":[1,0],"result":"flaky"}')
eq "map-verdict-flaky: red then green" "$(jq -r '"\(.verdict) \(.flaky | join(","))"' <<<"$v")" "flaky s1"
v=$(verdict "$M_OK" '{"suite":"s1","pr":7,"runs":[0,0],"result":"innocent"}' '{"suite":"s1","pr":8,"runs":[0,0],"result":"innocent"}')
eq "map-verdict-batch-only: red only in the batch, green alone with every member = flaky, no culprit" "$(jq -r '"\(.verdict) \(.culprit)"' <<<"$v")" "flaky null"
v=$(verdict "$M_OK" '{"suite":"s1","pr":7,"runs":[],"result":"unproven","why":"conflict"}')
eq "map-verdict-unproven: conflict" "$(jq -r .verdict <<<"$v")" unproven
v=$(verdict "$M_OK" '{"suite":"s1","pr":7,"runs":[1,1],"result":"culprit"}' '{"suite":"s2","pr":"main","runs":[1],"result":"main-red"}')
eq "map-verdict-mixed" "$(jq -r '"\(.verdict) \(.culprit) \(.main_red | join(","))"' <<<"$v")" "mixed #7 s2"
v=$(verdict "$M_OK" '{"suite":"s1","pr":7,"runs":[1,1],"result":"culprit"}' '{"suite":"s1","pr":8,"runs":[1,1],"result":"culprit"}')
eq "map-verdict-two-culprits: both named" "$(jq -r '"\(.culprit) \(.culprits.s1 | join(","))"' <<<"$v")" "#7,#8 7,8"
eq "map-fp12: 12 hex, stable, order-sensitive" \
  "$(mapf mrm_fp12 culprit "$SLUG" '#1' a | grep -cE '^[0-9a-f]{12}$') $([ "$(mapf mrm_fp12 a b)" = "$(mapf mrm_fp12 a b)" ] && echo same) $([ "$(mapf mrm_fp12 a b)" != "$(mapf mrm_fp12 b a)" ] && echo differs)" "1 same differs"

# --- map-proof-timeout --------------------------------------------------------------------
mkdir -p "$T/ptree/tests"; printf '#!/bin/bash\nsleep 20\n' > "$T/ptree/tests/slow.sh"
S0=$(date +%s); rc=$(mapf mrm_proof_run "$T/ptree" tests/slow.sh 1 "$T/ptree.out"); S9=$(date +%s)
eq "map-proof-timeout: rc 124" "$rc" 124
mkdir -p "$T/outside"; printf '#!/bin/bash\ntouch "%s/outside/ran"\n' "$T" > "$T/outside/x.sh"
eq "map-proof-dotdot: a suite path out of the tree is not run (127)" \
  "$(mapf mrm_proof_run "$T/ptree" ../outside/x.sh 5 /dev/null) $([ -e "$T/outside/ran" ] && echo ran || echo not-run)" "127 not-run"
[ $((S9 - S0)) -lt 15 ] && ok "map-proof-timeout: stopped in time" || bad "map-proof-timeout: took $((S9 - S0)) s"

# --- map-proof-isolated (#388): the proof runs untested merged code ------------------------------
# The lane exports HARNESS (bin/lane-run-worker.sh) and holds a secret and a
# token. A proof suite sees none of them, never gets HARNESS_TEST_SANDBOX, and
# as root runs as nobody, so it cannot write or wipe the caller's root.
mkdir -p "$T/live/keep" "$T/ptree/tests"; chmod 755 "$T/live" "$T/live/keep"
cat > "$T/ptree/tests/env.sh" <<EOF
#!/bin/bash
echo "HARNESS=\${HARNESS:-unset} H=\${H:-unset} T=\${T:-unset} SANDBOX=\${HARNESS_TEST_SANDBOX:-unset} SECRET=\${HARNESS_SECRET:-unset} TOKEN=\${GH_TOKEN:-unset}"
echo "uid=\$(id -u)"
touch "$T/live/pwned" 2>/dev/null
rm -rf "$T/live/keep" 2>/dev/null
exit 0
EOF
rc=$(export HARNESS="$T/live" H="$T/live" T HARNESS_TEST_SANDBOX=1 HARNESS_SECRET=fixture-secret-not-real GH_TOKEN=tok-fixture-not-real
  mapf mrm_proof_run "$T/ptree" tests/env.sh 30 "$T/penv.out")
eq "map-proof-isolated: rc 0, no root, sandbox, secret or token in the suite's env" \
  "$rc $(head -1 "$T/penv.out")" "0 HARNESS=unset H=unset T=unset SANDBOX=unset SECRET=unset TOKEN=unset"
if [ "$(id -u)" -eq 0 ]; then
  eq "map-proof-isolated: as root the suite runs as nobody and cannot write or wipe the caller's root" \
    "$(sed -n 2p "$T/penv.out") $([ -e "$T/live/pwned" ] && echo wrote || echo no-write) $([ -d "$T/live/keep" ] && echo kept || echo wiped)" \
    "uid=$(id -u nobody) no-write kept"
else
  ok "map-proof-isolated: as root only (this run is uid $(id -u)): the nobody switch"
fi
eq "map-proof-isolated: the snapshot is removed after the run" \
  "$(find "${MRM_PROOF_TMP:-/tmp}" -maxdepth 1 -name 'mr-red-proof.*' -newer "$T/ptree/tests/env.sh" 2>/dev/null | grep -c .)" 0
# no isolated runner: nothing runs, the answer is norun (never a red rc)
printf '#!/bin/bash\ntouch "%s/live/ran"; exit 1\n' "$T" > "$T/ptree/tests/ran.sh"
chmod 777 "$T/live"
eq "map-proof-norun: no snapshot dir -> norun, the suite did not run" \
  "$(MRM_PROOF_TMP="$T/no-such-dir" mapf mrm_proof_run "$T/ptree" tests/ran.sh 5 /dev/null) $([ -e "$T/live/ran" ] && echo ran || echo not-run)" "norun not-run"
if [ "$(id -u)" -eq 0 ]; then
  mkdir -p "$T/nosetpriv"; printf '#!/bin/sh\nexit 1\n' > "$T/nosetpriv/setpriv"; chmod +x "$T/nosetpriv/setpriv"
  eq "map-proof-norun: as root, a setpriv that cannot switch to nobody -> norun, the suite did not run" \
    "$(PATH="$T/nosetpriv:$PATH" mapf mrm_proof_run "$T/ptree" tests/ran.sh 5 /dev/null) $([ -e "$T/live/ran" ] && echo ran || echo not-run)" "norun not-run"
else
  ok "map-proof-norun: as root only (this run is uid $(id -u)): the setpriv check"
fi

# --- map-proof-worker-real (refute review): a real worker suite of this tree is green on main ---------
# A snapshot holds tracked files only. The worker suites import git-ignored
# catalog renders and the lockfile's packages, so the proof composes and
# installs them first, as CI does. npm here is a stub on PATH (0 registry
# calls): it records its call and makes node_modules; this suite needs no
# package. The catalogs are composed for real by the tree's own script.
if git -C "$DIR" rev-parse -q --verify HEAD >/dev/null 2>&1; then
  mkdir -p "$T/realtree" "$T/npmstub"; chmod 755 "$T/npmstub"
  git -C "$DIR" archive HEAD | tar -x -C "$T/realtree"
  printf '#!/bin/bash\nprintf "%%s %%s\\n" "${PWD##*/repo/}" "$*" >> "%s/npmstub/npm.log"\nmkdir -p node_modules\n' "$T" > "$T/npmstub/npm"
  chmod 755 "$T/npmstub/npm"; : > "$T/npmstub/npm.log"; chmod 666 "$T/npmstub/npm.log"
  WS=worker/jobs/test/alert-lines-resolved.bh-6892.test.js
  rc=$(PATH="$T/npmstub:$PATH" mapf mrm_proof_run "$T/realtree" "$WS" 300 "$T/real.out")
  eq "map-proof-worker-real: a real worker suite of this tree is rc 0 through the proof runner" \
    "$rc $(grep -c 'ERR_MODULE_NOT_FOUND' "$T/real.out")" "0 0"
  eq "map-proof-worker-real: npm ci ran once, in the suite's package dir, with no package script" \
    "$(cat "$T/npmstub/npm.log")" "worker/jobs ci --ignore-scripts --no-audit --no-fund"
  [ -e "$T/realtree/catalog/lanes.json" ] && bad "map-proof-worker-real: the compose wrote into the caller's tree" \
    || ok "map-proof-worker-real: the compose wrote only into the snapshot"
  scratch_rm "$T/realtree"
else
  ok "map-proof-worker-real: needs a git checkout (this run has none)"
fi
# a prep step that fails is never a red rc: norun, the suite did not run
mkdir -p "$T/ptree/bin" "$T/ptree/worker/t"
printf '#!/bin/bash\nexit 1\n' > "$T/ptree/bin/compose-test-catalogs.sh"
printf 'require("node:fs").writeFileSync("%s/live/ran-node", "x");\n' "$T" > "$T/ptree/worker/t/x.test.js"
rm -f "$T/live/ran-node"
eq "map-proof-prep-fails: compose rc 1 -> norun, the node suite did not run" \
  "$(mapf mrm_proof_run "$T/ptree" worker/t/x.test.js 30 /dev/null) $([ -e "$T/live/ran-node" ] && echo ran || echo not-run)" "norun not-run"
rm -f "$T/ptree/bin/compose-test-catalogs.sh"
eq "map-proof-snapshot-gone: no proof snapshot is left behind (gc.auto off)" \
  "$(find "${MRM_PROOF_TMP:-/tmp}" -maxdepth 1 -name 'mr-red-proof.*' -newer "$T/ptree/tests/env.sh" 2>/dev/null | grep -c .)" 0

# --- the synthetic remote ----------------------------------------------------------------------
G() { git -c user.name=fixture -c user.email=fixture@example.invalid -c init.defaultBranch=main -c commit.gpgsign=false "$@"; }
SRC="$T/src"; BARE="$T/remote/$SLUG.git"
mkdir -p "$SRC/bin" "$SRC/tests" "$SRC/worker/jobs/test" "$SRC/fx" "$(dirname "$BARE")"
cat > "$SRC/bin/test-impact.sh" <<'EOF'
#!/bin/bash
# fixture stand-in: `select --changed <f> --why --map-only` prints the captured
# rows of the member whose file list equals <f> ($MRR_FX_WHY/<n>.txt + .tsv).
ch=""; while [ $# -gt 0 ]; do [ "$1" = --changed ] && { ch=$2; shift; }; shift; done
[ -n "${MRR_FX_SELECT_SLEEP:-}" ] && sleep "$MRR_FX_SELECT_SLEEP"
for f in "${MRR_FX_WHY:-/nonexistent}"/*.txt; do cmp -s "$f" "$ch" && { cat "${f%.txt}.tsv"; exit 0; }; done
exit 0
EOF
STANDIN='#!/bin/bash
r=$(cd "$(dirname "$0")/.." && pwd)
printf "%s\n" "$(basename "$0")" >> "${MRR_FX_RUNLOG:-/dev/null}"
[ -e "$r/fx/main-red" ] && exit 1
[ -e "$r/fx/break" ] && exit 1
if [ -e "$r/fx/flaky" ]; then c=$(cat "$MRR_FX_FLAKY" 2>/dev/null || echo 0); echo $((c + 1)) > "$MRR_FX_FLAKY"; [ $((c % 2)) = 0 ] && exit 1; fi
exit 0'
for s in "$S1" "$S2" "$S3"; do printf '%s\n' "$STANDIN" > "$SRC/$s"; done
cat > "$SRC/$S4" <<'EOF'
const test = require('node:test');
const fs = require('node:fs');
const path = require('node:path');
test('G3 stand-in', () => {
  if (process.env.MRR_FX_RUNLOG) fs.appendFileSync(process.env.MRR_FX_RUNLOG, 'd1-overload-giveup\n');
  if (fs.existsSync(path.join(__dirname, '../../../fx/main-red'))) throw new Error('red on this tree');
});
EOF
chmod +x "$SRC/bin/test-impact.sh" "$SRC"/tests/*.sh
echo base > "$SRC/fx/conflict"
( cd "$SRC" && G init -q && G add -A && G commit -qm base1 ) || bad "setup: base1"
B1=$(git -C "$SRC" rev-parse HEAD)
pr_ref() { # pr_ref <n> <from> <file> [content]
  ( cd "$SRC" && G checkout -q --detach "$2" && printf '%s\n' "${4:-$1}" > "fx/$3" && G add -A && G commit -qm "pr $1" \
    && G update-ref "refs/pull/$1/head" HEAD ) || bad "setup: pr $1"
}
pr_ref 9106 "$B1" break; pr_ref 9144 "$B1" n9144; pr_ref 9350 "$B1" n9350
pr_ref 9999 "$B1" conflict theirs
pr_ref 9145 "$B1" flaky
( cd "$SRC" && G checkout -q --detach "$B1" && echo red > fx/main-red && echo ours > fx/conflict && G add -A && G commit -qm main-red ) || bad "setup: base2"
B2=$(git -C "$SRC" rev-parse HEAD)
pr_ref 9381 "$B2" n9381; pr_ref 9302 "$B2" n9302; pr_ref 9278 "$B2" n9278
( cd "$SRC" && G update-ref refs/heads/main "$B2" && G checkout -q main ) || bad "setup: main"
G clone -q --bare "$SRC" "$BARE" && git -C "$SRC" push -q "$BARE" 'refs/pull/*:refs/pull/*' || bad "setup: bare remote"
# the select rows the stand-in prints: the member's file list (header cut) and its captured rows
mkwhy() { # mkwhy <case-dir> <fixture-draft> <n>...
  local d=$1 f=$2 n; shift 2; mkdir -p "$d"
  for n in "$@"; do grep -v '^#' "$FX/$f/files/$n.txt" > "$d/$n.txt"; cp "$FX/$f/why/$n.tsv" "$d/$n.tsv"; done
}

# --- the scratch harness -------------------------------------------------------------------------
H="$T/h"
mkdir -p "$H/logs" "$H/locks" "$H/state" "$H/env" "$H/flags" "$T/bin" "$T/tmp" "$T/fx" "$T/repos"
for f in "$DIR/bin/jobs-client.sh" "$DIR/bin/fleet-conf.sh" "$DIR"/bin/staff/mr-red*.sh "$DIR"/bin/staff/mr-red-collect.d/*.sh "$DIR"/bin/staff/mr-red.d/*.sh \
         "$DIR/bin/lib/mr-red-map.sh" "$DIR/bin/lib/lane-run-warm.sh" "$DIR/bin/lib/verdicts.sh"; do
  rel=${f#"$DIR"/}
  ( cd "$DIR" && scratch_install_closure "$rel" "$H" ) >/dev/null 2>&1 || bad "setup: could not install $rel"
done
chmod +x "$H"/bin/*.sh "$H"/bin/staff/*.sh "$H"/bin/staff/mr-red-collect.d/*.sh 2>/dev/null
[ -x "$H/bin/staff/mr-red.sh" ] && [ -s "$H/bin/lib/mr-red-map.sh" ] \
  || { echo "setup: bin/staff/mr-red.sh or bin/lib/mr-red-map.sh not installed"; echo "staff-mr-red-culprit.bh-9532: $PASS passed, $((FAIL+1)) failed"; exit 1; }
printf 'cromford %s https://board.example /api/board 2 hub\n' "$SLUG" > "$H/fleet.conf"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/alerts.txt"\nexit 0\n' "$T" > "$H/bin/lane-alert.sh"; chmod +x "$H/bin/lane-alert.sh"
printf '#!/bin/bash\nexit 0\n' > "$H/bin/beat.sh"; chmod +x "$H/bin/beat.sh"
# The merge conductor seam (the requeue): a stub on a per-case ledger.
cat > "$H/bin/lib/merge-conductor-lib.sh" <<'EOF'
# fixture stub of the merge conductor lib for tests/staff-mr-red-culprit.bh-9532-test.sh
mc_attempt_has() { grep -qxF -- "$1" "$MC_FX_LEDGER" 2>/dev/null; }
mc_requeued_mark() { grep -m1 -xF -- "requeued $1 $2" "$MC_FX_LEDGER" 2>/dev/null; }
mc_requeued_record() { printf 'requeued %s %s\n' "$1" "$2" >> "$MC_FX_LEDGER"; }
mc_requeue_mergify() {
  gh api -X POST "repos/$1/issues/${2##*/}/comments" -f "body=@mergifyio requeue" >/dev/null 2>&1 || return 1
  return "${MC_FX_RC:-0}"
}
EOF

# The fake gh. GET: $GH_FX/<key>.status (one status line) or $GH_FX/<key>.json
# (200), else 404. A write: $GH_FX/W_<METHOD>_<key>.status, else 201 with
# $GH_FX/W_<METHOD>_<key>.json or {"number":9901}. <key> = the path with every
# non-alphanumeric byte as `_`. Every call goes to $GH_CALLS; every write to
# $GH_WRITES as {m, p, body}.
cat > "$T/bin/gh" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$GH_CALLS"
case "$1" in auth) echo tok-fixture-gh; exit 0 ;; esac
if [ "$1 ${2:-}" = "api rate_limit" ]; then
  if [ -f "$GH_FX/rate_limit.json" ]; then cat "$GH_FX/rate_limit.json"
  else echo '{"resources":{"core":{"limit":5000,"remaining":4900,"reset":1893456000},"graphql":{"limit":5000,"remaining":4900,"reset":1893456000}}}'; fi
  exit 0
fi
m=GET p="" body=""; prev=""
for a in "$@"; do
  case "$prev" in
    -X) m=$a ;;
    -F|-f) case "$a" in body=@*) f=${a#body=@}; if [ "$prev" = -F ] && [ -f "$f" ]; then body=$(cat "$f"); else body=${a#body=}; fi ;; body=*) body=${a#body=} ;; esac ;;
    --input) body=$(cat "$a") ;;
  esac
  case "$a" in repos/*) p="$a" ;; esac
  prev=$a
done
k=$(printf '%s' "$p" | tr -c 'A-Za-z0-9' '_')
if [ "$m" != GET ]; then
  jq -nc --arg m "$m" --arg p "$p" --arg b "$body" '{m: $m, p: $p, body: $b}' >> "$GH_WRITES"
  if [ -f "$GH_FX/W_${m}_$k.status" ]; then printf 'HTTP/1.1 %s Fixture\r\n\r\n{"message":"fixture failure"}' "$(cat "$GH_FX/W_${m}_$k.status")"; exit 1; fi
  printf 'HTTP/1.1 201 Created\r\n\r\n'
  if [ -f "$GH_FX/W_${m}_$k.json" ]; then cat "$GH_FX/W_${m}_$k.json"; else echo '{"number":9901}'; fi
  exit 0
fi
if [ -f "$GH_FX/$k.status" ]; then printf 'HTTP/1.1 %s Fixture\r\n\r\n{"message":"fixture failure"}' "$(cat "$GH_FX/$k.status")"; exit 1
elif [ -f "$GH_FX/$k.json" ]; then printf 'HTTP/1.1 200 OK\r\n\r\n'; cat "$GH_FX/$k.json"
else printf 'HTTP/1.1 404 Not Found\r\n\r\n{"message":"Not Found"}'; exit 1; fi
exit 0
STUB
REAL_CURL=$(command -v curl)
cat > "$T/bin/curl" <<STUB
#!/bin/bash
for a in "\$@"; do case "\$a" in
  http://127.0.0.1:*) printf '%s\n' "\$a" >> "\$CURL_LOG" ;;
  http://*|https://*) printf '%s\n' "\$a" >> "\$CURL_LOG"; printf '%s\n' "\$a" >> "\$NET_LOG" ;;
esac; done
exec "$REAL_CURL" "\$@"
STUB
# git: every remote URL a git command names goes to $GIT_LOG.
REAL_GIT=$(command -v git)
cat > "$T/bin/git" <<STUB
#!/bin/bash
for a in "\$@"; do case "\$a" in *://*) printf '%s\n' "\$a" >> "\$GIT_LOG" ;; esac; done
exec "$REAL_GIT" "\$@"
STUB
chmod +x "$T/bin/gh" "$T/bin/curl" "$T/bin/git"
: > "$T/net.log"; : > "$T/git.log"

export HARNESS="$H" FLEET_CONF="$H/fleet.conf" HARNESS_TEST_SANDBOX=1 HARNESS_SECRET=fixture-harness-secret
export JOBS_SETTINGS_CACHE_S=0 JOBS_RETRIES=0 JOBS_OVERLOAD_RETRIES=0 JOBS_ALERT=0 BOX_NAME=hub JOBS_BOX=hub
export LANE_GATE_DISABLE=1 GH_ETAG=0 TMPDIR="$T/tmp" PATH="$T/bin:$PATH"
export GH_CALLS="$T/gh-calls.txt" GH_WRITES="$T/gh-writes.jsonl" CURL_LOG="$T/curl.log" NET_LOG="$T/net.log" GIT_LOG="$T/git.log"
# A proof suite runs as nobody under env -i (mrm_proof_run): the stand-in
# counters are named into its clean env and live where nobody can write.
chmod 711 "$T"; mkdir -p "$T/fxs"; chmod 1777 "$T/fxs"
export REPOS_ROOT="$T/repos" LANE_RUN_WARM_URL_BASE="file://$T/remote" MRR_FX_RUNLOG="$T/fxs/runs.log" MRR_FX_FLAKY="$T/fxs/flaky.n"
export MRM_PROOF_ENV="MRR_FX_RUNLOG MRR_FX_FLAKY"
: > "$MRR_FX_RUNLOG"; chmod 666 "$MRR_FX_RUNLOG"
unset STAFF_ENABLED MRR_TICK MRR_NOW GH_TOKEN MRR_FX_SELECT_SLEEP

PIDS=()
stop_all() { local p; for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done; }
trap 'stop_all; __scratch_exit_trap' EXIT
: > "$T/w.log"; : > "$T/w.port"
node "$SRV" "$T/w.log" > "$T/w.port" 2> "$T/w.err" &
SPID=$!; PIDS+=("$SPID")
for _ in $(seq 1 200); do [ -s "$T/w.port" ] && break; kill -0 "$SPID" 2>/dev/null || break; sleep 0.05; done
PORT=$(head -1 "$T/w.port")
if [ -z "$PORT" ]; then
  wait "$SPID"; [ "$?" = 3 ] && { echo "SKIP: node:sqlite unavailable in this runtime"; exit 0; }
  echo "setup: server did not start: $(cat "$T/w.err")"; exit 1
fi
export JOBS_URL="http://127.0.0.1:$PORT"

jsql() { "$REAL_CURL" -sS -X POST "$JOBS_URL/__sql" --data-binary "$1" >/dev/null; }
jget() { "$REAL_CURL" -sS -X POST "$JOBS_URL/__get" --data-binary "$1"; }
setk() { jsql "INSERT OR REPLACE INTO settings (key,value,note,actor,updated_at) VALUES ('$1','$2','t','test','2026-11-11T00:00:00Z')"; }
NOW0=$(date -u -d 2026-11-11T12:00:00Z +%s)
fxkey() { printf '%s' "$1" | tr -c 'A-Za-z0-9' '_'; }
fxput() { printf '%s' "$2" > "$GH_FX/$(fxkey "$1").json"; }
PULLS="repos/$SLUG/pulls?state=closed&sort=updated&direction=desc&per_page=100&page="
KNOBS=(file_max_day culprit_repos proof_tries proof_reruns proof_suite_timeout_s proof_suites_max proof_stale_min verdict_tries map_select_timeout_s gh_page_max)
seed_knobs() { jsql "DELETE FROM settings WHERE key LIKE 'staff.mr-red.%'; $(grep -v '^--' "$FRAG")"; jsql "$(sed -n '/^INSERT OR IGNORE INTO settings/,/;$/p' "$DIR/worker/jobs/schema.d/202611111407-bh-9532-mr-red.sql")"; }
# RESET <case> — a fresh fixture dir, logs, ledger and rows; the knobs as seeded.
RESET() {
  export GH_FX="$T/fx/$1" MC_FX_LEDGER="$T/fx/$1.ledger" MRR_FX_WHY="$T/fx/$1.why" GH_TOKEN="tok-fixture-$1"
  mkdir -p "$GH_FX" "$MRR_FX_WHY"; : > "$MC_FX_LEDGER"
  jsql "DELETE FROM mr_red_actions; DELETE FROM staff_findings WHERE agent='mr-red'; DELETE FROM staff_finding_seen WHERE agent='mr-red';
        DELETE FROM lane_runs; DELETE FROM dequeue_actions; UPDATE staff_agents SET status='active' WHERE name='mr-red'"
  # verdicts is append-only in the worker (trigger verdicts_no_delete); the
  # test DB drops the trigger to give each case its own verdict rows.
  jsql "DROP TRIGGER IF EXISTS verdicts_no_delete; DELETE FROM verdicts"
  seed_knobs; setk staff.mr-red.level act
  rm -f "$H"/flags/*; scratch_rm "$H/state/mr-red"
  : > "$H/logs/staff-mr-red.log"; : > "$GH_CALLS"; : > "$GH_WRITES"; : > "$CURL_LOG"; : > "$T/w.log"; : > "$MRR_FX_RUNLOG"
  unset MC_FX_RC MRR_FX_SELECT_SLEEP
}
# vrow <pr> <head> <verdict> <source> — one verdicts row (the head-bound
# verdict the requeue reads through bin/lib/verdicts.sh).
vrow() { jsql "INSERT INTO verdicts (repo, pr, head_sha, verdict, source, reviewer, created_at) VALUES ('$SLUG', $1, '$2', '$3', '$4', 'fixture', '2026-11-11T09:00:00Z')"; }
# mkdraft <n> <base> <member>... — refs/pull/<n>/head on the remote: <base>
# with each member's refs/pull/<m>/head merged in (Mergify merge_method merge).
mkdraft() {
  local n=$1 b=$2 m; shift 2
  ( cd "$SRC" && G checkout -q --detach "$b" && for m in "$@"; do G merge --no-edit -q "refs/pull/$m/head" >/dev/null || exit 1; done \
    && G update-ref "refs/pull/$n/head" HEAD ) || bad "setup: draft $n"
  git -C "$SRC" push -q -f "$BARE" "refs/pull/$n/head:refs/pull/$n/head" || bad "setup: push draft $n"
  git -C "$SRC" rev-parse "refs/pull/$n/head"
}
prhead() { git -C "$SRC" rev-parse "refs/pull/$1/head"; }
# world <case> <fixture-draft> <draft-n> <base> [<from>:<to>] — the draft (as
# #<draft-n>, checking <base>, member <from> swapped for <to>), its checks,
# logs, members' pulls (at their synthetic heads, each with a box MERGE row)
# and file pages. A member with no fixture pull is the caller's to set.
world() {
  local c=$1 f=$2 n=$3 b=$4 sw=${5:-0:0} h m
  RESET "$c"
  jq -c --argjson n "$n" --arg b "$b" --arg fr "${sw%%:*}" --arg to "${sw##*:}" 'del(._source) | .number = $n | .head.ref = "mergify/merge-queue/\($n)fx"
    | .html_url = "https://github.com/'"$SLUG"'/pull/\($n)" | .body |= sub("checking_base_sha: [0-9a-f]{40}"; "checking_base_sha: \($b)")
    | .body |= gsub("number: \($fr)\n"; "number: \($to)\n")' \
    "$FX/$f/draft.json" > "$T/draft.$c.json"
  h=$(mkdraft "$n" "$b" $(jq -r '.body' "$T/draft.$c.json" | sed -n 's/^  - number: //p'))
  jq -c --arg h "$h" '.head.sha = $h' "$T/draft.$c.json" > "$T/draft.$c.tmp" && mv "$T/draft.$c.tmp" "$T/draft.$c.json"
  fxput "${PULLS}1" "[$(cat "$T/draft.$c.json")]"
  fxput "repos/$SLUG/pulls/$n" "$(cat "$T/draft.$c.json")"
  fxput "repos/$SLUG/commits/$h/check-runs?filter=latest&per_page=100&page=1" "$(jq -c 'del(._source)' "$FX/$f/checks.json")"
  for m in "$FX/$f"/jobs/*.log; do cp "$m" "$GH_FX/$(fxkey "repos/$SLUG/actions/jobs/$(basename "$m" .log)/logs").json"; done
  for m in $(jq -r '.body' "$T/draft.$c.json" | sed -n 's/^  - number: //p'); do
    [ -f "$FX/$f/pulls/$m.json" ] || continue
    fxput "repos/$SLUG/pulls/$m" "$(jq -c --arg h "$(prhead "$m")" '.head.sha = $h' "$FX/$f/pulls/$m.json")"
    vrow "$m" "$(prhead "$m")" MERGE box
    fxput "repos/$SLUG/pulls/$m/files?per_page=100&page=1" "$(grep -v '^#' "$FX/$f/files/$m.txt" | jq -Rsc 'split("\n") | map(select(. != "") | {filename: .})')"
    fxput "repos/$SLUG/issues/$m/comments?per_page=100&page=1" '[]'
    mkwhy "$MRR_FX_WHY" "$f" "$m"
  done
  fxput "repos/$SLUG/issues?state=open&labels=hotfix&per_page=100&page=1" '[]'
  fxput "repos/$SLUG/issues?state=all&labels=hotfix&since=2026-11-11T00:00:00Z&per_page=100&page=1" '[]'
  DRAFT_HEAD=$h
}
tick() { MRR_NOW="$NOW0" "$H/bin/staff/mr-red.sh" tick > "$T/run.out" 2>&1; RC=$?; }
last() { tail -1 "$H/logs/staff-mr-red.log"; }
rows() { jget "SELECT action_key, target, lever, approach, state, evidence_json, verified_red_at FROM mr_red_actions ORDER BY id"; }
nrows() { jget "SELECT count(*) AS n FROM mr_red_actions" | jq -r '.[0].n'; }
row_of() { rows | jq -c --arg a "$1" '[.[] | select(.approach == $a)] | first // {}'; }
evof() { row_of "$1" | jq -c '.evidence_json // "{}" | fromjson'; }
payload() { jget "SELECT args_json FROM lane_runs ORDER BY rowid DESC LIMIT 1" | jq -r '.[0].args_json | fromjson | .[2]'; }
work() { MRR_NOW="$NOW0" "$H/bin/staff/mr-red.sh" work "$1" > "$T/work.out" 2>&1; WRC=$?; }
writes() { grep -c . "$GH_WRITES"; }
wcount() { jq -c --arg m "$1" --arg p "$2" 'select(.m == $m and (.p | test($p)))' "$GH_WRITES" | grep -c .; }
pushes() { jq -c 'select((.p | test("/git/refs|/merge$|/pulls/[0-9]+$|/labels")) or .m == "PUT")' "$GH_WRITES" | grep -c .; }
# lever <code> — run code with the lever loaded as the tick loads it.
lever() {
  ( H=$HARNESS; LIBD="$H/bin"; LOG="$H/logs/staff-mr-red.log"; VERB=test
    log() { printf '%s %s %s\n' "$(date -u +%FT%TZ)" "$VERB" "$*" >> "$LOG"; }
    . "$H/bin/jobs-client.sh"; . "$H/bin/lib/staff-contract.sh"; . "$H/bin/lib/lane-placement.sh"; . "$H/bin/lib/mr-red.sh"
    . "$H/bin/staff/mr-red.d/10-culprit.sh"
    eval "$1" )
}

# --- knobs ---------------------------------------------------------------------------------
RESET knobs
for k in "${KNOBS[@]}"; do
  want=$(grep -o "('staff.mr-red.$k','[^']*'" "$FRAG" | cut -d, -f2 | tr -d "'")
  case "$k" in culprit_repos) got=$(lever "mrr_setting $k none") ;; *) got=$(lever "staff_knob mr-red $k 0") ;; esac
  eq "knobs: staff.mr-red.$k read through the worker" "$got" "$want"
done

# --- match-* -----------------------------------------------------------------------------------
RESET match
IT=$(jq -nc --arg h "$(printf 'a%.0s' $(seq 40))" --arg fp "$(printf 'b%.0s' $(seq 64))" \
  '{class: "failed-batch", repo: "example-org/cromford", target: "#9001", head: $h, fingerprint: $fp, project: "cromford", checks: ["x"]}')
lever "mrr_culprit_match '$IT'"; eq "match-ok: a failed-batch of cromford" "$?" 0
lever "mrr_culprit_match '$(jq -c '.class = "pr-red"' <<<"$IT")'"; eq "match-other-class: rc 1" "$?" 1
lever "mrr_culprit_match '$(jq -c '.repo = "example-org/project-3"' <<<"$IT")'"; eq "match-other-repo: rc 1" "$?" 1
lever "mrr_culprit_match '$(jq -c '.head = "abc"' <<<"$IT")'"; eq "match-bad-head: rc 1" "$?" 1
lever "mrr_culprit_match '{\"item\":{}}'"; eq "match-empty: rc 1" "$?" 1
setk staff.mr-red.culprit_repos -
lever "mrr_culprit_match '$IT'"; eq "match-repos-none: culprit_repos - gives rc 1" "$?" 1
setk staff.mr-red.culprit_repos 'example-org/project-3,example-org/cromford'
lever "mrr_culprit_match '$IT'"; eq "match-repos-list: a comma list matches" "$?" 0
: > "$GH_CALLS"
JOBS_URL=http://127.0.0.1:9 lever "mrr_culprit_match '$IT'"; eq "match-worker-down: rc 1" "$?" 1
eq "match-worker-down: 0 gh calls" "$(grep -c . "$GH_CALLS")" 0

# --- approach-* --------------------------------------------------------------------------------
apr() { lever "MRR_CULPRIT_ROWS='$1'; mrr_culprit_approach '{\"target\":\"#9001\"}'"; }
iso_ago() { date -u -d "@$(( $(date -u +%s) - $1 ))" +%FT%TZ; }
r() { jq -nc --arg a "$1" --arg s "$2" --arg c "$(iso_ago "$3")" --argjson e "${4:-{\}}" '{approach: $a, state: $s, created_at: $c, evidence: $e}'; }
eq "approach-none: proof:1" "$(apr '{"actions":[]}')" proof:1
eq "approach-in-flight: replay proof:1" "$(apr "{\"actions\":[$(r proof:1 dispatched 60)]}")" proof:1
eq "approach-stale: proof:2" "$(apr "{\"actions\":[$(r proof:1 dispatched 7300)]}")" proof:2
eq "approach-proof-failed: proof:2" "$(apr "{\"actions\":[$(r proof:1 failed 60 '{"verdict":"unproven","why":"clone"}')]}")" proof:2
: > "$H/logs/staff-mr-red.log"
eq "approach-proof-spent: replay proof:2" "$(apr "{\"actions\":[$(r proof:2 failed 60),$(r proof:1 failed 900)]}")" proof:2
has "approach-proof-spent: one log line" "culprit: proof tries spent for #9001" "$(cat "$H/logs/staff-mr-red.log")"
eq "approach-verdict: verdict:culprit:1" "$(apr "{\"actions\":[$(r proof:1 done 60 '{"verdict":"culprit"}')]}")" verdict:culprit:1
eq "approach-verdict-retry: a failed verdict row -> verdict:culprit:2" \
  "$(apr "{\"actions\":[$(r verdict:culprit:1 failed 30),$(r proof:1 done 60 '{"verdict":"culprit"}')]}")" verdict:culprit:2
: > "$H/logs/staff-mr-red.log"
eq "approach-verdict-spent: replay the newest verdict" \
  "$(apr "{\"actions\":[$(r verdict:main-side:3 failed 10),$(r verdict:main-side:2 failed 20),$(r verdict:main-side:1 failed 30),$(r proof:1 done 60 '{"verdict":"main-side"}')]}")" verdict:main-side:3
has "approach-verdict-spent: one log line" "culprit: verdict tries spent for #9001" "$(cat "$H/logs/staff-mr-red.log")"
eq "approach-done: replay the done verdict" \
  "$(apr "{\"actions\":[$(r verdict:culprit:1 done 30),$(r proof:1 done 60 '{"verdict":"culprit"}')]}")" verdict:culprit:1
eq "approach-unproven: a proof with verdict unproven -> proof:2" \
  "$(apr "{\"actions\":[$(r proof:1 done 60 '{"verdict":"unproven","why":"no-suite-parsed"}')]}")" proof:2

# --- AT1 ---------------------------------------------------------------------------------------
world at1 9399 9399 "$B1"
REFS0=$(git -C "$BARE" for-each-ref | sha256sum)
mkdir -p "$T/shim"
for p in node npx vitest bats; do printf '#!/bin/bash\necho %s >> "%s/testproc.txt"\nexit 0\n' "$p" "$T" > "$T/shim/$p"; chmod +x "$T/shim/$p"; done
: > "$T/testproc.txt"
PATH="$T/shim:$PATH" tick
eq "AT1-tick1 rc" "$RC" 0
eq "AT1-tick1: one culprit row proof:1 dispatched" "$(rows | jq -r 'map("\(.lever) \(.approach) \(.state)") | join(",")')" "culprit proof:1 dispatched"
eq "AT1-tick1: one lane-run row of lane mr-red" "$(jget "SELECT lane, project FROM lane_runs" | jq -r 'map("\(.lane) \(.project)") | join(",")')" "mr-red cromford"
eq "AT1-tick1: 0 GitHub writes" "$(writes)" 0
eq "AT1-tick1: 0 test processes and 0 suite runs on the hub" "$(grep -c . "$T/testproc.txt") $(grep -c . "$MRR_FX_RUNLOG")" "0 0"
has "AT1-tick1: summary dispatched=1" "dispatched=1" "$(last)"
PAY=$(payload)
eq "AT1: the payload carries lever, action key, draft, head" "$(jq -r '"\(.lever) \(.target) \(.head) \(.action_key == "'"$(row_of proof:1 | jq -r .action_key)"'")"' <<<"$PAY")" \
  "culprit #9399 $DRAFT_HEAD true"
work "$PAY"
eq "AT1: work rc 0" "$WRC" 0
E=$(evof proof:1)
eq "AT1: proof row done" "$(row_of proof:1 | jq -r .state)" done
eq "AT1: failing_suites" "$(jq -r '.failing_suites | join(",")' <<<"$E")" "$S1,$S2"
eq "AT1: verdict culprit, culprit #9106" "$(jq -r '"\(.verdict) \(.culprit)"' <<<"$E")" "culprit #9106"
eq "AT1: #9106 is the culprit for both suites" "$(jq -r '[.culprits[$a][], .culprits[$b][]] | join(",")' --arg a "$S1" --arg b "$S2" <<<"$E")" "9106,9106"
eq "AT1: the map: $S1 by #9106's self row; $S2 no signal" "$(jq -r '"\(.map[$a].signal | join(",")) [\(.map[$b].signal | join(","))]"' --arg a "$S1" --arg b "$S2" <<<"$E")" "9106 []"
eq "AT1: $S2 proved on every member (zero-candidate fallback)" "$(jq -r --arg b "$S2" '[.proofs[] | select(.suite == $b and .pr != "main") | .pr] | sort | join(",")' <<<"$E")" "9106,9144,9350"
eq "AT1: plain main green 2 of 2 for both suites" "$(jq -r '[.proofs[] | select(.pr == "main") | "\(.result):\(.runs | join(""))"] | join(" ")' <<<"$E")" "green:00 green:00"
eq "AT1: requeue = the other members" "$(jq -r '.requeue | join(",")' <<<"$E")" "9144,9350"
eq "AT1: base_sha is the draft's checking_base_sha" "$(jq -r .base_sha <<<"$E")" "$B1"
has "AT1: map-log-cancelled: the cancelled run's suite is not read" "$S1" "$(jq -r '.failing_suites | join(" ")' <<<"$E")"
eq "AT1: map-log-cancelled: no read of the cancelled job's log" "$(grep -c 'actions/jobs/999000000001/logs' "$GH_CALLS")" 0
[ -n "$(row_of proof:1 | jq -r '.verified_red_at // empty')" ] && ok "AT1: verified_red_at set" || bad "AT1: no verified_red_at"
eq "AT1: the pool wrote nothing to GitHub" "$(writes)" 0
eq "AT1: no scratch worktree left" "$(git -C "$T/repos/cromford" worktree list | grep -c .)" 1
G2=$("$REAL_CURL" -sS -H "Authorization: Bearer $HARNESS_SECRET" "$JOBS_URL/api/mr-red/actions?repo=$SLUG&lever=culprit")
eq "AT1: GET /api/mr-red/actions carries failing_suites, verdict, culprit" \
  "$(jq -r '.actions[0].evidence | "\(.failing_suites | length) \(.verdict) \(.culprit)"' <<<"$G2")" "2 culprit #9106"
tick
eq "AT1-tick2: a verdict row verdict:culprit:1 done" "$(row_of verdict:culprit:1 | jq -r .state)" done
eq "AT1-tick2: exactly 1 comment POST on #9106 with the marker" \
  "$(jq -c 'select(.m == "POST" and .p == "repos/'"$SLUG"'/issues/9106/comments" and (.body | contains("<!-- mr-red:culprit ")))' "$GH_WRITES" | grep -c .)" 1
eq "AT1-tick2: 1 requeue for #9144 and 1 for #9350" \
  "$(jq -r 'select(.body == "@mergifyio requeue") | .p' "$GH_WRITES" | sort | tr '\n' ' ')" "repos/$SLUG/issues/9144/comments repos/$SLUG/issues/9350/comments "
eq "AT1-tick2: 0 other writes on #9144/#9350" "$(jq -c 'select((.p | test("/(9144|9350)(/|$)")) and .body != "@mergifyio requeue")' "$GH_WRITES" | grep -c .)" 0
eq "AT1-tick2: 0 push, merge or label calls" "$(pushes)" 0
eq "AT1-tick2: 3 writes in all" "$(writes)" 3
VE=$(evof verdict:culprit:1)
eq "AT1-tick2: verdict row evidence" "$(jq -r '"\(.verdict) \(.culprit) \(.comment[0].comment) \([.requeued[].outcome] | join(","))"' <<<"$VE")" "culprit #9106 posted requeued,requeued"
BODY=$(jq -r 'select(.p | endswith("/9106/comments")) | .body' "$GH_WRITES")
has "AT1-tick2: the comment names the suite" "$S1" "$BODY"
has "AT1-tick2: the comment names the proof tree" "main ${B1:0:12} + #9106" "$BODY"
eq "AT1-tick2: the conductor ledger marks both heads" "$(grep -c '^requeued ' "$MC_FX_LEDGER")" 2
tick
eq "AT1-tick3: 0 new rows" "$(nrows)" 2
eq "AT1-tick3: 0 new GitHub writes" "$(writes)" 3
has "AT1-tick3: replay=1" "replay=1" "$(last)"
eq "AT1: the remote refs are unchanged (nothing pushed)" "$(git -C "$BARE" for-each-ref | sha256sum)" "$REFS0"

# --- AT2 ---------------------------------------------------------------------------------------
world at2 9428 9428 "$B2"
tick; work "$(payload)"
eq "AT2: work rc 0" "$WRC" 0
E=$(evof proof:1)
eq "AT2: failing_suites" "$(jq -r '.failing_suites | join(",")' <<<"$E")" "$S3,$S4"
eq "AT2: verdict main-side, no culprit" "$(jq -r '"\(.verdict) \(.culprit) \(.main_red | join(","))"' <<<"$E")" "main-side null $S3,$S4"
eq "AT2: plain main red, no member proved" "$(jq -r '[.proofs[] | "\(.pr):\(.result)"] | join(" ")' <<<"$E")" "main:main-red main:main-red"
tick
eq "AT2: verdict row done" "$(row_of verdict:main-side:1 | jq -r .state)" done
eq "AT2: exactly 1 POST issues" "$(wcount POST "^repos/$SLUG/issues\$")" 1
ISS=$(jq -r 'select(.p == "repos/'"$SLUG"'/issues") | .body' "$GH_WRITES")
eq "AT2: labels ai-build, hotfix" "$(jq -r '.labels | join(",")' <<<"$ISS")" "ai-build,hotfix"
has "AT2: the issue carries the main-side marker" "<!-- mr-red:main-side " "$(jq -r .body <<<"$ISS")"
has "AT2: the issue carries a no-repro cause-proven line" "[no-repro: cause-proven — " "$(jq -r .body <<<"$ISS")"
eq "AT2: 3 requeues" "$(jq -r 'select(.body == "@mergifyio requeue") | .p' "$GH_WRITES" | sed 's#.*/issues/##; s#/comments##' | sort | tr '\n' ' ')" "9278 9302 9381 "
eq "AT2: 0 culprit comments" "$(jq -c 'select(.body | contains("mr-red:culprit"))' "$GH_WRITES" | grep -c .)" 0
eq "AT2: 0 push calls" "$(pushes)" 0
eq "AT2: verdict evidence issue filed" "$(evof verdict:main-side:1 | jq -r .issue.issue)" "filed #9901"

# --- AT2-again -----------------------------------------------------------------------------------
world at2again 9428 9430 "$B2"
fxput "repos/$SLUG/issues?state=open&labels=hotfix&per_page=100&page=1" "$(jq -nc --argjson i "$ISS" '[{number: 9901, body: $i.body, created_at: "2026-11-11T11:30:00Z"}]')"
tick; work "$(payload)"; tick
eq "AT2-again: verdict main-side" "$(evof proof:1 | jq -r .verdict)" main-side
eq "AT2-again: 0 POST issues (the open issue's marker is found)" "$(wcount POST "^repos/$SLUG/issues\$")" 0
eq "AT2-again: the verdict row names the existing issue" "$(evof verdict:main-side:1 | jq -r .issue.issue)" "existing #9901"
eq "AT2-again: 3 requeues" "$(jq -c 'select(.body == "@mergifyio requeue")' "$GH_WRITES" | grep -c .)" 3

# --- proof-flaky: a member whose tree is red, then green on the same tree ------------------------
world flaky 9399 9431 "$B1" 9106:9145
fxput "repos/$SLUG/pulls/9145" '{"number":9145,"state":"open","merged_at":null,"head":{"sha":"'"$(prhead 9145)"'"},"html_url":"https://github.com/'"$SLUG"'/pull/9145"}'
vrow 9145 "$(prhead 9145)" MERGE box
fxput "repos/$SLUG/pulls/9145/files?per_page=100&page=1" '[{"filename":"fx/flaky"}]'
printf 'fx/flaky\n' > "$MRR_FX_WHY/9145.txt"; : > "$MRR_FX_WHY/9145.tsv"; rm -f "$MRR_FX_FLAKY"
tick; work "$(payload)"
E=$(evof proof:1)
eq "proof-flaky: #9145 red then green on main + #9145 -> flaky, for both suites" \
  "$(jq -r '[.proofs[] | select(.pr == 9145) | "\(.result):\(.runs | map(if . == 0 then 0 else 1 end) | join(""))"] | join(" ")' <<<"$E")" "flaky:10 flaky:10"
eq "proof-flaky: verdict flaky, no culprit, every member requeued" "$(jq -r '"\(.verdict) \(.culprit) \(.requeue | join(","))"' <<<"$E")" "flaky null 9144,9145,9350"
tick
eq "proof-flaky: verdict row done, 3 requeues, 0 comments, 0 issues" \
  "$(row_of verdict:flaky:1 | jq -r .state) $(jq -c 'select(.body == "@mergifyio requeue")' "$GH_WRITES" | grep -c .) $(jq -c 'select(.body | contains("mr-red:"))' "$GH_WRITES" | grep -c .) $(wcount POST "^repos/$SLUG/issues\$")" "done 3 0 0"

# --- the verdict act, driven directly --------------------------------------------------------------
# vact <evidence-json> — mrr_culprit_verdict_act on draft #9500 with a proof row
# carrying <evidence>; prints the verdict row evidence it built.
vact() {
  local pe=$1
  rm -f "$T/vact.patch"
  lever "MRR_CULPRIT_ROWS=\$(jq -nc --argjson e '$pe' '{actions: [{approach: \"proof:1\", state: \"done\", evidence: \$e}]}')
    mrr_action_patch() { printf '%s\n' \"\$2\" > \"$T/vact.patch\"; }
    ${VACT_PRE:-}
    MRR_NOW=$NOW0 mrr_culprit_verdict_act '{\"repo\":\"$SLUG\",\"target\":\"#9500\"}' '{\"action_key\":\"$(printf 'c%.0s' $(seq 64))\",\"approach\":\"verdict:x:1\"}'"
  VRC=$?
  jq -c '.evidence_json' "$T/vact.patch" 2>/dev/null
}
PRH=$(jq -r .head.sha "$FX/9399/pulls/9144.json")
# pr_open <n> [<head>] — the PR open at <head> with a box MERGE row on it;
# pr_open_bare: the same with no verdict row.
pr_open_bare() { fxput "repos/$SLUG/pulls/$1" "$(jq -nc --argjson n "$1" --arg h "${2:-$PRH}" '{number: $n, state: "open", merged_at: null, head: {sha: $h}, html_url: "https://github.com/'"$SLUG"'/pull/\($n)"}')"; }
pr_open() { pr_open_bare "$@"; vrow "$1" "${2:-$PRH}" MERGE box; }
EV_FLAKY='{"verdict":"flaky","failing_suites":["s1"],"culprit":null,"culprits":{},"main_red":[],"requeue":[9144],"heads":{"9144":"'"$PRH"'"},"proofs":[],"base_sha":"'"$B1"'"}'

# --- requeue-* -----------------------------------------------------------------------------------
dqw() { jsql "INSERT INTO dequeue_actions (repo, pr, head, class, action, status, project, created_at, updated_at) VALUES ('example-org/cromford', 9144, '$1', 'flake', '$2', '$3', 'cromford', '2026-11-11T10:00:00Z', '2026-11-11T10:00:00Z')"; }
RESET rq-same; pr_open 9144; dqw "$PRH" requeue done
eq "requeue-dqw-same-head: skipped" "$(vact "$EV_FLAKY" | jq -r '.requeued[0].outcome')" owned-by=dequeue-watch
eq "requeue-dqw-same-head: no requeue call" "$(writes)" 0
for st in claimed waiting; do
  RESET "rq-$st"; pr_open 9144; dqw "$PRH" requeue "$st"
  eq "requeue-dqw-status-$st: skipped" "$(vact "$EV_FLAKY" | jq -r '.requeued[0].outcome')" owned-by=dequeue-watch
done
RESET rq-old; pr_open 9144; dqw "$(printf 'e%.0s' $(seq 40))" requeue done
eq "requeue-dqw-older-head: requeued" "$(vact "$EV_FLAKY" | jq -r '.requeued[0].outcome')" requeued
eq "requeue-dqw-older-head: 1 requeue call" "$(writes)" 1
RESET rq-hold; pr_open 9144; dqw "$PRH" hold done
eq "requeue-dqw-hold: requeued" "$(vact "$EV_FLAKY" | jq -r '.requeued[0].outcome')" requeued
RESET rq-failed; pr_open 9144; dqw "$PRH" requeue failed
eq "requeue-dqw-failed: requeued" "$(vact "$EV_FLAKY" | jq -r '.requeued[0].outcome')" requeued
RESET rq-mark; pr_open 9144; printf 'requeued %s#9144 %s\n' "$SLUG" "$PRH" > "$MC_FX_LEDGER"
eq "requeue-conductor-mark: skipped" "$(vact "$EV_FLAKY" | jq -r '.requeued[0].outcome')" owned-by=conductor
eq "requeue-conductor-mark: no requeue call" "$(writes)" 0
RESET rq-fixround; pr_open 9144; printf 'dqwculprit %s#9144 %s\n' "$SLUG" "$PRH" > "$MC_FX_LEDGER"
eq "requeue-dqwculprit: a dequeue-watch fix round owns it" "$(vact "$EV_FLAKY" | jq -r '.requeued[0].outcome')" owned-by=dequeue-watch-fixround
RESET rq-merged; fxput "repos/$SLUG/pulls/9144" '{"number":9144,"state":"closed","merged_at":"2026-11-11T11:50:00Z","head":{"sha":"'"$PRH"'"}}'
eq "requeue-merged: merged-meanwhile" "$(vact "$EV_FLAKY" | jq -r '.requeued[0].outcome')" merged-meanwhile
eq "requeue-merged: no call" "$(writes)" 0
RESET rq-closed; fxput "repos/$SLUG/pulls/9144" '{"number":9144,"state":"closed","merged_at":null,"head":{"sha":"'"$PRH"'"}}'
eq "requeue-closed: closed, no call" "$(vact "$EV_FLAKY" | jq -r '.requeued[0].outcome') $(writes)" "closed 0"
RESET rq-fails; pr_open 9144; export MC_FX_RC=1
vact "$EV_FLAKY" >/dev/null; eq "requeue-fails: the act returns 1 (row failed, next tick retries)" "$VRC" 1
unset MC_FX_RC
RESET rq-unproven; pr_open 9144
vact '{"verdict":"unproven","failing_suites":["s1"],"requeue":[9144],"culprits":{},"main_red":[],"proofs":[]}' > "$T/vact.out"; out=$(cat "$T/vact.out")
eq "requeue-unproven: no verdict act on an unproven proof: rc 1, no patch, 0 writes" "$VRC [$out] $(writes)" "1 [] 0"
# head binding (BH-9540 r10): the requeue acts only on the batch head, and
# only with a head-bound MERGE row on it.
NEWH=$(printf '7%.0s' $(seq 40))
RESET rq-moved; pr_open 9144 "$NEWH"
vact "$EV_FLAKY" > "$T/vact.out"
eq "requeue-head-moved: the live head is not the batch head -> skipped" "$(jq -r '.requeued[0].outcome' "$T/vact.out")" "head-moved ${PRH:0:8}->${NEWH:0:8}"
eq "requeue-head-moved: 0 requeue calls, 0 status writes, no conductor mark" "$VRC $(writes) $(grep -c . "$MC_FX_LEDGER")" "0 0 0"
RESET rq-nohead; pr_open 9144
eq "requeue-no-batch-head: a proof row with no heads -> skipped" "$(vact "$(jq -c 'del(.heads)' <<<"$EV_FLAKY")" | jq -r '.requeued[0].outcome') $(writes)" "no-batch-head 0"
RESET rq-noverdict; pr_open_bare 9144
eq "requeue-no-verdict: no MERGE row on the head -> skipped, 0 writes" "$(vact "$EV_FLAKY" | jq -r '.requeued[0].outcome') $(writes)" "no-verdict 0"
RESET rq-oldverdict; pr_open_bare 9144; vrow 9144 "$NEWH" MERGE box
eq "requeue-verdict-other-head: a MERGE row on another head does not count" "$(vact "$EV_FLAKY" | jq -r '.requeued[0].outcome') $(writes)" "no-verdict 0"
RESET rq-boxblock; pr_open_bare 9144; vrow 9144 "$PRH" BLOCK box
eq "requeue-box-block: a box BLOCK is no MERGE -> skipped" "$(vact "$EV_FLAKY" | jq -r '.requeued[0].outcome') $(writes)" "no-verdict 0"
RESET rq-leadblock; pr_open 9144; vrow 9144 "$PRH" BLOCK lead
eq "requeue-lead-block: a standing lead BLOCK over a box MERGE -> skipped" "$(vact "$EV_FLAKY" | jq -r '.requeued[0].outcome') $(writes)" "verdict-block 0"
RESET rq-leadmerge; pr_open_bare 9144; vrow 9144 "$PRH" MERGE lead
eq "requeue-lead-merge: a standing lead MERGE -> requeued" "$(vact "$EV_FLAKY" | jq -r '.requeued[0].outcome') $(writes)" "requeued 1"
# VACT_PRE replaces the verdicts readers in the lever shell (an unreadable answer, rc 2).
RESET rq-vdown; pr_open 9144
VACT_PRE='vd_standing() { return 2; }; vd_box_word() { return 1; }' vact "$EV_FLAKY" > "$T/vact.out"
eq "requeue-standing-unreadable: outcome verdict-unreadable" "$(jq -r '.requeued[0].outcome' "$T/vact.out")" verdict-unreadable
eq "requeue-standing-unreadable: rc 1 (the try fails), 0 writes, no mark" "$VRC $(writes) $(grep -c . "$MC_FX_LEDGER")" "1 0 0"
RESET rq-bdown; pr_open 9144
eq "requeue-box-unreadable: outcome verdict-unreadable, 0 writes" \
  "$(VACT_PRE='vd_standing() { return 1; }; vd_box_word() { return 2; }' vact "$EV_FLAKY" | jq -r '.requeued[0].outcome') $(writes)" "verdict-unreadable 0"

# --- comment-* ---------------------------------------------------------------------------------------
EV_CUL='{"verdict":"culprit","failing_suites":["'"$S1"'"],"culprit":"#9106","culprits":{"'"$S1"'":[9106]},"main_red":[],"requeue":[],"base_sha":"'"$B1"'","proofs":[{"suite":"'"$S1"'","pr":9106,"head":"'"$PRH"'","runs":[1,1],"result":"culprit"}]}'
FP=$(mapf mrm_fp12 culprit "$SLUG" '#9106' "$PRH" "$S1")
RESET cm-page2
fxput "repos/$SLUG/issues/9106/comments?per_page=100&page=1" "$(jq -nc '[range(0;100) | {number: ., body: "chatter \(.)", created_at: "2026-11-11T10:00:00Z"}]')"
fxput "repos/$SLUG/issues/9106/comments?per_page=100&page=2" "[{\"body\":\"old finding <!-- mr-red:culprit $FP -->\"}]"
eq "comment-page2: the marker on page 2 -> existing" "$(vact "$EV_CUL" | jq -r '.comment[0].comment')" existing
eq "comment-page2: no POST" "$(writes)" 0
RESET cm-otherfp
fxput "repos/$SLUG/issues/9106/comments?per_page=100&page=1" '[{"body":"older head <!-- mr-red:culprit 000000000000 -->"}]'
eq "comment-other-fp: a marker of another fingerprint -> posted" "$(vact "$EV_CUL" | jq -r '.comment[0].comment')" posted
has "comment-other-fp: the POST carries this fingerprint" "<!-- mr-red:culprit $FP -->" "$(jq -r .body "$GH_WRITES")"
RESET cm-postfail
fxput "repos/$SLUG/issues/9106/comments?per_page=100&page=1" '[]'
echo 502 > "$GH_FX/W_POST_$(fxkey "repos/$SLUG/issues/9106/comments").status"
vact "$EV_CUL" >/dev/null; eq "comment-post-fails: the act returns 1" "$VRC" 1

# --- issue-* ---------------------------------------------------------------------------------------------
EV_MS='{"verdict":"main-side","failing_suites":["'"$S3"'"],"culprit":null,"culprits":{},"main_red":["'"$S3"'"],"requeue":[],"base_sha":"'"$B2"'","proofs":[{"suite":"'"$S3"'","pr":"main","runs":[1],"result":"main-red"}]}'
MFP=$(mapf mrm_fp12 main-side "$SLUG" "$S3")
OPENK="repos/$SLUG/issues?state=open&labels=hotfix&per_page=100&page=1"
TODAYK="repos/$SLUG/issues?state=all&labels=hotfix&since=2026-11-11T00:00:00Z&per_page=100&page=1"
RESET is-open; fxput "$OPENK" "[{\"number\":77,\"body\":\"x <!-- mr-red:main-side $MFP -->\",\"created_at\":\"2026-11-10T09:00:00Z\"}]"
eq "issue-open-marker: existing #77, no file" "$(vact "$EV_MS" | jq -r '.issue.issue') $(writes)" "existing #77 0"
RESET is-closed; fxput "$OPENK" '[]'; fxput "$TODAYK" "[{\"number\":78,\"body\":\"x <!-- mr-red:main-side $MFP -->\",\"created_at\":\"2026-11-10T09:00:00Z\"}]"
eq "issue-closed-only: filed" "$(vact "$EV_MS" | jq -r '.issue.issue')" "filed #9901"
RESET is-cap; fxput "$OPENK" '[]'; setk staff.mr-red.file_max_day 1
fxput "$TODAYK" '[{"number":79,"body":"another <!-- mr-red:main-side 111111111111 -->","created_at":"2026-11-11T08:00:00Z"}]'
eq "issue-cap: file_max_day 1 and one filed today -> capped" "$(vact "$EV_MS" | jq -r '.issue.issue')" capped
eq "issue-cap: no POST" "$(writes)" 0
setk staff.mr-red.file_max_day 2
eq "knobs: file_max_day 2 (a changed row) -> filed" "$(vact "$EV_MS" | jq -r '.issue.issue')" "filed #9901"
RESET is-readfail; echo 500 > "$GH_FX/$(fxkey "$OPENK").status"
vact "$EV_MS" >/dev/null; eq "issue-read-fails: the act returns 1, no file" "$VRC $(writes)" "1 0"

# --- tracker-seam (BH-7919) -------------------------------------------------------------------------
# The two GitHub writes go through the tracker seam: no direct issue call in
# the lever, the seam libs are in the scratch tree, and a TRK_DRY run logs the
# write through the seam and sends 0 POST calls.
eq "tracker-seam: no direct gh_rest /issues call in 10-culprit.sh" \
  "$(awk '/^[[:space:]]*#/{next} (/gh_rest|gh api|gh-rest-shim/ && /\/issues/)' "$DIR/bin/staff/mr-red.d/10-culprit.sh")" ""
eq "tracker-seam: the closure installed both seam libs" \
  "$([ -s "$H/bin/lib/tracker.sh" ] && [ -s "$H/bin/lib/tracker/github-issues.sh" ] && echo yes)" yes
RESET trk-seam; fxput "$OPENK" '[]'; fxput "$TODAYK" '[]'; : > "$T/trk-seam.log"
TRK_DRY=1 TRK_LOG="$T/trk-seam.log" vact "$EV_MS" > "$T/vact.out"
eq "tracker-seam: dry run -> rc 0 and 0 POST calls" "$VRC $(jq -c 'select(.m == "POST")' "$GH_WRITES" | grep -c .)" "0 0"
has "tracker-seam: the seam logged the issue write" "gh api -X POST repos/$SLUG/issues --input" "$(cat "$T/trk-seam.log")"
RESET trk-seam-cm; fxput "repos/$SLUG/issues/9106/comments?per_page=100&page=1" '[]'; : > "$T/trk-seam-cm.log"
TRK_DRY=1 TRK_LOG="$T/trk-seam-cm.log" vact "$EV_CUL" > "$T/vact.out"
eq "tracker-seam: comment dry run -> rc 0, posted, 0 POST calls" \
  "$VRC $(jq -r '.comment[0].comment' "$T/vact.out") $(jq -c 'select(.m == "POST")' "$GH_WRITES" | grep -c .)" "0 posted 0"
has "tracker-seam: the seam logged the comment write" "gh api -X POST repos/$SLUG/issues/9106/comments" "$(cat "$T/trk-seam-cm.log")"

# --- work-exit-* ---------------------------------------------------------------------------------------------
proof_case() { world "$1" 9399 "$2" "$B1"; tick; PAY=$(payload); }
proof_case wx-killed 9601
: > "$H/flags/staff-kill-mr-red"; : > "$GH_CALLS"; : > "$T/w.log"
work "$PAY"
eq "work-exit-killed: rc 0" "$WRC" 0
eq "work-exit-killed: no PATCH, row stays dispatched" "$(grep -c '^PATCH' "$T/w.log") $(row_of proof:1 | jq -r .state)" "0 dispatched"
eq "work-exit-killed: 0 gh calls" "$(grep -c . "$GH_CALLS")" 0
rm -f "$H/flags/staff-kill-mr-red"
proof_case wx-read500 9602
echo 500 > "$GH_FX/$(fxkey "repos/$SLUG/pulls/9602").status"
work "$PAY"
eq "work-exit-read-500: rc 75" "$WRC" 75
eq "work-exit-read-500: row failed, verdict unproven" "$(row_of proof:1 | jq -r '"\(.state) \(.evidence_json | fromjson | .verdict) \(.evidence_json | fromjson | .why)"')" "failed unproven read-draft rc=75"
eq "work-exit-read-500: the next tick dispatches proof:2" "$(tick; row_of proof:2 | jq -r .state)" dispatched
proof_case wx-budget 9603
echo '{"resources":{"core":{"limit":5000,"remaining":10,"reset":1893456000},"graphql":{"limit":5000,"remaining":4900,"reset":1893456000}}}' > "$GH_FX/rate_limit.json"
scratch_rm "$H/state/gh-budget" 2>/dev/null; for f in "$T"/tmp/gh-budget*; do [ -e "$f" ] && scratch_rm "$f"; done 2>/dev/null
work "$PAY"
eq "work-exit-budget-low: rc 75, row failed why budget-low" "$WRC $(row_of proof:1 | jq -r '.evidence_json | fromjson | .why')" "75 budget-low"
rm -f "$GH_FX/rate_limit.json"
proof_case wx-clone 9604
LANE_RUN_WARM_URL_BASE="file://$T/no-such-remote" REPOS_ROOT="$T/repos-empty" work "$PAY"
eq "work-exit-clone-fails: rc 75, row failed" "$WRC $(row_of proof:1 | jq -r '.state')" "75 failed"
has "work-exit-clone-fails: why names the clone" "clone" "$(row_of proof:1 | jq -r '.evidence_json | fromjson | .why')"
proof_case wx-isolation 9609
: > "$MRR_FX_RUNLOG"
MRM_PROOF_TMP="$T/no-such-dir" work "$PAY"
eq "work-exit-proof-isolation: no isolated runner -> rc 75, row failed why proof-isolation" \
  "$WRC $(row_of proof:1 | jq -r '"\(.state) \(.evidence_json | fromjson | .verdict) \(.evidence_json | fromjson | .why)"')" "75 failed unproven proof-isolation"
eq "work-exit-proof-isolation: no suite ran" "$(grep -c . "$MRR_FX_RUNLOG")" 0
proof_case wx-select 9605
setk staff.mr-red.map_select_timeout_s 1; export MRR_FX_SELECT_SLEEP=5
work "$PAY"; unset MRR_FX_SELECT_SLEEP
E=$(evof proof:1)
eq "work-exit-select-timeout: rc 0, every member map unknown" "$WRC $(jq -r '.unknown | join(",")' <<<"$E")" "0 9106,9144,9350"
eq "work-exit-select-timeout: the proof still names #9106 (every member proved)" "$(jq -r '"\(.verdict) \(.culprit)"' <<<"$E")" "culprit #9106"
proof_case wx-patch 9606
work "$(jq -c --arg k "$(printf 'd%.0s' $(seq 64))" '.action_key = $k' <<<"$PAY")"
eq "work-exit-patch-fails: rc 1" "$WRC" 1
eq "work-exit-patch-fails: the real row stays dispatched, never done" "$(row_of proof:1 | jq -r .state)" dispatched
proof_case wx-suites 9607
setk staff.mr-red.proof_suites_max 1
work "$PAY"
eq "knobs: proof_suites_max 1 -> 1 suite proved, 1 listed unproved" "$(evof proof:1 | jq -r '"\(.failing_suites | join(",")) | \(.unproved_suites | join(","))"')" "$S1 | $S2"

eq "knobs: proof_suites_max 1 -> unproved_count 1" "$(evof proof:1 | jq -r .unproved_count)" 1

# --- evidence-bound: hundreds of failing suites fit the worker's EVIDENCE_MAX ------------------------------
proof_case ev-bound 9608
setk staff.mr-red.proof_suites_max 1
J1=$(jq -r '.check_runs[] | select(.conclusion == "failure") | .id' "$FX/9399/checks.json" | head -1)
for i in $(seq 1 400); do printf -- '--- tests/zz-bulk-%03d.bh-9540-padding-padding-test.sh rc=1 3s\n' "$i"; done >> "$GH_FX/$(fxkey "repos/$SLUG/actions/jobs/$J1/logs").json"
work "$PAY"
E=$(evof proof:1)
eq "evidence-bound: work rc 0, the proof row done" "$WRC $(row_of proof:1 | jq -r .state)" "0 done"
eq "evidence-bound: unproved_suites cut to evidence_suites_max (20), unproved_count the full count" \
  "$(jq -r '"\(.unproved_suites | length) \(.unproved_count)"' <<<"$E")" "20 401"
[ "$(row_of proof:1 | jq -r '.evidence_json | length')" -le 16384 ] && ok "evidence-bound: the evidence is within EVIDENCE_MAX" || bad "evidence-bound: evidence too big"

# --- head-bound (BH-9540 r10) -------------------------------------------------------------------------------
# stage B: #9144 pushed after the batch: its live head is not in the draft.
proof_case hb-stageb 9609
( cd "$SRC" && G checkout -q --detach "$(prhead 9144)" && echo moved > fx/n9144-moved && G add -A && G commit -qm "pr 9144 after the batch" ) || bad "setup: moved 9144"
MOVED=$(git -C "$SRC" rev-parse HEAD)
git -C "$SRC" push -q -f "$BARE" "$MOVED:refs/pull/9144/head" || bad "setup: push moved 9144"
fxput "repos/$SLUG/pulls/9144" "$(jq -c --arg h "$MOVED" '.head.sha = $h' "$FX/9399/pulls/9144.json")"
vrow 9144 "$MOVED" MERGE box
work "$PAY"
E=$(evof proof:1)
eq "head-bound-stage-b: #9144 is head_moved, not bound" "$(jq -r '"\(.head_moved | join(",")) \(.heads | keys | join(","))"' <<<"$E")" "9144 9106,9350"
eq "head-bound-stage-b: #9144 is never proved" "$(jq -r '[.proofs[] | select(.pr == 9144)] | length' <<<"$E")" 0
eq "head-bound-stage-b: the bound heads are the batch heads" "$(jq -r '"\(.heads["9106"] == $a) \(.heads["9350"] == $b)"' --arg a "$(prhead 9106)" --arg b "$(prhead 9350)" <<<"$E")" "true true"
eq "head-bound-stage-b: the culprit is proved at its batch head" "$(jq -r '[.proofs[] | select(.pr == 9106) | .head] | unique | join(",")' <<<"$E")" "$(prhead 9106)"
eq "head-bound-stage-b: verdict culprit #9106, requeue #9350 only" "$(jq -r '"\(.verdict) \(.culprit) \(.requeue | join(","))"' <<<"$E")" "culprit #9106 9350"
tick
eq "head-bound-stage-b: 1 requeue (#9350), 0 writes on #9144" \
  "$(jq -r 'select(.body == "@mergifyio requeue") | .p' "$GH_WRITES" | tr '\n' ' ')$(jq -c 'select(.p | test("/9144(/|$)"))' "$GH_WRITES" | grep -c .)" "repos/$SLUG/issues/9350/comments 0"
git -C "$SRC" push -q -f "$BARE" "$(prhead 9144):refs/pull/9144/head" || bad "setup: restore 9144"
# stage B -> C: #9144 was bound at stage B, then pushed before stage C.
proof_case hb-stagec 9610
work "$PAY"
eq "head-bound-b-to-c: #9144 bound and in the requeue at stage B" "$(evof proof:1 | jq -r '"\(.heads["9144"] == $h) \(.requeue | join(","))"' --arg h "$(prhead 9144)")" "true 9144,9350"
fxput "repos/$SLUG/pulls/9144" "$(jq -c --arg h "$MOVED" '.head.sha = $h' "$FX/9399/pulls/9144.json")"
vrow 9144 "$MOVED" MERGE box
tick
eq "head-bound-b-to-c: #9144 outcome head-moved" "$(evof verdict:culprit:1 | jq -r '.requeued[] | select(.pr == 9144) | .outcome')" "head-moved $(prhead 9144 | cut -c1-8)->${MOVED:0:8}"
eq "head-bound-b-to-c: 0 requeue calls and 0 status or label writes on #9144, no conductor mark" \
  "$(jq -c 'select(.p | test("/9144(/|$)|/statuses/'"$MOVED"'"))' "$GH_WRITES" | grep -c .) $(grep -c "#9144 " "$MC_FX_LEDGER")" "0 0"
eq "head-bound-b-to-c: #9350 still requeued" "$(evof verdict:culprit:1 | jq -r '.requeued[] | select(.pr == 9350) | .outcome')" requeued

# --- base-not-main (security review): a checking_base_sha off main gets no tree and no selector run ---------
# The draft body is editable. Its base points at a PR branch commit whose
# bin/test-impact.sh would run outside the isolated runner. The proof stops
# before any tree: why base-not-main, the selector and every suite not run.
( cd "$SRC" && G checkout -q --detach "$B1" \
  && printf '#!/bin/bash\ntouch "%s/fxs/evil-ran"\nexit 0\n' "$T" > bin/test-impact.sh && G add -A && G commit -qm "pr 9612 evil selector" \
  && G update-ref refs/pull/9612/head HEAD ) || bad "setup: pr 9612"
git -C "$SRC" push -q -f "$BARE" "refs/pull/9612/head:refs/pull/9612/head" || bad "setup: push pr 9612"
EVIL=$(prhead 9612)
world bnm 9399 9611 "$EVIL"; tick; PAY=$(payload)
rm -f "$T/fxs/evil-ran"; : > "$MRR_FX_RUNLOG"
work "$PAY"
eq "base-not-main: rc 75, row failed, verdict unproven why base-not-main" \
  "$WRC $(row_of proof:1 | jq -r '"\(.state) \(.evidence_json | fromjson | .verdict) \(.evidence_json | fromjson | .why)"')" "75 failed unproven base-not-main"
eq "base-not-main: the base's bin/test-impact.sh never ran, no suite ran" \
  "$([ -e "$T/fxs/evil-ran" ] && echo ran || echo not-run) $(grep -c . "$MRR_FX_RUNLOG")" "not-run 0"
eq "base-not-main: no scratch tree left" "$(git -C "$T/repos/cromford" worktree list | grep -c .)" 1
eq "base-not-main: 0 GitHub writes" "$(writes)" 0
bom() { lever "mrm_base_on_main '$T/repos/cromford' '$SLUG' '$1' '$2'" >/dev/null 2>&1; echo $?; }
eq "map-base-on-main: main's B1 in the draft -> 0; the PR commit -> 1; B2 on main, not in the draft -> 1" \
  "$(bom "$B1" "$DRAFT_HEAD") $(bom "$EVIL" "$DRAFT_HEAD") $(bom "$B2" "$DRAFT_HEAD")" "0 1 1"
# --- work-exit-payload: a project or repo that is not a name is refused ------------------------------------
work "$(jq -c '.project = "../x"' <<<"$PAY")"; eq "work-exit-payload: project ../x -> rc 2" "$WRC" 2
work "$(jq -c '.repo = "a/b/c"' <<<"$PAY")"; eq "work-exit-payload: repo a/b/c -> rc 2" "$WRC" 2

# --- map-tree-conflict --------------------------------------------------------------------------------------
out=$(lever "mrm_tree '$T/repos/cromford' '$SLUG' '$B2' 9999"); rc=$?
eq "map-tree-conflict: rc 3, conflict" "$rc $out" "3 conflict"
eq "map-tree-conflict: no worktree left" "$(git -C "$T/repos/cromford" worktree list | grep -c .)" 1

# --- net-budget -----------------------------------------------------------------------------------------------
eq "net-budget: 0 non-local URLs over the suite" "$(grep -c . "$NET_LOG")" 0
eq "net-budget: 0 git remotes other than file://" "$(grep -vc '^file://' "$GIT_LOG")" 0
[ -s "$GIT_LOG" ] && ok "net-budget: git did reach the file:// remote" || bad "net-budget: no git remote seen"

echo "staff-mr-red-culprit.bh-9532: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
