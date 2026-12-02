#!/bin/bash
# tests/alert-project-routing.bh-11194-test.sh — an alert about a project must
# NAME it, and a fleet-wide alert must not invent one. Driven, not grepped.
#
# WHY (2026-09-01, behaviour suite since BH-11194). Telegram alerts route to a
# per-project forum topic on the beat's `project` field. Two lanes once handed
# the model an escalation contract with `"project":""` hardcoded, so a correct
# diagnosis of a project problem landed in the General channel. The first fix
# also typed the project roster into a prompt, which goes stale the day a
# project is added or parked. tests/alert-project-routing-test.sh pinned the
# fix by grepping source text; this suite replaces it (BH-11194, slice C1 of
# #11171) and asserts the same contracts on what the lanes PRODUCE:
#   A. the real bin/watchdog-responder.sh: the prompt it hands agent-call;
#   B. the real bin/alerts-medic.sh: the prompt it hands agent-call;
#   C. the real bin/cap-loss-detector.sh and bin/cost-report.sh: the beat they
#      send (fleet-wide, so the project stays empty and General is right);
#   D. every `kind:"ticket_new"` beat line in prompts/*.md: its jq, run.
#
# Fixtures: a scratch fleet.conf that names projects NOT in the real roster
# (zz-route-os, zz-other-os), so a roster typed into a prompt cannot pass.
# agent-call.sh, beat.sh, curl, gh and crontab are stubs; nothing leaves $T.
#
# Run from anywhere: tests/alert-project-routing.bh-11194-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
T=$(mktemp -d "$SCRATCH/alert-project-routing.XXXXXX") || exit 1
cleanup() {
  rm -rf "$T"
  command -v scratch_cleanup >/dev/null 2>&1 && scratch_cleanup >/dev/null 2>&1
  return 0
}
trap cleanup EXIT
DIR=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$T/tmp"; export TMPDIR="$T/tmp"
command -v jq >/dev/null || { echo "jq missing"; exit 1; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

# The four clauses the contract is made of, as the lanes must render them.
ASK_PROJECT='"project":"<the project this is about, spelled exactly as in the FLEET table'
EMPTY_PROJECT='"project":""'
GENERAL_COST='buries a project problem in the General channel'
UNREADABLE='(fleet.conf unreadable - name the project from the alert itself)'

FLEET_FIXTURE="$T/fleet.conf"
cat > "$FLEET_FIXTURE" <<'CONF'
# scratch registry (BH-11194): names no real fleet project on purpose
zz-route-os example-org/zz-route-os https://zz-route.invalid /api/board 2 local 127.0.0.1
zz-other-os example-org/zz-other-os https://zz-other.invalid /api/board 2 local 127.0.0.1
CONF
export FLEET_CONF="$FLEET_FIXTURE"

# all_prompts <calldir> — every captured prompt, concatenated ("" when none).
all_prompts() { cat "$1"/prompt-*.txt 2>/dev/null; }
nprompts() { ls "$1"/prompt-*.txt 2>/dev/null | wc -l | tr -d ' '; }

# ============================================================================
# A. bin/watchdog-responder.sh — the shipped script, HARNESS=<scratch>
# ============================================================================
H="$T/h"
. "$DIR/tests/lib/model-route-stub.sh" || exit 1; model_routes_fixture "$H" || exit 1
mkdir -p "$H/bin/lib" "$H/logs" "$H/locks" "$H/env" "$H/flags" "$H/state/responder" \
         "$T/stub" "$T/calls" "$T/api"
( cd "$DIR" && for s in bin/lib/llm-lane-project.sh bin/lib/responder-fix.sh bin/lib/gh-budget.sh \
                         bin/lib/untrusted-input.sh bin/internal-token-for.sh bin/board-fetch.sh bin/box-for.sh; do
    scratch_install_closure "$s" "$H" || exit 1
  done ) >/dev/null || exit 1
printf 'ZZ_INTERNAL_API_TOKEN=tok-fixture-1\n' > "$H/env/zz-route-os.env"
: > "$H/env/global.env"
printf '#!/bin/sh\nexit 0\n' > "$H/bin/stale-owed-tickets.sh"; chmod +x "$H/bin/stale-owed-tickets.sh"

# fleet-conf.sh: the real one, with every call logged; FC_FAIL_PROJECTS_FROM=N
# makes the Nth and later `--projects` calls of one run fail (fleet.conf
# unreadable at that point of the run).
cat > "$H/bin/fleet-conf.sh" <<STUB
#!/bin/bash
if [ "\${1:-}" = --projects ]; then
  echo x >> "$T/fc-projects.count"
  N=\$(wc -l < "$T/fc-projects.count" | tr -d ' ')
  if [ -n "\${FC_FAIL_PROJECTS_FROM:-}" ] && [ "\$N" -ge "\$FC_FAIL_PROJECTS_FROM" ]; then exit 1; fi
fi
exec bash "$DIR/bin/fleet-conf.sh" "\$@"
STUB
chmod +x "$H/bin/fleet-conf.sh"

cat > "$H/bin/agent-call.sh" <<'STUB'
#!/bin/bash
N=$(ls "$CALLDIR"/prompt-*.txt 2>/dev/null | wc -l | tr -d ' ')
printf '%s' "$6" > "$CALLDIR/prompt-$N.txt"
: > "$5"
exit 0
STUB
chmod +x "$H/bin/agent-call.sh"
printf '#!/bin/bash\nprintf "%%s\\n" "$1" >> "$CALLDIR/beat.log"\nexit 0\n' > "$H/bin/beat.sh"
chmod +x "$H/bin/beat.sh"

# curl: the zz-route-os board. /tickets/<id> is served from $T/api/<id>.json.
cat > "$T/stub/curl" <<STUBEOF
#!/bin/bash
OUTF=""; CODEW=0; URL=""
while [ \$# -gt 0 ]; do
  case "\$1" in
    -o) shift; OUTF="\${1:-}" ;;
    -w) shift; CODEW=1 ;;
    -H|-m|-A) shift ;;
    http*) URL="\$1" ;;
  esac
  shift
