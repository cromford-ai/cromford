#!/bin/bash
# tests/ironlaw-catalog-skip.bh-11923-test.sh — rule C of BH-11923: a model
# string in catalog/model-prices.json or catalog/model-slugs.json is data, not
# a hardcoded model, so the iron-law scan does not count it (#11867 was held
# since 2026-12-24 on its own price rows). Nothing else changes.
#
# The rules run on all three copies of the scan in bin/lib/mc/classify.sh:
# mc_iron_law_scan (the count), mc_iron_law_names and mc_iron_law_lines.
#   C1  a price row in each of the two files: 0 hits
#   C2  the same row in bin/x.sh, catalog/other.json and three near-miss paths: 1 hit
#   C3  a native dialog, and the Vercel URL variable, in a catalog file: 1 hit
#   C4  a model string and a dialog on one line: 1 hit, named as the dialog,
#       also when the two texts touch
#   C5  the skip ends at the next file header, in both orders
#   K1-K4  the knob: no row = on, row 0 = off, a non-number = on, env 0 = off;
#       rows go through the real bin/lib/lane-gate.sh and the composed registry
#   E1  the real bin/compact-recheck.sh --scan, a production caller
#   S1  the changed product files carry no hit of their own
# The sample strings are built from parts, so this file holds no hit.
# No network, no gh, no LLM.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/ironlaw-catalog-skip.bh-11923-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: ironlaw-catalog-skip.bh-11923: $1"; }
command -v jq >/dev/null || { echo "jq missing"; exit 1; }
unset MC_IRONLAW_CATALOG_SKIP P

NOW=1798416000
M="claude-""opus-5-6"; V="VERCEL""_URL"; W="window.""confirm("
ROW="    \"anthropic/$M\": { \"prompt\": 0.000005, \"slug\": \"anthropic/$M\" },"
PRICES=catalog/model-prices.json; SLUGS=catalog/model-slugs.json

# A scratch harness: the classifier, the lane gate, and the composed registry.
HH="$T/h"; mkdir -p "$HH/state" "$HH/logs" "$T/fakebin"
for s in bin/compact-recheck.sh bin/lib/mc/classify.sh bin/lib/lane-gate.sh; do
  scratch_install_closure "$s" "$HH" >/dev/null || bad "closure install: $s"
done
mkdir -p "$T/reg/catalog"; cp -r "$DIR/catalog/lanes.d" "$T/reg/catalog/"
bash "$DIR/bin/lanes-build.sh" --root "$T/reg" --write >/dev/null 2>"$T/reg.err" || bad "registry compose: $(cat "$T/reg.err")"
for c in gh curl claude; do
  printf '#!/bin/bash\nprintf "%s %%s\\n" "$*" >> "%s/vendor.txt"\nexit 99\n' "$c" "$T" > "$T/fakebin/$c"; chmod +x "$T/fakebin/$c"
done
: > "$T/vendor.txt"; export PATH="$T/fakebin:$PATH"

# hunk <path> <line>... — one new-file diff section that adds the lines.
hunk() {
  local p="$1"; shift
  printf 'diff --git a/%s b/%s\nnew file mode 100644\n--- /dev/null\n+++ b/%s\n@@ -0,0 +1,%s @@\n' "$p" "$p" "$p" "$#"
  printf '+%s\n' "$@"
}
# rows <values-json> — the settings cache that lane_knob reads.
rows() { jq -nc --argjson fa "$NOW" --argjson v "$1" '{fetched_at:$fa, values:$v, seeded:{}}' > "$HH/state/settings-cache.json"; }
# scan3 <diff> [NAME=value]... — "<count> <names lines> <lines lines>", with the
# real lane gate loaded as in the conductor; names.txt and lines.txt keep the text.
scan3() {
  local d="$1"; shift
  env HARNESS="$HH" MC_H="$HH" LANE_REGISTRY="$T/reg/catalog/lanes.json" LANE_GATE_NOW="$NOW" JOBS_URL="" "$@" bash -c '
    . "$1/bin/lib/lane-gate.sh"; . "$1/bin/lib/mc/classify.sh"
    mc_iron_law_names "$2" > "$3/names.txt"; mc_iron_law_lines "$2" > "$3/lines.txt"
    printf "%s %s %s" "$(mc_iron_law_scan "$2")" "$(grep -c . "$3/names.txt")" "$(grep -c . "$3/lines.txt")"
  ' _ "$HH" "$d" "$T" 2>"$T/scan.err"
}
# want <id> <expected> <diff> [NAME=value]...
want() {
  local id="$1" exp="$2" got; shift 2
  got=$(scan3 "$@")
  [ "$got" = "$exp" ] && ok || bad "$id want scan/names/lines [$exp], got [$got] names=[$(cat "$T/names.txt")] err=[$(head -3 "$T/scan.err")]"
}
rows '{}'

