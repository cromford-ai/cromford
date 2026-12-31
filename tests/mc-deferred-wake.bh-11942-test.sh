#!/bin/bash
# tests/mc-deferred-wake.bh-11942-test.sh — BH-11942: a `merge-conductor-pr`
# row that ends with work deferred to the hub rings the conductor for that PR
# in the next minute.
#
# hub-load: writes a fake bin/jobs-client.sh and a fake bin/merge-conductor.sh into the scratch tree; the claim is about what the real minute lane starts, so the lane script runs whole.
#
# The REAL bin/merge-conductor-wake.sh runs in a scratch harness with the REAL
# kw_conductor. The conductor is a recorder of MC_ONLY_PR and gh is a stub.
#   D cases: a fake jobs client over files (rows.json, wakes.json, cursor-<box>).
#   R cases: the REAL jobs worker on 127.0.0.1 (tests/lib/mc-wake-worker.bh-6975.mjs).
#   U cases: the pure functions of bin/lib/mc-deferred-wake.sh.
# Zero network calls outside 127.0.0.1.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/mc-deferred-wake.bh-11942-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/wait-for.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
SRV="$DIR/tests/lib/mc-wake-worker.bh-6975.mjs"
LIB="$DIR/bin/lib/mc-deferred-wake.sh"
ROUTE="$DIR/worker/jobs/src/routes/lane-runs-finished.js"
SCRIPT_REL=bin/merge-conductor-wake.sh
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
for c in node jq curl flock setsid; do
  command -v "$c" >/dev/null 2>&1 || { echo "SKIP: $c missing"; exit 0; }
done
for f in "$LIB" "$ROUTE"; do [ -s "$f" ] && ok "source exists: ${f#"$DIR"/}" || bad "missing source ${f#"$DIR"/}"; done

SLUG=Example-Org/example-repo
LSLUG=example-org/example-repo
H1=$(printf '1%.0s' $(seq 1 40)); H2=$(printf '2%.0s' $(seq 1 40)); H3=$(printf '3%.0s' $(seq 1 40))
T0=1792000000
LANE_REGISTRY=$(cd "$DIR" && . bin/lib/lanes-registry.sh && lanes_json_path "$DIR") \
  || { echo "setup: the lane registry did not compose"; exit 1; }
export LANE_REGISTRY
PIDS=()
trap 'for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done; __scratch_exit_trap' EXIT

mkdir -p "$T/ghbin"
cat > "$T/ghbin/gh" <<'STUB'
#!/bin/bash
[ "${1:-}" = api ] || exit 0
shift; P=""
while [ $# -gt 0 ]; do
  case "$1" in -i) ;; -X|-H|--jq) shift ;; *) P="$1" ;; esac; shift
done
echo "$P" >> "$GHFIX/calls"
F="$GHFIX/$(printf '%s' "$P" | tr '/' '_').json"
if [ -e "$F" ]; then printf 'HTTP/2 200\r\ncontent-type: application/json\r\n\r\n'; cat "$F"; exit 0; fi
printf 'HTTP/2 500\r\ncontent-type: application/json\r\n\r\n{"message":"fixture: no answer"}'; exit 1
STUB
chmod +x "$T/ghbin/gh"
export PATH="$T/ghbin:$PATH"

