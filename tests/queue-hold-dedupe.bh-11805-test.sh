#!/bin/bash
# hub-load: A1-A3 and M1 run the real bin/mergify-sync.sh end to end; its LANES_HELD alert and marker are top-level script code, not a bin/lib function
# tests/queue-hold-dedupe.bh-11805-test.sh — BH-11805: the LANES_HELD alert
# gives both ways out, its marker is written only after the alert landed, and
# a held PR writes 1 `not labelled` line per (PR, head, reason) per UTC day.
#
#   A1  alert-line.sh stub rc 1: no lanes-key.* marker, stub called once
#   A2  a second run on the same day calls the stub again, still no marker
#   A2b stub rc 0: marker written; the next run calls the stub no more
#   A3  the real alert line names both options and the row caveat, and takes
#       the repo from HARNESS_REPO (no org literal from the script text)
#   M1  a mutant (marker before the alert) reads red on A1
#   D1  3 conductor ticks on 1 held PR: rc 3 and the reason each tick, 1 line
#   D2  a new head: 1 more line
#   D3  the same head, another reason: 1 more line (HTTP 500 vs HTTP 5000 too)
#   D4  the next UTC day: 1 more line
#   D5  another PR on the same head: 1 more line
#   D6  no $MC_ATTEMPTS, or one that cannot be written: every hold is logged
#   D7  after D1, bin/queue-scopes-evidence.sh still reads newest=failed, rc 1
#   N1  no case reaches a network
#
# Every case writes under its own dir in $T. No vendor call, no live worker.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/queue-hold-dedupe.bh-11805-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

QP_LIB="$DIR/bin/lib/queue-partition.sh"
CONF="$DIR/config/mergify/repos/cromford.conf"
SLUG=example-org/cromford
KEY=fixture-key-11805
unset MERGIFY_QUEUE_LANES MERGIFY_CI_KEY HARNESS_ENV_DIR

# N1: catch-all network stubs; a case that needs an answer puts its own first.
NET="$T/net"; mkdir -p "$NET"
for b in curl gh wget; do
  printf '#!/bin/bash\nprintf "%%s %%s\\n" "%s" "$*" >> "%s/unexpected.log"\nexit 7\n' "$b" "$NET" > "$NET/$b"
  chmod +x "$NET/$b"
done
export PATH="$NET:$PATH"

# ============================================================================
# A. bin/mergify-sync.sh: the LANES_HELD alert and its marker
# ============================================================================
SH="$T/sh"; mkdir -p "$SH/config/mergify/repos" "$SH/logs" "$SH/bin" "$T/sbin" "$T/sfx" "$T/envd"
printf 'slug=example-org/demo\ncheck=ci\n' > "$SH/config/mergify/repos/demo.conf"
echo "example-org/demo" > "$T/sfx/visible"
cat > "$T/tpl" <<EOF
#!/bin/bash
case "\$1" in marker) exit 1 ;; *) exit 0 ;; esac
EOF
cat > "$T/sbin/gh" <<EOF
#!/bin/bash
if [ "\${1:-}" = api ] && [ "\${2:-}" != -i ]; then
  grep -qxF "\${2#repos/}" "$T/sfx/visible" && { echo 1; exit 0; }; exit 1
fi
case "\$*" in
  *"repos/example-org/demo/contents/"*) printf 'HTTP/2.0 200 OK\r\n\r\n'; jq -nc --arg c "\$(printf 'queue_rules: []\n' | base64 -w0)" '{content:\$c}'; echo ;;
  *"repos/example-org/demo"*) printf 'HTTP/2.0 200 OK\r\n\r\n{"default_branch":"main"}\n' ;;
  *) printf 'HTTP/2.0 404 Not Found\r\n\r\n{}\n' ;;
esac
EOF
chmod +x "$T/tpl" "$T/sbin/gh"
# The row queue_partition.lanes=on, and no key anywhere: every run is LANES_HELD.
printf 'setting_get() { [ "$1" = queue_partition.lanes ] && { printf on; return 0; }; return 2; }\n' > "$SH/bin/jobs-client.sh"

# The scratch bin: the real closure of mergify-sync.sh, with alert-line.sh a
# stub that logs its args and exits ${ALERT_RC:-1}. HERE is then $T/x/bin.
X="$T/x"; mkdir -p "$X"
scratch_install_closure bin/mergify-sync.sh "$X" >/dev/null || { echo "FAIL: closure install"; exit 1; }
cat > "$X/bin/alert-line.sh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$T/alert.calls"
exit \${ALERT_RC:-1}
EOF
chmod +x "$X/bin/alert-line.sh"

