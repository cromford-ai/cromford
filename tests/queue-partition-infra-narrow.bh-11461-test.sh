#!/bin/bash
# tests/queue-partition-infra-narrow.bh-11461-test.sh — BH-11461: a changed
# test helper under tests/lib/ does not force the serial lane of the merge
# queue. bin/lib/queue-partition.sh qp_impact asks the batch select
# (TI_BATCH_SELECT=1) when the plain answer is `full: infra change
# (tests/lib/<p>)`, and the PR gets the helper's reader suites (its helper
# closure) plus one area scope per helper. Every other full reason, and every
# refusal, keeps the plain answer word for word. Knob QP_INFRA_NARROW (on by
# default; 0 or off restores the serial answer).
#
#   N1   helper + 3 mapped files: scoped, closure suites + area row, a
#        PARTITION-NARROW log line, no always-suite
#   N2   QP_INFRA_NARROW=0 / off: the exact serial line of main
#   N3   helper + the CI workflow, default serial_re: serial path
#   N3b  helper first, then the workflow, serial_re stubbed: serial, plain reason
#   N3c  the workflow first, serial_re stubbed: serial, the workflow's reason
#   N4   tests/lib/scratch.sh (rules infra row): serial
#   N5   a helper no suite reaches: serial
#   N6   helper + an unknown-reach path: serial
#   N7   helper + a catalog path with a rules infra row: serial
#   N8   helper + .mergify.yml, default and stubbed serial_re: serial
#   N9   a root with no bin/lib/ci-batch-escalate.sh: serial (fail closed)
#   N10  QP_INFRA_NARROW=yes / empty: on
#   N11  a catalog data file with a specific map row: scoped (main's answer)
#   N12  a catalog path with a rules infra row, alone: serial, its own reason
#   N13  qp_partition + qp_scopes_json over narrowed .impact files
#   N14  a comment-only helper change (TI_NAMED_BASE set): scoped
#   N15  two helpers: scoped, both area rows
#   N16  a batch select that fails: serial, the plain reason
#   N16b a non-helper full reason, a batch select that places it: serial
#   N17  bin/queue-lanes-report.sh counts no PARTITION-NARROW line
#
# QP_LIB (env) picks the lib under test; default the worktree's. Run against
# main's lib, N1 goes red.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/queue-partition-infra-narrow.bh-11461-test.sh
set -uo pipefail
# TEST-CHANGE (BH-11464, direct lane scopes): this suite pins the impact-mode scopes (a scope is a suite);
# the default is now QP_SCOPE_MODE=direct, tested in tests/queue-lanes-direct.bh-11464-test.sh (D13: a helper).
export QP_SCOPE_MODE=impact
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

QP_LIB="${QP_LIB:-$DIR/bin/lib/queue-partition.sh}"
[ -r "$QP_LIB" ] || { echo "FAIL: $QP_LIB is not readable"; echo "PASS=0 FAIL=1"; exit 1; }

# ── The fixture root: the real selector and rules lib, fixture rules and map ──
R="$T/r"
mkdir -p "$R/bin/lib" "$R/tests/lib" "$R/catalog/ci-batch-escalate.d" "$R/.github/workflows"
cp "$DIR/bin/test-impact.sh" "$R/bin/test-impact.sh"
# The closure holds bin/lib/ci-batch-escalate.sh, the rules lib the narrowing reads.
scratch_install_closure bin/test-impact.sh "$R" >/dev/null
printf '%s\t%s\t%s\n' \
  'tests/lib/scratch.sh' infra 'fixture: the global helper' \
  'catalog/tiers.tsv' infra 'fixture: selection config' \
  '.github/' escalate 'fixture: the workflows' \
  '.mergify.yml' escalate 'fixture: the queue config' \
  '.github/workflows/*.yml' allow 'fixture: a workflow selects its readers in a batch' \
  > "$R/catalog/ci-batch-escalate.d/fixture.tsv"