N=0
# base — a new scratch harness H: the lane's closure and the recorder conductor.
base() {
  N=$((N+1)); H="$T/h$N"
  mkdir -p "$H/bin/lib" "$H/logs" "$H/locks" "$H/state/merge-conductor" "$H/env" "$H/flags" "$H/fx" "$T/gh$N"
  cat > "$H/bin/merge-conductor.sh" <<'STUB'
#!/bin/bash
printf '%s\n' "${MC_ONLY_PR:-ALL}" >> "$STUB_CALLS"
STUB
  [ "${1:-}" = fake ] && cat > "$H/bin/jobs-client.sh" <<'STUB'
# fake jobs client: files under $HARNESS/fx. A `fail-<what>` file fails that call.
FX="$HARNESS/fx"
flag_active() { [ -e "$HARNESS/flags/$1" ]; }
_jobs_req() {
  echo "$1 $2" >> "$FX/requests"
  case "$1 $2" in
    "GET /api/wakes/cursor?all=1") echo '{"max_id":5}' ;;
    "GET /api/wakes?since="*) cat "$FX/wakes.json" ;;
    "GET /api/lane-runs/finished?"*)
      [ -e "$FX/fail-rows" ] && return 1
      local s; s=$(sed -n 's/.*[?&]since=\([0-9]*\).*/\1/p' <<<"$2")
      jq -c --arg s "$s" --argjson now "$MC_WAKE_NOW" --slurpfile x "$FX/extra.json" '
        ($now - 5) as $u
        | {rows: (if $s == "" then [] else [.[] | select(.finished_at != null)
              | (.finished_at | fromdateiso8601) as $f | select($f > ($s | tonumber) and $f <= $u)] end),
           cursor: ([$u, (if $s == "" then 0 else ($s | tonumber) end)] | max),
           clamped: false, truncated: false, overflow: false} + $x[0]' "$FX/rows.json" ;;
    *) return 1 ;;
  esac
}
wake_cursor_get() { cat "$FX/cursor-$1" 2>/dev/null; return 0; }
wake_cursor_put() {
  echo "PUT cursor $1 $2" >> "$FX/requests"
  [ -e "$FX/fail-put-$1" ] && return 2
  echo "$2" > "$FX/cursor-$1"
}
STUB
  ( cd "$DIR" && scratch_install_closure "$SCRIPT_REL" "$H" && scratch_install_closure bin/jobs-client.sh "$H" \
    && scratch_install_closure bin/fleet-conf.sh "$H" ) >/dev/null 2>&1 || bad "setup: closure install"
  chmod +x "$H/bin/"*.sh 2>/dev/null
  # A project name may hold a dot, so the key splits from the right.
  printf 'proj %s https://proj.example /api/board 0 local -\n' "$SLUG" > "$H/fleet.conf"
  printf 'dot.proj Example-Org/dotted https://dot.example /api/board 0 local -\n' >> "$H/fleet.conf"
  : > "$T/calls$N"; : > "$T/gh$N/calls"
  export HARNESS="$H" FLEET_CONF="$H/fleet.conf" STUB_CALLS="$T/calls$N" GHFIX="$T/gh$N"
  export HARNESS_SECRET=fixture-harness-secret JOBS_SETTINGS_CACHE_S=0 JOBS_RETRIES=0 JOBS_OVERLOAD_RETRIES=0
  export LANE_GATE_CACHE_S=0 BOX_NAME=hub GH_ETAG=0 MC_WAKE_NOW="$T0" JOBS_URL="http://127.0.0.1:9" # soak-ok: discard port, no server; the fake client never calls it
  unset MC_WAKE_BUDGET MC_WAKE_WAKES MC_WAKE_MIN_S MC_WAKE_MAX_AGE_S MC_WAKE_SHA_LOOKUPS MC_KEYED_WAKE MC_KEYED_WAKE_MIN_S MC_H
  unset MC_WAKE_DEFERRED MC_WAKE_DEFERRED_ROWS MC_WAKE_DEFERRED_SETTLE_S
}
# fresh — a D-case harness: no wakes, the deferral cursor 100 s back.
fresh() {
  base fake
  echo '{"wakes":[]}' > "$H/fx/wakes.json"; echo '[]' > "$H/fx/rows.json"; echo '{}' > "$H/fx/extra.json"
  : > "$H/fx/requests"
  echo 5 > "$H/fx/cursor-merge-conductor-wake"; echo $((T0 - 100)) > "$H/fx/cursor-merge-conductor-deferred"
}
iso() { date -u -d "@$1" '+%Y-%m-%dT%H:%M:%SZ'; }
# key <project> <pr> <head40> — by the real writer of the run key.
key() { ( . "$DIR/bin/lib/mc/fly-workers.sh" >/dev/null 2>&1; mc_fly_run_key "$1" "$2" "$3" ); }
RID=700
# row <run key> <prof line|null> [age_s|live] [rc] [status] — append one row.
row() {
  local at; RID=$((RID+1))
  if [ "${3:-42}" = live ]; then at=null; else at="\"$(iso $((MC_WAKE_NOW - ${3:-42})))\""; fi
  jq -c --argjson id "$RID" --arg p "$1" --arg l "$2" --argjson at "$at" --argjson rc "${4:-0}" --arg st "${5:-done}" \
    '. + [{id:$id, project:$p, status:$st, rc:$rc, prof_line:(if $l == "null" then null else $l end), finished_at:$at}]' \
    "$H/fx/rows.json" > "$H/fx/rows.new" && mv "$H/fx/rows.new" "$H/fx/rows.json"
}
prof() { printf 'PROF mc-pr state=%s reason=%s deferred=%s' "$1" "$2" "$3"; }
# head <slug-lower> <pr> <head40> [state] — GitHub names <pr> open at that head.
head_is() {
  jq -nc --argjson n "$2" --arg s "$3" --arg st "${4:-open}" '[{number:$n, state:$st, head:{sha:$s}}]' \
    > "$GHFIX/$(printf 'repos/%s/commits/%s/pulls' "$1" "${3:0:12}" | tr '/' '_').json"
}
no_head() { echo '[]' > "$GHFIX/$(printf 'repos/%s/commits/%s/pulls' "$1" "${2:0:12}" | tr '/' '_').json"; }
LOGF() { printf '%s' "$H/logs/merge-conductor-wake-cron.log"; }
cnt() { grep -cF -- "$1" "$(LOGF)" 2>/dev/null; }
calls() { grep -c . "$STUB_CALLS"; }
called() { [ "$(calls)" -ge "$1" ]; }
# run — the lane once, then wait until each started keyed tick has written.
run() {
  "$H/$SCRIPT_REL" > "$T/run.out" 2>&1; RC=$?
  TICKS=$(( ${TICKS:-0} + $(cnt "action=tick") ))
  wait_for 5 called "$TICKS" 2>/dev/null
  sleep 0.2 # soak-ok: a short settle, so a ring that must not happen has time to show
}
# next — the log and the tick count of the last run are read; start the next one.
next() { : > "$(LOGF)"; }
wline() { grep -F "WAKE pr=$1 " "$(LOGF)" | head -1; }
reqs() { grep -cF -- "$1" "$H/fx/requests"; }
stampf() { mkdir -p "$H/state/merge-conductor/keyed-wake"; printf '%s' "$H/state/merge-conductor/keyed-wake/Example-Org_example-repo#$1"; }
carryf() { printf '%s' "$H/state/merge-conductor-wake/carry.tsv"; }
start() { fresh; TICKS=0; }

