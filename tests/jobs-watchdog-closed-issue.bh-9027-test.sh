#!/bin/bash
# tests/jobs-watchdog-closed-issue.bh-9027-test.sh — BH-9027 (the operator, comment
# 7338883401, 2026-12-02): the deferral sweep in bin/jobs-watchdog.sh reads the
# issue state before it re-queues a deferred row. A closed issue ends the row
# `skipped:issue-closed ...` in its own status, with no POST /api/queue and no
# QUEUE DEFERRAL ALERTS line. Driven through the REAL watchdog, jobs client,
# fleet-conf.sh and bin/lib/issue-state-lib.sh, with a stub `curl` (jobs API)
# and a stub `gh` (the REST issue read) on PATH. 0 network.
#
#   W1  a SKIP_CLOSED reason ends the row with no GitHub read
#   W2  a BUILD_DEFERRED row on a closed issue: one GitHub read, then ended
#       (also a BUILD_DEFERRED REFUSED box row)
#   W3  a failed row with a SKIP_CLOSED reason stays `failed`
#   W4  an open issue: re-queued with deferrals:1 and the ALERTS line, as today
#   W5  GitHub 403, SKIP_CLOSED=0, key TK-3583-r2, a board project and a
#       SKIP_ACTOR refusal on an open issue: each re-queued as today; the
#       switch and the non-matching keys make no GitHub read
#   W6  a row whose reason already reads skipped:issue-closed is not touched
#   W7  the PATCH fails: no POST, no latch, a retry LOG line, count 0; the next
#       tick ends it
#   W8  the scan line counts the ended rows; a latched row costs no GitHub read
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/jobs-watchdog-closed-issue.bh-9027-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
mkdir -p "$T/logs" "$T/locks" "$T/state" "$T/env" "$T/flags" "$T/fakebin"
{ ( cd "$DIR" && scratch_install_closure bin/jobs-watchdog.sh "$T" \
    && scratch_install_closure bin/jobs-client.sh "$T" \
    && scratch_install_closure bin/lib/issue-state-lib.sh "$T" \
    && scratch_install_closure bin/fleet-conf.sh "$T" ); } >/dev/null \
  || { echo "FAIL: closure of bin/jobs-watchdog.sh"; exit 1; }
for f in bin/jobs-client.sh bin/lib/issue-state-lib.sh bin/lib/gh-rest.sh bin/fleet-conf.sh; do
  [ -f "$T/$f" ] || { echo "FAIL: the closure has no $f"; exit 1; }
done
# No App identity in the scratch tree: the gh stub below answers on any token.
rm -f "$T/bin/lib/gh-app-auth.sh"
printf '#!/bin/bash\nexit 0\n' > "$T/bin/lane-alert.sh"; chmod +x "$T/bin/lane-alert.sh"
: > "$T/env/global.env"
cat > "$T/fleet.conf" <<'CONF'
# <project> <repo> <prod> <board-api-prefix> <offset> [box] [ip]
project-6-os  example-org/project-6  https://mk.example     -           9 box-1 192.0.2.9
bproj         example-org/bproj    https://bproj.example  /api/board  2 box-1 192.0.2.2
CONF
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

# The jobs API. PATCH /api/queue answers 404 with PATCH_MODE=fail.
cat > "$T/fakebin/curl" <<'EOF'
#!/bin/bash
URL="${!#}"; BODY=""; METHOD=GET
while [ $# -gt 0 ]; do
  case "$1" in -X) METHOD="$2"; shift 2;; --data-binary) BODY="$2"; shift 2;; *) shift;; esac
done
case "$BODY" in @*) BODY=$(cat "${BODY#@}" 2>/dev/null) ;; esac
[ -n "${REQ_SINK:-}" ] && printf '%s %s %s\n' "$METHOD" "$URL" "$BODY" >> "$REQ_SINK"
case "$METHOD $URL" in
  *"/api/jobs?status=running"*)  printf '{"jobs":[]}\n200\n' ;;
  *"/api/queue?status=claimed"*) printf '{"queue":[]}\n200\n' ;;
  *"/api/queue?status=done"*)    cat "${QUEUE_DONE_JSON:-/dev/null}"; printf '\n200\n' ;;
  *"/api/queue?status=failed"*)  cat "${QUEUE_FAILED_JSON:-/dev/null}"; printf '\n200\n' ;;
  "PATCH "*/api/queue)
    if [ "${PATCH_MODE:-ok}" = ok ]; then printf '{"ok":true}\n200\n'
    else printf '{"error":"not found"}\n404\n'; fi ;;
  "POST "*/api/queue)            printf '{"queued":{"status":"queued"},"duplicate":false}\n201\n' ;;
  *) printf '{}\n404\n' ;;
