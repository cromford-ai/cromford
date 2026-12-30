#!/bin/bash
# tests/fly-pool-spawn-reap.bh-8742-test.sh — BH-8742: fly-pool spawn and reap
# hardening (#7696, #8493, #8698, part of #8792).
#
# Unit cases extract functions from the REAL bin/fly-pool.sh (and hold__gh
# from bin/lib/hold.sh). The C, A, S and W6/W7 cases run the REAL
# bin/fly-pool.sh on a scratch harness with the stub rig of
# tests/fly-pool-fly-stderr-test.sh: fly, gh, curl, timeout, sleep, flock and
# alert-line.sh are stubs, so the suite makes 0 vendor calls (C4).
#   K1-K14 fly_run_fail_class: the plan's decision table
#   U1-U2  pool_sync_transient near misses
#   T1-T5  timeout -k on the pool's GitHub reads (pool_gh_kill_args,
#          pool_rest_read, hold__gh)
#   W1-W5  pool_walk_rotate through hotfix_first   A8 the count's lock busy
#   C1-C4  a failed `machine run`: detail line, rc, class, head, redaction
#   A1-A7  3 capacity/quota failures in the window -> 1 alert
#   S1-S6  transient harness-sync retry
#   W6-W7  the walk writes / clears state/pool-marks/<p>/_walk-start
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
POOLSH="$DIR/bin/fly-pool.sh"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq(){ if [ "$2" = "$3" ]; then ok; else bad "$1: want [$2] got [$3]"; fi; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
REAL_SLEEP=$(command -v sleep)
NOW=$(date +%s)

# ════════════════════════════ unit cases ════════════════════════════════════
fn() { sed -n "/^$1() {/,/^}/p" "$2"; }
for f in fly_err_head fly_run_fail_class fly_run_fail_note fly_run_fail_count pool_sync_transient \
         pool_gh_kill_args pool_rest_read pool_walk_rotate hotfix_first; do
  src=$(fn "$f" "$POOLSH")
  if [ -z "$src" ]; then bad "function $f is not in bin/fly-pool.sh"; continue; fi
  eval "$src"
done
src=$(fn hold__gh "$DIR/bin/lib/hold.sh"); [ -n "$src" ] && eval "$src" || bad "hold__gh is not in bin/lib/hold.sh"
SAYF="$T/say.log"; : > "$SAYF"
say() { printf '%s\n' "$*" >> "$SAYF"; }

# ── K1-K14 the classifier ──────────────────────────────────────────────────
kcase() { # kcase <id> <want> <rc> <stderr>
  local f="$T/k-$1.err" got
  printf '%s' "$4" > "$f"; [ -n "$4" ] && printf '\n' >> "$f"
  got=$(fly_run_fail_class "$f" "$3" 2>/dev/null)
  eq "$1 class of '$4' rc $3" "$2" "$got"
}
kcase K1  capacity 1 'Error: could not reserve resource for machine: insufficient memory available to fulfill request'
kcase K2  capacity 1 'no capacity available in region iad'
kcase K3  capacity 1 '503 Service Unavailable: insufficient resources'
kcase K4  quota    1 'Your organization has reached its machine limit'
kcase K5  quota    1 'CPU quota exceeded for organization'
kcase K6  quota    1 'maximum number of machines reached'
kcase K7  api      1 'Error: could not launch machine: rate limited'
kcase K8  api      1 '500 Internal Server Error'
kcase K9  api      124 ''
kcase K10 api      1 'context deadline exceeded'
kcase K11 other    1 'Error: app not found'
kcase K12 other    1 'Error: machine size performance-15x is not valid'
kcase K13 other    1 'listening on port 5000'
kcase K14 other    0 ''
kcase K7b api      1 'Error: rate limit exceeded'

# ── U1-U2 the sync transient classes, near misses ─────────────────────────
printf 'Error: permission denied\n' > "$T/u1.err"; eq "U1 permission denied" "" "$(pool_sync_transient "$T/u1.err" 1)"
printf 'Error: unauthorized\n' > "$T/u2.err";      eq "U2 unauthorized" "" "$(pool_sync_transient "$T/u2.err" 1)"
printf 'Error: ssh: tunnel to fdaa::3429 failed\n' > "$T/u3.err"; eq "U3 429 inside an address" "" "$(pool_sync_transient "$T/u3.err" 1)"
printf 'Error: rate limited\n' > "$T/u4.err";      eq "U4 rate limited" rate-limited "$(pool_sync_transient "$T/u4.err" 1)"
printf 'read: connection reset by peer\n' > "$T/u5.err"; eq "U5 reset" connection-reset "$(pool_sync_transient "$T/u5.err" 1)"
: > "$T/u6.err"; eq "U6 rc 124" timeout "$(pool_sync_transient "$T/u6.err" 124)"

# ── T1-T5 timeout -k ───────────────────────────────────────────────────────
mkdir -p "$T/to-stub" "$T/to-rec" "$T/gh-slow" "$T/gh-ok"
printf '#!/bin/bash\nshift; exec "$@"\n' > "$T/to-stub/timeout"
cat > "$T/to-rec/timeout" <<'TO'
#!/bin/bash
printf '%s\n' "$*" >> "$TO_REC"
[ "$1" = -k ] && shift 2
shift; exec "$@"
TO
printf '#!/bin/bash\nprintf "HTTP/1.1 200 OK\\r\\n\\r\\n{}\\n"\n' > "$T/gh-ok/gh"
printf '#!/bin/bash\ntrap "" TERM\n%s 30\n' "$REAL_SLEEP" > "$T/gh-slow/gh"
chmod +x "$T/to-stub/timeout" "$T/to-rec/timeout" "$T/gh-ok/gh" "$T/gh-slow/gh"
got=$( unset POOL_GH_READ_KILL_AFTER_S; pool_gh_kill_args; echo "${POOL_GH_READ_KILL_ARGS[*]:-}" )
eq "T1 real timeout: kill args" "-k 5" "$got"
got=$( PATH="$T/to-stub:$PATH"; unset POOL_GH_READ_KILL_AFTER_S; pool_gh_kill_args; echo "${POOL_GH_READ_KILL_ARGS[*]:-}" )
eq "T2 the shift/exec stub: no kill args" "" "$got"
got=$( POOL_GH_READ_KILL_AFTER_S=0; pool_gh_kill_args; echo "${POOL_GH_READ_KILL_ARGS[*]:-}" )
eq "T3 knob 0: no kill args" "" "$got"
got=$( POOL_GH_READ_KILL_AFTER_S=abc; pool_gh_kill_args; echo "${POOL_GH_READ_KILL_ARGS[*]:-}" )
eq "T3b a non-number: 5" "-k 5" "$got"
got=$( POOL_GH_READ_KILL_AFTER_S=61; pool_gh_kill_args; echo "${POOL_GH_READ_KILL_ARGS[*]:-}" )
eq "T3c over 60: 5" "-k 5" "$got"
export TO_REC="$T/to.rec"; : > "$TO_REC"
( PATH="$T/to-rec:$T/gh-ok:$PATH"; POOL_GH_READ_TIMEOUT_S=20; POOL_GH_READ_KILL_ARGS=(-k 5)
  hold__gh api x >/dev/null; pool_rest_read repos/x >/dev/null )
grep -qx -- '-k 5 20 gh api x' "$TO_REC" && ok || bad "T4 hold__gh argv: $(cat "$TO_REC")"
grep -qx -- '-k 5 20 gh api -i repos/x' "$TO_REC" && ok || bad "T4 pool_rest_read argv: $(cat "$TO_REC")"
: > "$TO_REC"
( PATH="$T/to-rec:$T/gh-ok:$PATH"; POOL_GH_READ_TIMEOUT_S=20; unset POOL_GH_READ_KILL_ARGS; hold__gh api y >/dev/null )
grep -qx -- '20 gh api y' "$TO_REC" && ok || bad "T4b hold__gh with no kill args keeps today's argv: $(cat "$TO_REC")"
t0=$(date +%s)
got=$( PATH="$T/gh-slow:$PATH"; POOL_GH_READ_TIMEOUT_S=1; POOL_GH_READ_KILL_AFTER_S=1; pool_gh_kill_args; pool_rest_read repos/z | head -1 )
el=$(( $(date +%s) - t0 ))
eq "T5 a TERM-proof gh read is cut" TIMEOUT "$got"
[ "$el" -lt 10 ] && ok || bad "T5 the cut took ${el}s (want < 10)"

# ── W1-W5 the walk rotation through hotfix_first ───────────────────────────
HOTFIX_ON=1; P=wp; HARNESS="$T/wh"; mkdir -p "$HARNESS/state/dispatch-now/wp"
job_is_hot() { [ "$HOTFIX_ON" = 1 ] || return 1; grep -q '"hotfix": *true' "${1:-/dev/null}" 2>/dev/null; }
job_is_now() { local k; k=$(basename "${1:-}" .json); [ -n "$k" ] && [ -e "$HARNESS/state/dispatch-now/$P/$k" ]; }
Q="$T/wq"; mkdir -p "$Q"; PMARKS="$T/pm-w"; mkdir -p "$PMARKS"
for k in BH-1 BH-2 BH-3 BH-4 BH-5 RB-9-abcdef12 OG-20261128000000 BH-H; do echo '{}' > "$Q/$k.json"; done
echo '{"hotfix": true}' > "$Q/BH-H.json"
ROWS5=("$Q/BH-1.json" "$Q/BH-2.json" "$Q/BH-3.json" "$Q/BH-4.json" "$Q/BH-5.json")
order() { hotfix_first "$@" | sed 's#.*/##; s#\.json$##' | tr '\n' ' ' | sed 's/ $//'; }
echo BH-3.json > "$PMARKS/_walk-start"
eq "W1 marker on row 3 of 5" "BH-3 BH-4 BH-5 BH-1 BH-2" "$(order "${ROWS5[@]}")"
rm -f "$PMARKS/_walk-start"
eq "W2 no marker" "BH-1 BH-2 BH-3 BH-4 BH-5" "$(order "${ROWS5[@]}")"
echo BH-77.json > "$PMARKS/_walk-start"
eq "W3 a stale marker" "BH-1 BH-2 BH-3 BH-4 BH-5" "$(order "${ROWS5[@]}")"
echo BH-4.json > "$PMARKS/_walk-start"
eq "W4 hotfix, RB and OG rows stay first" "BH-H RB-9-abcdef12 OG-20261128000000 BH-4 BH-5 BH-1 BH-2 BH-3" \
  "$(order "${ROWS5[@]}" "$Q/RB-9-abcdef12.json" "$Q/OG-20261128000000.json" "$Q/BH-H.json")"
eq "W5 knob 0" "BH-1 BH-2 BH-3 BH-4 BH-5" "$(POOL_WALK_ROTATE=0 order "${ROWS5[@]}")"
unset -f job_is_hot job_is_now; unset HOTFIX_ON Q

# ── A8 the count's lock busy: no counter touched, one say line ─────────────
PMARKS="$T/pm-a8"; mkdir -p "$PMARKS"; : > "$SAYF"; HARNESS="$T/wh"; P=wp
( exec 9>"$PMARKS/_run-fails.lock"; flock 9; POOL_RUN_FAIL_LOCK_WAIT_S=0 fly_run_fail_count BH-8 quota 0 "x" )
grep -q 'machine run failure count skipped for BH-8: lock busy' "$SAYF" && ok || bad "A8 no lock-busy line: $(cat "$SAYF")"
[ -e "$PMARKS/_run-fails.tsv" ] && bad "A8 the tsv was written under a held lock" || ok
unset PMARKS P HARNESS

# ════════════════════════════ the real pool ═════════════════════════════════
H="$T/h"
mkdir -p "$H/bin/lib/jobs" "$H/logs" "$H/flags" "$H/locks" "$H/env" "$H/fly" \
         "$H/state/fly" "$H/state/fly-pool/project-5" \
         "$H/state/build-queue/project-5" "$H/state/remote-results/project-5" \
         "$H/state/pool/project-5" "$H/builds" "$T/fakebin" "$T/res"
printf 'FLY_API_TOKEN_project-5=tok\n' > "$H/env/fly.env"
: > "$H/env/global.env"
printf 'project-5 example-org/project-5 - - 0 local\n' > "$H/fleet.conf"
printf '3\n' > "$H/flags/fly-pool-project-5"
printf 'pool-project-5\n' > "$H/flags/fly-pool-app-project-5"
printf '{"app":"pool-project-5"}\n' > "$H/state/fly/project-5.json"
printf 'registry.fly.io/pool-project-5:deploy-01\n' > "$H/state/fly/project-5.image"
cp "$DIR/bin/result-prefix-ok.sh" "$DIR/bin/fleet-conf.sh" "$DIR/bin/jobs-client.sh" "$H/bin/"
scratch_install_closure bin/fly-pool.sh "$H" >/dev/null || { echo "closure install of bin/fly-pool.sh failed"; exit 1; }
for L in bin/lib/pool-placement.sh bin/lib/lane-placement.sh bin/lib/project-lease.sh; do
  mkdir -p "$H/$(dirname "$L")"; cp "$DIR/$L" "$H/$L"
done
printf 'lri_checkpoint() { return 0; }\n' > "$H/bin/lib/lane-run-inputs.sh"
printf '#!/bin/bash\nexit 0\n' > "$H/bin/beat.sh"
# The alert line, as a recorder: one line in ALERTS.log per call.
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$HARNESS/logs/ALERTS.log"\n' > "$H/bin/alert-line.sh"
printf '#!/bin/bash\nshift; exec "$@"\n' > "$T/fakebin/timeout"
printf '#!/bin/bash\nexit 0\n' > "$T/fakebin/flock"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "${SLEEP_SINK:-/dev/null}"\nexit 0\n' > "$T/fakebin/sleep"
cat > "$H/bin/fly-envbundle.sh" <<'EB'
#!/bin/bash
mkdir -p "$2"; : > "$2/global.env"; : > "$2/$1.env"
echo "bundled 2 files"; exit 0
EB
cat > "$T/fakebin/base64" <<'B64'
#!/bin/bash
REAL=/usr/bin/base64; [ -x "$REAL" ] || REAL=/bin/base64
DEC=0; W0=0; FILE=""
for a in "$@"; do
  case "$a" in -d|-D) DEC=1 ;; -w0|-w) W0=1 ;; 0) ;; -*) ;; *) FILE="$a" ;; esac
