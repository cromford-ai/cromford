#!/bin/bash
# tests/flaky-e2e-ledger.bh-10652-test.sh — BH-10652: the Playwright test
# level of the flake ledger. bin/flaky-detect.sh reads per-test record.json
# artifacts into ci_flakes, bin/flaky-tier.sh step 8 quarantines a test after
# E2E_FLAKE_SHAS distinct shas (at most E2E_QUARANTINE_MAX), files ONE board
# ticket per test FIRST, releases on a closed ticket and writes the active list
# to the repo variable. The lib is bin/lib/flaky-e2e.sh.
#
# Both REAL lanes run against a scratch $HARNESS (scratch_install_closure). The
# vendor seams are fakes with 0 network calls:
#   bin/jobs-client.sh  the real bin/lib/jobs/{settings,cost,jobs}.sh over a
#                       stateful _jobs_req (tests/fixtures/flaky-e2e.bh-10652/fake-jobs.py)
#   gh (PATH)           fake-gh.py: runs, artifacts (real zips), compare, variables
#   curl (PATH)         fake-board.py: the board at https://board.example
#   bin/lane-alert.sh   records its argv
# Every call lands in calls.log, one line each.
#
# Cases (the plan's ## Acceptance tests): D1-D8 the reader, B1-B6 evidence on
# main, Q1-Q9 quarantine, F1-F2 the board headers, R1-R4 release, X1-X6 exit
# paths, P1-P4 Production QA, RT1-RT4 round trips, K1-K2 config, S1 the tick
# line, DRY, Z1 no vendor call escaped, E1 the production entry points.
#
#   HARNESS_TEST_SANDBOX=1 bash tests/flaky-e2e-ledger.bh-10652-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
# TEST-CHANGE BH-11972: the board adapter resolves the board host before the call.
. "$(dirname "$0")/lib/board-net.bh-11972.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 || { echo "SKIP: jq/python3 missing"; exit 0; }

FIX="$DIR/tests/fixtures/flaky-e2e.bh-10652"
LIB="$DIR/bin/lib/flaky-e2e.sh"
[ -r "$LIB" ] && ok || bad "bin/lib/flaky-e2e.sh is missing"
H="$T/h"; FX="$T/fx"; CALLS="$T/calls.log"; SB="$T/stubbin"
SLUG=example-org/project-3
ADMIN=ghp_FIXTURE_ADMIN_TOKEN_10652
FAKE_NOW=1796126400            # 2026-12-01 12:00:00Z; the 7d window starts 2026-11-24
mkdir -p "$H/bin/lib" "$H/env" "$H/logs" "$SB"

# ── the scratch harness: stubs first (no-clobber), then the real closures ────
: > "$H/bin/lib/lane-gate.sh"; : > "$H/bin/lib/wake-lanes.sh"
printf 'gh_repo_use_token() { return 0; }\ngh_repo_token_reset() { :; }\n' > "$H/bin/lib/gh-repo-token.sh"
printf 'gh_auth_for() { return 0; }\ngh_auth_reset() { :; }\n' > "$H/bin/lib/gh-app-auth.sh"
cat > "$H/bin/lane-alert.sh" <<EOF
#!/bin/bash
echo "ALERT \$*" >> "$CALLS"
EOF
cat > "$H/bin/jobs-client.sh" <<EOF
# shellcheck source=/dev/null
. "$DIR/bin/lib/jobs/settings.sh"; . "$DIR/bin/lib/jobs/cost.sh"; . "$DIR/bin/lib/jobs/jobs.sh"
JOBS_BOX=fixture-box
_jobs_req() { python3 -I "$FIX/fake-jobs.py" "\$FE_FX" "\$FE_CALLS" "\$@"; }
EOF
chmod +x "$H/bin/lane-alert.sh"
for s in bin/flaky-detect.sh bin/flaky-tier.sh bin/fleet-conf.sh bin/internal-token-for.sh; do
  ( cd "$DIR" && scratch_install_closure "$s" "$H" ) >/dev/null || { echo "FAIL: could not install $s"; exit 1; }
done
printf '#!/bin/bash\nexec python3 -I "%s/fake-gh.py" "$@"\n' "$FIX" > "$SB/gh"
printf '#!/bin/bash\nexec python3 -I "%s/fake-board.py" "$@"\n' "$FIX" > "$SB/curl"
chmod +x "$SB/gh" "$SB/curl"
board_getent "$SB" || exit 1
cat > "$H/fleet.conf" <<'EOF'
cromford example-org/cromford https://hub.example - 0 box-a
project-3  example-org/project-3  https://project-3.example  /api/board  2  box-a
demo-os  example-org/demo-os  https://demo.example  /api/board  3  box-a
EOF
printf 'PROJECT_3_OS_API_BASE=https://board.example\nproject-3_OS_INTERNAL_API_TOKEN=tok-fixture-10652\n' > "$H/env/project-3.env"
printf 'DEMO_OS_API_BASE=https://board.example\nDEMO_OS_INTERNAL_API_TOKEN=tok-fixture-10652d\n' > "$H/env/demo-os.env"
printf 'GH_ADMIN_TOKEN=%s\n' "$ADMIN" > "$H/env/github-admin.env"
: > "$H/env/global.env"
export HARNESS="$H" FLEET_CONF="$H/fleet.conf" REGISTRY_SOURCE=file FE_FX="$FX" FE_CALLS="$CALLS" FE_ADMIN="$ADMIN"
export PATH="$SB:$PATH" TMPDIR="$T" GH_ETAG=0 JOBS_SETTINGS_CACHE_S=0 HARNESS_SECRET=fixture-secret JOBS_URL=https://jobs.example

