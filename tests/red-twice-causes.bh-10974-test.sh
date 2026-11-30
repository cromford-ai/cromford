#!/bin/bash
# tests/red-twice-causes.bh-10974-test.sh — bin/red-twice-causes.sh (BH-10974)
# driven whole against a scratch harness.
#
# The lane runs from its scratch closure. Its GitHub calls go through the REAL
# bin/lib/gh-rest.sh and gh-rest-list.sh into a fake `gh` on PATH. The fake
# answers `gh api -i` for GET and POST repos/example-org/project-6/issues from a
# store file ($FX/issues.json, paged 100 a page), appends each call to
# gh-calls.log, and answers rc 97 (logged in gh97.log) on any other call. curl
# and wget are stubs that log and exit 97. bin/red-twice-report.sh is a stub
# that logs its argv and prints $FX/report.out (rc from $FX/report.rc).
# bin/lane-alert.sh is a stub that logs one line a call. Time is pinned with
# RED_TWICE_CAUSES_NOW.
#
#   M1-M5 the metric line (M2 also: a MERGED -> MERGED line is no transition)   S1-S6 cause selection   F1-F9 filing and dedup
#   E1-E4 dry run, budget, report failure, lane flag   U usage
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/red-twice-causes.bh-10974-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: red-twice-causes: $1"; }
done_() { echo "red-twice-causes: $PASS passed, $FAIL failed"; [ "$FAIL" = 0 ]; exit; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v sha1sum >/dev/null || { echo "sha1sum missing — skipping"; exit 0; }
[ -f "$DIR/bin/red-twice-causes.sh" ] || { bad "bin/red-twice-causes.sh is missing"; done_; }
TAB=$(printf '\t')
NOW=$(date -u -d '2026-10-26 08:00:00' +%s)
MK=example-org/project-6; BT=example-org/project-12

HH="$T/h"; FX="$T/fx"
mkdir -p "$HH/bin/lib" "$HH/logs" "$HH/state" "$HH/flags" "$HH/env" "$HH/locks" "$FX" "$T/path"
: > "$HH/env/global.env"
# Stubs first: scratch_install_closure never clobbers a file already there.
cat > "$HH/bin/lib/lane-gate.sh" <<'SH'
lane_gate_or_exit() { [ -e "$HARNESS/flags/lane-off-$1" ] && exit 0; return 0; }
lane_env_apply() { :; }
lane_knob() { printf '%s' "${!2:-}"; }
SH
cat > "$HH/bin/lib/gh-budget.sh" <<'SH'
gh_budget_low() { return "${FAKE_BUDGET_LOW:-1}"; }
SH
cat > "$HH/bin/red-twice-report.sh" <<'SH'
#!/bin/bash
echo "$*" >> "$REPCALLS"
[ -f "$FX/report.rc" ] && exit "$(cat "$FX/report.rc")"
cat "$FX/report.out" 2>/dev/null
exit 0
SH
cat > "$HH/bin/lane-alert.sh" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$ALERTS"
SH
chmod +x "$HH/bin/red-twice-report.sh" "$HH/bin/lane-alert.sh"
scratch_install_closure bin/red-twice-causes.sh "$HH" >/dev/null \
  || { bad "cannot install the lane closure (bin/red-twice-causes.sh)"; done_; }
[ -f "$HH/bin/lib/red-twice-cause.sh" ] && ok || bad "the closure must carry bin/lib/red-twice-cause.sh"
[ -f "$HH/bin/lib/gh-rest-list.sh" ] && ok || bad "the closure must carry the real bin/lib/gh-rest-list.sh seam"

# ---- the fake gh: issues of project-6 only, rc 97 off the map --------------
cat > "$T/path/gh" <<'SH'
#!/bin/bash
[ "$1" = api ] || { echo "97 $*" >> "$GH97"; exit 97; }
shift; M=GET; P=
while [ $# -gt 0 ]; do case "$1" in -i) shift ;; -X) M="$2"; shift 2 ;; *) P="$1"; shift; break ;; esac; done
printf '%s %s | %s\n' "$M" "$P" "$*" >> "$GHLOG"
reply() { printf 'HTTP/2 %s X\r\n\r\n%s\n' "$1" "${2:-}"; }
title=; body=; page=1; labels=
for a in "$@"; do case "$a" in title=*) title="${a#title=}" ;; body=@*) body="${a#body=@}" ;; page=*) page="${a#page=}" ;;
  'labels[]='*) labels="$labels,${a#labels[]=}" ;; esac; done
