#!/bin/bash
# tests/suite-loads-post.bh-11459-test.sh — BH-11459 (C0): bin/suite-loads.sh
# post sends each suite's recorded rows to PUT /api/suite-results/loads. No
# network: the seam SUITE_LOADS_CURL is a scratch script that logs every call
# and answers from a scripted list.
#   S1  no credential: one skipped line, rc 0, the seam is never called
#   S2  3 suites, a first batch of 1 and a first answer max_items 2: 2 batches,
#       and the second call's curl timeout is the server's timeout_s
#   S3  a 500 on batch 1: one ::warning:: line, rc 0, batch 2 is still sent
#   S4  the counts line is the seam's summed updated / missing / too_big
#   S5  the value for a suite is its real extract rows, paths sorted, then the
#       @closure lines, then the @partial lines; a suite with no fingerprint
#       (absent or `-`) is not sent and is counted (S4: 2 of the 5 here)
#   S6  a 413 that names max_items re-splits that batch; {off:true} stops
# Run: HARNESS_TEST_SANDBOX=1 bash tests/suite-loads-post.bh-11459-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
SL="$DIR/bin/suite-loads.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
has_line() { grep -qxF -- "$1" <<<"$2"; }
if [ "$(id -u)" -eq 0 ]; then export HARNESS_TEST_SANDBOX=1; fi
command -v jq >/dev/null 2>&1 || { echo "FAIL: jq is not on PATH"; exit 1; }