# ── U: the pure functions ────────────────────────────────────────────────────
if [ -r "$LIB" ]; then
  u() { ( . "$LIB"; "$@" ); }
  [ "$(u mdw_word "$(prof READY x land,rereview)")" = land,rereview ] && ok "U1 mdw_word prints the word" || bad "U1"
  for l in "" "PROF mc-pr state=READY reason=x deferred=-" "PROF mc-pr state=READY reason=x deferred=" \
           "PROF mc-pr state=READY reason=x" "PROF mc-project deferred=land" "withdrawn by=hub"; do
    u mdw_word "$l" >/dev/null && bad "U2 '$l' has no deferral" || ok "U2 no word in '${l:-<empty>}'"
  done
  [ "$(u mdw_key "$(key dot.proj 12 "$H1")")" = "dot.proj"$'\t'"12"$'\t'"${H1:0:12}" ] && ok "U3 mdw_key splits from the right" || bad "U3 $(u mdw_key "$(key dot.proj 12 "$H1")")"
  for k in demo demo.12 demo.x.111111111111 demo.12.11111111111 demo.12.zzzzzzzzzzzz .12.111111111111; do
    u mdw_key "$k" >/dev/null && bad "U4 '$k' is not a run key" || ok "U4 '$k' is not a run key"
  done
fi

# ── D1/D2: one ring, one line, never twice ───────────────────────────────────
start; row "$(key proj 11810 "$H1")" "$(prof READY prequeue-pending prequeuegroup)"; W=$RID; head_is "$LSLUG" 11810 "$H1"
run
[ "$RC" = 0 ] && [ "$(calls)" = 1 ] && grep -qx "$SLUG#11810" "$STUB_CALLS" \
  && ok "D1 one keyed tick for $SLUG#11810" || bad "D1 rc=$RC calls: $(cat "$STUB_CALLS") log: $(cat "$(LOGF)")"
