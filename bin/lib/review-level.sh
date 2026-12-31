#!/bin/bash
# bin/lib/review-level.sh — review strictness scales to user impact (BH-7123).
# Sourced, never executed. The root is ${HARNESS:-${H:-}} or the sibling of
# this file's bin/.
#
# WHY. Every reviewer in the harness was binary: a finding about 2 px of padding
# and a finding about a cross-company read both became REQUEST_CHANGES / BLOCK,
# the same fix round, the same rebuild. Over 2026-09-25..10-16, 545 of 713
# BLOCK findings on project-6 and project-5 were below the bar a real user
# would notice, and 63 of 153 BLOCK verdicts (one rebuild+review+CI round each)
# held nothing that met it (docs/REVIEW_SEVERITY_AUDIT_2026-10-16.html).
#
# WHAT. All of it read from settings rows (see
# worker/jobs/schema.d/202610161737-bh-7123-review-levels.sql and the wave B
# fragments):
#   rl_mode <project>     strict | shadow | levels | cowboy | off
#   rl_prompt_note <p>    the `## Review level` text a lane appends to its prompt
#   rl_cap <file> <p> --approve W --block W [--lens inbuild|prs|lead] [--golive note|stand]
#                         THE DEMOTER. Rewrites the review in place: a finding
#                         tagged BLOCK/HIGH/MEDIUM/... that names no ALWAYS-BLOCK
#                         class (catalog/review-always-block.tsv) and matches no
#                         class ERE becomes `[NOTE demoted ...]`; a NEEDS_HUMAN
#                         ask that is not a go-live step (catalog/review-golive.tsv)
#                         becomes `NOTE not verified here:`; when a demotion left
#                         no BLOCK standing, the final VERDICT line's block word
#                         becomes the approve word. A review in which nothing
#                         was demoted is NOT touched (byte-identical, no marker):
#                         a verdict with no recognisable finding lines is the
#                         model's to make. shadow logs `WOULD` and changes
#                         nothing; strict changes nothing. Idempotent: a file
#                         that carries the `Review level (BH-7123)` line is read,
#                         not rewritten. Prints
#                         `mode=M demoted=K standing=S verdict=V untagged=U[ golive=G]`.
#                         rc 0 rewritten or nothing to do; rc 1 strict/shadow;
#                         rc 2 unreadable file or bad arguments.
#                         `--golive note` (wave B): a GO-LIVE human step is
#                         rewritten to `[HUMAN go-live] <text>` (lead, prs) or
#                         `HUMAN_GOLIVE: <text>` (inbuild), does not stand, and
#                         is counted in golive=G; the hold placers
#                         (bin/lead-review-land.sh lrl_golive_route,
#                         bin/lib/needs-human/classify.sh nh_on_golive) read
#                         those lines and the ticket gets a hold that does not
#                         pause the PR. Default `stand` = wave A: it stands.
#                         `--from N` (BH-11957): line N starts the final round.
#                         Without it the round starts at the last `=== ` line for
#                         lens inbuild, and at line 1 for prs and lead, whose file
#                         is one report: a heading of the report is no round.
#   rl_golive_opt <p>     note | stand, from the row review.golive_gates_merge.
#   rl_judged_mode <file> the mode a report was judged under (wave B).
# THE GRAMMAR GUARD. A keyword net cannot tell "shows the wrong text when the
# agent is Off" (a real bug) from "the Live step reads 'changed'" (a nit); only
# the reviewer can, by its `[BLOCK <class>]` tag. So an untagged BLOCK-word
# line is demoted only when it is known noise (catalog/review-nits.tsv) OR the
# final round carries at least one class tag (the model used the grammar). A
# review that never names a class keeps its untagged BLOCKs: today's behaviour
# minus the known noise, never a silent merge of a real bug. `[NOTE]` alone is
# not grammar evidence: the lead lane wrote `[BLOCK]`/`[NOTE]` long before the
# classes existed. The ALWAYS-BLOCK floor never demotes, in any mode, off
# included: `off` is a merge-gate switch for wave B, and here it reads as levels.
# shellcheck shell=bash

_rl_root() {
  local r="${HARNESS:-${H:-}}"
  [ -n "$r" ] && [ -d "$r/catalog" ] && { printf '%s' "$r"; return 0; }
  r=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." 2>/dev/null && pwd) || return 1
  printf '%s' "$r"
}

