#!/bin/bash
# tests/identity-release.bh-10980-test.sh — bin/identity-release.sh, the
# one-shot lane that releases the four tickets BH-9211 abandoned before the C0
# identity fix, queues each one once, and posts project-14's check-runs line.
#
# Every case runs the SHIPPED script (its source closure copied into its own
# scratch HARNESS) with:
#   - a fake bin/jobs-client.sh: the ledger is a TSV file, claim semantics
#     included, FAKE_JOBS_DOWN=1 for an outage, FAKE_CLAIM_RC to force a claim
#     answer; every write is counted;
#   - a fake `gh` on PATH that answers `gh api -i -X <M> <path>` from canned
#     JSON files, counts calls, and answers HTTP 599 to anything it does not
#     know (so a vendor call nobody planned is a failure, never a network call);
#   - the REAL bin/queue-line-put.sh writing the scratch READY-QUEUE.log;
#   - a fake bin/alert-line.sh that appends to the scratch ALERTS.log.
# 0 network calls. Each case has its own tree, so no case depends on another.
#
#   R1  abandoned row -> released, one queue line, row queued (released_at)
#   R2  empty abandoned row -> released written too, one queue line, queued
#   R3  released row -> no abandoned write, one queue line, queued
#   R4  second tick -> 0 ledger writes, 0 gh calls, queue file unchanged
#   R5  closed ticket -> skipped-closed, no release, no line
#   R6  open PR ticket/TK-16-r2 -> skipped-open-pr, no line
#   R7  open PR ticket/TK-160 -> NOT a match: released and queued
#   R8  claim held (rc 3) -> no release, no line, no ALERTS
#   R9  jobs outage -> no writes, no ALERTS
#   R10 put failure (queue file unwritable) -> 1 ALERTS line, row claimed
#   R11 re-abandon after queued -> no release, no put
#   R12 --dry-run -> 0 writes, one plan line per row
#   R13 flags/lane-off-identity-release -> exit 0, 0 ledger reads, 0 gh calls
#   P1  Vercel status success + E2E failure completed -> posted on PR and #9211
#   P2  Vercel check-run success + E2E success -> posted
#   P3  Vercel failure -> FAIL: line posted + 1 ALERTS line
#   P4  only a PR older than the release -> nothing; deadline 1 h -> overdue
#   P5  Vercel pending -> nothing
#   P6  E2E in_progress -> nothing
#   P7  marker already on #9211 -> no post there, row posted
#   P8  #9211 post fails -> no posted row; next tick posts once (PR not twice)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
TAB=$'\t'
REL_NOW=1764500000                                   # 2025-11-30T10:53:20Z
REL_ISO=$(date -u -d "@$REL_NOW" +%Y-%m-%dT%H:%M:%SZ)

# --- the fakes, written once -------------------------------------------------
mkdir -p "$T/fakes"
cat > "$T/fakes/jobs-client.sh" <<'EOF'
#!/bin/bash
# fake jobs client: ledger rows in $FAKE_LEDGER as kind<TAB>key<TAB>status<TAB>detail
_fl() { printf '%s\n' "$*" >> "$FAKE_LEDGER.calls"; }
_fdown() { [ "${FAKE_JOBS_DOWN:-0}" = 1 ]; }
_fget() { awk -F'\t' -v k="$1" -v v="$2" '$1==k && $2==v {r=$0} END {if (r!="") print r}' "$FAKE_LEDGER" 2>/dev/null; }
_fset() {
  local t; t=$(mktemp)
  awk -F'\t' -v k="$1" -v v="$2" '!($1==k && $2==v)' "$FAKE_LEDGER" 2>/dev/null > "$t"
  printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >> "$t"; mv "$t" "$FAKE_LEDGER"
  printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$FAKE_LEDGER.writes"
}
job_ledger_get() { _fl get "$1|$2"; _fdown && return 1; local r; r=$(_fget "$1" "$2"); [ -n "$r" ] || return 2; printf '%s' "$(printf '%s' "$r" | cut -f3)"; }
job_ledger_row() { _fl row "$1|$2"; _fdown && return 1; local r; r=$(_fget "$1" "$2"); [ -n "$r" ] || return 2
  jq -nc --arg s "$(printf '%s' "$r" | cut -f3)" --arg d "$(printf '%s' "$r" | cut -f4)" '{status:$s,detail:$d}'; }
