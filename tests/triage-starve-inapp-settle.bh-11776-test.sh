#!/bin/bash
# hub-load: writes stub pagers (bin/lane-alert.sh, bin/run-build.sh) into a scratch harness and sources bin/lib/triage-state.sh; no hub script runs
# tests/triage-starve-inapp-settle.bh-11776-test.sh — BH-11776: on an in-app
# board, a key the starvation rescue declined for status=review or
# status=in_progress stayed in the model set on every enforce pass, and nothing
# acted (project-1, 2026-12-14: TK-389 634 passes, `17 to the model`, 0
# shards). tsv_settle_pass (bin/lib/triage-starve.sh) now settles it with its
# current input hash (no model call), or offers a client answer on a
# waitingOn=client ticket once as a TURN shard with a warn alert.
#
#   P1-P9  bin/triage-state.py settle-check: the settle / turn / keep table
#   S1-S12 tsv_settle_pass: settle, turn, the candidate filter, the TURN line's
#          shard key, once per hash, one alert, a failed PUT, no python, the
#          switch off, a GitHub board, the lane line
#   E1     acceptance 1 + 3 through the real ts_tick: the key leaves the model
#          set and the enforce line says `0 to the model` and `settled-no-call=1`
#   E2-E3  round-trip: the PUT row read back by `decide` is unchanged, a new
#          hash is the model's again
#   E4     acceptance 2 through the real ts_tick + rt_shards: the key stays
#          llm, one shard, one warn alert
#   K1     the knob fragment
#   V      0 vendor calls
#
# Run from anywhere: tests/triage-starve-inapp-settle.bh-11776-test.sh (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null 2>&1 || { echo "FAIL: jq is required"; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "FAIL: python3 is required"; exit 1; }

PY="$DIR/bin/triage-state.py"
export HARNESS_TEST_SANDBOX=1 LANE_GATE_DISABLE=1
unset TRIAGE_STARVE_PASSES TRIAGE_STARVE_WINDOW_S TRIAGE_STARVE_FASTPATH_MAX TRIAGE_STARVE_FASTPATH_TIMEOUT_S \
      TRIAGE_STARVE_LOCK_WAIT_S TRIAGE_STARVE_INAPP_LAUNCH TRIAGE_STARVE_INAPP_SETTLE TRIAGE_READY_NOW \
      TRIAGE_STATE_TTL_S TRIAGE_STATE_CLIENT_NUDGE_S TRIAGE_STATE_DEFER_TTL_S STUB_PUT_RC

# ── vendor recorders: any call is a failure (V) ─────────────────────────────
mkdir -p "$T/rbin" "$T/calls"
for v in gh claude curl; do
  printf '#!/bin/bash\nprintf "%%s\\n" "%s $*" >> "%s/calls/vendor"\nexit 1\n' "$v" "$T" > "$T/rbin/$v"
done
printf '#!/bin/bash\nexec "$@"\n' > "$T/rbin/setsid"
chmod +x "$T/rbin/"*
export PATH="$T/rbin:$PATH"

# ── the scratch harness ──────────────────────────────────────────────────────
H="$T/h"
mkdir -p "$H/bin/lib/rt" "$H/logs" "$H/state" "$H/locks" "$H/builds"
cat > "$H/bin/run-build.sh" <<STUB
#!/bin/bash
printf '%s\n' "\$*" >> "$T/calls/runbuild-\$1"
STUB
cat > "$H/bin/triage-gate.sh" <<'STUB'
#!/bin/bash
exit 0
STUB
cat > "$H/bin/lane-alert.sh" <<STUB
#!/bin/bash
printf '%s\n' "\$*" >> "$T/calls/alert"
exit 0
STUB
cat > "$H/bin/alert-line.sh" <<STUB
#!/bin/bash
printf '%s\n' "\$*" >> "$T/calls/alert-line"
exit 0
STUB
cat > "$H/bin/triage-shard.sh" <<STUB
#!/bin/bash
printf '%s\n' "\$2" >> "$T/calls/shard-\$1"
STUB
chmod +x "$H/bin/"*.sh
cp "$DIR/bin/triage-state.py" "$DIR/bin/triage-signal.py" "$H/bin/"
# The libs where ts_tick looks for them ($HARNESS/bin/lib).
scratch_install_closure bin/lib/triage-starve.sh "$H" >/dev/null || bad "install bin/lib/triage-starve.sh"
scratch_install_closure bin/lib/triage-shards-lib.sh "$H" >/dev/null || bad "install bin/lib/triage-shards-lib.sh"
export HARNESS="$H"

NOW=1790000000                    # 2026-09-21T13:46:40Z
TRIAGED="2026-09-01T00:00:00Z"    # the stored verdict, before NOW
BEFORE="2026-08-20T10:00:00Z"     # a comment older than the verdict
AFTER="2026-09-10T10:00:00Z"      # a comment newer than the verdict
LATER="2026-09-15T10:00:00Z"
hx() { printf '%s' "$1" | sha256sum | cut -c1-64; }
OLD=$(hx old); NEW=$(hx new)

