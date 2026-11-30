#!/bin/bash
# bin/lib/pool-cap-forward.sh — a soft-capped round with no new work goes
# forward, not round again (BH-9778). Sourced, never executed, by three callers:
#
#   machine, at the cap   bin/lib/pool-stage.sh ps_cap_fire: pcf_progress and
#                         pcf_sig_line put the round's cap signature in brief.md
#   hub, at the reap      config/fly-pool.d/3360-bh-9778-cap-forward.sh
#                         (pool_cap_forward): pcf_parse reads the line back,
#                         pcf_decide says forward or offer
#   machine, next round   bin/lib/rb/execute.sh: pcf_handover_due skips EXECUTE
#                         when the re-offer's brief starts with the directive
#                         and the adopted head has its tree
#
# Formats and the decision table: docs/notes/2026-11-24-BH-9778-cap-forward.md.
# No function reads a knob: the hub fragment reads POOL_CAP_FORWARD and passes
# it in. Every function returns 0/1 and never exits.
# shellcheck shell=bash

# pcf_progress <wt> <base> <head-before-the-cap-checkpoint> <uptime-s>
#   -> none | new | unknown (one word, rc 0)
# new: the cap checkpoint moved HEAD (the round had uncommitted work), or the
# round's first commit (commit time at or after this machine's boot) has a
# tree other than HEAD's. none: no commit since boot, or that first commit
# already has HEAD's tree. unknown: git could not answer.
pcf_progress() {
  local wt="${1:-}" base="${2:-}" before="${3:-}" up="${4:-}" head htree log now boot ct t first=""
  head=$(git -C "$wt" rev-parse -q --verify HEAD 2>/dev/null) || { echo unknown; return 0; }
  [ -n "$before" ] || { echo unknown; return 0; }
  [ "$head" = "$before" ] || { echo new; return 0; }
  [[ "$up" =~ ^[0-9]+$ ]] || { echo unknown; return 0; }
  htree=$(git -C "$wt" rev-parse -q --verify 'HEAD^{tree}' 2>/dev/null) || { echo unknown; return 0; }
  log=$(git -C "$wt" log --reverse --format='%ct %T' "$base..HEAD" 2>/dev/null) \
    || log=$(git -C "$wt" log --reverse --format='%ct %T' "origin/$base..HEAD" 2>/dev/null) \
    || { echo unknown; return 0; }
  now=${PCF_NOW:-$(date +%s)}
  boot=$(( now - up ))
  while read -r ct t; do
    [[ "$ct" =~ ^[0-9]+$ ]] || continue
    [ "$ct" -ge "$boot" ] && { first="$t"; break; }
  done <<< "$log"
  if [ -z "$first" ] || [ "$first" = "$htree" ]; then echo none; else echo new; fi
}

# pcf_sig_line <stage> <cap-s> <tree> <progress> -> the brief.md line.
pcf_sig_line() {
  printf -- '- cap-signature: stage=%s cap=%s tree=%s progress=%s\n' "${1:-}" "${2:-}" "${3:-}" "${4:-}"
}

# pcf_parse <brief-file> -> "<stage> <cap> <tree> <progress>", rc 0; rc 1 when
# the brief has no well-formed signature line (an older machine, or a line
# with a tree that is not 40 lowercase hex).
pcf_parse() {
  local out
  [ -r "${1:-}" ] || return 1
  out=$(sed -nE 's/^- cap-signature: stage=([a-z][a-z0-9_-]*) cap=([0-9]+) tree=([0-9a-f]{40}) progress=(none|new|unknown)$/\1 \2 \3 \4/p' "$1" 2>/dev/null | head -1)
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

# pcf_decide <stage> <cap> <tree> <progress> <sig-file> [forward-on 1|0]
#   -> "<forward|offer> <alert 0|1> <why>", rc 0
# <sig-file> holds the key's EARLIER rounds (TSV: epoch stage cap tree progress
# after_s alerted). An execute cap goes forward when the round did no new work,
# when its tree is the tree of the round before, or when an earlier round had
# the same stage+cap+tree. Any other stage is offered as today. The alert is
# due on the first repeat of a stage+cap+tree only. forward-on 0 turns every
# forward into an offer; the alert is decided the same way.
pcf_decide() {
  local stage="${1:-}" cap="${2:-}" tree="${3:-}" prog="${4:-}" sf="${5:-}" on="${6:-1}" r act why
  r=$(awk -F'\t' -v s="$stage" -v c="$cap" -v t="$tree" '
        NF >= 7 { last = $4; if ($2 == s && $3 == c && $4 == t) { rep++; if ($7 == 1) al = 1 } }
        END { printf "%d %d %d\n", rep, al, (last == t) }' "$sf" 2>/dev/null) || r="0 0 0"
  [ -n "$r" ] || r="0 0 0"
  local rep al same alert=0
  read -r rep al same <<< "$r"
  [ "$rep" -gt 0 ] && [ "$al" = 0 ] && alert=1
  act=offer
  if [ "$stage" != execute ]; then why="stage-$stage"
  elif [ "$prog" = none ]; then act=forward; why=no-new-work
  elif [ "$rep" -gt 0 ]; then act=forward; why=repeat-signature
  elif [ "$same" = 1 ]; then act=forward; why=same-tree-as-last-round
  elif [ "$prog" = unknown ]; then why=progress-unknown
  else why=new-work
  fi
  if [ "$act" = forward ] && [ "$on" = 0 ]; then act=offer; why="knob-off:$why"; fi
  printf '%s %s %s\n' "$act" "$alert" "$why"
}

_pcf_log() {
  [ -n "${BUILD:-}" ] || return 0
  local st
  if command -v STAMP >/dev/null 2>&1; then st=$(STAMP); else st=$(date -u '+%Y-%m-%d %H:%M:%SZ'); fi
  echo "$st [${PROJECT:-?}/${KEY:-?}] $*" >> "$BUILD/pipeline.log"
}

# pcf_handover_due <brief-file> -> rc 0 when the next machine skips EXECUTE:
# line 1 of the brief is `cap-forward: gate tree=<40-hex>`, HEAD's tree (cwd,
# the build's worktree) is that tree, the branch carries a diff against $BASE,
# and $BUILD/replan-on-branch does not exist. A brief with no directive is
# today's path: rc 1 and no log line. A directive that does not hold: rc 1 and
# one log line with the reason, and EXECUTE runs as today.
pcf_handover_due() {
  local f="${1:-}" l1 t tree why="" drc
  [ -n "$f" ] && [ -s "$f" ] || return 1
  l1=$(head -1 "$f" 2>/dev/null)
  [[ "$l1" =~ ^cap-forward:\ gate\ tree=([0-9a-f]{40})$ ]] || return 1
  t="${BASH_REMATCH[1]}"
  tree=$(git rev-parse -q --verify 'HEAD^{tree}' 2>/dev/null)
  git diff --quiet "${BASE:-}"...HEAD 2>/dev/null; drc=$?
  if [ "$tree" != "$t" ]; then why="the adopted head tree ${tree:0:12} is not the capped tree ${t:0:12}"
  elif [ "$drc" != 1 ]; then why="the branch carries no diff against ${BASE:-?} (git rc $drc)"
  elif [ -e "${BUILD:-/nonexistent}/replan-on-branch" ]; then why="the plan was written again on the branch (replan-on-branch)"
  fi
  if [ -n "$why" ]; then
    _pcf_log "EXECUTE runs: gate hand-over refused (BH-9778) — $why"
    return 1
  fi
  _pcf_log "EXECUTE skipped: gate hand-over from a capped round (BH-9778), tree ${t:0:12}"
  return 0
}
