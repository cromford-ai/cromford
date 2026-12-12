# tests/lib/bh-11152.sh — shared setup for the BH-11152 suites
# (tests/*.bh-11152-test.sh). Sourced, never executed. Not a suite.
#
# b11_lift <file> <out> <fn>... — append each named function, verbatim, from
#   <file> to <out> (index() match on `<fn>() {`, to the first `}` line).
#   rc 1 when one is not found.
# b11_mc_drv <repo> <T> — write <T>/mc-drv.sh: the conductor side. It sources
#   bin/lib/mc-eject-cause.sh and bin/merge-conductor.d/bh-11152-eject-handoff.sh,
#   lifts stuck_rekick, mc_hmb_knob, mc_handoff_owns, mc_resolver_owns from
#   bin/lib/mc/classify.sh and br_reason_of from bin/lib/br/ladder.sh, and
#   stubs every edge with files under <T>:
#     log.txt      mc_log lines          trans.txt   mc_transition calls
#     attempts.txt the attempt ledger    rows.tsv    pr-state rows (mc_row_field)
#     ci.txt       the CI word           runs.txt    bej_eject_runs (rc in runs.rc)
#     launch.txt   the fake resolver launches (BR_ONLY_PR, and the marks at launch)
#     vd.txt       vd_block_line answers ("<head>" per line = a BLOCK row stands)
# b11_br_drv <repo> <T> — write <T>/br-drv.sh: the resolver side, with the
#   real record, ladder, guard, rebuild and re-plan functions and stubs for
#   GitHub, the verdicts table and the queue (files under <T>):
#     say.txt      the lane log          alerts.txt  br_abandon pages
#     vd.tsv       vd_standing rows: head TAB verdict TAB source TAB id (rc 2 if vd.rc holds 2)
#     note.txt     the verdict note (vd_standing_note body)
#     judged.rc    br_judged_head rc (0 = the park head is cur, 3 = moved on)
#     cur.txt      the PR head          ci.txt      mc_ci_state word
#     rows.tsv     conductor rows       enq.txt     br_enqueue_fresh calls
# Both put <T>/fakebin first on PATH: gh, curl and claude only log to
# <T>/vendor.txt and fail (BH-7563).
# shellcheck shell=bash

b11_lift() {
  local file="$1" out="$2" fn
  shift 2
  for fn in "$@"; do
    awk -v f="$fn() {" 'index($0, f) == 1 {p=1} p{print} p&&/^}$/{exit}' "$file" >> "$out"
    grep -q "^$fn() {" "$out" || { echo "b11_lift: $fn not found in $file"; return 1; }
  done
}

b11_fakebin() {
  local t="$1" b
  mkdir -p "$t/fakebin" || return 1
  for b in gh curl claude agent-call.sh; do
    printf '#!/bin/bash\nprintf "%s %%s\\n" "$*" >> "%s/vendor.txt"\nexit 99\n' "$b" "$t" > "$t/fakebin/$b"
    chmod +x "$t/fakebin/$b"
  done
  : > "$t/vendor.txt"
}