done
CODE=200; BODY=""
case "\$URL" in
  */boards)            BODY='[{"id":"b1","name":"Product"}]' ;;
  */boards/*/tickets)  BODY='[{"id":"t1","key":"ZR-1"}]' ;;
  */tickets/*)
    ID="\${URL##*/}"
    if [ -f "$T/api/\$ID.json" ]; then BODY=\$(cat "$T/api/\$ID.json"); else CODE=404; BODY="no such ticket"; fi ;;
  *) CODE=404; BODY="unknown url" ;;
esac
if [ -n "\$OUTF" ]; then printf '%s' "\$BODY" > "\$OUTF"; else printf '%s' "\$BODY"; fi
[ "\$CODEW" = 1 ] && printf '%s' "\$CODE"
exit 0
STUBEOF
chmod +x "$T/stub/curl"
cat > "$T/stub/gh" <<'STUBEOF'
#!/bin/bash
case "$1 ${2:-}" in
  "api rate_limit")
    printf '{"resources":{"core":{"remaining":5000,"limit":5000,"reset":1},"graphql":{"remaining":5000,"limit":5000,"reset":1}}}'
    exit 0 ;;
  "auth token") echo "ghs_fixture_token"; exit 0 ;;
esac
echo '[]'
STUBEOF
chmod +x "$T/stub/gh"

jq -nc '{id:"t1",key:"ZR-1",title:"ticket ZR-1 title",status:"review",waitingOn:"team",triageVerdict:"ready",
  turnChangedAt:"2026-09-16T00:00:00Z",updatedAt:"2026-09-16T12:00:00Z",
  comments:[{id:"c1",createdAt:"2026-09-01T00:00:00Z",author:{name:"Ana"},body:"thread of ZR-1"}]}' > "$T/api/t1.json"