grep -qF "WAKE pr=11810 event=fly-deferred head=${H1:0:12} deferred=prequeuegroup latency_s=42 repo=$SLUG wake=run$W action=tick reason=started" "$(LOGF)" \
  && [ "$(cnt "event=fly-deferred")" = 1 ] && ok "D1 one line: pr, head, word, latency_s=42" || bad "D1 log: $(cat "$(LOGF)")"
[ "$(cat "$H/fx/cursor-merge-conductor-deferred")" = $((T0 - 5)) ] && ok "D1 the cursor moved" || bad "D1 cursor"
grep -qF 'GET /api/lane-runs/finished?lane=merge-conductor-pr&settle_s=5&window_s=900&limit=100&since='$((T0 - 100)) "$H/fx/requests" \
  && [ "$(reqs "/api/lane-runs/finished")" = 1 ] && ok "D1 one read, with the knob defaults" || bad "D1 requests: $(cat "$H/fx/requests")"
next; MC_WAKE_MIN_S=0 run
[ "$(calls)" = 1 ] && [ "$(cnt "event=fly-deferred")" = 0 ] && ok "D2 a second pass does not ring again" || bad "D2 calls=$(calls): $(cat "$(LOGF)")"

# ── D3: nothing deferred, and a live row ─────────────────────────────────────
start; head_is "$LSLUG" 21 "$H1"; head_is "$LSLUG" 22 "$H2"
row "$(key proj 21 "$H1")" "$(prof READY x -)"; row "$(key proj 22 "$H2")" null live 0 claimed
run
[ "$(calls)" = 0 ] && [ "$(cnt "WAKE ")" = 0 ] && ok "D3 deferred=- and a live row: 0 calls, no line" || bad "D3 calls=$(calls): $(cat "$(LOGF)")"

# ── D-table: the decision rule ───────────────────────────────────────────────
# Every row is one PR of ONE lane run, so the cases are also proved side by side.
start; NAMES=(); WANT=(); PRS=(); PRN=100
hex() { printf '%-40s' "$1" | tr ' ' a; }   # the PR number leads, so each head12 is its own
# table <name> <yes|no|skip reason> <prof> [rc] [status] [age|live] [project] [key]
table() {
  PRN=$((PRN+1)); NAMES+=("$1"); WANT+=("$2"); PRS+=("$PRN")
  case "$1" in
    "head moved") no_head "$LSLUG" "$(hex $PRN)" ;;
    "PR closed") head_is "$LSLUG" "$PRN" "$(hex $PRN)" closed ;;
    "another PR has that head") head_is "$LSLUG" 999 "$(hex $PRN)" ;;
    "a dotted project") head_is example-org/dotted "$PRN" "$(hex $PRN)" ;;
    *) head_is "$LSLUG" "$PRN" "$(hex $PRN)" ;;
  esac
  row "${8:-$(key "${7:-proj}" "$PRN" "$(hex $PRN)")}" "$3" "${6:-42}" "${4:-0}" "${5:-done}"
}
table "READY prequeuegroup" yes "$(prof READY x prequeuegroup)"
table "WAIT_CI land,rereview" yes "$(prof WAIT_CI x land,rereview)"
table "READY hold" yes "$(prof READY x hold)"
table "a word with rc 1" yes "$(prof READY x land)" 1 failed
table "a dotted project" yes "$(prof READY x land)" 0 done 42 dot.proj
table "READY -" no "$(prof READY x -)"
table "HEAD_MOVED" no "$(prof HEAD_MOVED head-moved -)"
table "queued" no null 0 queued live
table "claimed" no null 0 claimed live
table "withdrawn" no "withdrawn by=hub reason=stale" 0 died
table "no prof line" no null
table "empty prof line" no ""
table "mc-project prof line" no "PROF mc-project prs=3 deferred=land"
table "head moved" head-moved "$(prof READY x land)"
table "PR closed" head-moved "$(prof READY x land)"
table "another PR has that head" head-moved "$(prof READY x land)"
table "no fleet project" unowned-repo "$(prof READY x land)" 0 done 42 ghost
run
for i in "${!PRS[@]}"; do
  P="${PRS[$i]}"; w="${WANT[$i]}"; L=$(wline "$P"); C=$(grep -c "#$P\$" "$STUB_CALLS")
  case "$w" in
    yes) [ "$C" = 1 ] && [[ "$L" =~ action=tick\ reason=started$ ]] ;;
    no) [ "$C" = 0 ] && [ -z "$L" ] ;;
    *) [ "$C" = 0 ] && [[ "$L" =~ action=skip\ reason=$w$ ]] ;;
  esac && ok "D-table ${NAMES[$i]}: $w" || bad "D-table ${NAMES[$i]}: want $w, calls $C, line '$L'"