done
FLAGS=(); [ "$DEC" = 1 ] && FLAGS+=(-d); [ "$W0" = 1 ] && [ "$DEC" = 0 ] && FLAGS+=(-w0)
if [ -n "$FILE" ]; then exec "$REAL" "${FLAGS[@]}" < "$FILE"; fi
exec "$REAL" "${FLAGS[@]}"
B64
# Fly stub. machine run: RUN_ERR to stderr; RUN_NOID=1 exit 1 with no id,
# RUN_NOID=2 exit 0 with no id.
# ssh sftp put: the first SFTP_FAILS calls print SFTP_ERR and exit SFTP_RC.
cat > "$T/fakebin/fly" <<'FLY'
#!/bin/bash
echo "fly $*" >> "${FLY_SINK:-/dev/null}"
case "$*" in
  *"machine status"*) echo "State: started" ;;
  *"ssh sftp put"*)
    n=$(( $(cat "$SFTP_CNT" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$SFTP_CNT"
    if [ "$n" -le "${SFTP_FAILS:-0}" ]; then
      [ -n "${SFTP_ERR:-}" ] && printf '%s\n' "$SFTP_ERR" >&2
      exit "${SFTP_RC:-1}"
    fi ;;
  *"ssh console"*) : ;;
  *"machines list"*) echo '[]' ;;
  *"machine run"*)
    [ -n "${RUN_ERR:-}" ] && printf '%s\n' "$RUN_ERR" >&2
    [ "${RUN_NOID:-0}" = 1 ] && exit 1
    [ "${RUN_NOID:-0}" = 2 ] && exit 0
    printf 'Machine ID: 1234567890abcd\n' ;;
