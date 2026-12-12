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
        NF >= 7 && $2 != "park" { last = $4; if ($2 == s && $3 == c && $4 == t) { rep++; if ($7 == 1) al = 1 } }
        END { printf "%d %d %d\n", rep, al, (last == t) }' "$sf" 2>/dev/null) || r="0 0 0"
  [ -n "$r" ] || r="0 0 0"
  local rep al same alert=0
  read -r rep al same <<< "$r"
  [ "$rep" -gt 0 ] && [ "$al" = 0 ] && alert=1
  act=offer
  if [ "$stage" = gate ]; then act=forward; why=gate-retry
  elif [ "$stage" != execute ]; then why="stage-$stage"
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

# ── THE GATE-ONLY RETRY (BH-11583, slice 2a) ─────────────────────────────────
# A pre-PR gate that could not run does not throw the build away. The machine
# checkpoints, pushes and answers `CAPPED stage=gate` (bin/lib/prepr-verify.sh,
# ps_gate_handoff) with one brief line:
#   - gate-retry: step=<s> cause=<c> tree=<40-hex> work=<w> files=<done>/<total> lenses=<l>
# <w> is the first 16 hex of the patch id of the branch's own diff against its
# base (`git diff $BASE...HEAD`), or `unknown`. It does not change when only
# the base moved (the pre-PR update), so a host fault on a busy base cannot
# look like progress. <l> is `none` or a comma list of the lenses (review
# security refute) that THIS MACHINE recorded as approved for exactly that
# tree ($BUILD/lens-pass.tsv, written by bin/lib/rb/review.sh after its own
# verdict read). The hub reads the line (pcf_gate_parse), counts the tries
# with no new progress (pcf_gate_decide) and either parks the key or puts
#   cap-forward: gate tree=<40-hex> lenses=<l>
# first in cap_brief. The next machine then skips EXECUTE (pcf_handover_due)
# when its HEAD has that tree. A lens is skipped on that machine only after
# pcf_lens_restore (slice 2c, below) restored its real artifact from the named
# machine's record; any doubt means the lens runs.

# _pcf_word <text> [max] -> the text as one token: spaces become `_`, any other
# character outside [A-Za-z0-9_.:()/=-] is dropped, cut to max (80).
_pcf_word() {
  printf '%s' "${1:-}" | tr ' \t' '__' | LC_ALL=C tr -cd 'A-Za-z0-9_.:()/=-' | cut -c1-"${2:-80}"
}

# pcf_work_id <base> -> 16 hex: the patch id of `git diff <base>...HEAD` in the
# cwd worktree. `unknown` when there is no diff or it cannot be read.
pcf_work_id() {
  local w
  w=$(git diff "${1:-main}"...HEAD 2>/dev/null | git patch-id --stable 2>/dev/null | cut -c1-16)
  [[ "$w" =~ ^[0-9a-f]{16}$ ]] || w=unknown
  printf '%s\n' "$w"
}

# pcf_gate_line <step> <cause> <tree> <work> <files-done> <files-total> <lenses>
pcf_gate_line() {
  local st ca w="${4:-unknown}" d="${5:-0}" t="${6:-unknown}" l="${7:-none}"
  st=$(_pcf_word "${1:-gate}" 40); ca=$(_pcf_word "${2:-unknown}" 80)
  [[ "$w" =~ ^[0-9a-f]{16}$ ]] || w=unknown
  [[ "$d" =~ ^[0-9]+$ ]] || d=0
  [[ "$t" =~ ^[0-9]+$ ]] || t=unknown
  [[ "$l" =~ ^(review|security|refute)(,(review|security|refute))*$ ]] || l=none
  printf -- '- gate-retry: step=%s cause=%s tree=%s work=%s files=%s/%s lenses=%s\n' "${st:-gate}" "${ca:-unknown}" "${3:-}" "$w" "$d" "$t" "$l"
}