# ── C1 / C2 the two files, and nothing else ───────────────────────────────
for f in "$PRICES" "$SLUGS"; do
  hunk "$f" "$ROW" > "$T/d"; want "C1 $f" "0 0 0" "$T/d"
done
for f in bin/x.sh catalog/other.json "x/$PRICES" "$PRICES.bak" catalog/model-pricesXjson; do
  hunk "$f" "$ROW" > "$T/d"; want "C2 $f" "1 1 1" "$T/d"
done

# ── C3 / C4 the other rules still apply ───────────────────────────────────
for f in "$PRICES" "$SLUGS"; do
  hunk "$f" "  \"note\": \"${W}1)\"" > "$T/d"; want "C3 dialog $f" "1 1 1" "$T/d"
  hunk "$f" "  \"note\": \"$V\"" > "$T/d"; want "C3 url $f" "1 1 1" "$T/d"
  hunk "$f" "  \"$M\": \"${W}1)\"" > "$T/d"; want "C4 one line $f" "1 1 1" "$T/d"
  [ "$(cat "$T/names.txt")" = "$f ($W)" ] && ok || bad "C4 names must name the dialog, got [$(cat "$T/names.txt")]"
  [ "$(cat "$T/lines.txt")" = "$f:1$(printf '\t')$W" ] && ok || bad "C4 lines must name the dialog, got [$(cat "$T/lines.txt")]"
done
# The model match runs on over letters, dots and dashes: it must not eat the next hit.
hunk "$PRICES" "$M-${W}1)" > "$T/d"; want "C4 touching dialog" "1 1 1" "$T/d"
hunk "$PRICES" "$M-$V" > "$T/d"; want "C4 touching url" "1 1 1" "$T/d"
# What is left after the skip must not read as a comment and hide the dialog.
hunk "$PRICES" "$M# ${W}1)" > "$T/d"; want "C4 comment mark after the model" "1 1 1" "$T/d"

# ── C5 the skip is per file ───────────────────────────────────────────────
{ hunk "$PRICES" "$ROW" "$ROW"; hunk bin/x.sh "m=$M"; } > "$T/d"; want "C5 catalog first" "1 1 1" "$T/d"
{ hunk bin/x.sh "m=$M"; hunk "$SLUGS" "$ROW"; } > "$T/d"; want "C5 catalog last" "1 1 1" "$T/d"

# ── K the knob ────────────────────────────────────────────────────────────
hunk "$PRICES" "$ROW" > "$T/d"
rows '{"lane.merge-conductor.mc_ironlaw_catalog_skip":"0"}'; want "K2 row 0" "1 1 1" "$T/d"
rows '{"lane.merge-conductor.cromford.mc_ironlaw_catalog_skip":"0"}'
want "K2 a project row, that project" "1 1 1" "$T/d" P=cromford
want "K2 a project row, another project" "0 0 0" "$T/d" P=other-os
rows '{"lane.merge-conductor.mc_ironlaw_catalog_skip":"abc"}'; want "K3 row abc" "0 0 0" "$T/d"
rows '{}'; want "K4 env 0" "1 1 1" "$T/d" MC_IRONLAW_CATALOG_SKIP=0
[ "$(jq -r '.lanes[]|select(.id=="merge-conductor")|.knobs[]|select(.env=="MC_IRONLAW_CATALOG_SKIP")|.default' "$T/reg/catalog/lanes.json")" = 1 ] && ok || bad "K1 the registry default must be 1"

# ── E1 a production caller, with no lane gate loaded ──────────────────────
{ hunk "$PRICES" "$ROW" "  \"n\": \"${W}1)\""; hunk catalog/other.json "$ROW"; } > "$T/d"
OUT=$(env HARNESS="$HH" bash "$HH/bin/compact-recheck.sh" --scan "$T/d" 2>&1 | grep '^HIT ')
[ "$OUT" = "HIT $PRICES:2 native-dialog
HIT catalog/other.json:1 model-id" ] && ok || bad "E1 compact-recheck --scan printed [$OUT]"

# ── S1 self-scan ──────────────────────────────────────────────────────────
: > "$T/d"
for f in bin/lib/mc/classify.sh catalog/lanes.d/merge-conductor.knobs.d/MC_IRONLAW_CATALOG_SKIP.json; do
  printf '+++ b/%s\n' "$f" >> "$T/d"
  grep -n 'mc_ilc_skip\|cs = \|MC_IRONLAW_CATALOG_SKIP' "$DIR/$f" | sed 's/^[0-9]*:/+/' >> "$T/d"
done
[ "$(grep -c '^+[^+]' "$T/d")" -ge 4 ] && ok || bad "S1 the self-scan fixture is empty: the changed lines were not found"
[ "$(scan3 "$T/d" | cut -d' ' -f1)" = 0 ] && ok || bad "S1 the changed lines carry an iron-law hit: $(cat "$T/names.txt")"

[ -s "$T/vendor.txt" ] && bad "Z vendor calls: $(cat "$T/vendor.txt")" || ok
echo "ironlaw-catalog-skip.bh-11923: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
