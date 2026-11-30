#!/bin/bash
# bin/lib/mc-prequeue.d/render-clash.sh — NO RENDER/FRAGMENT PAIR IN ONE MERGE
# BATCH (BH-11027 item 2). Sourced by bin/lib/mc-prequeue.sh's hook loop, never
# executed; no side effect at source time.
#
# WHY. On 2026-11-29/30 two PR pairs failed Mergify batch after batch: one PR
# changed a RENDERED file (#10767 bin/pipeline-health.sh, #10776
# prompts/build-discipline.md) while its partner split that file into
# fragments. Each PR was green alone; every batch that held both was DRIFT red
# (~25 min each) and ejected the good PRs with it. The owner turned the requeue
# cap off (every ticket must get in), so the conductor keeps the pair apart.
#
# THE RULE. Two PRs clash when one changes a render path and the other changes
# the same render or a file in its fragment dir. Two PRs that change only
# fragments of the same render do not clash. pq_gate asks pq_clash for a READY
# head before it queues it (after pq_mignum, before pq_fastlint, in both gate
# modes). The head clashes with a QUEUED PR (open, label MC_MERGIFY_LABEL, no
# merge-queue-paused label) or with a CLAIM (below): the answer is a hold, the
# row stays READY and the next tick asks again. When the partner merges (or
# leaves the queue) the head proceeds and goes into the next batch. It never
# goes to solo.
#
# THE RENDERS. Read from the project's own clone (the hub checkout, else the
# conductor's clone) at <main>, else at origin/main: every row of
# catalog/splits.d/*.tsv (`<render> TAB <dir>/ ...`, the registry
# bin/render-split.sh reads), plus the three renders with their own renderer
# (the same list as bin/render-hand-edit-lint.sh): rules/CLAUDE.md
# (rules/topics/), .github/workflows/harness-ci.yml (config/harness-ci/),
# docs/PR-OWNERSHIP.md (docs/PR-OWNERSHIP.d/), each only when both exist at
# that commit. A project with no render has no clash and no network read.
#
# THE READS. The head's changed files: GET pulls/<num>/files, one read per head
# (cached). The queued PRs: GET issues?labels=<queue label>, one read per call
# that has a render-touching head. Each queued PR's files: one read per (PR,
# updated_at) (cached). A failed read is a hold (one line per head), asked again
# next tick: a guess could put the pair back in one batch.
#
# THE CLAIM. The conductor's PR workers run at the same time, so two heads can
# pass this check in one tick before either has its queue label. A head that
# proceeds and touches a render writes a claim; a claim of another open PR that
# is younger than MC_PREQUEUE_RENDER_CLASH_CLAIM_S counts as queued. A
# small window stays: two workers that both read before either writes.
#
# pq_clash <slug> <num> <url> <head> <main> runs in pq_gate's shell (it reads
# GitHub, so never inside $( ), tests/gh-rest-no-subshell-lint.sh) and sets
# _PQ_RC to `none` or `held <why>`.
#
# LOG (one line per (PR, head, partner), and per (PR, head) for an unread):
#   <slug>#<n> PREQUEUE_RENDER_CLASH hold head=<h12> with=#<m> render=<path> via=<queued|claim>
#   <slug>#<n> PREQUEUE_RENDER_CLASH unread head=<h12> why=<text>
#
# STATE (pq_prune's 7-day find under prequeue/ is the retention):
#   $MC_STATE_DIR/prequeue/render-clash/files/<owner_repo>_<num>_<key>   one changed path a line
#   $MC_STATE_DIR/prequeue/render-clash/claims/<owner_repo>_<num>        `<head>` then `<render> R|G` lines
#
# THE KNOBS (lane merge-conductor, catalog/lanes.d/merge-conductor.knobs.d/):
#   MC_PREQUEUE_RENDER_CLASH (default 1, 0 = off: no read, no hold, no claim)
#   MC_PREQUEUE_RENDER_CLASH_CLAIM_S (default 600, 0 = no claims)
#   MC_PREQUEUE_RENDER_CLASH_QUEUED_MAX (default 100: queued PRs read per call)
# None is in PQ_KNOB_DEFAULTS (that list is shared, BH-10022); each fallback is
# below, beside its read.