# resp_seed — ZR-1 stale and team-owed across two sweeps, no cooldown.
resp_seed() {
  local now; now=$(date +%s)
  local d; for d in "$H/state/responder" "$H/state/watchdog-responder" "$T/calls" "$T/fc-projects.count"; do scratch_rm "$d" || return 1; done
  mkdir -p "$H/state/responder" "$H/state/watchdog-responder/zz-route-os" "$T/calls"
  jq -nc '{"zz-route-os":{count:1,tickets:[{key:"ZR-1",title:"snapshot ZR-1",status:"review",waitingOn:"team",hours:30}]}}' \
    > "$H/state/stale-owed.json"
  jq -nc --argjson ts "$((now-6000))" --slurpfile cur "$H/state/stale-owed.json" '{ts:$ts,snap:$cur[0]}' \
    > "$H/state/watchdog-responder/zz-route-os/stale-history.json"
  echo '{}' > "$H/state/responder/handled.json"
  : > "$H/logs/responder.log"
}
resp_run() {  # resp_run [VAR=VAL ...]
  env HARNESS="$H" PATH="$T/stub:$PATH" CALLDIR="$T/calls" GH_TOKEN=ghs_fixture_token "$@" \
    bash "$DIR/bin/watchdog-responder.sh" zz-route-os > "$T/resp.out" 2> "$T/resp.err"
  echo $? > "$T/resp.rc"
}

echo "--- A. watchdog-responder"
resp_seed; resp_run
P=$(all_prompts "$T/calls")
[ "$(cat "$T/resp.rc")" = 0 ] && ok || bad "A0 the responder exited $(cat "$T/resp.rc"): $(head -3 "$T/resp.err")"
[ "$(nprompts "$T/calls")" -ge 1 ] && ok || bad "A0 the responder reached no model call — the suite proves nothing (log: $(tail -3 "$H/logs/responder.log"))"
# A1 the escalation beat asks for the project, in the FLEET-table spelling.
grep -qF -- "$ASK_PROJECT" <<<"$P" && ok || bad "A1 the responder's escalation beat does not ask for the project in the FLEET-table spelling"
NEMPTY=$(grep -lF -- "$EMPTY_PROJECT" "$T/calls"/prompt-*.txt 2>/dev/null | wc -l | tr -d ' ')
[ "$NEMPTY" = 0 ] && ok || bad "A1 $NEMPTY responder prompt(s) hardcode an empty project — those escalations can never reach a project topic"
# A2 the roster is the fixture registry, rendered on this run.
grep -qF -- "rendered from fleet.conf on this run: zz-route-os" <<<"$P" \
  && ok || bad "A2 the responder prompt does not render the project roster from fleet.conf"
ROSTER=$(grep -oE 'rendered from fleet\.conf on this run: [^)]*\)' <<<"$P" | head -1)
ROSTER="${ROSTER#rendered from fleet.conf on this run: }"; ROSTER="${ROSTER%)}"
[ "$(tr -d ' ' <<<"$ROSTER")" = zz-route-os ] \
  && ok || bad "A2 the rendered roster must be exactly the fixture registry's project, got '$ROSTER'"
grep -qE 'project-1, project-2' <<<"$P" && bad "A2 the responder prompt carries a typed project roster" || ok
# A3 the cost of a blank project is spelled out.
grep -qF -- "$GENERAL_COST" <<<"$P" && ok || bad "A3 the responder prompt must say what a blank project costs"

# A4 fleet.conf unreadable at the render: the prompt says so instead of
# passing an empty roster. The `--projects` calls of a clean run are counted;
# the render is the last one, so only it fails and every call before it (the
# per-project seam's, if it makes one) still answers.
NPROJ=$(wc -l < "$T/fc-projects.count" 2>/dev/null | tr -d ' ')
[ "${NPROJ:-0}" -ge 1 ] && ok || bad "A4 the responder run never called fleet-conf --projects — the roster is not rendered from fleet.conf"
resp_seed; resp_run FC_FAIL_PROJECTS_FROM="${NPROJ:-1}"
P=$(all_prompts "$T/calls")
[ "$(nprompts "$T/calls")" -ge 1 ] && ok || bad "A4 with fleet.conf unreadable at the render the run must still reach agent-call (log: $(tail -3 "$H/logs/responder.log"))"
grep -qF -- "$UNREADABLE" <<<"$P" && ok || bad "A4 an unreadable fleet.conf must say so in the prompt, not pass an empty roster"