areset() { : > "$T/alert.calls"; : > "$SH/logs/ALERTS.log"; : > "$SH/logs/mergify-sync.log"; scratch_rm "$SH/state"; }
# sync <bin dir> — one check run of <bin dir>/mergify-sync.sh
sync() { ( unset MERGIFY_QUEUE_LANES MERGIFY_CI_KEY
  export PATH="$T/sbin:$PATH" HARNESS="$SH" MERGIFY_TEMPLATE_BIN="$T/tpl" GH_APP_TOKENS=0 GH_TOKEN=fixture HARNESS_ENV_DIR="$T/envd" \
    HARNESS_REPO=Fixture-org/fixture-harness
  bash "$1/mergify-sync.sh" check example-org/demo ) > "$T/sync.out" 2>"$T/sync.err"; }
stubcalls() { grep -c . "$T/alert.calls" 2>/dev/null; }
markers() { find "$SH/state/mergify-sync" -maxdepth 1 -name 'lanes-key.*' 2>/dev/null | grep -c .; }

# A1: stub rc 1: no marker, 1 call.
areset
ALERT_RC=1 sync "$X/bin"
grep -q LANES_HELD "$T/sync.out" && ok || bad "A1 the run is LANES_HELD (sanity): $(cat "$T/sync.out" "$T/sync.err")"
[ "$(stubcalls)" = 1 ] && [ "$(markers)" = 0 ] && ok || bad "A1 stub rc 1: 1 call, no marker (calls $(stubcalls), markers $(markers))"
# A2: a second run on the same day calls the stub again.
ALERT_RC=1 sync "$X/bin"
[ "$(stubcalls)" = 2 ] && [ "$(markers)" = 0 ] && ok || bad "A2 a second rc-1 run calls again: 2 calls, no marker (calls $(stubcalls), markers $(markers))"
# A2b: stub rc 0: the marker; the next run is deduped.
ALERT_RC=0 sync "$X/bin"
[ "$(stubcalls)" = 3 ] && [ "$(markers)" = 1 ] && ok || bad "A2b stub rc 0: 3 calls, 1 marker (calls $(stubcalls), markers $(markers))"
ALERT_RC=0 sync "$X/bin"
[ "$(stubcalls)" = 3 ] && [ "$(markers)" = 1 ] && ok || bad "A2b after the marker: no more calls (calls $(stubcalls), markers $(markers))"

# A3: the real alert-line.sh, the rendered ALERTS line.
areset
sync "$DIR/bin"
AL=$(grep 'LANES_HELD' "$SH/logs/ALERTS.log")
[ "$(grep -c 'LANES_HELD' "$SH/logs/ALERTS.log")" = 1 ] && ok || bad "A3 one ALERTS line: $(cat "$SH/logs/ALERTS.log") $(cat "$T/sync.err")"
for s in 'NEEDS_HUMAN: mint MERGIFY_CI_KEY' 'set it in global.env on the hub' 'bin/mergify-sync.sh apply Fixture-org/fixture-harness' \
         'merge the serial sync PR (branch harness/mergify-sync-*) by hand' 'the conductor holds it too' \
         'queue_partition.lanes=off alone does not free a parallel queue' 'docs/notes/2026-11-30-BH-10987-queue-lanes-flip.md'; do
  grep -qF -- "$s" <<<"$AL" && ok || bad "A3 the alert names '$s': $AL"
done
grep -q 'example-org/' <<<"$AL" && bad "A3 no org literal in the alert: $AL" || ok
sync "$DIR/bin"
[ "$(grep -c 'LANES_HELD' "$SH/logs/ALERTS.log")" = 1 ] && ok || bad "A3 still one ALERTS line per day: $(cat "$SH/logs/ALERTS.log")"

# M1: the mutant writes the marker before the alert; A1 must read red on it.
MX="$T/m"; cp -R "$X" "$MX"
awk '
  /"\$HERE\/alert-line\.sh" --id mergify-sync-lanes-key/ { print "    mark_day \"$_lm\"" }
  { sub(/&& mark_day "\$_lm"/, "|| true"); print }
' "$X/bin/mergify-sync.sh" > "$MX/bin/mergify-sync.sh"
if cmp -s "$X/bin/mergify-sync.sh" "$MX/bin/mergify-sync.sh" || grep -q '&& mark_day "\$_lm"' "$MX/bin/mergify-sync.sh"; then
  bad "M1 mutant not applied (the anchors moved)"
else
  areset
  ALERT_RC=1 sync "$MX/bin"
  # The A1 check, on the mutant: it must be false.
  if [ "$(stubcalls)" = 1 ] && [ "$(markers)" = 0 ]; then
    bad "M1 the A1 check stays green on the marker-first mutant (calls $(stubcalls), markers $(markers))"
  else ok; fi