PROT='e2e/roles/** e2e/tier1-critical/** e2e/**/*access*api* e2e/**/*api*access* e2e/**/*payment*api* e2e/**/*api*payment* e2e/api/*access* e2e/api/*payment*'
# reset — a fresh world: the seeded settings, no rows, no runs, no board.
reset() {
  local d; for d in "$FX" "$H/state" "$H/logs" "$H/locks"; do scratch_rm "$d" || exit 1; done
  [ -s "$CALLS" ] && cat "$CALLS" >> "$T/all-calls.log"
  mkdir -p "$FX/gh" "$H/logs"; : > "$CALLS"; : > "$FX/settings.tsv"; echo '[]' > "$FX/flakes.json"
  set_row flaky_e2e.projects project-3
  set_row flaky_e2e.project-3.workflow .github/workflows/e2e.yml
  set_row flaky_e2e.project-3.artifact_prefix e2e-result-shard-
  set_row flaky_e2e.project-3.record_file record.json
  set_row flaky_e2e.project-3.main_branch main
  set_row flaky_e2e.project-3.variable E2E_QUARANTINE
  set_row flaky_e2e.project-3.protected "$PROT"
  set_row flaky_e2e.project-3.spec_root e2e/
  # BH-11760: the owners of the two lanes' active rows.
  set_row ci.quarantine.owner.flaky-e2e qa-owner
  set_row ci.quarantine.owner.flaky-tier qa-owner
}
set_row() { printf '%s\t%s\n' "$1" "$2" >> "$FX/settings.tsv"; }
del_row() { awk -F'\t' -v k="$1" '$1 != k' "$FX/settings.tsv" > "$FX/s.tmp" && mv "$FX/s.tmp" "$FX/settings.tsv"; }
# rec <name> <shape> <entry>... — a record file; prints its path.
rec() { local f="$T/rec-$1.json"; shift; python3 -I "$FIX/mk.py" record "$f" "$@"; printf '%s' "$f"; }
# run <id> <sha> <branch> <event> <conclusion> <created> <record>... — one completed E2E run.
run() { python3 -I "$FIX/mk.py" run "$FX" e2e.yml "$@"; }
# fl <day> <file> <title> <sha> — one Playwright flake row for project-3 in the ledger.
fl() {
  jq -c --arg d "$1" --arg f "$2" --arg t "$3" --arg h "$4" \
    '. + [{day: $d, repo: "example-org/project-3", workflow: ("playwright:" + $f), test: ("pw:" + $f + " > " + $t), head: $h, kind: "flake"}]' \
    "$FX/flakes.json" > "$FX/f.tmp" && mv "$FX/f.tmp" "$FX/flakes.json"
}
three() { fl 2026-11-26 "$1" "$2" "${3}01"; fl 2026-11-27 "$1" "$2" "${3}02"; fl 2026-11-28 "$1" "$2" "${3}03"; }
# qrow <test> <active> <actor> <updated_at> <reason> — one quarantine row for project-3.
qrow() {
  [ -s "$FX/q.json" ] || echo '[]' > "$FX/q.json"
  jq -c --arg t "$1" --argjson a "$2" --arg c "$3" --arg u "$4" --arg r "$5" \
    '. + [{repo: "example-org/project-3", test: $t, active: $a, actor: $c, updated_at: $u, reason: $r}]' "$FX/q.json" > "$FX/q.tmp" && mv "$FX/q.tmp" "$FX/q.json"
}
# ticket <id> <key> <title> <status> — one ticket already on the board.
ticket() {
  [ -s "$FX/board.json" ] || echo '{"tickets":[],"next":50}' > "$FX/board.json"
  jq -c --arg i "$1" --arg k "$2" --arg t "$3" --arg s "$4" '.tickets += [{id: $i, key: $k, title: $t, status: $s, idem: ""}]' \
    "$FX/board.json" > "$FX/b.tmp" && mv "$FX/b.tmp" "$FX/board.json"
}
tstatus() { jq -c --arg i "$1" --arg s "$2" '.tickets |= map(if .id == $i then .status = $s else . end)' "$FX/board.json" > "$FX/b.tmp" && mv "$FX/b.tmp" "$FX/board.json"; }
detect() { bash "$H/bin/flaky-detect.sh" project-3 --days 3650 "$@" > "$T/out" 2>&1; }
tier()   { env FLAKY_TIER_NOW="$FAKE_NOW" "$@" bash "$H/bin/flaky-tier.sh" cromford > "$T/out" 2>&1; }
cnt()  { grep -c -- "$1" "$CALLS" 2>/dev/null || true; }
posts() { grep -c '^CURL POST /boards/b1/tickets ' "$CALLS" 2>/dev/null || true; }
# pwrows [kind] — the Playwright ledger rows: <test> TAB <head>.
pwrows() { jq -r '.[]? | select(.workflow | startswith("playwright:")) | "\(.test)\t\(.head)"' "$FX/flakes.json" 2>/dev/null | sort; }
qactive() { jq -r '.[]? | select(.active == 1) | .test' "$FX/q.json" 2>/dev/null | sort; }
var() { cat "$FX/gh/var.example-org_project-3.E2E_QUARANTINE" 2>/dev/null; }
h16() { printf '%s' "$1" | sha256sum | cut -c1-16; }
SHA() { printf '%040d' "$1" | sed 's/^0/a/'; }   # a fixed 40-hex sha per number
tickline() { grep 'flaky-e2e example-org/project-3: candidates=' "$H/logs/flaky-tier.log" | tail -n 1; }

# ═════ the reader (bin/flaky-detect.sh project-3) ═════════════════════════════
# D1: one record, attempt 1 failed, attempt 2 passed => one row, counts 1.
reset
R=$(rec d1 a 'e2e/d1/a.spec.ts|d1 test|passed|failed,passed' 'e2e/d1/b.spec.ts|d1 steady|passed|passed')
run 1001 "$(SHA 1001)" feat/d1 pull_request success 2026-11-27T10:00:00Z "$R"
detect; RC=$?
[ "$RC" = 0 ] && ok || bad "D1 lane rc=$RC: $(cat "$T/out")"
[ "$(pwrows)" = "pw:e2e/d1/a.spec.ts > d1 test	$(SHA 1001)" ] && ok || bad "D1 rows: '$(pwrows)'"
jq -e '.[] | select(.test == "pw:e2e/d1/a.spec.ts > d1 test") | .workflow == "playwright:e2e/d1/a.spec.ts" and .kind == "flake" and .day == "2026-11-27"' "$FX/flakes.json" >/dev/null \
  && ok || bad "D1 row fields: $(cat "$FX/flakes.json")"
grep -q 'flaky-e2e example-org/project-3 runs=1/1 capped=0 failed_reads=0 flake_shas=1 ' "$H/logs/flaky-detect.log" && ok || bad "D1 log: $(cat "$H/logs/flaky-detect.log")"
grep -qx '1001:1' "$H/state/flaky-e2e/project-3.seen" && ok || bad "D1 seen: $(cat "$H/state/flaky-e2e/project-3.seen" 2>/dev/null)"
# a second tick reads nothing again (seen) and keeps the one row
: > "$CALLS"; detect
[ "$(cnt 'actions/runs/1001/artifacts')" = 0 ] && [ "$(pwrows | wc -l)" = 1 ] && ok || bad "D1 tick 2 re-read: $(cat "$CALLS")"

