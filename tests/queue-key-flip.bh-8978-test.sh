#!/bin/bash
# hub-load: S1-S6 run the real bin/mergify-sync.sh end to end; its key gate (LANES_HELD) is top-level script code, not a bin/lib function
# tests/queue-key-flip.bh-8978-test.sh — BH-8978: a lanes flip without a
# working MERGIFY_CI_KEY must not hold every PR.
#
#   Y1  _qp_live_mode reads merge_queue.mode from <root>/.mergify.yml:
#       parallel, serial, or nothing (no file, empty, no merge_queue: key)
#   Y2  qp_key_why: rc 0 for a usable key, rc 1 and the reason otherwise
#   K1  live file serial, row on, no key: the real mc_enqueue_mergify labels
#   K2  live file parallel, row off, no key: held, one `not labelled` log line
#   K3  live file parallel, row on, a key and a PUT 200: uploaded, labelled
#   K4  no live file: today's row rule (row on holds, row off labels)
#   K5  live file parallel, mode row off: held, one `(partition mode off)` line
#   L1  after K2, bin/queue-scopes-evidence.sh reads newest=failed, rc 1
#   S1-S6  the real bin/mergify-sync.sh renders lanes on only with a usable key
#   V1  the committed .mergify.yml still renders from the conf, lanes on
#   N1  no case reaches a network
#
# Every case writes under its own $T dir. No vendor call, no live worker.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/queue-key-flip.bh-8978-test.sh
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
KEY=fixture-key-8978
unset MERGIFY_QUEUE_LANES MERGIFY_CI_KEY HARNESS_ENV_DIR

# N1: catch-all network stubs; a case that needs an answer puts its own first.
NET="$T/net"; mkdir -p "$NET"
for b in curl gh wget; do
  printf '#!/bin/bash\nprintf "%%s %%s\\n" "%s" "$*" >> "%s/unexpected.log"\nexit 7\n' "$b" "$NET" > "$NET/$b"
  chmod +x "$NET/$b"
done
export PATH="$NET:$PATH"

# The two live renders: main's committed file (parallel) and the serial render.
PAR="$T/parallel.yml"; SER="$T/serial.yml"
cp "$DIR/.mergify.yml" "$PAR"
( unset HARNESS_ENV_DIR; MERGIFY_QUEUE_LANES=off bash "$DIR/bin/mergify-template.sh" render "$CONF" ) > "$SER" 2>"$T/render.err"
grep -q '^merge_queue:' "$SER" && ! grep -q 'mode: parallel' "$SER" && ok \
  || bad "setup: the serial render has merge_queue: and no mode: $(head -3 "$SER") $(cat "$T/render.err")"

# ============================================================================
# Y1. _qp_live_mode
# ============================================================================
Y="$T/y"; mkdir -p "$Y"
mk() { mkdir -p "$Y/$1"; [ "$#" -gt 1 ] && printf '%b' "$2" > "$Y/$1/.mergify.yml"; return 0; }
mk 1; cp "$PAR" "$Y/1/.mergify.yml"
mk 2 'merge_queue:\n  max_parallel_checks: 6\n  mode: "parallel"\n\nqueue_rules: []\n'
mk 3 "merge_queue:\n  max_parallel_checks: 6\n  mode: parallel  \nqueue_rules: []\n"
mk 4; cp "$SER" "$Y/4/.mergify.yml"
mk 5 'merge_queue:\n  max_parallel_checks: 6\n#  mode: parallel\n  # mode: parallel\nqueue_rules: []\n'
mk 6 'merge_queue:\n  max_parallel_checks: 6\nqueue_rules:\n  - name: default\n    mode: parallel\n'
mk 7 'merge_queue:\n  mode: serial\nqueue_rules: []\n'
mk 8 ''
mk 9
mk 10 'queue_rules:\n  - name: default\n    mode: parallel\n'
lm() { ( . "$QP_LIB"; _qp_live_mode "$1" ); }
for n in 1 2 3; do [ "$(lm "$Y/$n")" = parallel ] && ok || bad "Y1 file $n reads parallel, got '$(lm "$Y/$n")'"; done
for n in 4 5 6 7; do [ "$(lm "$Y/$n")" = serial ] && ok || bad "Y1 file $n reads serial, got '$(lm "$Y/$n")'"; done
for n in 8 9 10; do r=$(lm "$Y/$n"); rc=$?; [ -z "$r" ] && [ "$rc" = 0 ] && ok || bad "Y1 file $n reads nothing, got '$r' rc $rc"; done

