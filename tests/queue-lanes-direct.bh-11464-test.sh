#!/bin/bash
# tests/queue-lanes-direct.bh-11464-test.sh — direct lane scopes (2026-12-05).
# QP_SCOPE_MODE=direct (the default) gives a PR one scope per changed file's AREA
# key plus the suites that reach a changed file directly (--why kinds self, named,
# reads, regression or learned with a path), so unrelated PRs get disjoint scopes. Mode
# `impact` is the old behaviour, byte for byte.
#
#   D1  two PRs on unrelated small libs: disjoint scopes + two partitions in
#       direct mode, ONE partition in impact mode (a shared closure hub)
#   D2  two PRs that edit the same file share a scope
#   D3  a rendered file and a fragment of that render share a scope
#   D4  docs only is the one scope _docs (never scopeless)
#   D5  every serial rule still wins in direct mode
#   D6  impact mode output is the pre-change output (literal, 3 fixture PRs)
#   D7  an unknown QP_SCOPE_MODE reads as impact; unset and empty read as direct
#   D8  a scope name over 100 chars keeps a prefix + hash: no truncation clash
#   D9  the knob JSON, its fallback in the lib, and the area rules (.d, ignored)
#   D10 the PARTITION log reason reads `direct: <n> area(s), <m> suite(s)`
#   D11 a learned row that names a path is a direct scope; a learned `*` row is not
#   D12 a plan file or a note beside code adds no key: two PRs that each carry one
#       stay disjoint; a prompt keeps its own key
#
# Every case writes under its own $T dir. No network, no vendor call.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/queue-lanes-direct.bh-11464-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
unset QP_SCOPE_MODE QP_MAX_FILES QP_LABELS QP_TITLE QP_HEAD_REF QP_META_FILE
QP_LIB="$DIR/bin/lib/queue-partition.sh"

# ── the fixture tree: its own bin/test-impact.sh and a hand-written map ─────
R="$T/r"; mkdir -p "$R/bin/lib/rb" "$R/tests" "$R/docs" "$R/catalog/splits.d" "$R/config/rb-plan.d" "$R/.github" "$R/.harness/specs/X-1"
cp "$DIR/bin/test-impact.sh" "$R/bin/test-impact.sh"
scratch_install_closure bin/test-impact.sh "$R" >/dev/null
MAP="$T/map"
{
  printf 'tests/always-test.sh\t*\n'
  # two unrelated small libs reached by 30 suites through ONE hub (closure)
  for i in $(seq 1 30); do
    printf 'tests/hub%s-test.sh\tbin/lib/additive-overlap.sh\n' "$i"
    printf 'tests/hub%s-test.sh\tbin/lib/claude-cli-pin.sh\n' "$i"
  done
  printf 'tests/ao-test.sh\tbin/lib/additive-overlap.sh\n'
  printf 'tests/pin-test.sh\tbin/lib/claude-cli-pin.sh\n'
  printf 'tests/pin-test.sh\tbin/claude-cli-pin.sh\n'
  for s in a b foo1; do printf 'tests/%s-test.sh\tbin/%s.sh\n' "$s" "$s"; done
  printf 'tests/plan-new-test.sh\ttests/plan-new-test.sh\n'
  printf 'tests/rb-test.sh\tbin/lib/rb/plan.sh\n'
  printf 'tests/rb-test.sh\tconfig/rb-plan.d/\n'
  printf 'tests/knob-test.sh\tcatalog/lanes.d/\n'
  printf 'tests/gh-test.sh\t.github/\n'
} | LC_ALL=C sort > "$MAP"
for s in $(cut -f1 "$MAP" | sort -u); do printf '#!/bin/bash\n:\n' > "$R/$s"; done
# ao-test.sh NAMES a function additive-overlap.sh defines: a `named` row.
printf '#!/bin/bash\nao_entry_fn\n' > "$R/tests/ao-test.sh"
for f in bin/a.sh bin/b.sh bin/foo1.sh bin/claude-cli-pin.sh bin/lib/claude-cli-pin.sh bin/lib/rb/plan.sh config/rb-plan.d/0100-x.txt \
         tests/plan-new-test.sh docs/guide.md .harness/specs/X-1/plan.md; do mkdir -p "$R/$(dirname "$f")"; printf '#!/bin/bash\n:\n' > "$R/$f"; done
