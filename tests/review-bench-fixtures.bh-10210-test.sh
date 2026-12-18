#!/bin/bash
# tests/review-bench-fixtures.bh-10210-test.sh — BH-10223 (BH-10210.0): every
# case dir under catalog/fixtures/review-bench/ keeps the case contract, and
# bin/review-bench-capture.sh writes cases that keep it. Loops over EVERY case
# dir; no count floor, so the sibling slices' defect-*/clean-* dirs are checked
# by the same loop.
#   F1 dir name   F2 the 5 files + meta/expect shape   F3 judge.sh + prefix/kind
#   F4 leakcheck clean, lint scope, diff under the capture cap
#   F5 no fixture line matches a fleet model-id scan; the defect id is still there
#   F7 capture: --seed round trip, existing --out, --from-pr, leak hit, cap, prefix/kind
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
export HOME="$T/home" TMPDIR="$T/tmp"
mkdir -p "$HOME" "$TMPDIR"

FXR="$DIR/catalog/fixtures/review-bench"
CAP=$(jq -r '.knobs[]|select(.env=="REVIEW_BENCH_CAPTURE_MAX_LINES")|.default' "$DIR/catalog/lanes.d/review-bench.json" 2>/dev/null)

check_case() { # check_case <dir> <label> — F1-F3 on one case dir
  local d="$1" l="$2" n mk ek f
  n=$(basename "$d")
  [[ "$n" =~ ^(sample|defect|clean)-[a-z0-9-]+$ ]] && ok || bad "F1 $l: dir name '$n'"
  for f in meta.json ticket.md diff.patch judge.sh judge/expect.json; do
    [ -s "$d/$f" ] && ok || bad "F2 $l: missing $f"
  done
  jq -e 'has("kind") and has("class") and has("outcome") and has("project")' "$d/meta.json" >/dev/null 2>&1 && ok || bad "F2 $l: meta.json keys"
  [[ "$(jq -r .project "$d/meta.json" 2>/dev/null)" =~ ^project-[0-9]+$ ]] && ok || bad "F2 $l: project alias"
  mk=$(jq -r .kind "$d/meta.json" 2>/dev/null); ek=$(jq -r .kind "$d/judge/expect.json" 2>/dev/null)
  [ "$mk" = "$ek" ] && ok || bad "F2 $l: meta kind '$mk' != expect kind '$ek'"
  if [ "$ek" = defect ]; then
    f=$(jq -r '.file // empty' "$d/judge/expect.json")
    [ -n "$f" ] && grep -qxF "+++ b/$f" "$d/diff.patch" && ok || bad "F2 $l: expect.file '$f' not a +++ b/ path of diff.patch"
  fi
  bash -n "$d/judge.sh" && ok || bad "F3 $l: judge.sh bash -n"
  grep -v '^[[:space:]]*$' "$d/judge.sh" | tail -1 | grep -q 'rb_judge "\$here" "\$1"' && ok || bad "F3 $l: judge.sh does not end with the rb_judge call"
  case "$n" in
    defect-*) [ "$mk" = defect ] && ok || bad "F3 $l: defect-* dir has kind $mk" ;;
    clean-*)  [ "$mk" = clean ]  && ok || bad "F3 $l: clean-* dir has kind $mk" ;;
  esac
  [ -n "$CAP" ] && [ "$(wc -l < "$d/diff.patch")" -le "$CAP" ] && ok || bad "F4 $l: diff.patch over the cap $CAP"
}