# ── comment shapes, as the in-app board serves them ──────────────────────────
c_sys()    { jq -nc --arg t "$1" '{id:"c-sys", createdAt:$t, isInternal:true, author:{name:"Deploy Bot"}, body:"Deployed v2 to production"}'; }
c_ours()   { jq -nc --arg t "$1" '{id:"c-ours", createdAt:$t, author:{name:"Harness"}, body:"Triage: waiting on the client."}'; }
c_client() { jq -nc --arg t "$1" '{id:"c-cli", createdAt:$t, author:{name:"Dana Example", userId:"u-fixture-1"}, body:"Here is the answer."}'; }
c_relay()  { jq -nc --arg t "$1" '{id:"c-rel", createdAt:$t, author:{name:"Harness"}, body:"[human] the client says: ship it"}'; }
c_disp()   { jq -nc --arg t "$1" '{id:"c-dsp", createdAt:$t, author:{name:"someone", displayName:"Harness"}, body:"me again"}'; }
c_issys()  { jq -nc --arg t "$1" '{id:"c-iss", createdAt:$t, author:{name:"Board", isSystem:true}, body:"status changed"}'; }
c_atype()  { jq -nc --arg t "$1" '{id:"c-aty", createdAt:$t, authorType:"system", author:{name:"Board"}, body:"moved"}'; }
c_role()   { jq -nc --arg t "$1" '{id:"c-rol", createdAt:$t, author:{name:"Board", role:"system"}, body:"moved"}'; }
c_undated(){ jq -nc '{id:"c-und", author:{name:"Harness"}, body:"no date"}'; }

# raw <file> <comment-json...> — a <key>.raw wrapper (bin/triage-gate.sh --thread)
raw() {
  local f="$1"; shift
  printf '%s\n' "$@" | jq -sc '{kind:"inapp", self_actors:"Harness", self_identities:"agent:build-harness", self_apps:[],
    doc:{id:"t1", title:"Fixture ticket", status:"review", comments:.}}' > "$f"
}
# row [verdict] [waiting_on] [reason] — rows.json with the key t1's stored verdict
row() {
  jq -nc --arg v "${1:-triaged}" --arg w "${2:-none}" --arg r "${3:-read, nothing to do}" --arg h "$OLD" --arg ta "$TRIAGED" \
    '[{ticket_key:"t1", ticket_label:"TK-1", verdict:$v, waiting_on:$w, verdict_hash:$h, input_hash:$h, triaged_at:$ta, reason:$r}]'
}

# ═══ P: settle-check, the decision table (direct python) ════════════════════
PD="$T/p"; mkdir -p "$PD"
# sc <waitingOn> <status> <comment-json...> — the settle-check line for t1
sc() {
  local w="$1" st="$2"; shift 2
  raw "$PD/t1.raw" "$@"
  [ -s "$PD/rows.json" ] || row > "$PD/rows.json"
  printf 't1\tPB-1\t%s\t%s\t%s\t%s\n' "$NEW" "$PD/t1.raw" "$w" "$st" > "$PD/batch"
  PYTHONDONTWRITEBYTECODE=1 python3 "$PY" settle-check --batch "$PD/batch" --rows "$PD/rows.json" --now "$NOW" \
    --ttl 0 --defer-ttl 7200 --nudge 0 2>&1
}
verb() { cut -f1 <<<"$1"; }
why()  { cut -f3 <<<"$1"; }
row > "$PD/rows.json"
# P1 (a): review + client + newest a system deploy note, the client comment before the verdict
O=$(sc client review "$(c_client "$BEFORE")" "$(c_sys "$AFTER")")
[ "$(verb "$O")" = settle ] && ok || bad "(P1) a system deploy note newest, client comment before the verdict: settle [$O]"
J=$(why "$O")
[ "$(jq -r --arg h "$NEW" '(.verdict_hash == $h and .input_hash == $h and .ticket_key == "t1")' <<<"$J")" = true ] \
  && ok || bad "(P1) the PUT row stamps the CURRENT hash as verdict_hash and input_hash [$J]"
[ "$(jq -r 'has("verdict") or has("reason") or has("waiting_on")' <<<"$J")" = false ] && ok || bad "(P1) the PUT row sends no verdict, reason or waiting_on [$J]"
NRA=$(jq -r '.next_recheck_at' <<<"$J"); TA=$(jq -r '.triaged_at' <<<"$J")
[ "$(date -u -d "$NRA" +%s 2>/dev/null || echo 0)" -gt "$NOW" ] && [ "$TA" = "$(date -u -d "@$NOW" +%Y-%m-%dT%H:%M:%SZ)" ] \
  && ok || bad "(P1) triaged_at = now and next_recheck_at > now [$TA $NRA]"
