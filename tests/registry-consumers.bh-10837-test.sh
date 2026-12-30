#!/bin/bash
# tests/registry-consumers.bh-10837-test.sh — BH-10837 (slice C1 of BH-10668):
# bin/triage-gate.sh and bin/untriaged-sweep.sh take their in-app boards from
# the registry (`# @project-field` lines read with bin/fleet-conf.sh), not from
# a list of project names in the script.
#
#   G1  triage-gate: a fixture project with board_base_env, board_token_env
#       and self_actor fetches its board with the registry's names and the
#       board_prefix column, never with a decoy *_INTERNAL_API_TOKEN.
#   G2  triage-gate: the committed fleet.conf seed resolves a live board.
#   G3  triage-gate: board_token_env set and no self_actor: one stderr line
#       names the project, the field and the command; the generic arm runs.
#   G4  triage-gate: registry fields set, no env file: the answer stays RUN
#       (fail OPEN, as the old named arms), no bearer call.
#   G5  triage-gate: a field that is not a variable name (lower case, a
#       value) is named on stderr and never expanded.
#   G6  triage-gate: a GitHub-Issues project, a project with no
#       board_token_env and field lines for a project with no row take the
#       generic arm.
#   G7  triage-gate: a project the registry does not LIST (a catch-all stub
#       fleet-conf.sh that answers every field read but lists nothing) keeps
#       the generic arm with no stderr line and no ALERTS line (attempt 2's
#       regression: membership is --projects-with-field, not a field read).
#   S1  untriaged-sweep: exactly the 2 of 3 projects with board_token_env.
#   S2  untriaged-sweep: a swept ticket still writes its ALERTS line, beat and
#       state line through the loop.
#   S3  untriaged-sweep: a bad field is one ALERTS line per project and field,
#       ever; the other projects are still swept.
#   S4  untriaged-sweep: a retired (commented) row with field lines is not swept.
#   S5  untriaged-sweep: no fleet-conf.sh: one ALERTS line, 0 curl calls, rc 0;
#       under a stopped lane switch, no ALERTS line.
#   S6  untriaged-sweep: an empty list: one log line, 0 curl calls, rc 0.
#   L1  neither file names a registry project in code.
#
# Drives the REAL scripts in a scratch harness with their closures (D2, D46),
# a fake curl on PATH that logs argv. 0 network calls, nothing outside $T.
# Mutation notes (D1): put the old four named arms back and G1, G3, G5 go red;
# make the registry arm refuse an empty value and G4 goes red; enter the
# registry arm on a single board_token_env read and G7 goes red; drop the
# `grep -q "^$P:field:` dedup in the sweep and S3 goes red; put a fixed list
# back in the sweep and S1, S4 and L1 go red.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/registry-consumers.bh-10837-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$(dirname "$0")/lib/rendered.sh" || exit 1
. "$DIR/tests/lib/model-route-stub.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null 2>&1 || { echo "FAIL: jq is required"; exit 1; }
mkdir -p "$T/fakebin" "$T/tmp"
export TMPDIR="$T/tmp"
unset JOBS_URL JOBS_BOX HARNESS_SECRET REGISTRY_SOURCE

