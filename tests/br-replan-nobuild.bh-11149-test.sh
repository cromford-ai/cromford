#!/bin/bash
# tests/br-replan-nobuild.bh-11149-test.sh — BH-11149: a queued re-plan that
# never builds raises ONE warn alert with the job key, after
# BR_REPLAN_NOBUILD_ALERT_SECS.
#
# THE INCIDENT (2026-11-30, project-6 TK-3979). A stale re-plan queued on
# 2026-11-28 had no build and no PR two days later. The rebuild rung read
# "rebuild already in flight" every tick and nothing said so.
#
#   N1 a job 5 h old, queue row `queued` -> one alert (id replan-nobuild:<p>:<job>,
#      the job key in the text), replan_nobuild_alerted set; a second call ->
#      no alert and no queue read
#   N2 `claimed` -> no alert. N3 1 h old -> no alert and no queue read.
#   N4 the queue read fails -> no alert, one say line. N4b no row -> alert.
#   N5 the knob 0 -> nothing at all. N5b observe mode -> a WOULD line, no read, no write
#   N6 the job id comes from a stale-replan attempt's `(job …)`; not pool-
#      routed: a build dir newer than the job -> no alert, none -> alert
#   N7 bin/lib/br/discovery.sh and bin/lib/br/opt/stale.sh each call brct_nobuild once
#   N8 br_opt_stale_rung (REAL, bin/lib/br/opt/stale.sh) waiting for the
#      re-plan's PR past the window -> the alert
#   Z  no vendor call
# Run: HARNESS_TEST_SANDBOX=1 bash tests/br-replan-nobuild.bh-11149-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: br-replan-nobuild.bh-11149: $1"; }
command -v jq >/dev/null || { echo "FAIL: jq missing"; exit 1; }
. "$DIR/tests/lib/br-9437.sh" || exit 1
FRAG="$DIR/bin/blocked-resolver.d/bh-11149-cap-terminal.sh"
STALE="$DIR/bin/lib/br/opt/stale.sh"
DISC="$DIR/bin/lib/br/discovery.sh"
[ -r "$FRAG" ] && ok || bad "N0 $FRAG is missing"
[ -r "$DIR/catalog/lanes.d/blocked-resolver.knobs.d/BR_REPLAN_NOBUILD_ALERT_SECS.json" ] && ok || bad "N0 the knob row BR_REPLAN_NOBUILD_ALERT_SECS is missing"

bl9_extract "$DIR" "$T" br_cap_key br_rkey br_file br_load br_save br_record br_set_field br_num br_json_edit || exit 1
bl9_tripwire "$T" || exit 1
H="$T/h"; mkdir -p "$H/bin" "$H/state/blocked-resolver/tproj" "$H/builds"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/alerts.txt"\nexit 0\n' "$T" > "$H/bin/lane-alert.sh"
chmod +x "$H/bin/lane-alert.sh"
URL=https://github.com/o/r/pull/9
# Pinned clock: 2026-11-30T12:00:00Z.
NOW0=1796040000
cat > "$T/drv.sh" <<EOF
set -u
PATH="$T/fakebin:\$PATH"
H="$H"; ST="$H/state/blocked-resolver"; LOG="$T/say.txt"; OBSERVE=0
STAMP() { echo 2026-11-30T12:00:00Z; }
say() { printf '%s\n' "\$*" >> "\$LOG"; }
job_ledger_put() { return 0; }
# \$T/qmode: queued | claimed | done | down (rc 1) | none (rc 2)
queue_row() { echo "\$*" >> "$T/qrow.txt"; case "\$(cat "$T/qmode" 2>/dev/null)" in
  claimed) printf 'claimed\t2026-11-30T07:00:00Z\tpool-1\t-\t-' ;; done) printf 'done\t2026-11-30T07:00:00Z\tpool-1\t-\t-' ;; down) return 1 ;; none) return 2 ;;
  *) printf 'queued\t2026-11-30T07:00:00Z\t-\t-\t-' ;; esac; }
