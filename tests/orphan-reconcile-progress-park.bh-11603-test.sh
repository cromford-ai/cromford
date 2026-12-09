#!/bin/bash
# tests/orphan-reconcile-progress-park.bh-11603-test.sh — BH-11603 item 5, one
# retry owner: bin/orphan-reconcile.sh, in both modes (the triage-tick
# reconcile and the stranded-ticket watch, --stranded), does not re-offer or
# launch a key whose queue row is `failed` with a pool park reason
# (`gate-retry park: … — parked, not requeued`, BH-11583 slice 2a;
# `no-milestone park: … — parked, not requeued`, slice 2b). It reports the key:
# one `skip :: the pool parked it` log line and `<KEY>:progress-parked` in the
# run's skipped= list.
#
#   O1  failed, gate-retry park                     -> progress-parked
#   O2  failed, no-milestone park                   -> progress-parked
#   O2b failed, no-milestone park with no suffix     -> progress-parked
#   O3  queued, gate-retry park (a person requeued) -> launched as today
#   O4  failed, deferred 3 times                    -> launched as today
#   O5  failed, ABANDONED by an operator            -> launched as today
#   O6  failed, spawn cap / hold "pool row parked"  -> launched as today
#   O7  failed, `park` inside a word                -> launched as today
#   O8  done, already merged                        -> superseded (unchanged)
#   O9  queue unreachable                           -> launched (fail open)
#   O10 O1 in --stranded mode: no queue_put, skipped=…:progress-parked, one
#       log line, no .reoffers ledger line, no .needs-human marker
#
# The rig is tests/stranded-watch.bh-5967-test.sh's: the real script against a
# scratch HARNESS, gh and curl PATH shims (no network). Run from anywhere
# (exit 0 = pass).
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq      >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v python3 >/dev/null || { echo "python3 missing — skipping"; exit 0; }
# ONE clock read for the file (bin/test-determinism-lint.sh).
NOW=$(date -u +%s)

H="$T/h"
mkdir -p "$H/bin/lib" "$H/logs" "$H/state" "$H/locks" "$H/flags" "$H/env" \
         "$H/prompts" "$H/builds" "$H/fixture/rows" "$T/fakebin"
export HARNESS="$H"
P=project-5
for L in bin/orphan-reconcile.sh bin/jobs-client.sh bin/lib/preplan-lib.sh bin/lib/gh-budget.sh bin/lib/hold.sh \
         bin/lib/closeout-overdue.sh bin/lib/gh-rest.sh bin/lib/gh-rest-var.sh bin/lib/gh-rest-list.sh bin/fleet-conf.sh; do
  ( cd "$DIR" && scratch_install_closure "$L" "$H" ) >/dev/null || { echo "setup: could not install $L"; exit 1; }
done
for L in $(cd "$DIR" && printf '%s ' bin/lib/jobs/*.sh); do
  ( cd "$DIR" && scratch_install_closure "$L" "$H" ) >/dev/null || { echo "setup: could not install $L"; exit 1; }
done
export FLEET_CONF="$DIR/fleet.conf"
echo 'setsid /root/harness/bin/run-build.sh project-5 <issue-number> TK-<issue-number> > x' > "$H/prompts/$P.md"
printf 'HARNESS_SECRET=fixture-secret\nJOBS_URL=https://jobs.test\n' > "$H/env/global.env"
printf '%s\n' '#!/bin/bash' 'printf "%s\n" "$*" >> "$HARNESS/launches.log"' > "$H/bin/run-build.sh"
printf '%s\n' '#!/bin/bash' 'printf "%s\n" "$*" >> "$HARNESS/alerts-called.log"' > "$H/bin/lane-alert.sh"
printf '%s\n' '#!/bin/bash' 'printf "%s\n" "$*" >> "$HARNESS/needs-human.log"' 'exit 0' > "$H/bin/needs-human-hold.sh"
chmod +x "$H/bin/"*.sh

cat > "$T/fakebin/gh" <<'SH'
ARGS="$*"
SEND() { printf 'HTTP/2 %s\r\nserver: x\r\n\r\n%s' "$1" "$2"; exit 0; }
PAGE=$(printf '%s' "$ARGS" | sed -nE 's/.*page=([0-9]+).*/\1/p'); PAGE="${PAGE:-1}"
[ "$PAGE" = 1 ] || SEND 200 '[]'
case "$ARGS" in
  "api repos/example-org/project-5 -q .id") echo 1; exit 0 ;;
  *"api rate_limit"*) exit 1 ;;
  *"/issues/"*"/comments"*) SEND 200 '[]' ;;
  *"/pulls"*) SEND 200 '[]' ;;
  *"/issues"*"state=all"*)
    SEND 200 "$(jq -c '[ .[] | {number, state:"open", closed_at:null} ]' "$HARNESS/fixture/open.json")" ;;
  *"/issues"*)
    SEND 200 "$(jq -c '[ .[] | {number, title, body, comments:0, updated_at:.updatedAt} ]' "$HARNESS/fixture/open.json")" ;;
  *) exit 1 ;;