# ============================================================================
# B. bin/alerts-medic.sh — the shipped script with its root rewritten
# ============================================================================
echo "--- B. alerts-medic"
HM="$T/hm"
mkdir -p "$HM/bin" "$HM/logs" "$HM/state" "$HM/locks" "$HM/env" "$HM/flags" "$T/stubm" "$T/callsm"
model_routes_fixture "$HM" || exit 1
( cd "$DIR" && for s in bin/alerts-medic.sh bin/triage-map.sh bin/fleet-conf.sh bin/box-for.sh bin/alert-line.sh; do
    scratch_install_closure "$s" "$HM" || exit 1
  done ) >/dev/null || exit 1
sed "s|/root/harness|$HM|g" "$DIR/bin/alerts-medic.sh" > "$HM/bin/alerts-medic.sh"
chmod +x "$HM/bin/alerts-medic.sh"
ln -sf "$DIR/bin/alert_family.py" "$HM/bin/alert_family.py"
printf 'CONSOLE_URL=https://console.invalid\nHARNESS_SECRET=fixture-secret\n' > "$HM/env/global.env"
printf '#!/bin/sh\nexit 0\n' > "$HM/bin/alerts-groom.sh"; chmod +x "$HM/bin/alerts-groom.sh"
cat > "$HM/bin/agent-call.sh" <<'STUB'
#!/bin/bash
N=$(ls "$CALLDIR"/prompt-* 2>/dev/null | wc -l | tr -d ' ')
printf '%s' "$6" > "$CALLDIR/prompt-$N.txt"
echo "medic done" > "$5"
STUB
chmod +x "$HM/bin/agent-call.sh"
cat > "$T/stubm/curl" <<STUB
#!/bin/sh
cat "$T/alerts.json"
STUB
chmod +x "$T/stubm/curl"
printf '#!/bin/sh\nexit 0\n' > "$T/stubm/flock"; chmod +x "$T/stubm/flock"
printf '{"alerts":[{"id":"alert-zz1","createdAt":"2026-08-25T00:00:00Z","project":"zz-route-os","line":"the zz widget subsystem is unhappy"}]}\n' \
  > "$T/alerts.json"
( export CALLDIR="$T/callsm" PATH="$T/stubm:$PATH" HARNESS="$HM"
  bash "$HM/bin/alerts-medic.sh" zz-route-os > "$T/medic.out" 2>&1 )
P=$(all_prompts "$T/callsm")
[ "$(nprompts "$T/callsm")" -ge 1 ] && ok || bad "B0 the medic reached no model call — the suite proves nothing (log: $(tail -3 "$HM/logs/medic.log" 2>/dev/null) $(tail -3 "$T/medic.out"))"
# B1 the escalation beat asks for the project; none hardcodes it empty.
grep -qF -- "$ASK_PROJECT" <<<"$P" && ok || bad "B1 the medic's escalation beat does not ask for the project in the FLEET-table spelling"
NEMPTY=$(grep -lF -- "$EMPTY_PROJECT" "$T/callsm"/prompt-*.txt 2>/dev/null | wc -l | tr -d ' ')
[ "$NEMPTY" = 0 ] && ok || bad "B1 $NEMPTY medic prompt(s) hardcode an empty project"
# B2 the FLEET table in the prompt is the fixture registry, and the beat says so.
FLEETROWS=$(awk '/^FLEET \(/{f=1;next} f&&/^$/{exit} f' <<<"$P")
grep -q 'zz-route-os' <<<"$FLEETROWS" && ok || bad "B2 the medic prompt's FLEET table does not name the fixture project: '$(head -3 <<<"$FLEETROWS")'"
grep -qF -- 'rendered from fleet.conf on this run' <<<"$P" && ok || bad "B2 the medic beat must point at the FLEET table rendered from fleet.conf"
# B3 the cost of a blank project is spelled out.
grep -qF -- "$GENERAL_COST" <<<"$P" && ok || bad "B3 the medic prompt must say what a blank project costs"