# helper.sh is read by h1 and h2; inner.sh sources helper.sh (so it is in
# helper.sh's closure) and is read by i; orphan.sh has no reader.
printf '#!/bin/bash\nhelper_fn() { :; }\n' > "$R/tests/lib/helper.sh"
printf '#!/bin/bash\n. "${BASH_SOURCE[0]%%/*}/helper.sh"\ninner_fn() { :; }\n' > "$R/tests/lib/inner.sh"
printf '#!/bin/bash\norphan_fn() { :; }\n' > "$R/tests/lib/orphan.sh"
printf '#!/bin/bash\nscratch_fn() { :; }\n' > "$R/tests/lib/scratch.sh"
MAP="$T/map"
{
  printf 'tests/always-test.sh\t*\n'
  for s in a b c; do printf 'tests/%s-test.sh\tbin/%s.sh\n' "$s" "$s"; done
  printf 'tests/h1-test.sh\ttests/lib/helper.sh\n'
  printf 'tests/h2-test.sh\ttests/lib/helper.sh\n'
  printf 'tests/i-test.sh\ttests/lib/inner.sh\n'
  printf 'tests/s-test.sh\ttests/lib/scratch.sh\n'
  printf 'tests/t-test.sh\tcatalog/tiers.tsv\n'
  printf 'tests/d-test.sh\tcatalog/data.json\n'
  printf 'tests/w-test.sh\t.github/workflows/harness-ci.yml\n'
  printf 'tests/m-test.sh\t.mergify.yml\n'
} | LC_ALL=C sort > "$MAP"
for s in $(cut -f1 "$MAP" | sort -u); do printf '#!/bin/bash\n:\n' > "$R/$s"; done
for f in a b c; do printf '#!/bin/bash\n:\n' > "$R/bin/$f.sh"; done
printf 'a\tfixture\n' > "$R/catalog/tiers.tsv"
printf '{"fixture":1}\n' > "$R/catalog/data.json"
printf 'name: fixture\n' > "$R/.github/workflows/harness-ci.yml"
printf 'queue_rules: []\n' > "$R/.mergify.yml"

# imp <case> <root> <path>... — qp_impact on those changed paths, with an mc_log
# stub that writes $T/<case>/log. QP_SR (env) stubs the serial_re row.
imp() {
  local c="$1" root="$2"; shift 2
  mkdir -p "$T/$c"; printf '%s\n' "$@" > "$T/$c/changed"; : > "$T/$c/log"
  ( HARNESS="$root"; unset H
    . "$QP_LIB"
    mc_log() { printf '%s\n' "$*" >> "$T/$c/log"; }
    if [ -n "${QP_SR:-}" ]; then
      eval "setting_get() { [ \"\$1\" = queue_partition.serial_re ] && { printf '%s' '$QP_SR'; return 0; }; return 2; }"
    fi
    qp_impact "$T/$c/changed" "$MAP" ) > "$T/$c/out" 2> "$T/$c/err"
}
line1() { head -1 "$T/$1/out"; }
has() { grep -qxF -- "$2" "$T/$1/out"; }

# ── N1: the helper and three mapped files take the scoped lane ──────────────
imp n1 "$R" tests/lib/helper.sh bin/a.sh bin/b.sh bin/c.sh
[ "$(line1 n1)" = lane=scoped ] && ok || bad "N1 a tests/lib helper PR is lane=scoped: $(cat "$T/n1/out") $(tail -3 "$T/n1/err")"
for s in tests/h1-test.sh tests/h2-test.sh tests/i-test.sh tests/a-test.sh tests/b-test.sh tests/c-test.sh tests/lib/helper.sh; do
  has n1 "$s" && ok || bad "N1 scopes hold $s: $(tr '\n' ' ' < "$T/n1/out")"
done
has n1 tests/always-test.sh && bad "N1 the always-suite is not a scope: $(tr '\n' ' ' < "$T/n1/out")" || ok
grep -q '^PARTITION-NARROW tests/lib/helper.sh suites=[0-9][0-9]*$' "$T/n1/log" && ok \
  || bad "N1 logs PARTITION-NARROW tests/lib/helper.sh suites=<n>: $(cat "$T/n1/log")"