printf '#!/bin/bash\nao_entry_fn() { :; }\n' > "$R/bin/lib/additive-overlap.sh"
mkdir -p "$R/catalog/lanes.d/_lib.plan-hotspot.knobs.d" "$R/catalog/lanes.d/merge-conductor.knobs.d"
: > "$R/catalog/lanes.d/_lib.plan-hotspot.knobs.d/K1.json"; : > "$R/catalog/lanes.d/merge-conductor.knobs.d/K2.json"
printf 'bin/lib/rb/plan.sh\tconfig/rb-plan.d/\t644\n' > "$R/catalog/splits.d/x.tsv"
{ printf '# list files\n'
  printf 'catalog/lanes.json\tignored catalog/lanes.d/\tgit-ignored render\n'
  printf 'bin/lib/rb/plan.sh\trendered config/rb-plan.d/\trender\n'
} > "$R/catalog/list-files.tsv"

# imp <mode|-> <out> <path>... — qp_impact on those paths, in a mode ("-" = unset).
imp() {
  local mode="$1" out="$2"; shift 2
  printf '%s\n' "$@" > "$T/changed"
  ( HARNESS="$R"; unset H QP_SCOPE_MODE; [ "$mode" != - ] && export QP_SCOPE_MODE="$mode"; . "$QP_LIB"; qp_impact "$T/changed" "$MAP" ) > "$out" 2>"$T/imp.err"
}
part() { ( . "$QP_LIB"; qp_partition "$1" ) 2>/dev/null; }
pid() { awk -F'\t' -v p="$2" '$1 == p { print $2 }' <<<"$1"; }
scopes() { tail -n +2 "$1" | tr '\n' ' '; }
shares() { comm -12 <(tail -n +2 "$1" | sort -u) <(tail -n +2 "$2" | sort -u) | grep -c .; }

# ── D1: unrelated small libs ────────────────────────────────────────────────
P="$T/d1d"; mkdir -p "$P"; Q="$T/d1i"; mkdir -p "$Q"
imp direct "$P/1.impact" bin/lib/additive-overlap.sh tests/plan-new-test.sh .harness/specs/X-1/plan.md
imp direct "$P/2.impact" bin/lib/claude-cli-pin.sh bin/claude-cli-pin.sh
imp impact "$Q/1.impact" bin/lib/additive-overlap.sh tests/plan-new-test.sh .harness/specs/X-1/plan.md
imp impact "$Q/2.impact" bin/lib/claude-cli-pin.sh bin/claude-cli-pin.sh
head -1 "$P/1.impact" | grep -qx 'lane=scoped' && head -1 "$P/2.impact" | grep -qx 'lane=scoped' && ok || bad "D1 both scoped: $(cat "$P/1.impact" "$P/2.impact") $(cat "$T/imp.err")"
[ "$(shares "$P/1.impact" "$P/2.impact")" = 0 ] && ok || bad "D1 direct scopes are disjoint: $(scopes "$P/1.impact") | $(scopes "$P/2.impact")"
OUT=$(part "$P"); [ -n "$(pid "$OUT" 1)" ] && [ "$(pid "$OUT" 1)" != "$(pid "$OUT" 2)" ] && ok || bad "D1 two partitions in direct mode: $OUT"
[ "$(grep -c . "$P/1.impact")" -le 8 ] && ok || bad "D1 the scopes are few, not hundreds: $(grep -c . "$P/1.impact")"
[ "$(shares "$Q/1.impact" "$Q/2.impact")" -ge 30 ] && ok || bad "D1 impact mode shares the hub suites: $(shares "$Q/1.impact" "$Q/2.impact")"
OUT=$(part "$Q"); [ "$(pid "$OUT" 1)" = "$(pid "$OUT" 2)" ] && [ -n "$(pid "$OUT" 1)" ] && ok || bad "D1 one partition in impact mode: $OUT"
grep -qx 'tests/ao-test.sh' "$P/1.impact" && ok || bad "D1 a suite naming a changed function is a direct scope (named): $(scopes "$P/1.impact")"
grep -q '^tests/hub' "$P/1.impact" && bad "D1 closure/source hub suites stay out of direct scopes" || ok
grep -qx 'tests/always-test.sh' "$P/1.impact" && bad "D1 always-suites stay out" || ok