# rl_knob <base> <project> <default> <ere> — the row `<base>.<project>`, then
# `<base>`, then the default. A value that does not match <ere> is logged and
# the default is used. rc 2 from setting_get (no row) falls through; rc 1 (an
# outage) is fail-open to the default on purpose: a blip must never tighten or
# loosen a review by itself. REVIEW_LEVEL_<BASE-UPPER-SNAKE> in the env wins
# over everything (tests, a one-off lane run). Memoised per process and key:
# a review of 100 lines must not ask the worker 100 times (bash 3.2 safe: no
# associative arrays, the memo is one variable per key).
rl_knob() {
  local base="$1" p="${2:-}" def="$3" re="${4:-.*}" k v rc envk memo
  envk="REVIEW_LEVEL_$(printf '%s' "${base#review.}" | tr '[:lower:].-' '[:upper:]__')"
  v="${!envk:-}"
  if [ -n "$v" ]; then
    [[ "$v" =~ $re ]] && { printf '%s' "$v"; return 0; }
  fi
  memo="_RL_MEMO_$(printf '%s' "$base|$p|$def" | tr -c 'A-Za-z0-9' '_')"
  if [ -n "${!memo:-}" ]; then printf '%s' "${!memo}"; return 0; fi
  v="$def"
  if command -v setting_get >/dev/null 2>&1; then
    for k in ${p:+"$base.$p"} "$base"; do
      [ "${#k}" -le 64 ] || continue
      rc=0; v=$(setting_get "$k" 2>/dev/null 7>&- 8>&-) || rc=$?
      case "$rc" in
        0) v=$(printf '%s' "$v" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
           if [[ "$v" =~ $re ]]; then break; fi
           echo "review-level: $k reads '$v', not $re; default $def" >&2
           v="$def"; break ;;
        2) v="$def"; continue ;;
        *) v="$def"; break ;;
      esac
    done
  fi
  printf -v "$memo" '%s' "$v"
  printf '%s' "$v"
}

rl_mode() { rl_knob review.mode "${1:-}" levels '^(strict|shadow|levels|cowboy|off)$'; }

# rl_golive_opt [project] -> note | stand: what rl_cap's --golive should read
# (wave B). review.golive_gates_merge (seeded 0; per project
# review.golive_gates_merge.<project>): 0 = a go-live human step is a note the
# hold placers read and the PR merges; 1 = it stands and gates, as in wave A.
rl_golive_opt() {
  case "$(rl_knob review.golive_gates_merge "${1:-}" 0 '^[01]$')" in 1) printf 'stand' ;; *) printf 'note' ;; esac
}