# The lane POSTs through the tracker seam (tracker_create, BH-7919): one
# `--input <payload>` of {title, body, labels}. Read the same three fields off it.
inp=; prev=; for a in "$@"; do [ "$prev" = --input ] && inp="$a"; prev="$a"; done
if [ -n "$inp" ] && [ -r "$inp" ]; then
  title=$(jq -r '.title // ""' "$inp"); body="$FX/input.body"; jq -j '.body // ""' "$inp" > "$body"
  labels=","$(jq -r '(.labels // []) | join(",")' "$inp")
fi
[ -f "$FX/issues.json" ] || echo '[]' > "$FX/issues.json"
case "$M $P" in
  "GET repos/example-org/project-6/issues")
    if [ -f "$FX/list.status" ]; then reply "$(cat "$FX/list.status")" '{"message":"fixture failure"}'; exit 0; fi
    reply 200 "$(jq -c --argjson p "$page" '.[($p - 1) * 100 : $p * 100]' "$FX/issues.json")" ;;
  "POST repos/example-org/project-6/issues")
    if [ -f "$FX/create.status" ]; then reply "$(cat "$FX/create.status")" '{"message":"Validation Failed"}'; exit 0; fi
    n=$(( $(cat "$FX/next" 2>/dev/null || echo 500) + 1 )); echo "$n" > "$FX/next"
    cp "$body" "$FX/body.$n"; printf '%s\n' "$title" > "$FX/title.$n"; printf '%s\n' "${labels#,}" > "$FX/labels.$n"
    jq -c --argjson n "$n" --arg t "$title" --rawfile b "$body" \
      '. + [{number: $n, title: $t, body: $b, state: "open", closed_at: null}]' "$FX/issues.json" > "$FX/issues.tmp" \
      && mv "$FX/issues.tmp" "$FX/issues.json"
    reply 201 "{\"number\":$n}" ;;
  *) echo "97 $M $P" >> "$GH97"; exit 97 ;;
esac
SH
printf '#!/bin/bash\necho "97 curl $*" >> "$GH97"\nexit 97\n' > "$T/path/curl"
printf '#!/bin/bash\necho "97 wget $*" >> "$GH97"\nexit 97\n' > "$T/path/wget"
chmod +x "$T/path/gh" "$T/path/curl" "$T/path/wget"

key_of() { printf '%s' "$1" | sha1sum | cut -c1-12; }
iso() { date -u -d "@$1" '+%Y-%m-%dT%H:%M:%SZ'; }

# ---- the conductor log fixture (M1-M3) --------------------------------------
tl() { printf '%s %s %s -> %s head=%s reviewed=%s merge=CLEAN reason=%s\n' "$1" "$2" "$3" "$4" "$5" "$5" "${6:-x}"; }
{ tl "2026-10-21 10:00:00Z" "$MK#201" WAIT_CI RED_TWICE aaaa1111 "red-twice: still red"
  tl "2026-10-21 12:00:00Z" "$MK#201" RED_TWICE WAIT_CI aaaa2222 "new head"
  tl "2026-10-22 10:00:00Z" "$MK#201" WAIT_CI RED_TWICE aaaa2222 "red-twice: still red"
  tl "2026-10-22 10:05:00Z" "$MK#201" RED_TWICE RED_TWICE aaaa2222 "decoy: no transition"
  tl "2026-10-22 10:06:00Z" "$MK#209" MERGED MERGED abab1111 "decoy: no transition"
  tl "2026-10-23 10:00:00Z" "$MK#201" READY MERGED aaaa2222 "merged"
  tl "2026-10-24 10:00:00Z" "$MK#202" READY MERGED bbbb1111 "merged"
  tl "2026-10-19 07:59:59Z" "$MK#204" WAIT_CI RED_TWICE cccc1111 "decoy: 1 s before the window"
  tl "2026-10-19 07:59:59Z" "$MK#207" READY MERGED cccc2222 "decoy: 1 s before the window"
  echo "2026-10-22 11:00:00Z $MK#205 BLOCKED_HUMAN re-reasoned: WAIT_CI -> RED_TWICE head=99999999"
  echo "2026-10-22 11:00:00Z $MK#208 WAIT_CI reason=was -> MERGED head=99999999"
  tl "2026-10-24 11:00:00Z" "$BT#7" WAIT_CI RED_TWICE eeee1111 "project-12"
  tl "2026-10-25 11:00:00Z" "$BT#7" READY MERGED eeee1111 "project-12"
} > "$T/log.0"
tl "2026-10-25 09:00:00Z" "$MK#203" READY MERGED dddd1111 "merged" > "$T/log.1"
{ tl "2026-10-24 09:00:00Z" "$MK#206" WAIT_CI RED_TWICE ffff1111 "in a gz rotation"
  tl "2026-10-25 09:00:00Z" "$MK#206" READY MERGED ffff1111 "in a gz rotation"; } | gzip -c > "$T/log.2.gz"