esac
EOF
chmod +x "$T/fakebin/curl"

# The GitHub REST read (gh api -i -X GET repos/<o>/<r>/issues/<n>). An issue in
# CLOSED_ISSUES answers closed, any other open; GH_MODE=fail answers 403.
cat > "$T/fakebin/gh" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "${GH_SINK:-/dev/null}"
case "$*" in
  *"api -i -X GET repos/"*"/issues/"*)
    [ "${GH_MODE:-ok}" = ok ] || { printf 'HTTP/1.1 403 Forbidden\r\n\r\n{"message":"rate limit"}\n'; exit 1; }
    n=$(printf '%s' "$*" | sed -nE 's#.*/issues/([0-9]+).*#\1#p')
    st=open; case " ${CLOSED_ISSUES:-} " in *" $n "*) st=closed ;; esac
    printf 'HTTP/1.1 200 OK\r\n\r\n{"number":%s,"state":"%s","labels":[]}\n' "$n" "$st" ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$T/fakebin/gh"

row() { # row <project> <key> <status> <reason>
  jq -nc --arg p "$1" --arg k "$2" --arg s "$3" --arg r "$4" \
    '{project:$p,ticket_key:$k,status:$s,target:"fly",attempt:0,reason:$r,meta:"{\"deferrals\":0}"}'
}
SC3583="BUILD_REFUSED SKIP_CLOSED #3583 — issue is CLOSED on example-org/project-6; nothing enqueued, nothing built"
SC40="BUILD_REFUSED SKIP_CLOSED #40 — issue is CLOSED on example-org/project-6; nothing enqueued, nothing built"
{
  echo '{"queue":['
  row project-6-os TK-3583 done "$SC3583"; echo ,                              # W1
  row project-6-os TK-10 done "BUILD_DEFERRED overlap with TK-9 on bin/x.sh"; echo ,   # W2
  row project-6-os TK-11 done "BUILD_DEFERRED REFUSED box fly-3 build 1 :: busy"; echo ,  # W2 (c)
  row project-6-os TK-20 done "BUILD_DEFERRED slots"; echo ,                   # W4
  row project-6-os TK-21 done "BUILD_REFUSED SKIP_ACTOR bob is not allowed"; echo ,  # W5
  row project-6-os TK-3583-r2 done "BUILD_DEFERRED slots"; echo ,              # W5
  row bproj BP-5 done "BUILD_DEFERRED slots"; echo ,                           # W5
  row project-6-os TK-3 done "skipped:issue-closed #3 on example-org/project-6 — the issue is closed; not re-queued"  # W6
  echo ']}'
} > "$T/qd.json"
{ echo '{"queue":['; row project-6-os TK-40 failed "$SC40"; echo ']}'; } > "$T/qf.json"
jq -e '.queue | length == 8' "$T/qd.json" >/dev/null && jq -e '.queue | length == 1' "$T/qf.json" >/dev/null \
  || { echo "FAIL: fixture"; exit 1; }
CLOSED="3583 10 11 40 5 3"

run_wd() { # run_wd [VAR=value...]
  ( export PATH="$T/fakebin:$PATH" HARNESS="$T" HARNESS_SECRET=test-secret \
           JOBS_URL=https://jobs.invalid REQ_SINK="$T/req.log" GH_SINK="$T/gh.log" \
           QUEUE_DONE_JSON="$T/qd.json" QUEUE_FAILED_JSON="$T/qf.json" \
           FLEET_CONF="$T/fleet.conf" REGISTRY_SOURCE=file CLOSED_ISSUES="$CLOSED"
    env "$@" bash "$T/bin/jobs-watchdog.sh" >/dev/null 2>&1 )
}
fresh() { rm -f "$T/req.log" "$T/gh.log" "$T/logs/ALERTS.log" "$T/logs/jobs-watchdog.log" "$T/state/jobs-watchdog-deferred.txt"; }
queued()  { grep '^POST .*/api/queue ' "$T/req.log" 2>/dev/null | cut -d' ' -f3- | jq -r '.key' 2>/dev/null; }
queued_meta() { grep '^POST .*/api/queue ' "$T/req.log" 2>/dev/null | cut -d' ' -f3- | jq -c --arg k "$1" 'select(.key == $k) | .meta' 2>/dev/null; }
patch_for() { grep '^PATCH .*/api/queue ' "$T/req.log" 2>/dev/null | cut -d' ' -f3- | jq -c --arg k "$1" 'select(.key == $k)' 2>/dev/null; }
gh_reads() { cat "$T/gh.log" 2>/dev/null | grep -c "issues/$1\$"; }
gh_total() { cat "$T/gh.log" 2>/dev/null | grep -c .; }
alerts_for() { cat "$T/logs/ALERTS.log" 2>/dev/null | grep -c "QUEUE DEFERRAL.*project-6-os/$1 "; }
scanline() { grep ' scan: ' "$T/logs/jobs-watchdog.log" 2>/dev/null | tail -1; }
is_q() { grep -qxF "$1" <<<"$(queued)"; }