grep -qx 'PARTITION-NARROW tests/lib/helper.sh suites=6' "$T/n1/log" && ok \
  || bad "N1 suites= counts the 6 non-always suites, not the area row: $(cat "$T/n1/log")"

# ── N2: the knob off is main's answer, byte for byte ────────────────────────
for v in 0 off; do
  QP_INFRA_NARROW=$v imp "n2$v" "$R" tests/lib/helper.sh bin/a.sh bin/b.sh bin/c.sh
  [ "$(cat "$T/n2$v/out")" = 'lane=serial reason=full: infra change (tests/lib/helper.sh)' ] && ok \
    || bad "N2 QP_INFRA_NARROW=$v gives the serial line of main: $(cat "$T/n2$v/out")"
  [ -s "$T/n2$v/log" ] && bad "N2 QP_INFRA_NARROW=$v logs no PARTITION-NARROW: $(cat "$T/n2$v/log")" || ok
done

# ── N3: the CI workflow keeps the serial lane ───────────────────────────────
imp n3 "$R" tests/lib/helper.sh .github/workflows/harness-ci.yml
[ "$(line1 n3)" = 'lane=serial reason=serial path (.github/workflows/harness-ci.yml)' ] && ok \
  || bad "N3 helper + workflow, default serial_re: serial path: $(line1 n3)"
QP_SR='^nomatch$' imp n3b "$R" tests/lib/helper.sh .github/workflows/harness-ci.yml
[ "$(cat "$T/n3b/out")" = 'lane=serial reason=full: infra change (tests/lib/helper.sh)' ] && ok \
  || bad "N3b helper then workflow, serial_re stubbed: serial with the plain reason: $(cat "$T/n3b/out")"
QP_SR='^nomatch$' imp n3c "$R" .github/workflows/harness-ci.yml tests/lib/helper.sh
[ "$(cat "$T/n3c/out")" = 'lane=serial reason=full: infra change (.github/workflows/harness-ci.yml)' ] && ok \
  || bad "N3c workflow first, serial_re stubbed: serial with the workflow's reason: $(cat "$T/n3c/out")"

# ── N4-N7: the refusals keep the plain reason ───────────────────────────────
imp n4 "$R" tests/lib/scratch.sh
[ "$(cat "$T/n4/out")" = 'lane=serial reason=full: infra change (tests/lib/scratch.sh)' ] && ok \
  || bad "N4 the global helper (rules infra row) stays serial: $(cat "$T/n4/out")"
imp n5 "$R" tests/lib/orphan.sh
[ "$(cat "$T/n5/out")" = 'lane=serial reason=full: infra change (tests/lib/orphan.sh)' ] && ok \
  || bad "N5 a helper no suite reaches stays serial: $(cat "$T/n5/out")"
imp n6 "$R" tests/lib/helper.sh bin/brand-new.sh
[ "$(cat "$T/n6/out")" = 'lane=serial reason=full: infra change (tests/lib/helper.sh)' ] && ok \
  || bad "N6 helper + an unknown-reach path stays serial: $(cat "$T/n6/out")"
imp n7 "$R" tests/lib/helper.sh catalog/tiers.tsv
[ "$(cat "$T/n7/out")" = 'lane=serial reason=full: infra change (tests/lib/helper.sh)' ] && ok \
  || bad "N7 helper + a rules-infra catalog path stays serial: $(cat "$T/n7/out")"

# ── N8: .mergify.yml keeps the serial lane ──────────────────────────────────
imp n8 "$R" tests/lib/helper.sh .mergify.yml
[ "$(line1 n8)" = 'lane=serial reason=serial path (.mergify.yml)' ] && ok \
  || bad "N8 helper + .mergify.yml, default serial_re: serial path: $(line1 n8)"
QP_SR='^nomatch$' imp n8b "$R" tests/lib/helper.sh .mergify.yml
[ "$(cat "$T/n8b/out")" = 'lane=serial reason=full: infra change (tests/lib/helper.sh)' ] && ok \
  || bad "N8b helper + .mergify.yml, serial_re stubbed: serial with the plain reason: $(cat "$T/n8b/out")"

