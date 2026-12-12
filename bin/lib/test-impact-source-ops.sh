#!/bin/bash
# bin/lib/test-impact-source-ops.sh — ONLY THE SOURCE COMMANDS OF A SOURCE LINE
# GIVE EDGES (BH-11715, slice C0).
#
# Sourced by bin/test-impact.sh (the hook in ti_source_edges), and its awk text
# by bin/lib/test-impact-dir-rows.sh (tdr_edges), never run.
#
# ti_source_edges reads every `.` / `source` line under bin cron fly checks
# guardrails and makes an edge from each path token on the line. Before this
# lib a token in the ERROR TEXT of the line made an edge too:
#
#   . "$H/bin/lib/$_l" || { echo "board-conformance: cannot load bin/lib/$_l" >&2; exit 2; }
#   . "$H/bin/lib/lead-reviews.sh" || { echo "no lead-reviews client under $H/bin/lib" >&2; exit 1; }
#
# `bin/lib/` in the echo is a directory edge to the whole of bin/lib/. On
# edccea772, 43 scripts had a closed edge to bin/lib/ (bin/fly-pool.sh and
# bin/lib/rb/plan.sh among them; this rule and the three literal loaders took
# it to 0), and `select --why` for one bin/lib/ file picked about 850 suites
# outside the always set (848 for bin/lib/additive-overlap.sh, 301 after).
#
# NOT UNDER 100: THE REST IS THE SUITES' OWN DIRECTORY ROWS (#11743). Measured
# with `select --why --changed`, always rows removed, no base. Columns: base
# edccea772, this lib on, and this lib with TI_SOURCE_OPS=0:
#   bin/lib/additive-overlap.sh        848  301  302
#   bin/lib/daily-digest-hot-files.sh  840  285  286
#   bin/lib/claude-cli-pin.sh          851  303  304
# The literal loaders (T2) remove most of the reach. This rule removes 1 suite
# more. Only 3 scripts source additive-overlap.sh. 35 of the 301 reach it
# through those scripts. The other 266 keep a whole `bin/` (208) or `bin/lib/`
# (81) row of their own, from a `"$DIR/bin/$s"`-style copy that BH-8050 cannot
# bind, or from a `cp -r` of the whole tree. ti_build_map gives such a row
# the closed edges of every member file. Neither this rule nor the hub lazy
# loads (C1) change that.
#
# THE RULE (tso_ops). The line is walked once. Single quotes, double quotes
# (with `\` escapes), `$(...)`, `$((...))` and `${...}` are tracked, with
# nesting. At the top level, outside every quote and substitution, the line is
# split on `||`, `&&`, `;`, `|` and `&` (not the `&` of a `>&2`, `2>&1` or
# `&>` redirect), and it stops at a `#` that starts the line or follows a
# blank. Each segment loses its leading blanks and the words or characters
# `{`, `(`, `!`, `then`, `else`, `do`. A segment is KEPT when it then starts
# with `. ` or `source ` (a blank or a tab after). The kept segments are joined
# with one space; a line with none gives the empty string.
#
# The rule only removes text, so the edges with it on are a subset of the
# edges with it off. It does not resolve variables: `. "$h/bin/lib/$1"` still
# gives the bin/lib/ edge (bin/lib/pool-push-rejected.sh names its files in a
# literal list for that reason, BH-11715 T2).
#
# NOT PASSED TO THE RULE (the caller decides): a `shellcheck source=` line (a
# comment directive) and the BH-6293 `mm_load` line.
#
# KNOB: env TI_SOURCE_OPS. Unset, empty or 1 is on (BH-7033: a reach wave
# ships on, the knob is the rollback). 0 is off. Any other value is off and
# logs one `source-ops: off (TI_SOURCE_OPS=<v>)` line on stderr. ti_inputs
# (the suite fingerprint) always builds with 0. A switch, not a limit, so no
# settings row (the same as TI_DIR_ROWS and TI_FN_REACH).
#
# LOG: a lib that does not load is one `source-ops: fallback (lib failed)`
# line from the hook, and the edges are today's.
#
# No set -e. The awk is LC_ALL=C-safe and mawk-safe (no regex intervals, no
# ternary on an element being created).