esac
SH
# curl: the jobs list, THIS key's queue row from fixture/rows/<KEY> (status TAB
# reason; absent = no row; the word `unreachable` = HTTP 500), every POST to
# /api/queue recorded.
cat > "$T/fakebin/curl" <<'SH'
URL="${!#}"; METHOD=GET; BODY=""
prev=""
for a in "$@"; do
  [ "$prev" = -X ] && METHOD="$a"
  [ "$prev" = --data-binary ] && BODY="$a"
  prev="$a"
done
case "$BODY" in @*) BODY=$(cat "${BODY#@}" 2>/dev/null) ;; esac
case "$METHOD $URL" in
  "POST "*/api/queue*) printf '%s\n' "$BODY" >> "$HARNESS/queue-posts.log"; printf '{"ok":true}\n200\n' ;;
  "GET "*/api/queue*"key="*)
    k=$(printf '%s' "$URL" | sed -nE 's/.*key=([^&]+).*/\1/p')
    f="$HARNESS/fixture/rows/$k"
    if [ ! -f "$f" ]; then printf '{"queue":[]}\n200\n'
    elif [ "$(cat "$f")" = unreachable ]; then printf '{"error":"fixture outage"}\n500\n'
    else
      IFS=$'\t' read -r st why < "$f"
      printf '%s\n200\n' "$(jq -nc --arg k "$k" --arg s "$st" --arg r "$why" '{queue:[{project:"project-5",ticket_key:$k,status:$s,reason:$r}]}')"
    fi ;;
  "GET "*/api/queue*) printf '{"queue":[]}\n200\n' ;;
  "GET "*/api/jobs*) printf '%s\n200\n' "$(cat "$HARNESS/fixture/jobs.json")" ;;
  "GET "*/api/ledger*) printf '{"error":"not found"}\n404\n' ;;
  *) printf '{"ok":true}\n200\n' ;;
esac
SH
chmod +x "$T/fakebin/gh" "$T/fakebin/curl"
export PATH="$T/fakebin:$PATH"

ISO() { date -u -d "@$(( NOW - $1 ))" '+%Y-%m-%dT%H:%M:%SZ'; }
GATE_WHY="gate-retry park: the pre-PR gate could not run on 2 gate-only tries in a row with no new progress (same work 0123456789abcdef, tree 0123456789ab, completed test files 3/40) — step=builder gate cause=no-progress — parked, not requeued"
NOMS_WHY="no-milestone park: 2 capped rounds in a row added no milestone (last: step 2/5) — parked, not requeued"
# row <n> <status> <reason>
row() { printf '%s\t%s\n' "$2" "$3" > "$H/fixture/rows/TK-$1"; }
seed() { # seed <n>... -> the open board and one failed build job per ticket
  local n o="" j=""
  for n in "$@"; do
    o="${o:+$o,}{\"number\":$n,\"title\":\"TK-$n fixture\",\"body\":\"## Scope\",\"updatedAt\":\"$(ISO 86400)\"}"
    j="${j:+$j,}{\"id\":\"build-project-5-TK-$n-0\",\"ticket_id\":\"TK-$n\",\"kind\":\"build\",\"status\":\"failed\",\"updated_at\":\"$(ISO 9000)\",\"meta\":\"{\\\"ticket_id\\\":\\\"$n\\\"}\"}"
  done
  printf '[%s]\n' "$o" > "$H/fixture/open.json"
  printf '{"jobs":[%s]}\n' "$j" > "$H/fixture/jobs.json"
}
reset() {
  scratch_rm "$H/state"; scratch_rm "$H/logs"; scratch_rm "$H/builds"; scratch_rm "$H/fixture/rows"
  mkdir -p "$H/state" "$H/logs" "$H/builds" "$H/fixture/rows"
  rm -f "$H/launches.log" "$H/queue-posts.log" "$H/needs-human.log" "$H/alerts-called.log"
}
launched() { grep -qx "project-5 $1 TK-$1" "$H/launches.log" 2>/dev/null; }
summary() { grep -o "$1: open=.*" "$H/logs/$P.log" | tail -1; }

