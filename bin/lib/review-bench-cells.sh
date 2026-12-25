# owner: BH-10210.3
# shellcheck shell=bash
# bin/lib/review-bench-cells.sh — the review-bench cell and score seam (BH-10223, BH-10210.0).
#
# The scorer, the report and the pre-registered criterion (BH-10224, BH-10210.3).
# Sourced; functions only, no `set` changes.

# rb_cell_fp <model> <runner> <lane> <prompt-file> — the cell fingerprint:
# sha256 of "model\nrunner\nlane\n" followed by the prompt bytes. A changed
# prompt, fixture, model, runner or lane is a new fingerprint.
rb_cell_fp() {
  [ -f "${4:-}" ] || return 1
  { printf '%s\n%s\n%s\n' "${1:-}" "${2:-}" "${3:-}"; cat "$4"; } | sha256sum | cut -d' ' -f1
}

# _rb_cost_rows <csv> — TSV `tag<TAB>cost_usd<TAB>duration_s<TAB>rc`, the last
# row per `rb-*` ticket tag. Columns by header name (only the trailing note can
# carry a comma, and it sits after every column read here). rc 1 when the csv
# is missing, empty or lacks a needed column: then no cost is known.
_rb_cost_rows() {
  [ -r "${1:-}" ] || return 1
  awk -F, '
    NR == 1 { for (i = 1; i <= NF; i++) col[$i] = i
              if (!col["ticket"] || !col["cost_usd"] || !col["duration_s"] || !col["rc"]) { bad = 1; exit }
              next }
    substr($col["ticket"], 1, 3) == "rb-" { r[$col["ticket"]] = $col["cost_usd"] "\t" $col["duration_s"] "\t" $col["rc"] }
    END { if (bad || NR == 0) exit 1
          for (t in r) print t "\t" r[t] }
  ' "$1"
}