done
[ "$(calls)" = 5 ] && grep -qx "Example-Org/dotted#105" "$STUB_CALLS" && ok "D-table 5 rings in all, the dotted project under its own repo" || bad "D-table calls: $(cat "$STUB_CALLS")"
start; row "proj.31" "$(prof READY x land)"; run
[ "$(calls)" = 0 ] && [[ "$(wline -)" =~ action=skip\ reason=no-key$ ]] && ok "D-table not a run key: no-key" || bad "D-table no-key: $(cat "$(LOGF)")"
K=$(key proj 31 "$H1")

# ── D4: the first tick plants ────────────────────────────────────────────────
start; rm -f "$H/fx/cursor-merge-conductor-deferred"
row "$K" "$(prof READY x land)"; head_is "$LSLUG" 31 "$H1"
run
[ "$(calls)" = 0 ] && [ "$(cat "$H/fx/cursor-merge-conductor-deferred" 2>/dev/null)" = $((T0 - 5)) ] \
  && [ "$(cnt "deferred: first tick")" = 1 ] && ok "D4 no cursor row: planted, 0 calls, one line" || bad "D4 calls=$(calls): $(cat "$(LOGF)")"

# ── D5: an old head ──────────────────────────────────────────────────────────
start; row "$(key proj 41 "$H2")" "$(prof READY x prequeuegroup)"; no_head "$LSLUG" "$H2"
run
[ "$(calls)" = 0 ] && [[ "$(wline 41)" =~ head=${H2:0:12}\ deferred=prequeuegroup\ .*action=skip\ reason=head-moved ]] \
  && ok "D5 an old head: skip head-moved" || bad "D5 calls=$(calls): $(cat "$(LOGF)")"

# ── D6: the switch ───────────────────────────────────────────────────────────
start; row "$K" "$(prof READY x land)"; head_is "$LSLUG" 31 "$H1"
mkdir -p "$H/state/merge-conductor-wake"
printf '%s#77\tfly-deferred head=%s deferred=land\t%s\trun9\n' "$SLUG" "${H1:0:12}" "$(iso $((T0 - 30)))" > "$(carryf)"
MC_WAKE_DEFERRED=0 run
[ "$RC" = 0 ] && [ "$(calls)" = 0 ] && [ "$(reqs "/api/lane-runs/finished")" = 0 ] \
  && [ "$(cat "$H/fx/cursor-merge-conductor-deferred")" = $((T0 - 100)) ] \
  && ok "D6 switch 0: 0 calls, 0 reads, the cursor stays" || bad "D6 calls=$(calls) requests: $(cat "$H/fx/requests")"
[[ "$(wline 77)" =~ wake=carry\ action=skip\ reason=deferred-off ]] && [ ! -s "$(carryf)" ] \
  && ok "D6 a carried deferral does not ring either" || bad "D6 carry: $(cat "$(LOGF)")"

# ── D7: a failed read ────────────────────────────────────────────────────────
start; row "$K" "$(prof READY x land)"; head_is "$LSLUG" 31 "$H1"; touch "$H/fx/fail-rows"
jq -nc --arg r "$SLUG" --arg at "$(iso $((T0 - 3)))" '{wakes:[{id:6, repo:$r, kind:"pr", key:"51", event:"pull_request.opened", at:$at}]}' > "$H/fx/wakes.json"
run
[ "$RC" = 0 ] && [ "$(calls)" = 1 ] && grep -qx "$SLUG#51" "$STUB_CALLS" \
  && ok "D7 a failed read rings nothing, exit 0, and the pr wake still rings" || bad "D7 rc=$RC calls: $(cat "$STUB_CALLS") $(cat "$(LOGF)")"