esac
exit 0
FLY
cat > "$T/fakebin/gh" <<'GH'
#!/bin/bash
for a in "$@"; do case "$a" in issue) exit 0 ;; esac; done
if [[ "$*" == *"--paginate"*"issues"*"comments"* ]]; then echo '[]'; exit 0; fi
if [[ "$*" == *"issues/10"* ]] && [[ "$*" != *"-i"* ]]; then
  echo '{"state":"open","labels":[{"name":"ai-build"}],"title":"","body":""}'; exit 0
fi
if [[ "$*" == *"-i"* ]]; then
  if [[ "$*" == *"repos/example-org/project-5"* ]] && [[ "$*" != *"/"*"/"*"/"* ]]; then
    printf 'HTTP/1.1 200 OK\n\n{"full_name":"example-org/project-5"}\n'; exit 0
  fi
  if [[ "$*" == *"git/ref/heads/ticket/bh-10"* ]]; then printf 'HTTP/1.1 200 OK\n\n{}\n'; exit 0; fi
  if [[ "$*" == *"pulls?state=open"*"head="* ]]; then
    [ -n "${GH_PR_SLOW_S:-}" ] && "$REAL_SLEEP" "$GH_PR_SLOW_S"
    printf 'HTTP/1.1 200 OK\n\n[]\n'; exit 0
  fi
  printf 'HTTP/1.1 404 Not Found\n\n{}\n'; exit 0