# The fake curl logs its whole argv (the bearer included) and answers by URL.
# The aa board holds one client-filed ticket that is untriaged for >1h.
cat > "$T/fakebin/curl" <<EOF
#!/bin/bash
# TEST-CHANGE: BH-11972, a header sent on a file descriptor (-H @file) is logged
# as its text, so the checks below still see which token went with which URL.
LOG=""
for a in "\$@"; do case "\$a" in @*) a=\$(cat "\${a#@}") ;; esac; LOG="\$LOG\${LOG:+ }\$a"; done
printf '%s\n' "\$LOG" >> "$T/curl.log"
URL="\${!#}"
case "\$URL" in
  */boards)                 printf '{"boards":[{"id":"b1"}]}\n' ;;
  https://aa.invalid/*/boards/*/tickets)
    printf '%s\n' '{"tickets":[{"id":"t-aa1","number":41,"title":"fixture ticket aa","status":"todo","triageVerdict":null,"createdAt":"2026-08-01T00:00:00Z","reporter":{"userId":"u-fixture"}}]}' ;;
  */boards/*/tickets)       printf '{"tickets":[]}\n' ;;
  *)                        printf '{}\n' ;;
esac
exit 0
EOF
chmod +x "$T/fakebin/curl"
printf '#!/bin/sh\nexit 1\n' > "$T/fakebin/gh"; chmod +x "$T/fakebin/gh"

# ════════════════════════════════════════════════════════════════════════════
# G — the real triage gate
# ════════════════════════════════════════════════════════════════════════════
G="$T/g"
mkdir -p "$G/bin" "$G/env" "$G/state" "$G/logs" "$G/flags" "$G/prompts"
scratch_install_closure bin/triage-gate.sh "$G" >/dev/null || bad "setup: cannot install the gate closure"
cp "$DIR/bin/fleet-conf.sh" "$G/bin/" && chmod +x "$G/bin/"*.sh
model_routes_fixture "$G" >/dev/null || bad "setup: model routes"
: > "$G/env/global.env"

ZZROW='fixture-proj-zz org/zz https://zz.invalid /api/zz-board 1 box-1'
# conf <line>... — the gate's fleet.conf
conf() { printf '%s\n' '# <project> <repo> <prod> <board-api-prefix> <offset> [box] [ip]' "$@" > "$G/fleet.conf"; }
zzenv() { printf 'ZZ_FIXTURE_BASE=https://zz.invalid\nZZ_FIXTURE_TOKEN=tok-fixture-zz\nZZ2_INTERNAL_API_TOKEN=tok-fixture-decoy\n' > "$G/env/fixture-proj-zz.env"; }
greset() { : > "$T/curl.log"; : > "$G/logs/ALERTS.log"; scratch_rm "$G/flags"; rm -f "$G/state/"*.gate* "$G/state/"*fingerprint* 2>/dev/null; }
gate() { env HARNESS="$G" HARNESS_ENV_DIR="$G/env" FLEET_CONF="$G/fleet.conf" REGISTRY_SOURCE=file \
           PATH="$T/fakebin:$PATH" bash "$G/bin/triage-gate.sh" "$@" 2>"$T/gate.err"; }

# ── G1 ──────────────────────────────────────────────────────────────────────
conf "$ZZROW" \
  '# @project-field fixture-proj-zz board_base_env ZZ_FIXTURE_BASE' \
  '# @project-field fixture-proj-zz board_token_env ZZ_FIXTURE_TOKEN' \
  '# @project-field fixture-proj-zz self_actor Zz Fixture Harness'
zzenv
greset; gate fixture-proj-zz --seed >/dev/null
grep -q 'Bearer tok-fixture-zz .*https://zz.invalid/api/zz-board/boards$' "$T/curl.log" \
  && ok || bad "G1: fixture-proj-zz must fetch https://zz.invalid/api/zz-board/boards with tok-fixture-zz: '$(cat "$T/curl.log")' err: $(head -5 "$T/gate.err")"
grep -q 'tok-fixture-decoy' "$T/curl.log" && bad "G1: the decoy token reached curl: $(cat "$T/curl.log")" || ok
greset; OUT=$(gate fixture-proj-zz)
case "$OUT" in "SKIP token-unresolved"|*unknown-project*) bad "G1: plain mode must not refuse or be unknown, got '$OUT'" ;; *) ok ;; esac
grep -q 'registry' "$T/gate.err" && bad "G1: a valid registry must write no stderr line: $(cat "$T/gate.err")" || ok

# ── G2 ──────────────────────────────────────────────────────────────────────
cp "$DIR/fleet.conf" "$G/fleet.conf"
printf 'PROJECT_3_APP_BASE=https://o.invalid\nproject-3_INTERNAL_API_TOKEN=tok-fixture-o\n' > "$G/env/project-3.env"
greset; gate project-3 --seed >/dev/null
grep -q 'Bearer tok-fixture-o .*https://o.invalid/api/feature-board/boards$' "$T/curl.log" \
  && ok || bad "G2: the committed seed must resolve project-3: '$(cat "$T/curl.log")' err: $(head -5 "$T/gate.err")"

# ── G3 ──────────────────────────────────────────────────────────────────────
conf "$ZZROW" \
  '# @project-field fixture-proj-zz board_base_env ZZ_FIXTURE_BASE' \
  '# @project-field fixture-proj-zz board_token_env ZZ_FIXTURE_TOKEN'
greset; OUT=$(gate fixture-proj-zz)
grep 'fixture-proj-zz' "$T/gate.err" | grep 'self_actor' | grep -q 'bin/registry.sh set-project-field fixture-proj-zz self_actor' \
  && ok || bad "G3: stderr must name fixture-proj-zz, self_actor and the set command: '$(cat "$T/gate.err")'"
[ "$OUT" = "SKIP token-unresolved" ] && ok || bad "G3: the generic arm (decoy token, no *_APP_BASE) must answer 'SKIP token-unresolved', got '$OUT'"
grep -q 'Bearer' "$T/curl.log" && bad "G3: no board call on the generic refusal: $(cat "$T/curl.log")" || ok
[ "$(grep 'fixture-proj-zz' "$G/logs/ALERTS.log" | grep -c 'self_actor')" = 1 ] && ok \
  || bad "G3: want one ALERTS line naming fixture-proj-zz and self_actor: '$(cat "$G/logs/ALERTS.log")'"
gate fixture-proj-zz >/dev/null
[ "$(grep -c 'self_actor' "$G/logs/ALERTS.log")" = 1 ] && ok || bad "G3: a second run the same day must add no ALERTS line"

# ── G4 ──────────────────────────────────────────────────────────────────────
conf "$ZZROW" \
  '# @project-field fixture-proj-zz board_base_env ZZ_FIXTURE_BASE' \
  '# @project-field fixture-proj-zz board_token_env ZZ_FIXTURE_TOKEN' \
  '# @project-field fixture-proj-zz self_actor Zz Fixture Harness'
rm -f "$G/env/fixture-proj-zz.env"
greset; OUT=$(gate fixture-proj-zz)
case "$OUT" in RUN*) ok ;; *) bad "G4: no env file must stay fail-open RUN, got '$OUT' err: $(head -5 "$T/gate.err")" ;; esac
grep -q 'Bearer' "$T/curl.log" && bad "G4: no bearer call with no env file: $(cat "$T/curl.log")" || ok
zzenv

# ── G5 ──────────────────────────────────────────────────────────────────────
conf "$ZZROW" \
  '# @project-field fixture-proj-zz board_base_env ZZ_FIXTURE_BASE' \
  '# @project-field fixture-proj-zz board_token_env zz_lower' \
  '# @project-field fixture-proj-zz self_actor Zz Fixture Harness'
greset; gate fixture-proj-zz --seed >/dev/null
grep 'fixture-proj-zz' "$T/gate.err" | grep -q 'board_token_env' && ok || bad "G5: a lower-case name must be named on stderr: '$(cat "$T/gate.err")'"
grep -q 'invalid variable name' "$T/gate.err" && bad "G5: the bad name was expanded: $(cat "$T/gate.err")" || ok
conf "$ZZROW" \
  '# @project-field fixture-proj-zz board_base_env sk-fixture-abc' \
  '# @project-field fixture-proj-zz board_token_env ZZ_FIXTURE_TOKEN' \
  '# @project-field fixture-proj-zz self_actor Zz Fixture Harness'
greset; gate fixture-proj-zz --seed >/dev/null
grep 'fixture-proj-zz' "$T/gate.err" | grep -q 'board_base_env' && ok || bad "G5: a value-shaped base name must be named on stderr: '$(cat "$T/gate.err")'"
grep -q 'invalid variable name' "$T/gate.err" && bad "G5: the value-shaped name was expanded: $(cat "$T/gate.err")" || ok
grep -q 'sk-fixture-abc' "$T/curl.log" && bad "G5: the value reached curl: $(cat "$T/curl.log")" || ok
conf "$(printf '%s' "$ZZROW" | sed 's#/api/zz-board#-#')" \
  '# @project-field fixture-proj-zz board_base_env ZZ_FIXTURE_BASE' \
  '# @project-field fixture-proj-zz board_token_env ZZ_FIXTURE_TOKEN' \
  '# @project-field fixture-proj-zz self_actor Zz Fixture Harness'
greset; gate fixture-proj-zz --seed >/dev/null
grep 'fixture-proj-zz' "$T/gate.err" | grep -q 'board_prefix' && ok || bad "G5: a board_prefix that is not a path must be named on stderr: '$(cat "$T/gate.err")'"
grep -q 'Bearer tok-fixture-zz' "$T/curl.log" && bad "G5: a bad board_prefix must not fetch with the registry token: $(cat "$T/curl.log")" || ok

# ── G6 ──────────────────────────────────────────────────────────────────────
conf 'fixture-proj-gh org/gh - - 1 box-1' \
     'fixture-proj-pc org/pc https://pc.invalid /api/board 1 box-1' \
     '# @project-field fixture-proj-pc board_base_env ZZ_FIXTURE_BASE' \
     '# @project-field fixture-proj-pc self_actor Pc Fixture Harness' \
     '# @project-field fixture-proj-nr board_token_env ZZ_FIXTURE_TOKEN' \
     '# @project-field fixture-proj-nr board_base_env ZZ_FIXTURE_BASE' \
     '# @project-field fixture-proj-nr self_actor Nr Fixture Harness'
greset; OUT=$(gate fixture-proj-gh --seed)
grep -q '/boards' "$T/curl.log" && bad "G6: a GitHub-Issues project must not read a board: $(cat "$T/curl.log")" || ok
grep -q 'registry' "$T/gate.err" && bad "G6: a GitHub-Issues project must write no registry line: $(cat "$T/gate.err")" || ok
printf 'PC_APP_BASE=https://pc.invalid\nPC_INTERNAL_API_TOKEN=tok-fixture-pc\n' > "$G/env/fixture-proj-pc.env"
greset; gate fixture-proj-pc --seed >/dev/null
grep -q 'Bearer tok-fixture-pc .*https://pc.invalid/api/board/boards$' "$T/curl.log" \
  && ok || bad "G6: no board_token_env must take the generic arm (suffix names): '$(cat "$T/curl.log")' err: $(head -5 "$T/gate.err")"
cp "$G/env/fixture-proj-zz.env" "$G/env/fixture-proj-nr.env"
greset; OUT=$(gate fixture-proj-nr)
[ "$OUT" = "RUN unknown-project" ] && ok || bad "G6: field lines with no row must take the generic arm (RUN unknown-project), got '$OUT'"
grep -q 'Bearer' "$T/curl.log" && bad "G6: no row must make no board call: $(cat "$T/curl.log")" || ok

# ── G7 ──────────────────────────────────────────────────────────────────────
# The catch-all fleet-conf.sh stub of tests/client-court-gate-test.sh: every
# field read for x-os answers /api/board, the list call answers "". x-os is not
# a registry member, so it must take the generic arm exactly as on main.
X="$T/x"
mkdir -p "$X/bin/lib" "$X/env" "$X/state" "$X/logs" "$X/flags" "$X/prompts"
scratch_install_closure bin/triage-gate.sh "$X" >/dev/null || bad "setup: cannot install the G7 gate closure"
model_routes_fixture "$X" >/dev/null || bad "setup: G7 model routes"
: > "$X/env/global.env"
cat > "$X/bin/fleet-conf.sh" <<'EOC'
#!/bin/bash
case "${1:-}" in
  x-os)
    case "${2:-}" in
      prod) echo "https://board.example" ;;
      board_prefix|*) echo "/api/board" ;;
    esac ;;
  *) echo "" ;;
esac
EOC
printf 'XOS_API_BASE=https://xos.invalid\nXOS_INTERNAL_API_TOKEN=tok-fixture-x\n' > "$X/env/x-os.env"
cat > "$X/bin/curl" <<'EOC'
#!/bin/bash
OUT=""; FMT=""; URL=""
while [ $# -gt 0 ]; do
  case "$1" in -o) shift; OUT="${1:-}" ;; -w) shift; FMT="${1:-}" ;; -*) : ;; *) URL="$1" ;; esac
  shift || true
done
case "$URL" in
  */tickets/tk-ready) BODY='{"id":"tk-ready","key":"TK-217","status":"open","waitingOn":"team","triageVerdict":"ready","commentCount":1,"lastActivityAt":"2026-09-16T01:00:00Z","title":"ok","comments":[{"id":"c1","createdAt":"2026-09-16T01:00:00Z","author":{"userId":"client-1","name":"Client User"},"isInternal":false,"body":"yes please"}]}' ;;
  */boards) BODY='[{"id":"b1"}]' ;;
  *) BODY='[]' ;;