# tso_enabled — rc 0 when the knob is on; logs the off line for an odd value.
tso_enabled() {
  case "${TI_SOURCE_OPS-}" in
    ''|1) return 0 ;;
    0) return 1 ;;
    *) echo "source-ops: off (TI_SOURCE_OPS=$TI_SOURCE_OPS)" >&2; return 1 ;;
  esac
}

# The identity: the rule off.
# shellcheck disable=SC2034  # read by bin/test-impact.sh and the dir-rows lib
TSO_AWK_OFF='
function tso_ops(s) { return s }
'

# shellcheck disable=SC2034  # read by bin/test-impact.sh and the dir-rows lib
TSO_AWK='
function tso_keep(seg,   go) {
  go = 1
  while (go) {
    go = 0
    sub(/^[ \t]+/, "", seg)
    if (seg ~ /^[{(!]/) { seg = substr(seg, 2); go = 1 }
    else if (seg ~ /^(then|else|do)[ \t]/) { sub(/^[a-z]+/, "", seg); go = 1 }
  }
  if (seg ~ /^(\.|source)[ \t]/) return seg
  return ""
}
function tso_flush(seg,   k) {
  k = tso_keep(seg)
  if (k == "") return
  if (TSO_OUT_ == "") TSO_OUT_ = k
  else TSO_OUT_ = TSO_OUT_ " " k
}
function tso_ops(s,   n, i, c, nx, pv, k, top, seg, j, ctx) {
  TSO_OUT_ = ""; seg = ""; k = 0; ctx[0] = "T"; pv = ""
  n = length(s)
  for (i = 1; i <= n; i++) {
    c = substr(s, i, 1); nx = substr(s, i + 1, 1)
    top = ctx[k]
    if (top == "D") {
      if (c == "\\") { seg = seg c nx; i++; pv = nx; continue }
      if (c == "\"") { k--; seg = seg c; pv = c; continue }
      if (c == "$" && nx == "(") { k++; ctx[k] = "P"; seg = seg "$("; i++; pv = "("; continue }
      if (c == "$" && nx == "{") { k++; ctx[k] = "B"; seg = seg "${"; i++; pv = "{"; continue }
      seg = seg c; pv = c; continue
    }
    if (c == "\\") { seg = seg c nx; i++; pv = nx; continue }
    if (c == "\047") {
      j = index(substr(s, i + 1), "\047")
      if (j == 0) { seg = seg substr(s, i); i = n; continue }
      seg = seg substr(s, i, j + 1); i += j; pv = "\047"; continue
    }
    if (c == "\"") { k++; ctx[k] = "D"; seg = seg c; pv = c; continue }
    if (c == "$" && nx == "(") { k++; ctx[k] = "P"; seg = seg "$("; i++; pv = "("; continue }
    if (c == "$" && nx == "{") { k++; ctx[k] = "B"; seg = seg "${"; i++; pv = "{"; continue }
    if (top == "P") {
      if (c == "(") { k++; ctx[k] = "P" }
      else if (c == ")") k--
      seg = seg c; pv = c; continue
    }
    if (top == "B") {
      if (c == "}") k--
      seg = seg c; pv = c; continue
    }
    # the top level
    if (c == "#" && (i == 1 || pv == " " || pv == "\t")) break
    if (c == "&" && (pv == ">" || pv == "<" || nx == ">")) { seg = seg c; pv = c; continue }
    if (c == "|" || c == "&" || c == ";") {
      tso_flush(seg); seg = ""
      if (nx == c || (c == "|" && nx == "&")) i++
      pv = " "; continue
    }
    seg = seg c; pv = c
  }
  tso_flush(seg)
  return TSO_OUT_
}
'