fi
exit 0
GH
# The worker, file-backed over $ROWS, plus the project lease renew.
cat > "$T/fakebin/curl" <<'STUB'
#!/bin/bash
URL="${!#}"; BODY=""; M=GET
while [ $# -gt 0 ]; do
  case "$1" in --data-binary) BODY="$2"; shift 2 ;; -X) M="$2"; shift 2 ;; *) shift ;; esac
done
qparam() { case "$URL" in *"$1"=*) V="${URL##*"$1"=}"; printf '%s' "${V%%&*}" ;; esac; }
case "$M $URL" in
  "POST "*/api/project-leases/renew) printf '{"lease_until":"2099-01-01T00:00:00Z"}\n200\n' ;;
  "GET "*/api/settings/*)
    K="${URL##*/}"
    if [ "$K" = build_queue_rows_only ]; then printf '{"setting":{"key":"%s","value":"1"}}\n200\n' "$K"
    else printf '{}\n404\n'; fi ;;
  "GET "*/api/queue*)
    P=$(qparam project); ST=$(qparam status); TG=$(qparam target); K=$(qparam key)
    awk -F'\t' -v p="$P" -v st="$ST" -v tg="$TG" -v k="$K" '
      BEGIN{printf "{\"queue\":["; n=0}
      (p==""||$1==p)&&(st==""||$4==st)&&(tg==""||$5==tg)&&(k==""||$2==k){
        if (n++) printf ",";
        printf "{\"project\":\"%s\",\"ticket_key\":\"%s\",\"ticket_id\":\"%s\",\"status\":\"%s\",\"target\":\"%s\",\"attempt\":%s,\"claimed_by\":\"hub\",\"machine\":null,\"enqueued_at\":\"2026-09-22T00:00:00Z\",\"reason\":null,\"meta\":null}",
          $1, $2, $3, $4, $5, $6 }
      END{print "]}"}' "$ROWS" 2>/dev/null
    echo 200 ;;
  "POST "*/api/queue/claim)
    CP=$(printf '%s' "$BODY" | jq -r '.project // ""'); CK=$(printf '%s' "$BODY" | jq -r '.key // ""')
    HIT=$(awk -F'\t' -v p="$CP" -v k="$CK" '$1==p && (k=="" || $2==k) && $4=="queued" {print; exit}' "$ROWS")
    [ -n "$HIT" ] || { printf '{}\n404\n'; exit 0; }
    HK=$(printf '%s' "$HIT" | cut -f2); HT=$(printf '%s' "$HIT" | cut -f3)
    awk -F'\t' -v OFS='\t' -v p="$CP" -v k="$HK" '!d && $1==p && $2==k && $4=="queued" { $4="claimed"; d=1 } {print}' \
      "$ROWS" > "$ROWS.n" && mv "$ROWS.n" "$ROWS"
    printf '{"queued":{"project":"%s","ticket_key":"%s","ticket_id":"%s","target":"fly","attempt":0,"status":"claimed"},"claimed":true}\n200\n' "$CP" "$HK" "$HT" ;;
  "PATCH "*/api/queue)
    CP=$(printf '%s' "$BODY" | jq -r '.project // ""'); CK=$(printf '%s' "$BODY" | jq -r '.key // ""')
    CS=$(printf '%s' "$BODY" | jq -r '.status // ""'); CR=$(printf '%s' "$BODY" | jq -r '.reason // "-"')
    printf '%s\n' "$CR" > "$ROWS.lastreason"
    awk -F'\t' -v OFS='\t' -v p="$CP" -v k="$CK" -v s="$CS" '$1==p && $2==k { $4=s } {print}' "$ROWS" > "$ROWS.n" && mv "$ROWS.n" "$ROWS"
    printf '{"ok":true}\n200\n' ;;
  *) printf '{}\n200\n' ;;
