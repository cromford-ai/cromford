#!/bin/bash
# tests/daily-digest-hot-files.bh-11258-test.sh — BH-11258 (BH-9925 slice C1):
# the "Hot files" section of the daily digest (bin/lib/daily-digest-hot-files.sh,
# dg_hot_files_section) and its append block in bin/daily-digest.sh.
#
# The lib is sourced with a fake _jobs_req (0 network calls) and a fake
# lane_knob. D1 renders the body that the route test
# (worker/jobs/test/hot-files-digest.bh-11258.test.js, G4) wrote from the real
# route, so the writer and the reader of the digest JSON meet here.
#   D1 rows + ticket, an ok run with 0 rows (counted only), a fetch-failed run
#   D2 route 404 -> no section, one note
#   D3 route 500 -> "Hot files: n/a (read failed, http=500)", never a 0
#   D4 no project with a run -> no section
#   D5 DAILY_DIGEST_HOT_FILES_TOP=0 -> no request
#   D6 a name with a newline prints on one line
#   D7 total 5, top 3 -> "+2 more"
# Plus: an off-contract body, a TOP outside 0..10, the wiring and the knob row.
set -u
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
LIB="$DIR/bin/lib/daily-digest-hot-files.sh"
FIX="$DIR/worker/jobs/test/fixtures/hot-files-digest.bh-11258.json"
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/     /'; }
check() { if eval "$2"; then ok "$1"; else bad "$1" "${3:-}"; fi; }

# The fakes. _jobs_req answers $T/body with $T/code and records each call.
JOBS_HTTP=""
_jobs_req() {
  printf '%s %s\n' "$1" "$2" >> "$T/calls"
  JOBS_HTTP=$(cat "$T/code")
  cat "$T/body"
  case "$JOBS_HTTP" in 2??) return 0 ;; *) return 2 ;; esac
}
lane_knob() { [ "$2" = DAILY_DIGEST_HOT_FILES_TOP ] && printf '%s' "${KNOB_TOP-3}"; return 0; }
note() { printf '%s\n' "$*" >> "$T/notes"; }

if ! . "$LIB" 2>/dev/null; then
  bad "the lib bin/lib/daily-digest-hot-files.sh sources" "missing or broken: $LIB"
  echo "PASS=$PASS FAIL=$FAIL"; exit 1
fi
ok "the lib sources"

# run <case> <code> <body-file>: section to $T/<case>.out, rc to $T/<case>.rc.
run() {
  : > "$T/calls"; : > "$T/notes"
  printf '%s' "$2" > "$T/code"
  cp "$3" "$T/body"
  dg_hot_files_section > "$T/$1.out" 2>/dev/null; echo $? > "$T/$1.rc"
}

# ---- D1 / D7: the route's own fixture ------------------------------------
[ -r "$FIX" ] || bad "the route fixture exists" "$FIX"
run d1 200 "$FIX"
OUT=$(cat "$T/d1.out")
check "D1 rc 0" '[ "$(cat "$T/d1.rc")" = 0 ]'
check "D1 asks the route once with top=3" '[ "$(cat "$T/calls")" = "GET /api/hot-files/digest?top=3" ]' "$(cat "$T/calls")"
check "D1 header names the rule and counts 1 of 3 projects" \
  '[ "$(sed -n 1p "$T/d1.out")" = "Hot files (more than 20% of merged PRs in 14 days): 1 of 3 projects" ]' "$OUT"
check "D1 alpha line: total, top rows with share and day, the ticket, +2 more (D7)" \
  'grep -qxF -- "- alpha: 5 hot. prisma/schema.prisma 32 of 103 (31%), day 3, ticket BH-12000; bin/x.sh 25 of 103 (24%), day 3; public.erase_company 22 of 103 (21%), day 3; +2 more" "$T/d1.out"' "$OUT"
check "D1 beta (ok run, 0 rows) gets no line" '! grep -q "beta" "$T/d1.out"' "$OUT"
check "D1 gamma (fetch-failed) gets its not-measured line" \
  'grep -qxF -- "- gamma: not measured since never (fetch-failed)" "$T/d1.out"' "$OUT"
check "D1 exactly 3 lines" '[ "$(wc -l < "$T/d1.out")" = 3 ]' "$OUT"
check "D1 bin/x.sh has no ticket" '! grep -q "bin/x.sh 25 of 103 (24%), day 3, ticket" "$T/d1.out"'

# ---- D7 boundary: total == top prints no "+0 more" --------------------------
jq '.projects[0].total = 3' "$FIX" > "$T/d7b.json"
run d7b 200 "$T/d7b.json"
check "D7 total equal to top prints no +N more" '! grep -q "more$" "$T/d7b.out" && grep -q "^- alpha: 3 hot\." "$T/d7b.out"' "$(cat "$T/d7b.out")"