# ---- the report fixture (S1, S4, S5, S6) ------------------------------------
G_UNIT="$MK | CI | unit | Run tests | src/a.test.ts > adds"; K_UNIT=$(key_of "$MK|CI|unit|Run tests|src/a.test.ts > adds")
G_E2E="$MK | CI | e2e | Run e2e | -";                       K_E2E=$(key_of "$MK|CI|e2e|Run e2e|-")
G_LINT="$MK | CI | lint | Lint | eslint";                   K_LINT=$(key_of "$MK|CI|lint|Lint|eslint")
G_BLD="$MK | CI | build | Compile | -"
grow() { printf 'group\t%s\t%s\t%s\t%s\n' "$@"; }
{ printf 'event\t9\treal\t%s\t#1\n' "$G_UNIT"
  printf 'event\t2026-10-24 10:00:00Z\t%s#101\taaaaaaaa\t-\tCI\tunit\tRun tests\t-\treal\t-\n' "$MK"
  grow 12 real "$BT | Build | build | Compile | -" "#7,#8,#9"
  grow 9 real "$G_UNIT" "#1,#2,#3,#4,#5,#6,#7,#8,#9"
  grow 5 main-red "$G_E2E" "#11,#12,#13,#14,#15"
  grow 3 flaky "$G_LINT" "#21,#22,#23"
  grow 2 real "$G_BLD" "#31,#32"
  printf 'totals\t%s\tevents=19 main-red=5 flaky=3 real=11 unread=0\n' "$MK"
} > "$T/report.main"

reset() {
  scratch_rm "$FX"; mkdir -p "$FX"
  rm -f "$HH/logs/"* "$HH/flags/"* "$T/gh-calls.log" "$T/report-calls.log" "$T/alerts.log"
  cp "$T/log.0" "$HH/logs/merge-conductor.log"; cp "$T/log.1" "$HH/logs/merge-conductor.log.1"
  cp "$T/log.2.gz" "$HH/logs/merge-conductor.log.2.gz"
  cp "$T/report.main" "$FX/report.out"
  echo '[]' > "$FX/issues.json"
}
run() { # run [env=val ...] -- [args]
  local envs=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  [ "${1:-}" = -- ] && shift
  env -u GH_TOKEN -u GITHUB_TOKEN -u JOBS_URL PATH="$T/path:$PATH" HARNESS="$HH" FX="$FX" GHLOG="$T/gh-calls.log" \
    GH97="$T/gh97.log" REPCALLS="$T/report-calls.log" ALERTS="$T/alerts.log" GH_ETAG=0 \
    HARNESS_TEST_SANDBOX=1 RED_TWICE_CAUSES_NOW="$NOW" "${envs[@]}" bash "$HH/bin/red-twice-causes.sh" "$@" 2>"$T/err"
}
LOG="$HH/logs/red-twice-causes.log"
posts() { if [ -f "$T/gh-calls.log" ]; then grep -c '^POST repos/example-org/project-6/issues ' "$T/gh-calls.log" || true; else echo 0; fi; }
runline() { grep " run repo=$MK " "$LOG" 2>/dev/null | tail -1; }
alerts() { if [ -f "$T/alerts.log" ]; then grep -c . "$T/alerts.log"; else echo 0; fi; }
filed_titles() { cat "$FX"/title.* 2>/dev/null; }
filed_bodies() { cat "$FX"/body.* 2>/dev/null; }
# issue <number> <state> <closed_at|null> <body>
issue() { jq -c --argjson n "$1" --arg s "$2" --arg c "$3" --arg b "$4" \
  '. + [{number: $n, title: "x", state: $s, closed_at: (if $c == "null" then null else $c end), body: $b}]' "$FX/issues.json" > "$FX/i.tmp" \
  && mv "$FX/i.tmp" "$FX/issues.json"; }