job_ledger_put() { _fl put "$1|$2|$3"; _fdown && return 1; [ "${FAKE_PUT_FAIL:-}" = "$3" ] && return 1; _fset "$1" "$2" "$3" "${4:-}"; }
job_ledger_claim() {
  _fl claim "$1|$2"; _fdown && return 1
  [ -n "${FAKE_CLAIM_RC:-}" ] && { printf 'claimed'; return "$FAKE_CLAIM_RC"; }
  local r st; r=$(_fget "$1" "$2"); st=$(printf '%s' "$r" | cut -f3)
  if [ -n "$st" ]; then
    case ",$5," in *",$st,"*) printf '%s' "$st"; return 3 ;; esac
    [ "$st" = "$3" ] && { printf '%s' "$st"; return 3; }
  fi
  _fset "$1" "$2" "$3" "${6:-}"; printf '%s' "$3"; return 0
}
setting_get() { return 2; }
EOF
cat > "$T/fakes/gh" <<'EOF'
#!/bin/bash
# fake gh: `gh api -i -X <M> <path> [args]` from files in $FAKE_GH
D="$FAKE_GH"; echo "$*" >> "$D/calls"
[ "${1:-}" = api ] || { echo "UNKNOWN $*" >> "$D/unknown"; exit 1; }
shift; M=GET; P=""; STATE=""; PAGE=1; BODY=""
while [ $# -gt 0 ]; do
  case "$1" in
    -i) shift ;;
    -X) M="$2"; shift 2 ;;
    -f|-F) case "$2" in state=*) STATE=${2#state=} ;; page=*) PAGE=${2#page=} ;; body=@*) BODY=${2#body=@} ;; esac; shift 2 ;;
    -H) shift 2 ;;
    *) [ -z "$P" ] && P="$1"; shift ;;
  esac
done
case "$P" in *page=*) PAGE=$(printf '%s' "$P" | sed -n 's/.*[?&]page=\([0-9]*\).*/\1/p') ;; esac
P=${P%%\?*}
out() { printf 'HTTP/2.0 %s\r\n\r\n' "$1"; [ -n "${2:-}" ] && cat "$2"; exit 0; }
empty() { printf '[]' > "$D/.empty"; out 200 "$D/.empty"; }
case "$M $P" in
  "GET repos/"*"/pulls")
    f="$D/pulls-$STATE.json"; [ -f "$f" ] && out 200 "$f"; empty ;;
  "GET repos/"*"/issues/"*"/comments")
    n=$(printf '%s' "$P" | awk -F/ '{print $5}'); f="$D/comments-$n.json"
    [ "$PAGE" = 1 ] && [ -f "$f" ] && out 200 "$f"; empty ;;
  "POST repos/"*"/issues/"*"/comments")
    n=$(printf '%s' "$P" | awk -F/ '{print $5}')
    [ -f "$D/fail-post-$n" ] && out 500
    { printf '%s\t' "$n"; tr '\n' ' ' < "$BODY"; echo; } >> "$D/posts"
    printf '{"id":1}' > "$D/.posted"; out 201 "$D/.posted" ;;
  "GET repos/"*"/issues/"*)
    n=${P##*/}; f="$D/issue-$n.json"; [ -f "$f" ] && out 200 "$f"; out 404 ;;
  "GET repos/"*"/check-runs") [ -f "$D/check-runs.json" ] && out 200 "$D/check-runs.json"; out 404 ;;
  "GET repos/"*"/status") [ -f "$D/status.json" ] && out 200 "$D/status.json"; out 404 ;;
