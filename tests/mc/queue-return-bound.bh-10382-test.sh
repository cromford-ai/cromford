#!/bin/bash
# tests/mc/queue-return-bound.bh-10382-test.sh — BH-10382: the bound on a PR
# that keeps leaving the merge queue. bin/merge-conductor.d/bh-10201-queue-return.sh
# counts each leave with an owed cause, per head and per rolling window, in the
# queue_return ledger row. Past the bound the row goes `gave-up` and ONE
# critical alert names every recorded reason. The fragment still queues nothing.
#   W1-W7   mc_qr_owe_detail and mc_qr_owe: the count in the row
#   Z1-Z5   D21: the row detail stays inside the ledger's 4000 characters
#   B1-B12  mc_qr_owe: the bound, the ONE critical alert, the negatives
#   D1-D11  mc_qr_bound, PURE, as a table
#   K1      the three knob files: they parse, default = the fragment fallback
#   T1      the REAL bin/merge-conductor.sh tick, fake ledger: 4 leaves of one
#           head -> 1 critical QUEUE_RETURN_GAVE_UP alert
#
# MUTATIONS this suite must catch (each makes at least one case red):
#   M1 drop the mc_qr_bound call from mc_qr_owe             -> B1, B4, T1
#   M2 alert before the gave-up row is written              -> B1 (order), B8
#   M3 count ladder (checks/batch-red/timeout) leaves       -> W2, B7
#   M4 no window prune                                      -> W5, B6
#   M5 alert again for a head already told                  -> B3
#   M6 no heads prune / no fit before the put               -> Z1, Z2, Z4
# No clock, no network: mc_now is a stub (unit part); each case seeds its own
# ledger dir and key. The tick part has its own scratch tree and PR number.
# Run from anywhere: tests/mc/queue-return-bound.bh-10382-test.sh  (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/../lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/../.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: expected '$3', got '$2'"; fi; }
command -v jq >/dev/null || { echo "FAIL: jq missing"; exit 1; }
unset MC_QUEUE_RETURN MC_QUEUE_RETURN_ALERT_MIN MC_QUEUE_RETURN_MAX MC_QUEUE_RETURN_DAY_MAX MC_QUEUE_RETURN_WINDOW_H MC_MERGIFY_LABEL

FRAG="$DIR/bin/merge-conductor.d/bh-10201-queue-return.sh"
[ -r "$FRAG" ] || { echo "FAIL: $FRAG is missing"; exit 1; }
# shellcheck source=/dev/null
. "$FRAG" || { echo "FAIL: the fragment did not source"; exit 1; }

