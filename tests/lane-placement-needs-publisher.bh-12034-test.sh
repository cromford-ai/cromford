#!/bin/bash
# tests/lane-placement-needs-publisher.bh-12034-test.sh — BH-12034: a lane that
# needs an input snapshot and has no publisher never starts on Fly.
# hub-load: pl_dispatch reads its projects through bin/fleet-conf.sh, its row through bin/jobs-client.sh and alerts through bin/lane-alert.sh
#
#   S1  each catalog/lane-run-inputs.d/<lane>.publisher.txt lane has a line in
#       cron/lanes/579-lane-snapshot-publish.cron
#   S2  each lane in that cron file has a <lane>.publisher.txt
#   S3  each lane a schema.d row places fly or fly-dedicated, and that has a
#       manifest, is on the list and has a cron line
#   S4  the S3 check on this tree plus the two October rows as a fixture
#       fragment fails and names both lanes
#   N1  the guard table through pl_dispatch: where the runs go, and the alerts;
#       lp_needs_snapshot and lp_has_publisher on the same lanes
#   N2  a fly row, a manifest, no publisher: every project starts on the hub,
#       nothing is posted to /api/lane-runs, the line names the cause
#   N3  a second dispatch: still 1 alert
#   N4  a lane with a publisher, and a lane with no manifest: fly, 0 alerts
#   N5  the publisher file is added: the next dispatch resolves the alert, and
#       the one after it does not call the resolve again. A settings outage
#       resolves nothing
#   N6  fly-dedicated with no publisher runs on the hub
#
# pl_dispatch, the placement lib and the alert are the real ones, over real
# curl against the REAL jobs worker (tests/lib/lane-runs-worker.bh-6124.mjs).
# Run from anywhere: tests/lane-placement-needs-publisher.bh-12034-test.sh (exit 0 = pass)
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
SRV="$DIR/tests/lib/lane-runs-worker.bh-6124.mjs"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }

# --- the list and the cron file ----------------------------------------------
# listed <root> — the lanes with a publisher file, sorted.
listed() {
  local f
  for f in "$1"/catalog/lane-run-inputs.d/*.publisher.txt; do
    [ -f "$f" ] || continue
    f="${f##*/}"; printf '%s\n' "${f%.publisher.txt}"
  done | LC_ALL=C sort
}
# published <root> — the lanes the cron file publishes, sorted. A line with no
# --lane is blocked-resolver (the default of bin/lane-snapshot-publish.sh).
published() {
  local line
  while IFS= read -r line; do
    case "$line" in '#'*) continue ;; *bin/lane-snapshot-publish.sh*) ;; *) continue ;; esac
    if [[ $line =~ --lane[[:space:]]+([A-Za-z0-9._-]+) ]]; then printf '%s\n' "${BASH_REMATCH[1]}"; else echo blocked-resolver; fi
  done < "$1/cron/lanes/579-lane-snapshot-publish.cron" | LC_ALL=C sort
}
# fly_lanes <root> — the lanes a schema fragment places fly or fly-dedicated,
# by a lane row or a project row (lane_placement.<lane>.<project>).
fly_lanes() {
  grep -hoE "'lane_placement\.[a-z0-9._-]+'[[:space:]]*,[[:space:]]*'fly(-dedicated)?'" "$1"/worker/jobs/schema.d/*.sql \
    | sed -E "s/^'lane_placement\.([a-z0-9_-]+).*/\1/" | LC_ALL=C sort -u
}
# check_s3 <root> — rc 0 when each fly lane with a manifest is served; prints
# one line per lane that is not.
check_s3() {
  local r="$1" l rc=0 li pu
  li=$(listed "$r"); pu=$(published "$r")
  while IFS= read -r l; do
    [ -n "$l" ] || continue
    [ -f "$r/catalog/lane-run-inputs.d/$l.ro" ] || [ -f "$r/catalog/lane-run-inputs.d/$l.rw" ] \
      || [ -f "$r/catalog/lane-run-inputs.d/$l.wo" ] || continue
    grep -qxF -- "$l" <<<"$li" || { echo "    $l: placed fly, no $l.publisher.txt"; rc=1; }
    grep -qxF -- "$l" <<<"$pu" || { echo "    $l: placed fly, no publish line"; rc=1; }
  done <<<"$(fly_lanes "$r")"
  return "$rc"
}

