# owner: BH-10210.3
# shellcheck shell=bash
# bin/lib/review-bench-cells.sh — the review-bench cell and score seam (BH-10223, BH-10210.0).
#
# PLACEHOLDER THAT WORKS. BH-10210.3 owns the full scorer and the criterion and
# keeps these signatures. Sourced; functions only, no `set` changes.

# rb_cell_fp <model> <runner> <lane> <prompt-file> — the cell fingerprint:
# sha256 of "model\nrunner\nlane\n" followed by the prompt bytes. A changed
# prompt, fixture, model, runner or lane is a new fingerprint.
rb_cell_fp() {
  [ -f "${4:-}" ] || return 1
  { printf '%s\n%s\n%s\n' "${1:-}" "${2:-}" "${3:-}"; cat "$4"; } | sha256sum | cut -d' ' -f1
}

# rb_score <cells.jsonl> — prints a JSON array, one object per (model, runner,
# lane): cases, defect_cases, clean_cases, defect_pass, clean_block, null_cells,
# recall (defect_pass / defect_cases; a null cell is a miss) and
# false_block_rate (clean cells with verdict block / clean_cases); 0 when the
# denominator is 0. Rates are rounded to 4 places.
rb_score() {
  jq -sc '
    def r4: (. * 10000 | round) / 10000;
    group_by([.model, .runner, .lane]) | map(
      ([.[] | select(.kind == "defect")]) as $d
      | ([.[] | select(.kind == "clean")]) as $c
      | ([$d[] | select(.pass == true)] | length) as $dp
      | ([$c[] | select(.verdict == "block")] | length) as $cb
      | { model: .[0].model, runner: .[0].runner, lane: .[0].lane,
          cases: length, defect_cases: ($d | length), clean_cases: ($c | length),
          defect_pass: $dp, clean_block: $cb,
          null_cells: ([.[] | select(.pass == null)] | length),
          recall: (if ($d | length) > 0 then ($dp / ($d | length) | r4) else 0 end),
          false_block_rate: (if ($c | length) > 0 then ($cb / ($c | length) | r4) else 0 end) })
  ' "${1:-/dev/null}"
}

# rb_report <score-json> — one console line per score object.
rb_report() {
  jq -r '.[] | "review-bench: \(.model)@\(.runner) lane=\(.lane) cases=\(.cases) recall=\(.recall) false_block_rate=\(.false_block_rate) null=\(.null_cells)"' <<<"${1:-[]}"
}

# rb_criterion <score-json> — the pass/fail criterion is BH-10210.3's. The
# tracer prints the two knobs the criterion will read (lane review-bench rows
# review_bench_recall_margin_pts and review_bench_min_defect_cases; 2 and 30
# are the documented fallbacks) and decides nothing.
rb_criterion() {
  echo "criterion: not computed (BH-10210.3); recall_margin_pts=${REVIEW_BENCH_RECALL_MARGIN_PTS:-2} min_defect_cases=${REVIEW_BENCH_MIN_DEFECT_CASES:-30}"
}