# ============================================================================
# Stubs. The ledger is one file per key. NOW is the clock.
# ============================================================================
SLUG=example-org/demo-os
P_ON='{"event":"labeled","label":{"name":"merge-queue"},"actor":{"login":"operator","type":"User"},"created_at":"2026-11-25T21:28:00Z"}'
B_OFF='{"event":"unlabeled","label":{"name":"merge-queue"},"actor":{"login":"cromford[bot]","type":"Bot"},"created_at":"2026-11-25T23:12:52Z"}'
P_OFF='{"event":"unlabeled","label":{"name":"merge-queue"},"actor":{"login":"operator","type":"User"},"created_at":"2026-11-25T23:12:00Z"}'
LED="$T/ledger"; LOG="$T/mc.log"; PUT_RC=0; NOW=1764100000; EVENTS="[$P_ON,$B_OFF]"
: > "$T/requeues.txt"
fresh() { # fresh <num>
  K="$SLUG#$1"; rm -rf "$T/ledger"; mkdir -p "$LED"; : > "$LOG"; : > "$T/alerts.txt"; : > "$T/order.txt"
  PUT_RC=0; NOW=1764100000; EVENTS="[$P_ON,$B_OFF]"
}
lf() { printf '%s/%s' "$LED" "$(printf '%s' "$1" | tr '/#' '__')"; }
mc_log() { printf '%s\n' "$*" >> "$LOG"; }
mc_now() { printf '%s' "$NOW"; }
mc_rest_var() { printf -v "$1" '%s' "$EVENTS"; return 0; }
gh_rest_issue_events() { :; }
job_ledger_put() { # <kind> <key> <status> <detail>
  [ "$PUT_RC" = 0 ] || return "$PUT_RC"
  echo "put $3" >> "$T/order.txt"
  jq -nc --arg s "$3" --arg d "$4" '{status: $s, detail: $d}' > "$(lf "$2")"
}
job_ledger_row() { [ -r "$(lf "$2")" ] || return 2; cat "$(lf "$2")"; }
mc_alert() { echo "alert" >> "$T/order.txt"; printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >> "$T/alerts.txt"; }
mc_issue_comment() { :; }
mc_requeue_mergify() { echo "requeue $*" >> "$T/requeues.txt"; }
mc_enqueue_mergify() { echo "enqueue $*" >> "$T/requeues.txt"; }
st() { jq -r .status "$(lf "$K")" 2>/dev/null; }
det() { jq -r ".detail | fromjson | $1" "$(lf "$K")" 2>/dev/null; }
alerts() { grep -c . "$T/alerts.txt" || true; }
H1=aaaaaaaa11112222333344445555666677778888
H2=bbbbbbbb11112222333344445555666677778888
hn() { printf '%02x%s' "$1" 111111112222333344445555666677778888aa; }   # head <n>, 40 hex
# leave <head> <cause> [step-s] — one mc_qr_owe at NOW, then NOW += step.
leave() { mc_qr_owe "$SLUG" "$K" "$1" "$2"; NOW=$((NOW + ${3:-60})); }

# ============================================================================
# W — the count in the row
# ============================================================================
fresh 201; leave "$H1" conflict
eq "W1 first owed leave: status owed" "$(st)" owed
eq "W1 heads[H1].n = 1" "$(det ".heads[\"$H1\"].n")" 1
eq "W1 heads[H1].reasons" "$(det ".heads[\"$H1\"].reasons | join(\",\")")" "conflict@1764100000"
eq "W1 leaves has 1 entry with the 12-char head" "$(det '.leaves | map(.h + " " + .cause + " " + (.at|tostring)) | join(",")')" "aaaaaaaa1111 conflict 1764100000"
eq "W1 the 10201 fields are kept" "$(det '[.left_head, .cause, (.left_at|tostring), .queued_by, (.told|length|tostring)] | join(" ")')" "$H1 conflict 1764100000 person:operator 0"