# ---- M1-M3 the metric, F1 the fresh filing (S1, S4, S5) ---------------------
reset
OUT=$(run --); rc=$?
[ "$rc" = 0 ] && ok || bad "F1 rc 0, got $rc (stderr: $(head -3 "$T/err"))"
M=$(grep " metric repo=$MK " "$LOG" 2>/dev/null)
[ "$M" = "2026-10-26 metric repo=$MK days=7 merged=3 merged_red_twice=1 share_pct=33 transitions=2" ] \
  && ok || bad "M1-M3 the metric line, got '$M' (log: $(cat "$LOG" 2>/dev/null))"
grep -q " metric repo=$BT " "$LOG" 2>/dev/null && bad "M2 project-12 is not in RED_TWICE_FILE_REPOS (default project-6)" || ok
[ "$(posts)" = 2 ] && ok || bad "F1 exactly 2 POSTs (TOP=2 default), got $(posts): $(cat "$T/gh-calls.log" 2>/dev/null)"
OTHER=$(grep -v '^GET repos/example-org/project-6/issues \|^POST repos/example-org/project-6/issues ' "$T/gh-calls.log")
[ -z "$OTHER" ] && ok || bad "T3 only repos/example-org/project-6/issues calls, got: $OTHER"
grep -q '^GET repos/example-org/project-6/issues .*state=all.*labels=red-twice-cause' "$T/gh-calls.log" \
  && ok || bad "F1 the dedup list is ONE state=all list on label red-twice-cause, got: $(grep '^GET' "$T/gh-calls.log")"
[ "$(cat "$T/report-calls.log" 2>/dev/null)" = "--repo $MK --dry-run" ] && ok || bad "T2 the report runs as --repo $MK --dry-run, got '$(cat "$T/report-calls.log" 2>/dev/null)'"
TT=$(filed_titles)
grep -qxF "RED_TWICE cause: CI / unit / Run tests (9 PRs in 7 days)" <<<"$TT" && ok || bad "F1/S1 the count-9 title, got: $TT"
grep -qxF "RED_TWICE cause: CI / e2e / Run e2e (5 PRs in 7 days)" <<<"$TT" && ok || bad "F1/S1 the count-5 title, got: $TT"
grep -q 'lint\|build\|Compile' <<<"$TT" && bad "S1/S4 only the top 2 project-6 groups are filed (not lint 3, build 2, project-12 12): $TT" || ok
for f in "$FX"/labels.*; do [ "$(cat "$f")" = "ai-build,red-twice-cause" ] && ok || bad "F1 labels ai-build,red-twice-cause, got '$(cat "$f")'"; done
B=$(filed_bodies)
grep -qF "<!-- red-twice-cause: $K_UNIT -->" <<<"$B" && ok || bad "F1 the unit body has its marker $K_UNIT"
grep -qF "<!-- red-twice-cause: $K_E2E -->" <<<"$B" && ok || bad "S6 the e2e body (test '-') has its marker $K_E2E"
grep -qF "[#11](https://github.com/$MK/pull/11)" <<<"$B" && ok || bad "F1 the body links the PRs"
grep -qF 'Filed by example-org/cromford#10974 (bin/red-twice-causes.sh).' <<<"$B" && ok || bad "F1 the body names its source"
grep -qE '^(Part of #|Order:|Blocked-by:)' <<<"$B" && bad "F1 the body never writes Part of / Order / Blocked-by lines" || ok
grep -q '—' <<<"$B" && bad "F1 the body has no em dash" || ok
grep -q 'main is red' <<<"$(cat "$FX/body.$(grep -lx 'RED_TWICE cause: CI / e2e.*' "$FX"/title.* | sed 's/.*title\.//')")" \
  && ok || bad "F1 the main-red body says what main-red means"
