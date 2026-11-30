#!/bin/bash
# tests/moved-head-hold-reason.bh-10644-test.sh — BH-10644 gap 3: each READY
# row the conductor did not enqueue logs ONE `<key> HOLD_REASON <code> on
# <head8>: <text>` line per (PR, head). A stored row still READY on the same
# head at the next tick is a READY row the conductor did not enqueue (an
# enqueue moves it to QUEUED). The REAL conductor lib (mc_row_put,
# mc_row_field, mc_ready_why and its readers, mc_log) and the REAL
# bin/merge-conductor.d/bh-10644-moved-head.sh. No vendor call.
#   H1  READY on H with a `budget` note: one `HOLD_REASON budget on <H8>` line
#   H2  the second and third calls: 0 more
#   H3  a new head: one more line
#   H4  a QUEUED row: 0 lines
#   H5  no note: `HOLD_REASON unrecorded`, text from the row's reason
#   H6  knob MC_MOVED_HEAD_MIN=0: 0 lines, no hold-reason dir
#   H7  a note for another head: `unrecorded`
#   H8  a READY row on another head than this tick's: 0 lines
#   H9  the text is cut to MC_LIFECYCLE_REASON_MAX; a code is [a-z0-9-] only
# Run: HARNESS_TEST_SANDBOX=1 bash tests/moved-head-hold-reason.bh-10644-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: moved-head-hold-reason: $1"; }

SLUG=example-org/demo-os
HA=aaaaaaaa11111111111111111111111111111111
HB=bbbbbbbb22222222222222222222222222222222
mkdir -p "$T/fakebin" "$T/tmp"
cat > "$T/fakebin/curl" <<'EOF'
#!/bin/bash
printf '{"error":"unknown endpoint"}\n404\n'
EOF
chmod +x "$T/fakebin/curl"
H="$T/h"; mkdir -p "$H/logs" "$H/state/merge-conductor"
( cd "$DIR" && scratch_install_closure bin/lib/merge-conductor-lib.sh "$H" >/dev/null ) || { echo "closure install of merge-conductor-lib failed"; exit 1; }
FRAG=bin/merge-conductor.d/bh-10644-moved-head.sh
if [ -r "$DIR/$FRAG" ]; then
  ( cd "$DIR" && scratch_install_closure "$FRAG" "$H" >/dev/null ) || { echo "closure install of $FRAG failed"; exit 1; }
fi
export PATH="$T/fakebin:$PATH" HARNESS="$H" HARNESS_SECRET=fixture-secret JOBS_URL=https://jobs.test JOBS_RETRIES=0 TMPDIR="$T/tmp"
unset GH_TOKEN MC_MOVED_HEAD_MIN MC_LIFECYCLE_REASON_MAX
MCLOG="$H/logs/merge-conductor.log"; : > "$MCLOG"

# lib <cmd...>: the conductor lib and the fragment in their own shell, then <cmd>.
lib() { (
  . "$H/bin/lib/merge-conductor-lib.sh" >/dev/null 2>&1
  [ -r "$H/$FRAG" ] && . "$H/$FRAG" >/dev/null 2>&1
  eval "$*"
) 2>>"$T/stderr"; }
# setrow <pr> <state> <head> [reason]: the real mc_row_put.
setrow() { lib "mc_row_put '$SLUG#$1' '$2' 1795000000 '$3' '$3' 0 '${4:-held}' 'https://github.com/$SLUG/pull/$1'"; }
# note <pr> <head> <kind> <text>: the real mc_ready_why (the note writer).
note() { lib "mc_ready_why '$SLUG#$1' '$2' '$3' '$4' logged"; }
# hr <pr> <head> [VAR=value...]: one mc_mh_hold_reason, as pr_worker calls it.
hr() { local pr="$1" head="$2"; shift 2
  lib "KEY='$SLUG#$pr' HEAD='$head' SLUG='$SLUG' NUM='$pr' P=demo $*; if command -v mc_mh_hold_reason >/dev/null 2>&1; then mc_mh_hold_reason; else echo missing >> '$T/missing'; fi"; }
lines() { grep -cF -- "$SLUG#$1 HOLD_REASON" "$MCLOG"; }

# ---- H1-H3 ----
setrow 501 READY "$HA"; note 501 "$HA" budget "the merge budget of demo is spent this hour"
hr 501 "$HA"
[ "$(lines 501)" = 1 ] && grep -qF "$SLUG#501 HOLD_REASON budget on ${HA:0:8}: the merge budget of demo is spent this hour" "$MCLOG" && ok \
  || bad "H1 one HOLD_REASON budget line ($(grep -F "$SLUG#501" "$MCLOG"))"
hr 501 "$HA"; hr 501 "$HA"
[ "$(lines 501)" = 1 ] && ok || bad "H2 the second and third calls add 0 lines ($(lines 501))"
setrow 501 READY "$HB"; note 501 "$HB" main-red "main is red"
hr 501 "$HB"
[ "$(lines 501)" = 2 ] && grep -qF "$SLUG#501 HOLD_REASON main-red on ${HB:0:8}: main is red" "$MCLOG" && ok || bad "H3 a new head: one more line ($(lines 501))"

# ---- H4: QUEUED ----
setrow 504 QUEUED "$HA"; note 504 "$HA" budget "spent"
hr 504 "$HA"
[ "$(lines 504)" = 0 ] && ok || bad "H4 a QUEUED row logs nothing ($(lines 504))"

# ---- H5: no note ----
setrow 505 READY "$HA" "READY approved and green"
hr 505 "$HA"
grep -qF "$SLUG#505 HOLD_REASON unrecorded on ${HA:0:8}: READY approved and green" "$MCLOG" && ok || bad "H5 no note: unrecorded with the row's reason ($(grep -F "$SLUG#505" "$MCLOG"))"

# ---- H6: knob 0 ----
scratch_rm "$H/state/merge-conductor/hold-reason"
setrow 506 READY "$HA"; note 506 "$HA" budget "spent"
hr 506 "$HA" MC_MOVED_HEAD_MIN=0
[ "$(lines 506)" = 0 ] && [ ! -e "$H/state/merge-conductor/hold-reason" ] && ok || bad "H6 knob 0: 0 lines, no dir ($(lines 506))"

# ---- H7: a note for another head ----
setrow 507 READY "$HB" "READY x"; note 507 "$HA" budget "old head"
hr 507 "$HB"
grep -qF "$SLUG#507 HOLD_REASON unrecorded on ${HB:0:8}: READY x" "$MCLOG" && ok || bad "H7 a note for another head: unrecorded ($(grep -F "$SLUG#507" "$MCLOG"))"

# ---- H8: the stored READY row is on another head than this tick's ----
setrow 508 READY "$HA"; note 508 "$HA" budget "spent"
hr 508 "$HB"
[ "$(lines 508)" = 0 ] && ok || bad "H8 a READY row on an older head logs nothing this tick ($(lines 508))"

# ---- H9: the cut and the code alphabet ----
setrow 509 READY "$HA"; note 509 "$HA" 'Odd_Kind!' "$(printf 'x%.0s' $(seq 80))"
hr 509 "$HA" MC_LIFECYCLE_REASON_MAX=10
grep -qxE ".* $SLUG#509 HOLD_REASON odd-kind- on ${HA:0:8}: x{10}" "$MCLOG" && ok || bad "H9 code sanitized, text cut to 10 ($(grep -F "$SLUG#509" "$MCLOG"))"

[ ! -s "$T/missing" ] || bad "mc_mh_hold_reason is not defined ($(wc -l < "$T/missing") calls)"
echo "moved-head-hold-reason: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