fresh 202; leave "$H1" conflict; leave "$H1" checks
eq "W2 cause checks: status ladder" "$(st)" ladder
eq "W2 a ladder leave is not counted" "$(det "[(.heads[\"$H1\"].n|tostring), (.leaves|length|tostring)] | join(\" \")")" "1 1"

fresh 203; leave "$H1" conflict; EVENTS="[$P_ON,$P_OFF]"; leave "$H1" conflict
eq "W3 a person removed the label: released" "$(st)" released
eq "W3 a person's removal is not counted" "$(det "[(.heads[\"$H1\"].n|tostring), (.leaves|length|tostring)] | join(\" \")")" "1 1"

fresh 204; leave "$H1" conflict; leave "$H1" head-moved; leave "$H2" unknown
eq "W4 two heads counted apart" "$(det "[(.heads[\"$H1\"].n|tostring), (.heads[\"$H2\"].n|tostring), (.leaves|length|tostring)] | join(\" \")")" "2 1 3"
eq "W4 the reasons of H1 in order" "$(det ".heads[\"$H1\"].reasons | join(\",\")")" "conflict@1764100000,head-moved@1764100060"

fresh 205
PREV=$(jq -nc --argjson now "$NOW" --arg h "$H1" '{status: "owed", detail: ({left_head: $h, cause: "conflict", left_at: 0, queued_by: "conductor", told: [],
  leaves: [{h: "old", cause: "conflict", at: ($now - 86401)}, {h: "edge", cause: "conflict", at: ($now - 86400)}]} | tojson)}')
printf '%s' "$PREV" > "$(lf "$K")"
leave "$H2" conflict
eq "W5 window prune: now-86401 dropped, now-86400 kept" "$(det '.leaves | map(.h) | join(",")')" "edge,bbbbbbbb1111"

fresh 206; leave "$H1" conflict
D=$(jq -r .detail "$(lf "$K")")
_mc_qr_tell "$SLUG" "$K" "$H1" lead-alert "$D" "left the merge queue and is held"
leave "$H1" conflict
eq "W6 the told head survives the next leave" "$(det '.told | join(",")')" "$H1"
eq "W6 the count survives _mc_qr_tell" "$(det ".heads[\"$H1\"].n")" 2

fresh 207; printf '{"status":"owed","detail":"not json {"}' > "$(lf "$K")"
mc_qr_owe "$SLUG" "$K" "$H1" conflict; RC=$?
eq "W7 a detail that is not JSON: rc 0" "$RC" 0
eq "W7 the count restarts at 1" "$(st) $(det ".heads[\"$H1\"].n")" "owed 1"
eq "W7 mc_qr_owe_detail on garbage stdin prints a valid row" \
  "$(printf 'garbage' | mc_qr_owe_detail "$H1" conflict conductor 100 1 86400 4 10 | jq -r '[.heads[]|.n][0]')" 1

# ============================================================================
# Z — D21: the stored detail fits the ledger (the worker cuts at 4000 chars)
# ============================================================================
dlen() { jq -r '.detail | length' "$(lf "$K")" 2>/dev/null; }
djson() { jq -r '.detail | fromjson | type' "$(lf "$K")" 2>/dev/null; }
fresh 251
for i in $(seq 1 25); do for _j in 1 2 3 4; do leave "$(hn "$i")" conflict; done; done
eq "Z1 25 heads x 4 leaves at the defaults: the stored detail is JSON" "$(djson)" object
L=$(dlen); [ "${L:-99999}" -le 4000 ] && ok || bad "Z1 the stored detail has $L characters, over 4000"
eq "Z1 the gave-up heads survive" "$(det '.gave_up | length')" 25
eq "Z1 the last head still counts 4" "$(det ".heads[\"$(hn 25)\"].n")" 4

fresh 252; export MC_QUEUE_RETURN_DAY_MAX=80
for i in $(seq 1 81); do leave "$(hn "$i")" conflict; done
unset MC_QUEUE_RETURN_DAY_MAX
eq "Z2 DAY_MAX 80, 81 leaves: the stored detail is JSON" "$(djson)" object
L=$(dlen); [ "${L:-99999}" -le 4000 ] && ok || bad "Z2 the stored detail has $L characters, over 4000"
eq "Z2 the window rule still fires once" "$(grep -c QUEUE_RETURN_GAVE_UP "$T/alerts.txt" || true)" 1
eq "Z2 the row is gave-up" "$(st)" gave-up

fresh 253; leave "$H1" conflict 90000; leave "$H2" conflict
eq "Z3 a head with no leave in the window is pruned" "$(det '.heads | keys | join(",")')" "$H2"

eq "Z4 fit: a small detail is unchanged" "$(printf '{"a":1}' | mc_qr_fit_detail 4000)" '{"a":1}'
printf 'garbage' | mc_qr_fit_detail 4000 >/dev/null; eq "Z4 fit: not JSON is rc 1" "$?" 1
printf '{"told":["%s","%s"]}' "$H1" "$H2" | mc_qr_fit_detail 20 >/dev/null; eq "Z4 fit: cannot fit is rc 1" "$?" 1

fresh 255
BIG=$(jq -nc --arg h "$H1" '{status: "owed", detail: ({left_head: $h, cause: "conflict", left_at: 0, queued_by: "conductor",
  told: [range(0; 100) | tostring | . + "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"]} | tojson)}')
printf '%s' "$BIG" > "$(lf "$K")"
leave "$H1" conflict
eq "Z5 a detail that cannot fit: the stored row is kept as it was" "$(det '.told | length') $(det '.heads | length')" "100 0"
grep -q "does not fit in 4000 characters" "$LOG" && ok || bad "Z5 no NOT recorded log line"

# ============================================================================
# B — the bound and the ONE critical alert
# ============================================================================
fresh 211; leave "$H1" conflict; leave "$H1" head-moved; leave "$H1" unknown
eq "B2 3 leaves of one head: 0 alerts, still owed" "$(alerts) $(st)" "0 owed"
: > "$T/order.txt"; leave "$H1" conflict
eq "B1 the 4th leave of H1: status gave-up" "$(st)" gave-up
eq "B1 exactly 1 alert" "$(alerts)" 1
eq "B1 the alert kind and the critical flag" "$(cut -f1,2,4 "$T/alerts.txt")" "$K"$'\t'"QUEUE_RETURN_GAVE_UP"$'\t'"1"
TXT=$(cut -f3 "$T/alerts.txt")
for r in conflict@1764100000 head-moved@1764100060 unknown@1764100120 conflict@1764100180; do
  grep -qF "$r" <<<"$TXT" && ok || bad "B1 the alert must name reason $r: $TXT"
done
grep -qF "https://github.com/$SLUG/pull/211" <<<"$TXT" && ok || bad "B1 the alert names the PR url: $TXT"
grep -qF "4 times on head $H1, limit 3" <<<"$TXT" && ok || bad "B1 the alert names the rule and its numbers: $TXT"
eq "B1 the gave-up row is written before the alert" "$(paste -sd' ' "$T/order.txt")" "put gave-up alert"
eq "B1 the head is marked told" "$(det '.gave_up | join(",")')" "$H1"
eq "B1 one GAVE_UP log line" "$(grep -c "^QUEUE_RETURN_GAVE_UP $K ${H1:0:8} gave-up-head" "$LOG")" 1
leave "$H1" conflict; leave "$H1" conflict
eq "B3 5th and 6th leave of H1: no more alerts, still gave-up" "$(alerts) $(st)" "1 gave-up"

fresh 212; for i in 1 2 3 4 5 6 7 8 9; do leave "$(hn "$i")" conflict 600; done
eq "B5 9 leaves on 9 heads in 24 h: 0 alerts" "$(alerts) $(st)" "0 owed"
leave "$(hn 10)" conflict 600
eq "B4 the 10th leave in 24 h: 1 alert, gave-up" "$(alerts) $(st)" "1 gave-up"
TXT=$(cut -f3 "$T/alerts.txt")
grep -qF "10 times in 24 h, limit 9" <<<"$TXT" && ok || bad "B4 the alert names the day rule: $TXT"
eq "B4 the alert lists 10 leaves" "$(grep -o 'conflict@' <<<"$TXT" | wc -l | tr -d ' ')" 10
eq "B4 one GAVE_UP log line for the day rule" "$(grep -c "QUEUE_RETURN_GAVE_UP $K .* gave-up-day" "$LOG")" 1
leave "$(hn 11)" conflict 600
eq "B6 the 11th leave inside the window: no more alerts" "$(alerts) $(st)" "1 gave-up"
NOW=$((NOW + 2 * 86400))
for i in 21 22 23 24 25 26 27 28 29; do leave "$(hn "$i")" conflict 600; done
eq "B6 after the window, 9 new leaves: no new alert, owed again" "$(alerts) $(st)" "1 owed"
leave "$(hn 30)" conflict 600
eq "B6 after the window, a new 10-in-24 h run: 1 more alert" "$(alerts)" 2

fresh 213; for i in $(seq 1 20); do leave "$H1" batch-red; done
eq "B7 20 batch-red leaves on one head: 0 alerts, ladder" "$(alerts) $(st)" "0 ladder"

fresh 214; leave "$H1" conflict; leave "$H1" conflict; leave "$H1" conflict; PUT_RC=1; leave "$H1" conflict
eq "B8 the put fails on the 4th leave: 0 alerts" "$(alerts)" 0
eq "B8 the log says NOT recorded" "$(grep -c "QUEUE_RETURN_GAVE_UP $K NOT recorded" "$LOG")" 1

fresh 215
job_ledger_row() { return 2; }
leave "$H1" conflict; leave "$H1" conflict; leave "$H1" conflict; leave "$H1" conflict
eq "B9 an unreadable row: count 1, 0 alerts" "$(det ".heads[\"$H1\"].n") $(alerts)" "1 0"
job_ledger_row() { [ -r "$(lf "$2")" ] || return 2; cat "$(lf "$2")"; }

fresh 216; export MC_QUEUE_RETURN=0
for i in 1 2 3 4 5; do leave "$H1" conflict; done
unset MC_QUEUE_RETURN
[ ! -e "$(lf "$K")" ] && ok || bad "B9b MC_QUEUE_RETURN=0 must write no row"
eq "B9b MC_QUEUE_RETURN=0: 0 alerts" "$(alerts)" 0

fresh 217
jq -nc --arg d "$(jq -nc --arg h "$H1" '{left_head: $h, told: []}')" '{status: "owed", detail: $d}' > "$(lf "$K")"
leave "$H1" conflict
eq "B10 an old-format row: the next leave counts 1, 0 alerts" "$(det ".heads[\"$H1\"].n") $(alerts) $(st)" "1 0 owed"

fresh 218; export MC_QUEUE_RETURN_MAX=0
for i in 1 2 3 4 5; do leave "$H1" conflict; done
eq "B11 MC_QUEUE_RETURN_MAX=0: 5 leaves on one head, 0 alerts" "$(alerts) $(st)" "0 owed"
unset MC_QUEUE_RETURN_MAX
fresh 219; export MC_QUEUE_RETURN_DAY_MAX=0
for i in $(seq 1 10); do leave "$(hn "$i")" conflict; done
eq "B11 MC_QUEUE_RETURN_DAY_MAX=0: 10 heads, 0 alerts" "$(alerts) $(st)" "0 owed"
unset MC_QUEUE_RETURN_DAY_MAX

# Head and day rule both over on one leave: ONE alert, the head rule.
fresh 220; export MC_QUEUE_RETURN_DAY_MAX=3
leave "$(hn 1)" conflict; leave "$H1" conflict; leave "$H1" conflict
eq "B11b 3 leaves, day max 3: 0 alerts" "$(alerts)" 0
leave "$H1" conflict
eq "B11b the day rule over at the 4th leave: 1 alert, day rule" "$(alerts) $(grep -c gave-up-day "$LOG")" "1 1"
leave "$H1" conflict
eq "B11b head and day both over on the 5th leave: 1 more alert, the head rule" "$(alerts) $(grep -c gave-up-head "$LOG")" "2 1"
unset MC_QUEUE_RETURN_DAY_MAX

eq "B12 the suite made 0 requeue or enqueue calls" "$(grep -c . "$T/requeues.txt" || true)" 0

# ============================================================================
# D — mc_qr_bound <head-n> <window-n> <max> <day-max> <head-told> <window-told>
# ============================================================================
b() { mc_qr_bound "$@"; }
eq "D1 3 / 3: near miss"               "$(b 3 3 3 9 0 0)" ok
eq "D2 4 / 3: gave-up-head"            "$(b 4 4 3 9 0 0)" gave-up-head
eq "D3 4 / 3 told: ok"                 "$(b 4 4 3 9 1 0)" ok
eq "D4 100 / 3 told: ok"               "$(b 100 5 3 9 1 0)" ok
eq "D5 max 0, head-n 100: off"         "$(b 100 5 0 9 0 0)" ok
eq "D6 window 9 / 9: ok"               "$(b 1 9 3 9 0 0)" ok
eq "D7 window 10 / 9: gave-up-day"     "$(b 1 10 3 9 0 0)" gave-up-day
eq "D8 10 / 9 window told: ok"         "$(b 1 10 3 9 0 1)" ok
eq "D9 day-max 0: off"                 "$(b 1 100 3 0 0 0)" ok
eq "D10 both over: the head rule"      "$(b 4 10 3 9 0 0)" gave-up-head
eq "D10 head told, day over: day rule" "$(b 4 10 3 9 1 0)" gave-up-day
eq "D11 x inputs: ok"                  "$(b x x 3 9 0 0)" ok
eq "D11 empty inputs: ok"              "$(b '' '' '' '' '' '')" ok

# ============================================================================
# K — the knob files
# ============================================================================
KD="$DIR/catalog/lanes.d/merge-conductor.knobs.d"
for kv in MC_QUEUE_RETURN_MAX:3 MC_QUEUE_RETURN_DAY_MAX:9 MC_QUEUE_RETURN_WINDOW_H:24; do
  k="${kv%%:*}"; v="${kv#*:}"
  eq "K1 $k parses, default $v, read in the fragment" \
    "$(jq -r '[.env, (.default|tostring), .read_in] | join(" ")' "$KD/$k.json" 2>/dev/null)" "$k $v bin/merge-conductor.d/bh-10201-queue-return.sh"
  eq "K1 $k: the fragment fallback equals the default" "$(grep -c "_mc_qr_knob $k $v)" "$FRAG")" 1
done

# ============================================================================
# T1 — the REAL tick (bin/merge-conductor.sh), fake gh and fake jobs ledger:
# the settle arm takes the label off the same head 4 times.
# ============================================================================
TT="$T/tick"; mkdir -p "$TT"
(
  T="$TT"
  . "$(cd "$DIR/tests" && pwd)/lib/gh-list-bridge.sh" || exit 1
  # shellcheck source=tests/lib/verdict-fixture.sh
  . "$DIR/tests/lib/verdict-fixture.sh" || exit 1
  vpf_export || exit 1
  export HARNESS="$T/h"
  mkdir -p "$T/h/bin/lib/mc" "$T/h/bin/lib/jobs" "$T/h/logs" "$T/h/state" "$T/h/flags" "$T/h/locks" \
           "$T/h/builds" "$T/h/env" "$T/h/tmp" "$T/fakebin" "$T/ledger"
  scratch_install_closure bin/merge-conductor.sh "$T/h" >/dev/null || exit 1
  scratch_install_closure bin/jobs-client.sh "$T/h" >/dev/null || exit 1
  mkdir -p "$T/h/bin/merge-conductor.d"
  cp "$FRAG" "$T/h/bin/merge-conductor.d/" || exit 1
  [ -e "$T/h/bin/merge-sweep.sh" ] || scratch_install_closure bin/merge-sweep.sh "$T/h" >/dev/null || exit 1
  [ -e "$T/h/bin/fleet-conf.sh" ] || scratch_install_closure bin/fleet-conf.sh "$T/h" >/dev/null || exit 1
  cp "$DIR/tests/lib/rest-emit.sh" "$T/fakebin/restpr"; chmod +x "$T/fakebin/restpr"
  : > "$T/h/env/global.env"
  printf 'mgfy example-org/mgfy-os - - 2 box-m\n' > "$T/h/fleet.conf"
  export FLEET_CONF="$T/h/fleet.conf"
  printf '#!/bin/bash\necho "" > "$4"; exit 0\n' > "$T/h/bin/agent-call.sh"
  for s in beat pre-arm-guards codegraph-ensure deploy-request; do printf '#!/bin/bash\nexit 0\n' > "$T/h/bin/$s.sh"; done
  printf '#!/bin/bash\necho "$*" >> "%s/alerts.txt"\n' "$T" > "$T/h/bin/lane-alert.sh"
  chmod +x "$T/h/bin/"*.sh
  MGFY_YML=$(printf 'queue_rules:\n  - name: default\n    merge_method: squash\n' | base64 | tr -d '\n')
  { printf '#!/bin/bash\nT=%s\nMGFY_YML=%s\n' "$T" "$MGFY_YML"; cat <<'SHIM'
LBL=$(cat "$T/labels" 2>/dev/null)
HEAD=$(cat "$T/head" 2>/dev/null)
case "$*" in
  *"api -i -X GET repos/example-org/mgfy-os/rulesets"*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/example-org/mgfy-os/contents/.mergify.yml"*) restpr --raw 200 "{\"content\":\"$MGFY_YML\"}" ;;
  *"api -i -X GET repos/"*"/check-runs"*) restpr --raw 200 "{\"check_runs\":[$(cat "$T/checks" 2>/dev/null)]}" ;;
  *"api -i -X GET repos/"*"/issues/"*"/events"*) restpr --raw 200 "$(cat "$T/events" 2>/dev/null || echo '[]')" ;;
  *"api -X DELETE repos/"*"/labels/"*) printf '%s\n' "$*" >> "$T/label-removes.txt"; exit 0 ;;
  *"-X POST repos/"*"/issues/"*"/comments"*) restpr --raw 201 '{"id":1}' ;;
  *"api -X POST repos/"*|*"api -X PATCH repos/"*) printf '%s\n' "$*" >> "$T/writes.txt"; exit 0 ;;
  *"pr merge"*) exit 0 ;;
  *"v3.diff"*) restpr --diff ;;
  *"/pulls/"*"/files"*|*"/pulls/"*"/commits"*|*"/pulls/"*"/reviews"*|*"/pulls/"*"/comments"*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/"*"/pulls/"[0-9]*)
    PN=$(sed -n "s|.*/pulls/\([0-9]*\).*|\1|p" <<<"$*")
    restpr OPEN "$HEAD" "ticket/mg-$PN" main "$LBL" MERGEABLE CLEAN operator ;;
  *"actions/runs?head_sha="*) restpr --runs 'completed|success' ;;
  *"pr list"*) echo "[]" ;;
  *"api rate_limit"*) echo '{"resources":{"core":{"remaining":5000,"limit":5000,"reset":2000000000},"graphql":{"remaining":5000,"limit":5000,"reset":2000000000}}}' ;;
  *) echo "" ;;