_PQ_RC=""

# _pq_rc_knob <NAME> <fallback> -> the knob, else <fallback>.
_pq_rc_knob() {
  local v; v=$(pq_knob "$1"); [ -n "$v" ] || v="$2"
  printf '%s' "$v"
}

# _pq_rc_clone -> the project's clone (the hub checkout, else the conductor's
#   clone). rc 1 = none. No network.
_pq_rc_clone() {
  local r="${MC_REPOS:-/root/repos}/${P:-}"
  [ -n "${P:-}" ] && [ -d "$r/.git" ] && { printf '%s' "$r"; return 0; }
  [ -n "${MC_H:-}" ] && [ -n "${1:-}" ] || return 1
  r="$MC_H/tmp/conductor/${1//\//_}"
  [ -d "$r/.git" ] && { printf '%s' "$r"; return 0; }
  return 1
}

# _pq_rc_rows <clone> <main> — `<render> TAB <dir>/` per render at <main>
#   (else origin/main, else HEAD). Always rc 0; no output = no render.
_pq_rc_rows() {
  local c="$1" rev="" r f pair
  for r in "${2:-}" origin/main HEAD; do
    [ -n "$r" ] && git -C "$c" cat-file -e "$r^{commit}" 2>/dev/null && { rev="$r"; break; }
  done
  [ -n "$rev" ] || return 0
  while IFS= read -r f; do
    case "$f" in *.tsv) ;; *) continue ;; esac
    git -C "$c" show "$rev:$f" 2>/dev/null \
      | awk -F'\t' '/^#/ || NF < 2 || $1 == "" || $2 == "" { next } { d = $2; sub(/\/*$/, "/", d); print $1 "\t" d }'
  done < <(git -C "$c" ls-tree --name-only "$rev" catalog/splits.d/ 2>/dev/null)
  for pair in rules/CLAUDE.md:rules/topics/ .github/workflows/harness-ci.yml:config/harness-ci/ docs/PR-OWNERSHIP.md:docs/PR-OWNERSHIP.d/; do
    git -C "$c" cat-file -e "$rev:${pair%%:*}" 2>/dev/null && git -C "$c" cat-file -e "$rev:${pair#*:}" 2>/dev/null \
      && printf '%s\t%s\n' "${pair%%:*}" "${pair#*:}"
  done
  return 0
}

# _pq_rc_touch <rows file> <files file> — `<render> R` (the render changed) or
#   `<render> G` (only its fragments changed), one line per render touched.
_pq_rc_touch() {
  awk -F'\t' '
    NR == FNR { ch[$0] = 1; next }
    { if ($1 in ch) { print $1 " R"; next }
      for (p in ch) if (index(p, $2) == 1) { print $1 " G"; break } }
  ' "$2" "$1" 2>/dev/null
}

# _pq_rc_clash <mine> <theirs> -> the first render where one side is R and
#   the other touches it at all. rc 1 = no clash.
_pq_rc_clash() {
  local r k t
  while read -r r k; do
    [ -n "$r" ] || continue
    t=$(awk -v r="$r" '$1 == r { print $2; exit }' <<<"$2")
    [ -n "$t" ] || continue
    if [ "$k" = R ] || [ "$t" = R ]; then printf '%s' "$r"; return 0; fi
  done <<<"$1"
  return 1
}