# D2: fail in run A, pass in run B on one sha => 1; a third run on that sha => still 1.
reset
RF=$(rec d2f a 'e2e/d2.spec.ts|d2|failed|failed'); RP=$(rec d2p a 'e2e/d2.spec.ts|d2|passed|passed')
run 1101 "$(SHA 1101)" feat/d2 pull_request failure 2026-11-27T10:00:00Z "$RF"
run 1102 "$(SHA 1101)" feat/d2 pull_request failure 2026-11-27T11:00:00Z "$RP"
run 1103 "$(SHA 1101)" feat/d2 pull_request failure 2026-11-27T12:00:00Z "$RF"
detect
[ "$(pwrows)" = "pw:e2e/d2.spec.ts > d2	$(SHA 1101)" ] && ok || bad "D2 rows: '$(pwrows)'"
# D2b: the failure read on one tick, the green run on a later tick => the pair holds.
reset
run 1111 "$(SHA 1111)" feat/d2b pull_request failure 2026-11-27T10:00:00Z "$(rec d2bf a 'e2e/d2b.spec.ts|d2b|failed|failed')"
detect
[ -z "$(pwrows)" ] && grep -q 'd2b' "$H/state/flaky-e2e/project-3.partial" && ok || bad "D2b tick 1: rows '$(pwrows)' partial '$(cat "$H/state/flaky-e2e/project-3.partial" 2>/dev/null)'"
run 1112 "$(SHA 1111)" feat/d2b pull_request success 2026-11-27T11:00:00Z "$(rec d2bp a 'e2e/d2b.spec.ts|d2b|passed|passed')"
detect
[ "$(pwrows)" = "pw:e2e/d2b.spec.ts > d2b	$(SHA 1111)" ] && ok || bad "D2b rows: '$(pwrows)'"

# D3 failed only on a PR sha; D4 passed only; D5 status flaky; cancelled run.
reset
run 1201 "$(SHA 1201)" feat/d3 pull_request failure 2026-11-27T10:00:00Z "$(rec d3 a 'e2e/d3.spec.ts|d3|failed|failed,failed')"
run 1202 "$(SHA 1202)" feat/d4 pull_request success 2026-11-27T10:00:00Z "$(rec d4 a 'e2e/d4.spec.ts|d4|passed|passed')"
run 1203 "$(SHA 1203)" feat/d5 pull_request success 2026-11-27T10:00:00Z "$(rec d5 a 'e2e/d5.spec.ts|d5|flaky|')"
run 1204 "$(SHA 1204)" feat/dc pull_request cancelled 2026-11-27T10:00:00Z "$(rec dc a 'e2e/dc.spec.ts|dc|flaky|')"
detect
[ "$(pwrows)" = "pw:e2e/d5.spec.ts > d5	$(SHA 1203)" ] && ok || bad "D3/D4/D5 rows: '$(pwrows)'"
[ "$(cnt 'actions/runs/1204/artifacts')" = 0 ] && grep -qx '1204:1' "$H/state/flaky-e2e/project-3.seen" && ok || bad "D cancelled run was read or not marked seen"

# D6 the second record shape; D7 an entry with no id is dropped; static fixtures.
reset
run 1301 "$(SHA 1301)" feat/d6 pull_request failure 2026-11-27T10:00:00Z "$FIX/record-shape-b.json"
run 1302 "$(SHA 1302)" feat/d6 pull_request failure 2026-11-27T10:00:00Z "$FIX/record-shape-a.json"
detect
EXP=$(printf 'pw:e2e/finance/invoices.spec.ts > creates an invoice\t%s\npw:e2e/members/list.spec.ts > lists members\t%s' "$(SHA 1301)" "$(SHA 1302)")
[ "$(pwrows)" = "$EXP" ] && ok || bad "D6/D7 rows: '$(pwrows)'"
grep -q 'failed_reads=0' "$H/logs/flaky-detect.log" && ok || bad "D7 a nameless entry failed the read: $(cat "$H/logs/flaky-detect.log")"

# D8 a record that is not JSON: no row, the run stays unread, failed_reads=1.
reset
run 1401 "$(SHA 1401)" feat/d8 pull_request failure 2026-11-27T10:00:00Z - "$(rec d8 a 'e2e/d8.spec.ts|d8|flaky|')"
detect
[ -z "$(pwrows)" ] && ok || bad "D8 rows from a broken run: '$(pwrows)'"
! grep -q '^1401:' "$H/state/flaky-e2e/project-3.seen" 2>/dev/null && grep -q 'failed_reads=1' "$H/logs/flaky-detect.log" \
  && ok || bad "D8 seen '$(cat "$H/state/flaky-e2e/project-3.seen" 2>/dev/null)' log '$(cat "$H/logs/flaky-detect.log")'"

# ═════ evidence on main (b) ════════════════════════════════════════════════
# main_case <n> <compare files json|fail|none> [branch] — a green main push at P,
# then a red main push at S where e2e/b<n>.spec.ts failed only.
main_case() {
  local n="$1" P S
  P=$(SHA "${n}0"); S=$(SHA "${n}1")
  run "${n}0" "$P" main push success 2026-11-27T08:00:00Z "$(rec "b${n}p" a "e2e/b$n.spec.ts|b$n|passed|passed")"
  run "${n}1" "$S" "${3:-main}" push failure 2026-11-27T09:00:00Z "$(rec "b${n}f" a "e2e/b$n.spec.ts|b$n|failed|failed")"
  case "$2" in
    fail|none) ;;
    *) printf '%s' "$2" > "$FX/gh/compare.$P.$S.json" ;;
  esac
}
reset; main_case 21 '{"files":[{"filename":"src/app/other.ts"}]}'; detect
[ "$(pwrows)" = "pw:e2e/b21.spec.ts > b21	$(SHA 211)" ] && ok || bad "B1 rows: '$(pwrows)' calls: $(grep compare "$CALLS")"
reset; main_case 22 '{"files":[{"filename":"src/x.ts"},{"filename":"e2e/b22.spec.ts"}]}'; detect
[ -z "$(pwrows)" ] && [ "$(cnt compare/)" = 1 ] && ok || bad "B2 spec changed in range: rows '$(pwrows)'"
reset; main_case 23 "$(jq -nc '{files: [range(300) | {filename: "src/f\(.).ts"}]}')"; detect
[ -z "$(pwrows)" ] && ok || bad "B3 300 files counted: '$(pwrows)'"
reset; main_case 24 fail; detect
[ -z "$(pwrows)" ] && [ "$(cnt compare/)" = 1 ] && ok || bad "B4 failed compare counted: '$(pwrows)'"
reset; main_case 25 '{"files":[]}' gh-readonly-queue/main/pr-25; detect
[ -z "$(pwrows)" ] && [ "$(cnt compare/)" = 0 ] && ok || bad "B5 merge-queue run used as main: rows '$(pwrows)' compares $(cnt compare/)"
reset; main_case 26 '{"files":[]}'
run 262 "$(SHA 262)" main push failure 2026-11-27T10:00:00Z "$(rec b26g a 'e2e/b26g.spec.ts|b26g|failed|failed')"
printf '{"files":[]}' > "$FX/gh/compare.$(SHA 260).$(SHA 262).json"
env E2E_FLAKE_MAX_COMPARES=1 bash "$H/bin/flaky-detect.sh" project-3 --days 3650 > "$T/out" 2>&1
[ "$(cnt compare/)" = 1 ] && [ "$(pwrows | wc -l)" = 1 ] && grep -q 'compares=1 compares_capped=1' "$H/logs/flaky-detect.log" \
  && ok || bad "B6 cap: compares $(cnt compare/) rows '$(pwrows)' log $(tail -n 1 "$H/logs/flaky-detect.log")"