esac
exit 0
SHIM
  } > "$T/fakebin/gh"
  chmod +x "$T/fakebin/gh"
  { printf '#!/bin/bash\nT=%s\n' "$T"; cat <<'SHIM'
method=GET; url=""; data=""
while [ $# -gt 0 ]; do
  case "$1" in
    -X) method="$2"; shift 2 ;;
    --data-binary) data="$2"; shift 2 ;;
    -m|--connect-timeout|-w|-H) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
L="$T/ledger"
kf() { printf '%s/%s' "$L" "$(printf '%s' "$1" | tr '/#' '__')"; }
miss() { printf '{"error":"not found"}\n404\n'; exit 0; }
case "$method $url" in
  "PUT "*"/api/ledger")
    [ "$(jq -r '.kind // ""' <<<"$data")" = queue_return ] || miss
    key=$(jq -r '.key' <<<"$data"); f=$(kf "$key")
    old=""; [ -r "$f" ] && old=$(jq -r '.detail // ""' "$f")
    jq -c --arg old "$old" '{kind, key, status, detail: (.detail // $old), updated_at: "2026-11-26T00:00:00Z"}' <<<"$data" > "$f.tmp" && mv -f "$f.tmp" "$f"
    printf '{"ledger":%s}\n200\n' "$(cat "$f")" ;;
  "GET "*"/api/ledger?kind=queue_return&key="*)
    enc="${url##*&key=}"; key=$(printf '%b' "${enc//%/\\x}"); f=$(kf "$key")
    [ -r "$f" ] || miss
    printf '{"ledger":%s}\n200\n' "$(cat "$f")" ;;
  "GET "*"/api/ledger?kind=queue_return&status=owed&limit="*)
    rows=$(cat "$L"/* 2>/dev/null | jq -sc '[.[] | select(.status == "owed")]')
    printf '{"ledgers":%s}\n200\n' "${rows:-[]}" ;;
  *) miss ;;
esac
exit 0
SHIM
  } > "$T/fakebin/curl"
  chmod +x "$T/fakebin/curl"
  export PATH="$T/fakebin:$PATH"
  # shellcheck source=/dev/null
  . "$T/h/bin/lib/merge-conductor-lib.sh"; mc_init
  "$DIR/bin/lanes-build.sh" --root "$DIR" --to "$T/lanes.json" >/dev/null 2>&1 || { echo "lanes-build failed"; exit 1; }
  export LANE_REGISTRY="$T/lanes.json"
  touch "$T/h/flags/merge-conductor-actions" "$T/h/flags/merge-conductor-merge"
  S=example-org/mgfy-os; N=240; KT="$S#$N"; U="https://github.com/$S/pull/$N"; HT=f0f0f0f011112222333344445555666677778888
  EJ='{"name":"Mergify Merge Queue","status":"completed","conclusion":"cancelled","output":{"title":"The pull request has been removed from the queue"}}'
  printf '%s' "$HT" > "$T/head"
  printf '[%s,%s]' "$P_ON" "$B_OFF" > "$T/events"
  : > "$T/alerts.txt"; : > "$T/label-removes.txt"
  d="$T/h/builds/pool-mgfy-X-$N-202610050000"; mkdir -p "$d"
  echo "PR_CREATED $U" > "$d/RESULT"
  printf 'findings\nTIER: 2\nVERDICT: APPROVE\n' > "$d/review.md"
  echo "$HT" > "$d/reviewed-sha"; : > "$d/pipeline.log"
  for i in 1 2 3 4; do
    mc_row_put "$KT" QUEUED 1764000000 "$HT" "$HT" - "in the merge queue" "$U"
    printf 'merge-queue' > "$T/labels"; printf '%s' "$EJ" > "$T/checks"
    ( cd "$T" && HARNESS="$T/h" HARNESS_SECRET=x JOBS_URL=http://jobs.test \
      MC_ENQUEUE_SETTLE=0 MC_MERGE_SETTLE=0 MC_MERGIFY_SETTLE=0 MC_MERGIFY_WAIT_S=0 MC_QUEUE_TTL=0 \
      MC_MERGE_TREE=0 MC_DETACHED_REBASE=0 MC_DETACHED_DEPLOY_VERIFY=0 MC_MAIN_RED_TEST_PATHS="tests/*" \
      bash "$T/h/bin/merge-conductor.sh" >/dev/null 2>"$T/tick.err" ) || { echo "tick rc=$?"; tail -5 "$T/tick.err"; }
    printf '%s %s %s\n' "$i" "$(grep -c . "$T/label-removes.txt")" \
      "$(grep -c -- "--critical merge-conductor conductor: $KT QUEUE_RETURN_GAVE_UP" "$T/alerts.txt" || true)" >> "$T/progress.txt"
  done
  f="$T/ledger/$(printf '%s' "$KT" | tr '/#' '__')"
  printf 'status %s n %s\n' "$(jq -r .status "$f" 2>/dev/null)" "$(jq -r ".detail | fromjson | .heads[\"$HT\"].n" "$f" 2>/dev/null)" >> "$T/progress.txt"
) > "$TT/sub.out" 2>&1
PROG=$(cat "$TT/progress.txt" 2>/dev/null)
eq "T1 fixture: the settle arm removed the label on each of 4 ticks" "$(sed -n 4p <<<"$PROG" | cut -d' ' -f2)" 4
eq "T1 the real tick: 0 critical alerts after 3 leaves of one head" "$(sed -n 3p <<<"$PROG" | cut -d' ' -f3)" 0
eq "T1 the real tick: 1 critical QUEUE_RETURN_GAVE_UP alert at the 4th leave" "$(sed -n 4p <<<"$PROG" | cut -d' ' -f3)" 1
eq "T1 the row is gave-up with heads[H].n = 4" "$(sed -n 5p <<<"$PROG")" "status gave-up n 4"
[ -s "$TT/sub.out" ] && echo "T1 sub-shell output: $(head -c 600 "$TT/sub.out")"

echo "queue-return-bound.bh-10382: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