FP1=$(printf '1%.0s' $(seq 64)); FP2=$(printf '2%.0s' $(seq 64)); FP3=$(printf '3%.0s' $(seq 64))
# The fake ledger: call k writes $T/calls/<k>.{args,body} and answers line k of
# $T/answers (`<code><TAB><json>`), or 200 {} past the end.
mkdir -p "$T/calls"
cat > "$T/fake-curl.sh" <<'EOF'
#!/bin/bash
d="$FAKE_DIR"
k=$(( $(find "$d/calls" -name '*.args' | wc -l) + 1 ))
printf '%s %s %s\n' "$1" "$2" "$4" > "$d/calls/$k.args"
cp "$3" "$d/calls/$k.body"
line=$(sed -n "${k}p" "$d/answers")
[ -n "$line" ] || line=$'200\t{}'
printf '%s\n%s\n' "${line#*	}" "${line%%	*}"
EOF
chmod +x "$T/fake-curl.sh"
export FAKE_DIR="$T"
reset() { rm -f "$T"/calls/*; : > "$T/answers"; }
calls() { find "$T/calls" -name '*.args' | wc -l | tr -d ' '; }
post() { SUITE_LOADS_CURL="$T/fake-curl.sh" SUITE_LEDGER_URL=https://ledger.example SUITE_LEDGER_TOKEN=tok-fixture-1 \
  "$SL" post --repo example-org/fixture --ctx ubuntu-latest --fingerprints "$T/fp.tsv" --rows "$T/rows.tsv" "$@"; }

printf 'tests/a-test.sh\t%s\t-\ntests/b-test.sh\t%s\t-\ntests/c-test.sh\t%s\t-\ntests/nofp-test.sh\t-\tnever\n' \
  "$FP1" "$FP2" "$FP3" > "$T/fp.tsv"
printf 'tests/a-test.sh\tbin/lib/a.sh\ntests/b-test.sh\tbin/lib/b.sh\ntests/c-test.sh\tbin/lib/c.sh\ntests/nofp-test.sh\tbin/x.sh\ntests/gone-test.sh\tbin/y.sh\n' > "$T/rows.tsv"

# ── S1 ──────────────────────────────────────────────────────────────────────
reset
OUT=$(SUITE_LOADS_CURL="$T/fake-curl.sh" SUITE_LEDGER_URL='' SUITE_LEDGER_TOKEN='' \
  "$SL" post --repo example-org/fixture --ctx ubuntu-latest --fingerprints "$T/fp.tsv" --rows "$T/rows.tsv"); rc=$?
[ "$rc" -eq 0 ] && ok || bad "S1 rc=$rc"
[ "$OUT" = "suite-loads: post skipped (no credential)" ] && ok || bad "S1 line: $OUT"
[ "$(calls)" = 0 ] && ok || bad "S1 the seam was called $(calls) times"

# ── S2 + S4 ─────────────────────────────────────────────────────────────────
reset
printf '200\t{"updated":1,"missing":0,"too_big":0,"max_items":2,"timeout_s":7}\n200\t{"updated":1,"missing":1,"too_big":0,"max_items":2,"timeout_s":7}\n' > "$T/answers"
OUT=$(SL_FIRST_BATCH=1 post); rc=$?
[ "$rc" -eq 0 ] && ok || bad "S2 rc=$rc"
[ "$(calls)" = 2 ] && ok || bad "S2 3 suites must go in 2 batches, got $(calls) calls"
[ "$(jq '.items | length' "$T/calls/1.body")" = 1 ] && [ "$(jq '.items | length' "$T/calls/2.body")" = 2 ] && ok \
  || bad "S2 batch sizes: $(jq -c '[.items[].suite]' "$T"/calls/*.body | tr '\n' ' ')"
[ "$(cat "$T/calls/1.args")" = "PUT /api/suite-results/loads 30" ] && ok || bad "S2 call 1: $(cat "$T/calls/1.args")"
[ "$(cat "$T/calls/2.args")" = "PUT /api/suite-results/loads 7" ] && ok || bad "S2 call 2 must use the served timeout_s: $(cat "$T/calls/2.args")"
[ "$(jq -r '.repo + " " + .ctx' "$T/calls/1.body")" = "example-org/fixture ubuntu-latest" ] && ok || bad "S2 repo/ctx: $(cat "$T/calls/1.body")"
[ "$OUT" = "suite-loads: 3 suites, 2 updated, 1 missing, 0 too big, 2 no fingerprint" ] && ok || bad "S4 counts line: $OUT"

# ── S3 ──────────────────────────────────────────────────────────────────────
reset
printf '500\t{"error":"d1 overloaded"}\n200\t{"updated":0,"missing":0,"too_big":1,"max_items":2,"timeout_s":30}\n' > "$T/answers"
OUT=$(SL_FIRST_BATCH=2 post); rc=$?
[ "$rc" -eq 0 ] && ok || bad "S3 rc=$rc"
[ "$(grep -c '^::warning::suite-loads: batch 1 HTTP 500' <<<"$OUT")" = 1 ] && ok || bad "S3 one warning line expected: $OUT"
[ "$(grep -c '^::warning::' <<<"$OUT")" = 1 ] && ok || bad "S3 exactly one warning: $OUT"
[ "$(calls)" = 2 ] && ok || bad "S3 batch 2 must still go, calls=$(calls)"
has_line "suite-loads: 3 suites, 0 updated, 0 missing, 1 too big, 2 no fingerprint" "$OUT" && ok || bad "S3/S4 counts: $OUT"
# No answer at all is a warning too, never a red.
reset
OUT=$(SUITE_LOADS_CURL=/bin/false SUITE_LEDGER_URL=https://ledger.example SUITE_LEDGER_TOKEN=tok-fixture-1 \
  "$SL" post --repo example-org/fixture --ctx c --fingerprints "$T/fp.tsv" --rows "$T/rows.tsv"); rc=$?
[ "$rc" -eq 0 ] && grep -q '^::warning::suite-loads: batch 1 got no answer' <<<"$OUT" && ok || bad "S3 no answer: rc=$rc $OUT"

# ── S5 ──────────────────────────────────────────────────────────────────────
# Rows from a REAL extract over a real trace, in the runner's --loads shape.
R="$T/r"; mkdir -p "$R/bin/lib" "$R/tests"
printf 'z_fn() { :; }\n' > "$R/bin/lib/z.sh"
printf 'a_fn() { :; }\n' > "$R/bin/lib/a.sh"
printf '#!/bin/bash\necho x\n' > "$R/bin/x.sh"
printf '#!/bin/bash\n. bin/lib/z.sh\nsh -c true\nenv -i bash bin/x.sh\n. bin/lib/a.sh\n' > "$R/tests/a-test.sh"
( cd "$R" && git init -q . && git add -A )
cat > "$T/trace-env.sh" <<'EOF'
case "$-" in
  *x*) ;;
  *) if { true >&199; } 2>/dev/null; then
       PS4='+ ${BASH_SOURCE-}:${LINENO}|${PWD}| '
       BASH_XTRACEFD=199
       set -x
     fi ;;
esac
EOF
( cd "$R" && env BASH_ENV="$T/trace-env.sh" bash "$R/tests/a-test.sh" 199>"$T/a.trace" ) >/dev/null 2>&1 </dev/null
EX=$("$SL" extract "$T/a.trace" "$R")
# The runner appends `<suite>\t<row>`; scramble the order to prove the poster sorts.
{ awk '{print "tests/a-test.sh\t" $0}' <<<"$EX" | sort -r; } > "$T/rows.tsv"
printf 'tests/a-test.sh\t%s\t-\n' "$FP1" > "$T/fp.tsv"
reset
OUT=$(post)
WANT=$(printf 'bin/lib/a.sh\nbin/lib/z.sh\ntests/a-test.sh\n@closure\tbin/x.sh\n@partial\tsh')
[ "$EX" = "$WANT" ] && ok || bad "S5 the extract fixture is not what the test expects: $EX"
GOT=$(jq -r '.items[0].loads' "$T/calls/1.body")
[ "$GOT" = "$WANT" ] && ok || bad "S5 the value must be the extract rows in order: [$GOT]"
[ "$(jq -r '.items[0].fingerprint + " " + .items[0].suite' "$T/calls/1.body")" = "$FP1 tests/a-test.sh" ] && ok || bad "S5 item key: $(cat "$T/calls/1.body")"
cp "$T/calls/1.body" "$T/s5-body.json"

# ── S6 ──────────────────────────────────────────────────────────────────────
printf 'tests/a-test.sh\t%s\t-\ntests/b-test.sh\t%s\t-\ntests/c-test.sh\t%s\t-\n' "$FP1" "$FP2" "$FP3" > "$T/fp.tsv"
printf 'tests/a-test.sh\tbin/lib/a.sh\ntests/b-test.sh\tbin/lib/b.sh\ntests/c-test.sh\tbin/lib/c.sh\n' > "$T/rows.tsv"
reset
printf '413\t{"error":"too many items","max_items":2}\n200\t{"updated":2,"missing":0,"too_big":0,"max_items":2,"timeout_s":30}\n200\t{"updated":1,"missing":0,"too_big":0,"max_items":2,"timeout_s":30}\n' > "$T/answers"
OUT=$(post)
[ "$(calls)" = 3 ] && [ "$(jq '.items | length' "$T/calls/2.body")" = 2 ] && ok || bad "S6 a 413 re-splits to max_items: calls=$(calls) $OUT"
has_line "suite-loads: 3 suites, 3 updated, 0 missing, 0 too big, 0 no fingerprint" "$OUT" && ok || bad "S6 counts: $OUT"
grep -q '::warning::' <<<"$OUT" && bad "S6 a re-split is no warning: $OUT" || ok
reset
printf '200\t{"off":true}\n' > "$T/answers"
OUT=$(SL_FIRST_BATCH=1 post)
[ "$(calls)" = 1 ] && has_line "suite-loads: recording off (settings row lib.suite-loads.record)" "$OUT" && ok || bad "S6 off stops after one call: calls=$(calls) $OUT"

echo "suite-loads-post: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
