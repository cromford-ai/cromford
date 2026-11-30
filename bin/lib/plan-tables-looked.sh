#!/bin/bash
# bin/lib/plan-tables-looked.sh — a plan that adds a table or a model carries a
# `## Tables looked at` list, or the plan gate refuses it (BH-9925, the SCHEMA
# AND HOT FILES law in prompts/iron-laws.d/20261124-schema-shape.md).
# Sourced, never executed: functions only, no output at source time.
#
# WHY. Each build adds a table because a new table cannot break what exists.
# The law asks a plan to list the existing tables it looked at for the same
# kind of fact, and why none fits. Text in a prompt alone is not a check: this
# lib makes the list a gate on the plan.
#
# WHAT TRIGGERS (does the plan add a table?). Line by line:
#   (a) `create table` (any case, in a fence or not). `create temp table`,
#       `create temporary table` and `create virtual table` do not match.
#   (b) a Prisma model line `model Name {` (in a fence or not).
#   (c) outside a fence: `new <db-word> table|model` (db-word: database, db,
#       d1, sql, postgres, prisma, sqlite) or `new model`, unless the text
#       before it on the line has the word no, not, never or without.
#   Lines under these headings are skipped (they name tables as data, not as
#   work): Tables looked at, Out of scope, Sibling claims, Spec changes from
#   comments, Remaining slices, Requirements coverage. A section ends at the
#   next heading of the same or a higher level.
# WHAT SATISFIES. A heading (any level, outside a fence) whose text starts with
#   "Tables looked at" (any case), with at least one list item (`- `, `* `,
#   `+ `, `1. `, `1) `) or one table body row (not a `|---|` separator, not the
#   header row before it) before the next heading of the same or a higher level.
#
# THE FUNCTIONS
#   tl_conf [project]       sets TL_ENFORCE (0|1) and TL_CONF_WARN
#   tl_plan_adds_table <p>  prints `<line-no>: <line>` of the first trigger; rc 1: none
#   tl_plan_check <p>       the plan gate (rc 2 = refuse)
#
# THE KNOB (catalog/lanes.d/_lib.tables-looked-at.json, id tables-looked-at,
# env PLAN_TABLES_LOOKED_AT_ENFORCE), read through lib_env_apply, else the env,
# else TL_DEFAULT_ENFORCE below.

TL_DEFAULT_ENFORCE=1