esac
if [ -n "$OUT" ]; then printf '%s' "$BODY" > "$OUT"; else printf '%s' "$BODY"; fi
printf '%s' "$FMT" | sed "s/%{http_code}/200/g"
EOC
chmod +x "$X/bin/"*.sh "$X/bin/curl"
: > "$X/logs/ALERTS.log"
OUT=$(env HARNESS="$X" HARNESS_ENV_DIR="$X/env" PATH="$X/bin:$T/fakebin:$PATH" \
        bash "$X/bin/triage-gate.sh" x-os --buildable tk-ready 2>"$T/g7.err")
[ "$OUT" = "OK" ] && ok || bad "G7: a non-member with a catch-all stub must answer exactly OK, got '$OUT'"
[ -s "$T/g7.err" ] && bad "G7: a non-member must write no stderr line: '$(cat "$T/g7.err")'" || ok
grep -q 'registry' "$X/logs/ALERTS.log" && bad "G7: a non-member must write no registry ALERTS line: '$(cat "$X/logs/ALERTS.log")'" || ok

# ════════════════════════════════════════════════════════════════════════════
# S — the real untriaged sweep
# ════════════════════════════════════════════════════════════════════════════
S="$T/s"
mkdir -p "$S/bin" "$S/env" "$S/state" "$S/logs" "$S/flags" "$S/catalog"
scratch_install_closure bin/untriaged-sweep.sh "$S" >/dev/null || bad "setup: cannot install the sweep closure"
scratch_install_closure bin/alert-line.sh "$S" >/dev/null || bad "setup: cannot install the alert-line closure"
cp "$DIR/bin/fleet-conf.sh" "$DIR/bin/alert_family.py" "$DIR/bin/project-of.sh" "$S/bin/"
cp "$(rendered_registry)" "$S/catalog/lanes.json"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/beat.log"\n' "$T" > "$S/bin/beat.sh"
chmod +x "$S/bin/"*.sh
: > "$S/env/global.env"
for p in aa bb cc dd; do
  U=$(printf '%s' "$p" | tr a-z A-Z)
  printf '%s_APP_BASE=https://%s.invalid\n%s_INTERNAL_API_TOKEN=tok-fixture-%s\n' "$U" "$p" "$U" "$p" > "$S/env/fixture-proj-$p.env"
