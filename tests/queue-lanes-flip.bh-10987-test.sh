#!/bin/bash
# tests/queue-lanes-flip.bh-10987-test.sh — BH-10987 (rest of BH-9424): the
# impact-lane flip behind one settings row, the per-lane red fallback and the
# serial-lane reduction.
#
#   F1-F6  bin/mergify-template.sh obeys MERGIFY_QUEUE_LANES: off/unset renders
#          today's serial file byte for byte, on renders the lanes, a bad value
#          is rc 2, --check accepts either state of a parallel conf
#   NEG1   the flip raises neither batch_size nor max_parallel_checks
#   Q1-Q3  qp_lanes reads the row; the real mc_enqueue_mergify holds only with
#          the row on (no key); row off is the serial path
#   S1-S3  the real bin/mergify-sync.sh exports the row to the template
#   SQ1    the composed schema seeds queue_partition.lanes = off
#   L1-L4  bin/lib/queue-lane-red.sh: the red rule, the serial fallback in
#          qp_enqueue_step, the log round trip, one alert per lane per day
#   K1     the knobs and their catalog defaults
#   P1-P3  the serial-lane reduction (config/mergify narrowing, QP_MAX_FILES)
#   N1     no test reaches a network: catch-all curl/gh/wget stubs record any
#          call no case asked for
#
# Every case writes under its own $T dir. No vendor call, no live worker.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/queue-lanes-flip.bh-10987-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/mergify-lanes-state.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
# TEST-CHANGE (direct lane scopes, 2026-12-05): this suite pins the impact-mode scopes (a scope is a suite);
# the default is now QP_SCOPE_MODE=direct, tested in tests/queue-lanes-direct.bh-11464-test.sh.
export QP_SCOPE_MODE=impact
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
python3 -c 'import yaml' 2>/dev/null || { echo "PyYAML missing — skipping"; exit 0; }

MT="$DIR/bin/mergify-template.sh"
QP_LIB="$DIR/bin/lib/queue-partition.sh"
QLR_LIB="$DIR/bin/lib/queue-lane-red.sh"
CONF="$DIR/config/mergify/repos/cromford.conf"
FX="$DIR/tests/fixtures/queue-lanes-flip.bh-10987"
SLUG=example-org/cromford
NOW_EPOCH=$(date -u -d '2026-11-30T12:00:00Z' +%s)
unset MERGIFY_QUEUE_LANES MERGIFY_CI_KEY QP_MAX_FILES QP_LANE_RED_PCT QP_LANE_RED_WINDOW_H QP_LANE_RED_MIN

# N1: the catch-all network stubs. Any call that reaches one of them is a case
# that left the sandbox. Sections that need an answer put their own stub first.
NET="$T/net"; mkdir -p "$NET"
for b in curl gh wget; do
  printf '#!/bin/bash\nprintf "%%s %%s\\n" "%s" "$*" >> "%s/unexpected.log"\nexit 7\n' "$b" "$NET" > "$NET/$b"
  chmod +x "$NET/$b"
done
export PATH="$NET:$PATH"

# The rotated log is committed as merge-conductor.rotated.log: the public share
# mirror refuses a file whose extension is not text (`.1`). The suite copies
# both logs into its scratch dir under the names the hub uses.
FXL="$T/fxlog"; mkdir -p "$FXL"
cp "$FX/merge-conductor.log" "$FXL/merge-conductor.log"
cp "$FX/merge-conductor.rotated.log" "$FXL/merge-conductor.log.1"

# ============================================================================
# F. the render switch
# ============================================================================
sed 's/^queue_mode=.*/queue_mode=serial/' "$CONF" > "$T/serial.conf"
bash "$MT" render "$T/serial.conf" > "$T/serial.yml" || bad "F1 the serial copy renders"
# F1: the committed conf (parallel) with the env unset, and with off, is the
# serial render byte for byte.
( unset MERGIFY_QUEUE_LANES; bash "$MT" render "$CONF" ) > "$T/unset.yml"; RC=$?
[ "$RC" = 0 ] && cmp -s "$T/serial.yml" "$T/unset.yml" && ok \
  || bad "F1 env unset: the parallel conf renders the serial file byte for byte (rc $RC): $(diff "$T/serial.yml" "$T/unset.yml" | head -5)"
MERGIFY_QUEUE_LANES=off bash "$MT" render "$CONF" > "$T/off.yml"; RC=$?
[ "$RC" = 0 ] && cmp -s "$T/serial.yml" "$T/off.yml" && ok \
  || bad "F1 env off: the parallel conf renders the serial file byte for byte (rc $RC): $(diff "$T/serial.yml" "$T/off.yml" | head -5)"
MERGIFY_QUEUE_LANES= bash "$MT" render "$CONF" > "$T/empty.yml"
cmp -s "$T/serial.yml" "$T/empty.yml" && ok || bad "F1 env empty is off"
grep -q '^[[:space:]]*mode: parallel' "$T/off.yml" && bad "F1 the off render has no mode: parallel" || ok
# F2: on renders the lanes.
MERGIFY_QUEUE_LANES=on bash "$MT" render "$CONF" > "$T/on.yml"; RC=$?
ON=$(python3 -c 'import json,sys,yaml; print(json.dumps(yaml.safe_load(open(sys.argv[1]))))' "$T/on.yml" 2>/dev/null)
[ "$RC" = 0 ] && grep -qx '  mode: parallel' "$T/on.yml" && ok || bad "F2 on renders '  mode: parallel' (rc $RC)"
# TEST-CHANGE (BH-10987 fix): Mergify accepts only `manual: null` (#11257 config check).
# TEST-CHANGE (BH-11341): pin the owned fields, not the whole object (payload-pin lint);
# has("manual") keeps the "key present, value null" check.
[ "$(jq -c '[(.scopes.source | has("manual")), .scopes.source.manual, .scopes.default_capacity]' <<<"$ON")" = '[true,null,1]' ] && ok \
  || bad "F2 on renders scopes.source.manual with default_capacity 1: $(jq -c .scopes <<<"$ON")"