# pcf_gate_parse <brief-file> -> "<step> <cause> <tree> <work> <done> <total> <lenses>",
# rc 0; rc 1 when the brief has no well-formed gate-retry line.
pcf_gate_parse() {
  local out
  [ -r "${1:-}" ] || return 1
  out=$(sed -nE 's/^- gate-retry: step=([A-Za-z0-9_.:()\/=-]+) cause=([A-Za-z0-9_.:()\/=-]+) tree=([0-9a-f]{40}) work=([0-9a-f]{16}|unknown) files=([0-9]+)\/([0-9]+|unknown) lenses=(none|(review|security|refute)(,(review|security|refute))*)$/\1 \2 \3 \4 \5 \6 \7/p' "$1" 2>/dev/null | head -1)
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

# pcf_gate_decide <work-id> <files-done> <sig-file> <max-tries> -> "<forward|park> <try>"
# <work-id> is what the hub compares between tries: the line's work id, or
# the tree when the line gave none. <sig-file> holds the key's EARLIER rounds;
# a gate round's row has an 8th field (its completed files) and a 9th (its
# work id). This try has NO NEW PROGRESS over the gate try before it when the
# work id is the same and it completed no more files. <try> is 1 plus the
# unbroken run of such gate tries at the end of the file (any other round,
# another work id or more files breaks the run). park at <max-tries>.
pcf_gate_decide() {
  local id="${1:-}" done="${2:-0}" sf="${3:-}" max="${4:-2}" n
  [[ "$done" =~ ^[0-9]+$ ]] || done=0
  [[ "$max" =~ ^[0-9]+$ ]] && [ "$max" -ge 1 ] || max=2
  n=$(awk -F'\t' -v t="$id" -v d="$done" '
        NF >= 7 { st[++k] = $2; id[k] = (NF >= 9 && $9 != "") ? $9 : $4; fd[k] = (NF >= 8 && $8 ~ /^[0-9]+$/) ? $8 + 0 : 0 }
        END { n = 0; cd = d + 0
              for (i = k; i >= 1; i--) {
                if (st[i] != "gate" || id[i] != t || cd > fd[i]) break
                n++; cd = fd[i] }
              print n + 0 }' "$sf" 2>/dev/null)
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  if [ $(( n + 1 )) -ge "$max" ]; then printf 'park %s\n' "$(( n + 1 ))"; else printf 'forward %s\n' "$(( n + 1 ))"; fi
}

# ── THE PARK MARKER AND THE NO-MILESTONE PARK (BH-11583, slice 2b) ────────────
# pcf_park_row <now> <cap> <tree> -> the marker row the hub appends to the
# key's cap-sigs file after a park (stage `park`). It ENDS every run of rounds
# that the park rules count: when a person requeues the ticket, the round
# after it is try 1 again and goes forward. Without it the old rows stayed
# and the requeue parked at once. pcf_decide does not read a marker row.
pcf_park_row() {
  printf '%s\tpark\t%s\t%s\tnone\t0\t0\t-\t-\t-\t-\n' "${1:-0}" "${2:-0}" "${3:-}"
}

# pcf_ledger_strong <milestones.tsv> <sig-file> -> "<strong> <ledger-id>"
# The round's ledger is bin/lib/stage-progress.sh's $BUILD/milestones.tsv
# (`<clock> TAB <stage> TAB <kind> TAB <value>`), which the reap brings to the
# hub build dir (POOL_RECORD_FILES). <strong> is the number of STRONG
# milestones of the round: step, tests, plan, review. work is weak and base is
# the baseline; they are not counted. <ledger-id> is the file's cksum.
# UNKNOWN IS NEVER ZERO. The answer is `- -` when the file is not there or
# not readable, has no `base` row (stp_scan did not run in that build dir), has
# a row that is not the ledger's shape, or is the ledger an earlier round of
# this key already gave (its id is the 11th field of a row in <sig-file>).
pcf_ledger_strong() {
  local lf="${1:-}" sf="${2:-}" n id
  { [ -n "$lf" ] && [ -f "$lf" ] && [ -r "$lf" ]; } || { echo "- -"; return 0; }
  n=$(awk -F'\t' '
        /^[[:space:]]*$/ { next }
        NF < 3 || $1 !~ /^[0-9]+$/ || $3 !~ /^(base|step|work|tests|plan|review)$/ { bad = 1; exit }
        $3 == "base" { b++ }
        $3 == "step" || $3 == "tests" || $3 == "plan" || $3 == "review" { s++ }
        END { if (bad || b < 1) print "-"; else print s + 0 }' "$lf" 2>/dev/null)
  [[ "$n" =~ ^[0-9]+$ ]] || { echo "- -"; return 0; }
  id=$(cksum < "$lf" 2>/dev/null | tr ' ' '-')
  [[ "$id" =~ ^[0-9]+-[0-9]+$ ]] || { echo "- -"; return 0; }
  if [ -n "$sf" ] && [ -f "$sf" ] && awk -F'\t' -v i="$id" 'NF >= 11 && $11 == i { f = 1 } END { exit !f }' "$sf" 2>/dev/null; then
    echo "- -"; return 0
  fi
  printf '%s %s\n' "$n" "$id"
}

# pcf_nm_decide <strong> <sig-file> <max-rounds> -> "<park|offer> <n>"
# <sig-file> holds the key's EARLIER rounds; the 10th field of a row is that
# round's strong milestone count (`-` = unknown; a gate round and a park marker
# have `-`). <n> is 1 plus the unbroken run of rows at the end of the file
# with a count of 0, when this round's count is 0 too; else 0. park when
# <max-rounds> is 1 or more and <n> reached it. 0 = the rule is off.
pcf_nm_decide() {
  local st="${1:-}" sf="${2:-}" max="${3:-2}" n
  [[ "$max" =~ ^[0-9]+$ ]] || max=2
  [ "$st" = 0 ] || { echo "offer 0"; return 0; }
  n=$(awk -F'\t' 'NF >= 7 { v[++k] = (NF >= 10) ? $10 : "-" }
        END { n = 0; for (i = k; i >= 1; i--) { if (v[i] != "0") break; n++ } print n + 0 }' "$sf" 2>/dev/null)
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  if [ "$max" -ge 1 ] && [ $(( n + 1 )) -ge "$max" ]; then printf 'park %s\n' "$(( n + 1 ))"; else printf 'offer %s\n' "$(( n + 1 ))"; fi
}

# _pcf_clean -> rc 0 when the worktree (cwd) has no change outside
# lane-checkpoint's excludes. The check of bin/lib/pool-stage.sh ps_tree_landed.
_pcf_clean() {
  local -a ex=(); local tok out
  for tok in ${CHECKPOINT_EXCLUDE:-node_modules .next}; do ex+=(":!$tok/*" ":!*/$tok/*"); done
  ex+=(":(exclude)__pycache__/*" ":(exclude)*/__pycache__/*" ":(exclude)*.pyc" ":(exclude)*.pyo")
  out=$(git status --porcelain --untracked-files=all -- . "${ex[@]}" 2>/dev/null) \
    || out=$(git status --porcelain --untracked-files=all 2>/dev/null) || return 1
  [ -z "$out" ]
}

# pcf_lens_record <lens> — the machine's own record that <lens> is approved for
# HEAD's tree: one row `<lens> TAB <tree>` in $BUILD/lens-pass.tsv. Called by
# bin/lib/rb/review.sh after LENS_APPROVED said yes. Never by a model.
pcf_lens_record() {
  local t
  case "${1:-}" in review|security|refute) ;; *) return 0 ;; esac
  [ -n "${BUILD:-}" ] && [ -d "$BUILD" ] || return 0
  t=$(git rev-parse -q --verify 'HEAD^{tree}' 2>/dev/null) || return 0
  printf '%s\t%s\n' "$1" "$t" >> "$BUILD/lens-pass.tsv"
}

# pcf_lens_carried <lens> -> rc 0 only when the hub's directive (line 1 of
# $RB_CAP_BRIEF_FILE) names <lens>, HEAD's tree is the directive's tree and
# the worktree is clean. Any doubt is rc 1: the lens runs.
pcf_lens_carried() {
  local f="${RB_CAP_BRIEF_FILE:-}" l1 t ls tree
  [ -n "$f" ] && [ -s "$f" ] || return 1
  l1=$(head -1 "$f" 2>/dev/null)
  [[ "$l1" =~ ^cap-forward:\ gate\ tree=([0-9a-f]{40})\ lenses=((review|security|refute)(,(review|security|refute))*)$ ]] || return 1
  t="${BASH_REMATCH[1]}"; ls="${BASH_REMATCH[2]}"
  case ",$ls," in *",${1:-},"*) ;; *) return 1 ;; esac
  tree=$(git rev-parse -q --verify 'HEAD^{tree}' 2>/dev/null) || return 1
  [ "$tree" = "$t" ] || return 1
  _pcf_clean
}