# ── D2: the same file ───────────────────────────────────────────────────────
P="$T/d2"; mkdir -p "$P"
imp direct "$P/1.impact" bin/a.sh docs/guide.md; imp direct "$P/2.impact" bin/a.sh bin/b.sh; imp direct "$P/3.impact" bin/b.sh
[ "$(shares "$P/1.impact" "$P/2.impact")" -ge 1 ] && ok || bad "D2 PRs on bin/a.sh share a scope"
grep -qx 'bin/a.sh' "$P/1.impact" && ok || bad "D2 the changed path is its own area: $(scopes "$P/1.impact")"
OUT=$(part "$P"); [ "$(pid "$OUT" 1)" = "$(pid "$OUT" 2)" ] && [ "$(pid "$OUT" 2)" = "$(pid "$OUT" 3)" ] && ok || bad "D2 a chain is one partition: $OUT"

# ── D3: a render and its fragment ───────────────────────────────────────────
P="$T/d3"; mkdir -p "$P"
imp direct "$P/1.impact" bin/lib/rb/plan.sh; imp direct "$P/2.impact" config/rb-plan.d/0100-x.txt
[ "$(shares "$P/1.impact" "$P/2.impact")" -ge 1 ] && ok || bad "D3 render + fragment share a scope: $(scopes "$P/1.impact") | $(scopes "$P/2.impact") $(cat "$T/imp.err")"
grep -qx 'bin/lib/rb/plan.sh' "$P/2.impact" && ok || bad "D3 the fragment's area is the render path: $(scopes "$P/2.impact")"
# the same unification through the list-files `rendered` row alone
printf '' > "$R/catalog/splits.d/x.tsv"
imp direct "$P/3.impact" config/rb-plan.d/0100-x.txt
grep -qx 'bin/lib/rb/plan.sh' "$P/3.impact" && ok || bad "D3 list-files rendered row also unifies: $(scopes "$P/3.impact")"
printf 'bin/lib/rb/plan.sh\tconfig/rb-plan.d/\t644\n' > "$R/catalog/splits.d/x.tsv"

# ── D4: docs only ───────────────────────────────────────────────────────────
imp direct "$T/d4.impact" docs/guide.md
[ "$(cat "$T/d4.impact")" = $'lane=scoped\n_docs' ] && ok || bad "D4 docs-only is _docs: $(cat "$T/d4.impact") $(cat "$T/imp.err")"
imp direct "$T/d4b.impact" docs/guide.md .harness/specs/X-1/plan.md
[ "$(cat "$T/d4b.impact")" = $'lane=scoped\n_docs' ] && ok || bad "D4 docs + spec plan is one _docs: $(cat "$T/d4b.impact")"
[ "$(grep -c . "$T/d4.impact")" -ge 2 ] && ok || bad "D4 no PR is ever scopeless"

# ── D5: every serial rule still wins in direct mode ─────────────────────────
serial() { # serial <case> <reason-substring> <path>...
  local c="$1" want="$2"; shift 2; imp direct "$T/d5.impact" "$@"
  case "$(head -1 "$T/d5.impact")" in "lane=serial reason="*"$want"*) ok ;; *) bad "D5 $c must be serial ($want): $(head -1 "$T/d5.impact")" ;; esac
}
serial github 'serial path (.github/x.yml)' .github/x.yml
serial new-file 'unknown reach (bin/x2.sh)' bin/x2.sh
mapfile -t MANY < <(for i in $(seq 1 26); do echo "docs/n$i.md"; done)
serial too-many 'too-many-files (26 > 25)' "${MANY[@]}"
printf 'bin/a.sh\n' > "$T/changed"
run1() { ( HARNESS="$R"; unset H; . "$QP_LIB"; "$@"; qp_impact "$T/changed" "$MAP" ) | head -1; }
[ "$( ( HARNESS="$R"; QP_LABELS=fix-main-red; . "$QP_LIB"; qp_impact "$T/changed" "$MAP" ) | head -1)" = 'lane=serial reason=fix-main-red' ] && ok || bad "D5 fix-main-red"
[ "$( ( HARNESS="$R"; QP_HEAD_REF=train/x; . "$QP_LIB"; qp_impact "$T/changed" "$MAP" ) | head -1)" = 'lane=serial reason=train' ] && ok || bad "D5 train"
[ "$( ( HARNESS="$R"; . "$QP_LIB"; risk_tier() { echo high; }; qp_impact "$T/changed" "$MAP" ) | head -1)" = 'lane=serial reason=risk-tier high' ] && ok || bad "D5 risk tier"
[ "$( ( HARNESS="$R"; . "$QP_LIB"; setting_get() { printf '^bin/a\\.sh$'; }; qp_impact "$T/changed" "$MAP" ) | head -1)" = 'lane=serial reason=serial path (bin/a.sh)' ] && ok || bad "D5 serial_re"
: > "$T/empty"
[ "$( ( HARNESS="$R"; . "$QP_LIB"; qp_impact "$T/empty" "$MAP" ) | head -1)" = 'lane=serial reason=files-unavailable' ] && ok || bad "D5 files-unavailable"