br_pool_routed() { [ ! -e "$T/notpool" ]; }
. "$T/fns.sh"
[ -r "$FRAG" ] && . "$FRAG"
EOF
RECF="$H/state/blocked-resolver/tproj/tproj-TK-1.json"
REC() { cat "$RECF" 2>/dev/null; }
n() { cat "$T/$1.txt" 2>/dev/null | grep -c .; }
RESET() { local f; for f in "$T"/{say,alerts,qrow}.txt "$T/qmode" "$T/notpool" "$H/builds"; do scratch_rm "$f" 2>/dev/null; done
  mkdir -p "$H/builds"
  jq -nc --arg u "$URL" '{project:"tproj",rkey:"tproj-TK-1",parked_url:$u,
    rebuild_jobs:[{id:"TK-1@2026-11-30T07:00:00Z~r1", enqueued_at:"2026-11-30T07:00:00Z"}],
    attempts:[{at:"2026-11-30T07:00:00Z",action:"review-replan",reason:"review-changes-requested",detail:"re-plan 1 of 1 enqueued (job TK-1@2026-11-30T07:00:00Z~r1)"}]}' > "$RECF"; }
# NB <since-epoch> [env...]
NB() { local s="$1"; shift; ( . "$T/drv.sh"; [ $# -gt 0 ] && export "$@"; BRCT_NOW=$NOW0 brct_nobuild tproj tproj-TK-1 TK-1 "$s" "$(REC)" ); }
FIVEH=$((NOW0 - 5*3600))

# ── N1 ────────────────────────────────────────────────────────────────────
RESET; NB "$FIVEH"
[ "$(n alerts)" = 1 ] && ok || bad "N1 one alert, got $(n alerts)"
grep -q -- '--id replan-nobuild:tproj:TK-1@2026-11-30T07:00:00Z~r1' "$T/alerts.txt" && grep -q -- '--severity warn' "$T/alerts.txt" && ok \
  || bad "N1 the alert id names the project and the job, severity warn: $(cat "$T/alerts.txt")"
grep -q 'job TK-1@2026-11-30T07:00:00Z~r1 of TK-1' "$T/alerts.txt" && grep -q '5h ago' "$T/alerts.txt" && grep -q 'queue row: queued' "$T/alerts.txt" && ok \
  || bad "N1 the text names the job key, the age and the queue row: $(cat "$T/alerts.txt")"
[ "$(REC | jq -r '.replan_nobuild_alerted // ""')" = "TK-1@2026-11-30T07:00:00Z~r1" ] && ok || bad "N1 replan_nobuild_alerted is set"
: > "$T/qrow.txt"; NB "$FIVEH"
[ "$(n alerts)" = 1 ] && [ "$(n qrow)" = 0 ] && ok || bad "N1 a second call: no alert, no queue read (alerts $(n alerts), reads $(n qrow))"

# ── N2-N5 ─────────────────────────────────────────────────────────────────
RESET; echo claimed > "$T/qmode"; NB "$FIVEH"
[ "$(n alerts)" = 0 ] && ok || bad "N2 a claimed row is a build: no alert"
RESET; NB "$((NOW0 - 3600))"
[ "$(n alerts)" = 0 ] && [ "$(n qrow)" = 0 ] && ok || bad "N3 inside the window: no alert, no queue read (reads $(n qrow))"
RESET; echo down > "$T/qmode"; NB "$FIVEH"
[ "$(n alerts)" = 0 ] && [ "$(grep -c 'queue' "$T/say.txt")" = 1 ] && ok || bad "N4 an unreadable queue: no alert, one say line: $(cat "$T/say.txt" 2>/dev/null)"
[ "$(REC | jq -r '.replan_nobuild_alerted // ""')" = "" ] && ok || bad "N4 nothing recorded on an unreadable queue"
RESET; echo none > "$T/qmode"; NB "$FIVEH"
[ "$(n alerts)" = 1 ] && grep -q 'queue row: none' "$T/alerts.txt" && ok || bad "N4b no queue row: one alert: $(cat "$T/alerts.txt" 2>/dev/null)"
RESET; echo done > "$T/qmode"; NB "$FIVEH"
[ "$(n alerts)" = 1 ] && grep -q 'a build ran and ended (queue row: done)' "$T/alerts.txt" && ! grep -q 'no build has started' "$T/alerts.txt" && ok \
  || bad "N4c a done row (a build ran, no successor PR): the alert never says no build started: $(cat "$T/alerts.txt" 2>/dev/null)"
RESET; NB "$FIVEH" BR_REPLAN_NOBUILD_ALERT_SECS=0
[ "$(n alerts)" = 0 ] && [ "$(n qrow)" = 0 ] && ok || bad "N5 the knob 0: nothing"

RESET; NB "$FIVEH" OBSERVE=1
[ "$(n alerts)" = 0 ] && [ "$(n qrow)" = 0 ] && [ "$(grep -c 'WOULD check the queue' "$T/say.txt")" = 1 ] && ok \
  || bad "N5b observe mode: no alert, no queue read, one WOULD line"
[ "$(REC | jq -r '.replan_nobuild_alerted // ""')" = "" ] && ok || bad "N5b observe mode writes nothing"

# ── N6 ────────────────────────────────────────────────────────────────────
RESET
jq -c 'del(.rebuild_jobs) | .attempts = [{at:"2026-11-30T07:00:00Z",action:"stale-replan",reason:"stale",detail:"re-plan 1 of 1 enqueued (job TK-1@2026-11-30T07:00:00Z~r2) for x, parked OPEN"}]' "$RECF" > "$T/r.json" && cp "$T/r.json" "$RECF"
NB "$FIVEH"
grep -q -- '--id replan-nobuild:tproj:TK-1@2026-11-30T07:00:00Z~r2' "$T/alerts.txt" && ok || bad "N6 the job id from a stale-replan detail: $(cat "$T/alerts.txt" 2>/dev/null)"
RESET; touch "$T/notpool"; mkdir -p "$H/builds/tproj-TK-1-202611301100"; touch -d @"$((NOW0 - 3600))" "$H/builds/tproj-TK-1-202611301100"
NB "$FIVEH"
[ "$(n alerts)" = 0 ] && [ "$(n qrow)" = 0 ] && ok || bad "N6 not pool-routed, a build dir newer than the job: no alert"
RESET; touch "$T/notpool"; mkdir -p "$H/builds/tproj-TK-1-202611290000"; touch -d @"$((NOW0 - 86400))" "$H/builds/tproj-TK-1-202611290000"
NB "$FIVEH"
[ "$(n alerts)" = 1 ] && ok || bad "N6 not pool-routed, only an older build dir: one alert"

# ── N7: the two hook lines ────────────────────────────────────────────────
[ "$(grep -c 'brct_nobuild ' "$DISC")" = 1 ] && ok || bad "N7 bin/lib/br/discovery.sh holds one brct_nobuild call"
[ "$(grep -c 'brct_nobuild ' "$STALE")" = 1 ] && ok || bad "N7 bin/lib/br/opt/stale.sh holds one brct_nobuild call"

# ── N8: the REAL stale rung, waiting for the re-plan's PR ─────────────────
RESET
jq -c --arg u "$URL" '.stale_replan_url = $u | .stale_replan_at = "2026-11-30T07:00:00Z"' "$RECF" > "$T/r.json" && cp "$T/r.json" "$RECF"
( . "$T/drv.sh"; . "$STALE"
  br_ladder_class() { echo stale-replan; }
  br_stale_days() { echo 6; }
  br_ci_replan_successor() { return 1; }
  BRCT_NOW=$NOW0 br_opt_stale_rung tproj 9 stale "$URL" - TK-1 ); RC=$?
[ "$RC" = 3 ] && ok || bad "N8 the stale rung still waits (rc 3), got $RC"
[ "$(n alerts)" = 1 ] && grep -q 'replan-nobuild:tproj:TK-1@2026-11-30T07:00:00Z~r1' "$T/alerts.txt" && ok || bad "N8 the stale rung raises the alert: $(cat "$T/alerts.txt" 2>/dev/null)"

[ "$(bl9_vendor_calls "$T")" = 0 ] && ok || bad "Z vendor calls: $(cat "$T/vendor.txt")"
echo "br-replan-nobuild.bh-11149: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