# F3: a near miss is rc 2 naming the env, never parallel.
for v in ON 1 true bogus ' on' 'on '; do
  ERR=$(MERGIFY_QUEUE_LANES="$v" bash "$MT" render "$CONF" 2>&1 >"$T/f3.yml"); RC=$?
  [ "$RC" = 2 ] && grep -q 'MERGIFY_QUEUE_LANES' <<<"$ERR" && ! grep -q 'mode: parallel' "$T/f3.yml" && ok \
    || bad "F3 MERGIFY_QUEUE_LANES='$v' is render rc 2 naming the env (rc $RC): $ERR"
done
MERGIFY_QUEUE_LANES=bogus bash "$MT" compare "$CONF" "$DIR/.mergify.yml" >/dev/null 2>&1; RC=$?
[ "$RC" = 3 ] && ok || bad "F3 a bad value is compare rc 3, never 'in sync' (rc $RC)"
# F4: a serial conf ignores the switch.
MERGIFY_QUEUE_LANES=on bash "$MT" render "$T/serial.conf" > "$T/serial-on.yml"
cmp -s "$T/serial.yml" "$T/serial-on.yml" && ok || bad "F4 a serial conf with on is still the serial render"
# a conf with no queue_mode key at all is serial too
grep -v '^queue_mode=' "$CONF" > "$T/nokey.conf"
MERGIFY_QUEUE_LANES=on bash "$MT" render "$T/nokey.conf" > "$T/nokey-on.yml"
cmp -s "$T/serial.yml" "$T/nokey-on.yml" && ok || bad "F4 a conf with no queue_mode key and on is serial"

# F5: --check over a scratch root accepts the off render or the on render.
F5="$T/f5"; mkdir -p "$F5/bin" "$F5/config/mergify/repos"
scratch_install_closure bin/mergify-template.sh "$F5" >/dev/null
cp "$DIR/config/mergify/template.yml" "$F5/config/mergify/template.yml"
cp "$CONF" "$F5/config/mergify/repos/cromford.conf"
chk() { ( unset MERGIFY_QUEUE_LANES; [ -n "${1:-}" ] && export MERGIFY_QUEUE_LANES="$1"; bash "$F5/bin/mergify-template.sh" --check ) > "$T/chk.out" 2>&1; }
cp "$T/off.yml" "$F5/.mergify.yml"
chk; RC=$?
[ "$RC" = 0 ] && grep -qx 'ok: cromford.conf renders and matches .mergify.yml (lanes off)' "$T/chk.out" && ok \
  || bad "F5 --check with the off render is rc 0 and says lanes off (rc $RC): $(cat "$T/chk.out")"
cp "$T/on.yml" "$F5/.mergify.yml"
chk; RC=$?
[ "$RC" = 0 ] && grep -qx 'ok: cromford.conf renders and matches .mergify.yml (lanes on)' "$T/chk.out" && ok \
  || bad "F5 --check with the on render is rc 0 and says lanes on (rc $RC): $(cat "$T/chk.out")"
# a third shape: the on render with batch_size changed
sed 's/^\(  *batch_size:\) 3$/\1 5/' "$T/on.yml" > "$F5/.mergify.yml"
cmp -s "$T/on.yml" "$F5/.mergify.yml" && bad "F5 premise: the drifted file differs from the on render" || ok
chk; RC=$?
[ "$RC" = 1 ] && grep -q '^FAIL: cromford.conf: .mergify.yml drifted' "$T/chk.out" && ok \
  || bad "F5 a third shape is rc 1 (rc $RC): $(head -3 "$T/chk.out")"
# a set env compares that state only
cp "$T/off.yml" "$F5/.mergify.yml"
chk on; RC=$?
[ "$RC" = 1 ] && ok || bad "F5 env on with the off file is rc 1 (rc $RC): $(head -3 "$T/chk.out")"
chk off; RC=$?
[ "$RC" = 0 ] && grep -q '(lanes off)' "$T/chk.out" && ok || bad "F5 env off with the off file is rc 0 (rc $RC): $(head -3 "$T/chk.out")"
chk bogus; RC=$?
[ "$RC" = 1 ] && grep -q '^FAIL: ' "$T/chk.out" && ok || bad "F5 a bad env value fails --check (rc $RC): $(head -3 "$T/chk.out")"

# F6: the committed conf and the committed .mergify.yml.
[ "$(grep -c '^queue_mode=parallel$' "$CONF")" = 1 ] && [ "$(grep -c '^queue_mode=' "$CONF")" = 1 ] && ok \
  || bad "F6 the committed conf has queue_mode=parallel exactly once: $(grep '^queue_mode' "$CONF")"