# the capped pair is drained on the next tick
: > "$CALLS"; detect
[ "$(pwrows | wc -l)" = 2 ] && ok || bad "B6 the capped pair was dropped: '$(pwrows)'"
# B7: evidence (b) reads the spec file in any shape. An absolute runner path whose
# spec changed in range is not a flake; unchanged, it is; a testDir-relative
# path cannot be matched, so it counts as changed (fail closed).
b7() {
  local n="$1" f="$2" P S
  P=$(SHA "${n}0"); S=$(SHA "${n}1")
  run "${n}0" "$P" main push success 2026-11-27T08:00:00Z "$(rec "b${n}p" a "$f|b$n|passed|passed")"
  run "${n}1" "$S" main push failure 2026-11-27T09:00:00Z "$(rec "b${n}f" a "$f|b$n|failed|failed")"
  printf '%s' "$3" > "$FX/gh/compare.$P.$S.json"
}
reset; b7 27 /home/runner/work/project-3/project-3/e2e/b27.spec.ts '{"files":[{"filename":"e2e/b27.spec.ts"}]}'; detect
[ -z "$(pwrows)" ] && [ "$(cnt compare/)" = 1 ] && ok || bad "B7 absolute path, spec changed, counted: '$(pwrows)'"
reset; b7 28 /home/runner/work/project-3/project-3/e2e/b28.spec.ts '{"files":[{"filename":"src/x.ts"}]}'; detect
[ "$(pwrows | wc -l)" = 1 ] && ok || bad "B7 absolute path, spec unchanged, not counted: '$(pwrows)'"
reset; b7 29 b29.spec.ts '{"files":[{"filename":"src/x.ts"}]}'; detect
[ -z "$(pwrows)" ] && ok || bad "B7 testDir-relative path counted: '$(pwrows)'"
# B8: a green workflow_dispatch run on a sha is no pass evidence for a failed test.
reset; run 2801 "$(SHA 2801)" feat/b8 pull_request failure 2026-11-27T09:00:00Z "$(rec b8f a 'e2e/b8.spec.ts|b8|failed|failed')"
run 2802 "$(SHA 2801)" feat/b8 workflow_dispatch success 2026-11-27T10:00:00Z "$(rec b8p a 'e2e/other.spec.ts|o|passed|passed')"
detect
[ -z "$(pwrows)" ] && ok || bad "B8 dispatch run used as a pass: '$(pwrows)'"

# dry run: reads, writes no row and no cache
reset; run 1501 "$(SHA 1501)" feat/dry pull_request success 2026-11-27T10:00:00Z "$(rec dry a 'e2e/dry.spec.ts|dry|flaky|')"
detect --dry-run
[ -z "$(pwrows)" ] && [ ! -e "$H/state/flaky-e2e/project-3.seen" ] && grep -q 'flake_shas=1 .* dry=1' "$H/logs/flaky-detect.log" \
  && ok || bad "DRY detect wrote: rows '$(pwrows)' log $(cat "$H/logs/flaky-detect.log")"
# a project not in flaky_e2e.projects makes no GitHub call
reset; del_row flaky_e2e.projects; set_row flaky_e2e.projects demo-os
run 1601 "$(SHA 1601)" feat/x pull_request success 2026-11-27T10:00:00Z "$(rec np a 'e2e/np.spec.ts|np|flaky|')"
detect
[ "$(cnt 'workflows/e2e.yml/runs')" = 0 ] && [ -z "$(pwrows)" ] && ok || bad "an unlisted project was read: $(grep GH "$CALLS")"

# ═════ quarantine (bin/flaky-tier.sh step 8) ═══════════════════════════════
# Q1 + F1 + S1 + RT4: three shas => one ticket FIRST, then the row, then the variable.
reset; three e2e/q1.spec.ts q1 a1
tier; RC=$?
[ "$RC" = 0 ] && ok || bad "Q1 lane rc=$RC: $(cat "$T/out")"
[ "$(posts)" = 1 ] && ok || bad "Q1 ticket POSTs=$(posts): $(grep CURL "$CALLS")"
K1H=$(h16 'e2e/q1.spec.ts > q1')
grep -q "^CURL POST /boards/b1/tickets idem=flake-$K1H-g1 origin=harness_triage$" "$CALLS" && ok || bad "F1 headers: $(grep 'CURL POST' "$CALLS")"
[ "$(qactive)" = "pw:e2e/q1.spec.ts > q1" ] && ok || bad "Q1 active rows: '$(qactive)'"
jq -e '.[] | select(.test == "pw:e2e/q1.spec.ts > q1") | .actor == "flaky-e2e" and .owner == "qa-owner" and (.reason | contains("3 flaky shas since 2026-11-26; file e2e/q1.spec.ts; ticket board:t1 FX-1"))' "$FX/q.json" >/dev/null \
  && ok || bad "Q1 row: $(cat "$FX/q.json")"
LP=$(grep -n '^CURL POST /boards/b1/tickets' "$CALLS" | cut -d: -f1); LU=$(grep -n '^JOBS PUT /api/metrics/flakes/quarantine' "$CALLS" | head -n 1 | cut -d: -f1)
[ -n "$LP" ] && [ -n "$LU" ] && [ "$LP" -lt "$LU" ] && ok || bad "Q1 ticket line $LP not before row line $LU"
[ "$(var)" = '["e2e/q1.spec.ts > q1"]' ] && jq -e 'type == "array"' <<<"$(var)" >/dev/null && ok || bad "RT4 variable='$(var)'"
[ "$(cnt "^GH POST repos/$SLUG/actions/variables tok=admin")" = 1 ] && ok || bad "Q1 variable POST with the admin token: $(grep variables "$CALLS")"
grep -q 'candidates=1 quarantined=1 filed=1 protected=0 held=0 released=0 projection=updated$' <<<"$(tickline)" && ok || bad "S1 tick line: $(tickline)"
jq -e '.tickets[0].title | contains("[flake-'"$K1H"'-g1]")' "$FX/board.json" >/dev/null && ok || bad "Q1 title: $(jq -c '.tickets' "$FX/board.json")"
# Q7: the second tick files no second ticket and writes nothing
: > "$CALLS"; tier
[ "$(posts)" = 0 ] && [ "$(cnt '^JOBS PUT')" = 0 ] && [ "$(cnt '^GH PATCH\|^GH POST')" = 0 ] && ok || bad "Q7 tick 2 wrote: $(grep -E 'POST|PATCH|PUT' "$CALLS")"
grep -q 'candidates=0 quarantined=0 filed=0 .* projection=same$' <<<"$(tickline)" && ok || bad "Q7 tick line: $(tickline)"