[ "$(cnt "deferred: ")" = 1 ] && [ "$(cnt "deferred: finished rows unreadable")" = 1 ] \
  && [ "$(cat "$H/fx/cursor-merge-conductor-deferred")" = $((T0 - 100)) ] && ok "D7 one line, the cursor stays" || bad "D7 log: $(cat "$(LOGF)")"

# ── D8: the kw_conductor limit carries ───────────────────────────────────────
d8() { start; row "$(key proj 61 "$H1")" "$(prof READY x land)"; head_is "$LSLUG" 61 "$H1"; S=$(stampf 61); date +%s > "$S"; run; }
d8
[ "$(calls)" = 0 ] && [[ "$(wline 61)" =~ action=carry\ reason=deduped ]] && [ "$(cnt "action=tick")" = 0 ] \
  && ok "D8 a fresh stamp: carry deduped, no tick line" || bad "D8 calls=$(calls): $(cat "$(LOGF)")"
echo $(( $(date +%s) - 60 )) > "$S"; next; run
[ "$(calls)" = 1 ] && [[ "$(wline 61)" =~ event=fly-deferred\ head=${H1:0:12}\ deferred=land\ latency_s=42\ .*wake=carry\ action=tick ]] \
  && [ ! -s "$(carryf)" ] && ok "D8 the aged stamp: the carry rings once" || bad "D8 paid calls=$(calls): $(cat "$(LOGF)")"
echo 0 > "$S"; next; run
[ "$(calls)" = 1 ] && ok "D8 and not again" || bad "D8 again calls=$(calls)"
d8; echo 0 > "$S"; no_head "$LSLUG" "$H1"; next; run
[ "$(calls)" = 0 ] && [[ "$(wline 61)" =~ wake=carry\ action=skip\ reason=head-moved ]] && [ ! -s "$(carryf)" ] \
  && ok "D8 the head moved in between: no ring" || bad "D8 moved calls=$(calls): $(cat "$(LOGF)")"
# A webhook wake of the same PR must not be lost behind a carried old head.
start; S=$(stampf 61); date +%s > "$S"
row "$(key proj 61 "$H1")" "$(prof READY x land)"; head_is "$LSLUG" 61 "$H1"
jq -nc --arg r "$SLUG" --arg at "$(iso $((T0 - 3)))" '{wakes:[{id:6, repo:$r, kind:"pr", key:"61", event:"pull_request.synchronize", at:$at}]}' > "$H/fx/wakes.json"
run; echo '{"wakes":[]}' > "$H/fx/wakes.json"; echo 0 > "$S"; no_head "$LSLUG" "$H1"; next; run
[ "$(calls)" = 1 ] && grep -qF "event=pull_request.synchronize" <<<"$(grep -F "action=tick" "$(LOGF)")" \
  && ok "D8 a pr wake carried beside an old-head deferral still rings" || bad "D8 lost wake calls=$(calls): $(cat "$(LOGF)")"

# ── D9: the cursor PUT fails ─────────────────────────────────────────────────
start; row "$K" "$(prof READY x land)"; head_is "$LSLUG" 31 "$H1"; touch "$H/fx/fail-put-merge-conductor-deferred"
run
[ "$RC" = 0 ] && [ "$(calls)" = 0 ] && [ "$(cnt "deferred: cursor PUT")" = 1 ] && [ "$(cnt "WAKE ")" = 0 ] \
  && ok "D9 a failed PUT rings nothing, one line" || bad "D9 calls=$(calls): $(cat "$(LOGF)")"
rm -f "$H/fx/fail-put-merge-conductor-deferred"; next; run
[ "$(calls)" = 1 ] && ok "D9 the next tick rings once" || bad "D9 next calls=$(calls)"

# ── D10: the budget is shared ────────────────────────────────────────────────
start; head_is "$LSLUG" 71 "$H1"; head_is "$LSLUG" 72 "$H2"
row "$(key proj 71 "$H1")" "$(prof READY x land)" 50; row "$(key proj 72 "$H2")" "$(prof READY x land)" 40
MC_WAKE_BUDGET=1 run
[ "$(calls)" = 1 ] && grep -qx "$SLUG#71" "$STUB_CALLS" && [[ "$(wline 72)" =~ action=carry\ reason=budget ]] \
  && ok "D10 budget 1: #71 rings, #72 is carried" || bad "D10 calls: $(cat "$STUB_CALLS") $(cat "$(LOGF)")"