esac
echo "UNKNOWN $M $P" >> "$D/unknown"
out 599
EOF
cat > "$T/fakes/alert-line.sh" <<'EOF'
#!/bin/bash
while [ $# -gt 0 ]; do case "$1" in --id|--severity|--project) shift 2 ;; *) break ;; esac; done
printf '%s %s\n' "2025-11-30 00:00:00Z" "$*" >> "$HARNESS/logs/ALERTS.log"
EOF
chmod +x "$T/fakes/gh" "$T/fakes/alert-line.sh"

# one closure, copied per case
mkdir -p "$T/closure"
scratch_install_closure bin/identity-release.sh "$T/closure" >/dev/null || { echo "FAIL: closure"; exit 1; }
scratch_install_closure bin/queue-line-put.sh "$T/closure" >/dev/null || { echo "FAIL: closure qlp"; exit 1; }
scratch_install_closure bin/fleet-conf.sh "$T/closure" >/dev/null || { echo "FAIL: closure fleet-conf"; exit 1; }

N=0
# new_case — a fresh harness tree in $C with the four-row list; $C/gh is the
# fake gh's directory. Issue 16/13/8/47 open; cromford #9211 open.
new_case() {
  N=$((N+1)); C="$T/case$N"; H="$C/h"
  mkdir -p "$H/logs" "$H/flags" "$H/catalog/identity-release.d" "$C/gh" "$C/path"
  cp -a "$T/closure/." "$H/"
  cp "$T/fakes/jobs-client.sh" "$H/bin/jobs-client.sh"
  cp "$T/fakes/alert-line.sh" "$H/bin/alert-line.sh"
  ln -s "$T/fakes/gh" "$C/path/gh"
  printf 'project-14 example-org/project-14 https://x - 9 box-small\nproject-13 example-org/project-13 https://x - 0 box-small\nproject-12 example-org/project-12 https://x - 8 box-small\ncromford example-org/cromford-web https://x - 7 box-small\ncromford example-org/cromford - - 3 box-small\n' > "$H/fleet.conf"
  printf '# list\nproject-14\tTT-16\t16\tM\tbug\t1\nproject-13\tDJ-13\t13\tM\tbug\t0\nproject-12\tBOT-8\t8\tM\tbug\t0\ncromford\tCF-47\t47\tM\tbug\t0\n' \
    > "$H/catalog/identity-release.d/bh-9211.tsv"
  : > "$C/ledger"
  for n in 16 13 8 47 9211; do printf '{"number":%s,"state":"open"}' "$n" > "$C/gh/issue-$n.json"; done
}
one_row() { printf 'project-14\tTT-16\t16\tM\tbug\t%s\n' "${1:-0}" > "$H/catalog/identity-release.d/bh-9211.tsv"; }
led() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >> "$C/ledger"; }
st() { awk -F'\t' -v k="$1" -v v="$2" '$1==k && $2==v {r=$3} END {print r}' "$C/ledger"; }
run() { # run [args] — the shipped script, the case's env
  env -i PATH="$C/path:$PATH" HOME="$C" HARNESS="$H" FLEET_CONF="$H/fleet.conf" REGISTRY_SOURCE=file \
    LANE_GATE_DISABLE="${LGD:-1}" GH_ETAG=0 FAKE_LEDGER="$C/ledger" FAKE_GH="$C/gh" \
    FAKE_JOBS_DOWN="${DOWN:-0}" FAKE_CLAIM_RC="${CLAIM_RC:-}" FAKE_PUT_FAIL="${PUT_FAIL:-}" \
    IDENTITY_RELEASE_NOW="${NOW:-$REL_NOW}" IDENTITY_RELEASE_PROBE_DEADLINE_H="${DL:-72}" \
    bash "$H/bin/identity-release.sh" "$@"
}
qlines() { grep -c "^$1 " "$H/logs/READY-QUEUE.log" 2>/dev/null || echo 0; }
cnt() { [ -f "$1" ] && wc -l < "$1" | tr -d ' ' || echo 0; }

# --- R1/R2/R3: the act side, all four rows in one tick -----------------------
new_case
led abandoned "project-14 TK-16" abandoned; led abandoned "project-13 TK-13" abandoned
led abandoned "project-12 TK-8" released                    # R3
# cromford TK-47: no abandoned row (R2)
OUT=$(run); RC=$?
[ "$RC" = 0 ] && ok || bad "R1 rc=$RC"
[ "$(st abandoned "project-14 TK-16")" = released ] && ok || bad "R1 TK-16 abandoned row not released: $(st abandoned "project-14 TK-16")"
[ "$(st abandoned "project-13 TK-13")" = released ] && ok || bad "R1 TK-13 not released"
[ "$(st abandoned "cromford TK-47")" = released ] && ok || bad "R2 TK-47 empty row not written released"
grep -q "^abandoned${TAB}project-12 TK-8" "$C/ledger.writes" && bad "R3 TK-8 released row was rewritten" || ok
for k in TK-16 TK-13 TK-8 TK-47; do [ "$(qlines "$k")" = 1 ] && ok || bad "R1-3 $k queue lines=$(qlines "$k")"; done
grep -qx "TK-16 16 size=M kind=bug :: BH-9211 identity release: rebuild once on the fixed git identity project=project-14" "$H/logs/READY-QUEUE.log" \
  && ok || bad "R1 queue line shape: $(grep '^TK-16' "$H/logs/READY-QUEUE.log")"