# Q1o (BH-11760): no owner row (or an unreadable one) => no ticket, no row,
# one warn; release and projection still run.
for why in none fail; do
  reset; three e2e/q1.spec.ts q1 a1
  if [ "$why" = none ]; then del_row ci.quarantine.owner.flaky-e2e; else touch "$FX/fail.settings.ci.quarantine.owner.flaky-e2e"; fi
  tier; RC=$?
  [ "$RC" = 0 ] && ok || bad "Q1o $why lane rc=$RC: $(cat "$T/out")"
  [ "$(posts)" = 0 ] && [ "$(cnt '^JOBS PUT')" = 0 ] && ok || bad "Q1o $why wrote: $(grep -E 'POST|PUT' "$CALLS")"
  [ "$(cnt '^ALERT.*--id flaky-e2e-owner-missing --severity warn')" = 1 ] && ok || bad "Q1o $why owner alerts: $(grep ALERT "$CALLS")"
  grep -q 'candidates=1 quarantined=0 filed=0 protected=0 held=1 released=0 projection=' <<<"$(tickline)" && ok || bad "Q1o $why tick line: $(tickline)"
done

# Q2 two shas; Q3 already active => nothing.
reset; fl 2026-11-26 e2e/q2.spec.ts q2 b1; fl 2026-11-27 e2e/q2.spec.ts q2 b2
three e2e/q3.spec.ts q3 c; qrow 'pw:e2e/q3.spec.ts > q3' 1 console "2026-11-29 08:00:00" "by hand"
tier
[ "$(posts)" = 0 ] && [ "$(cnt '^JOBS PUT')" = 0 ] && ok || bad "Q2/Q3 wrote: $(grep -E 'POST|PUT' "$CALLS")"
[ "$(var)" = '["e2e/q3.spec.ts > q3"]' ] && ok || bad "Q3 console row not projected: '$(var)'"

# Q4: protected paths never; near misses are quarantined.
reset
for f in e2e/roles/admin.spec.ts e2e/tier1-critical/sign-in.spec.ts e2e/api/access-control.spec.ts e2e/api/payments-api.spec.ts \
         e2e/rolesx/a.spec.ts e2e/tier1/a.spec.ts; do three "$f" t "q4$(h16 "$f" | cut -c1-6)"; done
tier
[ "$(qactive | tr '\n' '|')" = 'pw:e2e/rolesx/a.spec.ts > t|pw:e2e/tier1/a.spec.ts > t|' ] && ok || bad "Q4 active: '$(qactive | tr '\n' '|')'"
[ "$(posts)" = 2 ] && ok || bad "Q4 tickets=$(posts)"
[ "$(grep -c '^  protected: ' "$T/out")" = 4 ] && grep -q 'protected=4' <<<"$(tickline)" && ok || bad "Q4 protected lines: $(grep protected "$T/out")"

# Q4b: the record's path shape is not known. A protected spec in any shape stays
# protected; a path with no reading under the spec root is protected (fail
# closed); an absolute or ./ path of an ordinary spec is still quarantined.
reset
for f in roles/admin.spec.ts /home/runner/work/project-3/project-3/e2e/roles/admin.spec.ts ./e2e/roles/admin.spec.ts \
         tier1-critical/checkout.spec.ts api/payment-api.spec.ts /w/e2e/x/e2e/tier1-critical/n.spec.ts \
         /home/runner/work/project-3/project-3/e2e/plain/a.spec.ts ./e2e/plain/b.spec.ts; do three "$f" t "q4b$(h16 "$f" | cut -c1-6)"; done
tier
[ "$(qactive | tr '\n' '|')" = 'pw:./e2e/plain/b.spec.ts > t|pw:/home/runner/work/project-3/project-3/e2e/plain/a.spec.ts > t|' ] \
  && ok || bad "Q4b active: '$(qactive | tr '\n' '|')'"
grep -q 'protected=6' <<<"$(tickline)" && [ "$(var)" = '["./e2e/plain/b.spec.ts > t","/home/runner/work/project-3/project-3/e2e/plain/a.spec.ts > t"]' ] \
  && ok || bad "Q4b tick $(tickline) var '$(var)'"
# Q4c: no spec_root row protects every test.
reset; del_row flaky_e2e.project-3.spec_root; three e2e/q4c.spec.ts t q4c
tier
[ -z "$(qactive)" ] && [ "$(posts)" = 0 ] && grep -q 'protected=1' <<<"$(tickline)" && ok || bad "Q4c no spec_root: active '$(qactive)' $(tickline)"

# Q5: an inactive row's day is a cut.
reset; qrow 'pw:e2e/q5.spec.ts > q5' 0 flaky-e2e "2026-11-25 08:00:00" "released: ticket FX-9 closed"
fl 2026-11-24 e2e/q5.spec.ts q5 d1; fl 2026-11-25 e2e/q5.spec.ts q5 d2; fl 2026-11-26 e2e/q5.spec.ts q5 d3
tier
[ "$(posts)" = 0 ] && [ -z "$(qactive)" ] && ok || bad "Q5 old shas re-quarantined: $(qactive)"

# Q6: five active, a sixth candidate is held (no ticket, no row).
reset
for i in 1 2 3 4 5; do qrow "pw:e2e/a$i.spec.ts > a$i" 1 console "2026-11-29 08:00:00" "by hand"; done
three e2e/q6.spec.ts q6 e
tier
[ "$(posts)" = 0 ] && [ "$(qactive | wc -l)" = 5 ] && ! grep -q q6 <<<"$(qactive)" && ok || bad "Q6 sixth quarantined: $(qactive | tr '\n' ' ') posts $(posts)"
grep -q 'held: pw:e2e/q6.spec.ts > q6 (cap E2E_QUARANTINE_MAX=5 reached)' "$T/out" && grep -q 'held=1' <<<"$(tickline)" && ok || bad "Q6 held line: $(cat "$T/out")"
[ "$(jq length <<<"$(var)")" = 5 ] && ok || bad "Q6 variable has more than 5: '$(var)'"

# Q8: the kill switch. No ticket, no row, the variable is [] even with an active row.
reset; three e2e/q8.spec.ts q8 f; qrow 'pw:e2e/q8b.spec.ts > q8b' 1 console "2026-11-29 08:00:00" "by hand"
tier E2E_QUARANTINE_MAX=0
[ "$(posts)" = 0 ] && [ "$(cnt '^JOBS PUT')" = 0 ] && [ "$(var)" = '[]' ] && ok || bad "Q8 kill switch: posts $(posts) var '$(var)'"
grep -q 'held: pw:e2e/q8.spec.ts > q8 (kill switch E2E_QUARANTINE_MAX=0)' "$T/out" && ok || bad "Q8 no kill-switch line"