done
sconf() { printf '%s\n' '# <project> <repo> <prod> <board-api-prefix> <offset> [box] [ip]' "$@" > "$S/fleet.conf"; }
fields() { # fields <p> -> the two env-name lines of fixture-proj-<p>
  local U; U=$(printf '%s' "$1" | tr a-z A-Z)
  printf '# @project-field fixture-proj-%s board_base_env %s_APP_BASE\n# @project-field fixture-proj-%s board_token_env %s_INTERNAL_API_TOKEN\n' "$1" "$U" "$1" "$U"
}
BASECONF=("fixture-proj-aa org/aa https://aa.invalid /api/board 1 box-1"
          "fixture-proj-bb org/bb https://bb.invalid /api/feature-board 2 box-1"
          "fixture-proj-cc org/cc https://cc.invalid /api/board 3 box-1"
          "# fixture-proj-dd org/dd https://dd.invalid /api/board 4 box-1"
          "$(fields aa)" "$(fields bb)" "$(fields dd)")
srun() { : > "$T/curl.log"; : > "$T/beat.log"
  env PATH="$T/fakebin:$PATH" HARNESS="$S" HARNESS_ENV_DIR="$S/env" FLEET_CONF="$S/fleet.conf" REGISTRY_SOURCE=file \
    bash "$S/bin/untriaged-sweep.sh" >/dev/null 2>"$T/sweep.err"; }
