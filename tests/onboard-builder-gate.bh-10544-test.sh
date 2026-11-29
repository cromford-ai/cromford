#!/bin/bash
# tests/onboard-builder-gate.bh-10544-test.sh — BH-10544 (BH-9442 item 4): the
# hub half of the onboarding builder gate in bin/onboard-canary.sh.
#
# The onboarding canary also runs the harness builder gate (install, typecheck,
# database setup, unit suite) once on a pool machine and records every
# could-not-run fault by name. The hub queues one OG-<yyyymmddhhmmss> pool row,
# reads it back and writes the settings row onboard.<p>.builder_gate.
#
# The REAL script runs from a scratch harness with a file-backed jobs client
# (settings, queue-put, queue-row, queue-done; each logs its argv), a
# fleet-conf stub, a lane-alert stub and a gh/curl tripwire on PATH. No network,
# no clock (ONBOARD_CANARY_NOW).
#
#   Q1  a hold-mode canary on a pool project: one queue-put of OG-<14 digits>,
#       target fly, meta kind onboard_gate with the slug; state queued
#   Q2  no flags/fly-pool-<p>: record `off`, 0 queue calls, no alert, --status
#       prints line 1 only
#   Q3  a failed put stays owed and is put again on the next tick
#   Q4  an unreadable row changes nothing
#   Q5  claimed past ONBOARD_CANARY_BUILDER_GATE_TIMEOUT_MIN (knob 1): one
#       queue-done failed, could-not-run pool:timeout, one alert; under the
#       default the same row waits
#   Q6  a failed settings write keeps the hub file; the next tick records it
#   Q7  a row that exists before the put is adopted: 0 puts
#   H1-H6  the parse rule (clean / fault + red / red / box / unknown word /
#       missing step)
#   RT1 the RESULT line the pool lib writes for a pg-setup fault, through a
#       fake row into the tick: the settings row names db:pg-setup
#   RT2 --status prints line 2 with the same sha and faults
#   A1  a fault: exactly one alert onboard-builder-gate:<p>:<key> naming it
#   A2  clean: no alert     A3 canary_gate stays held after a fault record
#   W1  a weekly canary on a pool project requests nothing
#   B1  --builder-gate on an unheld project: owed, then queued next tick
#   B2  --builder-gate with a bad name: rc 64
#   V2  0 gh and 0 curl calls
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/onboard-builder-gate.bh-10544-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
for c in jq git; do command -v "$c" >/dev/null 2>&1 || { echo "SKIP: $c missing"; exit 0; }; done
unset ONBOARD_CANARY_BUILDER_GATE_TIMEOUT_MIN

H="$T/h"; ROWS="$T/rows"; Q="$T/q"
mkdir -p "$H/bin/lib" "$H/logs" "$H/flags" "$H/state/onboard-canary" "$ROWS" "$Q" "$T/stub"
cp "$DIR/bin/onboard-canary.sh" "$H/bin/"
# scratch-closure-allow: gh-rest.sh alone, as tests/onboard-canary.bh-9442-test.sh does: the full closure brings lane-gate.sh and live knob reads
cp "$DIR/bin/lib/gh-rest.sh" "$H/bin/lib/"
: > "$T/projects"; : > "$T/alerts.log"; : > "$T/jc.log"; : > "$T/vendor.log"