# TEST-CHANGE (#11278, the flip's sync PR): the committed .mergify.yml is the
# render of the lanes state it was synced with: the off render (byte for byte
# the env-unset render) before the flip, the on render after it. It must be
# exactly that ONE render (tests/lib/mergify-lanes-state.sh), and its
# `mode: parallel` line must agree with the state.
LANES=$(mergify_committed_lanes "$DIR/.mergify.yml")
case "$LANES" in
  off) cmp -s "$T/off.yml" "$T/unset.yml" && ok || bad "F6 premise: the off render is the env-unset render"
       ( unset MERGIFY_QUEUE_LANES; bash "$MT" compare "$CONF" "$DIR/.mergify.yml" ) >/dev/null 2>&1; RC=$?
       [ "$RC" = 0 ] && ok || bad "F6 compare of the committed conf (env unset) against the committed serial .mergify.yml is rc 0 (rc $RC)"
       grep -q '^[[:space:]]*mode: parallel' "$DIR/.mergify.yml" && bad "F6 the committed serial .mergify.yml has no mode: parallel" || ok
       MERGIFY_QUEUE_LANES=on bash "$MT" compare "$CONF" "$DIR/.mergify.yml" >/dev/null 2>&1; RC=$?
       [ "$RC" = 1 ] && ok || bad "F6 the on render does not match the committed serial .mergify.yml (rc $RC)" ;;
  on)  MERGIFY_QUEUE_LANES=on bash "$MT" compare "$CONF" "$DIR/.mergify.yml" >/dev/null 2>&1; RC=$?
       [ "$RC" = 0 ] && ok || bad "F6 compare of the committed conf (lanes on) against the committed parallel .mergify.yml is rc 0 (rc $RC)"
       grep -qx '  mode: parallel' "$DIR/.mergify.yml" && ok || bad "F6 the committed parallel .mergify.yml has '  mode: parallel'"
       ( unset MERGIFY_QUEUE_LANES; bash "$MT" compare "$CONF" "$DIR/.mergify.yml" ) >/dev/null 2>&1; RC=$?
       [ "$RC" = 1 ] && ok || bad "F6 the env-unset (off) render does not match the committed parallel .mergify.yml (rc $RC)" ;;
  *)   bad "F6 the committed .mergify.yml names a lanes state (got $LANES)" ;;
esac

# NEG1: the flip changes neither batch_size nor max_parallel_checks.
OFF=$(python3 -c 'import json,sys,yaml; print(json.dumps(yaml.safe_load(open(sys.argv[1]))))' "$T/off.yml")
for k in batch_size max_parallel_checks; do
  cv=$(sed -n "s/^$k=//p" "$CONF")
  case $k in
    batch_size) a=$(jq -r '.queue_rules[] | select(.name == "default") | .batch_size' <<<"$OFF"); b=$(jq -r '.queue_rules[] | select(.name == "default") | .batch_size' <<<"$ON") ;;
    *) a=$(jq -r ".merge_queue.$k" <<<"$OFF"); b=$(jq -r ".merge_queue.$k" <<<"$ON") ;;
  esac
  [ "$a" = "$b" ] && [ "$a" = "$cv" ] && ok || bad "NEG1 $k: off $a, on $b, conf $cv must all be equal"
done

# ============================================================================
# Q. qp_lanes and the conductor's effective mode
# ============================================================================
ql() { ( . "$QP_LIB"; mc_log() { echo "$*" >> "$T/ql.log"; }; eval "$1"; qp_lanes ); }
: > "$T/ql.log"
[ "$(ql 'setting_get() { printf on; }')" = on ] && ok || bad "Q1 row on is on"
[ "$(ql 'setting_get() { printf off; }')" = off ] && ok || bad "Q1 row off is off"
[ "$(ql 'setting_get() { return 2; }')" = off ] && ok || bad "Q1 no row (rc 2) is off"
[ "$(ql 'setting_get() { return 1; }')" = off ] && ok || bad "Q1 an outage (rc 1) is off"
[ "$(ql 'unset -f setting_get 2>/dev/null; true')" = off ] && ok || bad "Q1 no jobs client is off"
[ "$(grep -c . "$T/ql.log")" = 0 ] && ok || bad "Q1 the known answers log nothing: $(cat "$T/ql.log")"
for v in On yes '' 1; do
  : > "$T/ql.log"
  [ "$(ql "setting_get() { printf '%s' '$v'; }")" = off ] && ok || bad "Q1 row '$v' is off"
  if [ -n "$v" ]; then
    [ "$(grep -c "queue_partition.lanes '$v' is not on|off" "$T/ql.log")" = 1 ] && ok || bad "Q1 row '$v' logs one line: $(cat "$T/ql.log")"
  fi
done

# Q2/Q3: the real conductor lib and mc_enqueue_mergify, as in
# tests/queue-partition.bh-4979-test.sh E2: a gh stub for the PR read and the
# label, a curl stub for the PUT. The PR changes .mergify.yml (a serial path),
# so no impact map is needed.
H="$T/h"; mkdir -p "$H/logs" "$H/state/merge-conductor" "$H/config/mergify/repos" "$T/tmp" "$T/fakebin"
cp "$CONF" "$H/config/mergify/repos/cromford.conf"
M="$T/mergify"; G="$T/gh"; mkdir -p "$M" "$G"
cat > "$T/fakebin/curl" <<EOF
#!/bin/bash
n=\$(( \$(cat "$M/n" 2>/dev/null || echo 0) + 1 )); echo "\$n" > "$M/n"
cat > /dev/null
D=""; prev=""; for a in "\$@"; do [ "\$prev" = --data-binary ] && D="\$a"; prev="\$a"; done
printf '%s' "\$D" > "$M/body.\$n"
printf '%s' "\$(cat "$M/code" 2>/dev/null || echo 200)"
EOF
cp "$DIR/tests/lib/rest-emit.sh" "$T/fakebin/restpr"
cat > "$T/fakebin/gh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$G/calls"
case "\$*" in
  *"-X GET repos/"*"/pulls/"*"/files"*)
    restpr --raw 200 "\$(jq -R -s -c 'split("\n") | map(select(length > 0)) | map({filename: .})' < "$G/files")" ;;
  *"-X GET repos/"*"/pulls/"[0-9]*)
    restpr --raw 200 '{"title":"BH-1: a change","head":{"ref":"ticket/bh-1","sha":"x"},"labels":[]}' ;;
  *"-X POST repos/"*"/statuses/"*) restpr --raw 201 '{"id":1}' ;;
  *"-X POST repos/"*"/labels"*) exit 0 ;;
  *) echo "" ;;