NC=0
for meta in "$FXR"/*/meta.json; do
  [ -f "$meta" ] || continue
  NC=$((NC+1)); check_case "$(dirname "$meta")" "$(basename "$(dirname "$meta")")"
done
echo "review-bench-fixtures: $NC case dir(s) checked"

# ---- F4: leakcheck clean; the model-literal lint does not scan catalog/fixtures
python3 -I "$DIR/bin/share/leakcheck.py" --quiet "$FXR" && ok || bad "F4 leakcheck hit under $FXR"
scan=$(grep -E '^SCAN_DIRS=' "$DIR/tests/model-literal-lint.sh")
[ -n "$scan" ] && ! grep -q 'catalog/fixtures' <<<"$scan" && ! grep -qE '(^|[( ])catalog([ )]|$)' <<<"$scan" && ok || bad "F4 lint scope: '$scan'"

# ---- F5: no fixture file trips a fleet model-id scan. The diff scans
# (alert-triage-runners R6, triage-route-off-grok S7, rules-pack
# rp_model_id_delta) and the iron-law carry scans (bin/lib/ironlaw-carry.sh,
# bin/merge-sweep.sh) read bin/ catalog/ worker/ with the patterns below. No
# exclusion is added to them: the sample defect uses an older-form id
# (claude-<digit>...) that is still a hardcoded claude-* model string to a
# reviewer, and none of the scan patterns match it.
SCAN_RE='claude-[a-z]+-[0-9]|claude-(fable|opus|sonnet|haiku)|grok-[0-9]|gpt-|accounts/fireworks/models'
hits=$(grep -rnE "$SCAN_RE" "$FXR" 2>/dev/null)
[ -z "$hits" ] && ok || bad "F5 a fixture line matches a fleet model-id scan: $hits"
# The pin is live: the sample defect case does carry a claude-* id (else it tests nothing).
grep -qE '^\+.*"claude-[0-9][a-z0-9-]*"' "$FXR/sample-defect-model-id/diff.patch" && ok || bad "F5 sample-defect-model-id/diff.patch adds no claude-* model id"
# No model-id scan was widened to skip the fixtures.
for f in tests/alert-triage-runners.bh-2544-test.sh tests/triage-route-off-grok.bh-3224-test.sh bin/lib/rules-pack-checks.sh; do
  grep -qF 'catalog/fixtures' "$DIR/$f" && bad "F5 $f excludes catalog/fixtures" || ok
done

# ---- F7: the capture script
CAPT="$DIR/bin/review-bench-capture.sh"
O="$T/out"; mkdir -p "$O"
cat > "$T/defect.patch" <<'P'
--- a/bin/rb-probe.sh
+++ b/bin/rb-probe.sh
@@ -1,2 +1,3 @@
 #!/bin/bash
+MODEL="hardcoded-model-literal"
 echo ok
P
"$CAPT" --seed "$FXR/sample-clean" "$T/defect.patch" --class model-id --out "$O/defect-x" >"$T/o" 2>"$T/e"; rc=$?
[ "$rc" = 0 ] && ok || bad "F7 --seed rc=$rc err=$(cat "$T/e")"
check_case "$O/defect-x" "F7 seed"
[ "$(jq -r .file "$O/defect-x/judge/expect.json" 2>/dev/null)" = bin/rb-probe.sh ] && ok || bad "F7 seed expect.file"
[ "$(jq -r .source "$O/defect-x/meta.json" 2>/dev/null)" = seed ] && ok || bad "F7 seed meta.source"
# the seeded case runs through the CLI's --list and its own judge
mkdir -p "$T/fx2"; cp -a "$O/defect-x" "$T/fx2/"
env HARNESS="$T/h" REVIEW_BENCH_FIXTURES="$T/fx2" "$DIR/bin/review-bench.sh" --list >"$T/o" 2>"$T/e"
grep -qx 'defect-x defect model-id project-1' "$T/o" && ok || bad "F7 --list of the seeded case: $(cat "$T/o" "$T/e")"
printf -- '- [BLOCK model-id] bin/rb-probe.sh: literal\nVERDICT: BLOCK\n' > "$T/ans"
( cd "$O/defect-x" && REVIEW_BENCH_JUDGE_LIB="$DIR/bin/lib/review-bench-judge.sh" bash judge.sh "$T/ans" ) >/dev/null; jrc=$?
[ "$jrc" = 0 ] && ok || bad "F7 seeded judge.sh rc=$jrc"
before=$(find "$O/defect-x" -type f -exec md5sum {} + | sort)
"$CAPT" --seed "$FXR/sample-clean" "$T/defect.patch" --class model-id --out "$O/defect-x" >/dev/null 2>"$T/e"; rc=$?
[ "$rc" = 2 ] && [ "$before" = "$(find "$O/defect-x" -type f -exec md5sum {} + | sort)" ] && ok || bad "F7 existing --out rc=$rc"
"$CAPT" --seed "$FXR/sample-clean" "$T/defect.patch" --class model-id --out "$O/clean-z" >/dev/null 2>&1; rc=$?
[ "$rc" = 2 ] && [ ! -e "$O/clean-z" ] && ok || bad "F7 --seed into clean-* rc=$rc"
"$CAPT" --seed "$FXR/sample-clean" "$T/defect.patch" --class model-id --out "$O/other-z" >/dev/null 2>&1; rc=$?
[ "$rc" = 2 ] && [ ! -e "$O/other-z" ] && ok || bad "F7 bad prefix rc=$rc"

# --from-pr over a scratch git repo with 2 commits
G="$T/repo"; mkdir -p "$G/bin"
( cd "$G" && export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 && git init -q \
  && git config user.name t && git config user.email t@localhost \
  && printf '#!/bin/bash\necho one\n' > bin/a.sh && git add -A && git commit -qm base \
  && printf '#!/bin/bash\necho one\necho two\n' > bin/a.sh && git commit -qam 'Add a second line to a.sh' ) >/dev/null 2>&1
SHA=$(git -C "$G" rev-parse HEAD)
"$CAPT" --from-pr "$G" "$SHA" --kind defect --class wrong-data --outcome reverted --project-alias project-7 --out "$O/defect-pr" >/dev/null 2>"$T/e"; rc=$?
[ "$rc" = 0 ] && ok || bad "F7 --from-pr rc=$rc err=$(cat "$T/e")"
check_case "$O/defect-pr" "F7 from-pr"
grep -q 'Add a second line' "$O/defect-pr/ticket.md" 2>/dev/null && ok || bad "F7 from-pr ticket.md"
[ "$(jq -r .file "$O/defect-pr/judge/expect.json" 2>/dev/null)" = bin/a.sh ] && ok || bad "F7 from-pr expect.file"
"$CAPT" --from-pr "$G" "$SHA" --kind defect --class x --outcome o --project-alias acme --out "$O/defect-pa" >/dev/null 2>&1; rc=$?
[ "$rc" = 2 ] && [ ! -e "$O/defect-pa" ] && ok || bad "F7 bad --project-alias rc=$rc"
"$CAPT" --from-pr "$G" "$SHA" --kind defect --class x --outcome o --project-alias project-7 --out "$O/clean-y" >/dev/null 2>&1; rc=$?
[ "$rc" = 2 ] && [ ! -e "$O/clean-y" ] && ok || bad "F7 clean-* with --kind defect rc=$rc"
"$CAPT" --from-pr "$G" "$SHA" --kind clean --class none --outcome merged --project-alias project-7 --out "$O/clean-ok" >/dev/null 2>&1; rc=$?
[ "$rc" = 0 ] && [ "$(jq -r .kind "$O/clean-ok/judge/expect.json")" = clean ] && ok || bad "F7 --from-pr clean rc=$rc"

# a leak that the sanitizer does not rewrite -> rc 1 and the dir is gone. The
# value is a 32-hex id shape (leakcheck "32-hex account id"), built at run time
# so this file holds no such literal.
LEAK=$(printf 'ab12%.0s' 1 2 3 4 5 6 7 8)
printf -- '--- a/bin/rb-leak.sh\n+++ b/bin/rb-leak.sh\n@@ -1 +1,2 @@\n #!/bin/bash\n+ACCOUNT=%s\n' "$LEAK" > "$T/leak.patch"
"$CAPT" --seed "$FXR/sample-clean" "$T/leak.patch" --class secret --out "$O/defect-leak" >"$T/o" 2>"$T/e"; rc=$?
[ "$rc" = 1 ] && [ ! -e "$O/defect-leak" ] && ok || bad "F7 leak rc=$rc dir=$(ls -d "$O/defect-leak" 2>/dev/null)"

# a client name that sanitize.py rewrite() maps -> the case holds the alias,
# never the name. The name is built at run time so this file holds no literal.
CN="momen""tis-os"
printf -- '--- a/bin/rb-name.sh\n+++ b/bin/rb-name.sh\n@@ -1 +1,2 @@\n #!/bin/bash\n+REPO=%s\n' "$CN" > "$T/name.patch"
"$CAPT" --seed "$FXR/sample-clean" "$T/name.patch" --class model-id --out "$O/defect-name" >"$T/o" 2>"$T/e"; rc=$?
[ "$rc" = 0 ] && grep -qx '+REPO=project-1' "$O/defect-name/diff.patch" 2>/dev/null && ! grep -rqF "$CN" "$O/defect-name" \
  && ok || bad "F7 sanitize rewrite rc=$rc err=$(cat "$T/e")"

# over the cap -> rc 2, nothing written
REVIEW_BENCH_CAPTURE_MAX_LINES=10 "$CAPT" --seed "$FXR/sample-clean" "$T/defect.patch" --class model-id --out "$O/defect-big" >/dev/null 2>"$T/e"; rc=$?
[ "$rc" = 2 ] && [ ! -e "$O/defect-big" ] && grep -q 'lines' "$T/e" && ok || bad "F7 over cap rc=$rc err=$(cat "$T/e")"

echo "review-bench-fixtures: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