# The jobs client. Settings: $ROWS/<key> (.set-rc forces setting-set's rc).
# Queue rows: $Q/<p>.<key> holds the queue-row TSV (status, enqueued_at,
# claimed_by, requested_by, reason). .put-rc / .row-rc force those verbs' rc.
cat > "$H/bin/jobs-client.sh" <<EOF
#!/bin/bash
case "\$1" in
  setting-get) [ -f "$ROWS/\$2" ] || { echo; exit 2; }; cat "$ROWS/\$2"; echo ;;
  setting-set) [ -f "$ROWS/.set-rc" ] && exit "\$(cat "$ROWS/.set-rc")"; printf '%s' "\$3" > "$ROWS/\$2" ;;
  queue-put) printf 'queue-put|%s|%s|%s|%s|%s|%s\n' "\$2" "\$3" "\$4" "\$5" "\$6" "\$7" >> "$T/jc.log"
    if [ -f "$Q/.put-rc" ]; then r=\$(cat "$Q/.put-rc"); [ "\$r" = 3 ] && printf 'refused plan_blocked\n'; exit "\$r"; fi
    printf '%s' "\$7" > "$Q/\$2.\$3.meta"
    printf 'queued\t2026-11-28T04:00:00Z\t-\thub\t-' > "$Q/\$2.\$3"; echo queued ;;
  queue-row) printf 'queue-row|%s|%s\n' "\$2" "\$3" >> "$T/jc.log"
    [ -f "$Q/.row-rc" ] && exit "\$(cat "$Q/.row-rc")"
    [ -f "$Q/\$2.\$3" ] || { echo; exit 2; }; cat "$Q/\$2.\$3"; echo ;;
  queue-done) printf 'queue-done|%s|%s|%s|%s\n' "\$2" "\$3" "\$4" "\$5" >> "$T/jc.log"
    [ -f "$Q/\$2.\$3" ] && printf '%s\t-\t-\t-\t%s' "\${4:-done}" "\$5" > "$Q/\$2.\$3"; exit 0 ;;
  *) exit 2 ;;
esac
EOF
cat > "$H/bin/fleet-conf.sh" <<EOF
#!/bin/bash
[ "\$1" = --projects ] && { cat "$T/projects"; exit 0; }
[ "\$2" = repo ] && { echo "Test/\$1"; exit 0; }
exit 1
EOF
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s"\n' "$T/alerts.log" > "$H/bin/lane-alert.sh"
for v in gh curl; do printf '#!/bin/bash\nprintf "%s %%s\\n" "$*" >> "%s"\nexit 1\n' "$v" "$T/vendor.log" > "$T/stub/$v"; done
chmod +x "$H/bin/"*.sh "$T/stub/"*

NOW=1800000000
oc() { # oc <args...> — sets OUT and RC
  OUT=$(cd "$T" && env -u BUILDER_EXEC HARNESS="$H" ONBOARD_CANARY_NOW="${CNOW:-$NOW}" PATH="$T/stub:$PATH" \
    ${OC_ENV[@]+"${OC_ENV[@]}"} bash "$H/bin/onboard-canary.sh" "$@" 2>&1); RC=$?
}
OC_ENV=()
bgf() { printf '%s/state/onboard-canary/builder-gate/%s.json' "$H" "$1"; }
bg() { jq -r ".$2" "$(bgf "$1")" 2>/dev/null; }
brow() { jq -r ".$2 | if type == \"array\" then join(\",\") else . end" "$ROWS/onboard.$1.builder_gate" 2>/dev/null; }
puts() { grep -c "^queue-put|$1|" "$T/jc.log"; }
nalerts() { grep -v -- '--resolve' "$T/alerts.log" | grep -c -- "--id onboard-builder-gate:$1:"; }
# canary <p> <mode> — a finished, closed canary of that mode (no GitHub read on tick).
canary() {
  jq -nc --arg p "$1" --arg m "$2" '{project:$p, slug:("Test/" + $p), state:"green", pr:1, url:"https://github.com/Test/x/pull/1", sha:"aaaa", branch:"", opened:1799990000, mode:$m, closed:true}' \
    > "$H/state/onboard-canary/$1.json"
}
pool() { printf '2\n' > "$H/flags/fly-pool-$1"; }
row() { printf '%s\t2026-11-28T04:00:00Z\tpool-m1\thub\t%s' "$3" "${4:--}" > "$Q/$1.$2"; } # row <p> <key> <status> [reason]
SHA40=$(printf 'c%.0s' $(seq 1 40))