hosts() { grep -oE 'https://[a-z]+\.invalid' "$T/curl.log" 2>/dev/null | sort -u | tr '\n' ' '; }

# ── S1, S2, S4 ──────────────────────────────────────────────────────────────
sconf "${BASECONF[@]}"
: > "$S/logs/ALERTS.log"; : > "$S/state/untriaged-alerted.txt"
srun; RC=$?
[ "$RC" = 0 ] && ok || bad "S1: the sweep exited $RC: $(cat "$T/sweep.err")"
[ "$(hosts)" = "https://aa.invalid https://bb.invalid " ] && ok \
  || bad "S1: want exactly aa and bb swept, got '$(hosts)' err: $(head -5 "$T/sweep.err")"
grep -q 'Bearer tok-fixture-bb .*https://bb.invalid/api/feature-board/boards$' "$T/curl.log" && ok \
  || bad "S1: bb must be read at its board_prefix column with its own token: $(cat "$T/curl.log")"
grep -q 'dd.invalid' "$T/curl.log" && bad "S4: a retired row must not be swept: $(cat "$T/curl.log")" || ok
[ "$(grep -c '\[fixture-proj-aa\] ticket #41 untriaged >1h' "$S/logs/ALERTS.log")" = 1 ] && ok \
  || bad "S2: want one ALERTS line for aa #41: '$(cat "$S/logs/ALERTS.log")'"