[ "$(jq -r '.last_decision' <<<"$J")" = "skip settled-no-call:status=review" ] && ok || bad "(P1) last_decision names the settle [$J]"
# P2 (e): review + client + the client's comment newest → turn
O=$(sc client review "$(c_ours "$BEFORE")" "$(c_client "$AFTER")")
[ "$O" = "turn	t1	-" ] && ok || bad "(P2) waitingOn=client and the client newest: turn [$O]"
# P3 (f): case does not matter
O=$(sc Client In_Progress "$(c_client "$AFTER")")
[ "$(verb "$O")" = turn ] && ok || bad "(P3) Client + In_Progress, client newest: turn [$O]"
# P4 (g): team turn, client newest → keep (today's behaviour)
O=$(sc team review "$(c_ours "$BEFORE")" "$(c_client "$AFTER")")
[ "$O" = "keep	t1	client comment newest" ] && ok || bad "(P4) waitingOn=team, client newest: keep [$O]"
# P5 (h): a client comment after the verdict hidden under a newer system note → keep, both turns
O=$(sc team review "$(c_client "$AFTER")" "$(c_sys "$LATER")")
[ "$O" = "keep	t1	client comment after verdict" ] && ok || bad "(P5) a client answer under a newer system note is never settled (team) [$O]"
O=$(sc client review "$(c_client "$AFTER")" "$(c_sys "$LATER")")
[ "$(verb "$O")" = keep ] && ok || bad "(P5) a client answer under a newer system note is never settled (client) [$O]"
# P6 (b): in_progress + team + our own comment newest → settle; (d) no comment at all → settle
O=$(sc team in_progress "$(c_client "$BEFORE")" "$(c_ours "$AFTER")")
[ "$(verb "$O")" = settle ] && [ "$(why "$O" | jq -r .last_decision)" = "skip settled-no-call:status=in_progress" ] \
  && ok || bad "(P6) in_progress, our comment newest: settle [$O]"
O=$(sc client review)
[ "$(verb "$O")" = settle ] && ok || bad "(P6) no comments: settle [$O]"
# P6b: every system marker counts as not client side
for f in c_issys c_atype c_role; do
  O=$(sc client review "$(c_client "$BEFORE")" "$($f "$AFTER")")
  [ "$(verb "$O")" = settle ] && ok || bad "(P6b) $f newest is a system note: settle [$O]"
done
# P7 (i): a [human] relay by our actor is the client's words → turn
O=$(sc client review "$(c_ours "$BEFORE")" "$(c_relay "$AFTER")")
[ "$(verb "$O")" = turn ] && ok || bad "(P7) a [human] relay by the Harness actor is client side: turn [$O]"
# P8 (j): displayName "Harness", name not ours → client side
O=$(sc team review "$(c_disp "$AFTER")")
[ "$O" = "keep	t1	client comment newest" ] && ok || bad "(P8) a displayName that copies ours is client side [$O]"
# P9 (q): an undated comment → keep; no row, an unreadable thread → keep
O=$(sc client review "$(c_ours "$BEFORE")" "$(c_undated)")
[ "$O" = "keep	t1	undated comment" ] && ok || bad "(P9) an undated comment: keep [$O]"
echo '[]' > "$PD/rows.json"
O=$(sc team review "$(c_ours "$AFTER")")
[ "$O" = "keep	t1	no row" ] && ok || bad "(P9) no row: keep [$O]"
row > "$PD/rows.json"
printf 't1\tPB-1\t%s\t%s\tteam\treview\n' "$NEW" "$PD/missing.raw" > "$PD/batch"
O=$(python3 "$PY" settle-check --batch "$PD/batch" --rows "$PD/rows.json" --now "$NOW" --ttl 0 2>&1)
[ "$O" = "keep	t1	raw unreadable" ] && ok || bad "(P9) no thread file: keep [$O]"
# P10: the timer — a defer-like verdict gets the defer TTL, a triaged one at TTL 0 the defer TTL as its stamp
row queued team "waiting on a harness change" > "$PD/rows.json"
O=$(sc team review "$(c_ours "$AFTER")")
[ "$(why "$O" | jq -r .next_recheck_at)" = "$(date -u -d "@$((NOW + 7200))" +%Y-%m-%dT%H:%M:%SZ)" ] \
  && ok || bad "(P10) a defer-like verdict: next_recheck_at = now + defer TTL [$O]"
row > "$PD/rows.json"