# _tl_scan <plan> <mode> — mode trigger: the first trigger line as
# `<n>: <line>`. mode list: the count of items under `Tables looked at`.
_tl_scan() {
  tr -d '\r' < "$1" | awk -v mode="$2" '
    function htext(s) { sub(/^#+[ \t]*/, "", s); gsub(/[*_`]/, "", s); sub(/[ \t]+$/, "", s); return tolower(s) }
    function skipped(h) {
      return h ~ /^tables looked at/ || h ~ /^out of scope/ || h ~ /^sibling claims/ ||
             h ~ /^spec changes from comments/ || h ~ /^remaining slices/ || h ~ /^requirements coverage/
    }
    { L[NR] = $0 }
    END {
      fence = ""; skip = 0; slvl = 0; tl = 0; tlvl = 0; items = 0
      for (i = 1; i <= NR; i++) {
        line = L[i]; t = line; sub(/^[ \t]*/, "", t); m = substr(t, 1, 3)
        if (m == "```" || m == "~~~") {
          if (fence == "") fence = m; else if (fence == m) fence = ""
          continue
        }
        if (fence == "" && line ~ /^#+[ \t]/) {
          match(line, /^#+/); lvl = RLENGTH; h = htext(line)
          if (skip && lvl <= slvl) skip = 0
          if (tl && lvl <= tlvl) tl = 0
          if (!skip && skipped(h)) { skip = 1; slvl = lvl }
          if (h ~ /^tables looked at/) { tl = 1; tlvl = lvl }
          continue
        }
        if (mode == "list") {
          if (!tl || fence != "") continue
          if (t ~ /^([-*+]|[0-9]+[.)])[ \t]+[^ \t]/) { items++; continue }
          if (t ~ /^\|/) {
            if (t ~ /^\|[ \t:|-]*$/) continue
            n2 = L[i + 1]; sub(/^[ \t]*/, "", n2)
            if (n2 ~ /^\|[ \t:|-]*$/ && n2 ~ /-/) continue
            items++
          }
          continue
        }
        if (skip) continue
        lc = tolower(line); hit = 0
        if (lc ~ /(^|[^a-z0-9_])create[ \t]+table([^a-z0-9_]|$)/) hit = 1
        else if (line ~ /^[ \t]*model[ \t]+[A-Z][A-Za-z0-9_]*[ \t]*\{/) hit = 1
        else if (fence == "" && match(lc, /(^|[^a-z0-9_])new[ \t]+((database|db|d1|sql|postgres|prisma|sqlite)[ \t]+(table|model)|model)([^a-z0-9_]|$)/)) {
          pre = " " substr(lc, 1, RSTART) " "
          gsub(/[^a-z]+/, " ", pre)
          if (pre !~ / (no|not|never|without) /) hit = 1
        }
        if (hit) { print i ": " line; exit }
      }
      if (mode == "list") print items + 0
    }'
}

tl_conf() {
  local p="${1:-${PROJECT:-}}" root e
  root="${HARNESS:-${H:-}}"
  TL_CONF_WARN=""
  e=$(
    if ! command -v lib_env_apply >/dev/null 2>&1 && [ -n "$root" ] && [ -r "$root/bin/lib/lane-gate.sh" ]; then
      # shellcheck source=/dev/null
      . "$root/bin/lib/lane-gate.sh" >/dev/null 2>&1
    fi
    command -v lib_env_apply >/dev/null 2>&1 && lib_env_apply tables-looked-at "$p" >/dev/null 2>&1
    printf '%s' "${PLAN_TABLES_LOOKED_AT_ENFORCE:-}"
  ) || e=""
  case "$(printf '%s' "${e:-$TL_DEFAULT_ENFORCE}" | tr 'A-Z' 'a-z')" in
    0|off|false|no) TL_ENFORCE=0 ;;
    1|on|true|yes) TL_ENFORCE=1 ;;
    *) TL_ENFORCE=1; TL_CONF_WARN="PLAN_TABLES_LOOKED_AT_ENFORCE='$e' is not on/off, so it enforces" ;;
  esac
  return 0
}

tl_plan_adds_table() {
  local plan="${1:-}" out
  [ -n "$plan" ] && [ -f "$plan" ] && [ -r "$plan" ] || return 1
  out=$(_tl_scan "$plan" trigger) || return 1
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

# tl_plan_check <plan> — `PLAN_TABLES_LOOKED_AT: ok|missing|n/a`. rc 2 only
# for a plan that adds a table with no list, with TL_ENFORCE=1. TL_ENFORCE
# unset: tl_conf runs here.
tl_plan_check() {
  local plan="${1:-}" hit n pfx
  if [ -z "$plan" ] || [ ! -f "$plan" ] || [ ! -r "$plan" ]; then echo "PLAN_TABLES_LOOKED_AT: n/a"; return 0; fi
  if ! hit=$(tl_plan_adds_table "$plan"); then echo "PLAN_TABLES_LOOKED_AT: n/a"; return 0; fi
  n=$(_tl_scan "$plan" list) || n=0
  if [ "${n:-0}" -gt 0 ] 2>/dev/null; then echo "PLAN_TABLES_LOOKED_AT: ok"; return 0; fi
  [ -n "${TL_ENFORCE:-}" ] || tl_conf
  [ -n "${TL_CONF_WARN:-}" ] && echo "  NOTE: $TL_CONF_WARN"
  pfx="  UNTRACED: tables looked at — "
  [ "$TL_ENFORCE" = 0 ] && pfx="  NOTE: tables looked at (PLAN_TABLES_LOOKED_AT_ENFORCE=0) — "
  echo "${pfx}the plan adds a table (line ${hit%%:*}) and has no '## Tables looked at' list: add one line per existing table you looked at for the same kind of fact and why none fits, and the area file of each new model"
  if [ "$TL_ENFORCE" = 0 ]; then echo "PLAN_TABLES_LOOKED_AT: missing (not enforced, PLAN_TABLES_LOOKED_AT_ENFORCE=0)"; return 0; fi
  echo "PLAN_TABLES_LOOKED_AT: missing"
  return 2
}