# ---- a not-measured line names the last ok day ------------------------------
jq '.projects[2].run.last_ok_at = "2024-11-07T04:41:00Z" | .projects[2].run.status = "clone-failed"' "$FIX" > "$T/lastok.json"
run lastok 200 "$T/lastok.json"
check "a failed run with an earlier ok names that day" \
  'grep -qxF -- "- gamma: not measured since 2024-11-07 (clone-failed)" "$T/lastok.out"' "$(cat "$T/lastok.out")"

# ---- a project whose rule differs prints its own pct/days -------------------
jq '.projects[0].run.share_pct = 25 | .projects[0].run.window_days = 7
    | .projects += [{project:"delta", run:(.projects[1].run | .project = "delta"), total:1,
                     rows:[(.projects[0].rows[1] | .name = "a.sh" | .changed_prs = 40)]}]' "$FIX" > "$T/rule.json"
run rule 200 "$T/rule.json"
check "header from the first ok run; a project with another rule prints its own" \
  '[ "$(sed -n 1p "$T/rule.out")" = "Hot files (more than 25% of merged PRs in 7 days): 2 of 4 projects" ] && grep -qxF -- "- delta: 1 hot (more than 20% in 14 days). a.sh 40 of 103 (39%), day 3" "$T/rule.out"' "$(cat "$T/rule.out")"

# ---- D2: 404 = no section, one note ----------------------------------------
printf '{"error":"not found"}' > "$T/nf.json"
run d2 404 "$T/nf.json"
check "D2 404: no section" '[ ! -s "$T/d2.out" ]' "$(cat "$T/d2.out")"
check "D2 404: one note naming not deployed" '[ "$(wc -l < "$T/notes")" = 1 ] && grep -q "404" "$T/notes" && grep -q "not deployed" "$T/notes"' "$(cat "$T/notes")"
check "D2 rc 0" '[ "$(cat "$T/d2.rc")" = 0 ]'

# ---- D3: 500 = n/a, never 0 ------------------------------------------------
printf '{"error":"boom"}' > "$T/err.json"
run d3 500 "$T/err.json"
check "D3 500: the n/a line" '[ "$(cat "$T/d3.out")" = "Hot files: n/a (read failed, http=500)" ]' "$(cat "$T/d3.out")"
check "D3 500: no 0 count" '! grep -q " 0 " "$T/d3.out"'
check "D3 rc 0" '[ "$(cat "$T/d3.rc")" = 0 ]'

# off-contract body on a 200 is a failed read too
printf '{"ok":true,"projects":"nope"}' > "$T/bad.json"
run badbody 200 "$T/bad.json"
check "an off-contract 200 body: the n/a line" '[ "$(cat "$T/badbody.out")" = "Hot files: n/a (read failed, http=200)" ]' "$(cat "$T/badbody.out")"
printf 'not json' > "$T/notjson.json"
run notjson 200 "$T/notjson.json"
check "a 200 body that is not JSON: the n/a line" '[ "$(cat "$T/notjson.out")" = "Hot files: n/a (read failed, http=200)" ]' "$(cat "$T/notjson.out")"

# ---- D4: no project with a run ----------------------------------------------
printf '{"ok":true,"as_of":"x","top":3,"projects":[]}' > "$T/empty.json"
run d4 200 "$T/empty.json"
check "D4 no runs: no section" '[ ! -s "$T/d4.out" ]' "$(cat "$T/d4.out")"
jq '.projects |= map(.run = null)' "$FIX" > "$T/norun.json"
run d4b 200 "$T/norun.json"
check "D4 projects with run null: no section" '[ ! -s "$T/d4b.out" ]' "$(cat "$T/d4b.out")"

# ---- D5: TOP=0 = off, no request --------------------------------------------
KNOB_TOP=0 run d5 200 "$FIX"
check "D5 TOP=0: no request" '[ ! -s "$T/calls" ]' "$(cat "$T/calls")"
check "D5 TOP=0: no section, one note" '[ ! -s "$T/d5.out" ] && [ "$(wc -l < "$T/notes")" = 1 ]' "$(cat "$T/notes")"

# TOP outside 0..10 = one note and the default 3
KNOB_TOP=11 run top11 200 "$FIX"
check "TOP=11: the default 3 is sent, one note" '[ "$(cat "$T/calls")" = "GET /api/hot-files/digest?top=3" ] && grep -q "DAILY_DIGEST_HOT_FILES_TOP" "$T/notes"' "$(cat "$T/calls"; cat "$T/notes")"
KNOB_TOP=abc run topabc 200 "$FIX"
check "TOP=abc: the default 3 is sent" '[ "$(cat "$T/calls")" = "GET /api/hot-files/digest?top=3" ]' "$(cat "$T/calls")"
KNOB_TOP=5 run top5 200 "$FIX"
check "TOP=5 is sent as top=5" '[ "$(cat "$T/calls")" = "GET /api/hot-files/digest?top=5" ]' "$(cat "$T/calls")"
KNOB_TOP= run topempty 200 "$FIX"
check "TOP unset: the default 3 is sent" '[ "$(cat "$T/calls")" = "GET /api/hot-files/digest?top=3" ]' "$(cat "$T/calls")"

