#!/bin/bash
# hub-load: bin/lead-enqueue.sh is a CLI that sources bin/jobs-client.sh for vd_standing and setting_get; this suite drives it end to end
# tests/lead-enqueue.bh-11601-test.sh — BH-11601: a cleared lead PR has a way
# into a parallel merge queue. Two parts (the hold-comment text is slice C1):
#   E*  bin/lead-enqueue.sh <slug> <pr> <head> [--dry-run], driven as a CLI in a
#       scratch harness: gates, then the REAL qp_enqueue_step (scopes PUT), then
#       the merge-queue label, in that order.
#   P*  bin/lib/queue-scopes-missing.sh qsm_check, the pipeline-health check
#       that pages on a labelled PR with no scopes ledger row for its head.
# Fakes, no network: a `curl` stub is the fake Mergify (PUT to mergify.test)
# and the fake jobs worker (jobs.invalid: verdicts, settings); a `gh` stub is
# the fake GitHub (REST reads through tests/lib/rest-emit.sh, the label POST).
# Every case has its own scratch dir. The clock is passed in (NOW).
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/lead-enqueue.bh-11601-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $*"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
unset GH_TOKEN GH_ADMIN_TOKEN _GHAA_DEFAULT_TOK JOB_ID JOB_PHASE_ID MERGIFY_CI_KEY

SLUG=example-org/fixture-repo
HA=$(printf 'a%.0s' $(seq 40)); HB=$(printf 'b%.0s' $(seq 40))
NOW0=1800000000

# ── the template harness: the closures of the three entry points ────────────
TPL="$T/tpl"
mkdir -p "$TPL/env" "$TPL/logs" "$TPL/state" "$TPL/config/mergify/repos" "$T/fakebin" || exit 1
scratch_install_closure bin/lead-enqueue.sh "$TPL" >/dev/null || exit 1
scratch_install_closure bin/jobs-client.sh "$TPL" >/dev/null || exit 1
scratch_install_closure bin/lib/queue-scopes-missing.sh "$TPL" >/dev/null || exit 1
: > "$TPL/env/global.env"
printf 'slug=%s\nqueue_mode=parallel\n' "$SLUG" > "$TPL/config/mergify/repos/fixture-repo.conf"
cp "$DIR/tests/lib/rest-emit.sh" "$T/fakebin/restpr" && chmod +x "$T/fakebin/restpr" || exit 1

# The fake GitHub. $LE_FX/pr-<n>: `<STATE> <head>` (absent: OPEN $HA);
# $LE_FX/pr-fail: the pulls read answers 502; $LE_FX/issues.json: the labelled
# list (absent: []); $LE_FX/issues-fail: 502; $LE_FX/label-fail: the POST fails.
cat > "$T/fakebin/gh" <<EOF
#!/bin/bash
a="\$*"
printf '%s\n' "\$a" >> "\$LE_FX/gh-calls"
case "\$a" in
  "api -i -X GET repos/$SLUG/issues?labels=merge-queue&state=open&per_page=100"*)
    [ -f "\$LE_FX/issues-fail" ] && { restpr --raw 502 '{"message":"fixture outage"}'; exit 0; }
    restpr --raw 200 "\$(cat "\$LE_FX/issues.json" 2>/dev/null || echo '[]')" ;;
  "api -i -X GET repos/$SLUG/pulls/"*/files*) restpr --raw 200 '[]' ;;
  "api -i -X GET repos/$SLUG/pulls/"*)
    n=\${a##*/pulls/}; n=\${n%% *}
    [ -f "\$LE_FX/pr-fail" ] || [ -f "\$LE_FX/pr-fail-\$n" ] && { restpr --raw 502 '{"message":"fixture outage"}'; exit 0; }
    read -r st sha < "\$LE_FX/pr-\$n" 2>/dev/null || { st=OPEN; sha=$HA; }
    restpr "\$st" "\$sha" ticket/fixture-\$n main "\$(cat "\$LE_FX/labels-\$n" 2>/dev/null)" ;;
  "api -i -X GET repos/$SLUG/commits/"*"/check-runs"*) restpr --raw 200 '{"check_runs":[]}' ;;
  "api -i -X POST repos/$SLUG/issues/"*"/labels"*)
    [ -f "\$LE_FX/label-fail" ] && { restpr --raw 422 '{"message":"fixture label refusal"}'; exit 0; }
    n=\${a#*/issues/}; n=\${n%%/*}
    l=\${a##*labels[]=}; l=\${l%% *}
    printf 'LABEL %s %s\n' "\$n" "\$l" >> "\$LE_FX/calls"
    # Mergify takes the PR and puts its own label on: since BH-11923 the tool
    # says QUEUED only after that.
    printf '%s,queued' "\$l" > "\$LE_FX/labels-\$n"
    restpr --raw 200 '[{"name":"merge-queue"}]' ;;
  *) exit 1 ;;
esac
exit 0
EOF
# The fake Mergify and the fake jobs worker. $LE_FX/put-code (absent: 200);
# $LE_FX/verdict: the /api/verdicts answer (`down` = HTTP 500); $LE_FX/lanes and
# $LE_FX/mode: the settings rows (absent: on, enforce). Any other host: exit 7.
cat > "$T/fakebin/curl" <<'EOF'
#!/bin/bash
M=GET; URL=""
for a in "$@"; do case "$a" in https://*) URL="$a" ;; esac; done
while [ $# -gt 0 ]; do case "$1" in -X) M="$2"; shift 2 ;; *) shift ;; esac; done
case "$M $URL" in
  "PUT https://mergify.test/v1/repos/"*"/scopes")
    cat > /dev/null
    sha=${URL%/scopes}; sha=${sha##*/}
    printf 'PUT %s\n' "$sha" >> "$LE_FX/calls"
    printf '%s' "$(cat "$LE_FX/put-code" 2>/dev/null || echo 200)" ;;
  "GET https://jobs.invalid/api/verdicts?"*)
    v=$(cat "$LE_FX/verdict" 2>/dev/null || echo '{"standing":null}')
    if [ "$v" = down ]; then printf '{"error":"fixture outage"}\n500\n'; else printf '%s\n200\n' "$v"; fi ;;
  "GET https://jobs.invalid/api/settings/queue_partition.lanes")
    printf '{"setting":{"value":"%s"}}\n200\n' "$(cat "$LE_FX/lanes" 2>/dev/null || echo on)" ;;
  "GET https://jobs.invalid/api/settings/queue_partition.mode")
    printf '{"setting":{"value":"%s"}}\n200\n' "$(cat "$LE_FX/mode" 2>/dev/null || echo enforce)" ;;
  "GET https://jobs.invalid/"*) printf '{"error":"not found"}\n404\n' ;;
  *) exit 7 ;;