grep -q "project=cromford$" "$H/logs/READY-QUEUE.log" && ok || bad "R2 cromford line"
for r in "project-14 TK-16" "project-13 TK-13" "project-12 TK-8" "cromford TK-47"; do
  [ "$(st identity-release "$r")" = queued ] && ok || bad "R1-3 $r row=$(st identity-release "$r")"
done
grep -q "^identity-release${TAB}project-14 TK-16${TAB}queued${TAB}released_at=$REL_ISO$" "$C/ledger" && ok || bad "R1 queued row has no released_at"
[ "$(cnt "$H/logs/ALERTS.log")" = 0 ] && ok || bad "R1 ALERTS on a clean tick"
[ ! -s "$C/gh/unknown" ] && ok || bad "R1 unknown gh calls: $(cat "$C/gh/unknown")"
# Log (BH-10980 r3): one line per row lands in logs/identity-release.log
# through the std log of bin/lib/std/log.sh (`<ISO> <msg>`); the time is the
# real clock, so only its shape is checked.
for r in "project-14 TK-16" "project-13 TK-13" "project-12 TK-8" "cromford TK-47"; do
  grep -qE "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z identity-release $r queued " "$H/logs/identity-release.log" \
    && ok || bad "LOG no std-log queued line for $r: $(cat "$H/logs/identity-release.log" 2>/dev/null)"
done
[ -f "$H/bin/lib/std/log.sh" ] && ok || bad "LOG the closure did not carry bin/lib/std/log.sh"
# The estate-limits gate (helper-def): the lane defines no STAMP/log/say/die.
grep -nE '^[[:space:]]*(function[[:space:]]+)?(STAMP|log|say|die)[[:space:]]*\(\)' "$H/bin/identity-release.sh" \
  && bad "LOG bin/identity-release.sh defines its own std helper" || ok

# --- R4: the second tick does nothing ----------------------------------------
W0=$(cnt "$C/ledger.writes"); G0=$(cnt "$C/gh/calls"); Q0=$(md5sum < "$H/logs/READY-QUEUE.log")
run >/dev/null
[ "$(cnt "$C/ledger.writes")" = "$W0" ] && ok || bad "R4 second tick (all four rows) wrote the ledger"
# The probe row (TK-16) reads the PR list on every tick until it posts, so the
# 0-gh-calls check runs a third tick over the release phase alone.
one_row 0
W0=$(cnt "$C/ledger.writes"); G0=$(cnt "$C/gh/calls")
run >/dev/null
[ "$(cnt "$C/ledger.writes")" = "$W0" ] && ok || bad "R4 third tick wrote the ledger"
[ "$(cnt "$C/gh/calls")" = "$G0" ] && ok || bad "R4 second tick called gh $(( $(cnt "$C/gh/calls") - G0 )) times"
[ "$(md5sum < "$H/logs/READY-QUEUE.log")" = "$Q0" ] && ok || bad "R4 queue file changed"

# --- R5: closed ticket ---------------------------------------------------------
new_case; one_row; led abandoned "project-14 TK-16" abandoned
printf '{"number":16,"state":"closed"}' > "$C/gh/issue-16.json"
run >/dev/null
[ "$(st identity-release "project-14 TK-16")" = skipped-closed ] && ok || bad "R5 row=$(st identity-release "project-14 TK-16")"
[ "$(st abandoned "project-14 TK-16")" = abandoned ] && ok || bad "R5 a closed ticket was released"
[ "$(qlines TK-16)" = 0 ] && ok || bad "R5 a closed ticket was queued"