RL=$(runline)
grep -q "run repo=$MK groups=4 eligible=3 filed=2 reused=0 cooling=0 failed=0 dry_run=0$" <<<"$RL" \
  && ok || bad "F1/S5 run line groups=4 eligible=3 filed=2 (event/totals/project-12 rows not counted), got '$RL'"
[ "$(alerts)" = 0 ] && ok || bad "F1 no alert on a clean run, got: $(cat "$T/alerts.log")"

# ---- F6 round trip, M4 one metric line a day ---------------------------------
: > "$T/gh-calls.log"
run -- >/dev/null
[ "$(posts)" = 0 ] && ok || bad "F6 the second run files nothing, got $(posts) POSTs"
grep -q "filed=0 reused=2 cooling=0 failed=0" <<<"$(runline)" && ok || bad "F6 the second run reuses 2, got '$(runline)'"
[ "$(grep -c " metric repo=$MK " "$LOG")" = 1 ] && ok || bad "M4 one metric line a day, got $(grep -c " metric repo=$MK " "$LOG")"
[ "$(grep -c " run repo=$MK " "$LOG")" = 2 ] && ok || bad "M4 one run line a run"

# ---- S2 count 2 alone ---------------------------------------------------------
reset; grow 2 real "$G_BLD" "#31,#32" > "$FX/report.out"
run -- >/dev/null
[ "$(posts)" = 0 ] && ok || bad "S2 a count-2 group is not filed (MIN_COUNT 3)"
grep -q "groups=1 eligible=0 filed=0" <<<"$(runline)" && ok || bad "S2 eligible=0, got '$(runline)'"
reset; grow 2 real "$G_BLD" "#31,#32" > "$FX/report.out"
run RED_TWICE_FILE_MIN_COUNT=2 -- >/dev/null
[ "$(posts)" = 1 ] && ok || bad "S2 RED_TWICE_FILE_MIN_COUNT=2 files the count-2 group, got $(posts)"

# ---- S3 a tie on count is ordered by key, stable -----------------------------
GA="$MK | CI | ta | sa | -"; GB="$MK | CI | tb | sb | -"
KA=$(key_of "$MK|CI|ta|sa|-"); KB=$(key_of "$MK|CI|tb|sb|-")
if [[ "$KA" < "$KB" ]]; then WIN=ta; else WIN=tb; fi
for order in ab ba; do
  reset
  if [ "$order" = ab ]; then { grow 4 real "$GA" "#1"; grow 4 real "$GB" "#2"; } > "$FX/report.out"
  else { grow 4 real "$GB" "#2"; grow 4 real "$GA" "#1"; } > "$FX/report.out"; fi
  run RED_TWICE_FILE_TOP=1 -- >/dev/null
  [ "$(filed_titles)" = "RED_TWICE cause: CI / $WIN / s${WIN#t} (4 PRs in 7 days)" ] && ok || bad "S3 ($order) the tie goes to the smaller key ($WIN), got '$(filed_titles)'"
done

# ---- F2 open issue, F3 closed 3 days ago, F4 closed 20 days ago --------------
reset; issue 77 open null "old text <!-- red-twice-cause: $K_UNIT -->"
run -- >/dev/null
[ "$(posts)" = 1 ] && ok || bad "F2 an open issue with the marker stops its refile, got $(posts) POSTs"
grep -q "filed=1 reused=1 cooling=0" <<<"$(runline)" && ok || bad "F2 reused=1, got '$(runline)'"
reset; issue 78 closed "$(iso $(( NOW - 3 * 86400 )))" "<!-- red-twice-cause: $K_UNIT -->"
run -- >/dev/null
[ "$(posts)" = 1 ] && ok || bad "F3 closed 3 days ago is cooling, got $(posts) POSTs"
grep -q "filed=1 reused=0 cooling=1" <<<"$(runline)" && ok || bad "F3 cooling=1, got '$(runline)'"
reset; issue 79 closed "$(iso $(( NOW - 20 * 86400 )))" "<!-- red-twice-cause: $K_UNIT -->"
run -- >/dev/null
[ "$(posts)" = 2 ] && ok || bad "F4 closed 20 days ago (cooldown 14) is filed again, got $(posts) POSTs"
reset; issue 79 closed "$(iso $(( NOW - 20 * 86400 )))" "<!-- red-twice-cause: $K_UNIT -->"
run RED_TWICE_FILE_COOLDOWN_DAYS=30 -- >/dev/null
[ "$(posts)" = 1 ] && ok || bad "F4 RED_TWICE_FILE_COOLDOWN_DAYS=30 makes 20 days cooling, got $(posts)"