# Q9: an empty protected row protects everything; an unreadable one too, and the variable is not written.
reset; three e2e/q9.spec.ts q9 g; del_row flaky_e2e.project-3.protected; set_row flaky_e2e.project-3.protected ""
tier
[ "$(posts)" = 0 ] && [ -z "$(qactive)" ] && [ "$(var)" = '[]' ] && ok || bad "Q9 empty row: posts $(posts) var '$(var)'"
reset; three e2e/q9.spec.ts q9 g; touch "$FX/fail.settings.flaky_e2e.project-3.protected"
tier
[ "$(posts)" = 0 ] && [ -z "$(qactive)" ] && [ -z "$(var)" ] && [ "$(cnt '^ALERT --id flaky-e2e-projection:example-org/project-3 --severity warn')" = 1 ] \
  && ok || bad "Q9 unreadable row: posts $(posts) var '$(var)' alerts $(grep ALERT "$CALLS")"

# F1b: a test with one past activation files -g2.
reset; three e2e/f1.spec.ts f1 h
echo '[{"repo":"example-org/project-3","test":"pw:e2e/f1.spec.ts > f1","before_active":null,"after_active":1},{"repo":"example-org/project-3","test":"pw:e2e/f1.spec.ts > f1","before_active":1,"after_active":0}]' > "$FX/changes.json"
qrow 'pw:e2e/f1.spec.ts > f1' 0 flaky-e2e "2026-11-20 08:00:00" "released: ticket FX-3 closed"
tier
grep -q "^CURL POST /boards/b1/tickets idem=flake-$(h16 'e2e/f1.spec.ts > f1')-g2 origin=harness_triage$" "$CALLS" && ok || bad "F1b generation 2: $(grep 'CURL POST' "$CALLS")"

# F2: an ordinary tracker_create keeps its content key and sends no X-Origin.
reset
printf 'A plain ticket\n' > "$T/tt"; printf 'Body.\n' > "$T/tb"
( . "$H/bin/lib/tracker.sh"; tracker_context project-3 fixture && tracker_create "$T/tt" "$T/tb" ) > "$T/f2" 2>&1
grep -qE '^CURL POST /boards/b1/tickets idem=create-[0-9a-f]{64} origin=-$' "$CALLS" && ok || bad "F2 plain create: $(grep 'CURL POST' "$CALLS") out $(cat "$T/f2")"

# ═════ release ═════════════════════════════════════════════════════════════
# rel_case <status> [read-fail] [actor] — one active flaky-e2e row with ticket t7.
rel_case() {
  reset; ticket t7 FX-7 'Flaky E2E test quarantined: e2e/r.spec.ts > r [flake-x-g1]' "$1"
  qrow 'pw:e2e/r.spec.ts > r' 1 "${3:-flaky-e2e}" "2026-11-29 08:00:00" "auto (flaky-e2e): 3 flaky shas since 2026-11-26; file e2e/r.spec.ts; ticket board:t7 FX-7"
  printf '%s' '["e2e/r.spec.ts > r"]' > "$FX/gh/var.example-org_project-3.E2E_QUARANTINE"
  [ "${2:-}" = read-fail ] && touch "$FX/board.read.fail"
  tier
}
rel_case "done"
[ -z "$(qactive)" ] && [ "$(var)" = '[]' ] && grep -q 'released=1' <<<"$(tickline)" && ok || bad "R1 closed ticket: active '$(qactive)' var '$(var)' $(tickline)"
jq -e '.[] | select(.test == "pw:e2e/r.spec.ts > r") | .reason == "released: ticket FX-7 closed"' "$FX/q.json" >/dev/null && ok || bad "R1 reason: $(cat "$FX/q.json")"
rel_case review
[ "$(qactive)" = 'pw:e2e/r.spec.ts > r' ] && [ "$(var)" = '["e2e/r.spec.ts > r"]' ] && ok || bad "R2 review released: '$(qactive)'"
rel_case "done" read-fail
[ "$(qactive)" = 'pw:e2e/r.spec.ts > r' ] && grep -q 'keep pw:e2e/r.spec.ts > r: ticket FX-7 unreadable' "$T/out" && ok || bad "R3 read failure released"
rel_case closed "" console
[ "$(qactive)" = 'pw:e2e/r.spec.ts > r' ] && ok || bad "R4 a console row was released"

# ═════ exit paths ══════════════════════════════════════════════════════════
# X1: rows unreadable => 0 writes for project-3, one warn alert.
reset; three e2e/x1.spec.ts x1 i; touch "$FX/fail.rows.example-org_project-3"
tier
[ "$(posts)" = 0 ] && [ "$(cnt '^JOBS PUT')" = 0 ] && [ "$(cnt "actions/variables/E2E_QUARANTINE")" = 0 ] && ok || bad "X1 wrote: $(grep -E 'POST|PUT|E2E_Q' "$CALLS")"
[ "$(cnt '^ALERT --id flaky-e2e-rows-unreadable:example-org/project-3 --severity warn')" = 1 ] && ok || bad "X1 alerts: $(grep ALERT "$CALLS")"
# X2: evidence unreadable => no ticket, release and projection still run.
reset; touch "$FX/fail.flakes"; qrow 'pw:e2e/x2.spec.ts > x2' 1 console "2026-11-29 08:00:00" "by hand"
tier
[ "$(posts)" = 0 ] && [ "$(var)" = '["e2e/x2.spec.ts > x2"]' ] && ok || bad "X2 projection did not run: '$(var)'"
# X3: the create fails => no row.
reset; three e2e/x3.spec.ts x3 j; touch "$FX/board.create.fail"
tier
[ "$(cnt '^JOBS PUT /api/metrics/flakes/quarantine')" = 0 ] && grep -q 'no quarantine without its ticket' "$T/out" && ok || bad "X3 row without a ticket: $(grep PUT "$CALLS")"
grep -q 'quarantined=0 filed=0' <<<"$(tickline)" && ok || bad "X3 tick line: $(tickline)"
# X4: the row write fails after the create => next tick reuses the SAME ticket and key.
reset; three e2e/x4.spec.ts x4 k; touch "$FX/fail.qput"
tier
[ "$(posts)" = 1 ] && [ -z "$(qactive)" ] && grep -q 'quarantined=0 filed=1' <<<"$(tickline)" && ok || bad "X4 tick 1: posts $(posts) $(tickline)"
rm -f "$FX/fail.qput"; : > "$CALLS"; tier
[ "$(posts)" = 0 ] && [ "$(jq '.tickets | length' "$FX/board.json")" = 1 ] && [ "$(qactive)" = 'pw:e2e/x4.spec.ts > x4' ] \
  && ok || bad "X4 replay: posts $(posts) tickets $(jq -c '.tickets' "$FX/board.json")"