# _rl_catalog_re <file> — the EREs of a catalog joined with |, comments dropped.
_rl_catalog_re() {
  local f="$1" line re="" ere
  [ -r "$f" ] || return 1
  while IFS= read -r line; do
    case "$line" in ''|'#'*) continue ;; esac
    ere=$(printf '%s' "$line" | awk -F'\t' '{print $2}')
    [ -n "$ere" ] || continue
    re="${re:+$re|}$ere"
  done < "$f"
  [ -n "$re" ] || return 1
  printf '%s' "$re"
}
_rl_catalog_classes() {
  local f="$1" line c out=""
  [ -r "$f" ] || return 1
  while IFS= read -r line; do
    case "$line" in ''|'#'*) continue ;; esac
    c=$(printf '%s' "$line" | awk -F'\t' '{print $1}')
    [ -n "$c" ] && out="${out:+$out|}$c"
  done < "$f"
  printf '%s' "$out"
}
# The catalogs are read once per process (rl_catalogs_load) and again only
# when the root changes; the rl_line_* readers below use the loaded values.
# _rl_catalog_kind_re <file> <kind> — the ERE of the rows whose column 1 is
# <kind>, joined with |; with <kind> prefixed `!`, the rows whose column 1 is
# NOT in the |-list after it.
_rl_catalog_kind_re() {
  local f="$1" want="$2" line c ere re="" neg=0
  [ -r "$f" ] || return 1
  case "$want" in '!'*) neg=1; want="${want#!}" ;; esac
  while IFS= read -r line; do
    case "$line" in ''|'#'*) continue ;; esac
    c=$(printf '%s' "$line" | awk -F'\t' '{print $1}')
    ere=$(printf '%s' "$line" | awk -F'\t' '{print $2}')
    [ -n "$c" ] && [ -n "$ere" ] || continue
    if [ "$neg" = 1 ]; then
      case "|$want|" in *"|$c|"*) continue ;; esac
    else
      [ "$c" = "$want" ] || continue
    fi
    re="${re:+$re|}$ere"
  done < "$f"
  [ -n "$re" ] || return 1
  printf '%s' "$re"
}
_RL_LOADED_ROOT=""; _RL_ALWAYS_RE=""; _RL_CLASSES=""; _RL_NIT_RE=""; _RL_GOLIVE_RE=""
_RL_E2E_CTX_RE=""; _RL_E2E_PRE_RE=""; _RL_E2E_EVI_RE=""; _RL_E2E_KEEP_RE=""; _RL_E2E_HEADRED_RE=""; _RL_E2E_RUN_RE=""; _RL_E2E_HARD_RE=""; _RL_E2E_HARD_TAG_RE=""; _RL_E2E_WEAK_RE=""
rl_catalogs_load() {
  local root soft hard; root=$(_rl_root) || return 1
  [ "$_RL_LOADED_ROOT" = "$root" ] && [ -n "$_RL_ALWAYS_RE" ] && return 0
  _RL_ALWAYS_RE=$(_rl_catalog_re "$root/catalog/review-always-block.tsv") || _RL_ALWAYS_RE=""
  _RL_CLASSES=$(_rl_catalog_classes "$root/catalog/review-always-block.tsv") || _RL_CLASSES=""
  _RL_NIT_RE=$(_rl_catalog_re "$root/catalog/review-nits.tsv") || _RL_NIT_RE=""
  _RL_GOLIVE_RE=$(_rl_catalog_re "$root/catalog/review-golive.tsv") || _RL_GOLIVE_RE=""
  # BH-7941: the lead lens's E2E ratchet. Every list empty = the rule is off.
  _RL_E2E_CTX_RE=$(_rl_catalog_kind_re "$root/catalog/review-e2e-ratchet.tsv" e2e-context) || _RL_E2E_CTX_RE=""
  _RL_E2E_PRE_RE=$(_rl_catalog_kind_re "$root/catalog/review-e2e-ratchet.tsv" e2e-preexisting) || _RL_E2E_PRE_RE=""
  _RL_E2E_EVI_RE=$(_rl_catalog_kind_re "$root/catalog/review-e2e-ratchet.tsv" e2e-evidence-form) || _RL_E2E_EVI_RE=""
  _RL_E2E_KEEP_RE=$(_rl_catalog_kind_re "$root/catalog/review-e2e-ratchet.tsv" e2e-keep) || _RL_E2E_KEEP_RE=""
  _RL_E2E_HEADRED_RE=$(_rl_catalog_kind_re "$root/catalog/review-e2e-ratchet.tsv" e2e-head-red) || _RL_E2E_HEADRED_RE=""
  _RL_E2E_RUN_RE=$(_rl_catalog_kind_re "$root/catalog/review-e2e-ratchet.tsv" e2e-names-run) || _RL_E2E_RUN_RE=""
  soft=$(_rl_catalog_kind_re "$root/catalog/review-e2e-ratchet.tsv" e2e-soft-class) || soft=""
  # A weakened test is never excused by "red on main too" (refute review).
  _RL_E2E_WEAK_RE=$(_rl_catalog_kind_re "$root/catalog/review-always-block.tsv" weakened-test) || _RL_E2E_WEAK_RE=""
  _RL_E2E_HARD_RE=""; _RL_E2E_HARD_TAG_RE=""
  # No soft-class row = no guard for the other classes: the rule is off, never
  # a demoter that could reach a tenant leak.
  [ -n "$soft" ] || _RL_E2E_CTX_RE=""
  if [ -n "$soft" ]; then
    _RL_E2E_HARD_RE=$(_rl_catalog_kind_re "$root/catalog/review-always-block.tsv" "!$soft") || _RL_E2E_HARD_RE=""
    hard=$(printf '%s' "$_RL_CLASSES" | tr '|' '\n' | grep -vxE "$soft" | paste -sd'|' -)
    [ -n "$hard" ] && _RL_E2E_HARD_TAG_RE=$(printf '\\[(BLOCK|BLOCKING|BLOCKER)[[:space:]:—-]+(%s)\\]' "$hard")
  fi
  _RL_LOADED_ROOT="$root"
  return 0
}
rl_always_re()      { rl_catalogs_load || return 1; [ -n "$_RL_ALWAYS_RE" ] && printf '%s' "$_RL_ALWAYS_RE"; }
rl_always_classes() { rl_catalogs_load || return 1; printf '%s' "$_RL_CLASSES"; }
rl_nit_re()         { rl_catalogs_load || return 1; [ -n "$_RL_NIT_RE" ] && printf '%s' "$_RL_NIT_RE"; }
rl_golive_re()      { rl_catalogs_load || return 1; [ -n "$_RL_GOLIVE_RE" ] && printf '%s' "$_RL_GOLIVE_RE"; }

# A finding line: a list marker or number, optional bold/bracket, then a
# severity word. `**[HIGH]**`, `- [BLOCK] path`, `1. **BLOCK (speed claim…)**`,
# `[BLOCKING — no dead rows]`, `[blocker]`, `[major]` all match.
RL_FIND_RE='^[[:space:]]*([-*]|[0-9]+[.)])?[[:space:]]*(\*\*)?\[?(BLOCK|BLOCKING|BLOCKER|HIGH|MEDIUM|MAJOR|CRITICAL|LOW|MINOR|NIT)([]:[:space:](—-]|\*\*|$)'
# The words that mean "this stops the merge" to a reader; LOW/MINOR/NIT do not.
RL_BLOCKWORD_RE='\[?(BLOCK|BLOCKING|BLOCKER|HIGH|MEDIUM|MAJOR|CRITICAL)([]:[:space:](—-]|\*\*|$)'
# A class tag: `[BLOCK tenant-leak]`, `[BLOCK: money]`, `[BLOCKER — red-build]`.
_rl_class_tag_re() { local c; c=$(rl_always_classes) || return 1; [ -n "$c" ] || return 1; printf '\\[(BLOCK|BLOCKING|BLOCKER)[[:space:]:—-]+(%s)\\]' "$c"; }