esac
exit 0
EOF
chmod +x "$T/fakebin/curl" "$T/fakebin/gh" "$T/fakebin/restpr"
HEADQ=c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0
U41="https://github.com/$SLUG/pull/41"
calls() { cat "$M/n" 2>/dev/null || echo 0; }
labelled() { grep -q -- "-X POST repos/$SLUG/issues/41/labels" "$G/calls" 2>/dev/null; }
qreset() { rm -f "$G"/* "$M"/*; scratch_rm "$H/state/merge-conductor/queue-partition"; : > "$H/logs/merge-conductor.log"; printf '.mergify.yml\n' > "$G/files"; }
# enq <lanes-row|-> <mode-row> — `-` is no lanes row (rc 2).
enq() { local lanes="$1" mode="$2"; (
  export PATH="$T/fakebin:$PATH" HARNESS="$H" TMPDIR="$T/tmp" GH_APP_TOKENS=0 MERGIFY_API_URL=https://mergify.test/v1
  . "$DIR/bin/lib/merge-conductor-lib.sh" >/dev/null 2>&1
  mc_mergify_command() { return 0; }
  mc_queue_state() { printf 'queued'; }
  mc_mergify_witness() { return 0; }
  eval "setting_get() { case \"\$1\" in
      queue_partition.lanes) [ '$lanes' = - ] && return 2; printf '%s' '$lanes' ;;
      queue_partition.mode) printf '%s' '$mode' ;;
      *) return 2 ;; esac; }"
  MC_MERGIFY_SETTLE=0 MC_MERGIFY_WAIT_S=0 mc_enqueue_mergify "$SLUG" "$U41" "$HEADQ"
) 2>"$T/enq.err"; }
# Q2: a parallel conf, mode enforce, no key.
for lanes in off -; do
  qreset
  OUT=$( (unset MERGIFY_CI_KEY; enq "$lanes" enforce) ); RC=$?
  [ "$RC" = 0 ] && labelled && [ "$(calls)" = 0 ] && ok \
    || bad "Q2 row '$lanes', no key: rc 0, labelled, 0 curl calls (rc $RC, calls $(calls), out $OUT, err $(head -3 "$T/enq.err"))"
done
qreset
OUT=$( (unset MERGIFY_CI_KEY; enq on enforce) ); RC=$?
[ "$RC" = 3 ] && ! labelled && grep -q 'MERGIFY_CI_KEY not set' <<<"$OUT" && ok \
  || bad "Q2 row on, no key: rc 3, not labelled (rc $RC, out $OUT)"
# Q3: row off and a PUT 500: the serial path, one log line, the enqueue goes on.
qreset; echo 500 > "$M/code"
OUT=$(MERGIFY_CI_KEY=fixture-key-10987 enq off enforce); RC=$?
[ "$RC" = 0 ] && labelled && grep -q "scopes not uploaded on ${HEADQ:0:12} (HTTP 500); the queue is serial, enqueue proceeds" "$H/logs/merge-conductor.log" && ok \
  || bad "Q3 row off + PUT 500 is rc 0 with the serial log line (rc $RC): $(grep PARTITION "$H/logs/merge-conductor.log")"
# mode off on a parallel conf with the row off: no hold either
qreset
OUT=$(enq off off); RC=$?
[ "$RC" = 0 ] && labelled && ok || bad "Q3 mode off + row off on a parallel conf does not hold (rc $RC, out $OUT)"

# ============================================================================
# S. bin/mergify-sync.sh exports the row
# ============================================================================
SH="$T/sh"; mkdir -p "$SH/config/mergify/repos" "$SH/logs" "$T/sbin" "$T/sfx"
printf 'slug=example-org/demo\ncheck=ci\n' > "$SH/config/mergify/repos/demo.conf"
echo "example-org/demo" > "$T/sfx/visible"
# The template stub records the switch it was called with, then says in sync.
cat > "$T/tpl" <<EOF
#!/bin/bash
printf '%s %s\n' "\$1" "\${MERGIFY_QUEUE_LANES-<unset>}" >> "$T/tpl.log"
case "\$1" in marker) exit 1 ;; *) exit 0 ;; esac
EOF
# The gh stub: the token probe, the repo read and the contents read.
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
sync_check() { ( export PATH="$T/sbin:$PATH" HARNESS="$SH" MERGIFY_TEMPLATE_BIN="$T/tpl" GH_APP_TOKENS=0 GH_TOKEN=fixture
  bash "$DIR/bin/mergify-sync.sh" check example-org/demo ) > "$T/sync.out" 2>"$T/sync.err"; }
# S1: a preset env wins.
: > "$T/tpl.log"
MERGIFY_QUEUE_LANES=on sync_check; RC=$?
grep -qx 'compare on' "$T/tpl.log" && ok || bad "S1 a preset env reaches the template (rc $RC): $(cat "$T/tpl.log") $(cat "$T/sync.out" "$T/sync.err")"
# S2: no env and no jobs worker at the root: off.
: > "$T/tpl.log"
( unset MERGIFY_QUEUE_LANES; sync_check ); RC=$?
grep -qx 'compare off' "$T/tpl.log" && ok || bad "S2 no env, no worker: the template sees off (rc $RC): $(cat "$T/tpl.log") $(cat "$T/sync.out")"
grep -q 'IN_SYNC' "$T/sync.out" && ok || bad "S2 the stub comparator answered (sanity): $(cat "$T/sync.out" "$T/sync.err")"
# S3: the row through the root's jobs client (a stub setting_get) reaches the
# template; a row of `on` is on, no row is off. BH-8978: the sync renders a
# row of `on` only with a usable MERGIFY_CI_KEY, so the `on` case carries a
# fixture key, and HARNESS_ENV_DIR is an empty sandbox dir (no real env read).
mkdir -p "$SH/bin" "$SH/env"
for row in on missing; do
  if [ "$row" = on ]; then
    printf 'setting_get() { [ "$1" = queue_partition.lanes ] && { printf on; return 0; }; return 2; }\n' > "$SH/bin/jobs-client.sh"
  else
    printf 'setting_get() { return 2; }\n' > "$SH/bin/jobs-client.sh"
  fi
  : > "$T/tpl.log"
  ( unset MERGIFY_QUEUE_LANES MERGIFY_CI_KEY; export HARNESS_ENV_DIR="$SH/env"
    [ "$row" = on ] && export MERGIFY_CI_KEY=fixture-key-10987; sync_check )
  want=on; [ "$row" = missing ] && want=off
  grep -qx "compare $want" "$T/tpl.log" && ok || bad "S3 row '$row': the template sees $want: $(cat "$T/tpl.log")"
done
rm -f "$SH/bin/jobs-client.sh"

# ============================================================================
# SQ1. the seed row
# ============================================================================
SCH="$T/schema.sql"
HARNESS_TEST_SANDBOX=1 bash "$DIR/bin/schema-build.sh" --root "$DIR" --worker jobs --to "$SCH" >"$T/sq1.err" 2>&1 \
  || bad "SQ1 bin/schema-build.sh composes the jobs schema: $(head -3 "$T/sq1.err")"
grep -q "('queue_partition.lanes','off'" "$SCH" && ok || bad "SQ1 the composed schema seeds ('queue_partition.lanes','off'"
python3 -I - "$SCH" "$T/hub.sqlite" > "$T/sq1.out" 2>&1 <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[2])
db.executescript(open(sys.argv[1]).read())
db.commit()
r = db.execute("SELECT value FROM settings WHERE key='queue_partition.lanes'").fetchone()
print(r[0] if r else "<no row>")
PY
[ "$(tail -1 "$T/sq1.out")" = off ] && ok || bad "SQ1 a fresh schema seeds queue_partition.lanes=off: $(tail -3 "$T/sq1.out")"
[ "$(grep -ci 'create table' "$DIR/worker/jobs/schema.d/202612011033-bh-10987-queue-partition-lanes.sql")" = 0 ] && ok \
  || bad "SQ1 the fragment creates no table"

# ============================================================================
# L. the per-lane red fallback
# ============================================================================
red() { ( . "$QLR_LIB"; mc_now() { echo "$NOW_EPOCH"; }; MC_LOG="${QLR_LOG:-$FXL/merge-conductor.log}"; qlr_red_lanes "$SLUG" ); }
# L1: the decision-rule table.
WANT=$'tests_a-test.sh\t60\t3\t5\ntests_c-test.sh\t100\t3\t3\ntests_i-test.sh\t100\t3\t3'
GOT=$(red)
[ "$GOT" = "$WANT" ] && ok || bad "L1 the red lanes of the fixture: got [$GOT] want [$WANT]"
for near in tests_b-test.sh tests_d-test.sh tests_e-test.sh tests_f-test.sh tests_g-test.sh tests_h-test.sh tests_j-test.sh tests_k-test.sh; do
  grep -q "^$near" <<<"$GOT" && bad "L1 near miss $near is not red: $GOT" || ok
done
# the rotation counts: without .log.1 lane i is gone
cp "$FX/merge-conductor.log" "$T/only.log"
GOT=$(QLR_LOG="$T/only.log" red)
[ "$GOT" = $'tests_a-test.sh\t60\t3\t5\ntests_c-test.sh\t100\t3\t3' ] && ok || bad "L1 lane i comes from .log.1 only: $GOT"
# an unreadable log: nothing red, rc 0
GOT=$(QLR_LOG="$T/no-such.log" red); RC=$?
[ "$RC" = 0 ] && [ -z "$GOT" ] && ok || bad "L1 an unreadable log is no red lane, rc 0 (rc $RC): $GOT"
# the memo: a second read in one tick does not re-read the log
TD="$T/tick"; mkdir -p "$TD"
( . "$QLR_LIB"; mc_now() { echo "$NOW_EPOCH"; }; MC_LOG="$T/only.log" MC_TICK_DIR="$TD" MC_TICK_ID=t1; qlr_red_lanes "$SLUG" >/dev/null
  : > "$T/only.log"; qlr_red_lanes "$SLUG" ) > "$T/memo.out"
grep -q '^tests_a-test.sh' "$T/memo.out" && ok || bad "L1 the per-tick memo answers the second read: $(cat "$T/memo.out")"
cp "$FX/merge-conductor.log" "$T/only.log"

# L2: through qp_enqueue_step on a fixture harness root with an impact map.
R="$T/r"; mkdir -p "$R/bin" "$R/tests" "$R/config/mergify/repos" "$R/logs" "$R/state"
cp "$DIR/bin/test-impact.sh" "$R/bin/test-impact.sh"
scratch_install_closure bin/test-impact.sh "$R" >/dev/null
MAP="$T/map"
{ printf 'tests/always-test.sh\t*\n'; printf 'tests/a-test.sh\tbin/a.sh\n'; printf 'tests/b-test.sh\tbin/b.sh\n'; } | LC_ALL=C sort > "$MAP"
for s in always a b; do printf '#!/bin/bash\n:\n' > "$R/tests/$s-test.sh"; done
for f in a b; do printf '#!/bin/bash\n:\n' > "$R/bin/$f.sh"; done
cp "$CONF" "$R/config/mergify/repos/cromford.conf"
# step <log> <lanes> <num> <head> <file> — qp_enqueue_step, mode enforce, a key,
# the PUT stub answers 200. mc_log writes the fixed stamp of NOW.
step() { local log="$1" lanes="$2" num="$3" head="$4"; shift 4
  printf '%s\n' "$@" > "$T/files.$num"
  ( export HARNESS="$R" TMPDIR="$T/tmp" QP_MAP="$MAP" PATH="$T/fakebin:$PATH" MERGIFY_API_URL=https://mergify.test/v1 MERGIFY_CI_KEY=fixture-key-10987
    export MC_LOG="$log" MC_ATTEMPTS="$T/attempts.txt" MC_STATE_DIR="$R/state"; unset H
    . "$QP_LIB"
    mc_now() { echo "$NOW_EPOCH"; }
    mc_log() { echo "2026-11-30 12:00:00Z $*" >> "$log"; }
    mc_alert() { printf '%s|%s|%s\n' "$1" "$2" "$3" >> "$T/alerts.log"; }
    eval "setting_get() { case \"\$1\" in queue_partition.lanes) printf '%s' '$lanes' ;; queue_partition.mode) printf enforce ;; *) return 2 ;; esac; }"
    gh_rest_var() { printf -v "$1" '%s' '{"title":"BH-1: a change","head":{"ref":"ticket/bh-1"},"labels":[]}'; }
    mc_pr_files() { cat "$T/files.$num"; }
    qp_enqueue_step "$SLUG" "$num" "$head" ) 2>"$T/step.err"
}
lreset() { rm -f "$M"/* "$T/attempts.txt" "$T/alerts.log"; scratch_rm "$R/state/queue-partition"; }
HEADA=a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1
HEADB=b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1
L2LOG="$T/l2.log"; cp "$FX/merge-conductor.log" "$L2LOG"; cp "$FXL/merge-conductor.log.1" "$L2LOG.1"
lreset
step "$L2LOG" on 501 "$HEADA" bin/a.sh; RC=$?
[ "$RC" = 0 ] && ok || bad "L2 a red-lane PR enqueues (rc $RC, err $(cat "$T/step.err"))"
grep -q "PARTITION $SLUG#501@${HEADA:0:12} lane=serial scopes=0 reason=lane red (tests_a-test.sh 60% of 5)" "$L2LOG" && ok \
  || bad "L2 a red-lane PR is logged on the serial lane with the reason: $(grep '#501' "$L2LOG")"
[ "$(jq -c . < "$M/body.1" 2>/dev/null)" = '{"scopes":[],"all_scopes":true}' ] && ok \
  || bad "L2 the uploaded body is the serial barrier: $(cat "$M/body.1" 2>/dev/null)"
grep -q "PARTITION-SCOPES $SLUG#501" "$L2LOG" && bad "L2 a serial-lane PR logs no PARTITION-SCOPES line" || ok
[ "$(grep -c LANE_RED "$T/alerts.log" 2>/dev/null)" = 1 ] && grep -q 'tests_a-test.sh red: 60% of 5 heads in 24h failed a batch' "$T/alerts.log" && ok \
  || bad "L2 one LANE_RED alert names the lane and the rate: $(cat "$T/alerts.log" 2>/dev/null)"
# a PR on a green lane keeps its scopes
rm -f "$M"/*
step "$L2LOG" on 502 "$HEADB" bin/b.sh
grep -q "PARTITION $SLUG#502@${HEADB:0:12} lane=scoped scopes=1" "$L2LOG" && [ "$(jq -c . < "$M/body.1" 2>/dev/null)" = '{"scopes":["tests_b-test.sh"],"all_scopes":false}' ] && ok \
  || bad "L2 a green-lane PR is scoped and its scopes uploaded: $(grep '#502' "$L2LOG") $(cat "$M/body.1" 2>/dev/null)"
# the same red fixture with the row off: scoped, no fallback, no qlr read
lreset; cp "$FX/merge-conductor.log" "$L2LOG"
step "$L2LOG" off 503 "$HEADA" bin/a.sh; RC=$?
grep -q "PARTITION $SLUG#503@${HEADA:0:12} lane=scoped scopes=1" "$L2LOG" && [ "$RC" = 0 ] && ok \
  || bad "L2 row off: the PR stays scoped (rc $RC): $(grep '#503' "$L2LOG")"
[ ! -s "$T/alerts.log" ] && ok || bad "L2 row off: no LANE_RED alert: $(cat "$T/alerts.log")"
( HARNESS="$R"; . "$QP_LIB"; setting_get() { [ "$1" = queue_partition.lanes ] && printf off; }; mc_log() { :; }
  gh_rest_var() { return 1; }; qp_enqueue_step "$SLUG" 504 "$HEADA" >/dev/null 2>&1; command -v qlr_red_lanes >/dev/null ) \
  && bad "L2 row off: queue-lane-red.sh is never loaded" || ok

# L3: the round trip. Real qp_enqueue_step calls write PARTITION-SCOPES, the
# real mc_log (bin/lib/mc/log.sh) writes FAILED_BATCH_RECORDED, qlr reads both,
# the next PR takes the fallback, and the report counts the reason.
L3LOG="$T/l3/merge-conductor.log"; mkdir -p "$T/l3"; : > "$L3LOG"; lreset
for i in 1 2 3 4; do
  h=$(printf 'd%d%039d' "$i" 0); h=${h:0:40}
  step "$L3LOG" on "60$i" "$h" bin/a.sh
done
grep -c "PARTITION-SCOPES $SLUG#60[1-4]@" "$L3LOG" | grep -qx 4 && ok || bad "L3 four scoped enqueues logged: $(cat "$L3LOG")"
( . "$DIR/bin/lib/mc/log.sh" >/dev/null 2>&1; MC_LOG="$L3LOG"
  for i in 1 2 3; do h=$(printf 'd%d%039d' "$i" 0); mc_log "FAILED_BATCH_RECORDED $SLUG#60$i ${h:0:40} code=batch_failed draft=#1 checks=x patch=-"; done )
[ "$(grep -c 'FAILED_BATCH_RECORDED' "$L3LOG")" = 3 ] && ok || bad "L3 the real mc_log wrote three FAILED lines: $(tail -3 "$L3LOG")"
# The fixture clock, as red() above: the PARTITION-SCOPES lines carry the
# fixture's 2026-11-30 12:00Z stamp, so a wall clock more than the window past
# it read none of them (red from 2026-12-01 12:00Z, batch draft #11237).
GOT=$( ( . "$QLR_LIB"; mc_now() { echo "$NOW_EPOCH"; }; MC_LOG="$L3LOG"; qlr_red_lanes "$SLUG" ) )
[ "$GOT" = $'tests_a-test.sh\t75\t3\t4' ] && ok || bad "L3 qlr reads the lines the writers wrote: [$GOT]"
step "$L3LOG" on 605 "$(printf 'e%039d' 0)" bin/a.sh
grep -q "PARTITION $SLUG#605@.* lane=serial scopes=0 reason=lane red (tests_a-test.sh 75% of 4)" "$L3LOG" && ok \
  || bad "L3 the next PR on the lane takes the fallback: $(grep '#605' "$L3LOG")"
( export NOW="$NOW_EPOCH" HARNESS="$T/nowhere"; bash "$DIR/bin/queue-lanes-report.sh" --slug "$SLUG" --log "$L3LOG" --ledger-log "$T/no-ledger.log" --conf "$CONF" --last 1d ) > "$T/rep.out" 2>&1
grep -qP '^1\tlane red \(tests_a-test\.sh 75% of 4\)$' "$T/rep.out" && ok || bad "L3 queue-lanes-report lists the lane red reason: $(cat "$T/rep.out")"

# L4: one alert per lane per UTC day.
A4="$T/a4"; mkdir -p "$A4"
alert() { ( QNOW="$1"; . "$QLR_LIB"; mc_now() { echo "$QNOW"; }; mc_alert() { printf '%s|%s|%s\n' "$1" "$2" "$3" >> "$A4/alerts"; }
  MC_ATTEMPTS="$A4/attempts.txt"; qlr_alert_once "$SLUG" "$2" ) 2>>"$A4/err"; }
: > "$A4/attempts.txt"
alert "$NOW_EPOCH" 'tests_a-test.sh 60% of 5'
alert "$NOW_EPOCH" 'tests_a-test.sh 60% of 5'
[ "$(grep -c . "$A4/alerts")" = 1 ] && ok || bad "L4 the same lane twice on one day is 1 alert: $(cat "$A4/alerts")"
alert "$NOW_EPOCH" 'tests_c-test.sh 100% of 3'
[ "$(grep -c . "$A4/alerts")" = 2 ] && ok || bad "L4 a second lane is 1 more: $(cat "$A4/alerts")"
alert "$((NOW_EPOCH + 86400))" 'tests_a-test.sh 60% of 5'
[ "$(grep -c . "$A4/alerts")" = 3 ] && ok || bad "L4 the next UTC day is 1 more: $(cat "$A4/alerts")"
CKA=$(printf '%s' tests_a-test.sh | cksum | cut -d' ' -f1); CKC=$(printf '%s' tests_c-test.sh | cksum | cut -d' ' -f1)
[ "$(cat "$A4/attempts.txt")" = "lanered $SLUG $CKA 20261130"$'\n'"lanered $SLUG $CKC 20261130"$'\n'"lanered $SLUG $CKA 20261201" ] && ok \
  || bad "L4 the \$MC_ATTEMPTS lines: $(cat "$A4/attempts.txt")"
head -1 "$A4/alerts" | grep -qx "$SLUG|LANE_RED|tests_a-test.sh red: 60% of 5 heads in 24h failed a batch; its PRs go to the serial lane (all_scopes) until it is under 40%. Rollback: queue_partition.lanes=off" && ok \
  || bad "L4 the alert text: $(head -1 "$A4/alerts")"

# ============================================================================
# K1. the knobs
# ============================================================================
GOT=$(QP_LANE_RED_PCT=70 red)
[ "$GOT" = $'tests_c-test.sh\t100\t3\t3\ntests_i-test.sh\t100\t3\t3' ] && ok || bad "K1 PCT 70 leaves only the 100% lanes: [$GOT]"
[ -z "$(QP_LANE_RED_PCT=100 red)" ] && ok || bad "K1 PCT 100 (strictly over) is no red lane"
[ -z "$(QP_LANE_RED_MIN=6 red)" ] && ok || bad "K1 MIN 6 is no red lane: $(QP_LANE_RED_MIN=6 red)"
[ -z "$(QP_LANE_RED_WINDOW_H=1 red)" ] && ok || bad "K1 WINDOW_H 1 is no red lane: $(QP_LANE_RED_WINDOW_H=1 red)"
[ "$(QP_LANE_RED_PCT=abc red)" = "$WANT" ] && [ "$(QP_LANE_RED_MIN=0 red)" = "$WANT" ] && [ "$(QP_LANE_RED_WINDOW_H=999 red)" = "$WANT" ] && ok \
  || bad "K1 a bad value reads as its fallback"
KD="$DIR/catalog/lanes.d/merge-conductor.knobs.d"
for kv in QP_LANE_RED_PCT:40 QP_LANE_RED_WINDOW_H:24 QP_LANE_RED_MIN:3 QP_MAX_FILES:25; do
  k=${kv%%:*}; v=${kv#*:}
  [ "$(jq -r .default "$KD/$k.json" 2>/dev/null)" = "$v" ] && [ "$(jq -r .env "$KD/$k.json")" = "$k" ] && ok || bad "K1 $KD/$k.json default is $v"
done
grep -q '_qlr_knob QP_LANE_RED_PCT 40 ' "$QLR_LIB" && grep -q '_qlr_knob QP_LANE_RED_WINDOW_H 24 ' "$QLR_LIB" && grep -q '_qlr_knob QP_LANE_RED_MIN 3 ' "$QLR_LIB" \
  && grep -q 'QP_MAX_FILES="${QP_MAX_FILES:-25}"' "$QP_LIB" && ok || bad "K1 the code fallbacks equal the knob defaults"
[ "$(jq -r .settable "$DIR/catalog/lanes.d/mergify-sync.knobs.d/MERGIFY_QUEUE_LANES.json")" = false ] && ok || bad "K1 MERGIFY_QUEUE_LANES is not settable (the row is the switch)"

# ============================================================================
# P. the serial-lane reduction
# ============================================================================
pimp() { printf '%s\n' "${@:2}" > "$T/pchanged"; ( HARNESS="$R"; unset H; [ -n "$1" ] && export QP_MAX_FILES="$1"; . "$QP_LIB"; qp_impact "$T/pchanged" "$MAP" ) | head -1; }
# P1: another repo's conf is not a serial path; this repo's render inputs are.
[[ "$(pimp '' config/mergify/repos/project-3.conf)" != 'lane=serial reason=serial path'* ]] && ok \
  || bad "P1 config/mergify/repos/project-3.conf alone is not a serial path: $(pimp '' config/mergify/repos/project-3.conf)"
[ "$(pimp '' config/mergify/repos/cromford.conf)" = 'lane=serial reason=serial path (config/mergify/repos/cromford.conf)' ] && ok \
  || bad "P1 cromford.conf is a serial path: $(pimp '' config/mergify/repos/cromford.conf)"
[ "$(pimp '' config/mergify/template.yml)" = 'lane=serial reason=serial path (config/mergify/template.yml)' ] && ok \
  || bad "P1 template.yml is a serial path: $(pimp '' config/mergify/template.yml)"
[[ "$(pimp '' config/mergify/repos/cromford.conf.bak)" != 'lane=serial reason=serial path'* ]] && ok \
  || bad "P1 the narrowing is anchored at the end"
# P2: QP_MAX_FILES is a knob with a fallback.
[ "$(pimp 3 bin/a.sh bin/b.sh docs/x.md docs/y.md)" = 'lane=serial reason=too-many-files (4 > 3)' ] && ok \
  || bad "P2 QP_MAX_FILES=3 with 4 files: $(pimp 3 bin/a.sh bin/b.sh docs/x.md docs/y.md)"
mapfile -t MANY < <(for i in $(seq 1 26); do echo "docs/n$i.md"; done)
for bv in x 0 -1 ''; do
  [ "$(pimp "$bv" "${MANY[@]}")" = 'lane=serial reason=too-many-files (26 > 25)' ] && ok || bad "P2 QP_MAX_FILES='$bv' is 25: $(pimp "$bv" "${MANY[@]}")"
done
# P3: the rest of the serial set still matches.
for p in .mergify.yml .github/x bin/lib/mc/queue.sh worker/jobs/schema.sql; do
  ( . "$QP_LIB"; grep -qE -e "$QP_SERIAL_RE_DEFAULT" <<<"$p" ) && ok || bad "P3 QP_SERIAL_RE_DEFAULT still matches $p"
done

# ============================================================================
# N1. no network
# ============================================================================
[ ! -s "$NET/unexpected.log" ] && ok || bad "N1 a case reached a network command: $(cat "$NET/unexpected.log")"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