grep -q 'ticket FX-1 (reused, flake-' "$T/out" && grep -q 'quarantined=1 filed=0' <<<"$(tickline)" && ok || bad "X4 reuse line: $(cat "$T/out")"
# X5: 404 => POST (above); differs => PATCH; same => no write.
reset; qrow 'pw:e2e/x5.spec.ts > x5' 1 console "2026-11-29 08:00:00" "by hand"; printf '[]' > "$FX/gh/var.example-org_project-3.E2E_QUARANTINE"
tier
[ "$(cnt "^GH PATCH repos/$SLUG/actions/variables/E2E_QUARANTINE tok=admin")" = 1 ] && [ "$(var)" = '["e2e/x5.spec.ts > x5"]' ] && ok || bad "X5 PATCH: $(grep variables "$CALLS")"
: > "$CALLS"; tier
[ "$(cnt "^GH \(PATCH\|POST\) repos/$SLUG/actions/variables")" = 0 ] && grep -q 'projection=same$' <<<"$(tickline)" && ok || bad "X5 same value rewritten"
# X6: the worst tick raises at most 3 alerts.
reset; touch "$FX/gh/var.fail"; set_row flaky_e2e.project-3.prodqa_workflow .github/workflows/e2e-prod.yml
python3 -I "$FIX/mk.py" run "$FX" e2e-prod.yml 9001 "$(SHA 9001)" main push failure 2026-11-30T10:00:00Z \
  "$(rec x6 a 'e2e/p1.spec.ts|a|failed|failed' 'e2e/p2.spec.ts|a|failed|failed' 'e2e/p3.spec.ts|a|failed|failed' 'e2e/p4.spec.ts|a|failed|failed' 'e2e/p5.spec.ts|a|failed|failed' 'e2e/p6.spec.ts|a|failed|failed')"
tier
N=$(grep '^ALERT --id flaky-e2e' "$CALLS" | grep -vc -- '--resolve' || true)
[ "$N" -le 3 ] && [ "$N" -ge 1 ] && ok || bad "X6 alerts=$N: $(grep ALERT "$CALLS")"

# ═════ Production QA ═══════════════════════════════════════════════════════
qa_reset() {
  reset; set_row flaky_e2e.project-3.prodqa_workflow .github/workflows/e2e-prod.yml
  python3 -I "$FIX/mk.py" run "$FX" e2e-prod.yml "$1" "$(SHA "$1")" main push failure "$2" \
    "$(rec "qa$1" a 'e2e/pages/home.spec.ts|loads|failed|failed' 'e2e/pages/billing.spec.ts|loads|failed|failed' 'e2e/pages/ok.spec.ts|loads|passed|passed' 'e2e/pages/flaky.spec.ts|loads|flaky|')"
}
qa_reset 9101 2026-11-30T10:00:00Z; tier
HA=$(h16 e2e/pages/home.spec.ts); HB=$(h16 e2e/pages/billing.spec.ts)
[ "$(posts)" = 2 ] && grep -q "idem=prodqa-$HA-g1 origin=harness_triage" "$CALLS" && grep -q "idem=prodqa-$HB-g1 origin=harness_triage" "$CALLS" \
  && ok || bad "P1 tickets: $(grep 'CURL POST' "$CALLS")"
jq -e --arg k "e2e_prodqa|$SLUG $HA" '.[$k].detail | fromjson | .g == 1 and .page == "e2e/pages/home.spec.ts"' "$FX/ledger.json" >/dev/null && ok || bad "P1 ledger: $(cat "$FX/ledger.json" 2>/dev/null)"
: > "$CALLS"; tier
[ "$(posts)" = 0 ] && ok || bad "P2 second tick filed: $(grep 'CURL POST' "$CALLS")"
TA=$(jq -r --arg k "e2e_prodqa|$SLUG $HA" '.[$k].detail | fromjson | .id' "$FX/ledger.json"); tstatus "$TA" "done"
: > "$CALLS"; tier
[ "$(posts)" = 1 ] && grep -q "idem=prodqa-$HA-g2 " "$CALLS" && ok || bad "P3 closed then red: $(grep 'CURL POST' "$CALLS")"
reset; set_row flaky_e2e.project-3.prodqa_workflow .github/workflows/e2e-prod.yml
python3 -I "$FIX/mk.py" run "$FX" e2e-prod.yml 9201 "$(SHA 9201)" main push failure 2026-11-30T10:00:00Z \
  "$(rec p4 a 'e2e/q/1.spec.ts|a|failed|' 'e2e/q/2.spec.ts|a|failed|' 'e2e/q/3.spec.ts|a|failed|' 'e2e/q/4.spec.ts|a|failed|' 'e2e/q/5.spec.ts|a|failed|' 'e2e/q/6.spec.ts|a|failed|')"
tier
[ "$(posts)" = 0 ] && [ "$(cnt '^ALERT --id flaky-e2e-prodqa-mass:example-org/project-3 --severity warn')" = 1 ] && ok || bad "P4 mass: posts $(posts) $(grep ALERT "$CALLS")"
# a green newest QA run files nothing
reset; set_row flaky_e2e.project-3.prodqa_workflow .github/workflows/e2e-prod.yml
python3 -I "$FIX/mk.py" run "$FX" e2e-prod.yml 9301 "$(SHA 9301)" main push success 2026-11-30T10:00:00Z "$(rec p5 a 'e2e/q/1.spec.ts|a|passed|')"
tier
[ "$(posts)" = 0 ] && ok || bad "P green run filed"

# ═════ round trips ═════════════════════════════════════════════════════════
# RT1 + E1: the reader's rows reach the tier: 3 flaky shas => quarantined.
reset
for i in 1 2 3; do run "170$i" "$(SHA "170$i")" "feat/rt$i" pull_request success "2026-11-2$((i + 4))T10:00:00Z" \
  "$(rec "rt$i" a 'e2e/rt.spec.ts|rt|passed|failed,passed')"; done