# _pq_rc_files <slug> <num> <key> <out> — the PR's changed paths into <out>,
#   cached under <key>. rc != 0 = not read (GH_REST_REASON says why).
_pq_rc_files() {
  local slug="$1" num="$2" f rc=0 t
  f="$MC_STATE_DIR/prequeue/render-clash/files/${slug//\//_}_${num}_$3"
  if [ -f "$f" ]; then cp "$f" "$4" 2>/dev/null && return 0; fi
  t=$(mktemp "${TMPDIR:-/tmp}/pq-rc.XXXXXX") || return 75
  # 1000 is the list lib's own hard stop (10 pages of 100); not a new limit.
  _gh_rest_list "$slug" "pulls/$num/files" 1000 '.filename' > "$t" || rc=$?
  if [ "$rc" = 0 ] && jq -r '.[]' "$t" > "$4" 2>/dev/null; then
    mkdir -p "${f%/*}" 2>/dev/null && cp "$4" "$f.tmp.$$" 2>/dev/null && mv -f "$f.tmp.$$" "$f" 2>/dev/null
    rm -f "$t"; return 0
  fi
  rm -f "$t"; [ "$rc" != 0 ] || rc=75
  return "$rc"
}

# _pq_rc_unread <key> <head> <why> — a hold, one line per head.
_pq_rc_unread() {
  mc_attempt_has "rclashunread $1 $2" 2>/dev/null \
    || { mc_attempt_put "rclashunread $1 $2" 2>/dev/null; mc_log "$1 PREQUEUE_RENDER_CLASH unread head=${2:0:12} why=$3" 2>/dev/null; }
  _PQ_RC="held render-clash check could not read $3; asked next tick"
}

# pq_clash_wanted <slug> — rc 0 = run pq_clash: the knob is on, this tick acts, the
#   project batches through Mergify, and its clone has a render. No network.
pq_clash_wanted() {
  local c
  [ "$(_pq_rc_knob MC_PREQUEUE_RENDER_CLASH 1)" != 0 ] || return 1
  [ "${ACTIONS:-0}" = 1 ] && [ "${PROVIDER:-}" = mergify ] || return 1
  c=$(_pq_rc_clone "${1:-}") || return 1
  [ -n "$(_pq_rc_rows "$c" "")" ]
}