[ "$(grep -c . "$T/beat.log")" = 1 ] && grep -q 'untriaged:fixture-proj-aa:t-aa1' "$T/beat.log" && ok \
  || bad "S2: want one beat for aa: '$(cat "$T/beat.log")'"
grep -qx 'fixture-proj-aa:t-aa1' "$S/state/untriaged-alerted.txt" && ok || bad "S2: the state line for aa is missing"

# ── S3 ──────────────────────────────────────────────────────────────────────
sconf "${BASECONF[0]}" "$(printf '%s' "${BASECONF[1]}" | sed 's#/api/feature-board#-#')" "${BASECONF[2]}" \
      "fixture-proj-ee org/ee https://ee.invalid /api/board 5 box-1" \
      "$(fields aa)" "$(fields bb)" \
      '# @project-field fixture-proj-ee board_base_env EE_APP_BASE' \
      '# @project-field fixture-proj-ee board_token_env ee_lower'
: > "$S/logs/ALERTS.log"; : > "$S/state/untriaged-alerted.txt"
srun; RC=$?
[ "$RC" = 0 ] && ok || bad "S3: the sweep exited $RC"
[ "$(grep 'fixture-proj-bb' "$S/logs/ALERTS.log" | grep -c 'board-prefix')" = 1 ] && ok \
  || bad "S3: want one ALERTS line naming bb and board-prefix: '$(cat "$S/logs/ALERTS.log")'"
[ "$(grep 'fixture-proj-ee' "$S/logs/ALERTS.log" | grep -c 'board_token_env')" = 1 ] && ok \
  || bad "S3: want one ALERTS line naming ee and board_token_env: '$(cat "$S/logs/ALERTS.log")'"
[ "$(hosts)" = "https://aa.invalid " ] && ok || bad "S3: aa must still be swept, and only aa: '$(hosts)'"
grep -q 'invalid variable name' "$T/sweep.err" && bad "S3: a bad name was expanded: $(cat "$T/sweep.err")" || ok
srun
[ "$(grep -c 'board-prefix\|board_token_env' "$S/logs/ALERTS.log")" = 2 ] && ok \
  || bad "S3: a second run must add no field line: '$(cat "$S/logs/ALERTS.log")'"

