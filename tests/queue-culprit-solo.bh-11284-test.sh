#!/bin/bash
# tests/queue-culprit-solo.bh-11284-test.sh — BH-11284 item 2: a PR named
# culprit in MC_CULPRIT_SOLO_AFTER (2) batches gets the queue-solo label at its
# next enqueue (bin/lib/queue-risk.sh qr_enqueue_step), in shadow too; a new
# head clears it; a victim never gets it.
#
#   Q1  culprit in 2 batches (2 heads): the next enqueue adds queue-solo,
#       source culprit, one cqsolo mark
#   Q2  a victim in 2 batches (bystander, no bejculprit): no label
#   Q3  a new head after the quarantine: the label is removed, QRISK_CQ_END
#   Q4  the same head again: kept, no second mark, no POST; enforce's batch
#       route keeps it too
#   Q5  knob 0: no label; one culprit batch only: no label
#   Q6  one head ejected twice (2 failed drafts in the failed-batch record)
#       as culprit: solo
#   Q7  queue_risk.mode off: nothing at all (the risk routing kill switch)
#
# Stubs only (the BH-10643 suite's pattern): setting_get, gh_rest_var, gh,
# _jobs_req and the attempt ledger answer from files in each case's dir.
# 0 network calls.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/queue-culprit-solo.bh-11284-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
unset MC_CULPRIT_SOLO_AFTER QR_KEEP_SOLO PQ_SOLO_HEAD

QR_LIB="$DIR/bin/lib/queue-risk.sh"
SLUG=example-org/cromford
SETTING_STUB='setting_get() { local v; v=$(awk -F"\t" -v k="$1" '"'"'$1 == k { print $2; f = 1 } END { exit !f }'"'"' "$ROWS") || return 2; printf "%s" "$v"; }'
HA=aaaaaaaaaaaa1111111111111111111111111111
HB=bbbbbbbbbbbb2222222222222222222222222222
HC=cccccccccccc3333333333333333333333333333
HD=dddddddddddd4444444444444444444444444444
HROOT="$T/h"; mkdir -p "$HROOT/config/mergify/repos" "$HROOT/bin"
printf 'slug=%s\nsolo_label=queue-solo\n' "$SLUG" > "$HROOT/config/mergify/repos/cromford.conf"