# --- R6: open PR names the key ------------------------------------------------
new_case; one_row; led abandoned "project-14 TK-16" abandoned
printf '[{"number":21,"head":{"ref":"ticket/TK-16-r2","sha":"aaa"},"created_at":"2025-11-29T00:00:00Z"}]' > "$C/gh/pulls-open.json"
run >/dev/null
[ "$(st identity-release "project-14 TK-16")" = skipped-open-pr ] && ok || bad "R6 row=$(st identity-release "project-14 TK-16")"
[ "$(qlines TK-16)" = 0 ] && ok || bad "R6 queued with an open PR"

# --- R7: ticket/TK-160 is another ticket --------------------------------------
new_case; one_row; led abandoned "project-14 TK-16" abandoned
printf '[{"number":22,"head":{"ref":"ticket/TK-160","sha":"bbb"},"created_at":"2025-11-29T00:00:00Z"}]' > "$C/gh/pulls-open.json"
run >/dev/null
[ "$(st identity-release "project-14 TK-16")" = queued ] && ok || bad "R7 TK-160 matched TK-16: row=$(st identity-release "project-14 TK-16")"
[ "$(qlines TK-16)" = 1 ] && ok || bad "R7 not queued"

# --- R8: claim held --------------------------------------------------------------
new_case; one_row; led abandoned "project-14 TK-16" abandoned
CLAIM_RC=3 run >/dev/null
[ "$(st abandoned "project-14 TK-16")" = abandoned ] && ok || bad "R8 released without the claim"
[ "$(qlines TK-16)" = 0 ] && ok || bad "R8 queued without the claim"
[ "$(cnt "$H/logs/ALERTS.log")" = 0 ] && ok || bad "R8 ALERTS"

# --- R9: jobs outage ---------------------------------------------------------------
new_case; one_row; led abandoned "project-14 TK-16" abandoned
DOWN=1 run >/dev/null; RC=$?
[ "$RC" = 0 ] && ok || bad "R9 rc=$RC"
[ "$(cnt "$C/ledger.writes")" = 0 ] && ok || bad "R9 writes in an outage"
[ "$(qlines TK-16)" = 0 ] && ok || bad "R9 queued in an outage"
[ "$(cnt "$H/logs/ALERTS.log")" = 0 ] && ok || bad "R9 ALERTS in an outage"
[ "$(cnt "$C/gh/calls")" = 0 ] && ok || bad "R9 gh called in an outage"

# --- R10: put failure ------------------------------------------------------------
new_case; one_row; led abandoned "project-14 TK-16" abandoned
mkdir -p "$H/logs/READY-QUEUE.log"                      # a directory: the append fails
run >/dev/null
[ "$(cnt "$H/logs/ALERTS.log")" = 1 ] && ok || bad "R10 ALERTS lines=$(cnt "$H/logs/ALERTS.log")"
[ "$(st identity-release "project-14 TK-16")" = claimed ] && ok || bad "R10 row=$(st identity-release "project-14 TK-16")"

# --- R11: abandoned again after the release -----------------------------------------
new_case; one_row
led abandoned "project-14 TK-16" abandoned; led identity-release "project-14 TK-16" queued "released_at=$REL_ISO"
run >/dev/null
[ "$(st abandoned "project-14 TK-16")" = abandoned ] && ok || bad "R11 re-released"
[ "$(qlines TK-16)" = 0 ] && ok || bad "R11 re-queued"

# --- R12: dry run --------------------------------------------------------------------
new_case; led abandoned "project-14 TK-16" abandoned
OUT=$(run --dry-run)
[ "$(cnt "$C/ledger.writes")" = 0 ] && ok || bad "R12 dry run wrote the ledger"
[ "$(qlines TK-16)" = 0 ] && ok || bad "R12 dry run queued"
[ "$(printf '%s\n' "$OUT" | grep -c 'would claim')" = 4 ] && ok || bad "R12 plan lines: $OUT"
grep -q "^project-14 TK-16 would claim, release the abandoned row (abandoned), queue-put TK-16 16" <<<"$OUT" && ok || bad "R12 TK-16 plan line: $OUT"