# ═══ S: tsv_settle_pass ═════════════════════════════════════════════════════
# newp <case> — a fresh in-app project: world, rows, starve ledger, decisions
newp() {
  P="settle-$1-$$"; D="$H/state/triage-state/$P"
  mkdir -p "$D"
  echo '[]' > "$D/prs.json"
}
# world <status> <waitingOn> [id]... — the board snapshot
world() {
  local st="$1" w="$2" rows="" id; shift 2
  [ $# -gt 0 ] || set -- t1
  for id in "$@"; do
    rows="$rows$(jq -nc --arg id "$id" --arg st "$st" --arg w "$w" \
      '{id:$id, key:("TK-" + ($id | ltrimstr("t"))), title:("Ticket \"" + $id + "\"\twith a tab"), status:$st, triageVerdict:"triaged", waitingOn:$w}'),"
  done
  printf '{"b1":[%s],"meta":{}}\n' "${rows%,}" > "$D/world.json"
}
# seed <id> <decision-reason> <starve-outcome> [comment-json...] — one key's
# decisions row (llm <reason> <NEW-hash>), stored row (OLD hash), starve row and thread
seed() {
  local id="$1" r="$2" o="$3"; shift 3
  local lab="TK-${id#t}"
  printf '%s\t%s\tllm\t%s\t%s\t-\t1\t-\t0\n' "$id" "$lab" "$r" "$NEW" >> "$D/decisions.tsv"
  printf '%s\t%s\t%s\t40\t0\t%s\t%s\t1\n' "$id" "$lab" "$((NOW - 86400))" "$((NOW - 3600))" "$o" >> "$D/starve.tsv"
  jq -c --arg k "$id" --arg l "$lab" --arg h "$OLD" --arg ta "$TRIAGED" \
    '. + [{ticket_key:$k, ticket_label:$l, verdict:"triaged", waiting_on:"none", verdict_hash:$h, input_hash:$h, triaged_at:$ta, reason:"read"}]' \
    "$D/rows.json" 2>/dev/null > "$D/rows.json.t" || echo '[]' > "$D/rows.json.t"
  mv "$D/rows.json.t" "$D/rows.json"
  [ $# -gt 0 ] && raw "$D/$id.raw" "$@"
  [ $# -gt 0 ] || raw "$D/$id.raw"
}
fresh() { : > "$D/decisions.tsv"; : > "$D/starve.tsv"; echo '[]' > "$D/rows.json"; }
# spass [nopy] — one tsv_settle_pass in a fresh process, with the triage-state
# libs loaded as ts_tick has them and a fake triage_state_put (calls/put-<P>).
# Prints TSV_SETTLED_KEYS|TSV_SETTLED_N|TSV_TURN_LINES.
spass() {
  ( export TSV_NOW=$NOW; LOG="$H/logs/$P.log"; STAMP=t; TS_MODE=enforce
    . "$DIR/bin/lib/triage-state.sh" || exit 0
    . "$DIR/bin/lib/triage-starve.sh" || exit 0
    triage_state_put() { cat "$1" >> "$T/calls/put-$P"; echo >> "$T/calls/put-$P"; return "${STUB_PUT_RC:-0}"; }
    if [ "${1:-}" = nopy ]; then
      mkdir -p "$T/nopy"; for c in jq awk sed cat mktemp rm mv grep cut wc tr date dirname flock sort head printf stat basename; do
        p=$(command -v "$c") && [ -x "$p" ] && ln -sf "$p" "$T/nopy/$c"; done
      PATH="$T/nopy"
    fi
    tsv_settle_pass "$H" "$P"
    printf '%s|%s|%s' "$TSV_SETTLED_KEYS" "$TSV_SETTLED_N" "$TSV_TURN_LINES"
    exit 0 ) 2>/dev/null
}
puts()   { local n; n=$(jq -s '[.[].rows[]] | length' "$T/calls/put-$P" 2>/dev/null); printf '%s' "${n:-0}"; }
alerts() { local n; n=$(grep -c -- "--id triage-turn-$P " "$T/calls/alert" 2>/dev/null); printf '%s' "${n:-0}"; }
lane()   { grep "TRIAGE-SETTLE" "$H/logs/$P.log" 2>/dev/null | tail -1; }

# S1: review + client + a system deploy note newest → settled, one PUT row with the current hash
newp s1; world review client; fresh; seed t1 changed "declined: status=review" "$(c_client "$BEFORE")" "$(c_sys "$AFTER")"
R=$(spass)
[ "$R" = "t1 |1|" ] && ok || bad "(S1) the key is settled: [$R]"
[ "$(puts)" = 1 ] && [ "$(jq -sr '.[0].rows[0] | .ticket_key + " " + .verdict_hash' "$T/calls/put-$P")" = "t1 $NEW" ] \
  && [ "$(jq -sr '.[0].project' "$T/calls/put-$P")" = "$P" ] && ok || bad "(S1) one PUT row for t1 with the current hash [$(cat "$T/calls/put-$P" 2>/dev/null)]"
[ ! -e "$T/calls/runbuild-$P" ] && [ ! -e "$T/calls/shard-$P" ] && [ "$(alerts)" = 0 ] && ok || bad "(S1) no build, no shard, no alert"
# S2: in_progress + team + our comment newest → settled; upper-case status in the ledger and on the board
newp s2; world In_Progress team; fresh; seed t1 recheck-due "declined: status=In_Progress" "$(c_client "$BEFORE")" "$(c_ours "$AFTER")"
R=$(spass)
[ "$R" = "t1 |1|" ] && ok || bad "(S2) in_progress, team, ours newest, recheck-due: settled [$R]"
newp s2c; world Review team; fresh; seed t1 changed "declined: status=Review" "$(c_ours "$AFTER")"
[ "$(spass)" = "t1 |1|" ] && ok || bad "(S2) Review (upper case): settled"
# S3: review + client + the client newest → not settled, one TURN line, one alert
newp s3; world review client; fresh; seed t1 changed "declined: status=review" "$(c_ours "$BEFORE")" "$(c_client "$AFTER")"
R=$(spass)
case "$R" in "|0|board starve: TURN t1 \"Ticket t1 with a tab\" (client answered, turn not flipped: TK-1 is status=review + waitingOn=client"*) ok ;;
  *) bad "(S3) not settled, one TURN line for t1: [$R]" ;; esac