esac
exit 0
EOF
printf '#!/bin/bash\necho "wget $*" >> "$LE_FX/calls"; exit 1\n' > "$T/fakebin/wget"
chmod +x "$T/fakebin/gh" "$T/fakebin/curl" "$T/fakebin/wget"

verdict() { # verdict <case> <MERGE|MERGE-WITH-NOTES|BLOCK|none|down>
  case "$2" in
    none) echo '{"standing":null}' ;;
    down) echo down ;;
    *) jq -nc --arg v "$2" '{standing:{verdict:$v,source:"lead",id:11601,created_at:"2026-12-11T00:00:00Z",report_url:null,reviewer:"fixture-lead"}}' ;;
  esac > "$T/$1/fx/verdict"
}
# note <case> <n> <head> <kind> — the ready-why note, written by the REAL writer.
note() {
  ( export HARNESS="$T/$1/h"
    # shellcheck source=bin/lib/merge-conductor-lib.sh
    . "$HARNESS/bin/lib/merge-conductor-lib.sh" >/dev/null 2>&1 || exit 1
    mc_ready_why "$SLUG#$2" "$3" "$4" "lead PR cleared on ${3:0:12} but NOT enqueued (fixture)" logged ) \
    || bad "fixture: mc_ready_why did not run for $1"
}
# mk <case> — a fresh harness: a cleared lead PR #7 on head $HA (MERGE, ready-why
# lead-unpinned on $HA, live head $HA).
mk() {
  local C="$T/$1"
  mkdir -p "$C/fx" && cp -R "$TPL" "$C/h" || { bad "fixture: cannot build $1"; return 1; }
  : > "$C/fx/calls"; : > "$C/fx/gh-calls"
  verdict "$1" MERGE
  note "$1" 7 "$HA" lead-unpinned
}
envs() { # the box-free environment every run gets
  printf '%s\n' PATH="$T/fakebin:$PATH" HARNESS="$T/$1/h" HARNESS_ENV_DIR="$T/$1/h/env" LE_FX="$T/$1/fx" \
    HARNESS_SECRET=fixture-secret JOBS_URL=https://jobs.invalid JOBS_RETRIES=0 JOBS_SETTINGS_CACHE_S=0 \
    MERGIFY_CI_KEY=fixture-key-11601 MERGIFY_API_URL=https://mergify.test/v1 GH_TOKEN=tok-fixture-11601 \
    TMPDIR="$T/$1" HARNESS_TEST_SANDBOX=1
}
# le <case> [args...] — one run of the CLI; out, err and rc in the case dir.
le() {
  local C="$T/$1" e=(); shift
  mapfile -t e < <(envs "${C##*/}")
  ( cd "$C" && env "${e[@]}" bash "$C/h/bin/lead-enqueue.sh" "$@" ) > "$C/out" 2> "$C/err"
  echo "$?" > "$C/rc"
}
rc()    { cat "$T/$1/rc"; }
calls() { cat "$T/$1/fx/calls"; }
out()   { cat "$T/$1/out"; }
mclog() { cat "$T/$1/h/logs/merge-conductor.log" 2>/dev/null; }
LEDGER_OF() { printf '%s' "$T/$1/h/state/merge-conductor/queue-partition/example-org_fixture-repo_${2:-7}"; }