echo "S1-S4: the publisher list"
LISTED=$(listed "$DIR"); PUBLISHED=$(published "$DIR")
[ "$(grep -c . <<<"$PUBLISHED")" -ge 6 ] && ok "S0 the cron file parses to $(grep -c . <<<"$PUBLISHED") lanes" || bad "S0 cron lanes: $PUBLISHED"
X=$(LC_ALL=C comm -23 <(printf '%s\n' "$LISTED") <(printf '%s\n' "$PUBLISHED"))
[ -n "$LISTED" ] && [ -z "$X" ] && ok "S1 each listed lane has a publish line" || bad "S1 listed with no publish line: ${X:-the list is empty}"
X=$(LC_ALL=C comm -13 <(printf '%s\n' "$LISTED") <(printf '%s\n' "$PUBLISHED"))
[ -z "$X" ] && ok "S2 each published lane is listed" || bad "S2 published and not listed: $(tr '\n' ' ' <<<"$X")"
FL=$(fly_lanes "$DIR")
grep -qx blocked-resolver <<<"$FL" && grep -qx mr-red <<<"$FL" && ok "S3 the reader finds the fly rows of blocked-resolver and mr-red" || bad "S3 fly lanes: $FL"
O=$(check_s3 "$DIR") && ok "S3 each lane a fragment places on fly with a manifest is served" || bad "S3 $O"
S="$T/s4"
mkdir -p "$S/catalog" "$S/cron/lanes" "$S/worker/jobs/schema.d"
cp -r "$DIR/catalog/lane-run-inputs.d" "$S/catalog/"
cp "$DIR/cron/lanes/579-lane-snapshot-publish.cron" "$S/cron/lanes/"
cp "$DIR"/worker/jobs/schema.d/*.sql "$S/worker/jobs/schema.d/"
check_s3 "$S" >/dev/null && ok "S4 the copied tree passes" || bad "S4 the copied tree fails before the fixture"
cat > "$S/worker/jobs/schema.d/209901010000-fixture.sql" <<'SQL'
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('lane_placement.pr-url-reconcile','fly','fixture','fixture','2026-10-17T09:30:00Z'),
  ('lane_placement.review-rescue','fly','fixture','fixture','2026-10-17T09:30:00Z');
SQL
O=$(check_s3 "$S"); RC=$?
[ "$RC" != 0 ] && grep -q 'pr-url-reconcile: placed fly, no publish line' <<<"$O" && grep -q 'review-rescue: placed fly, no publish line' <<<"$O" \
  && ok "S4 the two October rows fail the check, both named" || bad "S4 rc=$RC: $O"

# --- pl_dispatch --------------------------------------------------------------
finish() { echo "lane-placement-needs-publisher: $PASS passed, $FAIL failed"; [ "$FAIL" = 0 ]; exit; }
for c in node jq curl flock; do
  command -v "$c" >/dev/null 2>&1 || { echo "SKIP N1-N6: $c missing"; finish; }
done
H="$T/h"
mkdir -p "$H/bin" "$H/logs" "$H/locks" "$H/state" "$H/env" "$H/flags" "$H/catalog/lane-run-inputs.d"
for L in bin/project-lane-run.sh bin/lib/project-lanes.sh bin/fleet-conf.sh bin/jobs-client.sh bin/alert-line.sh bin/lane-alert.sh; do
  ( cd "$DIR" && scratch_install_closure "$L" "$H" ) >/dev/null 2>&1 || bad "setup: could not install $L"
done
chmod +x "$H/bin/"*.sh 2>/dev/null
export HARNESS="$H" FLEET_CONF="$H/fleet.conf"
export HARNESS_SECRET=fixture-harness-secret GH_TOKEN=tok-fixture-default
export JOBS_SETTINGS_CACHE_S=0 JOBS_RETRIES=0 JOBS_OVERLOAD_RETRIES=0
export BOX_NAME=fixture-box
for i in 1 2 3; do printf 'p%s o/p%s - - 2 box-p%s 192.0.2.%s\n' "$i" "$i" "$i" "$i"; done > "$H/fleet.conf"
cat > "$H/bin/fake-lane.sh" <<EOF
#!/bin/bash
printf '%s\n' "\${@: -1}" >> "$T/runs.txt"
EOF
chmod +x "$H/bin/fake-lane.sh"
MD="$H/catalog/lane-run-inputs.d"
# manifest <lane> [suffix] — the real pr-url-reconcile manifest under another name.
manifest() { cp "$DIR/catalog/lane-run-inputs.d/pr-url-reconcile.${2:-rw}" "$MD/$1.${2:-rw}"; }
publisher() { echo '# fixture' > "$MD/$1.publisher.txt"; }

WPID=""
srv() {
  : > "$T/w.log"; : > "$T/w.port"
  node "$SRV" "$T/w.log" > "$T/w.port" 2> "$T/w.err" &
  WPID=$!
  for _ in $(seq 1 200); do [ -s "$T/w.port" ] && break; kill -0 "$WPID" 2>/dev/null || break; sleep 0.05; done  # soak-ok: a poll for the port file, 10 s at most, it ends at once when the file is there
  PORT=$(head -1 "$T/w.port")
  if [ -z "$PORT" ]; then wait "$WPID"; return $?; fi
}
trap '[ -z "$WPID" ] || kill "$WPID" 2>/dev/null' EXIT
srv; RC=$?
if [ "$RC" = 3 ]; then echo "SKIP N1-N6: node:sqlite unavailable"; finish; fi
[ -n "$PORT" ] || { echo "setup: worker did not start: $(cat "$T/w.err")"; exit 1; }
export JOBS_URL="http://127.0.0.1:$PORT"
setting() { curl -sS -X PUT "$JOBS_URL/__setting" -d "$(jq -nc --arg k "$1" --arg v "$2" '{key:$k,value:$v}')" >/dev/null; }

# shellcheck source=bin/lib/project-lanes.sh
. "$H/bin/lib/project-lanes.sh" || { echo "setup: project-lanes.sh did not load"; exit 1; }
# go <lane> — one dispatch. Sets OUT, NRUN (hub runs), NPOST (enqueue calls).
go() {
  local p
  : > "$T/runs.txt"; : > "$T/w.log"
  pl_dispatch "$1" 0 "$H/bin/fake-lane.sh" > "$T/out.txt" 2> "$T/dispatch.err"; DRC=$?
  for p in $(jobs -p); do [ "$p" = "$WPID" ] || wait "$p"; done
  OUT=$(cat "$T/out.txt"); NRUN=$(grep -c . "$T/runs.txt"); NPOST=$(grep -c '^POST /api/lane-runs' "$T/w.log")
}
# nal <lane> — the alert lines about the lane; nres <lane> — its RESOLVED lines.
nal() { grep -F "[orchestrator/$1] " "$H/logs/ALERTS.log" 2>/dev/null | grep -vc 'RESOLVED:'; }
nres() { grep -F "[orchestrator/$1] RESOLVED:" "$H/logs/ALERTS.log" 2>/dev/null | grep -c .; }
# nstate — how often lane-alert.sh handled the snap id.
nstate() { grep 'lane-no-publisher-snap' "$H/logs/alerts-state.log" 2>/dev/null | grep -c .; }

echo "N2 N3: a fly row, a manifest, no publisher"
setting lane_placement.snap fly; manifest snap
go snap
[ "$DRC" = 0 ] && ok "N2 pl_dispatch rc 0" || bad "N2 rc=$DRC"
[ "$NRUN" = 3 ] && ok "N2 the 3 projects start on the hub" || bad "N2 hub runs: $NRUN ($OUT)"
[ "$NPOST" = 0 ] && ok "N2 nothing is posted to /api/lane-runs" || bad "N2 enqueue posts: $(cat "$T/w.log")"
case "$OUT" in *"; placed: 0 fly, 3 hub (lane_placement.snap=fly; no snapshot publisher)"*) ok "N2 the line names no snapshot publisher" ;; *) bad "N2 line: $OUT" ;; esac
[ "$(nal snap)" = 1 ] && ok "N2 one alert" || bad "N2 alerts: $(cat "$H/logs/ALERTS.log" 2>/dev/null)"
A=$(cat "$H/logs/ALERTS.log" 2>/dev/null)
for w in lane_placement.snap=fly catalog/lane-run-inputs.d/snap.publisher.txt cron/lanes/579-lane-snapshot-publish.cron; do
  case "$A" in *"$w"*) ok "N2 the alert names $w" ;; *) bad "N2 the alert lacks $w: $A" ;; esac
done
[ "$(jq -r .severity "$H/state/alerts/lane-no-publisher-snap.json" 2>/dev/null)" = warn ] && ok "N2 the alert is a warn with its own id" || bad "N2 no state/alerts/lane-no-publisher-snap.json with severity warn"
go snap
[ "$NRUN" = 3 ] && [ "$(nal snap)" = 1 ] && ok "N3 a second dispatch: 3 hub runs, still 1 alert" || bad "N3 runs=$NRUN alerts=$(nal snap)"

echo "N1 N4 N6: the guard table"
setting lane_dedicated.lanes ded
setting lane_placement.ded fly-dedicated; manifest ded
setting lane_placement.served fly;        manifest served; publisher served
setting lane_placement.plain fly
setting lane_placement.athub hub;         manifest athub
setting lane_placement.near fly;          manifest near;   publisher near-x
setting lane_placement.onlyro fly;        manifest onlyro ro
yn() { if command -v "$1" >/dev/null 2>&1 && "$1" "$2"; then printf y; else printf n; fi; }
# <lane> <needs> <has> <hub runs> <enqueue posts> <alerts> <case>
while read -r l needs has runs posts al what; do
  G="$(yn lp_needs_snapshot "$l")$(yn lp_has_publisher "$l")"
  [ "$G" = "$needs$has" ] && ok "N1 $l: needs=$needs has=$has" || bad "N1 $l: got '$G', want '$needs$has'"
  go "$l" </dev/null
  [ "$NRUN $NPOST $(nal "$l")" = "$runs $posts $al" ] && ok "$what: $runs hub runs, $posts enqueue, $al alert" \
    || bad "$what: runs=$NRUN posts=$NPOST alerts=$(nal "$l") ($OUT)"
done <<'CASES'
ded y n 3 0 1 N6 fly-dedicated with no publisher
served y y 0 1 0 N4 a served lane
plain n n 0 1 0 N4 a lane with no manifest
athub y n 3 0 0 N1 a hub lane
near y n 3 0 1 N1 a publisher of a similar name only
onlyro y n 3 0 1 N1 a manifest with .ro only
CASES
touch "$MD/onlywo.wo"
[ "$(yn lp_needs_snapshot onlywo)" = y ] && ok "N1 a .wo file is a manifest" || bad "N1 .wo is not read"

echo "N5: the resolve"
GOOD="$JOBS_URL"
JOBS_URL="http://127.0.0.1:9"; go snap; JOBS_URL="$GOOD"  # soak-ok: port 9 has no listener, the case needs a refused connection
case "$OUT" in *"settings unreadable"*) ok "N5 the outage case is an unreadable row" ;; *) bad "N5 outage line: $OUT" ;; esac
[ "$NRUN" = 3 ] && [ "$(nal snap)" = 1 ] && [ "$(nres snap)" = 0 ] && ok "N5 a settings outage resolves nothing" || bad "N5 runs=$NRUN alerts=$(nal snap) resolved=$(nres snap)"
publisher snap
go snap
[ "$NRUN" = 0 ] && [ "$NPOST" = 1 ] && ok "N5 with the publisher file the lane goes to Fly" || bad "N5 runs=$NRUN posts=$NPOST: $OUT"
[ "$(nres snap)" = 1 ] && ok "N5 the alert resolves" || bad "N5 log: $(cat "$H/logs/ALERTS.log" 2>/dev/null)"
NS=$(nstate)
go snap
[ "$NS" -ge 1 ] && [ "$(nres snap)" = 1 ] && [ "$(nstate)" = "$NS" ] \
  && ok "N5 a closed alert is not resolved again" || bad "N5 resolves=$(nres snap), state lines $NS then $(nstate)"
finish