# rl_line_blocks <line> — rc 0 when the finding line stands as a BLOCK: its tag
# names an ALWAYS-BLOCK class, or its text matches a class ERE. Reads come from
# here-strings, never a printf pipe (a grep -q on a pipe races SIGPIPE, BH-6109).
rl_line_blocks() {
  local line="$1" tagre always
  rl_catalogs_load || return 1
  [ -n "$_RL_ALWAYS_RE" ] || return 1
  if tagre=$(_rl_class_tag_re); then grep -qiE "$tagre" <<<"$line" && return 0; fi
  always="$_RL_ALWAYS_RE"
  grep -qiE "$always" <<<"$line"
}
# rl_e2e_ratchet_on [project] — rc 0 when the lead lens's E2E ratchet is on
# (BH-7941). The row review.e2e_ratchet[.<project>], default 1; env
# REVIEW_LEVEL_E2E_RATCHET wins. 0 turns off the demotion here and the
# `## Main E2E` read in bin/lib/e2e-main-baseline.sh.
rl_e2e_ratchet_on() { [ "$(rl_knob review.e2e_ratchet "${1:-}" 1 '^[01]$')" = 1 ]; }

# _rl_e2e_list <e2e-file> <heading-prefix> — the spec paths (the id up to the
# first ` › `) under one list of the `## Main E2E` body that
# bin/lib/e2e-main-baseline.sh emb_section writes, one per line.
_rl_e2e_list() {
  [ -n "$1" ] && [ -r "$1" ] || return 0
  awk -v h="$2" 'index($0, h) == 1 {f=1; next} f && /^  - / {sub(/^  - /, ""); sub(/ › .*$/, ""); print; next} {f=0}' "$1"
}
# _rl_e2e_path_in <token> <paths> — rc 0 when the spec path a finding names
# is one of <paths> (equal, or one ends with `/` + the other: a model writes
# e2e/a.spec.ts where Playwright prints a.spec.ts under its testDir).
_rl_e2e_path_in() {
  local t="$1" q
  while IFS= read -r q; do
    [ -n "$q" ] || continue
    if [ "$t" = "$q" ] || [[ "$t" == */"$q" ]] || [[ "$q" == */"$t" ]]; then return 0; fi
  done <<<"$2"
  return 1
}
# _rl_e2e_specs <text> — the spec file paths a finding names, one per line.
_rl_e2e_specs() { grep -oE '[A-Za-z0-9_.@/-]*[A-Za-z0-9_-]\.(spec|test|e2e)\.[cm]?[jt]sx?' <<<"$1" | LC_ALL=C sort -u; }
# _rl_e2e_all_preexisting <text> <e2e-file> — rc 0 only when the finding names
# at least one spec file, and every spec file it names is in the measured
# `pre-existing` list and in no `regression` list. The model's sentence is not
# the proof; main's run is. No file, no lists or no spec name = rc 1.
_rl_e2e_all_preexisting() {
  local specs pre reg t
  specs=$(_rl_e2e_specs "$1"); [ -n "$specs" ] || return 1
  pre=$(_rl_e2e_list "$2" 'pre-existing (red on main and head):'); [ -n "$pre" ] || return 1
  reg=$(_rl_e2e_list "$2" 'regression (red on head, not on main):')
  while IFS= read -r t; do
    _rl_e2e_path_in "$t" "$pre" || return 1
    if [ -n "$reg" ] && _rl_e2e_path_in "$t" "$reg"; then return 1; fi
  done <<<"$specs"
  return 0
}
# _rl_e2e_names_regression <text> <e2e-file> — rc 0 when the finding names a
# spec file in the measured `regression` list.
_rl_e2e_names_regression() {
  local specs reg t
  specs=$(_rl_e2e_specs "$1"); [ -n "$specs" ] || return 1
  reg=$(_rl_e2e_list "$2" 'regression (red on head, not on main):'); [ -n "$reg" ] || return 1
  while IFS= read -r t; do _rl_e2e_path_in "$t" "$reg" && return 0; done <<<"$specs"
  return 1
}
# rl_line_e2e_ratchet <line> [e2e-file] — BH-7941, the lead lens's E2E
# ratchet. Prints `preexisting` (an E2E failure that is red on main too) or
# `evidence` (an ask for "N full runs" or a per-spec table), rc 0; rc 1 = not
# this rule, the line goes on to the ALWAYS-BLOCK floor. The keep list is read
# on the text after the severity tag (so `[BLOCK weakened-test]` itself is not
# a "weaken"); a tag or text of a class outside e2e-soft-class keeps the line.
# `preexisting` needs more than the line's words: every spec file the line
# names must be in the `pre-existing` list of <e2e-file> (the `## Main E2E`
# body, measured from main's run), none in `regression`, and the line must not
# be a weakened test. `evidence` stands when the line names a regression spec,
# when its text says the head is red (e2e-head-red: the ask for more runs is on
# top of a real failure), when it names a spec file or a run id (e2e-names-run),
# when it carries a `core-flow-broken` tag, or when its text without the ask
# is a weakened test (the weakened-test row of review-always-block.tsv).
rl_line_e2e_ratchet() {
  local line="$1" ef="${2:-}" text stripped
  rl_catalogs_load || return 1
  [ -n "$_RL_E2E_CTX_RE" ] || return 1
  grep -qiE "$_RL_E2E_CTX_RE" <<<"$line" || return 1
  if [ -n "$_RL_E2E_HARD_TAG_RE" ] && grep -qiE "$_RL_E2E_HARD_TAG_RE" <<<"$line"; then return 1; fi
  text=$(sed -E 's/^[[:space:]]*([-*]|[0-9]+[.)])?[[:space:]]*(\*\*)?\[[^]]*\](\*\*)?//' <<<"$line")
  if [ -n "$_RL_E2E_HARD_RE" ] && grep -qiE "$_RL_E2E_HARD_RE" <<<"$text"; then return 1; fi
  if [ -n "$_RL_E2E_KEEP_RE" ] && grep -qiE "$_RL_E2E_KEEP_RE" <<<"$text"; then return 1; fi
  if [ -n "$_RL_E2E_PRE_RE" ] && grep -qiE "$_RL_E2E_PRE_RE" <<<"$text"; then
    grep -qiE '\[(BLOCK|BLOCKING|BLOCKER)[[:space:]:—-]+weakened-test\]' <<<"$line" && return 1
    if [ -n "$_RL_E2E_WEAK_RE" ] && grep -qiE "$_RL_E2E_WEAK_RE" <<<"$text"; then return 1; fi
    _rl_e2e_all_preexisting "$text" "$ef" || return 1
    printf 'preexisting'; return 0
  fi
  if [ -n "$_RL_E2E_EVI_RE" ] && grep -qiE "$_RL_E2E_EVI_RE" <<<"$text"; then
    grep -qiE '\[(BLOCK|BLOCKING|BLOCKER)[[:space:]:—-]+core-flow-broken\]' <<<"$line" && return 1
    # A weakened test under the ask stands (third lead review of #8142). The
    # ask is cut out first, so a bare ask with a weakened-test tag still demotes.
    stripped=$(sed -E "s/($_RL_E2E_EVI_RE)//Ig" <<<"$text")
    if [ -n "$_RL_E2E_WEAK_RE" ] && grep -qiE "$_RL_E2E_WEAK_RE" <<<"$stripped"; then return 1; fi
    if [ -n "$_RL_E2E_HEADRED_RE" ] && grep -qiE "$_RL_E2E_HEADRED_RE" <<<"$text"; then return 1; fi
    # An ask that names a spec file or a run is about one concrete result:
    # it stands, whatever words report that result (timed out, errored, ...).
    # Only a bare ask ("no per-spec table") is a demotable evidence nit.
    [ -n "$(_rl_e2e_specs "$text")" ] && return 1
    if [ -n "$_RL_E2E_RUN_RE" ] && grep -qiE "$_RL_E2E_RUN_RE" <<<"$text"; then return 1; fi
    _rl_e2e_names_regression "$text" "$ef" && return 1
    printf 'evidence'; return 0
  fi
  return 1
}
# _rl_e2e_rewrite <line> <why> — the first severity tag becomes
# `[NOTE demoted from <tag>, e2e ratchet (BH-7941): <why>]`; an unbracketed
# `BLOCK (x)` becomes `NOTE demoted from BLOCK, e2e ratchet (BH-7941): <why>; (x)`.
_rl_e2e_rewrite() {
  local line="$1" why="$2" out
  out=$(sed -E "s/^([[:space:]]*([-*]|[0-9]+[.)])?[[:space:]]*(\*\*)?)\[(BLOCKING|BLOCKER|BLOCK|HIGH|MEDIUM|MAJOR|CRITICAL)([^]]*)\]/\1[NOTE demoted from \4\5, e2e ratchet (BH-7941): $why]/I" <<<"$line")
  [ "$out" = "$line" ] && out=$(sed -E "s/^([[:space:]]*([-*]|[0-9]+[.)])?[[:space:]]*(\*\*)?)(BLOCKING|BLOCKER|BLOCK|HIGH|MEDIUM|MAJOR|CRITICAL)/\1NOTE demoted from \4, e2e ratchet (BH-7941): $why;/I" <<<"$line")
  printf '%s\n' "$out"
}
# rl_line_golive <line> — rc 0 when a human ask is a go-live step.
rl_line_golive() { rl_catalogs_load || return 1; [ -n "$_RL_GOLIVE_RE" ] || return 1; grep -qiE "$_RL_GOLIVE_RE" <<<"$1"; }
# rl_line_nit <line> — rc 0 when the finding is known review noise.
rl_line_nit()    { rl_catalogs_load || return 1; [ -n "$_RL_NIT_RE" ] || return 1; grep -qiE "$_RL_NIT_RE" <<<"$1"; }