# ── Q1 ────────────────────────────────────────────────────────────────────────
canary qa hold; pool qa
oc --tick
[ "$RC" = 0 ] && ok || bad "Q1 --tick rc 0: rc=$RC $OUT"
[ "$(puts qa)" = 1 ] && ok || bad "Q1 THE POINT: one queue-put for the held canary: $(cat "$T/jc.log")"
PUT=$(grep "^queue-put|qa|" "$T/jc.log" | head -1)
KEY=$(printf '%s' "$PUT" | cut -d'|' -f3)
[[ "$KEY" =~ ^OG-[0-9]{14}$ ]] && ok || bad "Q1 the key is OG-<14 digits>: '$KEY'"
[ "$KEY" = "OG-$(date -u -d "@$NOW" +%Y%m%d%H%M%S)" ] && ok || bad "Q1 the key is the request time: '$KEY'"
[ "$(printf '%s' "$PUT" | cut -d'|' -f4,5,6)" = "$KEY|fly|" ] && ok || bad "Q1 ticket = the key (a row with no ticket id is quarantined by the pool), target fly, no attempt: '$PUT'"
META=$(printf '%s' "$PUT" | cut -d'|' -f7-)
[ "$(jq -r '.kind' <<<"$META")" = onboard_gate ] && [ "$(jq -r '.slug' <<<"$META")" = Test/qa ] && [ "$(jq -r '.requested_at' <<<"$META")" = "$NOW" ] && ok \
  || bad "Q1 meta {kind:onboard_gate, slug, requested_at}: '$META'"
[ "$(bg qa state)" = queued ] && [ "$(bg qa key)" = "$KEY" ] && ok || bad "Q1 the hub file is queued with the key: $(cat "$(bgf qa)" 2>/dev/null)"
grep -q "^queue-row|qa|$KEY" "$T/jc.log" && ok || bad "Q1 the row is read before the put (a put that landed before a crash is adopted)"
oc --tick
[ "$(puts qa)" = 1 ] && ok || bad "Q1 a queued row is never put again: $(puts qa) puts"
QAKEY="$KEY"

# ── Q2 ────────────────────────────────────────────────────────────────────────
: > "$T/jc.log"
canary qb hold
oc --tick
[ "$(bg qb state)" = off ] && [ "$(brow qb state)" = off ] && ok || bad "Q2 not on the pool: record off: $(cat "$(bgf qb)" 2>/dev/null) row=$(cat "$ROWS/onboard.qb.builder_gate" 2>/dev/null)"
grep -q '|qb|' "$T/jc.log" && bad "Q2 no queue call for a project not on the pool: $(cat "$T/jc.log")" || ok
[ "$(nalerts qb)" = 0 ] && ok || bad "Q2 off is never alerted"
oc --status qb
[ "$(printf '%s\n' "$OUT" | wc -l)" = 1 ] && ok || bad "Q2 --status prints line 1 only for off: '$OUT'"

# ── Q3 ────────────────────────────────────────────────────────────────────────
: > "$T/jc.log"; canary qc hold; pool qc; echo 1 > "$Q/.put-rc"
oc --tick
[ "$(bg qc state)" = owed ] && ok || bad "Q3 a failed put stays owed: $(cat "$(bgf qc)" 2>/dev/null)"
[ "$RC" = 0 ] && ok || bad "Q3 --tick rc is unchanged by the builder gate: $RC"
K3=$(bg qc key); rm -f "$Q/.put-rc"
oc --tick
[ "$(puts qc)" = 2 ] && [ "$(bg qc state)" = queued ] && [ "$(bg qc key)" = "$K3" ] && ok || bad "Q3 the next tick puts the same key again: puts=$(puts qc) $(cat "$(bgf qc)")"

# ── Q4 ────────────────────────────────────────────────────────────────────────
before=$(cat "$(bgf qc)"); echo 1 > "$Q/.row-rc"
oc --tick
[ "$(cat "$(bgf qc)")" = "$before" ] && ok || bad "Q4 an unreadable row changes nothing: $(cat "$(bgf qc)")"
grep -q '^queue-done' "$T/jc.log" && bad "Q4 no queue-done on an unreadable row" || ok
rm -f "$Q/.row-rc"