b11_mc_drv() {
  local dir="$1" t="$2"
  b11_fakebin "$t" || return 1
  : > "$t/mc-fns.sh"
  b11_lift "$dir/bin/lib/mc/classify.sh" "$t/mc-fns.sh" stuck_rekick mc_hmb_knob mc_handoff_owns mc_resolver_owns || return 1
  b11_lift "$dir/bin/lib/br/ladder.sh" "$t/mc-fns.sh" br_reason_of || return 1
  mkdir -p "$t/h/bin" "$t/h/logs" "$t/state"
  # The fake resolver: one line per launch, with the ejhfix marks it saw.
  printf '#!/bin/bash\nprintf "%%s %%s marks=%%s\\n" "${BR_ONLY_PR:-}" "$*" "$(grep -c "^ejhfix " "%s/attempts.txt" 2>/dev/null)" >> "%s/launch.txt"\n' "$t" "$t" > "$t/h/bin/blocked-resolver.sh"
  chmod +x "$t/h/bin/blocked-resolver.sh"
  cat > "$t/mc-drv.sh" <<EOF
set -u
PATH="$t/fakebin:\$PATH"
MC_STATE_DIR="$t/state"; MC_H="$t/h"; ACTIONS="\${ACTIONS:-1}"
mc_log() { printf '%s\n' "\$*" >> "$t/log.txt"; }
mc_now() { cat "$t/now.txt" 2>/dev/null || printf 1795000000; }
mc_row_field() { awk -F'\t' -v k="\$1" -v n="\$2" '\$1 == k { v = \$n } END { if (v != "") print v }' "$t/rows.tsv" 2>/dev/null; }
mc_transition() {
  printf '%s\t%s\t%s\t%s\t%s\n' "\$1" "\$2" "\$3" "\$4" "\$(grep -c '^ejhfix ' "$t/attempts.txt" 2>/dev/null)" >> "$t/trans.txt"
  awk -F'\t' -v k="\$1" '\$1 != k' "$t/rows.tsv" 2>/dev/null > "$t/rows.tmp"
  printf '%s\t%s\t%s\t%s\t%s\t-\t%s\t%s\n' "\$1" "\$2" "\$(mc_now)" "\$4" "\$5" "\$3" "\$6" >> "$t/rows.tmp"
  mv -f "$t/rows.tmp" "$t/rows.tsv"; printf '%s' "\$(mc_now)"; return 0; }
mc_attempt_has() { grep -qxF "\$*" "$t/attempts.txt" 2>/dev/null; }
mc_attempt_put() { printf '%s\n' "\$*" >> "$t/attempts.txt"; }
mc_attempt_count() { grep -c "^\$1 \$2 \$3\$" "$t/attempts.txt" 2>/dev/null; }
mc_attempt_put_n() { printf '%s %s %s\n' "\$1" "\$2" "\$3" >> "$t/attempts.txt"; }
mc_requeued_mark() { grep "^requeued \$1 \$2" "$t/attempts.txt" 2>/dev/null | head -1; }
mc_bv_requeue_live() { mc_attempt_has "batchvictim \$1 \$2" && ! mc_attempt_has "bvreejected \$1 \$2"; }
mc_ejection_live() { mc_attempt_has "ejected \$1 \$2"; }
mc_ci_state() { cat "$t/ci.txt" 2>/dev/null || printf unavailable; }
mc_record_for() { printf -; }
mc_hb_refuse() { mc_attempt_put "hbrefused \$1 \$2"; }
vd_block_line() { grep -qxF "\$4" "$t/vd.txt" 2>/dev/null || return 1; printf '%s\tlead-verdict\tat\tverdict-7' "\$3"; }
mc_handoff_id() { printf '%s' "\${1//[^A-Za-z0-9._-]/_}"; }
mc_eject_runs_file() { printf '%s/eject-runs/%s' "\$MC_STATE_DIR" "\$(mc_handoff_id "\$1")"; }
bej_eject_runs() { local rc; rc=\$(cat "$t/runs.rc" 2>/dev/null || printf 1); [ "\$rc" = 0 ] && cat "$t/runs.txt"; return "\$rc"; }
. "$dir/bin/lib/mc-eject-cause.sh"
. "$dir/bin/merge-conductor.d/bh-11152-eject-handoff.sh"
. "$t/mc-fns.sh"
EOF
}

# b11_mc_wait_launch <T> <n> — wait (bounded, 5 s) for n fake resolver launches.
b11_mc_wait_launch() {
  local i
  for i in $(seq 1 50); do
    [ "$(grep -c . "$1/launch.txt" 2>/dev/null)" -ge "$2" ] && return 0
    sleep 0.1
  done
  return 1
}