[ "$(puts)" = 0 ] && ok || bad "(S3) no PUT for a turn key"
[ "$(alerts)" = 1 ] && grep -- "--id triage-turn-$P " "$T/calls/alert" | grep -q "client answered, turn not flipped: 1 ticket(s): TK-1=status=review" \
  && grep -q -- "--severity warn" "$T/calls/alert" && ok || bad "(S3) one warn alert names TK-1 [$(cat "$T/calls/alert" 2>/dev/null)]"
[ "$(cat "$D/t1.turn" 2>/dev/null)" = "$NEW" ] && ok || bad "(S3) the .turn marker holds the hash"
# S5: the TURN line is placed on t1 by the dispatcher's own parser
TL="${R#*|0|}"
K=$( ( . "$DIR/bin/lib/triage-shards-lib.sh"; triage_shard_key board "$P" 0 "$TL" ) 2>/dev/null)
[ "$K" = t1 ] && ok || bad "(S5) triage_shard_key places the TURN line on t1: [$K]"
# S6: the same hash again → no line, no alert; a new hash → one new line
R=$(spass)
[ "$R" = "||" ] || [ "$R" = "|0|" ] && ok || bad "(S6) the same hash: no second TURN line [$R]"
[ "$(alerts)" = 1 ] && ok || bad "(S6) the same hash: no second alert [$(alerts)]"
case "$(lane)" in *"kept 1: TK-1=turn-offered"*) ok ;; *) bad "(S6) the lane line says turn-offered [$(lane)]" ;; esac
NEW2=$(hx new2); sed -i "s/$NEW/$NEW2/" "$D/decisions.tsv"
R=$(spass)
case "$R" in *"board starve: TURN t1 "*) ok ;; *) bad "(S6) a changed hash: one new TURN line [$R]" ;; esac
[ "$(alerts)" = 2 ] && [ "$(cat "$D/t1.turn")" = "$NEW2" ] && ok || bad "(S6) a changed hash: one new alert, the marker moves"
# S7: two turn keys in one pass → one alert that names both
newp s7; world review client t1 t2; fresh
seed t1 changed "declined: status=review" "$(c_client "$AFTER")"
seed t2 changed "declined: status=review" "$(c_client "$AFTER")"
R=$(spass)
[ "$(grep -c '^board starve: TURN' <<<"${R#*|0|}")" = 2 ] && ok || bad "(S7) two TURN lines [$R]"
[ "$(alerts)" = 1 ] && grep -- "--id triage-turn-$P " "$T/calls/alert" | grep -q "2 ticket(s): TK-1=status=review TK-2=status=review" \
  && ok || bad "(S7) exactly one alert names both [$(grep -- "triage-turn-$P" "$T/calls/alert")]"
# S4: the candidate filter — none of these is touched
newp s4; fresh
world todo team t1; seed t1 changed "declined: status=review" "$(c_ours "$AFTER")"                       # (k) the board moved on
R=$(spass); [ "$R" = "||" ] || [ "$R" = "|0|" ] && [ "$(puts)" = 0 ] && ok || bad "(S4k) status now todo: not a candidate [$R]"
newp s4l; world done team; fresh; seed t1 changed "declined: status=done" "$(c_ours "$AFTER")"         # (l)
R=$(spass); [ "$(puts)" = 0 ] && [ -z "$(lane)" ] && ok || bad "(S4l) declined: status=done: not a candidate [$R]"
newp s4m; world review client; fresh; seed t1 changed "declined: waitingOn=client" "$(c_ours "$AFTER")" # (m)
R=$(spass); [ "$(puts)" = 0 ] && [ -z "$(lane)" ] && ok || bad "(S4m) declined: waitingOn=client: not a candidate [$R]"
newp s4n; world review team; fresh; seed t1 new "declined: status=review" "$(c_ours "$AFTER")"          # (n)
R=$(spass); [ "$(puts)" = 0 ] && [ -z "$(lane)" ] && ok || bad "(S4n) llm new: not a candidate [$R]"
newp s4o; world review team; fresh; seed t1 changed "declined: status=review" "$(c_ours "$AFTER")"      # (o)
sed -i "s/\t$NEW\t/\t-\t/" "$D/decisions.tsv"
R=$(spass); [ "$(puts)" = 0 ] && [ -z "$(lane)" ] && ok || bad "(S4o) no hash: not a candidate [$R]"
newp s4p; world review team; fresh; seed t1 changed "declined: status=review" "$(c_ours "$AFTER")"      # (p)
rm -f "$D/t1.raw"
R=$(spass); [ "$(puts)" = 0 ] && [ -z "$(lane)" ] && ok || bad "(S4p) no cached thread: not a candidate [$R]"
newp s4s; world review team; fresh; seed t1 changed "launched" "$(c_ours "$AFTER")"
R=$(spass); [ "$(puts)" = 0 ] && [ -z "$(lane)" ] && ok || bad "(S4) a key the rescue launched: not a candidate [$R]"
# S8: the PUT fails → nothing settled, the log says so
newp s8; world review team; fresh; seed t1 changed "declined: status=review" "$(c_ours "$AFTER")"
R=$(STUB_PUT_RC=1 spass)
[ "$R" = "|0|" ] && ok || bad "(S8) a failed PUT settles nothing [$R]"
grep -q "TRIAGE-SETTLE: put failed for 1 key(s): TK-1 — nothing settled" "$H/logs/$P.log" && ok || bad "(S8) the failed PUT is logged"
case "$(lane)" in *"TRIAGE-SETTLE settled 0; turn 0; kept 0 (BH-11776: no model call)") ok ;; *) bad "(S8) the lane line counts 0 settled [$(lane)]" ;; esac
# S9: no python3 → nothing done
newp s9; world review team; fresh; seed t1 changed "declined: status=review" "$(c_ours "$AFTER")"
R=$(spass nopy)
[ "$R" = "||" ] || [ "$R" = "|0|" ] && [ "$(puts)" = 0 ] && [ -z "$(lane)" ] && ok || bad "(S9) python3 missing: nothing done [$R]"
# S10: the switch off
newp s10; world review team; fresh; seed t1 changed "declined: status=review" "$(c_ours "$AFTER")"
R=$(TRIAGE_STARVE_INAPP_SETTLE=0 spass)
[ "$(puts)" = 0 ] && [ -z "$(lane)" ] && ok || bad "(S10) TRIAGE_STARVE_INAPP_SETTLE=0: nothing done [$R]"
# S11: a GitHub board
newp s11; fresh; seed t1 changed "declined: status=review" "$(c_ours "$AFTER")"
echo '{"issues":[{"number":1,"state":"OPEN"}],"meta":{}}' > "$D/world.json"
R=$(spass)
[ "$(puts)" = 0 ] && [ -z "$(lane)" ] && ok || bad "(S11) a GitHub board: nothing done [$R]"
# S12: the lane line — settled, turn and kept counts in one pass
newp s12; world review client t1 t2 t3; fresh
seed t1 changed "declined: status=review" "$(c_ours "$AFTER")"
seed t2 changed "declined: status=review" "$(c_client "$AFTER")"
seed t3 changed "declined: status=review" "$(c_client "$AFTER")" "$(c_sys "$LATER")"
R=$(spass)
case "$(lane)" in *"TRIAGE-SETTLE settled 1: TK-1; turn 1: TK-2; kept 1: TK-3=client_comment_after_verdict (BH-11776: no model call)") ok ;;
  *) bad "(S12) the lane line: [$(lane)]" ;; esac