# ============================================================================
# C. fleet-wide lanes: the beat keeps an empty project (General is right)
# ============================================================================
echo "--- C. fleet-wide lanes"
# TEST-CHANGE BH-6052: the day stamp below is read by the code and again here; never straddle 00:00Z.
# C1 reads the UTC day and the lane reads it again: the next 60 s, which cover
# section C, stay inside one UTC day.
. "$DIR/tests/lib/day-boundary.sh" || exit 1
clear_boundary 86400 60 || exit 1
HDR=$( . "$DIR/bin/lib/cost-row.sh" >/dev/null 2>&1; printf '%s' "$COST_ROW_HDR" )
NCOL=$(awk -F, '{print NF}' <<<"$HDR")
crow() { # crow <ts> <host> <runner> <rc> <duration_s> <cost_usd> — one cost_rows CSV row
  local r n
  r="$1,$2,zz-route-os,execute,$3,model-fixture,$4,$5,10,10,0,0,$6"
  n=$(awk -F, '{print NF}' <<<"$r")
  while [ "$n" -lt "$NCOL" ]; do r="$r,"; n=$((n+1)); done
  printf '%s\n' "$r"
}
# setup_lane <name> <script> — the lane in its own scratch root, beat.sh and the
# cost_rows reader stubbed (the reader writes $FIX/rows.csv, never the worker).
setup_lane() {
  SH="$T/$1/h"; FIX="$T/$1/fix"
  mkdir -p "$SH/bin/lib" "$SH/logs" "$SH/env" "$FIX"
  ( cd "$DIR" && scratch_install_closure "bin/$2" "$SH" ) >/dev/null || return 1
  cat > "$SH/bin/lib/cost-rows-read.sh" <<'STUB'
# stub (BH-11194): the fixture window instead of the harness-jobs worker
cost_rows_fetch() { cp "$FIX/rows.csv" "$1"; }
STUB
  printf '#!/bin/bash\nprintf "%%s\\n" "$1" >> "$HARNESS/beats"\n' > "$SH/bin/beat.sh"
  chmod +x "$SH/bin/beat.sh"
}
cat > "$T/stub/crontab" <<STUB
#!/bin/sh
echo "crontab \$*" >> "\$CRONTAB_LOG"
[ "\${1:-}" = -l ] && echo "17 5 3 8 * $T/bin/cost-report.sh"
[ "\${1:-}" = - ] && cat > /dev/null
exit 0
STUB
chmod +x "$T/stub/crontab"
run_lane() { # run_lane <script>
  env PATH="$T/stub:$PATH" HARNESS="$SH" HARNESS_ENV_DIR="$SH/env" FIX="$FIX" CRONTAB_LOG="$SH/crontab.log" \
      LANE_GATE_DISABLE=1 bash "$SH/bin/$1" > "$SH/run.out" 2> "$SH/run.err"
  echo $? > "$SH/run.rc"
}

# C1 cap-loss: one host over 2 h of fallback time. Rows for yesterday AND
# today, so a run that crosses 00:00Z still has a "yesterday" over the line.
setup_lane caploss cap-loss-detector.sh || bad "C1 cannot install bin/cap-loss-detector.sh"
{ printf '%s\n' "$HDR"
  for d in "$(date -u -d yesterday +%F)" "$(date -u +%F)"; do
    crow "${d}T01:00:00Z" hostA claude 1 5 0
    crow "${d}T02:00:00Z" hostA codex 0 9000 0
  done; } > "$FIX/rows.csv"
run_lane cap-loss-detector.sh
[ "$(cat "$SH/run.rc")" = 0 ] && ok || bad "C1 cap-loss exited $(cat "$SH/run.rc"): $(head -3 "$SH/run.err")"
NB=$(wc -l < "$SH/beats" 2>/dev/null | tr -d ' ')
[ "${NB:-0}" = 1 ] && ok || bad "C1 cap-loss must send exactly one beat, sent ${NB:-0} (log: $(cat "$SH/logs/cap-loss.log" 2>/dev/null))"
B1=$(head -1 "$SH/beats" 2>/dev/null)
[ "$(jq -r '.kind' <<<"$B1" 2>/dev/null)" = fleet_alert ] && ok || bad "C1 the cap-loss beat is not a fleet_alert: $B1"
[ "$(jq -r 'if has("project") then .project else "MISSING" end' <<<"$B1" 2>/dev/null)" = "" ] \
  && ok || bad "C1 cap-loss is fleet-wide and must keep an empty project (General is correct for it): $B1"