# ============================================================================
# Y2. qp_key_why
# ============================================================================
kw() { ( . "$QP_LIB"; qp_key_why "$@" ); }
r=$(kw 'abc123._~+/=-'); rc=$?
[ "$rc" = 0 ] && [ -z "$r" ] && ok || bad "Y2 a usable key: rc 0, no text (rc $rc, '$r')"
r=$( (export MERGIFY_CI_KEY="$KEY"; kw) ); rc=$?
[ "$rc" = 0 ] && ok || bad "Y2 the env key is the default (rc $rc, '$r')"
r=$( (unset MERGIFY_CI_KEY; kw) ); rc=$?
[ "$rc" = 1 ] && [ "$r" = "MERGIFY_CI_KEY not set" ] && ok || bad "Y2 unset: rc 1 not set (rc $rc, '$r')"
r=$(kw ''); rc=$?
[ "$rc" = 1 ] && [ "$r" = "MERGIFY_CI_KEY not set" ] && ok || bad "Y2 empty: rc 1 not set (rc $rc, '$r')"
for v in 'has space' 'semi;colon' $'new\nline'; do
  r=$(kw "$v"); rc=$?
  [ "$rc" = 1 ] && [ "$r" = "MERGIFY_CI_KEY is malformed" ] && ok || bad "Y2 '$v': rc 1 malformed (rc $rc, '$r')"
done