# ═══ E: the real ts_tick ════════════════════════════════════════════════════
# The scratch tree's bin/lib/triage-state.sh is the real lib with ts_precheck
# stubbed to the state it leaves (enforce, rows readable, the model set read
# from decisions.tsv, TS_SUMMARY built the way ts_precheck builds it).
cat > "$H/bin/lib/triage-state.sh" <<EOF
. "$DIR/bin/lib/triage-state.sh"
ts_precheck() {
  local f="\$HARNESS/state/triage-state/\$PROJECT/decisions.tsv" n s
  TS_MODE=enforce; TS_READY=1; TS_ROWS_OK=1; TS_ENQ=""
  TS_LLM=\$(awk -F'\t' '\$3=="llm"{printf " %s", \$2}' "\$f"); TS_LLM_KEYS=\$(awk -F'\t' '\$3=="llm"{printf " %s", \$1}' "\$f")
  TS_SKIPSET=" \$(awk -F'\t' '\$3!="llm"{printf "%s ", \$1}' "\$f")"
  n=\$(awk -F'\t' '\$3=="llm"' "\$f" | grep -c .); s=\$(awk -F'\t' '\$3=="skip"' "\$f" | grep -c .)
  _TS_SUM_OPEN=\$(grep -c . "\$f"); _TS_SUM_SKIP=\$s; _TS_SUM_REST=""; _TS_SUM_BR="reads=0 cap=0 budget=0"
  _ts_summary_set "\$_TS_SUM_OPEN" "\$n" "\$s" 0 "" "\$_TS_SUM_BR"
}
ts_pr_precheck() { :; }; ts_rows_unreadable_tick() { return 1; }; ts_enqueue() { TS_LAUNCHED=""; }
ts_waste_account() { :; }; ts_waste_bracket() { :; }; ts_shard_hash() { :; }
triage_state_put() { cat "\$1" >> "$T/calls/put-\$PROJECT"; echo >> "$T/calls/put-\$PROJECT"; return 0; }
EOF
# tick — the real ts_tick on a full daily sweep (never a \$0 end): the enforce line
tick() {
  ( set +u
    export TSV_NOW=$NOW
    PROJECT=$P; STAMP=t; LOG="$H/logs/$P.log"; ALERTS="$H/logs/ALERTS.log"
    GATE_REASON=daily-sweep; SCOPE_N=full; TICK_SCOPE=""; BOARD_SEC=""; QLINES=""; QDIRS=""; RDIRS=""; PROMPT_TEXT="SOP"
    LANE_TICK() { :; }; rt_gate_consume() { :; }
    . "$H/bin/lib/triage-state.sh"
    ts_tick; printf 'SCOPE<%s>\n' "$TICK_SCOPE"; printf 'PROMPT<%s>\n' "$PROMPT_TEXT" ) 2>/dev/null
}
# shards <scope> — one scoped tick through the real rt_shards (stub shard runner)
shards() {
  ( set +u
    export TSV_NOW=$NOW
    PROJECT=$P; STAMP=t; LOG="$H/logs/$P.log"; ALERTS="$H/logs/ALERTS.log"
    GATE_DECISION="RUN board-changed"; GATE_REASON=board-changed; SCOPE_N=1
    TICK_SCOPE="$1"; BOARD_SEC=""; QLINES=""; QDIRS=""; RDIRS=""; JOB_ID=""; PROMPT_TEXT="SOP"
    TRIAGE_MODEL=m; SHARD_SOP="SOP"; EFFECTIVE_GROK_EFFORT=""
    LANE_TICK() { :; }; rt_gate_consume() { :; }
    . "$DIR/bin/lib/triage-shards-lib.sh"
    triage_shards_on() { echo 1; }; triage_shard_gh() { echo 0; }; triage_shard_fp_ttl() { echo 0; }
    triage_shards_max() { echo 5; }; triage_caps_on() { echo 0; }
    triage_shard_rearm() { :; }; triage_throttle_record() { :; }
    lock_spawn_unheld() { "$@"; }
    . "$DIR/bin/lib/rt/shards.sh"
    rt_shards ) >/dev/null 2>&1
}
dcol() { awk -F'\t' -v k="$1" -v c="$2" '$1==k {print $c}' "$D/decisions.tsv"; }
enfline() { grep "triage-state enforce:" "$H/logs/$P.log" 2>/dev/null | tail -1; }