# ── S5 ──────────────────────────────────────────────────────────────────────
sconf "${BASECONF[@]}"
mv "$S/bin/fleet-conf.sh" "$T/fleet-conf.sh.away"
: > "$S/logs/ALERTS.log"
srun; RC=$?
[ "$RC" = 0 ] && ok || bad "S5: no reader must exit 0, got $RC"
[ "$(grep -c 'cannot read the registry project list' "$S/logs/ALERTS.log")" = 1 ] && ok \
  || bad "S5: want one 'cannot read the registry project list' ALERTS line: '$(cat "$S/logs/ALERTS.log")'"
[ -s "$T/curl.log" ] && bad "S5: no reader must make no curl call: $(cat "$T/curl.log")" || ok
: > "$S/logs/ALERTS.log"; : > "$S/flags/lane-off-untriaged-sweep"
srun
[ -s "$S/logs/ALERTS.log" ] && bad "S5: a stopped lane must write no ALERTS line: '$(cat "$S/logs/ALERTS.log")'" || ok
rm -f "$S/flags/lane-off-untriaged-sweep"
mv "$T/fleet-conf.sh.away" "$S/bin/fleet-conf.sh"

# ── S6 ──────────────────────────────────────────────────────────────────────
sconf "${BASECONF[2]}"
: > "$S/logs/ALERTS.log"; rm -f "$S/logs/untriaged-sweep.log"
srun; RC=$?
[ "$RC" = 0 ] && ok || bad "S6: an empty list must exit 0, got $RC"
grep -q '0 projects with board_token_env' "$S/logs/untriaged-sweep.log" 2>/dev/null && ok \
  || bad "S6: want the '0 projects with board_token_env' log line"
[ -s "$T/curl.log" ] && bad "S6: an empty list must make no curl call: $(cat "$T/curl.log")" || ok

# ── S7 ──────────────────────────────────────────────────────────────────────
# The sweep reads the board path through the tracker seam, never a direct
# fleet-conf board_prefix read (the ratchet's own regex, non-comment lines).
SW_DIRECT=$(awk '/^[[:space:]]*#/{next} /(^|[^A-Za-z0-9_])board_prefix([^A-Za-z0-9_]|$)/' "$DIR/bin/untriaged-sweep.sh")
[ -z "$SW_DIRECT" ] && ok || bad "S7: the sweep reads board_prefix directly: $SW_DIRECT"
grep -q 'tracker_board_prefix' "$DIR/bin/untriaged-sweep.sh" && ok || bad "S7: the sweep must call tracker_board_prefix"

# ── S8 ──────────────────────────────────────────────────────────────────────
# No tracker seam: one "cannot read the registry project list" line, exit 0, no curl.
sconf "${BASECONF[@]}"
mv "$S/bin/lib/tracker.sh" "$T/tracker.sh.away"
: > "$S/logs/ALERTS.log"; : > "$S/state/untriaged-alerted.txt"
srun; RC=$?
[ "$RC" = 0 ] && ok || bad "S8: no tracker lib must exit 0, got $RC"
[ "$(grep -c 'cannot read the registry project list' "$S/logs/ALERTS.log")" = 1 ] && ok \
  || bad "S8: want one 'cannot read the registry project list' ALERTS line: '$(cat "$S/logs/ALERTS.log")'"
[ -s "$T/curl.log" ] && bad "S8: no tracker lib must make no curl call: $(cat "$T/curl.log")" || ok
mv "$T/tracker.sh.away" "$S/bin/lib/tracker.sh"

# ════════════════════════════════════════════════════════════════════════════
# L1 — no project literal in code, unless its line names the registry field
# ════════════════════════════════════════════════════════════════════════════
NAMES=$(FLEET_CONF="$DIR/fleet.conf" REGISTRY_SOURCE=file "$DIR/bin/fleet-conf.sh" --projects | paste -sd'|')
[ -n "$NAMES" ] && ok || bad "L1: the committed fleet.conf lists no project"
for f in bin/triage-gate.sh bin/untriaged-sweep.sh; do
  HITS=$(grep -nE "^[^#]*\\b($NAMES)\\b" "$DIR/$f" | grep -v '#.*registry field [a-z_]' || true)
  [ -z "$HITS" ] && ok || bad "L1: $f names a registry project in code: $HITS"
done

echo "registry-consumers.bh-10837: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