# pcf_lens_passed -> the comma list of the lenses this machine holds its own
# pass record for (lens-pass.tsv) on HEAD's tree with a clean worktree.
# `none` when there is none.
pcf_lens_passed() {
  local tree l out=""
  tree=$(git rev-parse -q --verify 'HEAD^{tree}' 2>/dev/null) || { echo none; return 0; }
  _pcf_clean || { echo none; return 0; }
  for l in review security refute; do
    if awk -F'\t' -v l="$l" -v t="$tree" '$1 == l && $2 == t { f = 1 } END { exit f ? 0 : 1 }' "${BUILD:-/nonexistent}/lens-pass.tsv" 2>/dev/null; then out="${out:+$out,}$l"; fi
  done
  printf '%s\n' "${out:-none}"
}

# ── THE LENS RESTORE (BH-11583, slice 2c) ────────────────────────────────────
# The next machine of a gate-only retry ran each review lens again: the lens
# artifacts were not on it. Now the hub names the record that holds them, in
# line 2 of cap_brief, under the directive:
#   cap-record: machine=<machine-id> build=<build-dir>
# and the next machine restores the REAL artifacts from that record before its
# lens loop. A restored lens is then skipped by the review stage's own resume
# check (LENS_APPROVED reads the restored artifact on this machine, and
# review-head is this HEAD). Nothing here writes a verdict.
# ANY DOUBT = THE LENS RUNS. A lens is restored only when ALL of these hold:
#   - line 1 is the gate directive and names the lens; line 2 is the record line;
#   - HEAD's tree is the directive's tree, the worktree is clean and the branch
#     has a diff against $BASE;
#   - the record of exactly that machine and build dir is readable, and its
#     RESULT is `CAPPED stage=gate`;
#   - the record's lens-pass.tsv (written by that machine's review stage after
#     its own verdict read, never by a model's report) has the row
#     `<lens> TAB <this tree>`;
#   - the record holds the lens artifact, with a body;
#   - this build dir has no artifact of that lens yet (its own is never replaced).
# Off switch: POOL_LENS_RESTORE=0 (knob file catalog/lanes.d/fly-pool.knobs.d/,
# row lane.fly-pool.<project>.pool_lens_restore).