# ── O1-O9: the triage-tick reconcile ────────────────────────────────────────
reset
seed 101 102 103 104 105 106 107 108 109 110 111
row 101 failed "$GATE_WHY"
row 102 failed "$NOMS_WHY"
row 103 queued "$GATE_WHY"
row 104 failed "deferred 3 times (BUILD_DEFERRED After: TK-5 in flight) — parked for the blocked-resolver"
row 105 failed "ABANDONED by an operator (job j9): the pool does not requeue it"
row 106 failed "spawn cap: 6 spawns in 24h — deferred to a human"
row 107 failed "parking lot copy fix: RESULT FAILED, not requeued"
row 108 done   "ticket TK-108 already merged via https://github.com/example-org/project-5/pull/9, park is stale, nothing rebuilt"
echo unreachable > "$H/fixture/rows/TK-109"
row 110 failed "ticket 110 is held — pool row parked, not retried"
row 111 failed "no-milestone park: 2 capped rounds in a row added no milestone"
ORPHAN_GRACE_MIN=0 "$H/bin/orphan-reconcile.sh" "$P" 2>/dev/null
SUM=$(summary reconcile)
launched 101 && bad "O1: a gate-retry park row must not be launched: $SUM" || ok
grep -q 'TK-101:progress-parked' <<<"$SUM" && ok || bad "O1: skipped= names TK-101:progress-parked: $SUM"
grep -q 'reconcile: TK-101 (issue #101) skip :: the pool parked it (gate-retry park: the pre-PR gate could not run' "$H/logs/$P.log" && ok \
  || bad "O1: one skip line names the key and the park: $(grep TK-101 "$H/logs/$P.log")"
[ "$(grep -c 'TK-101 (issue #101) skip :: the pool parked it' "$H/logs/$P.log")" = 1 ] && ok || bad "O1: exactly one skip line for TK-101"
launched 102 && bad "O2: a no-milestone park row must not be launched: $SUM" || ok
grep -q 'TK-102:progress-parked' <<<"$SUM" && ok || bad "O2: skipped= names TK-102:progress-parked: $SUM"
launched 111 && bad "O2b: a no-milestone park with no suffix must not be launched: $SUM" || ok
grep -q 'TK-111:progress-parked' <<<"$SUM" && ok || bad "O2b: the prefix alone is a park: $SUM"
launched 103 && ok || bad "O3: a queued row with a park reason (a person requeued it) launches as today: $SUM"
launched 104 && ok || bad "O4: a deferred row launches as today: $SUM"
launched 105 && ok || bad "O5: an operator abandon launches as today: $SUM"
launched 106 && ok || bad "O6: a spawn-cap row launches as today: $SUM"
launched 110 && ok || bad "O6b: a hold park ('pool row parked, not retried') launches as today: $SUM"
launched 107 && ok || bad "O7: 'park' inside a word is no pool park: $SUM"
launched 108 && bad "O8: an already-merged row stays superseded" || ok
grep -q 'TK-108:superseded' <<<"$SUM" && ok || bad "O8: skipped= still names TK-108:superseded: $SUM"
launched 109 && ok || bad "O9: an unreachable queue launches as today (fail open): $SUM"
grep -qE 'TK-10[3-7]:progress-parked|TK-109:progress-parked|TK-110:progress-parked' <<<"$SUM" && bad "O3-O9: only the two parks are progress-parked: $SUM" || ok

# ── O10: the stranded-ticket watch ──────────────────────────────────────────
reset
seed 101 104
row 101 failed "$GATE_WHY"
row 104 failed "deferred 3 times (BUILD_DEFERRED After: TK-5 in flight) — parked for the blocked-resolver"
"$H/bin/orphan-reconcile.sh" --stranded "$P" 2>/dev/null
SUM=$(summary stranded-watch)
grep -q '"key":"TK-101"' "$H/queue-posts.log" 2>/dev/null && bad "O10: THE POINT: a parked key gets no fresh queue row: $(cat "$H/queue-posts.log")" || ok
grep -q '"key":"TK-104"' "$H/queue-posts.log" 2>/dev/null && ok || bad "O10: the deferred key is still re-offered (control): $SUM"
grep -q 'TK-101:progress-parked' <<<"$SUM" && ok || bad "O10: skipped= names TK-101:progress-parked: $SUM"
[ "$(grep -c 'stranded: TK-101 (issue #101) skip :: the pool parked it (gate-retry park:' "$H/logs/$P.log")" = 1 ] && ok \
  || bad "O10: one stranded skip line: $(grep TK-101 "$H/logs/$P.log")"
[ ! -e "$H/state/stranded-watch/$P/TK-101.reoffers" ] && ok || bad "O10: no re-offer ledger line for the parked key"
[ ! -e "$H/state/stranded-watch/$P/TK-101.needs-human" ] && ok || bad "O10: no NEEDS_HUMAN marker for the parked key"
grep -q 'TK-101' "$H/needs-human.log" 2>/dev/null && bad "O10: no needs-human hold for the parked key" || ok
[ ! -s "$H/launches.log" ] && ok || bad "O10: the watch starts no build: $(cat "$H/launches.log")"

echo "orphan-reconcile-progress-park: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