# ── Q6 / A1 / A3 ──────────────────────────────────────────────────────────────
printf 'held' > "$ROWS/onboard.qa.canary_gate"
row qa "$QAKEY" done "OGATE_DONE $SHA40 install=ok typecheck=fail:2 db=could-not-run:pg-setup unit=could-not-run:no-db"
echo 1 > "$ROWS/.set-rc"; before=$(cat "$(bgf qa)")
oc --tick
[ "$RC" = 0 ] && ok || bad "Q6 --tick rc stays 0 when the builder-gate row write fails: $RC"
[ "$(cat "$(bgf qa)")" = "$before" ] && [ "$(nalerts qa)" = 0 ] && ok || bad "Q6 a failed row write keeps the hub file and sends no alert: $(cat "$(bgf qa)")"
rm -f "$ROWS/.set-rc"
oc --tick
[ "$(brow qa state)" = could-not-run ] && [ "$(brow qa sha)" = "$SHA40" ] && ok || bad "Q6 the next tick records it: $(cat "$ROWS/onboard.qa.builder_gate" 2>/dev/null)"
[ "$(brow qa faults)" = "db:pg-setup,unit:no-db" ] && [ "$(brow qa red)" = "typecheck:2" ] && [ "$(brow qa key)" = "$QAKEY" ] && ok \
  || bad "Q6 faults and red by name: $(cat "$ROWS/onboard.qa.builder_gate")"
[ "$(nalerts qa)" = 1 ] && grep -- "--id onboard-builder-gate:qa:$QAKEY" "$T/alerts.log" | grep -q 'db:pg-setup' && ok \
  || bad "A1 exactly one alert onboard-builder-gate:qa:<key> naming db:pg-setup: $(cat "$T/alerts.log")"
[ "$(cat "$ROWS/onboard.qa.canary_gate")" = held ] && ok || bad "A3 a builder-gate fault never changes canary_gate"
oc --tick
[ "$(nalerts qa)" = 1 ] && ok || bad "A1 a second tick sends no second alert"

# ── Q5 ────────────────────────────────────────────────────────────────────────
: > "$T/jc.log"
row qc "$K3" claimed
CNOW=$((NOW + 61)) oc --tick
[ "$(bg qc state)" = queued ] && ok || bad "Q5 under the default timeout (180 min) a claimed row waits: $(bg qc state)"
OC_ENV=(ONBOARD_CANARY_BUILDER_GATE_TIMEOUT_MIN=1)
CNOW=$((NOW + 61)) oc --tick
OC_ENV=()
grep -q "^queue-done|qc|$K3|failed|" "$T/jc.log" && ok || bad "Q5 one queue-done failed at the knob's timeout: $(cat "$T/jc.log")"
[ "$(bg qc state)" = could-not-run ] && [ "$(brow qc faults)" = pool:timeout ] && ok || bad "Q5 could-not-run pool:timeout: $(cat "$ROWS/onboard.qc.builder_gate" 2>/dev/null)"
[ "$(nalerts qc)" = 1 ] && ok || bad "Q5 one alert: $(nalerts qc)"
oc --tick
[ "$(grep -c '^queue-done|qc|' "$T/jc.log")" = 1 ] && [ "$(nalerts qc)" = 1 ] && ok || bad "Q5 a terminal record is never re-read or re-alerted"

# ── RT2 ───────────────────────────────────────────────────────────────────────
oc --status qa
L2=$(printf '%s\n' "$OUT" | sed -n 2p)
case "$L2" in "qa builder-gate could-not-run ${SHA40:0:12} db:pg-setup,unit:no-db,typecheck:2 "*) ok ;; *) bad "RT2 --status line 2: '$OUT'" ;; esac
[ "$(printf '%s\n' "$OUT" | sed -n 1p | cut -d' ' -f1-3)" = "qa held green" ] && ok || bad "RT2 line 1 is unchanged: '$OUT'"

# ── Q7 ────────────────────────────────────────────────────────────────────────
: > "$T/jc.log"; canary qd hold; pool qd
K7="OG-$(date -u -d "@$NOW" +%Y%m%d%H%M%S)"; row qd "$K7" queued
oc --tick
[ "$(puts qd)" = 0 ] && [ "$(bg qd state)" = queued ] && ok || bad "Q7 an existing row is adopted, never put twice: puts=$(puts qd) $(cat "$(bgf qd)" 2>/dev/null)"