# pq_clash <slug> <num> <url> <head> <main> — see THE RULE. Sets _PQ_RC.
pq_clash() {
  local slug="$1" num="$2" head="$4" main="$5" key c d rc=0 mine theirs n upd r cw now cf ch cl ql max
  _PQ_RC=none; key="$slug#$num"
  [ "$(_pq_rc_knob MC_PREQUEUE_RENDER_CLASH 1)" != 0 ] || return 0
  [[ "$head" =~ ^[0-9a-f]{40}$ ]] || return 0
  c=$(_pq_rc_clone "$slug") || return 0
  d=$(mktemp -d "${TMPDIR:-/tmp}/pq-rc.XXXXXX") || return 0
  _pq_rc_rows "$c" "$main" > "$d/rows"
  [ -s "$d/rows" ] || { rm -rf "$d"; return 0; }
  command -v _gh_rest_list >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/../gh-rest-list.sh" 2>/dev/null
  _pq_rc_files "$slug" "$num" "$head" "$d/mine" || rc=$?
  if [ "$rc" != 0 ]; then _pq_rc_unread "$key" "$head" "the head's files (rc $rc${GH_REST_REASON:+, $GH_REST_REASON})"; rm -rf "$d"; return 0; fi
  mine=$(_pq_rc_touch "$d/rows" "$d/mine")
  [ -n "$mine" ] || { rm -rf "$d"; return 0; }
  # The queued PRs: open, with the queue label, not paused.
  ql="${MC_MERGIFY_LABEL:-merge-queue}"
  # fallback 100: settings row lane.merge-conductor[.<project>].mc_prequeue_render_clash_queued_max (catalog/lanes.d/merge-conductor.knobs.d/MC_PREQUEUE_RENDER_CLASH_QUEUED_MAX.json)
  max=$(_pq_rc_knob MC_PREQUEUE_RENDER_CLASH_QUEUED_MAX 100)
  rc=0; _gh_rest_list "$slug" issues "$max" 'select(.pull_request != null)' -f state=open -f "labels=$ql" > "$d/q" || rc=$?
  if [ "$rc" != 0 ]; then _pq_rc_unread "$key" "$head" "the queued PRs (rc $rc${GH_REST_REASON:+, $GH_REST_REASON})"; rm -rf "$d"; return 0; fi
  jq -r --argjson me "$num" '.[] | select(.number != $me)
    | select([(.labels // [])[] | (.name // "")] | index("merge-queue-paused") | not)
    | "\(.number) \(.updated_at // "-" | gsub("[^0-9]"; ""))"' "$d/q" > "$d/qn" 2>/dev/null
  while read -r n upd; do
    case "$n" in ''|*[!0-9]*) continue ;; esac
    rc=0; _pq_rc_files "$slug" "$n" "u${upd:-0}" "$d/f$n" || rc=$?
    if [ "$rc" != 0 ]; then _pq_rc_unread "$key" "$head" "queued #$n's files (rc $rc${GH_REST_REASON:+, $GH_REST_REASON})"; rm -rf "$d"; return 0; fi
    theirs=$(_pq_rc_touch "$d/rows" "$d/f$n")
    r=$(_pq_rc_clash "$mine" "$theirs") && { _pq_rc_hold "$key" "$head" "$n" "$r" queued; rm -rf "$d"; return 0; }
  done < "$d/qn"
  # The claims of other open PRs, younger than the window.
  # fallback 600: settings row lane.merge-conductor[.<project>].mc_prequeue_render_clash_claim_s (catalog/lanes.d/merge-conductor.knobs.d/MC_PREQUEUE_RENDER_CLASH_CLAIM_S.json)
  cw=$(_pq_rc_knob MC_PREQUEUE_RENDER_CLASH_CLAIM_S 600)
  cl="$MC_STATE_DIR/prequeue/render-clash/claims"
  if [ "$cw" -gt 0 ] 2>/dev/null; then
    printf -v now '%(%s)T' -1
    for cf in "$cl/${slug//\//_}_"*; do
      [ -f "$cf" ] || continue
      n="${cf##*_}"; case "$n" in ''|*[!0-9]*) continue ;; esac
      [ "$n" = "$num" ] && continue
      ch=$(stat -c %Y "$cf" 2>/dev/null || stat -f %m "$cf" 2>/dev/null)
      [[ "$ch" =~ ^[0-9]+$ ]] && [ $((now - ch)) -lt "$cw" ] || continue
      r=$(_pq_rc_clash "$mine" "$(tail -n +2 "$cf" 2>/dev/null)") && { _pq_rc_hold "$key" "$head" "$n" "$r" claim; rm -rf "$d"; return 0; }
    done
    mkdir -p "$cl" 2>/dev/null && { printf '%s\n' "$head"; printf '%s\n' "$mine"; } > "$cl/${slug//\//_}_$num.tmp.$$" 2>/dev/null \
      && mv -f "$cl/${slug//\//_}_$num.tmp.$$" "$cl/${slug//\//_}_$num" 2>/dev/null
  fi
  rm -rf "$d"
  return 0
}

# _pq_rc_hold <key> <head> <partner> <render> <via> — the hold and its one line.
_pq_rc_hold() {
  mc_attempt_has "rclash $1 $2 $3" 2>/dev/null \
    || { mc_attempt_put "rclash $1 $2 $3" 2>/dev/null
         mc_log "$1 PREQUEUE_RENDER_CLASH hold head=${2:0:12} with=#$3 render=$4 via=$5" 2>/dev/null; }
  _PQ_RC="held render clash with #$3 ($5) on $4: one changes the render, the other its fragments or the render; queued after #$3 merges, in the next batch"
}