# ── N9: no rules lib in the root fails closed ───────────────────────────────
R9="$T/r9"; cp -a "$R" "$R9"
rm -f "$R9/bin/lib/ci-batch-escalate.sh"
imp n9 "$R9" tests/lib/helper.sh bin/a.sh
[ "$(cat "$T/n9/out")" = 'lane=serial reason=full: infra change (tests/lib/helper.sh)' ] && ok \
  || bad "N9 a root with no ci-batch-escalate.sh stays serial: $(cat "$T/n9/out")"

# ── N10: any value but 0/off is on ──────────────────────────────────────────
QP_INFRA_NARROW=yes imp n10y "$R" tests/lib/helper.sh bin/a.sh
[ "$(line1 n10y)" = lane=scoped ] && ok || bad "N10 QP_INFRA_NARROW=yes is on: $(cat "$T/n10y/out")"
QP_INFRA_NARROW= imp n10e "$R" tests/lib/helper.sh bin/a.sh
[ "$(line1 n10e)" = lane=scoped ] && ok || bad "N10 QP_INFRA_NARROW empty is on: $(cat "$T/n10e/out")"

# ── N11 / N12: catalog paths (main's plain select already decides) ──────────
imp n11 "$R" catalog/data.json
[ "$(line1 n11)" = lane=scoped ] && has n11 tests/d-test.sh && ok \
  || bad "N11 a catalog data file with a specific map row is scoped: $(cat "$T/n11/out") $(tail -3 "$T/n11/err")"
imp n12 "$R" catalog/tiers.tsv
[ "$(cat "$T/n12/out")" = 'lane=serial reason=full: infra change (catalog/tiers.tsv)' ] && ok \
  || bad "N12 a rules-infra catalog path alone stays serial: $(cat "$T/n12/out")"

# ── N13: the narrowed .impact files partition and upload as any other ──────
P="$T/n13p"; mkdir -p "$P"
imp n13a "$R" tests/lib/helper.sh bin/a.sh; cp "$T/n13a/out" "$P/201.impact"
imp n13b "$R" tests/lib/helper.sh bin/b.sh; cp "$T/n13b/out" "$P/202.impact"
imp n13c "$R" bin/c.sh;                     cp "$T/n13c/out" "$P/203.impact"
OUT=$( ( . "$QP_LIB"; qp_partition "$P" ) 2>&1 )
pid() { awk -F'\t' -v p="$1" '$1 == p { print $2 }' <<<"$OUT"; }
[ "$(pid 201)" = p201 ] && [ "$(pid 202)" = p201 ] && [ "$(pid 203)" = p203 ] && ok \
  || bad "N13 two PRs on one helper share a partition, a disjoint PR is apart: $OUT"
J=$( ( . "$QP_LIB"; qp_scopes_json "$T/n1/out" ) 2>&1 )
jq -e '.all_scopes == false and (.scopes | index("tests_lib_helper.sh") != null)' <<<"$J" >/dev/null && ok \
  || bad "N13 qp_scopes_json of N1 holds tests_lib_helper.sh: $J"

# ── N14: a comment-only helper change ───────────────────────────────────────
R14="$T/r14"; cp -a "$R" "$R14"
( cd "$R14" && git init -q && git -c user.email=fixture@example.invalid -c user.name=fixture add -A \
  && git -c user.email=fixture@example.invalid -c user.name=fixture commit -qm base ) >/dev/null 2>&1
printf '#!/bin/bash\n# a fixture comment\nhelper_fn() { :; }\n' > "$R14/tests/lib/helper.sh"
TI_NAMED_BASE=HEAD imp n14 "$R14" tests/lib/helper.sh
[ "$(line1 n14)" = lane=scoped ] && has n14 tests/lib/helper.sh && ok \
  || bad "N14 a comment-only helper change is scoped: $(cat "$T/n14/out") $(tail -3 "$T/n14/err")"

# ── N15: two helpers, two area rows ─────────────────────────────────────────
imp n15 "$R" tests/lib/helper.sh tests/lib/inner.sh
[ "$(line1 n15)" = lane=scoped ] && has n15 tests/lib/helper.sh && has n15 tests/lib/inner.sh && has n15 tests/i-test.sh && ok \
  || bad "N15 two helpers: scoped with both area rows: $(tr '\n' ' ' < "$T/n15/out")"