# --- one tick: W1 W2 W3 W4 W5(open, r2, board) W6 W8 -------------------------
fresh
run_wd
# W1
P=$(patch_for TK-3583)
[ "$(jq -r .status <<<"$P")" = done ] && ok || bad "W1 TK-3583 not PATCHed done: $P"
[ "$(jq -r .reason <<<"$P")" = "skipped:issue-closed #3583 — issue is CLOSED on example-org/project-6; nothing enqueued, nothing built" ] \
  && ok || bad "W1 TK-3583 reason: $(jq -r .reason <<<"$P")"
is_q TK-3583 && bad "W1 TK-3583 was re-queued" || ok
[ "$(gh_reads 3583)" = 0 ] && ok || bad "W1 a SKIP_CLOSED reason made a GitHub read: $(cat "$T/gh.log" 2>/dev/null)"
[ "$(alerts_for TK-3583)" = 0 ] && ok || bad "W1 TK-3583 wrote a QUEUE DEFERRAL ALERTS line"
grep -q "queue-defer-closed project-6-os/TK-3583: skipped:issue-closed #3583" "$T/logs/jobs-watchdog.log" 2>/dev/null \
  && ok || bad "W1 no queue-defer-closed LOG line"
# W2
P=$(patch_for TK-10)
[ "$(jq -r .reason <<<"$P")" = "skipped:issue-closed #10 on example-org/project-6 — the issue is closed; not re-queued" ] \
  && ok || bad "W2 TK-10 reason: $P"
[ "$(jq -r .status <<<"$P")" = done ] && ok || bad "W2 TK-10 status: $P"
[ "$(gh_reads 10)" = 1 ] && ok || bad "W2 TK-10 expected one GitHub read, got $(gh_reads 10)"
grep -q 'api -i -X GET repos/example-org/project-6/issues/10$' "$T/gh.log" 2>/dev/null \
  && ok || bad "W2 the read is not the REST issue read on the fleet.conf repo: $(cat "$T/gh.log" 2>/dev/null)"
is_q TK-10 && bad "W2 TK-10 was re-queued" || ok
[ "$(alerts_for TK-10)" = 0 ] && ok || bad "W2 TK-10 wrote an ALERTS line"
P=$(patch_for TK-11)
jq -r .reason <<<"$P" | grep -q '^skipped:issue-closed #11 on example-org/project-6' \
  && ok || bad "W2 TK-11 (BUILD_DEFERRED REFUSED box) not ended: $P"