# _pcf_lens_art <lens> -> the artifact's file name in a build dir.
_pcf_lens_art() {
  case "${1:-}" in
    review) echo review.md ;; security) echo security-review.md ;; refute) echo refute-review.md ;;
    *) return 1 ;;
  esac
}

# pcf_record_line <lenses> <from-record 0|1> <machine-id> <pool_record_get output>
# -> the hub's record line, or nothing: no lens to carry, the round's result
# was not read from its pool record, or a name that is not a plain name.
pcf_record_line() {
  local l="${1:-none}" fr="${2:-0}" mid="${3:-}" bd="${4:-}"
  [[ "$l" =~ ^(review|security|refute)(,(review|security|refute))*$ ]] || return 0
  [ "$fr" = 1 ] || return 0
  bd="${bd%%$'\t'*}"
  [[ "$mid" =~ ^[A-Za-z0-9._-]{1,64}$ ]] || return 0
  [[ "$bd" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]] || return 0
  printf 'cap-record: machine=%s build=%s\n' "$mid" "$bd"
}

# pcf_lens_restore -> rc 0 when 1 or more lens artifacts were restored into
# $BUILD; prints the restored lenses as a comma list. rc 1 = nothing restored
# (each lens runs). A brief with no gate directive that names a lens is
# today's path: rc 1 and no log line. Reads RB_CAP_BRIEF_FILE, BUILD, BASE,
# PROJECT, KEY; the cwd is the build's worktree.
pcf_lens_restore() {
  local f="${RB_CAP_BRIEF_FILE:-}" l1 l2 t ls mid bd tree drc stage rc l art out="" root why
  [ -n "$f" ] && [ -s "$f" ] || return 1
  [ -n "${BUILD:-}" ] && [ -d "$BUILD" ] || return 1
  case "$BUILD" in /dev|/dev/*) return 1 ;; esac
  l1=$(sed -n 1p "$f" 2>/dev/null); l2=$(sed -n 2p "$f" 2>/dev/null)
  [[ "$l1" =~ ^cap-forward:\ gate\ tree=([0-9a-f]{40})\ lenses=((review|security|refute)(,(review|security|refute))*)$ ]] || return 1
  t="${BASH_REMATCH[1]}"; ls="${BASH_REMATCH[2]}"
  # The fly-pool knob, read as bin/lib/rb/gates.sh reads its knobs on a
  # machine; only an exact 0 is off, and no resolver is on.
  local sw=1
  command -v lane_knob >/dev/null 2>&1 && sw=$(lane_knob fly-pool POOL_LENS_RESTORE "${PROJECT:-}" 2>/dev/null)
  [ "$sw" != 0 ] || { _pcf_log "LENS RESTORE off (POOL_LENS_RESTORE=0): each lens runs"; return 1; }
  if ! [[ "$l2" =~ ^cap-record:\ machine=([A-Za-z0-9._-]{1,64})\ build=([A-Za-z0-9][A-Za-z0-9._-]{0,127})$ ]]; then
    _pcf_log "LENS RESTORE: none — the directive names no record (lenses=$ls): each lens runs"; return 1
  fi
  mid="${BASH_REMATCH[1]}"; bd="${BASH_REMATCH[2]}"
  tree=$(git rev-parse -q --verify 'HEAD^{tree}' 2>/dev/null) || tree=""
  git diff --quiet "${BASE:-}"...HEAD 2>/dev/null; drc=$?
  why=""
  if [ "$tree" != "$t" ]; then why="the head tree ${tree:0:12} is not the directive's tree ${t:0:12}"
  elif [ "$drc" != 1 ]; then why="the branch carries no diff against ${BASE:-?} (git rc $drc)"
  elif ! _pcf_clean; then why="the worktree is not clean"
  fi
  if [ -n "$why" ]; then _pcf_log "LENS RESTORE: none — $why: each lens runs"; return 1; fi
  root="${HARNESS:-${H:-}}"
  command -v pool_record_get_exact >/dev/null 2>&1 || { [ -n "$root" ] && [ -r "$root/bin/lib/pool-record.sh" ] && . "$root/bin/lib/pool-record.sh" 2>/dev/null; }
  command -v _jobs_req >/dev/null 2>&1 || { [ -n "$root" ] && [ -r "$root/bin/jobs-client.sh" ] && . "$root/bin/jobs-client.sh" 2>/dev/null; }
  if ! command -v pool_record_get_exact >/dev/null 2>&1; then _pcf_log "LENS RESTORE: none — no record reader on this machine: each lens runs"; return 1; fi
  stage=$(mktemp -d "${TMPDIR:-/tmp}/lens-restore.XXXXXX") || { _pcf_log "LENS RESTORE: none — no temp dir: each lens runs"; return 1; }
  rmdir "$stage" 2>/dev/null
  pool_record_get_exact "${PROJECT:-}" "${KEY:-}" "$mid" "$bd" "$stage" >/dev/null; rc=$?
  if [ "$rc" != 0 ]; then
    _pcf_log "LENS RESTORE: none — the record of machine $mid, build $bd is not readable (rc $rc): each lens runs"; return 1
  fi
  case "$(head -1 "$stage/RESULT" 2>/dev/null)" in
    "CAPPED stage=gate"*) ;;
    *) _pcf_log "LENS RESTORE: none — the record of machine $mid is not a gate hand-off: each lens runs"; rm -rf "$stage"; return 1 ;;
  esac
  for l in review security refute; do
    case ",$ls," in *",$l,"*) ;; *) continue ;; esac
    art=$(_pcf_lens_art "$l") || continue
    if ! awk -F'\t' -v l="$l" -v t="$t" '$1 == l && $2 == t { f = 1 } END { exit f ? 0 : 1 }' "$stage/lens-pass.tsv" 2>/dev/null; then
      _pcf_log "LENS RESTORE $l: no — the record has no pass row of machine $mid for tree ${t:0:12}: the lens runs"; continue
    fi
    if [ ! -s "$stage/$art" ]; then _pcf_log "LENS RESTORE $l: no — the record holds no $art: the lens runs"; continue; fi
    if [ -e "$BUILD/$art" ]; then _pcf_log "LENS RESTORE $l: no — this build dir has its own $art"; continue; fi
    if cp -f "$stage/$art" "$BUILD/$art" 2>/dev/null; then
      printf '%s\t%s\t%s\t%s\n' "$l" "$t" "$mid" "$bd" >> "$BUILD/lens-restored.tsv"
      _pcf_log "LENS RESTORED $l: $art from the record of machine $mid, build $bd, pass row for tree ${t:0:12}"
      out="${out:+$out,}$l"
    else
      rm -f "$BUILD/$art"; _pcf_log "LENS RESTORE $l: no — $art could not be written: the lens runs"
    fi
  done
  rm -rf "$stage"
  [ -n "$out" ] || return 1
  # The resume check of the review stage compares review-head with HEAD. The
  # restored artifacts are for this tree, so this HEAD is the head they cover.
  git rev-parse HEAD > "$BUILD/review-head" 2>/dev/null || { _pcf_log "LENS RESTORE: review-head could not be written: each lens runs"; return 1; }
  printf '%s\n' "$out"
}

# _pcf_gate_same_work <brief-file> <tree> -> `yes` when the brief's
# `- gate-retry:` line (pcf_gate_parse) names <tree> and a known work id that
# equals pcf_work_id "$BASE" on HEAD (cwd). Else `no` (BH-11665).
_pcf_gate_same_work() {
  local g gt gw w
  g=$(pcf_gate_parse "${1:-}" 2>/dev/null) || { echo no; return 0; }
  gt=$(printf '%s' "$g" | cut -d' ' -f3); gw=$(printf '%s' "$g" | cut -d' ' -f4)
  { [ "$gt" = "${2:-}" ] && [ "$gw" != unknown ]; } || { echo no; return 0; }
  w=$(pcf_work_id "${BASE:-main}")
  [ "$w" = "$gw" ] && echo yes || echo no
}

# pcf_handover_due <brief-file> -> rc 0 when the next machine skips EXECUTE:
# line 1 of the brief is `cap-forward: gate tree=<40-hex>` (BH-11583: with an
# optional ` lenses=<l>` after it), HEAD's tree (cwd,
# the build's worktree) is that tree, the branch carries a diff against $BASE,
# and $BUILD/replan-on-branch does not exist. A gate directive (with
# ` lenses=`) on another tree also skips when the work is the same
# (_pcf_gate_same_work, BH-11665: the base moved). A brief with no directive is
# today's path: rc 1 and no log line. A directive that does not hold: rc 1 and
# one log line with the reason, and EXECUTE runs as today.
pcf_handover_due() {
  local f="${1:-}" l1 t gl tree why="" drc
  [ -n "$f" ] && [ -s "$f" ] || return 1
  l1=$(head -1 "$f" 2>/dev/null)
  [[ "$l1" =~ ^cap-forward:\ gate\ tree=([0-9a-f]{40})(\ lenses=(none|(review|security|refute)(,(review|security|refute))*))?$ ]] || return 1
  t="${BASH_REMATCH[1]}"; gl="${BASH_REMATCH[2]:-}"
  tree=$(git rev-parse -q --verify 'HEAD^{tree}' 2>/dev/null)
  git diff --quiet "${BASE:-}"...HEAD 2>/dev/null; drc=$?
  if [ "$drc" != 1 ]; then why="the branch carries no diff against ${BASE:-?} (git rc $drc)"
  elif [ -e "${BUILD:-/nonexistent}/replan-on-branch" ]; then why="the plan was written again on the branch (replan-on-branch)"
  elif [ "$tree" != "$t" ]; then
    why="the adopted head tree ${tree:0:12} is not the capped tree ${t:0:12}"
    # BH-11665: a gate re-offer (the directive carries ` lenses=`) whose base
    # moved still goes to the gate when the work is the same: the brief's own
    # `- gate-retry:` line names the directive tree, and its work id is this
    # head's. New work, an unknown work id or no such line: EXECUTE runs.
    if [ -n "$gl" ] && [ "$(_pcf_gate_same_work "$f" "$t")" = yes ]; then
      _pcf_log "EXECUTE skipped: gate re-offer (BH-11665) — $why, the work is the same; the gate and every lens run on this head"
      return 0
    fi
  fi
  if [ -n "$why" ]; then
    _pcf_log "EXECUTE runs: gate hand-over refused (BH-9778) — $why"
    return 1
  fi
  _pcf_log "EXECUTE skipped: gate hand-over from a capped round (BH-9778), tree ${t:0:12}"
  return 0
}