[ "$(grep -c . "$GHFIX/calls")" = 1 ] && ok "D10 one head read, not two" || bad "D10 gh: $(cat "$GHFIX/calls")"
next; MC_WAKE_BUDGET=1 run
[ "$(calls)" = 2 ] && grep -qx "$SLUG#72" "$STUB_CALLS" && ok "D10 the next tick rings #72" || bad "D10 next: $(cat "$STUB_CALLS")"
# Old heads spend head reads, never more than the budget of them.
start; no_head "$LSLUG" "$H1"; no_head "$LSLUG" "$H2"
row "$(key proj 73 "$H1")" "$(prof READY x land)"; row "$(key proj 74 "$H2")" "$(prof READY x land)"
MC_WAKE_BUDGET=1 run
[ "$(grep -c . "$GHFIX/calls")" = 1 ] && [[ "$(wline 74)" =~ action=carry\ reason=budget ]] \
  && ok "D10 head reads are bounded by the budget" || bad "D10 reads: $(cat "$GHFIX/calls") $(cat "$(LOGF)")"
# Two rows of one PR.
start; head_is "$LSLUG" 75 "$H1"
row "$(key proj 75 "$H1")" "$(prof READY x land)" 50; row "$(key proj 75 "$H1")" "$(prof READY x hold)" 40
run
[ "$(calls)" = 1 ] && [ "$(cnt "action=skip reason=done-this-tick")" = 1 ] && ok "two rows of one PR: one ring" || bad "two rows calls=$(calls): $(cat "$(LOGF)")"

# ── D11: an unreadable head rings ────────────────────────────────────────────
start; row "$(key proj 81 "$H3")" "$(prof READY x land)"
run
[ "$(calls)" = 1 ] && [[ "$(wline 81)" =~ action=tick\ reason=head-unread ]] && ok "D11 an unreadable head rings, reason=head-unread" || bad "D11 calls=$(calls): $(cat "$(LOGF)")"

# ── D12: the registry ────────────────────────────────────────────────────────
for kv in MC_WAKE_DEFERRED=1 MC_WAKE_DEFERRED_ROWS=100 MC_WAKE_DEFERRED_SETTLE_S=5; do
  got=$(jq -r --arg e "${kv%=*}" '[.. | objects | select(.env? == $e) | "\(.default) \(.settable)"] | join(",")' "$LANE_REGISTRY")
  [ "$got" = "${kv#*=} true" ] && ok "D12 $kv, settable" || bad "D12 ${kv%=*}: '$got'"
done

# ── The log lines of a clamped and a cut read, and a missing lib ─────────────
start; echo '{"clamped":true,"truncated":true,"overflow":true}' > "$H/fx/extra.json"; run
[ "$(cnt "deferred: the cursor was older than 900s")" = 1 ] && [ "$(cnt "deferred: more than 100 rows")" = 1 ] \
  && ok "a clamped and an overflowed read say so" || bad "clamped/overflow log: $(cat "$(LOGF)")"
start; echo '{"truncated":true}' > "$H/fx/extra.json"; run
[ "$(cnt "deferred: read cut at 100 rows")" = 1 ] && ok "a cut read says the rest comes next tick" || bad "cut log: $(cat "$(LOGF)")"
start; row "$K" "$(prof READY x land)"; rm -f "$H/bin/lib/mc-deferred-wake.sh"; run
[ "$RC" = 0 ] && [ "$(calls)" = 0 ] && [ "$(cnt "mc-deferred-wake.sh missing")" = 1 ] && [ "$(cnt "tick wakes=0")" = 1 ] \
  && ok "a missing lib: one line, the lane goes on" || bad "missing lib rc=$RC: $(cat "$(LOGF)")"