# rb_score <cells.jsonl> — prints a JSON array, one object per (model, runner,
# lane). Defect cell pass=true is TP, pass=false is FN (an APPROVE, or a BLOCK
# on another file); clean cell verdict block is FP, approve is TN. A cell with
# pass=null is counted in null_cells and is in no rate.
#   recall = tp/(tp+fn)   false_block_rate = fp/(fp+tn)
#   precision = tp/(tp+fp)   f1 = 2PR/(P+R)
# A zero denominator is null, never 0. Rates have 4 decimal places.
# usd_per_review, s_per_review and timeouts come from the cost rows tagged
# rb-<fp[0:12]> (the tag bin/review-bench.sh gives each call) in
# ${REVIEW_BENCH_COST_CSV:-$HARNESS/logs/cost.csv}: the mean cost_usd and
# duration_s over the cells with a numeric value (null when none), and the
# cells whose row has rc 124 (timeout(1)). An unreadable csv, or no csv knob
# and no HARNESS/H root, makes all 3 null.
# The keys cases, defect_cases, clean_cases, defect_pass and clean_block stay.
rb_score() {
  local root="${HARNESS:-${H:-}}" csv="${REVIEW_BENCH_COST_CSV:-}" rows costs=null
  [ -n "$csv" ] || { [ -n "$root" ] && csv="$root/logs/cost.csv"; }
  if [ -n "$csv" ] && rows=$(_rb_cost_rows "$csv"); then
    costs=$(printf '%s' "$rows" | jq -Rnc '[inputs | split("\t") | {key: .[0], value: {c: .[1], d: .[2], rc: .[3]}}] | from_entries') \
      || costs=null
    [ -n "$costs" ] || costs=null
  fi
  jq -sc --argjson costs "$costs" '
    def r4: (. * 10000 | round) / 10000;
    def r6: (. * 1000000 | round) / 1000000;
    def ratio($a; $b): if $b > 0 then ($a / $b | r4) else null end;
    def num: if type == "string" and test("^-?[0-9]+(\\.[0-9]+)?([eE][-+]?[0-9]+)?$") then tonumber else null end;
    def mean(f): [.[] | f | select(. != null)] as $v | if ($v | length) > 0 then ($v | add / length) else null end;
    group_by([.model, .runner, .lane]) | map(
      ([.[] | select(.kind == "defect")]) as $d
      | ([.[] | select(.kind == "clean")]) as $c
      | ([$d[] | select(.pass == true)] | length) as $tp
      | ([$d[] | select(.pass == false)] | length) as $fn
      | ([$c[] | select(.pass != null and .verdict == "block")] | length) as $fp
      | ([$c[] | select(.pass != null and .verdict == "approve")] | length) as $tn
      | ratio($tp; $tp + $fn) as $rec
      | ratio($tp; $tp + $fp) as $prec
      | (if $rec == null or $prec == null or ($rec + $prec) == 0 then null
         else (2 * $prec * $rec / ($prec + $rec) | r4) end) as $f1
      | (if $costs == null then null
         else [.[] | $costs["rb-" + ((.fp // "") | .[0:12])] | select(. != null)] end) as $rows
      | { model: .[0].model, runner: .[0].runner, lane: .[0].lane,
          cases: length, defect_cases: ($d | length), clean_cases: ($c | length),
          defect_pass: $tp, clean_block: $fp,
          null_cells: ([.[] | select(.pass == null)] | length),
          tp: $tp, fn: $fn, fp: $fp, tn: $tn,
          recall: $rec, false_block_rate: ratio($fp; $fp + $tn), precision: $prec, f1: $f1,
          usd_per_review: (if $rows == null then null else ($rows | mean(.c | num) | if . == null then null else r6 end) end),
          s_per_review: (if $rows == null then null else ($rows | mean(.d | num) | if . == null then null else r4 end) end),
          timeouts: (if $rows == null then null else ([$rows[] | select(.rc == "124")] | length) end) })
  ' "${1:-/dev/null}"
}

# rb_report <score-json> — line 1 per score object (the shape R1 greps), then
# one aligned table of the 7 metrics, then ONE status beat
# {"type":"review_bench","lane":...,"rows":N,"best_f1":...} through
# ${REVIEW_BENCH_BEAT:-$HARNESS/bin/beat.sh} (the deployed tree's beat; a
# scratch HARNESS with no beat.sh, or no HARNESS/H root, sends none). The beat's rc and output are
# ignored: a beat never fails the report.
rb_report() {
  local sc="${1:-[]}" beat body
  jq -r '.[] | "review-bench: \(.model)@\(.runner) lane=\(.lane) cases=\(.cases) recall=\(.recall) false_block_rate=\(.false_block_rate) null=\(.null_cells)"' <<<"$sc"
  jq -r '(["model@runner","lane","recall","false_block_rate","precision","f1","usd_per_review","s_per_review","timeouts"] | @tsv),
         (.[] | ["\(.model)@\(.runner)", .lane, .recall, .false_block_rate, .precision, .f1,
                 .usd_per_review, .s_per_review, .timeouts] | map(if . == null then "null" else tostring end) | @tsv)' <<<"$sc" \
    | awk -F'\t' '{ for (i = 1; i <= NF; i++) { c[NR, i] = $i; if (length($i) > w[i]) w[i] = length($i) } n = NF }
                  END { for (r = 1; r <= NR; r++) { line = ""
                          for (i = 1; i <= n; i++) line = line (i > 1 ? "  " : "") (i < n ? sprintf("%-" w[i] "s", c[r, i]) : c[r, i])
                          print line } }'
  beat="${REVIEW_BENCH_BEAT:-}"
  [ -n "$beat" ] || { [ -n "${HARNESS:-${H:-}}" ] && beat="${HARNESS:-${H:-}}/bin/beat.sh"; }
  if [ -n "$beat" ] && [ -x "$beat" ]; then
    body=$(jq -c '{type: "review_bench", lane: (.[0].lane // null), rows: length,
                   best_f1: ([.[].f1 | select(. != null)] | max)}' <<<"$sc" 2>/dev/null) || body=""
    [ -n "$body" ] && "$beat" "$body" >/dev/null 2>&1
  fi
  return 0
}

# rb_criterion <score-json> — the pre-registered recommendation (ticket
# BH-10210 section 2). Baseline = REVIEW_BENCH_BASELINE (model@runner), else
# the caller's first --model (MODELS[0]; no @runner = @claude), else the first
# score. For each other model@runner on a lane the baseline scored, one line
#   criterion: <cand> vs <base> lane=<l>: recommend|not recommended (<reasons>)
# Recommend only when ALL hold: candidate usd_per_review < baseline's (null is
# not cheaper); recall >= base recall - REVIEW_BENCH_RECALL_MARGIN_PTS/100;
# false_block_rate <= baseline's; scored defect cells (tp+fn) >=
# REVIEW_BENCH_MIN_DEFECT_CASES. A null rate is never recommended. Knobs: lane
# review-bench rows review_bench_recall_margin_pts (fallback 2) and
# review_bench_min_defect_cases (fallback 30); a non-integer value uses the
# fallback. Rates compare at 4 decimal places, as integers.
rb_criterion() {
  local sc="${1:-[]}" base="${REVIEW_BENCH_BASELINE:-}" margin="${REVIEW_BENCH_RECALL_MARGIN_PTS:-2}" \
        min="${REVIEW_BENCH_MIN_DEFECT_CASES:-30}"
  case "$margin" in ''|*[!0-9]*) margin=2 ;; esac
  case "$min" in ''|*[!0-9]*) min=30 ;; esac
  if [ -z "$base" ] && declare -p MODELS >/dev/null 2>&1 && [ "${#MODELS[@]}" -gt 0 ]; then base="${MODELS[0]}"; fi
  case "$base" in ?*@?*) ;; ?*) base="$base@claude" ;; esac
  jq -r --arg base "$base" --argjson margin "$margin" --argjson min "$min" '
    def id: "\(.model)@\(.runner)";
    def i4: . * 10000 | round;
    def f: if . == null then "null" else tostring end;
    if ([.[] | id] | unique | length) < 2 then "criterion: one model, no comparison"
    else
      (if $base == "" then (.[0] | id) else $base end) as $b
      | . as $all
      | ([$all[] | .lane] | unique)[] as $l
      | ([$all[] | select(.lane == $l and id == $b)][0]) as $bs
      | if $bs == null then "criterion: baseline \($b) has no score on lane=\($l)"
        else ($all[] | select(.lane == $l and id != $b)) as $c
        | ([ (if $c.usd_per_review == null then "null usd_per_review"
              elif $bs.usd_per_review == null then "null baseline usd_per_review"
              elif $c.usd_per_review >= $bs.usd_per_review then "not cheaper (usd \($c.usd_per_review | f) vs \($bs.usd_per_review | f))"
              else empty end),
             (if $c.recall == null then "null recall"
              elif $bs.recall == null then "null baseline recall"
              elif ($c.recall | i4) < (($bs.recall | i4) - $margin * 100) then "recall \($c.recall | f) under \($bs.recall | f) - \($margin) pts"
              else empty end),
             (if $c.false_block_rate == null then "null false_block_rate"
              elif $bs.false_block_rate == null then "null baseline false_block_rate"
              elif ($c.false_block_rate | i4) > ($bs.false_block_rate | i4) then "false_block_rate \($c.false_block_rate | f) over \($bs.false_block_rate | f)"
              else empty end),
             ((($c.tp // 0) + ($c.fn // 0)) as $n
              | if $n < $min then "\($n) scored defect cases, under \($min)" else empty end) ]) as $why
        | "criterion: \($c | id) vs \($b) lane=\($l): "
          + (if ($why | length) == 0
             then "recommend (usd \($c.usd_per_review | f) < \($bs.usd_per_review | f); recall \($c.recall | f) >= \($bs.recall | f) - \($margin) pts; false_block_rate \($c.false_block_rate | f) <= \($bs.false_block_rate | f); \(($c.tp // 0) + ($c.fn // 0)) scored defect cases >= \($min))"
             else "not recommended (\($why | join("; ")))" end)
        end
    end
  ' <<<"$sc"
}