# ---- D6: control characters in a name print on one line ----------------------
jq '.projects[0].rows[0].name = "evil\nname\tx" | .projects[0].total = 3' "$FIX" > "$T/nl.json"
run d6 200 "$T/nl.json"
check "D6 a name with a newline and a tab prints on one line" \
  'grep -qF -- "- alpha: 3 hot. evil name x 32 of 103 (31%)" "$T/d6.out" && [ "$(wc -l < "$T/d6.out")" = 3 ]' "$(cat "$T/d6.out")"
jq '.projects[2].run.status = "x\ny"' "$FIX" > "$T/nl2.json"
run d6b 200 "$T/nl2.json"
check "D6 a status with a newline prints on one line" 'grep -qxF -- "- gamma: not measured since never (x y)" "$T/d6b.out"' "$(cat "$T/d6b.out")"

# ---- no _jobs_req = nothing, rc 0 --------------------------------------------
check "no _jobs_req: no section, rc 0" '( unset -f _jobs_req; o=$(dg_hot_files_section); [ $? = 0 ] && [ -z "$o" ] )'

# ---- the wiring in bin/daily-digest.sh ---------------------------------------
DD="$DIR/bin/daily-digest.sh"
check "daily-digest.sh names the route in its header" 'grep -q "GET /api/hot-files/digest (worker/jobs/src/routes/hot-files-digest.js, BH-11258)" "$DD"'
check "daily-digest.sh sources the lib and appends the section" \
  'grep -q "\. \"\$SELF/lib/daily-digest-hot-files.sh\"" "$DD" && grep -q "hfs=\$(dg_hot_files_section)" "$DD"'
L_TR=$(grep -n "^# <<< table report (BH-11259)" "$DD" | cut -d: -f1)
L_HF=$(grep -n "^# >>> hot files (BH-11258)" "$DD" | cut -d: -f1)
L_HFE=$(grep -n "^# <<< hot files (BH-11258)" "$DD" | cut -d: -f1)
L_W=$(grep -n 'printf .%s\\n. "\$text" > "\$SD/\.\$D\.txt\.tmp"' "$DD" | cut -d: -f1)
check "the hot-files block sits after the table report and before the write (the cut)" \
  '[ -n "$L_TR" ] && [ -n "$L_HF" ] && [ -n "$L_HFE" ] && [ -n "$L_W" ] && [ "$L_TR" -lt "$L_HF" ] && [ "$L_HF" -lt "$L_HFE" ] && [ "$L_HFE" -lt "$L_W" ]' \
  "tr=$L_TR hf=$L_HF hfe=$L_HFE write=$L_W"

# W3: run the block itself, as it stands in bin/daily-digest.sh, with SELF on a
# scratch lib dir whose dg_hot_files_section prints a fixed line, then nothing.
awk '/^# >>> hot files \(BH-11258\)/{on=1} on{print} /^# <<< hot files \(BH-11258\)/{on=0}' "$DD" > "$T/hf-block.sh"
mkdir -p "$T/w3a/lib" "$T/w3b/lib"
printf 'dg_hot_files_section() { printf "%%s\\n" "Hot files: W3 line"; }\n' > "$T/w3a/lib/daily-digest-hot-files.sh"
printf 'dg_hot_files_section() { return 0; }\n' > "$T/w3b/lib/daily-digest-hot-files.sh"
W3_BASE=$'render line 1\nrender line 2'
w3_run() { ( SELF="$1"; text="$W3_BASE"; . "$T/hf-block.sh"; printf "%s|" "$text" ) ; }
check "W3 the block is present and non-empty" '[ -s "$T/hf-block.sh" ]'
check "W3 a non-empty section is appended after one blank line" \
  '[ "$(w3_run "$T/w3a")" = "$W3_BASE"$'"'"'\n\n'"'"'"Hot files: W3 line|" ]' "$(w3_run "$T/w3a")"
check "W3 an empty section leaves text byte-equal" \
  '[ "$(w3_run "$T/w3b")" = "$W3_BASE|" ]' "$(w3_run "$T/w3b")"
check "W3 a missing lib leaves text byte-equal" \
  '[ "$(w3_run "$T/nolib")" = "$W3_BASE|" ]' "$(w3_run "$T/nolib")"

# ---- the knob row -------------------------------------------------------------
K="$DIR/catalog/lanes.d/daily-digest.knobs.d/DAILY_DIGEST_HOT_FILES_TOP.json"
check "knob DAILY_DIGEST_HOT_FILES_TOP: int, default 3, 0..10, zero means off, read in the lib" \
  'jq -e ".env == \"DAILY_DIGEST_HOT_FILES_TOP\" and .type == \"int\" and .default == 3 and .min == 0 and .max == 10 and .zero_means == \"off\" and .read_in == \"bin/lib/daily-digest-hot-files.sh\" and .settable == true" "$K" >/dev/null 2>&1'

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