# ── D6: impact mode = the pre-change output, literally ──────────────────────
imp impact "$T/d6a" bin/a.sh;                [ "$(cat "$T/d6a")" = $'lane=scoped\ntests/a-test.sh' ] && ok || bad "D6 bin/a.sh: $(cat "$T/d6a")"
imp impact "$T/d6b" bin/a.sh bin/foo1.sh;    [ "$(cat "$T/d6b")" = $'lane=scoped\ntests/a-test.sh\ntests/foo1-test.sh' ] && ok || bad "D6 a+foo1: $(cat "$T/d6b")"
imp impact "$T/d6c" docs/guide.md;           [ "$(cat "$T/d6c")" = $'lane=scoped\n_inert' ] && ok || bad "D6 docs: $(cat "$T/d6c")"

# ── D7: the knob value ──────────────────────────────────────────────────────
for v in bogus IMPACT Direct 1 'direct '; do
  imp "$v" "$T/d7" bin/a.sh; [ "$(cat "$T/d7")" = $'lane=scoped\ntests/a-test.sh' ] && ok || bad "D7 '$v' reads as impact: $(cat "$T/d7")"
done
imp - "$T/d7" bin/a.sh; [ "$(cat "$T/d7")" = $'lane=scoped\nbin/a.sh' ] && ok || bad "D7 unset is direct: $(cat "$T/d7")"
imp '' "$T/d7" bin/a.sh; [ "$(cat "$T/d7")" = $'lane=scoped\nbin/a.sh' ] && ok || bad "D7 empty is direct: $(cat "$T/d7")"

# ── D8: a long scope name never collapses by truncation ─────────────────────
LONG=$(printf 'x%.0s' $(seq 1 120))
printf 'lane=scoped\n%s1\n%s2\nbin/a.sh\n' "$LONG" "$LONG" > "$T/d8.impact"
J=$( ( . "$QP_LIB"; qp_scopes_json "$T/d8.impact" ) )
[ "$(jq '.scopes | unique | length' <<<"$J")" = 3 ] && [ "$(jq '[.scopes[] | length] | max' <<<"$J")" -le 100 ] && ok || bad "D8 distinct long names stay distinct, <= 100: $J"
[ "$(jq -r '.scopes | index("bin_a.sh")' <<<"$J")" != null ] && ok || bad "D8 a short name is unchanged: $J"
jq -e '.scopes | all(test("^[A-Za-z0-9._-]+$"))' <<<"$J" >/dev/null && ok || bad "D8 names stay in the allowed set: $J"