# ============================================================================
# K. the real conductor: mc_enqueue_mergify, as tests/queue-lanes-flip Q2
# ============================================================================
H="$T/h"; mkdir -p "$H/logs" "$H/state/merge-conductor" "$H/config/mergify/repos" "$T/tmp" "$T/fakebin"
cp "$CONF" "$H/config/mergify/repos/cromford.conf"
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
H12=${HEADQ:0:12}
U="https://github.com/$SLUG/pull/8978"
CLOG="$H/logs/merge-conductor.log"
calls() { cat "$M/n" 2>/dev/null || echo 0; }
labelled() { grep -q -- "-X POST repos/$SLUG/issues/8978/labels" "$G/calls" 2>/dev/null; }
# live <parallel|serial|none> — the harness root's .mergify.yml
live() { rm -f "$H/.mergify.yml"; case "$1" in parallel) cp "$PAR" "$H/.mergify.yml" ;; serial) cp "$SER" "$H/.mergify.yml" ;; esac; }
kreset() { rm -f "$G"/* "$M"/*; scratch_rm "$H/state/merge-conductor/queue-partition"; : > "$CLOG"; printf '.mergify.yml\n' > "$G/files"; live "$1"; }
# enq <lanes-row|-> <mode-row>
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
  MC_MERGIFY_SETTLE=0 MC_MERGIFY_WAIT_S=0 mc_enqueue_mergify "$SLUG" "$U" "$HEADQ"
) 2>"$T/enq.err"; }
held_lines() { grep -c "PARTITION $SLUG#8978: scopes not uploaded on $H12 ($1); the queue is parallel, not labelled" "$CLOG"; }

# K1: live serial, row on, enforce, no key: the queue Mergify runs is serial.
kreset serial
OUT=$( (unset MERGIFY_CI_KEY; enq on enforce) ); RC=$?
[ "$RC" = 0 ] && labelled && [ "$(calls)" = 0 ] && ok \
  || bad "K1 live serial + row on + no key: rc 0, labelled, 0 curl (rc $RC, calls $(calls), out $OUT, err $(head -3 "$T/enq.err"))"
grep -q "scopes not uploaded on $H12 (MERGIFY_CI_KEY not set); the queue is serial, enqueue proceeds" "$CLOG" && ok \
  || bad "K1 the serial log line: $(grep PARTITION "$CLOG")"

# K2: live parallel, row off, enforce, no key: held with one log line.
kreset parallel
OUT=$( (unset MERGIFY_CI_KEY; enq off enforce) ); RC=$?
[ "$RC" = 3 ] && ! labelled && grep -q "queue scopes could not be uploaded on $H12 (MERGIFY_CI_KEY not set) — not labelled" <<<"$OUT" && ok \
  || bad "K2 live parallel + row off + no key: rc 3, not labelled (rc $RC, out $OUT)"
[ "$(held_lines 'MERGIFY_CI_KEY not set')" = 1 ] && ok || bad "K2 one hold log line: $(grep PARTITION "$CLOG")"

# L1: the evidence probe reads that hold as the newest result.
EV=$(HARNESS="$H" bash "$DIR/bin/queue-scopes-evidence.sh" cromford 2>&1); RC=$?
[ "$RC" = 1 ] && grep -q 'newest=failed' <<<"$EV" && ok || bad "L1 evidence after K2: newest=failed rc 1 (rc $RC): $EV"

# K3: live parallel, row on, a key, PUT 200: one PUT, then the label.
kreset parallel; echo 200 > "$M/code"
OUT=$(MERGIFY_CI_KEY="$KEY" enq on enforce); RC=$?
[ "$RC" = 0 ] && labelled && [ "$(calls)" = 1 ] && grep -q "PARTITION $SLUG#8978: scopes uploaded on $H12 (HTTP 200)" "$CLOG" && ok \
  || bad "K3 live parallel + key + 200: rc 0, 1 PUT, labelled (rc $RC, calls $(calls), out $OUT): $(grep PARTITION "$CLOG")"
grep -q 'not labelled' "$CLOG" && bad "K3 no hold line: $(grep PARTITION "$CLOG")" || ok

# K4: no live file: today's row rule.
kreset none
OUT=$( (unset MERGIFY_CI_KEY; enq on enforce) ); RC=$?
[ "$RC" = 3 ] && ! labelled && ok || bad "K4 no live file + row on + no key: rc 3 (rc $RC, out $OUT)"
kreset none
OUT=$( (unset MERGIFY_CI_KEY; enq off enforce) ); RC=$?
[ "$RC" = 0 ] && labelled && ok || bad "K4 no live file + row off: rc 0, labelled (rc $RC, out $OUT)"

# K5: live parallel, mode row off: held, one line.
kreset parallel
OUT=$( (unset MERGIFY_CI_KEY; enq on off) ); RC=$?
[ "$RC" = 3 ] && ! labelled && [ "$(held_lines 'partition mode off')" = 1 ] && ok \
  || bad "K5 live parallel + mode off: rc 3, one hold line (rc $RC, out $OUT): $(grep PARTITION "$CLOG")"

# ============================================================================
# S. the real bin/mergify-sync.sh: lanes on only with a usable key
# ============================================================================
SH="$T/sh"; mkdir -p "$SH/config/mergify/repos" "$SH/logs" "$SH/bin" "$T/sbin" "$T/sfx" "$T/envd"
printf 'slug=example-org/demo\ncheck=ci\n' > "$SH/config/mergify/repos/demo.conf"
echo "example-org/demo" > "$T/sfx/visible"
cat > "$T/tpl" <<EOF
#!/bin/bash
printf '%s %s\n' "\$1" "\${MERGIFY_QUEUE_LANES-<unset>}" >> "$T/tpl.log"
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
row() { printf 'setting_get() { [ "$1" = queue_partition.lanes ] && { printf %s; return 0; }; return 2; }\n' "$1" > "$SH/bin/jobs-client.sh"; }
sreset() { : > "$T/tpl.log"; : > "$SH/logs/ALERTS.log"; : > "$SH/logs/mergify-sync.log"; scratch_rm "$SH/state"; rm -f "$T/envd/global.env"; }
sync_check() { ( export PATH="$T/sbin:$PATH" HARNESS="$SH" MERGIFY_TEMPLATE_BIN="$T/tpl" GH_APP_TOKENS=0 GH_TOKEN=fixture HARNESS_ENV_DIR="$T/envd"
  bash "$DIR/bin/mergify-sync.sh" check example-org/demo ) > "$T/sync.out" 2>"$T/sync.err"; }
held() { grep -c 'LANES_HELD' "$SH/logs/mergify-sync.log"; }
alerts() { grep -c 'NEEDS_HUMAN: mint MERGIFY_CI_KEY' "$SH/logs/ALERTS.log"; }
keyleak() { grep -rlF -- "$1" "$T/sync.out" "$T/sync.err" "$SH/logs" 2>/dev/null; }

# S1: row on, key in env: on, no hold.
sreset; row on
( unset MERGIFY_QUEUE_LANES; MERGIFY_CI_KEY="$KEY" sync_check ); RC=$?
grep -qx 'compare on' "$T/tpl.log" && [ "$(held)" = 0 ] && ok || bad "S1 row on + key: on, no LANES_HELD (rc $RC): $(cat "$T/tpl.log" "$T/sync.out")"
grep -q IN_SYNC "$T/sync.out" && ok || bad "S1 the stub comparator answered (sanity): $(cat "$T/sync.out" "$T/sync.err")"

# S2: row on, no key anywhere: off, one LANES_HELD, one ALERTS line.
sreset; row on
( unset MERGIFY_QUEUE_LANES MERGIFY_CI_KEY; sync_check ); RC=$?
grep -qx 'compare off' "$T/tpl.log" && ok || bad "S2 row on + no key: the template sees off (rc $RC): $(cat "$T/tpl.log")"
[ "$RC" = 0 ] && ok || bad "S2 the exit code stays the comparator's (IN_SYNC rc 0), got $RC"
[ "$(held)" = 1 ] && grep -q 'LANES_HELD queue_partition.lanes=on but MERGIFY_CI_KEY not set' "$SH/logs/mergify-sync.log" && grep -q LANES_HELD "$T/sync.out" && ok \
  || bad "S2 one LANES_HELD line in the log and stdout: $(cat "$SH/logs/mergify-sync.log") | $(cat "$T/sync.out")"
[ "$(alerts)" = 1 ] && ok || bad "S2 one ALERTS line: $(cat "$SH/logs/ALERTS.log")"

# S3: twice on one day: still one ALERTS line.
( unset MERGIFY_QUEUE_LANES MERGIFY_CI_KEY; sync_check )
[ "$(alerts)" = 1 ] && [ "$(held)" = 2 ] && ok || bad "S3 two runs: 1 ALERTS line, 2 log lines: $(cat "$SH/logs/ALERTS.log")"

# S4: row on, malformed key in env: off, the key never logged.
sreset; row on
( unset MERGIFY_QUEUE_LANES; MERGIFY_CI_KEY='bad;key-8978' sync_check )
grep -qx 'compare off' "$T/tpl.log" && grep -q 'MERGIFY_CI_KEY is malformed' "$SH/logs/mergify-sync.log" && ok \
  || bad "S4 a malformed key: off, reason malformed: $(cat "$T/tpl.log" "$SH/logs/mergify-sync.log")"
[ -z "$(keyleak 'bad;key-8978')" ] && ok || bad "S4 the key text is in: $(keyleak 'bad;key-8978')"

# S5: row on, the key only as a quoted export line in global.env: on.
sreset; row on
printf 'OTHER=1\nexport MERGIFY_CI_KEY="%s"\n' "$KEY" > "$T/envd/global.env"
( unset MERGIFY_QUEUE_LANES MERGIFY_CI_KEY; sync_check )
grep -qx 'compare on' "$T/tpl.log" && [ "$(held)" = 0 ] && [ "$(alerts)" = 0 ] && ok \
  || bad "S5 key in global.env: on, no hold: $(cat "$T/tpl.log" "$SH/logs/mergify-sync.log")"
[ -z "$(keyleak "$KEY")" ] && ok || bad "S5 the key text is in: $(keyleak "$KEY")"
# the last line wins: a later malformed line is off
printf 'MERGIFY_CI_KEY=%s\nMERGIFY_CI_KEY=bad key\n' "$KEY" > "$T/envd/global.env"; : > "$T/tpl.log"
( unset MERGIFY_QUEUE_LANES MERGIFY_CI_KEY; sync_check )
grep -qx 'compare off' "$T/tpl.log" && ok || bad "S5 the last global.env line decides: $(cat "$T/tpl.log")"

# S6: row off, no key: off, nothing held; a preset env is the seam.
sreset; row off
( unset MERGIFY_QUEUE_LANES MERGIFY_CI_KEY; sync_check )
grep -qx 'compare off' "$T/tpl.log" && [ "$(held)" = 0 ] && [ "$(alerts)" = 0 ] && ok \
  || bad "S6 row off: off, no LANES_HELD, no ALERTS: $(cat "$T/tpl.log" "$SH/logs/mergify-sync.log" "$SH/logs/ALERTS.log")"
sreset; row off
( unset MERGIFY_CI_KEY; MERGIFY_QUEUE_LANES=on sync_check )
grep -qx 'compare on' "$T/tpl.log" && [ "$(held)" = 0 ] && ok || bad "S6 a preset env on with no key stays on: $(cat "$T/tpl.log")"
rm -f "$SH/bin/jobs-client.sh"

# ============================================================================
# V1. bullet 1 stays on main: the committed file is the lanes-on render
# ============================================================================
if python3 -c 'import yaml' 2>/dev/null; then
  ( cd "$DIR" && unset MERGIFY_QUEUE_LANES && bash bin/mergify-template.sh --check ) > "$T/v1.out" 2>&1; RC=$?
  [ "$RC" = 0 ] && ok || bad "V1 mergify-template.sh --check rc 0 (rc $RC): $(cat "$T/v1.out")"
else
  echo "V1 skipped: PyYAML missing"
fi
grep -qx '  mode: parallel' "$DIR/.mergify.yml" && ok || bad "V1 the committed .mergify.yml has mode: parallel"

# N1
[ ! -s "$NET/unexpected.log" ] && ok || bad "N1 a case reached a network stub: $(cat "$NET/unexpected.log")"

echo "queue-key-flip.bh-8978: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