fi

# ============================================================================
# D. the real conductor: mc_enqueue_mergify, as tests/queue-key-flip K2
# ============================================================================
PAR="$T/parallel.yml"; cp "$DIR/.mergify.yml" "$PAR"
grep -qx '  mode: parallel' "$PAR" && ok || bad "setup: the committed .mergify.yml is parallel"
H="$T/h"; mkdir -p "$H/logs" "$H/state/merge-conductor" "$H/config/mergify/repos" "$T/tmp" "$T/fakebin"
cp "$CONF" "$H/config/mergify/repos/cromford.conf"
cp "$PAR" "$H/.mergify.yml"
M="$T/mergify"; G="$T/gh"; mkdir -p "$M" "$G"
cat > "$T/fakebin/curl" <<EOF
#!/bin/bash
n=\$(( \$(cat "$M/n" 2>/dev/null || echo 0) + 1 )); echo "\$n" > "$M/n"
cat > /dev/null
printf '%s' "\$(cat "$M/code" 2>/dev/null || echo 200)"
EOF
cp "$DIR/tests/lib/rest-emit.sh" "$T/fakebin/restpr"
cat > "$T/fakebin/gh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$G/calls"
case "\$*" in
  *"-X GET repos/"*"/pulls/"*"/files"*) restpr --raw 200 '[{"filename":".mergify.yml"}]' ;;
  *"-X GET repos/"*"/pulls/"[0-9]*)
    restpr --raw 200 '{"title":"BH-1: a change","head":{"ref":"ticket/bh-1","sha":"x"},"labels":[]}' ;;
  *"-X POST repos/"*"/statuses/"*) restpr --raw 201 '{"id":1}' ;;
  *"-X POST repos/"*"/labels"*) exit 0 ;;
  *) echo "" ;;
esac
exit 0
EOF
chmod +x "$T/fakebin/curl" "$T/fakebin/gh" "$T/fakebin/restpr"
HA=a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1
HB=b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2
NOW0=1800000000
CLOG="$H/logs/merge-conductor.log"; : > "$CLOG"
labelled() { grep -q -- "-X POST repos/$SLUG/issues/$1/labels" "$G/calls" 2>/dev/null; }
# enq <pr> <head> <mode-row> [days after NOW0] — one conductor tick, row off, live parallel
enq() { local pr="$1" head="$2" mode="$3" plus=$(( ${4:-0} * 86400 )); (
  export PATH="$T/fakebin:$PATH" HARNESS="$H" TMPDIR="$T/tmp" GH_APP_TOKENS=0 MERGIFY_API_URL=https://mergify.test/v1
  . "$DIR/bin/lib/merge-conductor-lib.sh" >/dev/null 2>&1
  mc_mergify_command() { return 0; }
  mc_queue_state() { printf 'queued'; }
  mc_mergify_witness() { return 0; }
  eval "mc_now() { printf '%s\n' $(( NOW0 + plus )); }"
  eval "setting_get() { case \"\$1\" in
      queue_partition.lanes) printf off ;;
      queue_partition.mode) printf '%s' '$mode' ;;
      *) return 2 ;; esac; }"
  MC_MERGIFY_SETTLE=0 MC_MERGIFY_WAIT_S=0 mc_enqueue_mergify "$SLUG" "https://github.com/$SLUG/pull/$pr" "$head"
) 2>>"$T/enq.err"; }
holds() { grep -c 'the queue is parallel, not labelled' "$CLOG"; }

# D1: 3 ticks on PR 11805, head A, no key: rc 3 and the reason each tick, 1 line.
d1=0
for i in 1 2 3; do
  OUT=$( (unset MERGIFY_CI_KEY; enq 11805 "$HA" enforce) ); RC=$?
  [ "$RC" = 3 ] && grep -qF "queue scopes could not be uploaded on ${HA:0:12} (MERGIFY_CI_KEY not set) — not labelled" <<<"$OUT" && d1=$((d1+1))
done
[ "$d1" = 3 ] && ! labelled 11805 && ok || bad "D1 3 ticks: rc 3 and the reason each tick, no label ($d1 of 3; $(head -3 "$T/enq.err"))"
[ "$(holds)" = 1 ] && grep -qF "PARTITION $SLUG#11805: scopes not uploaded on ${HA:0:12} (MERGIFY_CI_KEY not set); the queue is parallel, not labelled" "$CLOG" && ok \
  || bad "D1 3 ticks write 1 hold line, got $(holds): $(grep PARTITION "$CLOG")"