# ── D9: the knob JSON, the fallback and the area rules ──────────────────────
KJ="$DIR/catalog/lanes.d/merge-conductor.knobs.d/QP_SCOPE_MODE.json"
[ "$(jq -r .env "$KJ")" = QP_SCOPE_MODE ] && [ "$(jq -r .default "$KJ")" = direct ] && [ "$(jq -r .read_in "$KJ")" = bin/lib/queue-partition.sh ] && ok || bad "D9 the knob JSON"
grep -q '"${QP_SCOPE_MODE:-direct}"' "$QP_LIB" && ok || bad "D9 the code fallback equals the knob default"
# _qp_areas on its own (the fixture's catalog/ is infra without the rules lib)
areas() { printf '%s\n' "$@" > "$T/d9.changed"; ( HARNESS="$R"; . "$QP_LIB"; _qp_areas "$T/d9.changed" "$R" ) | tr '\n' ' '; }
K1=catalog/lanes.d/_lib.plan-hotspot.knobs.d; K2=catalog/lanes.d/merge-conductor.knobs.d
[ "$(areas $K1/K1.json $K2/K2.json)" = "$K1 $K2 " ] && ok || bad "D9 an ignored render's fragments stay apart, by innermost .d: $(areas $K1/K1.json $K2/K2.json)"
[ "$(areas config/rb-plan.d/9-x.txt bin/lib/rb/plan.sh)" = 'bin/lib/rb/plan.sh ' ] && ok || bad "D9 a render and its fragment are one key: $(areas config/rb-plan.d/9-x.txt bin/lib/rb/plan.sh)"
# BH-11464 review note 4: docs paths beside code add no key; alone they are _docs.
[ "$(areas docs/a.md README.md .harness/specs/B-1/plan.md bin/a.sh)" = 'bin/a.sh ' ] && ok || bad "D9 docs, *.md and specs beside code add no key: $(areas docs/a.md README.md .harness/specs/B-1/plan.md bin/a.sh)"
[ "$(areas docs/a.md README.md .harness/specs/B-1/plan.md)" = '_docs ' ] && ok || bad "D9 docs, *.md and specs alone are _docs: $(areas docs/a.md README.md .harness/specs/B-1/plan.md)"

# ── D10: the log reason, through the real qp_enqueue_step ───────────────────
mkdir -p "$R/config/mergify/repos" "$T/tmp"
sed 's/^queue_mode=.*/queue_mode=serial/' "$DIR/config/mergify/repos/cromford.conf" > "$R/config/mergify/repos/cromford.conf"
step() { local log="$1" mode="$2"; printf 'bin/a.sh\nbin/lib/additive-overlap.sh\n' > "$T/files.d10"
  ( export HARNESS="$R" TMPDIR="$T/tmp" QP_MAP="$MAP"; unset H QP_SCOPE_MODE; [ "$mode" != - ] && export QP_SCOPE_MODE="$mode"
    . "$QP_LIB"
    mc_log() { echo "$*" >> "$log"; }
    setting_get() { [ "$1" = queue_partition.mode ] && { printf shadow; return 0; }; return 2; }
    gh_rest_var() { printf -v "$1" '%s' '{"title":"BH-1: a change","head":{"ref":"ticket/bh-1"},"labels":[]}'; }
    mc_pr_files() { cat "$T/files.d10"; }
    qp_enqueue_step example-org/cromford 7 7777777777777777777777777777777777777777 ) 2>"$T/step.err"
}
: > "$T/d10d.log"; step "$T/d10d.log" -
grep -q 'PARTITION example-org/cromford#7@777777777777 lane=scoped scopes=3 reason=direct: 2 area(s), 1 suite(s)$' "$T/d10d.log" && ok || bad "D10 direct reason: $(cat "$T/d10d.log") $(cat "$T/step.err")"
grep -q 'PARTITION-SCOPES .* bin_a.sh,bin_lib_additive-overlap.sh,tests_ao-test.sh$' "$T/d10d.log" && ok || bad "D10 the scope names line: $(cat "$T/d10d.log")"
: > "$T/d10i.log"; step "$T/d10i.log" impact
grep -q 'lane=scoped scopes=[0-9]* reason=[0-9]* impact suite(s)$' "$T/d10i.log" && ok || bad "D10 impact reason is unchanged: $(cat "$T/d10i.log")"

# ── D11: learned rows (review note 1) ───────────────────────────────────────
ROWS=$(printf 'tests/l1-test.sh\tlearned\tbin/a.sh\ntests/l2-test.sh\tlearned\t*\ntests/s1-test.sh\tsource\tbin/a.sh\ntests/c1-test.sh\tclosure\tbin/a.sh\n')
printf 'bin/a.sh\n' > "$T/ch11"
OUT=$( . "$QP_LIB"; _qp_direct_scopes "$T/ch11" "$R" "$ROWS" )
grep -qx 'tests/l1-test.sh' <<<"$OUT" && ok || bad "D11 a learned path row is a scope: $OUT"
grep -qx 'tests/l2-test.sh' <<<"$OUT" && bad "D11 a learned * row is not a scope: $OUT" || ok
grep -qE '^tests/(s1|c1)-test\.sh$' <<<"$OUT" && bad "D11 source and closure rows stay out: $OUT" || ok