is_q TK-11 && bad "W2 TK-11 was re-queued" || ok
# W3
P=$(patch_for TK-40)
[ "$(jq -r .status <<<"$P")" = failed ] && ok || bad "W3 the failed row did not keep status failed: $P"
jq -r .reason <<<"$P" | grep -q '^skipped:issue-closed #40 ' && ok || bad "W3 TK-40 reason: $P"
is_q TK-40 && bad "W3 TK-40 was re-queued" || ok
# W4
is_q TK-20 && ok || bad "W4 an open issue was not re-queued: $(queued)"
[ "$(jq -r 'fromjson? // . | .deferrals' <<<"$(queued_meta TK-20)")" = 1 ] && ok || bad "W4 TK-20 meta: $(queued_meta TK-20)"
[ "$(alerts_for TK-20)" = 1 ] && ok || bad "W4 TK-20 has no QUEUE DEFERRAL REQUEUED line"
[ -z "$(patch_for TK-20)" ] && ok || bad "W4 an open issue was PATCHed"
# W5 (same tick): SKIP_ACTOR on open, a suffixed key, a board project
for k in TK-21 TK-3583-r2 BP-5; do is_q "$k" && ok || bad "W5 $k lost today's requeue: $(queued)"; done
[ -z "$(patch_for TK-3583-r2)$(patch_for BP-5)" ] && ok || bad "W5 a non-matching key was ended"
[ "$(gh_reads 5)" = 0 ] && ok || bad "W5 a board project made a GitHub read"
# 3583 was never read: not by TK-3583 (reason arm) and not by TK-3583-r2 (no match).
[ "$(gh_total)" = 4 ] && ok || bad "W5 expected 4 GitHub reads (10 11 20 21), got: $(cat "$T/gh.log" 2>/dev/null)"
# W6
[ -z "$(patch_for TK-3)" ] && ok || bad "W6 an ended row was PATCHed again"
is_q TK-3 && bad "W6 an ended row was re-queued" || ok
[ "$(gh_reads 3)" = 0 ] && ok || bad "W6 an ended row made a GitHub read"
# W8
grep -q ', 4 closed-issue row(s) ended skipped:issue-closed' <<<"$(scanline)" \
  && ok || bad "W8 the scan line count: $(scanline)"
grep -q ', 0 call-guard review row(s) held terminal, 4 closed-issue' <<<"$(scanline)" \
  && ok || bad "W8 the clause is not right after held terminal: $(scanline)"
grep -qi 'refused' <<<"$(grep '^PATCH ' "$T/req.log" | cut -d' ' -f3- | jq -r .reason)" \
  && bad "W8 a written reason carries 'refused'" || ok

# --- W8: a second tick; the latched rows make no GitHub read ----------------
rm -f "$T/req.log" "$T/gh.log"
run_wd
[ "$(gh_reads 20)" = 0 ] && ok || bad "W8 a latched row (TK-20#d1) made a GitHub read"
[ "$(gh_reads 21)" = 0 ] && ok || bad "W8 a latched row (TK-21#d1) made a GitHub read"

# --- W5: GitHub fails -> requeue as today -----------------------------------
fresh
run_wd GH_MODE=fail
for k in TK-10 TK-11 TK-20; do is_q "$k" && ok || bad "W5 GitHub 403: $k was not re-queued: $(queued)"; done
[ -z "$(patch_for TK-10)" ] && ok || bad "W5 GitHub 403: TK-10 was ended"
[ -n "$(patch_for TK-3583)" ] && ok || bad "W5 GitHub 403: the SKIP_CLOSED reason row was not ended"

# --- W5: SKIP_CLOSED=0 -> no GitHub read, requeue ---------------------------
fresh
run_wd SKIP_CLOSED=0
[ "$(gh_total)" = 0 ] && ok || bad "W5 SKIP_CLOSED=0 made a GitHub read: $(cat "$T/gh.log" 2>/dev/null)"
is_q TK-10 && ok || bad "W5 SKIP_CLOSED=0: TK-10 not re-queued"
fresh
touch "$T/flags/skip-closed-off"
run_wd
rm -f "$T/flags/skip-closed-off"
[ "$(gh_total)" = 0 ] && ok || bad "W5 flags/skip-closed-off made a GitHub read"
is_q TK-10 && ok || bad "W5 skip-closed-off: TK-10 not re-queued"

# --- W7: the PATCH fails -> not re-queued, not latched, not counted ---------
fresh
run_wd PATCH_MODE=fail
for k in TK-3583 TK-10 TK-40; do is_q "$k" && bad "W7 $k was re-queued after a failed PATCH" || ok; done
grep -q "queue-defer-closed-retry project-6-os/TK-10: queue_done failed" "$T/logs/jobs-watchdog.log" 2>/dev/null \
  && ok || bad "W7 no retry LOG line"
grep -q 'project-6-os/TK-10#' "$T/state/jobs-watchdog-deferred.txt" 2>/dev/null && bad "W7 TK-10 was latched" || ok
grep -q ', 0 closed-issue row(s) ended skipped:issue-closed' <<<"$(scanline)" \
  && ok || bad "W7 a failed PATCH was counted: $(scanline)"
rm -f "$T/req.log"
run_wd
[ -n "$(patch_for TK-10)" ] && ok || bad "W7 the next tick did not end TK-10"
grep -q ', 4 closed-issue row(s) ended skipped:issue-closed' <<<"$(scanline)" \
  && ok || bad "W7 the next tick count: $(scanline)"

echo "jobs-watchdog-closed-issue (BH-9027): $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
