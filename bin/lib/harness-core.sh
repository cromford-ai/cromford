#!/bin/bash
# bin/lib/harness-core.sh — the shell side of the typed cost row and of shadow
# mode (BH-10692, wave 3 of #10660). Sourced by bin/agent-call.sh.
#
#   hc_shadow_token <cost|budget> <shell-usd> <typed-usd> [inputs]
#   hc_note_front   <note> <token>
#   hc_cost_apply   <model> <in> <out> <cache_read> <cache_write> <ttl> <shell-usd> <billing-mode>
#
# WHERE A SHADOW RESULT IS KEPT: a token in the `note` column of the cost row,
# read by `hc.mjs shadow-report`. harness-core/README.md has the token table.
# A token never contains `end=` or `;`: other readers of the note split on them.
#
# Needs bin/lib/cost-row.sh (_cost_prices_table), jq and node. Every function
# returns 0: the cost row is written whatever happens here.

# hc_shadow_token — the one place that compares two amounts. Prints
# `hc_<kind>:eq`, or `hc_<kind>:diff:...` when they differ by MORE than
# HC_SHADOW_DIFF_USD (row lib.harness-core.hc_shadow_diff_usd; fallback 0.005
# USD). 1e-9 absorbs float noise: 52.505 - 52.50 is not above 0.005. Two blank
# amounts are equal (both sides found no price); one blank amount is a difference.
hc_shadow_token() {
  local k="$1" s="${2:-}" t="${3:-}" x="${4:-}" lim="${HC_SHADOW_DIFF_USD:-0.005}"
  [[ "$lim" =~ ^[0-9]+(\.[0-9]+)?$ ]] || lim=0.005
  if [ "$s" = "$t" ] || { [ -n "$s" ] && [ -n "$t" ] \
       && awk -v a="$s" -v b="$t" -v l="$lim" 'BEGIN{d=a-b; if(d<0)d=-d; exit !(d <= l+1e-9)}'; }; then
    printf 'hc_%s:eq' "$k"
  elif [ "$k" = cost ]; then
    printf 'hc_cost:diff:typed=%s' "$t"        # the shell value is the row's cost_usd
  else
    printf 'hc_%s:diff:shell=%s:typed=%s%s' "$k" "$s" "$t" "${x:+:$x}"
  fi
  return 0
}

# hc_note_front — the token goes first, because cost_csv_field cuts the note at
# 200 characters. A `sub_usd:` token keeps its first place (BH-10209).
hc_note_front() {
  local n="${1:-}" t="${2:-}"
  case "$n" in
    sub_usd:*\;*) printf '%s;%s;%s' "${n%%;*}" "$t" "${n#*;}" ;;
    sub_usd:*)    printf '%s;%s' "$n" "$t" ;;
    *)            printf '%s%s' "$t" "${n:+;$n}" ;;
  esac
  return 0
}

# hc_cost_apply — asks `hc.mjs cost-row` for the price of one row. Sets:
#   HC_COST_USD    the typed price; blank when there is none or the call failed
#   HC_COST_TOKEN  the note token: eq, diff, or fail:<why>
# A failure is never `eq`. With HC_COST_IMPL=typed a failure also appends one
# line to logs/harness-core.log, because the row then holds the shell price
# with no token that says so.
hc_cost_apply() {
  local m="$1" i="$2" o="$3" cr="$4" cw="$5" ttl="$6" sh="$7" mode="$8"
  local root="${HARNESS:-${H:-}}" bin="${HC_BIN:-}" to="${HC_TIMEOUT_S:-5}" tbl in out rc usd="" why=""
  HC_COST_USD=""; HC_COST_TOKEN=""
  [ -n "$bin" ] || [ -z "$root" ] || bin="$root/harness-core/bin/hc.mjs"
  # Fallback 5 s, the default of settings row lib.harness-core.hc_timeout_s (1..60).
  case "$to" in ''|*[!0-9]*) to=5 ;; esac
  { [ "$to" -ge 1 ] && [ "$to" -le 60 ]; } || to=5
  tbl=$(_cost_prices_table)
  if ! command -v node >/dev/null 2>&1; then why=no-node
  elif [ -z "$bin" ] || [ ! -r "$bin" ]; then why=no-cli
  elif [ -z "$tbl" ]; then why=no-table
  elif ! in=$(jq -c --arg m "$m" --arg i "$i" --arg o "$o" --arg cr "$cr" --arg cw "$cw" --arg ttl "$ttl" --arg mode "$mode" '
      def n: if . == "" then null else (tonumber? // .) end;
      {model: $m, input_tokens: ($i|n), output_tokens: ($o|n), cache_read_tokens: ($cr|n), cache_write_tokens: ($cw|n),
       cache_ttl: (if $ttl == "" then null else $ttl end), billing_mode: $mode, price: ((.per_token // .)[$m])}' "$tbl" 2>/dev/null) \
      || [ -z "$in" ]; then why=no-table
  else
    if command -v timeout >/dev/null 2>&1; then out=$(printf '%s' "$in" | timeout "$to" node "$bin" cost-row 2>/dev/null); rc=$?
    else out=$(printf '%s' "$in" | node "$bin" cost-row 2>/dev/null); rc=$?; fi
    if [ "$rc" = 0 ]; then
      usd=$(printf '%s' "$out" | jq -r '.cost_usd | strings' 2>/dev/null)
      [[ "$usd" =~ ^[0-9]+\.[0-9]{6}$ ]] || { usd=""; why=bad-output; }
    # "No price row" is an answer when the shell found none either.
    elif [ "$rc" = 2 ] && [ -z "$sh" ] && printf '%s' "$out" | jq -e '.field == "price"' >/dev/null 2>&1; then :
    else why="rc=$rc"; fi
  fi
  if [ -z "$why" ]; then
    HC_COST_USD="$usd"; HC_COST_TOKEN=$(hc_shadow_token cost "$sh" "$usd")
    return 0
  fi
  HC_COST_TOKEN="hc_cost:fail:$why"
  if [ "${HC_COST_IMPL:-shell}" = typed ] && [ -n "$root" ]; then
    mkdir -p "$root/logs" 2>/dev/null
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) cost-row typed failed ($why) model=$m; used shell result ${sh:-none}" \
      >> "$root/logs/harness-core.log" 2>/dev/null
  fi
  return 0
}