fx() { F="$T/case-$1"; mkdir -p "$F/state/failed-batch"; printf 'docs/a.md\n' > "$F/files"; : > "$F/att"; : > "$F/settings"; : > "$F/labels"; }
set_row() { printf '%s\t%s\n' "$1" "$2" >> "$F/settings"; }
# culprit <num> <head> <draft> — the ledger lines the batch-eject gate writes
# for a head named culprit in that draft.
culprit() { printf 'bejv %s#%s %s culprit abc1234 main %s ci-a - \nbejculprit %s#%s %s\n' "$SLUG" "$1" "$2" "$3" "$SLUG" "$1" "$2" >> "$F/att"; }
victim()  { printf 'bejv %s#%s %s bystander abc1234 main %s ci-a - \n' "$SLUG" "$1" "$2" "$3" >> "$F/att"; }
step() { local num="$1" head="$2"; (
  export HARNESS="$HROOT" MERGES=1 MC_STATE_DIR="$F/state"
  ROWS="$F/settings"; eval "$SETTING_STUB"
  gh_rest_var() {
    local _v="$1"; printf 'gh_rest %s\n' "${*:2}" >> "$F/calls"
    case "$3" in
      repos/*/pulls/*)
        printf -v "$_v" '%s' "$(jq -nc --arg l "$(cat "$F/labels")" \
          '{title:"BH-1: a change", head:{ref:"ticket/bh-1"}, additions:10, deletions:0, changed_files:1,
            labels:(if $l == "" then [] else ($l | split(",") | map({name:.})) end)}')"; return 0 ;;
      repos/*/issues/*/events*) printf -v "$_v" '[]'; return 0 ;;
    esac
    printf -v "$_v" ''; return 75
  }
  mc_pr_files() { cat "$F/files"; }
  gh() { printf 'gh %s\n' "$*" >> "$F/calls"; return 0; }
  _jobs_req() { printf '%s %s %s\n' "$1" "$2" "${3:-}" >> "$F/jobs"
    case "$1 $2" in
      "GET /api/queue-risk?repo="*) echo '{"rows":[],"truncated":false}' ;;
      "GET /api/queue-risk?limit="*) echo '{"rows":[],"truncated":false}' ;;
      "POST /api/queue-risk") printf '%s\n' "$3" >> "$F/posts"; echo '{"ok":true}' ;;
      *) return 1 ;;
    esac; }
  mc_attempt_count() { awk -v k="$1" -v key="$2" '$1 == k && $2 == key { c++ } END { print c + 0 }' "$F/att"; }
  mc_attempt_has() { grep -qxF -- "$1" "$F/att"; }
  mc_attempt_put() { printf '%s\n' "$1" >> "$F/att"; }
  # Rows first, grouped by kind (the pr-state rows order): no file order to lean on.
  mc_attempt_lines() { local k; : > "$3"; for k in ${1//|/ }; do awk -v k="$k" -v key="$2" '$1 == k && $2 == key' "$F/att" >> "$3"; done; [ -s "$3" ] || return 2; }
  mc_alert() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$F/alerts"; }
  mc_log() { printf '%s\n' "$*" >> "$F/log"; }
  . "$QR_LIB"; qr_enqueue_step "$SLUG" "$num" "$head"
) 2>>"$F/err"; }
cnt() { local n; n=$(grep -c -- "$1" "$2" 2>/dev/null); echo "${n:-0}"; }
nadd() { cnt 'labels\[\]=queue-solo' "$F/calls"; }
ndel() { cnt '-X DELETE' "$F/calls"; }
tok() { tail -1 "$F/posts" 2>/dev/null | jq -r --arg n "$1" \
  '(.reasons // "") | [match("(^|,)" + $n + ":\\+0\\(([^)]*)\\)").captures[1].string][0] // "null"' 2>/dev/null; }
marks() { cnt "^cqsolo $SLUG#$1 " "$F/att"; }

# ── Q1 ──────────────────────────────────────────────────────────────────────
fx q1; culprit 5001 "$HA" 901; culprit 5001 "$HB" 902
step 5001 "$HC"
{ [ "$(nadd)" = 1 ] && [ "$(marks 5001)" = 1 ] && grep -qx "cqsolo $SLUG#5001 $HC 2" "$F/att" \
  && [ "$(tok solo-source)" = culprit ] && [ "$(tok queue)" = solo ] && grep -q "QRISK_CULPRIT_SOLO $SLUG#5001@${HC:0:12}" "$F/log"; } \
  && ok "Q1 culprit in 2 batches: queue-solo added in shadow, source culprit, one mark" \
  || bad "Q1 calls: $(cat "$F/calls") att: $(cat "$F/att") posts: $(cat "$F/posts" 2>/dev/null) log: $(cat "$F/log" 2>/dev/null) err: $(cat "$F/err")"
Q1ATT="$F/att"

# ── Q2 ──────────────────────────────────────────────────────────────────────
fx q2; victim 5002 "$HA" 901; victim 5002 "$HB" 902
step 5002 "$HC"
{ [ "$(nadd)" = 0 ] && [ "$(marks 5002)" = 0 ] && [ "$(tok queue)" = batch ]; } \
  && ok "Q2 a victim in 2 batches: no label, no mark" || bad "Q2 calls: $(cat "$F/calls") att: $(cat "$F/att")"

# ── Q3 ──────────────────────────────────────────────────────────────────────
fx q3; cp "$Q1ATT" "$F/att"; sed -i.bak "s/#5001/#5003/" "$F/att"; echo queue-solo > "$F/labels"
step 5003 "$HD"
{ [ "$(ndel)" = 1 ] && [ "$(nadd)" = 0 ] && [ "$(marks 5003)" = 1 ] && grep -q "QRISK_CQ_END $SLUG#5003@${HD:0:12}" "$F/log" \
  && [ "$(tok queue)" = batch ]; } \
  && ok "Q3 a new head after the quarantine: the label is removed, batch" \
  || bad "Q3 calls: $(cat "$F/calls") log: $(cat "$F/log" 2>/dev/null) posts: $(cat "$F/posts" 2>/dev/null)"
# Q3b: the new head is named culprit once more: still under the 2 since the mark.
culprit 5003 "$HD" 903; : > "$F/labels"; : > "$F/calls"
step 5003 "$HD"
[ "$(nadd)" = 0 ] && ok "Q3 one culprit batch after the mark: no label" || bad "Q3b calls: $(cat "$F/calls")"

# ── Q4 ──────────────────────────────────────────────────────────────────────
fx q4; cp "$Q1ATT" "$F/att"; sed -i.bak "s/#5001/#5004/" "$F/att"; echo queue-solo > "$F/labels"
step 5004 "$HC"
{ [ "$(nadd)" = 0 ] && [ "$(ndel)" = 0 ] && [ "$(marks 5004)" = 1 ] && [ "$(tok solo-source)" = culprit ]; } \
  && ok "Q4 the same head again: kept, no second mark" || bad "Q4 calls: $(cat "$F/calls") att: $(cat "$F/att")"
set_row queue_risk.mode enforce; : > "$F/calls"
step 5004 "$HC"
{ [ "$(ndel)" = 0 ] && [ "$(tok solo-source)" = culprit ]; } \
  && ok "Q4 enforce's batch route keeps a culprit label" || bad "Q4 enforce calls: $(cat "$F/calls") log: $(cat "$F/log" 2>/dev/null)"

# ── Q5 ──────────────────────────────────────────────────────────────────────
fx q5; culprit 5005 "$HA" 901; culprit 5005 "$HB" 902
MC_CULPRIT_SOLO_AFTER=0 step 5005 "$HC"
{ [ "$(nadd)" = 0 ] && [ "$(marks 5005)" = 0 ]; } && ok "Q5 knob 0: no label, no mark" || bad "Q5 calls: $(cat "$F/calls")"
fx q5b; culprit 5015 "$HA" 901
step 5015 "$HB"
[ "$(nadd)" = 0 ] && ok "Q5 one culprit batch: no label" || bad "Q5b calls: $(cat "$F/calls")"
fx q5c; culprit 5025 "$HA" 901; culprit 5025 "$HB" 901
step 5025 "$HC"
[ "$(nadd)" = 0 ] && ok "Q5 two culprit lines on the same draft count once" || bad "Q5c calls: $(cat "$F/calls")"

# ── Q6 ──────────────────────────────────────────────────────────────────────
fx q6; culprit 5006 "$HA" 901
printf '1795867200\t%s\t-\tfailed\tci\t901\tci-a\n1795870800\t%s\t-\tfailed\tci\t905\tci-a\n' "$HA" "$HA" > "$F/state/failed-batch/example-org_cromford_5006"
step 5006 "$HA"
{ [ "$(nadd)" = 1 ] && [ "$(marks 5006)" = 1 ]; } && ok "Q6 one head ejected twice as culprit (2 drafts): solo" \
  || bad "Q6 calls: $(cat "$F/calls") att: $(cat "$F/att") err: $(cat "$F/err")"

# ── Q7 ──────────────────────────────────────────────────────────────────────
fx q7; set_row queue_risk.mode off; culprit 5007 "$HA" 901; culprit 5007 "$HB" 902
step 5007 "$HC"
[ ! -s "$F/calls" ] 2>/dev/null && [ "$(marks 5007)" = 0 ] && ok "Q7 queue_risk.mode off: nothing" || bad "Q7 calls: $(cat "$F/calls" 2>/dev/null)"

KF="$DIR/catalog/lanes.d/merge-conductor.knobs.d/MC_CULPRIT_SOLO_AFTER.json"
[ "$(jq -r '"\(.env) \(.default) \(.read_in)"' "$KF" 2>/dev/null)" = "MC_CULPRIT_SOLO_AFTER 2 bin/lib/queue-risk.sh" ] \
  && ok "the knob MC_CULPRIT_SOLO_AFTER is registered, default 2" || bad "knob fragment: $(cat "$KF" 2>/dev/null)"

echo "queue-culprit-solo.bh-11284: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