# ── A2: clean ─────────────────────────────────────────────────────────────────
row qd "$K7" done "OGATE_DONE $SHA40 install=ok typecheck=ok db=off unit=ok"
oc --tick
[ "$(brow qd state)" = clean ] && [ "$(nalerts qd)" = 0 ] && ok || bad "A2 clean is recorded and never alerted: $(cat "$ROWS/onboard.qd.builder_gate" 2>/dev/null) alerts=$(nalerts qd)"

# ── H1-H6: the parse rule ─────────────────────────────────────────────────────
parse() { ( ONBOARD_CANARY_LIB_ONLY=1 HARNESS="$H" ONBOARD_CANARY_NOW=$NOW PATH="$T/stub:$PATH"
            . "$H/bin/onboard-canary.sh"; bg_parse "$1" ) 2>/dev/null; }
TAB=$'\t'
[ "$(parse "OGATE_DONE $SHA40 install=ok typecheck=off db=off unit=ok")" = "clean$TAB$SHA40$TAB$TAB" ] && ok || bad "H1 all ok/off is clean: '$(parse "OGATE_DONE $SHA40 install=ok typecheck=off db=off unit=ok")'"
[ "$(parse "OGATE_DONE $SHA40 install=could-not-run:install typecheck=fail:2 db=ok unit=ok")" = "could-not-run$TAB$SHA40${TAB}install:install${TAB}typecheck:2" ] && ok \
  || bad "H2 a fault and a red: '$(parse "OGATE_DONE $SHA40 install=could-not-run:install typecheck=fail:2 db=ok unit=ok")'"
[ "$(parse "OGATE_DONE $SHA40 install=ok typecheck=ok db=ok unit=fail:1")" = "red$TAB$SHA40$TAB${TAB}unit:1" ] && ok || bad "H3 red only"
[ "$(parse "OGATE_BOX_FAILED clone x y")" = "could-not-run$TAB${TAB}box:clone$TAB" ] && ok || bad "H4 a box fault: '$(parse "OGATE_BOX_FAILED clone x y")'"
[ "$(parse "CPV_DEPLOYED $SHA40")" = "could-not-run$TAB${TAB}pool:failed$TAB" ] && ok || bad "H5 an unknown word is never a pass: '$(parse "CPV_DEPLOYED $SHA40")'"
[ "$(parse "OGATE_DONE $SHA40 install=ok typecheck=ok unit=ok")" = "could-not-run$TAB$SHA40${TAB}parse:db$TAB" ] && ok || bad "H6 a missing step is parse:<step>, never clean: '$(parse "OGATE_DONE $SHA40 install=ok typecheck=ok unit=ok")'"
case "$(parse "OGATE_DONE $SHA40 install=ok typecheck=ok db=weird unit=ok")" in could-not-run*parse:db*) ok ;; *) bad "H6 an unknown step value is parse:<step>" ;; esac
# H5 through the tick: a CPV word on the row.
canary qe hold; pool qe; oc --tick; K5=$(bg qe key)
row qe "$K5" done "CPV_DEPLOYED $SHA40"; oc --tick
[ "$(brow qe state)" = could-not-run ] && [ "$(brow qe faults)" = pool:failed ] && ok || bad "H5 a CPV word on an OG row is pool:failed: $(cat "$ROWS/onboard.qe.builder_gate" 2>/dev/null)"
canary qf hold; pool qf; oc --tick; K6=$(bg qf key)
row qf "$K6" failed "console preview RESULT and row key do not match"; oc --tick
[ "$(brow qf faults)" = pool:failed ] && grep -- "--id onboard-builder-gate:qf:" "$T/alerts.log" | grep -q 'do not match' && ok \
  || bad "H5 a failed row is pool:failed and the alert carries the reason: $(cat "$ROWS/onboard.qf.builder_gate" 2>/dev/null)"