# _rl_golive_rewrite <line> <lens> — the go-live human step as the line the hold
# placers read: `HUMAN_GOLIVE: <text>` on its own line for the in-build lens
# (bin/lib/needs-human/classify.sh nh_on_golive), `[HUMAN go-live] <text>` for
# the lead and PR lenses (bin/lead-review-land.sh lrl_golive_route).
_rl_golive_rewrite() {
  local line="$1" lens="$2" text
  if grep -qE '^[[:space:]]*NEEDS_HUMAN:' <<<"$line"; then
    text=$(sed -E 's/^[[:space:]]*NEEDS_HUMAN:[[:space:]]*//' <<<"$line")
    if [ "$lens" = inbuild ]; then printf 'HUMAN_GOLIVE: %s\n' "$text"
    else printf '[HUMAN go-live] %s\n' "$text"; fi
    return 0
  fi
  if [ "$lens" = inbuild ]; then
    text=$(sed -E 's/^[[:space:]]*([-*]|[0-9]+[.)])?[[:space:]]*(\*\*)?\[BLOCK needs-human\][[:space:]]*//I' <<<"$line")
    printf 'HUMAN_GOLIVE: %s\n' "$text"
  else
    sed -E 's/\[BLOCK needs-human\]/[HUMAN go-live]/I' <<<"$line"
  fi
}