# ════════════════════════════════════════════════════════════════════════════
# E — bin/lead-enqueue.sh
# ════════════════════════════════════════════════════════════════════════════
# E1. cleared lead PR on its live head: 1 PUT, then 1 LABEL, the log line, the ledger.
mk e1; le e1 "$SLUG" 7 "$HA"
[ "$(rc e1)" = 0 ] && ok || bad "E1 rc 0 (rc $(rc e1); out $(out e1); err $(head -c 400 "$T/e1/err"))"
[ "$(calls e1)" = "PUT $HA
LABEL 7 merge-queue" ] && ok || bad "E1 exactly 1 PUT then 1 LABEL, in that order (calls: $(calls e1))"
grep -qF "PARTITION $SLUG#7: scopes uploaded on ${HA:0:12}" <<<"$(mclog e1)" && ok \
  || bad "E1 logs/merge-conductor.log has the PARTITION scopes uploaded line ($(mclog e1))"
grep -qF "lead-enqueue: scopes sent and merge-queue added on ${HA:0:12} by bin/lead-enqueue.sh" <<<"$(mclog e1)" && ok \
  || bad "E1 the conductor log names the tool ($(mclog e1))"
[ "$(cut -f1 "$(LEDGER_OF e1)" 2>/dev/null)" = "$HA" ] && ok || bad "E1 the scopes ledger holds the head ($(cat "$(LEDGER_OF e1)" 2>/dev/null))"
grep -q "^LEAD-ENQUEUE QUEUED $SLUG#7 ${HA:0:12}: scopes sent, label merge-queue added" <<<"$(out e1)" && ok \
  || bad "E1 stdout says QUEUED ($(out e1))"
grep -q "LEAD-ENQUEUE QUEUED" "$T/e1/h/logs/lead-enqueue.log" 2>/dev/null && ok || bad "E1 logs/lead-enqueue.log has the line"
# E1b. MERGE-WITH-NOTES clears too.
mk e1b; verdict e1b MERGE-WITH-NOTES; le e1b "$SLUG" 7 "$HA"
[ "$(rc e1b)" = 0 ] && [ "$(calls e1b)" = "PUT $HA
LABEL 7 merge-queue" ] && ok || bad "E1b MERGE-WITH-NOTES queues (rc $(rc e1b); calls $(calls e1b); out $(out e1b))"
# E1c. an upper-case head is folded to lower case.
mk e1c; le e1c "$SLUG" 7 "$(tr 'a' 'A' <<<"$HA")"
[ "$(rc e1c)" = 0 ] && [ "$(calls e1c)" = "PUT $HA
LABEL 7 merge-queue" ] && ok || bad "E1c an upper-case head is the same head (rc $(rc e1c); out $(out e1c))"

# E1d. BH-8978: the live .mergify.yml decides the mode. A parallel live file
# with the lanes row off still sends the scopes before the label.
livemq() { printf 'merge_queue:\n  mode: %s\n' "$2" > "$T/$1/h/.mergify.yml"; }
mk e1d; echo off > "$T/e1d/fx/lanes"; livemq e1d parallel; le e1d "$SLUG" 7 "$HA"
[ "$(rc e1d)" = 0 ] && [ "$(calls e1d)" = "PUT $HA
LABEL 7 merge-queue" ] && grep -q "^LEAD-ENQUEUE QUEUED $SLUG#7 ${HA:0:12}: scopes sent" <<<"$(out e1d)" && ok \
  || bad "E1d a parallel live file with the row off: PUT then LABEL (rc $(rc e1d); calls $(calls e1d); out $(out e1d))"

# E2. refusals: non-zero, 0 PUT, 0 LABEL.
refused() { # refused <case> <rc> <word> <label>
  [ "$(rc "$1")" = "$2" ] && grep -q "gate=$3" <<<"$(out "$1")" && [ ! -s "$T/$1/fx/calls" ] && ok \
    || bad "$4: rc $2, gate=$3, no PUT and no LABEL (rc $(rc "$1"); out $(out "$1"); calls $(calls "$1"); err $(head -c 300 "$T/$1/err"))"
}
mk e2a; echo "OPEN $HB" > "$T/e2a/fx/pr-7"; le e2a "$SLUG" 7 "$HA"
refused e2a 3 head-moved "E2a a moved head"
grep -q "^LEAD-ENQUEUE HOLD $SLUG#7 ${HA:0:12} gate=head-moved .*${HB:0:12}" <<<"$(out e2a)" && ok || bad "E2a names the live head ($(out e2a))"
mk e2b; verdict e2b none; le e2b "$SLUG" 7 "$HA"
refused e2b 3 lead-verdict "E2b no lead verdict"
mk e2c; verdict e2c BLOCK; le e2c "$SLUG" 7 "$HA"
refused e2c 3 lead-verdict "E2c a BLOCK stands"
mk e2d; note e2d 7 "$HA" queue-held; le e2d "$SLUG" 7 "$HA"
refused e2d 3 ready-why "E2d a ready-why other than lead-unpinned"
grep -q "gate=ready-why .*queue-held" <<<"$(out e2d)" && ok || bad "E2d names the kind found ($(out e2d))"
mk e2e; scratch_rm "$T/e2e/h/state/merge-conductor/ready-why"; note e2e 7 "$HB" lead-unpinned; le e2e "$SLUG" 7 "$HA"
refused e2e 3 ready-why "E2e a lead-unpinned note on an older head"
mk e2f; scratch_rm "$T/e2f/h/state/merge-conductor/ready-why"; le e2f "$SLUG" 7 "$HA"
refused e2f 3 ready-why "E2f no ready-why note"
grep -q "gate=ready-why .*none" <<<"$(out e2f)" && ok || bad "E2f says none ($(out e2f))"
mk e2g; echo "CLOSED $HA" > "$T/e2g/fx/pr-7"; le e2g "$SLUG" 7 "$HA"
refused e2g 3 state "E2g a closed PR"
mk e2h; touch "$T/e2h/fx/pr-fail"; le e2h "$SLUG" 7 "$HA"
refused e2h 75 head "E2h an unreadable head"
grep -q "^LEAD-ENQUEUE UNREADABLE $SLUG#7" <<<"$(out e2h)" && ok || bad "E2h says UNREADABLE ($(out e2h))"
mk e2i; verdict e2i down; le e2i "$SLUG" 7 "$HA"
refused e2i 75 lead-verdict "E2i an unreadable verdict"
for bargs in "$SLUG 7 ${HA:0:12}" "fixture-repo 7 $HA" "$SLUG 0 $HA" "$SLUG 7"; do
  mk e2j; # shellcheck disable=SC2086 # the cases are word lists on purpose
  le e2j $bargs
  [ "$(rc e2j)" = 2 ] && [ ! -s "$T/e2j/fx/gh-calls" ] && [ ! -s "$T/e2j/fx/calls" ] && ok \
    || bad "E2j bad args '$bargs': rc 2, nothing read (rc $(rc e2j); gh $(cat "$T/e2j/fx/gh-calls"))"
  scratch_rm "$T/e2j"
done

# E3. a failed PUT: rc 1, 1 PUT, no LABEL, the HTTP code named, no ledger.
mk e3; echo 500 > "$T/e3/fx/put-code"; le e3 "$SLUG" 7 "$HA"
[ "$(rc e3)" = 1 ] && [ "$(calls e3)" = "PUT $HA" ] && ok || bad "E3 a failed PUT never labels (rc $(rc e3); calls $(calls e3))"
grep -q "^LEAD-ENQUEUE FAILED $SLUG#7 ${HA:0:12} scopes: .*HTTP 500.*; not labelled" <<<"$(out e3)" && ok || bad "E3 names HTTP 500 ($(out e3))"
[ ! -e "$(LEDGER_OF e3)" ] && ok || bad "E3 no ledger row after a failed PUT"
grep -q "LEAD-ENQUEUE QUEUED" <<<"$(out e3)" && bad "E3 never says QUEUED" || ok

# E4. --dry-run: the lane line, the scope count, nothing sent, nothing in the conductor log.
mk e4; le e4 "$SLUG" 7 "$HA" --dry-run
[ "$(rc e4)" = 0 ] && [ ! -s "$T/e4/fx/calls" ] && ok || bad "E4 dry-run: rc 0, 0 PUT, 0 LABEL (rc $(rc e4); calls $(calls e4))"
grep -q "^PARTITION $SLUG#7@${HA:0:12} lane=[a-z]* scopes=[0-9]* reason=" <<<"$(out e4)" && ok || bad "E4 prints the lane line ($(out e4))"
grep -q "^LEAD-ENQUEUE DRY-RUN $SLUG#7 ${HA:0:12}: nothing sent" <<<"$(out e4)" && ok || bad "E4 says nothing sent ($(out e4))"
[ -z "$(mclog e4)" ] && ok || bad "E4 writes nothing to logs/merge-conductor.log ($(mclog e4))"
[ ! -e "$(LEDGER_OF e4)" ] && ok || bad "E4 writes no ledger row"
# E4c. BH-8978: a dry run on a parallel live file (row off) prints the lane
# line and the shadow hold line, says nothing sent and exits 0.
mk e4c; echo off > "$T/e4c/fx/lanes"; livemq e4c parallel; le e4c "$SLUG" 7 "$HA" --dry-run
[ "$(rc e4c)" = 0 ] && [ ! -s "$T/e4c/fx/calls" ] && [ -z "$(mclog e4c)" ] \
  && grep -q "^PARTITION $SLUG#7@${HA:0:12} lane=[a-z]* scopes=[0-9]* reason=" <<<"$(out e4c)" \
  && grep -qF "PARTITION $SLUG#7: scopes not uploaded on ${HA:0:12} (partition mode shadow); the queue is parallel, not labelled" <<<"$(out e4c)" \
  && grep -q "^LEAD-ENQUEUE DRY-RUN $SLUG#7 ${HA:0:12}: nothing sent" <<<"$(out e4c)" && ok \
  || bad "E4c a dry run on a parallel live file: lane line, hold line, nothing sent (rc $(rc e4c); calls $(calls e4c); out $(out e4c))"
# E4b. --dry-run still runs the gates first.
mk e4b; verdict e4b none; le e4b "$SLUG" 7 "$HA" --dry-run
refused e4b 3 lead-verdict "E4b a dry run on an uncleared head"

# E5. the label write fails after a good PUT: rc 1; a re-run labels with 0 new PUTs
# (the ledger answers "already uploaded" before the PUT, so even a 500 does not matter).
mk e5; touch "$T/e5/fx/label-fail"; le e5 "$SLUG" 7 "$HA"
[ "$(rc e5)" = 1 ] && [ "$(calls e5)" = "PUT $HA" ] && grep -q "^LEAD-ENQUEUE FAILED $SLUG#7 ${HA:0:12} label: " <<<"$(out e5)" && ok \
  || bad "E5 a failed label write: rc 1, the scopes stay sent (rc $(rc e5); calls $(calls e5); out $(out e5))"
rm -f "$T/e5/fx/label-fail"; echo 500 > "$T/e5/fx/put-code"; le e5 "$SLUG" 7 "$HA"
[ "$(rc e5)" = 0 ] && [ "$(calls e5)" = "PUT $HA
LABEL 7 merge-queue" ] && ok || bad "E5 the re-run labels with no new PUT (rc $(rc e5); calls $(calls e5); out $(out e5))"

# ════════════════════════════════════════════════════════════════════════════
# P — qsm_check, the pipeline-health check
# ════════════════════════════════════════════════════════════════════════════
pmk() { # pmk <case> — a hub harness with PR 7 labelled, head $HA, no ledger row
  local C="$T/$1"
  mkdir -p "$C/fx" && cp -R "$TPL" "$C/h" || { bad "fixture: cannot build $1"; return 1; }
  : > "$C/fx/calls"; : > "$C/fx/gh-calls"; : > "$C/fired"; : > "$C/alerts"
  printf '[{"number":7,"pull_request":{"url":"https://api.github.com/fixture/7"},"labels":[{"name":"merge-queue"}]}]' > "$C/fx/issues.json"
}
stamp() { # stamp <case> <n> <head> <epoch> — a first-seen stamp from an earlier tick
  mkdir -p "$T/$1/h/state/queue-scopes-missing"
  printf '%s#%s\t%s\t%s\n' "$SLUG" "$2" "$3" "$4" >> "$T/$1/h/state/queue-scopes-missing/since.tsv"
}
ledger() { # ledger <case> <n> <head> — the row qp_upload writes after a 2xx
  mkdir -p "$T/$1/h/state/merge-conductor/queue-partition"
  printf '%s\t%s\n' "$3" "$(printf 'fixture' | sha256sum | cut -d' ' -f1)" > "$(LEDGER_OF "$1" "$2")"
}
# qsm <case> <now> [VAR=value...] — one qsm_check, the way pipeline-health calls it.
qsm() {
  local C="$T/$1" now="$2" e=(); shift 2
  mapfile -t e < <(envs "${C##*/}")
  ( cd "$C" && export "${e[@]}" BOX_NAME=hub-fixture HUB_BOX_NAME=hub-fixture "$@"
    # shellcheck source=bin/jobs-client.sh
    . "$C/h/bin/jobs-client.sh" >/dev/null 2>&1 || exit 1
    # shellcheck source=bin/lib/gh-rest.sh
    . "$C/h/bin/lib/gh-rest.sh" || exit 1
    FIRED="$C/fired"
    alert() { echo "$2" >> "$FIRED"; printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$C/alerts"; }
    if [ -r "$C/pre.sh" ]; then
      # shellcheck source=/dev/null
      . "$C/pre.sh"
    fi
    # shellcheck source=bin/lib/queue-scopes-missing.sh
    . "$C/h/bin/lib/queue-scopes-missing.sh" || exit 1
    qsm_check "$now" ) > "$C/qsm.out" 2>&1
  echo "$?" > "$C/qsm.rc"
}
nalerts() { grep -c . "$T/$1/alerts"; }
since()   { cat "$T/$1/h/state/queue-scopes-missing/since.tsv" 2>/dev/null; }
K7="queuescopes:$SLUG#7:${HA:0:12}"

# P1. first sight stamps and does not page; 16 minutes later, one alert naming the tool.
pmk p1; qsm p1 "$NOW0"
[ "$(nalerts p1)" = 0 ] && [ "$(since p1)" = "$SLUG#7	$HA	$NOW0" ] && ok || bad "P1 first sight: 0 alerts, one stamp (alerts $(cat "$T/p1/alerts"); since $(since p1); out $(cat "$T/p1/qsm.out"))"
qsm p1 $((NOW0 + 960))
[ "$(nalerts p1)" = 1 ] && [ "$(cut -f2 "$T/p1/alerts")" = "$K7" ] && ok || bad "P1 16 min: one alert under $K7 ($(cat "$T/p1/alerts"); out $(cat "$T/p1/qsm.out"))"
grep -qF "bin/lead-enqueue.sh $SLUG 7 $HA on the hub" "$T/p1/alerts" && grep -qF "for 16m" "$T/p1/alerts" && ok \
  || bad "P1 the alert names the tool with the full head and the age ($(cat "$T/p1/alerts"))"
[ "$(cut -f1 "$T/p1/alerts")" = 86400 ] && ok || bad "P1 the alert TTL is PH_QUEUE_SCOPES_MISSING_TTL_S's fallback 86400 ($(cut -f1 "$T/p1/alerts"))"
[ "$(since p1)" = "$SLUG#7	$HA	$NOW0" ] && ok || bad "P1 the stamp is kept, not reset ($(since p1))"
grep -q "queue scopes missing: repos=1 labelled=1 missing=1 alerted=1" "$T/p1/h/logs/pipeline-health.log" 2>/dev/null && ok \
  || bad "P1 one count line in logs/pipeline-health.log ($(cat "$T/p1/h/logs/pipeline-health.log" 2>/dev/null))"
# P2. a ledger row for the live head: no alert, the stamp dropped.
pmk p2; stamp p2 7 "$HA" $((NOW0 - 960)); ledger p2 7 "$HA"; qsm p2 "$NOW0"
[ "$(nalerts p2)" = 0 ] && [ -z "$(since p2)" ] && [ ! -s "$T/p2/fired" ] && ok || bad "P2 a ledger row for the head: none (alerts $(cat "$T/p2/alerts"); since $(since p2); fired $(cat "$T/p2/fired"))"
# P3. a ledger row for an OLDER head counts as missing.
pmk p3; stamp p3 7 "$HA" $((NOW0 - 960)); ledger p3 7 "$HB"; qsm p3 "$NOW0"
[ "$(nalerts p3)" = 1 ] && grep -qF "$K7" "$T/p3/alerts" && ok || bad "P3 a ledger row on an older head pages ($(cat "$T/p3/alerts"))"
# P4. 14 minutes: no alert, the stamp kept.
pmk p4; stamp p4 7 "$HA" $((NOW0 - 840)); qsm p4 "$NOW0"
[ "$(nalerts p4)" = 0 ] && [ "$(since p4)" = "$SLUG#7	$HA	$((NOW0 - 840))" ] && ok || bad "P4 14 min: none, stamp kept ($(cat "$T/p4/alerts"); $(since p4))"
# P4b. a stamp for an older head of the same PR restarts the clock.
pmk p4b; stamp p4b 7 "$HB" $((NOW0 - 960)); qsm p4b "$NOW0"
[ "$(nalerts p4b)" = 0 ] && [ "$(since p4b)" = "$SLUG#7	$HA	$NOW0" ] && ok || bad "P4b a new head starts a new clock ($(cat "$T/p4b/alerts"); $(since p4b))"
# P5. a serial conf: nothing read, nothing paged.
pmk p5; printf 'slug=%s\nqueue_mode=serial\n' "$SLUG" > "$T/p5/h/config/mergify/repos/fixture-repo.conf"
stamp p5 7 "$HA" $((NOW0 - 960)); qsm p5 "$NOW0"
[ "$(nalerts p5)" = 0 ] && [ ! -s "$T/p5/fx/gh-calls" ] && ok || bad "P5 a serial conf: no read, no alert (gh $(cat "$T/p5/fx/gh-calls"))"
# P6. lanes off: the conf is effectively serial.
pmk p6; echo off > "$T/p6/fx/lanes"; stamp p6 7 "$HA" $((NOW0 - 960)); qsm p6 "$NOW0"
[ "$(nalerts p6)" = 0 ] && [ ! -s "$T/p6/fx/gh-calls" ] && ok || bad "P6 lanes off: no read, no alert (gh $(cat "$T/p6/fx/gh-calls"))"
# P13. BH-8978: a parallel live .mergify.yml with the lanes row off still pages.
pmk p13; echo off > "$T/p13/fx/lanes"; printf 'merge_queue:\n  mode: parallel\n' > "$T/p13/h/.mergify.yml"
stamp p13 7 "$HA" $((NOW0 - 960)); qsm p13 "$NOW0"
[ "$(nalerts p13)" = 1 ] && grep -qF "$K7" "$T/p13/alerts" && grep -qF "(the queue is parallel)" "$T/p13/alerts" && ok \
  || bad "P13 a parallel live file decides over the row (alerts $(cat "$T/p13/alerts"); out $(cat "$T/p13/qsm.out"))"
# P14. BH-8978: a serial live .mergify.yml with the lanes row on: nothing read.
pmk p14; printf 'merge_queue:\n  mode: serial\n' > "$T/p14/h/.mergify.yml"
stamp p14 7 "$HA" $((NOW0 - 960)); qsm p14 "$NOW0"
[ "$(nalerts p14)" = 0 ] && [ ! -s "$T/p14/fx/gh-calls" ] && ok || bad "P14 a serial live file: no read, no alert (gh $(cat "$T/p14/fx/gh-calls"))"
# P7. an issue (not a PR) with the label, and a PR with another label: none.
pmk p7
printf '[{"number":8,"labels":[{"name":"merge-queue"}]},{"number":9,"pull_request":{"url":"x"},"labels":[{"name":"ai-build"}]}]' > "$T/p7/fx/issues.json"
stamp p7 8 "$HA" $((NOW0 - 960)); stamp p7 9 "$HA" $((NOW0 - 960)); qsm p7 "$NOW0"
[ "$(nalerts p7)" = 0 ] && ok || bad "P7 an issue or another label never pages ($(cat "$T/p7/alerts"))"
# P8. the list read fails: no alert, the repo's keys carried.
pmk p8; touch "$T/p8/fx/issues-fail"; stamp p8 7 "$HA" $((NOW0 - 960)); qsm p8 "$NOW0"
[ "$(nalerts p8)" = 0 ] && grep -qxF "+^queuescopes:$SLUG#" "$T/p8/fired" && ok || bad "P8 a failed list read carries the repo's keys (fired $(cat "$T/p8/fired"))"
# P9. off the hub: nothing runs.
pmk p9; stamp p9 7 "$HA" $((NOW0 - 960)); qsm p9 "$NOW0" BOX_NAME=box-fixture
[ "$(nalerts p9)" = 0 ] && [ ! -s "$T/p9/fx/gh-calls" ] && [ ! -s "$T/p9/fired" ] && ok || bad "P9 off the hub: 0 reads (gh $(cat "$T/p9/fx/gh-calls"))"
# P10. past PH_QUEUE_SCOPES_MISSING_MAX_PRS: carried, one log line, no alert for it.
pmk p10
printf '[{"number":7,"pull_request":{"url":"x"},"labels":[{"name":"merge-queue"}]},{"number":11,"pull_request":{"url":"x"},"labels":[{"name":"merge-queue"}]}]' > "$T/p10/fx/issues.json"
stamp p10 7 "$HA" $((NOW0 - 960)); stamp p10 11 "$HA" $((NOW0 - 960)); qsm p10 "$NOW0" PH_QUEUE_SCOPES_MISSING_MAX_PRS=1
[ "$(nalerts p10)" = 1 ] && grep -qF "$K7" "$T/p10/alerts" && grep -qxF "+^queuescopes:$SLUG#11:" "$T/p10/fired" && ok \
  || bad "P10 the PR past the cap is carried, not paged (alerts $(cat "$T/p10/alerts"); fired $(cat "$T/p10/fired"))"
grep -q "queue scopes missing: $SLUG: 1 labelled PR(s) past PH_QUEUE_SCOPES_MISSING_MAX_PRS=1 not read" "$T/p10/h/logs/pipeline-health.log" && ok \
  || bad "P10 one log line names the count left unread ($(cat "$T/p10/h/logs/pipeline-health.log" 2>/dev/null))"
grep -q "^$SLUG#11	" <<<"$(since p10)" && ok || bad "P10 the unread PR's stamp is kept ($(since p10))"
# P11. one PR's head read fails: that PR is carried, nothing paged for it.
pmk p11; touch "$T/p11/fx/pr-fail-7"; stamp p11 7 "$HA" $((NOW0 - 960)); qsm p11 "$NOW0"
[ "$(nalerts p11)" = 0 ] && grep -qxF "+^queuescopes:$SLUG#7:" "$T/p11/fired" && grep -q "^$SLUG#7	" <<<"$(since p11)" && ok \
  || bad "P11 a failed head read carries the PR (fired $(cat "$T/p11/fired"); since $(since p11))"
# P12. a low GitHub budget: nothing read, every key carried.
pmk p12; stamp p12 7 "$HA" $((NOW0 - 960))
printf 'gh_budget_low() { [ "${1:-}" = pipeline-health ]; }\n' > "$T/p12/pre.sh"
qsm p12 "$NOW0"
[ "$(nalerts p12)" = 0 ] && [ ! -s "$T/p12/fx/gh-calls" ] && grep -qxF "+^queuescopes:" "$T/p12/fired" && ok \
  || bad "P12 a low budget reads nothing and carries every key (gh $(cat "$T/p12/fx/gh-calls"); fired $(cat "$T/p12/fired"))"

# R1. the round trip: E1's ledger row is what qsm_check reads.
mkdir -p "$T/e1/fx"; : > "$T/e1/alerts"; : > "$T/e1/fired"
printf '[{"number":7,"pull_request":{"url":"x"},"labels":[{"name":"merge-queue"}]}]' > "$T/e1/fx/issues.json"
stamp e1 7 "$HA" $((NOW0 - 960)); qsm e1 "$NOW0"
[ "$(nalerts e1)" = 0 ] && [ -z "$(since e1)" ] && ok || bad "R1 the ledger row lead-enqueue wrote clears the check ($(cat "$T/e1/alerts"); out $(cat "$T/e1/qsm.out"))"

# K1. the knobs: each JSON parses with its default; a non-number reads as the fallback.
for kv in PH_QUEUE_SCOPES_MISSING_MIN:15 PH_QUEUE_SCOPES_MISSING_TTL_S:86400 PH_QUEUE_SCOPES_MISSING_MAX_PRS:30; do
  kf="$DIR/catalog/lanes.d/pipeline-health.knobs.d/${kv%%:*}.json"
  [ "$(jq -r '.env + "=" + (.default|tostring) + " " + .read_in' "$kf" 2>/dev/null)" = "${kv%%:*}=${kv##*:} bin/lib/queue-scopes-missing.sh" ] && ok \
    || bad "K1 $kf: env, default ${kv##*:} and read_in ($(cat "$kf" 2>/dev/null))"
done
pmk k1; stamp k1 7 "$HA" $((NOW0 - 960)); qsm k1 "$NOW0" PH_QUEUE_SCOPES_MISSING_MIN=abc PH_QUEUE_SCOPES_MISSING_TTL_S=x
[ "$(nalerts k1)" = 1 ] && [ "$(cut -f1 "$T/k1/alerts")" = 86400 ] && ok || bad "K1 non-numbers read as 15 min and 86400 s ($(cat "$T/k1/alerts"))"
pmk k1b; stamp k1b 7 "$HA" $((NOW0 - 960)); qsm k1b "$NOW0" PH_QUEUE_SCOPES_MISSING_MIN=20
[ "$(nalerts k1b)" = 0 ] && ok || bad "K1b the knob moves the threshold ($(cat "$T/k1b/alerts"))"

echo "lead-enqueue.bh-11601: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