# E1: acceptance 1 + 3 — a review ticket whose hash moved on a system deploy note
newp e1; world review client; fresh; seed t1 changed "declined: status=review" "$(c_client "$BEFORE")" "$(c_sys "$AFTER")"
E1=$(tick)
E1PUT="$T/calls/put-$P"
[ "$(dcol t1 3)|$(dcol t1 4)" = "skip|settled-no-call" ] && ok || bad "(E1) after one pass t1 is not llm in decisions.tsv: [$(dcol t1 3)|$(dcol t1 4)]"
case "$(enfline)" in *"triage-state enforce: 1 open, 0 to the model, 0 unchanged, settled-no-call=1 [reads=0 cap=0 budget=0]"*) ok ;;
  *) bad "(E1) the enforce line counts 0 to the model and settled-no-call=1: [$(enfline)]" ;; esac
grep -q "TRIAGE-SETTLE settled 1: TK-1" "$H/logs/$P.log" && ok || bad "(E1) the TRIAGE-SETTLE line"
case "$E1" in *"Re-triage ONLY: (none)."*) ok ;; *) bad "(E1) the single session is told to re-triage nothing: [$E1]" ;; esac
case "$E1" in *"must NOT be re-triaged this tick"*"TK-1"*) ok ;; *) bad "(E1) TK-1 is on the do-not-touch list" ;; esac
[ ! -s "$T/calls/vendor" ] && ok || bad "(E1) no model call: [$(cat "$T/calls/vendor" 2>/dev/null)]"
# E1 control: the switch off — the key stays in the model set, the line has no settled-no-call
newp e1c; world review client; fresh; seed t1 changed "declined: status=review" "$(c_client "$BEFORE")" "$(c_sys "$AFTER")"
(export TRIAGE_STARVE_INAPP_SETTLE=0; tick >/dev/null)
[ "$(dcol t1 3)" = llm ] && ok || bad "(E1 control) the switch off: t1 stays llm"
case "$(enfline)" in *"1 open, 1 to the model: TK-1, 0 unchanged [reads=0 cap=0 budget=0]") ok ;;
  *) bad "(E1 control) the summary text is unchanged with 0 settled: [$(enfline)]" ;; esac