# rl_prompt_note <project> — the `## Review level` section for a prompt.
rl_prompt_note() {
  local p="${1:-}" mode ms pct flows
  mode=$(rl_mode "$p")
  ms=$(rl_knob review.perf_block_ms "$p" 300 '^[0-9]{1,6}$')
  pct=$(rl_knob review.perf_block_stmt_pct "$p" 20 '^[0-9]{1,3}$')
  flows=$(rl_knob review.core_flows "$p" "" '.*')
  printf '\n## Review level (BH-7123)\nmode: %s. Tag every finding [BLOCK <class>] (class from the ALWAYS-BLOCK list in the REVIEW LEVELS rule) or [NOTE]; a review whose findings are all [NOTE] approves. Speed: [BLOCK perf-at-scale] only for a measured regression on a key screen over %s ms or over %s%% more DB statements, or for an unbounded or unindexed read that this diff adds or changes on a table the plan expects past 100k rows. A BLOCK also on a perf ticket. Core flows of this project%s: %s.\n' \
    "$mode" "$ms" "$pct" "${p:+ ($p)}" "${flows:-none listed; review at smoke level}"
}

# rl_judged_mode <report> — the mode a lead report or a posted review was judged
# under: the report header `- review level (BH-7123): mode <m>` (also `mode=<m>`),
# the body marker `Review level (BH-7123): mode <m>,` or the review-prs footer
# `Review level (BH-7123): mode <m>`. No marker = strict (the pre-levels
# behaviour); unreadable = strict, rc 1.
rl_judged_mode() {
  local f="${1:-}" m=""
  if [ -z "$f" ] || [ ! -r "$f" ]; then printf 'strict'; return 1; fi
  m=$(sed -nE 's/^- review level \(BH-7123\): mode[= ]([a-z]+)([ ,;.].*)?$/\1/p' "$f" 2>/dev/null | tail -1)
  [ -n "$m" ] || m=$(sed -nE 's/^Review level \(BH-7123\): mode ([a-z]+),.*/\1/p' "$f" 2>/dev/null | tail -1)
  [ -n "$m" ] || m=$(sed -nE 's/.*Review level \(BH-7123\): mode ([a-z]+)([ ,;.].*)?$/\1/p' "$f" 2>/dev/null | tail -1)
  case "$m" in strict|shadow|levels|cowboy|off) ;; *) m=strict ;; esac
  printf '%s' "$m"
}

# _rl_last_verdict_ln <file> <words-ere> — the line number of the LAST anchored
# verdict line (bin/lib/verdict-parse.sh's anchor: label at line start, optional
# markdown bold/heading, optional colon, then the word).
_rl_last_verdict_ln() {
  grep -niE "^[[:space:]]*(#+[[:space:]]*)?(\*\*)?verdict(\*\*)?:?[[:space:]]*(\*\*)?($2)(\*\*)?[[:space:]]*$" "$1" 2>/dev/null | tail -1 | cut -d: -f1
}
# _rl_final_start <file> — the first line of the final round (after the last
# `=== ` header review.sh writes before a merged re-review), else 0.
_rl_final_start() {
  local n; n=$(grep -n '^=== ' "$1" 2>/dev/null | tail -1 | cut -d: -f1)
  printf '%s' "${n:-0}"
}