# ---- F5 another key, the key text without its marker -------------------------
reset; issue 80 open null "<!-- red-twice-cause: 000000000000 -->"
issue 81 open null "see the comment: red-twice-cause: $K_UNIT"
run -- >/dev/null
[ "$(posts)" = 2 ] && ok || bad "F5 another key's marker, or the key without its marker, is not a dedup hit, got $(posts) POSTs"

# ---- F8 a 2-page list, then a list that fails or is at its cap ---------------
reset
for i in $(seq 1 100); do printf '{"number":%d,"title":"x","state":"open","closed_at":null,"body":"n"}\n' "$i"; done \
  | jq -sc --arg b "<!-- red-twice-cause: $K_UNIT -->" '. + [{number: 101, title: "x", state: "open", closed_at: null, body: $b}]' > "$FX/issues.json"
run -- >/dev/null
grep -q 'page=2' "$T/gh-calls.log" && ok || bad "F8 the list reads page 2"
[ "$(posts)" = 1 ] && grep -q "reused=1" <<<"$(runline)" && ok || bad "F8 the marker on row 101 is reused, got $(posts) POSTs, '$(runline)'"
run RED_TWICE_FILE_LIST_MAX=100 -- >/dev/null
grep -q "stopped=issue-list" <<<"$(runline)" && ok || bad "F8 a list at its cap stops the run, got '$(runline)'"
reset; echo 500 > "$FX/list.status"
run -- >/dev/null
[ "$(posts)" = 0 ] && ok || bad "F8 a failed list files nothing, got $(posts) POSTs"
grep -q "filed=0 .*stopped=issue-list$" <<<"$(runline)" && ok || bad "F8 stopped=issue-list, got '$(runline)'"
[ "$(alerts)" = 1 ] && ok || bad "F8 one alert for a failed list, got $(alerts)"

# ---- F7 every POST answers 422 ------------------------------------------------
reset; echo 422 > "$FX/create.status"
run -- >/dev/null
[ "$(posts)" = 2 ] && ok || bad "F7 2 POSTs tried"
grep -q "filed=0 reused=0 cooling=0 failed=2" <<<"$(runline)" && ok || bad "F7 failed=2, got '$(runline)'"
[ "$(alerts)" = 1 ] && ok || bad "F7 exactly 1 alert line, got $(alerts): $(cat "$T/alerts.log" 2>/dev/null)"
grep -q -- '--severity warn' "$T/alerts.log" 2>/dev/null && grep -q "$MK" "$T/alerts.log" && ok || bad "F7 the alert is warn and names the repo: $(cat "$T/alerts.log" 2>/dev/null)"
reset; echo 201 > "$FX/create.status"
run -- >/dev/null
grep -q "filed=0 reused=0 cooling=0 failed=2" <<<"$(runline)" && ok || bad "F7 a 201 answer with no .number is failed, never filed, got '$(runline)'"

# ---- M5 no conductor log --------------------------------------------------------
reset; rm -f "$HH/logs/merge-conductor.log"*
run -- >/dev/null
grep -q " metric repo=" "$LOG" && bad "M5 no metric line without a log" || ok
grep -q "filed=2 .*stopped=no-log$" <<<"$(runline)" && ok || bad "M5 stopped=no-log and the filing still runs, got '$(runline)'"