# ── R: the real jobs worker ──────────────────────────────────────────────────
api() { curl -sS -X "$1" "$JOBS_URL$2" -H "authorization: Bearer $HARNESS_SECRET" -H 'content-type: application/json' ${3:+-d "$3"}; }
rstart() {
  base; TICKS=0; unset MC_WAKE_NOW
  : > "$T/w$N.port"
  node "$SRV" "$T/w$N.log" > "$T/w$N.port" 2> "$T/w$N.err" &
  WPID=$!; PIDS+=("$WPID")
  up() { [ -s "$T/w$N.port" ] || ! kill -0 "$WPID" 2>/dev/null; }
  wait_for 20 up
  PORT=$(head -1 "$T/w$N.port")
  if [ -z "$PORT" ]; then wait "$WPID"; [ "$?" = 3 ] && { echo "SKIP: node:sqlite unavailable"; return 1; }
    bad "setup: worker did not start: $(cat "$T/w$N.err")"; return 1; fi
  export JOBS_URL="http://127.0.0.1:$PORT" # soak-ok: the port the kernel gave this run
  export MC_WAKE_DEFERRED_SETTLE_S=0
  run; run; next   # the first tick plants the wakes cursor and ends, the second plants this one
  [ "$(calls)" = 0 ] || bad "setup: a planting tick rang"
  # Finished rows are second-grained and the cursor is exclusive.
  wait_until_epoch "$(date +%s)"
}
# finish <run key> <pr> <head> <prof> — enqueue, claim and report one row.
finish() {
  api POST /api/lane-runs "$(jq -nc --arg p "$1" --arg k "$SLUG#$2" --arg h "$3" \
    '{lane:"merge-conductor-pr", project:$p, args:["bin/merge-conductor-pr.sh","proj",$k,$h], by:"hub"}')" > "$T/enq"
  api POST /api/lane-runs/claim '{"machine":"fixture-m1"}' > "$T/claim"
  FID=$(jq -r '.id // .run.id // empty' "$T/claim")
  api POST "/api/lane-runs/$FID/report" "$(jq -nc --arg l "$4" '{machine:"fixture-m1", rc:0, prof:$l}')" > "$T/rep"
  jq -e '.status == "done"' "$T/rep" >/dev/null 2>&1 || bad "setup: report: $(cat "$T/enq" "$T/claim" "$T/rep")"
}
if rstart; then
  head_is "$LSLUG" 91 "$H1"
  finish "$(key proj 91 "$H1")" 91 "$H1" "$(prof READY prequeue-pending prequeuegroup)"
  run
  [ "$(calls)" = 1 ] && grep -qx "$SLUG#91" "$STUB_CALLS" \
    && [[ "$(wline 91)" =~ deferred=prequeuegroup\ latency_s=[0-9]{1,2}\ repo=$SLUG\ wake=run$FID\ action=tick ]] \
    && ok "R1 enqueue, claim, report through the real routes: one ring" || bad "R1 calls=$(calls): $(cat "$(LOGF)") $(grep lane-runs "$T/w$N.log")"
  next; run
  [ "$(calls)" = 1 ] && ok "R1 the real cursor holds: no second ring" || bad "R1 again calls=$(calls)"

  rstart
  curl -sS -X PUT "$JOBS_URL/__setting" -d '{"key":"lane.merge-conductor-wake.mc_wake_deferred","value":"0"}' >/dev/null
  head_is "$LSLUG" 92 "$H2"
  finish "$(key proj 92 "$H2")" 92 "$H2" "$(prof READY x land)"
  B=$(grep -c "/api/lane-runs/finished" "$T/w$N.log")
  run
  [ "$RC" = 0 ] && [ "$(calls)" = 0 ] && [ "$(grep -c "/api/lane-runs/finished" "$T/w$N.log")" = "$B" ] \
    && ok "R2 the settings row at 0: 0 calls, 0 reads" || bad "R2 calls=$(calls): $(cat "$(LOGF)")"
  curl -sS -X PUT "$JOBS_URL/__setting" -d '{"key":"lane.merge-conductor-wake.mc_wake_deferred","value":"1"}' >/dev/null
  next; run
  [ "$(calls)" = 1 ] && ok "R2 the row back at 1: the same row rings" || bad "R2 on calls=$(calls): $(cat "$(LOGF)")"
fi

echo "mc-deferred-wake.bh-11942: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