# rl_cap <file> <project> --approve WORD --block WORD [--lens inbuild|prs|lead] [--golive note|stand] [--e2e FILE]
# --e2e: the `## Main E2E` body of this review (lens lead, BH-7941); without it
# no pre-existing E2E finding is demoted.
rl_cap() {
  local f="${1:-}" p="${2:-}" aw="" bw="" lens="inbuild" golive="stand" mode start n k=0 s=0 u=0 g=0 line newl vln vword marker tmp tagre grammar=0 final gsum ekind eon="" e2ef="" from=""
  shift 2 2>/dev/null || true
  while [ $# -gt 0 ]; do
    case "$1" in
      --approve) aw="${2:-}"; shift 2 ;;
      --block) bw="${2:-}"; shift 2 ;;
      --lens) lens="${2:-inbuild}"; shift 2 ;;
      --golive) case "${2:-}" in note) golive=note ;; *) golive=stand ;; esac; shift 2 ;;
      --e2e) e2ef="${2:-}"; shift 2 ;;
      --from) from="${2:-}"; shift 2 ;;
      *) shift ;;
    esac
  done
  [ -n "$f" ] && [ -r "$f" ] && [ -n "$aw" ] && [ -n "$bw" ] || return 2
  mode=$(rl_mode "$p")
  if grep -q '^Review level (BH-7123):' "$f" 2>/dev/null; then
    # Already capped: answer from the marker line, change nothing. The untagged
    # and go-live counts ride the marker's optional tail sentences.
    local mk ut gl
    mk=$(grep '^Review level (BH-7123):' "$f" | tail -1)
    ut=$(sed -nE 's/.* ([0-9]+) untagged finding\(s\) kept.*/\1/p' <<<"$mk"); ut="${ut:-0}"
    gl=$(sed -nE 's/.* ([0-9]+) go-live step\(s\) routed.*/\1/p' <<<"$mk")
    sed -nE 's/^Review level \(BH-7123\): mode ([a-z]+), ([0-9]+) finding\(s\) demoted to NOTE, ([0-9]+) BLOCK stands; verdict ([A-Za-z_-]+)\..*/mode=\1 demoted=\2 standing=\3 verdict=\4/p' <<<"$mk" | tr -d '\n'
    printf ' untagged=%s%s\n' "$ut" "${gl:+ golive=$gl}"
    return 0
  fi
  case "$mode" in strict) printf 'mode=strict demoted=0 standing=0 verdict=unchanged untagged=0\n'; return 1 ;; esac
  rl_catalogs_load || return 2
  if [[ "$from" =~ ^[1-9][0-9]*$ ]]; then start=$((from - 1))
  elif [ "$lens" = inbuild ]; then start=$(_rl_final_start "$f")
  else start=0; fi
  vln=$(_rl_last_verdict_ln "$f" "$aw|$bw")
  vword=""
  [ -n "$vln" ] && vword=$(sed -n "${vln}p" "$f" | grep -oiE "($aw|$bw)" | tail -1 | tr '[:lower:]' '[:upper:]')
  # The grammar guard: a class tag anywhere in the final round.
  final=$(tail -n +"$((start+1))" "$f")
  if tagre=$(_rl_class_tag_re) && grep -qiE "$tagre" <<<"$final"; then grammar=1; fi
  tmp=$(mktemp "${TMPDIR:-/tmp}/rl-cap.XXXXXX") || return 2
  n=0
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n+1))
    if [ "$n" -le "$start" ] || { [ -n "$vln" ] && [ "$n" -ge "$vln" ]; }; then
      printf '%s\n' "$line" >> "$tmp"; continue
    fi
    # A go-live human ask: under --golive stand it stands (and keeps its
    # NEEDS_HUMAN: line for the hold); under --golive note (wave B) it is
    # rewritten for the hold placers, counted in golive=G, and gates nothing.
    if grep -qE '^[[:space:]]*NEEDS_HUMAN:[[:space:]]*[^[:space:]]' <<<"$line"; then
      if rl_line_golive "$line"; then
        if [ "$golive" = note ]; then g=$((g+1)); _rl_golive_rewrite "$line" "$lens" >> "$tmp"
        else s=$((s+1)); printf '%s\n' "$line" >> "$tmp"; fi
      else k=$((k+1)); sed -E 's/^([[:space:]]*)NEEDS_HUMAN:[[:space:]]*/\1NOTE not verified here (demoted, BH-7123): /' <<<"$line" >> "$tmp"
      fi
      continue
    fi
    if grep -qiE "$RL_FIND_RE" <<<"$line"; then
      if grep -qiE "\[BLOCK needs-human\]" <<<"$line"; then
        if rl_line_golive "$line"; then
          if [ "$golive" = note ]; then g=$((g+1)); _rl_golive_rewrite "$line" "$lens" >> "$tmp"
          else s=$((s+1)); printf '%s\n' "$line" >> "$tmp"; fi
        else k=$((k+1)); sed -E 's/\[BLOCK needs-human\]/[NOTE not verified here, demoted from BLOCK needs-human]/' <<<"$line" >> "$tmp"
        fi
        continue
      fi
      # BH-7941, lens lead: E2E is a ratchet. A failure that main's measured
      # run (--e2e) shows red on main too, or an ask for "N full runs" / a per-spec table, is a NOTE
      # before the floor below; a regression or another class is not (the
      # keep list in catalog/review-e2e-ratchet.tsv). The knob is read once
      # per call, on the first E2E line (eon).
      if [ "$lens" = lead ] && grep -qiE "^[[:space:]]*([-*]|[0-9]+[.)])?[[:space:]]*(\*\*)?$RL_BLOCKWORD_RE" <<<"$line" \
         && ekind=$(rl_line_e2e_ratchet "$line" "$e2ef") \
         && { [ -n "$eon" ] || { rl_e2e_ratchet_on "$p" && eon=1 || eon=0; }; [ "$eon" = 1 ]; }; then
        k=$((k+1))
        case "$ekind" in
          preexisting) _rl_e2e_rewrite "$line" 'pre-existing on main; follow-up' >> "$tmp" ;;
          *) _rl_e2e_rewrite "$line" 'one full E2E run is enough evidence' >> "$tmp" ;;
        esac
        continue
      fi
      # A finding on the ALWAYS-BLOCK floor stands whatever its tag: a tenant
      # leak the model called [LOW] (project-6#289) keeps the verdict BLOCK.
      if rl_line_blocks "$line"; then
        s=$((s+1)); printf '%s\n' "$line" >> "$tmp"; continue
      fi
      if grep -qiE "^[[:space:]]*([-*]|[0-9]+[.)])?[[:space:]]*(\*\*)?$RL_BLOCKWORD_RE" <<<"$line"; then
        if [ "$grammar" = 0 ] && ! rl_line_nit "$line"; then
          # Untagged, not known noise, and the model never used a class tag:
          # it stands, and is counted so the log shows how often this happens.
          s=$((s+1)); u=$((u+1)); printf '%s\n' "$line" >> "$tmp"; continue
        fi
        k=$((k+1))
        # Rewrite the first severity tag: `[HIGH]` -> `[NOTE demoted from HIGH]`,
        # `BLOCK (x)` -> `NOTE demoted from BLOCK (x)`, `[BLOCK — no dead rows]`
        # -> `[NOTE demoted from BLOCK — no dead rows]`.
        newl=$(sed -E 's/^([[:space:]]*([-*]|[0-9]+[.)])?[[:space:]]*(\*\*)?\[?)(BLOCKING|BLOCKER|BLOCK|HIGH|MEDIUM|MAJOR|CRITICAL)/\1NOTE demoted from \4/I' <<<"$line")
        printf '%s\n' "$newl" >> "$tmp"
        continue
      fi
    fi
    printf '%s\n' "$line" >> "$tmp"
  done < "$f"
  gsum=""; [ "$g" = 0 ] || gsum=" golive=$g"
  if [ "$k" = 0 ] && [ "$g" = 0 ]; then
    # Nothing to demote or route: the file is the model's answer, byte for byte.
    rm -f "$tmp"
    printf 'mode=%s demoted=0 standing=%s verdict=%s untagged=%s\n' "$mode" "$s" "${vword:-unknown}" "$u"
    return 0
  fi
  if [ "$mode" = shadow ]; then
    rm -f "$tmp"
    echo "review-level: WOULD demote $k finding(s), $s standing, verdict ${vword:-unknown}$([ "$s" = 0 ] && [ "$vword" = "$bw" ] && printf ' -> %s' "$aw")${gsum:+,$gsum} (shadow, $lens)" >&2
    printf 'mode=shadow demoted=%s standing=%s verdict=%s untagged=%s%s\n' "$k" "$s" "${vword:-unknown}" "$u" "$gsum"
    return 1
  fi
  if [ "$s" = 0 ] && [ -n "$vln" ] && [ "$vword" = "$bw" ]; then
    # The final VERDICT line's block word becomes the approve word, case kept
    # upper. Nothing else on the line changes.
    sed -i.rlbak -E "${vln}s/$bw/$aw/" "$tmp" 2>/dev/null || sed -i '' -E "${vln}s/$bw/$aw/" "$tmp"
    rm -f "$tmp.rlbak"
    vword="$aw"
  fi
  marker="Review level (BH-7123): mode $mode, $k finding(s) demoted to NOTE, $s BLOCK stands; verdict ${vword:-unknown}."
  [ "$u" = 0 ] || marker="$marker $u untagged finding(s) kept (grammar not used)."
  [ "$g" = 0 ] || marker="$marker $g go-live step(s) routed to the ticket."
  if [ -n "$vln" ]; then
    # The marker sits right above the verdict block (TIER:/VERDICT:), never after it.
    awk -v ln="$vln" -v m="$marker" 'NR==ln{ if (prev !~ /^[[:space:]]*TIER/) print m } {print; prev=$0}' "$tmp" > "$tmp.2" && mv -f "$tmp.2" "$tmp"
    if ! grep -qF "$marker" "$tmp"; then
      awk -v ln="$((vln-1))" -v m="$marker" 'NR==ln{print m} {print}' "$tmp" > "$tmp.2" && mv -f "$tmp.2" "$tmp"
    fi
  else
    printf '%s\n' "$marker" >> "$tmp"
  fi
  cat "$tmp" > "$f" && rm -f "$tmp" || { rm -f "$tmp"; return 2; }
  printf 'mode=%s demoted=%s standing=%s verdict=%s untagged=%s%s\n' "$mode" "$k" "$s" "${vword:-unknown}" "$u" "$gsum"
  return 0
}