# --- R13: the off switch, through the real lane gate --------------------------------
new_case; led abandoned "project-14 TK-16" abandoned
# lane-gate.sh came with the closure; the registry it reads is composed here.
"$SRC/bin/lanes-build.sh" --root "$SRC" --to "$H/catalog/lanes.json" >/dev/null 2>&1 || bad "R13 registry compose"
: > "$H/flags/lane-off-identity-release"
LGD=0 run >/dev/null 2>&1; RC=$?
[ "$RC" = 0 ] && ok || bad "R13 rc=$RC"
[ "$(cnt "$C/ledger.calls")" = 0 ] && ok || bad "R13 ledger read with the lane off"
[ "$(cnt "$C/gh/calls")" = 0 ] && ok || bad "R13 gh called with the lane off"
rm -f "$H/flags/lane-off-identity-release"
LGD=0 run >/dev/null 2>&1
[ "$(st identity-release "project-14 TK-16")" = queued ] && ok || bad "R13 the lane did not run with the flag gone (gate probe is vacuous)"

# --- probe cases: TK-16 released at REL_ISO, a PR after it ---------------------------
PR_NEW='{"number":20,"head":{"ref":"ticket/TK-16-r3","sha":"0123456789abcdef0123"},"created_at":"2025-11-30T12:00:00Z"}'
PR_OLD='{"number":19,"head":{"ref":"ticket/TK-16-r2","sha":"ffffffffffffffffffff"},"created_at":"2025-11-29T12:00:00Z"}'
probe_case() { # probe_case <pulls-all json> <check-runs json> <status json>
  new_case; one_row 1
  led identity-release "project-14 TK-16" queued "released_at=$REL_ISO"
  printf '%s' "$1" > "$C/gh/pulls-all.json"; printf '%s' "$2" > "$C/gh/check-runs.json"; printf '%s' "$3" > "$C/gh/status.json"
}
posts_to() { [ -f "$C/gh/posts" ] && awk -F'\t' -v n="$1" '$1==n' "$C/gh/posts" | wc -l | tr -d ' ' || echo 0; }
E2E_FAIL='{"check_runs":[{"name":"E2E (playwright)","status":"completed","conclusion":"failure"}]}'
V_OK='{"statuses":[{"context":"Vercel","state":"success"}]}'

# P1
probe_case "[$PR_OLD,$PR_NEW]" "$E2E_FAIL" "$V_OK"
run >/dev/null
LINE="TK-16 PR #20 head 0123456789ab: Vercel=success E2E=E2E (playwright):failure"
[ "$(posts_to 20)" = 1 ] && ok || bad "P1 PR posts=$(posts_to 20)"
[ "$(posts_to 9211)" = 1 ] && ok || bad "P1 #9211 posts=$(posts_to 9211)"
grep -qF "9211${TAB}$LINE  <!-- bh-10980-probe TK-16 -->" "$C/gh/posts" && ok || bad "P1 line: $(cat "$C/gh/posts")"
[ "$(st identity-release "project-14 TK-16 probe")" = posted ] && ok || bad "P1 probe row=$(st identity-release "project-14 TK-16 probe")"
[ "$(posts_to 19)" = 0 ] && ok || bad "P1 posted on the pre-release PR"
run >/dev/null
[ "$(cnt "$C/gh/posts")" = 2 ] && ok || bad "P1 second tick posted again"

# P2
probe_case "[$PR_NEW]" '{"check_runs":[{"name":"Vercel – project-14","status":"completed","conclusion":"success"},{"name":"e2e","status":"completed","conclusion":"success"}]}' '{"statuses":[]}'
run >/dev/null
grep -qF "9211${TAB}TK-16 PR #20 head 0123456789ab: Vercel=success E2E=e2e:success" "$C/gh/posts" 2>/dev/null && ok || bad "P2 line: $(cat "$C/gh/posts" 2>/dev/null)"
[ "$(st identity-release "project-14 TK-16 probe")" = posted ] && ok || bad "P2 row"