# ── N16: a batch select that fails keeps the plain answer ───────────────────
R16="$T/r16"; mkdir -p "$R16/bin/lib" "$R16/catalog"
scratch_install_closure bin/lib/ci-batch-escalate.sh "$R16" >/dev/null; cp -r "$R/catalog/ci-batch-escalate.d" "$R16/catalog/"
cat > "$R16/bin/test-impact.sh" <<'STUB'
#!/bin/bash
# fixture stub: plain select answers infra, batch select prints a row and fails
if [ "${TI_BATCH_SELECT:-}" = 1 ]; then printf 'tests/h1-test.sh\tsource\ttests/lib/helper.sh\n'; exit 1; fi
printf 'tests/h1-test.sh\tfull\tfull: infra change (tests/lib/helper.sh)\n'
STUB
imp n16 "$R16" tests/lib/helper.sh
[ "$(cat "$T/n16/out")" = 'lane=serial reason=full: infra change (tests/lib/helper.sh)' ] && ok \
  || bad "N16 a failing batch select keeps the serial plain answer: $(cat "$T/n16/out")"

# N16b: the narrowing never applies to a full reason that is not a tests/lib/
# infra change, even when the batch select could place the paths.
R16b="$T/r16b"; mkdir -p "$R16b/bin/lib" "$R16b/catalog"
scratch_install_closure bin/lib/ci-batch-escalate.sh "$R16b" >/dev/null; cp -r "$R/catalog/ci-batch-escalate.d" "$R16b/catalog/"
cat > "$R16b/bin/test-impact.sh" <<'STUB'
#!/bin/bash
# fixture stub: plain select answers unknown reach, batch select places it
if [ "${TI_BATCH_SELECT:-}" = 1 ]; then printf 'tests/h1-test.sh\tsource\tbin/x.sh\n'; exit 0; fi
printf 'tests/h1-test.sh\tfull\tfull: unknown reach (bin/x.sh)\n'
STUB
imp n16b "$R16b" bin/x.sh
[ "$(cat "$T/n16b/out")" = 'lane=serial reason=full: unknown reach (bin/x.sh)' ] && ok \
  || bad "N16b a full reason other than a tests/lib infra change is never narrowed: $(cat "$T/n16b/out")"

# ── N17: the lanes report does not count a PARTITION-NARROW line ────────────
SLUG=fixture-org/fixture-repo
CONF="$T/n17.conf"; printf 'slug=%s\nbatch_size=3\nmax_parallel_checks=6\n' "$SLUG" > "$CONF"
: > "$T/n17.ledger"
{ printf '2026-11-02 10:00:00Z PARTITION %s#41@0123456789ab lane=scoped scopes=2 reason=2 impact suite(s)\n' "$SLUG"
  printf '2026-11-02 10:00:00Z PARTITION-SCOPES %s#41@0123456789ab tests_h1-test.sh,tests_lib_helper.sh\n' "$SLUG"
} > "$T/n17a.log"
{ printf '2026-11-02 10:00:00Z PARTITION-NARROW tests/lib/helper.sh suites=1\n'; cat "$T/n17a.log"; } > "$T/n17b.log"
rep() { ( export NOW="$(date -u -d '2026-11-03T00:00:00Z' +%s)" HARNESS="$T/nowhere"
          bash "$DIR/bin/queue-lanes-report.sh" --conf "$CONF" --slug "$SLUG" --log "$1" --ledger-log "$T/n17.ledger" --last 3d ) 2>&1; }
A=$(rep "$T/n17a.log"); RA=$?; Bo=$(rep "$T/n17b.log"); RB=$?
[ "$RA" = 0 ] && [ "$RB" = 0 ] && [ "$A" = "$Bo" ] && grep -q $'^2026-11-02\t1\t' <<<"$A" && ok \
  || bad "N17 a PARTITION-NARROW line changes no report count (rc $RA/$RB): $A /// $Bo"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