esac
STUB
chmod +x "$H/bin"/*.sh "$T/fakebin"/*

ROWS="$T/rows.tsv"; : > "$ROWS"
QD="$H/state/build-queue/project-5"; MD="$H/state/fly-pool/project-5"
PM="$H/state/pool-marks/project-5"
LOG="$H/logs/fly-pool.log"; ALERTS="$H/logs/ALERTS.log"
LEASE_ENV=(POOL_ON_MACHINE=1 POOL_LEASE_FENCE=1 POOL_LEASE_PROJECT=project-5 POOL_LEASE_HOLDER=h1 POOL_STOP_FILE="$T/stop")

# TEST-CHANGE BH-11972: a spawn needs a machine token and an App token.
. "$(dirname "$0")/lib/pool-creds.bh-11972.sh" || exit 1
pool_creds "$H"

run_pool() { # one tick
  ( export PATH="$T/fakebin:$PATH" HARNESS="$H" FLEET_CONF="$H/fleet.conf" \
           HARNESS_SECRET=test-secret JOBS_URL=https://jobs.invalid JOBS_BOX=hub \
           JOBS_RETRIES=0 JOBS_TIMEOUT=5 ROWS="$ROWS" FLY_SINK="$T/fly.txt" \
           SFTP_CNT="$T/sftp.cnt" SLEEP_SINK="$T/sleep.txt" REAL_SLEEP="$REAL_SLEEP" \
           FLY_API_TOKEN_project-5=tok FLY_BIN_DIR="$T/fakebin" "${LEASE_ENV[@]}" "$@"
    bash "$POOLSH" project-5 >/dev/null 2>&1 )
}
reset_tick() { # per-tick state; keeps state/pool-marks and ALERTS.log
  local p
  for p in "$QD"/*.json "$MD"/*.json "$H/state/pool/project-5"/* "$H/state/pool-sync-streak"; do
    [ -e "$p" ] && scratch_rm "$p"
  done
  : > "$ROWS"; rm -f "$ROWS.lastreason" "$T/stop" "$T/sftp.cnt"
  : > "$T/fly.txt"; : > "$T/sleep.txt"; : > "$LOG"
  return 0
}
reset_marks() { [ -e "$PM" ] && scratch_rm "$PM"; : > "$ALERTS"; return 0; }
queue_row() { printf 'project-5\t%s\t%s\tqueued\tfly\t0\t-\t-\t-\n' "$1" "${1#BH-}" >> "$ROWS"; }
tick() { # tick <key> [VAR=val ...]: one tick with <key> queued
  local k="$1"; shift
  reset_tick; queue_row "$k"
  printf '%s\n' "$((NOW-3000))" > "$H/state/pool/project-5/$k.spawns"
  run_pool "$@"
}
alerts() { grep -c "${1:-.}" "$ALERTS" 2>/dev/null || true; }

# ── C1 capacity failure with a token in stderr ─────────────────────────────
reset_marks
tick BH-1016 RUN_NOID=1 RUN_ERR=$'Error: could not reserve resource for machine: insufficient memory available to fulfill request\nAuthorization: Bearer fo1_secretTOKENvalue'
grep -q 'machine run error detail for BH-1016: rc=1 class=capacity live=0 :: Error: could not reserve resource' "$LOG" && ok \
  || bad "C1 no detail line: $(grep 'machine run' "$LOG")"
grep -q 'fo1_secret' "$LOG" && bad "C1 a token reached the log: $(grep fo1 "$LOG")" || ok
eq "C1 FAILED lines" 1 "$(grep -c 'machine run FAILED for BH-1016' "$LOG")"
awk '/machine run FAILED for BH-1016/{f=NR} /machine run error detail for BH-1016/{d=NR} END{exit !(f && d && f < d)}' "$LOG" && ok \
  || bad "C1 the detail line must follow the FAILED line: $(grep 'machine run' "$LOG")"
grep -q 'fly machine run produced no machine for BH-1016' "$ROWS.lastreason" 2>/dev/null && ok \
  || bad "C1 the unclaim still runs: '$(cat "$ROWS.lastreason" 2>/dev/null)'"
eq "C1 the row is queued again" queued "$(awk -F'\t' '$2=="BH-1016"{print $4}' "$ROWS")"

# ── C2 a long stderr: the first 300 characters ─────────────────────────────
LONG=$(for i in $(seq 1 100); do printf 'w%03d.ab ' "$i"; done)   # 800 chars
tick BH-1016 RUN_NOID=1 RUN_ERR="Error: $LONG"
R=$(grep 'machine run error detail for BH-1016' "$LOG" | sed 's/.* live=[0-9]* :: //')
eq "C2 head length" 300 "${#R}"
EXP=$(printf '%s' "Error: $LONG" | cut -c1-300)
eq "C2 head is the start of stderr" "$EXP" "$R"
HEX=$(printf 'abcdef0123%.0s' 1 2 3 4)                                  # 40 hex
PAD=$(printf 'y%.0s' $(seq 1 280))
tick BH-1016 RUN_NOID=1 RUN_ERR="Error: ${PAD:0:285} ${HEX}tail"
grep -q 'abcdef0123abcdef0123' "$LOG" && bad "C2b a token prefix across char 300 reached the log" || ok
grep -q 'machine run error detail for BH-1016' "$LOG" && ok || bad "C2b no detail line"

# ── C3 empty stderr, rc 0, no machine id ───────────────────────────────────
tick BH-1016 RUN_NOID=2
grep -q 'machine run error detail for BH-1016: rc=0 class=other live=0 :: (flyctl printed nothing)$' "$LOG" && ok \
  || bad "C3: $(grep 'machine run' "$LOG")"

# ── C4 0 real Fly calls: every Fly call went to the stub ───────────────────
grep -q '^fly machine run' "$T/fly.txt" && ok || bad "C4 the stub saw no machine run: $(cat "$T/fly.txt")"
grep -q 'agent start\|machine run' "$T/fly.txt" && ok || bad "C4 fly.txt is empty"

# ── A1-A3 three quota failures in the window -> one alert ──────────────────
reset_marks
QERR='Error: Your organization has reached its machine limit'
tick BH-1016 RUN_NOID=1 RUN_ERR="$QERR"
tick BH-1016 RUN_NOID=1 RUN_ERR="$QERR"
eq "A2 two quota failures: no alert" 0 "$(alerts 'Fly machine run failed')"
tick BH-1016 RUN_NOID=1 RUN_ERR="$QERR"
eq "A1 three quota failures: one alert" 1 "$(alerts 'Fly machine run failed')"
AL=$(grep 'Fly machine run failed' "$ALERTS")
grep -q 'class quota' <<<"$AL" && grep -q '3 times' <<<"$AL" \
  && grep -q 'live machines: 0' <<<"$AL" && grep -q -- '--id pool-fly-run-quota-project-5' "$ALERTS" && ok \
  || bad "A1 the alert must name the class, the count, the live machines and the id: $(cat "$ALERTS")"
tick BH-1016 RUN_NOID=1 RUN_ERR="$QERR"
eq "A3 a fourth failure: still one alert" 1 "$(alerts 'Fly machine run failed')"
eq "A3 the tsv holds 4 lines" 4 "$(wc -l < "$PM/_run-fails.tsv" | tr -d ' ')"
[ -s "$PM/_run-fails.quota.alerted" ] && ok || bad "A3 no alert stamp"

# ── A4 three stamps outside the window + one new -> no alert, 1 line ───────
reset_marks; mkdir -p "$PM"
for i in 1 2 3; do printf '%s\tquota\n' "$((NOW - 700))"; done > "$PM/_run-fails.tsv"
tick BH-1016 RUN_NOID=1 RUN_ERR="$QERR"
eq "A4 no alert" 0 "$(alerts 'Fly machine run failed')"
eq "A4 the tsv is pruned to 1 line" 1 "$(wc -l < "$PM/_run-fails.tsv" | tr -d ' ')"

# ── A5 two capacity + one quota -> no alert (per class) ────────────────────
reset_marks
tick BH-1016 RUN_NOID=1 RUN_ERR='no capacity available in region iad'
tick BH-1016 RUN_NOID=1 RUN_ERR='no capacity available in region iad'
tick BH-1016 RUN_NOID=1 RUN_ERR="$QERR"
eq "A5 no alert" 0 "$(alerts 'Fly machine run failed')"

# ── A6 three api failures -> no alert, no tsv line ─────────────────────────
reset_marks
for i in 1 2 3; do tick BH-1016 RUN_NOID=1 RUN_ERR='500 Internal Server Error'; done
eq "A6 no alert" 0 "$(alerts 'Fly machine run failed')"
[ -s "$PM/_run-fails.tsv" ] && bad "A6 an api failure was counted: $(cat "$PM/_run-fails.tsv")" || ok

# ── A7 the files are under state/pool-marks/<p>/, none under state/pool/<p>/ ─
reset_marks
for i in 1 2 3; do tick BH-1016 RUN_NOID=1 RUN_ERR="$QERR"; done
[ -s "$PM/_run-fails.tsv" ] && [ -s "$PM/_run-fails.quota.alerted" ] && ok || bad "A7 files not in $PM: $(ls -a "$PM" 2>&1)"
RF=$(find "$H/state/pool/project-5" -name '*run-fails*' 2>/dev/null)
[ -z "$RF" ] && ok || bad "A7 a file under state/pool/: $RF"

# ── S1-S6 the transient harness-sync retry ─────────────────────────────────
sftp_calls() { cat "$T/sftp.cnt" 2>/dev/null || echo 0; }
tick BH-1016 SFTP_FAILS=2 SFTP_ERR='Error: rate limited'
eq "S1 tries" 3 "$(sftp_calls)"
eq "S1 retry lines" 2 "$(grep -c 'harness sync try [12] of 3 failed (rate-limited) — retry for BH-1016' "$LOG")"
grep -q 'harness sync try 1 of 3 failed (rate-limited) — retry for BH-1016 in 5s :: Error: rate limited' "$LOG" && ok \
  || bad "S1 the retry line names its reason: $(grep 'sync try' "$LOG")"
eq "S1 backoff" "5 10" "$(grep -xE '5|10' "$T/sleep.txt" | tr '\n' ' ' | sed 's/ $//')"
grep -q 'harness sync FAILED' "$LOG" && bad "S1 a FAILED line after a passing retry" || ok

tick BH-1016 SFTP_FAILS=99 SFTP_ERR='read: connection reset by peer'
eq "S2 tries" 3 "$(sftp_calls)"
eq "S2 FAILED lines" 1 "$(grep -c 'harness sync FAILED to 1234567890abcd for BH-1016' "$LOG")"
eq "S2 one streak fail" 1 "$(cut -f1 "$H/state/pool-sync-streak/project-5.streak" 2>/dev/null)"
grep -q '(connection-reset)' "$LOG" && ok || bad "S2 the class: $(grep 'sync' "$LOG")"

tick BH-1016 SFTP_FAILS=99 SFTP_RC=124
eq "S3 rc 124 tries" 3 "$(sftp_calls)"
grep -q 'harness sync try 1 of 3 failed (timeout)' "$LOG" && ok || bad "S3 class timeout: $(grep 'sync' "$LOG")"

tick BH-1016 SFTP_FAILS=99 SFTP_ERR='Error: ssh: tunnel to fdaa::3 failed'
eq "S4 tries" 1 "$(sftp_calls)"
grep -q 'harness sync try' "$LOG" && bad "S4 a retry line for a non-transient error" || ok

tick BH-1016 SFTP_FAILS=1 SFTP_ERR='Error: machine 1234567890abcd is not started'
grep -q '1234567890abcd: not started yet' "$LOG" && ok || bad "S5 no boot-wait line: $(grep sync "$LOG")"
grep -q 'harness sync try' "$LOG" && bad "S5 a transient line on the boot-wait path" || ok
eq "S5 tries" 2 "$(sftp_calls)"

tick BH-1016 SFTP_FAILS=99 SFTP_ERR='Error: rate limited' POOL_SYNC_RETRY_TRIES=1
eq "S6 knob 1: tries" 1 "$(sftp_calls)"

# ── W6-W7 the walk writes and clears _walk-start ───────────────────────────
reset_marks; reset_tick
queue_row BH-1016; queue_row BH-1017
for k in BH-1016 BH-1017; do printf '%s\n' "$((NOW-3000))" > "$H/state/pool/project-5/$k.spawns"; done
# The per-row PR read takes 1.5 real seconds (GH_PR_SLOW_S in the gh stub),
# so the 1 s budget is spent once row 1 is decided, whatever the box speed.
run_pool POOL_TICK_BUDGET_S=1 GH_PR_SLOW_S=1.5
FIRST=$(grep -o 'spawned 1234567890abcd for BH-101[67]' "$LOG" | head -1 | sed 's/.* for //')
case "$FIRST" in BH-1016) OTHER=BH-1017 ;; BH-1017) OTHER=BH-1016 ;; *) OTHER="" ;; esac
[ -n "$OTHER" ] && ok || bad "W6 no row was spawned: $(cat "$LOG")"
eq "W6 the marker names the undecided row" "$OTHER.json" "$(cat "$PM/_walk-start" 2>/dev/null)"
grep -q "tick budget stop: the next walk starts at $OTHER.json" "$LOG" && ok || bad "W6 no budget-stop line: $(grep -i budget "$LOG")"
# W7: a walk with no budget stop removes it.
tick BH-1016
[ -e "$PM/_walk-start" ] && bad "W7 _walk-start was left after a walk with no budget stop" || ok

echo "fly-pool-spawn-reap: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