# P3
probe_case "[$PR_NEW]" '{"check_runs":[]}' '{"statuses":[{"context":"Vercel","state":"failure"}]}'
run >/dev/null
grep -qF "9211${TAB}FAIL: TK-16 PR #20 head 0123456789ab: Vercel=failure E2E=e2e:absent" "$C/gh/posts" 2>/dev/null && ok || bad "P3 line: $(cat "$C/gh/posts" 2>/dev/null)"
[ "$(cnt "$H/logs/ALERTS.log")" = 1 ] && ok || bad "P3 ALERTS=$(cnt "$H/logs/ALERTS.log")"
[ "$(st identity-release "project-14 TK-16 probe")" = posted ] && ok || bad "P3 row"

# P4: only a pre-release PR; within the deadline nothing, past it overdue once
probe_case "[$PR_OLD]" "$E2E_FAIL" "$V_OK"
run >/dev/null
[ "$(cnt "$C/gh/posts")" = 0 ] && ok || bad "P4 posted on a pre-release PR"
[ -z "$(st identity-release "project-14 TK-16 probe")" ] && ok || bad "P4 probe row inside the deadline"
NOW=$((REL_NOW + 7200)) DL=1 run >/dev/null
[ "$(st identity-release "project-14 TK-16 probe")" = overdue ] && ok || bad "P4 overdue row=$(st identity-release "project-14 TK-16 probe")"
[ "$(cnt "$H/logs/ALERTS.log")" = 1 ] && ok || bad "P4 ALERTS=$(cnt "$H/logs/ALERTS.log")"
NOW=$((REL_NOW + 9000)) DL=1 run >/dev/null
[ "$(cnt "$H/logs/ALERTS.log")" = 1 ] && ok || bad "P4 overdue alerted twice"

# P5: Vercel pending
probe_case "[$PR_NEW]" "$E2E_FAIL" '{"statuses":[{"context":"Vercel","state":"pending"}]}'
run >/dev/null
[ "$(cnt "$C/gh/posts")" = 0 ] && ok || bad "P5 posted on pending"
[ -z "$(st identity-release "project-14 TK-16 probe")" ] && ok || bad "P5 row"

# P6: E2E in progress
probe_case "[$PR_NEW]" '{"check_runs":[{"name":"e2e","status":"in_progress","conclusion":null}]}' "$V_OK"
run >/dev/null
[ "$(cnt "$C/gh/posts")" = 0 ] && ok || bad "P6 posted while E2E runs"
[ -z "$(st identity-release "project-14 TK-16 probe")" ] && ok || bad "P6 row"

# P7: the marker is already on #9211 and on the PR (a lost ledger write)
probe_case "[$PR_NEW]" "$E2E_FAIL" "$V_OK"
printf '[{"body":"old line\\n\\n<!-- bh-10980-probe TK-16 -->"}]' > "$C/gh/comments-9211.json"
cp "$C/gh/comments-9211.json" "$C/gh/comments-20.json"
run >/dev/null
[ "$(cnt "$C/gh/posts")" = 0 ] && ok || bad "P7 posted over the marker"
[ "$(st identity-release "project-14 TK-16 probe")" = posted ] && ok || bad "P7 row=$(st identity-release "project-14 TK-16 probe")"

# P8: the #9211 post fails; the next tick posts #9211 once and the PR not again
probe_case "[$PR_NEW]" "$E2E_FAIL" "$V_OK"
: > "$C/gh/fail-post-9211"
run >/dev/null
[ -z "$(st identity-release "project-14 TK-16 probe")" ] && ok || bad "P8 posted row after a failed post"
[ "$(posts_to 20)" = 1 ] && ok || bad "P8 PR posts=$(posts_to 20)"
printf '[{"body":"%s\\n\\n<!-- bh-10980-probe TK-16 -->"}]' "x" > "$C/gh/comments-20.json"
rm -f "$C/gh/fail-post-9211"
run >/dev/null
[ "$(posts_to 20)" = 1 ] && ok || bad "P8 PR posted twice"
[ "$(posts_to 9211)" = 1 ] && ok || bad "P8 #9211 posts=$(posts_to 9211)"
[ "$(st identity-release "project-14 TK-16 probe")" = posted ] && ok || bad "P8 row"

# no case made a gh call the fake does not know
UNK=$(cat "$T"/case*/gh/unknown 2>/dev/null)
[ -z "$UNK" ] && ok || bad "unknown gh calls: $UNK"

echo "identity-release.bh-10980: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