# E2: round-trip — the PUT row merged into the stored row is `skip unchanged` at the same hash
rt_decide() { # rt_decide <verdict> <reason> <hash> — decide over the merged row
  local v="$1" r="$2" hh="$3" put
  put=$(jq -sc '.[0].rows[0]' "$E1PUT")
  jq -nc --argjson p "$put" --arg v "$v" --arg r "$r" --arg h "$OLD" --arg ta "$TRIAGED" \
    '[{ticket_key:"t1", ticket_label:"TK-1", verdict:$v, waiting_on:"none", verdict_hash:$h, input_hash:$h, triaged_at:$ta, reason:$r} + $p]' > "$T/e2rows.json"
  printf 't1\tPB-1\t%s\t-\t1\t-\t-\t-\n' "$hh" > "$T/e2hashes.tsv"
  PYTHONDONTWRITEBYTECODE=1 python3 "$PY" decide --hashes "$T/e2hashes.tsv" --rows "$T/e2rows.json" --now "$((NOW + 60))" \
    --ttl 0 --defer-ttl 7200 --nudge 1209600 2>/dev/null | cut -f3,4
}
for v in triaged waiting_client needs_clarification hold; do
  O=$(rt_decide "$v" "read" "$NEW")
  [ "$O" = "skip	unchanged:$v" ] && ok || bad "(E2) a settled $v row at the same hash is skip unchanged: [$O]"
done
O=$(rt_decide queued "waiting on a harness change" "$NEW")
[ "$O" = "skip	unchanged:queued" ] && ok || bad "(E2) a settled defer-like row is not due at once: [$O]"
O=$(rt_decide triaged "handed-no-decision $OLD; was: read" "$NEW")
[ "$(cut -f1 <<<"$O")" = skip ] && ok || bad "(E2) a hand-off reason: not the model's: [$O]"
O=$(rt_decide buildable "launch" "$NEW")
[ "$(cut -f1 <<<"$O")" != llm ] && ok || bad "(E2) a buildable row is not llm: [$O]"
# E3: a new hash (a status change, a new comment) is the model's again
O=$(rt_decide triaged "read" "$(hx moved)")
[ "$O" = "llm	changed" ] && ok || bad "(E3) a changed hash goes back to the model: [$O]"

# E4: acceptance 2 — review + waitingOn=client + the client newest, through ts_tick and rt_shards
newp e4; world review client t1 t9; fresh; seed t1 changed "declined: status=review" "$(c_ours "$BEFORE")" "$(c_client "$AFTER")"
printf 't9\tPB-9\tskip\tunchanged:triaged\t%s\t-\t1\t-\t0\n' "$OLD" >> "$D/decisions.tsv"
shards 'board changed: CHANGED t9 "an unchanged ticket"'
[ "$(dcol t1 3)" = llm ] && ok || bad "(E4) the turn key stays llm: [$(dcol t1 3)]"
[ "$(cat "$T/calls/shard-$P" 2>/dev/null)" = t1 ] && ok || bad "(E4) exactly one shard, for t1: [$(cat "$T/calls/shard-$P" 2>/dev/null)]"
[ "$(alerts)" = 1 ] && ok || bad "(E4) one warn alert [$(alerts)]"
[ "$(puts)" = 0 ] && ok || bad "(E4) the turn key is not settled"
# E4 control: the switch off — no shard for t1 (the scope never named it)
newp e4c; world review client t1 t9; fresh; seed t1 changed "declined: status=review" "$(c_ours "$BEFORE")" "$(c_client "$AFTER")"
printf 't9\tPB-9\tskip\tunchanged:triaged\t%s\t-\t1\t-\t0\n' "$OLD" >> "$D/decisions.tsv"
(export TRIAGE_STARVE_INAPP_SETTLE=0; shards 'board changed: CHANGED t9 "an unchanged ticket"')
[ ! -s "$T/calls/shard-$P" ] && [ "$(alerts)" = 0 ] && ok || bad "(E4 control) the switch off: no shard, no alert [$(cat "$T/calls/shard-$P" 2>/dev/null)]"

# ═══ K1: the knob fragment ══════════════════════════════════════════════════
jq -e '.env == "TRIAGE_STARVE_INAPP_SETTLE" and .default == 1 and .min == 0 and .max == 1' \
  "$DIR/catalog/lanes.d/_lib.triage-starve.knobs.d/TRIAGE_STARVE_INAPP_SETTLE.json" >/dev/null 2>&1 \
  && ok || bad "(K1) the knob has a row in catalog/lanes.d/_lib.triage-starve.knobs.d/TRIAGE_STARVE_INAPP_SETTLE.json"

# ═══ V ══════════════════════════════════════════════════════════════════════
[ ! -s "$T/calls/vendor" ] && ok || bad "(V) 0 vendor calls: [$(cat "$T/calls/vendor")]"

echo "triage-starve-inapp-settle.bh-11776: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