# ── RT1: the pool lib's own RESULT line through the hub ───────────────────────
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
W="$T/rt/work"; mkdir -p "$W" "$T/rt/sbin" "$T/rt/tmp"
git init -q -b main "$W"
printf '{"scripts":{"test":"vitest run"}}\n' > "$W/package.json"; echo '{}' > "$W/package-lock.json"; echo '{}' > "$W/tsconfig.json"
git -C "$W" add -A; git -C "$W" commit -qm base; git init -q --bare -b main "$T/rt/o.git"; git -C "$W" push -q "$T/rt/o.git" main
git clone -q "$T/rt/o.git" "$T/rt/clone"
printf '#!/bin/bash\nexit 0\n' > "$T/rt/sbin/npm"; cp "$T/rt/sbin/npm" "$T/rt/sbin/npx"; chmod +x "$T/rt/sbin/"*
echo '{"key":"OG-1"}' > "$T/rt/job.json"
( export PATH="$T/rt/sbin:$PATH" TMPDIR="$T/rt/tmp" HARNESS="$T/rt/noharness" OGJ_NPM="$T/rt/sbin/npm" OGJ_NPX="$T/rt/sbin/npx"
  . "$DIR/bin/lib/onboard-gate-job.sh"
  pgt_enabled() { return 0; }; pgt_start() { PGT_URL=x; return 0; }; pgt_setup() { return 4; }
  pgt_env() { PGT_ENV=(env); }; pgt_stop() { :; }; dh_free_mb() { echo 99999; }; dh_knob() { echo "$2"; }; rebase_tsc_heap() { echo "4096 x"; }
  ogj_run "$T/rt/clone" rt "$T/rt/job.json" "$T/rt/RESULT" ) >/dev/null 2>&1
RTL=$(head -1 "$T/rt/RESULT" 2>/dev/null | head -c 400)
canary qg hold; pool qg; oc --tick; KG=$(bg qg key)
row qg "$KG" done "$RTL"; oc --tick
[ "$(brow qg state)" = could-not-run ] && [ "$(brow qg faults)" = "db:pg-setup,unit:no-db" ] \
  && [ "$(brow qg sha)" = "$(git -C "$T/rt/clone" rev-parse HEAD)" ] && ok \
  || bad "RT1 the pool lib's RESULT ($RTL) reads back as could-not-run db:pg-setup with the sha: $(cat "$ROWS/onboard.qg.builder_gate" 2>/dev/null)"

# ── W1 ────────────────────────────────────────────────────────────────────────
: > "$T/jc.log"; canary qw weekly; pool qw
oc --tick
[ "$(puts qw)" = 0 ] && [ ! -e "$(bgf qw)" ] && ok || bad "W1 a weekly canary requests no builder gate: puts=$(puts qw)"

# ── B1 / B2 ───────────────────────────────────────────────────────────────────
pool qh
oc --builder-gate qh
[ "$RC" = 0 ] && [ "$(bg qh state)" = owed ] && ok || bad "B1 --builder-gate writes an owed request: rc=$RC $OUT $(cat "$(bgf qh)" 2>/dev/null)"
[ "$(puts qh)" = 0 ] && ok || bad "B1 the verb itself queues nothing"
oc --tick
[ "$(puts qh)" = 1 ] && [ "$(bg qh state)" = queued ] && ok || bad "B1 the next tick queues it: puts=$(puts qh) $(cat "$(bgf qh)")"
oc --builder-gate qh
[ "$(puts qh)" = 1 ] && [ "$(bg qh state)" = queued ] && ok || bad "B1 a request in flight is not replaced: $(cat "$(bgf qh)")"
oc --builder-gate 'Bad Name'
[ "$RC" = 64 ] && ok || bad "B2 a bad project name is rc 64: $RC"
oc --builder-gate
[ "$RC" = 64 ] && ok || bad "B2 no project is rc 64: $RC"
# A terminal record is replaced by a new request (the operator asked for a rerun).
CNOW=$((NOW + 3600)) oc --builder-gate qa
[ "$(bg qa state)" = owed ] && [ "$(bg qa key)" = "OG-$(date -u -d "@$((NOW + 3600))" +%Y%m%d%H%M%S)" ] && ok \
  || bad "B1 --builder-gate after a finished run requests a new one with a new key: $(cat "$(bgf qa)")"

# ── V2 ────────────────────────────────────────────────────────────────────────
[ ! -s "$T/vendor.log" ] && ok || bad "V2 0 gh and 0 curl calls: $(cat "$T/vendor.log")"

echo "onboard-builder-gate.bh-10544-test: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