# C2 cost-report: one cost row. The crontab stub is first on PATH, so the
# runner's real crontab is never read or written; its log proves it ran.
setup_lane costreport cost-report.sh || bad "C2 cannot install bin/cost-report.sh"
{ printf '%s\n' "$HDR"; crow "2026-08-01T01:00:00Z" hostA claude 0 60 10; } > "$FIX/rows.csv"
run_lane cost-report.sh
[ "$(cat "$SH/run.rc")" = 0 ] && ok || bad "C2 cost-report exited $(cat "$SH/run.rc"): $(head -3 "$SH/run.err")"
NB=$(wc -l < "$SH/beats" 2>/dev/null | tr -d ' ')
[ "${NB:-0}" = 1 ] && ok || bad "C2 cost-report must send exactly one beat, sent ${NB:-0}"
B2=$(head -1 "$SH/beats" 2>/dev/null)
[ "$(jq -r '.kind' <<<"$B2" 2>/dev/null)" = fleet_alert ] && ok || bad "C2 the cost-report beat is not a fleet_alert: $B2"
[ "$(jq -r 'if has("project") then .project else "MISSING" end' <<<"$B2" 2>/dev/null)" = "" ] \
  && ok || bad "C2 cost-report is fleet-wide and must keep an empty project: $B2"
grep -q '^crontab -l' "$SH/crontab.log" 2>/dev/null && grep -q '^crontab -$' "$SH/crontab.log" 2>/dev/null \
  && ok || bad "C2 the crontab stub did not take the self-removal (the real crontab may have run): $(cat "$SH/crontab.log" 2>/dev/null)"

# ============================================================================
# D. ticket_new beats in prompts/*.md pass the project through
# ============================================================================
echo "--- D. ticket_new prompt beats"
PROMPTS_DIR="$DIR/prompts"
ND=0
while IFS= read -r hit; do
  f="${hit%%:*}"; line="${hit#*:}"
  ND=$((ND+1))
  # The jq command alone: from `jq -nc` to the closing quote of its '{...}' filter.
  cmd=$(grep -oE "jq -nc .*'\\{[^']*kind:\"ticket_new\"[^']*\\}'" <<<"$line" | head -1)
  if [ -z "$cmd" ]; then bad "D $(basename "$f"): a ticket_new line with no runnable jq -nc command: $line"; continue; fi
  pval=$(grep -oE -- "--arg p [^ ]+" <<<"$cmd" | head -1); pval="${pval#--arg p }"
  cmd=$(sed -E 's/<[^>]*>/zzfixture/g' <<<"$cmd")
  pval=$(sed -E 's/<[^>]*>/zzfixture/g; s/^"//; s/"$//' <<<"$pval")
  out=$( cd "$T" && env -i PATH="$PATH" bash -c "$cmd" 2>"$T/d.err" )
  [ "$(jq -r '.kind' <<<"$out" 2>/dev/null)" = ticket_new ] \
    && ok || bad "D $(basename "$f"): the beat's jq does not yield kind=ticket_new: '$out' $(head -2 "$T/d.err")"
  got=$(jq -r '.project // ""' <<<"$out" 2>/dev/null)
  [ -n "$got" ] && [ "$got" = "$pval" ] \
    && ok || bad "D $(basename "$f"): ticket_new must pass the project through (--arg p '$pval'), got project='$got'"
done < <(grep -rH 'kind:"ticket_new"' "$PROMPTS_DIR"/*.md 2>/dev/null)
[ "$ND" -ge 1 ] && ok || bad "D0 no prompt defines the ticket_new beat any more — has the contract moved?"

echo "pass=$PASS fail=$FAIL"
[ "$FAIL" -eq 0 ]