detect; tier
[ "$(qactive)" = 'pw:e2e/rt.spec.ts > rt' ] && [ "$(var)" = '["e2e/rt.spec.ts > rt"]' ] && [ "$(posts)" = 1 ] && ok || bad "RT1 detect -> tier: active '$(qactive)' var '$(var)' out $(cat "$T/out")"
# RT2: the pipeline-health flake rate ignores playwright: rows.
awk '/^# >>> flake rate/{f=1;next} /^# <<< flake rate/{exit} f' "$DIR/bin/pipeline-health.sh" > "$T/blk.sh"
prate() {
  mkdir -p "$T/ph/logs" "$T/ph/state"; : > "$T/ph/logs/pipeline-health.log"
  env H="$T/ph" LEDGER="$1" FLAKERATE_EVERY=0 bash -c 'set -uo pipefail; NOW=1796126400; STAMP() { echo TS; }
    metric_flakes_list() { cat "$LEDGER"; }; . "$0"' "$T/blk.sh" 2>/dev/null
  cat "$T/ph/logs/pipeline-health.log"
}
printf '2026-11-30\to/r\tci.yml\tjob:a\th1\tflake\n2026-11-30\to/r\tci.yml\tjob:a\th2\tred\n' > "$T/l1"
{ cat "$T/l1"; printf '2026-11-30\to/r\tplaywright:e2e/a.spec.ts\tpw:e2e/a.spec.ts > a\th3\tflake\n'; } > "$T/l2"
[ "$(prate "$T/l1")" = "$(prate "$T/l2")" ] && prate "$T/l1" | grep -q 'o/r 1/2' && ok || bad "RT2 rate moved: '$(prate "$T/l1")' vs '$(prate "$T/l2")'"
# RT3: flaky_known_set never lists a pw: id.
KS=$( . "$DIR/bin/lib/flaky.sh"
  metric_flakes_list() { for h in 1 2 3; do printf '2026-11-30\to/r\tplaywright:e2e/k.spec.ts\tpw:e2e/k.spec.ts > k\tk%s\tflake\n2026-11-30\to/r\tci.yml\ttests/k-test.sh\tk%s\tflake\n' "$h" "$h"; done; }
  flaky_known_set o/r 2026-11-01 3 )
[ "$KS" = tests/k-test.sh ] && ok || bad "RT3 known set: '$KS'"

# ═════ config ══════════════════════════════════════════════════════════════
# K1: each knob fragment's default is the lib's code fallback; the seed turns project-3 on.
for kv in flaky-tier:E2E_FLAKE_SHAS flaky-tier:E2E_QUARANTINE_MAX flaky-tier:E2E_FLAKE_WINDOW_DAYS flaky-tier:E2E_PRODQA_MAX_NEW \
          flaky-detect:E2E_FLAKE_MAX_RUNS flaky-detect:E2E_FLAKE_MAX_COMPARES; do
  k=${kv#*:}; f="$DIR/catalog/lanes.d/${kv%%:*}.knobs.d/$k.json"
  d=$(jq -r '.default' "$f" 2>/dev/null); r=$(jq -r '.read_in' "$f" 2>/dev/null)
  fb=$(grep -oE "\\\$\\{$k:-[0-9]+\\}" "$LIB" | head -n 1 | sed -E 's/.*:-([0-9]+)\}/\1/')
  [ -n "$d" ] && [ "$d" = "$fb" ] && [ "$r" = bin/lib/flaky-e2e.sh ] && ok || bad "K1 $k: fragment default '$d' read_in '$r', lib fallback '$fb'"
done
SEED=$(ls "$DIR"/worker/jobs/schema.d/*-bh-10652-*.sql 2>/dev/null | head -n 1)
grep -q "('flaky_e2e.projects','project-3'," "$SEED" 2>/dev/null && grep -q "('flaky_e2e.project-3.variable','E2E_QUARANTINE'," "$SEED" \
  && grep -q "('flaky_e2e.project-3.spec_root','e2e/'," "$SEED" \
  && ok || bad "K1 seed rows missing in '$SEED'"
# K2: a second project is rows only.
reset; del_row flaky_e2e.projects; set_row flaky_e2e.projects "project-3 demo-os"
for n in workflow:.github/workflows/e2e.yml artifact_prefix:e2e-result-shard- record_file:record.json main_branch:main variable:E2E_QUARANTINE protected:e2e/roles/** spec_root:e2e/; do
  set_row "flaky_e2e.demo-os.${n%%:*}" "${n#*:}"; done
jq -nc '[1,2,3] | map({day: "2026-11-2\(. + 5)", repo: "example-org/demo-os", workflow: "playwright:e2e/k2.spec.ts", test: "pw:e2e/k2.spec.ts > k2", head: "dd\(.)", kind: "flake"})' > "$FX/flakes.json"
tier
jq -e '.[] | select(.repo == "example-org/demo-os" and .test == "pw:e2e/k2.spec.ts > k2" and .active == 1)' "$FX/q.json" >/dev/null \
  && [ "$(cat "$FX/gh/var.example-org_demo-os.E2E_QUARANTINE" 2>/dev/null)" = '["e2e/k2.spec.ts > k2"]' ] && ok || bad "K2 demo-os: $(cat "$FX/q.json" 2>/dev/null) $(cat "$T/out")"

# ═════ dry run, the switch, vendor budget ═════════════════════════════════
reset; three e2e/dr.spec.ts dr m; qrow 'pw:e2e/x.spec.ts > x' 1 console "2026-11-29 08:00:00" "by hand"
env FLAKY_TIER_NOW="$FAKE_NOW" bash "$H/bin/flaky-tier.sh" cromford --dry-run > "$T/out" 2>&1
W=$(grep -cE '^CURL POST|^JOBS PUT|^GH (POST|PATCH)|^ALERT' "$CALLS"); [ "$W" = 0 ] && ok || bad "DRY tier wrote $W: $(grep -E 'POST|PUT|PATCH|ALERT' "$CALLS")"
grep -q 'would: ticket flake-' "$T/out" && grep -q '\[dry-run\]$' <<<"$(tickline)" && ok || bad "DRY tier lines: $(cat "$T/out")"
# the lib missing: the lanes go on and say so once
reset; mv "$H/bin/lib/flaky-e2e.sh" "$T/lib.away"; tier; detect
grep -q 'flaky-e2e: bin/lib/flaky-e2e.sh missing' "$H/logs/flaky-tier.log" && grep -q 'flaky-e2e.sh missing' "$H/logs/flaky-detect.log" \
  && ok || bad "lib missing not said"
mv "$T/lib.away" "$H/bin/lib/flaky-e2e.sh"
# Z1: no call left the fakes. Every curl went to the board fixture, gh is the fake.
[ "$(cd "$T" && command -v gh)" = "$SB/gh" ] && [ "$(command -v curl)" = "$SB/curl" ] && ok || bad "Z1 gh/curl are not the fakes"
ALLC=$(cat "$T/all-calls.log" "$CALLS" 2>/dev/null)
grep -q '^CURL-OTHER' <<<"$ALLC" && bad "Z1 a curl left the board fixture: $(grep CURL-OTHER <<<"$ALLC")" || ok
LEAK=$(grep -rl -- "$ADMIN" "$H/logs" "$T/out" 2>/dev/null)
[ -z "$LEAK" ] && ok || bad "Z1 the admin token is in $LEAK"

echo "flaky-e2e-ledger: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