# ── D12: docs beside code (review note 4) ───────────────────────────────────
mkdir -p "$R/.harness/specs/X-2" "$R/docs/notes" "$R/prompts"
for f in .harness/specs/X-2/plan.md docs/notes/n1.md docs/notes/n2.md prompts/p.md; do printf 'x\n' > "$R/$f"; done
P="$T/d12"; mkdir -p "$P"
imp direct "$P/1.impact" bin/a.sh .harness/specs/X-1/plan.md docs/notes/n1.md
imp direct "$P/2.impact" bin/b.sh .harness/specs/X-2/plan.md docs/notes/n2.md
[ "$(shares "$P/1.impact" "$P/2.impact")" = 0 ] && ok || bad "D12 two PRs with their own plan + note are disjoint: $(scopes "$P/1.impact") | $(scopes "$P/2.impact")"
grep -qx '_docs' "$P/1.impact" && bad "D12 no _docs key beside code: $(scopes "$P/1.impact")" || ok
OUT=$(part "$P"); [ -n "$(pid "$OUT" 1)" ] && [ "$(pid "$OUT" 1)" != "$(pid "$OUT" 2)" ] && ok || bad "D12 two partitions: $OUT"
imp direct "$P/3.impact" docs/notes/n1.md .harness/specs/X-1/plan.md
[ "$(scopes "$P/3.impact")" = "_docs " ] && ok || bad "D12 docs only is _docs: $(scopes "$P/3.impact") $(cat "$T/imp.err")"
printf 'prompts/p.md\ndocs/notes/n1.md\n' > "$T/ch12"
OUT=$( . "$QP_LIB"; _qp_areas "$T/ch12" "$R" )
[ "$OUT" = "prompts/p.md" ] && ok || bad "D12 a prompt keeps its own key and the note adds none: $OUT"

# ── D13: a changed tests/lib helper keeps its reader suites (BH-11461) ───────
ROWS=$(printf 'tests/h1-test.sh\tclosure\ttests/lib/helper.sh\ntests/h2-test.sh\tsource\ttests/lib/helper.sh\ntests/s1-test.sh\tsource\tbin/a.sh\ntests/lib/helper.sh\tarea\ttests/lib/helper.sh\n')
printf 'tests/lib/helper.sh\nbin/a.sh\n' > "$T/ch13"
OUT=$( . "$QP_LIB"; _qp_direct_scopes "$T/ch13" "$R" "$ROWS" )
grep -qx 'tests/h1-test.sh' <<<"$OUT" && grep -qx 'tests/h2-test.sh' <<<"$OUT" && ok || bad "D13 the helper's reader suites are scopes: $OUT"
grep -qx 'tests/lib/helper.sh' <<<"$OUT" && ok || bad "D13 the helper is its own key: $OUT"
grep -qx 'tests/s1-test.sh' <<<"$OUT" && bad "D13 a source row of a non-helper stays out: $OUT" || ok

# ── D14: the main-red map-gap reader keeps the batch selection (lead BLOCK) ──
# _mrb_mapgap reads the lines after lane=scoped as the suites the batch ran. With
# the mode left unset, a call that pins impact still lists the closure suites.
unset QP_SCOPE_MODE
printf 'bin/lib/additive-overlap.sh\n' > "$T/ch14"
( HARNESS="$R"; unset H; . "$QP_LIB"; QP_SCOPE_MODE=impact qp_impact "$T/ch14" "$MAP" ) > "$T/d14i" 2>/dev/null
( HARNESS="$R"; unset H; . "$QP_LIB"; qp_impact "$T/ch14" "$MAP" ) > "$T/d14d" 2>/dev/null
grep -q '^tests/hub1-test.sh$' "$T/d14i" && ok || bad "D14 impact pinned on the call lists a closure suite: $(scopes "$T/d14i")"
grep -q '^tests/hub' "$T/d14d" && bad "D14 the default call does not: $(scopes "$T/d14d")" || ok
( cd "$DIR" && awk '/_mrb_mapgap\(\)|^_mrb_mapgap/ { f = 1 } f && /qp_impact "\$d\/changed"/ { print; exit }' bin/lib/mrb-act.sh ) | grep -q 'QP_SCOPE_MODE=impact ' && ok || bad "D14 _mrb_mapgap pins QP_SCOPE_MODE=impact on its qp_impact call"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