# ---- E1 dry run ---------------------------------------------------------------
reset
OUT=$(run -- --dry-run); rc=$?
[ "$rc" = 0 ] && ok || bad "E1 rc 0"
[ "$(posts)" = 0 ] && ok || bad "E1 a dry run sends no POST"
[ ! -s "$LOG" ] && ok || bad "E1 a dry run writes no log line: $(cat "$LOG")"
grep -q "would file: RED_TWICE cause: CI / unit / Run tests" <<<"$OUT" && ok || bad "E1 the dry run prints the plan, got: $OUT"
grep -q "metric repo=$MK .*merged=3" <<<"$OUT" && ok || bad "E1 the dry run prints the metric"
[ "$(alerts)" = 0 ] && ok || bad "E1 a dry run sends no alert"

# ---- E2 budget low, TOP=0 -----------------------------------------------------
reset
run FAKE_BUDGET_LOW=0 -- >/dev/null
[ ! -s "$T/gh-calls.log" ] && ok || bad "E2 no gh call when the budget is low"
[ ! -s "$T/report-calls.log" ] && ok || bad "E2 no report call when the budget is low"
grep -q "stopped=budget$" <<<"$(runline)" && ok || bad "E2 stopped=budget, got '$(runline)'"
[ "$(alerts)" = 0 ] && ok || bad "E2 budget low is not an alert"
reset
run RED_TWICE_FILE_TOP=0 -- >/dev/null
[ ! -s "$T/gh-calls.log" ] && [ ! -s "$T/report-calls.log" ] && ok || bad "E2 TOP=0 is metric only"
grep -q " metric repo=$MK " "$LOG" && ok || bad "E2 TOP=0 still writes the metric"

# ---- E3 report fails ----------------------------------------------------------
reset; echo 1 > "$FX/report.rc"
run -- >/dev/null
[ "$(posts)" = 0 ] && [ ! -s "$T/gh-calls.log" ] && ok || bad "E3 a failed report files nothing and lists nothing"
grep -q "stopped=report$" <<<"$(runline)" && ok || bad "E3 stopped=report, got '$(runline)'"
reset; echo 'garbage line' > "$FX/report.out"
run -- >/dev/null
grep -q "stopped=report$" <<<"$(runline)" && ok || bad "E3 a report with no rows it can parse is stopped=report, got '$(runline)'"
reset; : > "$FX/report.out"
run -- >/dev/null
grep -q "groups=0 eligible=0 filed=0 .*dry_run=0$" <<<"$(runline)" && ok || bad "E3 an empty report (no RED_TWICE) is groups=0, not a stop, got '$(runline)'"

# ---- E4 lane flag -------------------------------------------------------------
reset; touch "$HH/flags/lane-off-red-twice-causes"
run -- >/dev/null; rc=$?
[ "$rc" = 0 ] && [ ! -s "$LOG" ] && [ ! -s "$T/gh-calls.log" ] && [ ! -s "$T/report-calls.log" ] && ok || bad "E4 the lane flag stops all: rc $rc"
grep -q 'lane_gate_or_exit red-twice-causes$' "$DIR/bin/red-twice-causes.sh" && ok || bad "E4 the script calls lane_gate_or_exit red-twice-causes"

# ---- --groups and --repos seam ------------------------------------------------
reset; rm -f "$FX/report.out"; cp "$T/report.main" "$T/saved.tsv"
run -- --groups "$T/saved.tsv" >/dev/null
[ ! -s "$T/report-calls.log" ] && [ "$(posts)" = 2 ] && ok || bad "T2 --groups reads a saved report and runs no report"

# ---- U usage ------------------------------------------------------------------
for a in "--bogus" "--groups"; do
  # shellcheck disable=SC2086
  run -- $a >/dev/null; rc=$?
  [ "$rc" = 2 ] && ok || bad "U '$a' is rc 2, got $rc"
done

# ---- F9 nothing left the stub -------------------------------------------------
[ ! -s "$T/gh97.log" ] && ok || bad "F9 a call left the fixture map: $(head -3 "$T/gh97.log")"
RAW=$(sed -E 's/(^|[[:space:]])#.*$//' "$DIR/bin/red-twice-causes.sh" | grep -nE 'gh api|gh issue|(^|[;&|({]|\$\(|then|do|else)[[:space:]]*gh[[:space:]]')
[ -z "$RAW" ] && ok || bad "F9 bin/red-twice-causes.sh holds a raw gh call: $RAW"

done_