b11_br_drv() {
  local dir="$1" t="$2"
  b11_fakebin "$t" || return 1
  # shellcheck source=tests/lib/br-9437.sh
  . "$dir/tests/lib/br-9437.sh" || return 1
  bl9_extract "$dir" "$t" br_supersede_guard br_sup_decline br_sup_write br_has_field_value br_is_sha \
    br_rebuild_fresh br_fix_terminal br_fix_terminal_word br_fix_round br_cap_key br_rkey br_file br_load br_save br_num br_json_edit \
    br_slug_of_url br_record br_cap_rows br_rows_count br_fix_cap br_shape br_rebuild_cap br_ladder_class \
    br_ladder_rung br_skips_mechanical br_reason_of br_eject_runs br_head_reset br_set_outcome br_set_field || return 1
  mkdir -p "$t/bh/bin" "$t/bh/state/blocked-resolver" "$t/bh/state/build-notes"
  cat > "$t/br-drv.sh" <<EOF
set -u
PATH="$t/fakebin:\$PATH"
H="$t/bh"; ST="$t/bh/state/blocked-resolver"; NOTES="$t/bh/state/build-notes"; LOG="$t/say.txt"; OBSERVE="\${OBSERVE:-0}"
MAX_MECHANICAL=1; BR_SUPERSEDE_SETTLE_SECS="\${BR_SUPERSEDE_SETTLE_SECS:-0}"
export HARNESS="$dir"
. "$t/fns.sh"   # first: an extracted one-line function can carry its neighbours, and the stubs below win
STAMP() { printf '2026-11-30T09:48:00Z'; }
say() { printf '%s\n' "\$*" >> "\$LOG"; }
mc_slug_of_url() { printf '%s' "\${1#https://github.com/}" | sed 's#/pull/.*##'; }
mc_num_of_url() { grep -oE '[0-9]+\$' <<<"\$1"; }
mc_row_field() { awk -F'\t' -v k="\$1" -v n="\$2" '\$1 == k { v = \$n } END { if (v != "") print v }' "$t/rows.tsv" 2>/dev/null; }
br_pr_field() { cat "$t/cur.txt"; }
br_pr_state() { printf open; }
br_judged_head() { local rc; rc=\$(cat "$t/judged.rc" 2>/dev/null || printf 0); [ "\$rc" = 0 ] && cat "$t/cur.txt"; return "\$rc"; }
mc_ci_state() { cat "$t/ci.txt" 2>/dev/null || printf red; }
vd_standing() { local rc; rc=\$(cat "$t/vd.rc" 2>/dev/null || printf 0); [ "\$rc" = 2 ] && return 2
  awk -F'\t' -v h="\$3" '\$1 == h { print \$2 "\t" \$3 "\t" \$4 "\t2026-11-30T09:00:00Z\t-"; f = 1 } END { exit !f }' "$t/vd.tsv" 2>/dev/null; }
vd_standing_note() { local l; l=\$(vd_standing "\$@") || return \$?; IFS=\$'\t' read -r v s i _ <<<"\$l"; printf '%s\t%s\t%s\t-\n' "\$v" "\$i" "\$s"; cat "$t/note.txt" 2>/dev/null; }
vd_clear_word() { return 1; }
to_merge_hold() { return 1; }
bdm_set() { printf '%s\n' "\$*" >> "$t/bdm.txt"; }
br_sup_alert() { :; }
br_is_external() { return 1; }
br_hold_gate() { return 0; }
br_board_done_gate() { return 0; }
br_rebuild_inflight() { return 1; }
br_jobs_count() { printf '%s' "\${1:-}" | jq -r '(.rebuild_jobs // null) | if . == null then "null" else (length|tostring) end' 2>/dev/null; }
br_jobs_why() { :; }
br_close_pr() { printf 'close %s\n' "\$1" >> "$t/enq.txt"; return 0; }
br_close_facts() { :; }
br_event() { :; }
br_enqueue_fresh() { printf 'enqueue %s %s\n' "\$2" "\$4" >> "$t/enq.txt"; return 0; }
br_rebuild_settle() { br_json_edit "\$1" "\$2" '.rebuild_jobs = ((.rebuild_jobs // []) + [{id:("job-" + ((.rebuild_jobs // []) | length | tostring))}]) | .rebuilds = ((.rebuilds // 0) + 1)'; }
br_abandon() { printf '%s\n' "\$*" >> "$t/abandon.txt"; printf 'ABANDONED %s\n' "\$2" >> "$t/alerts.txt"; br_set_outcome "\$1" "\$2" ABANDONED; }
bn_put() { return 0; }
bn_used() { printf none; }
br_review_cleared() { return 1; }
br_cap_notes() { BR_CAPN_FLOOR="\${B11_CAPN_FLOOR:-1}"; return 1; }
br_xpr_parked() { say "\$1"; }
. "$dir/bin/lib/review-level.sh"
for f in "$dir"/bin/blocked-resolver.d/bh-9437-*.sh "$dir"/bin/blocked-resolver.d/bh-11152-*.sh "$dir"/bin/blocked-resolver.d/bh-9229-eject-checks.sh; do [ -r "\$f" ] && . "\$f"; done
brlad_red_checks() { return 1; }   # no check-runs read in a test
bvb_autopilot_comment() { [ "\$3" = "\$(cat "$t/ap_head.txt" 2>/dev/null)" ] || return 1; cat "$t/ap_body.txt"; }
EOF
}

# b11_br_rec <T> <json> — write the record tproj/tproj-TP-9.json.
b11_br_rec() {
  mkdir -p "$1/bh/state/blocked-resolver/tproj"
  printf '%s\n' "$2" > "$1/bh/state/blocked-resolver/tproj/tproj-TP-9.json"
}