[ "$(grep -c "PARTITION $SLUG#11805@${HA:0:12} lane=" "$CLOG")" = 3 ] && ok || bad "D1 the lane line still prints each tick: $(grep PARTITION "$CLOG")"

# D7: the evidence probe still reads the hold as failed.
EV=$(HARNESS="$H" bash "$DIR/bin/queue-scopes-evidence.sh" cromford 2>&1); RC=$?
[ "$RC" = 1 ] && grep -q 'newest=failed' <<<"$EV" && ok || bad "D7 evidence after D1: newest=failed rc 1 (rc $RC): $EV"

# D2: head B: 1 more line; a second tick on B: none.
( unset MERGIFY_CI_KEY; enq 11805 "$HB" enforce ) >/dev/null
( unset MERGIFY_CI_KEY; enq 11805 "$HB" enforce ) >/dev/null
[ "$(holds)" = 2 ] && ok || bad "D2 a new head writes 1 more line (2), got $(holds)"

# D3: head A, another reason: partition mode off.
( unset MERGIFY_CI_KEY; enq 11805 "$HA" off ) >/dev/null
( unset MERGIFY_CI_KEY; enq 11805 "$HA" off ) >/dev/null
[ "$(holds)" = 3 ] && grep -qF "PARTITION $SLUG#11805: scopes not uploaded on ${HA:0:12} (partition mode off); the queue is parallel, not labelled" "$CLOG" && ok \
  || bad "D3 another reason writes 1 more line (3), got $(holds)"
# D3b: a near-miss reason: HTTP 500, then HTTP 5000.
echo 500 > "$M/code"
( MERGIFY_CI_KEY="$KEY" enq 11805 "$HA" enforce ) >/dev/null
( MERGIFY_CI_KEY="$KEY" enq 11805 "$HA" enforce ) >/dev/null
[ "$(holds)" = 4 ] && ok || bad "D3b HTTP 500 writes 1 more line (4), got $(holds)"
echo 5000 > "$M/code"
( MERGIFY_CI_KEY="$KEY" enq 11805 "$HA" enforce ) >/dev/null
[ "$(holds)" = 5 ] && grep -qF "(HTTP 5000); the queue is parallel" "$CLOG" && ok || bad "D3b HTTP 5000 is another reason (5), got $(holds)"
rm -f "$M/code"

# D4: head A, the first reason, the next UTC day: 1 more line.
( unset MERGIFY_CI_KEY; enq 11805 "$HA" enforce 1 ) >/dev/null
( unset MERGIFY_CI_KEY; enq 11805 "$HA" enforce 1 ) >/dev/null
[ "$(holds)" = 6 ] && ok || bad "D4 the next day writes 1 more line (6), got $(holds)"

# D5: another PR, head A: 1 more line.
( unset MERGIFY_CI_KEY; enq 11806 "$HA" enforce ) >/dev/null
( unset MERGIFY_CI_KEY; enq 11806 "$HA" enforce ) >/dev/null
[ "$(holds)" = 7 ] && ok || bad "D5 another PR writes 1 more line (7), got $(holds)"

# D6: the lib alone, no $MC_ATTEMPTS: 2 calls, 2 lines (fail-open toward the line).
d6() { ( export HARNESS="$H"; unset MC_ATTEMPTS MERGIFY_CI_KEY
  [ -n "${1:-}" ] && export MC_ATTEMPTS="$1"
  . "$QP_LIB"
  mc_log() { printf '%s\n' "$*" >> "$T/d6.log"; }
  setting_get() { case "$1" in queue_partition.mode) printf off ;; *) return 2 ;; esac; }
  qp_enqueue_step "$SLUG" 42 "$HA" >/dev/null; r1=$?
  qp_enqueue_step "$SLUG" 42 "$HA" >/dev/null; r2=$?
  [ "$r1" = 3 ] && [ "$r2" = 3 ] ); }
: > "$T/d6.log"
d6 && [ "$(grep -c 'not labelled' "$T/d6.log")" = 2 ] && ok || bad "D6 no MC_ATTEMPTS: rc 3 twice, 2 lines: $(cat "$T/d6.log")"
: > "$T/d6.log"
d6 "$T/no-such-dir/attempts.txt" && [ "$(grep -c 'not labelled' "$T/d6.log")" = 2 ] && ok \
  || bad "D6 an unwritable MC_ATTEMPTS: rc 3 twice, 2 lines: $(cat "$T/d6.log")"

# N1
[ ! -s "$NET/unexpected.log" ] && ok || bad "N1 a case reached a network stub: $(cat "$NET/unexpected.log")"

echo "queue-hold-dedupe.bh-11805: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
