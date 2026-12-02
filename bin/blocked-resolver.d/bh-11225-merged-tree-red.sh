# shellcheck shell=bash
# bin/blocked-resolver.d/bh-11225-merged-tree-red.sh — BH-11225 slice 3: the
# merged-tree-red rung. A PR whose OWN test fails only on the merged tree.
#
# WHY. The PR's own checks are green. The tree the merge queue tests (the PR
# head merged with current main) fails a suite. On 2026-11-30 and 2026-12-01
# about 15 PRs of this shape were fixed by hand: #11079 sat 11 h at
# `queue-ejected — push a fix` after `PREQUEUE_RED ...
# tests/hold-push-ratchet.bh-2504-test.sh fail merged onto main`. The batch
# culprits were a new rules topic with no catalog/prompt-markers.json heading,
# a new die() in bin/ that estate-limits refused, a sigpipe-negative
# `| grep -q` in a new test, a fragment that set globals, a hand-edited render.
# The prequeue-red fix round named the suites and nothing else: no failing
# line, no rule, no limit on what the agent may change.
#
# WHAT. The ladder classes prequeue-red and merged-tree-red (a queue ejection
# that names a tests/*.sh suite, bin/lib/br/ladder.sh) run the fix round. For
# those two, br_fix_round calls mtr_round from ONE line, after the prequeue
# brief and before the empty-brief check. mtr_round:
#   1. caps the rounds per (PR, head): the record array `mtr_heads` holds one
#      `<head>#<k>` entry per round. At BR_MTR_HEAD_ATTEMPTS the worktree is
#      dropped and the park goes to br_fix_terminal, the existing escalation
#      (rebuild fresh, then ABANDONED). The entry is written BEFORE the round
#      (D16): a write that fails stops the round, retried next tick.
#   2. reads the failing lines: the conductor's invariant comment for this head
#      (pq_red_comment, `<!-- prequeue-invariant:<head>:`, posted by the
#      harness identity only), else the failed-job log of the head or of the
#      newest red merge-queue batch that carries the PR (br_ci_log, the
#      existing ci-log reader), filtered to its failure lines.
#   3. appends the merged-tree brief: the suites, the lines, reproduce on the
#      merged tree, fix in the PR's own files only, never weaken a test, never
#      raise a ratchet bound, never edit a render by hand, and the rule files
#      (of this repo) that the failing text points at.
# Return: 0 = the round goes on (brief extended, or nothing to do); 1 = this
# fragment stopped the round (cap, or the mark could not be written). The
# driver line is `... || return 0`.
#
# Knobs (catalog/lanes.d/blocked-resolver.knobs.d/, settings rows
# lane.blocked-resolver.<env lowercased>; the code fallback is the same value):
#   BR_MTR_RUNG           1 = on (fallback 1); 0 = today's round, to the byte
#   BR_MTR_HEAD_ATTEMPTS  rounds per (PR, head) (fallback 2)
#   BR_MTR_LINES_BYTES    bound on the failing-lines section (fallback 4000)
# Kill switch: BR_OPT_OFF=bh-11225-merged-tree-red.

# mtr_class <reason> — prints merged-tree-red for the two ladder reasons this
#   rung serves. PURE.
mtr_class() {
  case "${1:-}" in prequeue-red|merged-tree-red) printf 'merged-tree-red' ;; esac
  return 0
}

# mtr_fix_cap <state-json> <reason> <refunds> — the fix-round cap for the two
#   merged-tree-red reasons, read by br_fix_cap (bin/lib/br/record.sh) at the
#   rung choice and in br_fix_round. rc 1 (no output) for any other reason or
#   with BR_MTR_RUNG=0: br_fix_cap then answers as before.
#   WHY (BH-11225 fix, #11181, 2026-12-01): the ticket-wide counter `fixrounds`
#   (cap 1) was already spent by an earlier round, so each prequeue-red park
#   went to rebuild-fresh, which declined `SUPERSEDE DECLINED (head-moved)` 15
#   times; mtr_round never ran. The merged-tree-red rounds now have their own
#   budget: BR_MTR_HEAD_ATTEMPTS rounds per TICKET (each entry of mtr_heads is
#   one round), on top of the rounds other classes spent, plus the contested
#   bonus and the refunds. Bounded: a round that pushes a new head restarts the
#   per-head count in mtr_round, but not this total.
mtr_fix_cap() {
  local st="${1:-}" r="${3:-0}" f m b cap
  [ "${BR_MTR_RUNG:-1}" != 0 ] || return 1
  [ -n "$(mtr_class "${2:-}")" ] || return 1
  f=$(jq -r '.fixrounds // 0' <<<"$st" 2>/dev/null)
  m=$(jq -r '[.mtr_heads[]?] | length' <<<"$st" 2>/dev/null)
  b=$(jq -r '.fixround_bonus // 0' <<<"$st" 2>/dev/null)
  case "$f" in ''|*[!0-9]*) f=0 ;; esac
  case "$m" in ''|*[!0-9]*) m=0 ;; esac
  case "$b" in ''|*[!0-9]*) b=0 ;; esac
  case "$r" in ''|*[!0-9]*) r=0 ;; esac
  cap=$(mtr_int "${BR_MTR_HEAD_ATTEMPTS:-2}" 2 1 20)
  f=$((f - m)); [ "$f" -ge 0 ] || f=0
  printf '%s' $((f + cap + b + r))
}

# mtr_int <value> <fallback> <min> <max> — an integer knob value, range-checked.
mtr_int() {
  local v="${1:-}"
  case "$v" in ''|*[!0-9]*) printf '%s' "$2"; return 0 ;; esac
  v=$((10#$v))
  if [ "$v" -lt "$3" ] || [ "$v" -gt "$4" ]; then printf '%s' "$2"; else printf '%s' "$v"; fi
}

# mtr_suites <raw-reason> — the failing suites the conductor named, one per
#   line. PURE. A prequeue-red reason names them before ` on main ` or ` (`;
#   any other reason names them as tests/<x>.sh paths.
mtr_suites() {
  local raw="${1:-}" body s
  case "$raw" in
    "prequeue-red: "*)
      body="${raw#prequeue-red: }"
      body="${body%% on main *}"
      body="${body%% (*}"
      for s in ${body//,/ }; do printf '%s\n' "$s"; done ;;
    *)
      while [[ "$raw" =~ (tests/[A-Za-z0-9._/-]+\.sh) ]]; do
        s="${BASH_REMATCH[1]}"
        printf '%s\n' "$s"
        raw="${raw#*"$s"}"
      done ;;
  esac
}

# mtr_raw <record-json> <url> — the conductor's raw park reason: the record's
#   copy (br_prequeue_note), else the conductor row's field 7 when this box has
#   the row. Empty when neither answers.
mtr_raw() {
  local raw key
  raw=$(jq -r '.prequeue_reason // empty' <<<"${1:-}" 2>/dev/null)
  if [ -z "$raw" ] && command -v mc_row_field >/dev/null 2>&1 \
     && [[ "${2:-}" =~ github\.com/([^/]+/[^/]+)/pull/([0-9]+)$ ]]; then
    key="${BASH_REMATCH[1]}#${BASH_REMATCH[2]}"
    raw=$(mc_row_field "$key" 7 2>/dev/null)
  fi
  case "$raw" in prequeue-red*|queue-ejected*) printf '%s' "$raw" ;; esac
  return 0
}

# mtr_comment_lines <slug> <num> <head> — the fenced lines of the newest
#   invariant comment the harness posted for this head (pq_red_comment). Reads
#   the issue (its comment count) and the last page of comments through the
#   tracker seam (BH-7919), each into a temp file. rc 1 = nothing usable.
mtr_comment_lines() {
  local slug="$1" num="$2" head="$3" TRK_SLUG="$1" tf n pg body="" b64 c
  [ "${#head}" -ge 12 ] || return 1
  command -v gh_rest >/dev/null 2>&1 && command -v harness_own_review_match >/dev/null 2>&1 || return 1
  command -v trk_gh_issue_raw >/dev/null 2>&1 || . "$H/bin/lib/tracker/github-issues.sh" 2>/dev/null || return 1
  tf=$(mktemp) || return 1
  if ! trk_gh_issue_raw "$num" </dev/null > "$tf"; then rm -f "$tf"; return 1; fi
  n=$(jq -r '.comments // empty' "$tf" 2>/dev/null)
  case "$n" in ''|*[!0-9]*|0) rm -f "$tf"; return 1 ;; esac
  pg=$(( (n + 99) / 100 ))
  if ! trk_gh_comments_page "$num" "$pg" </dev/null > "$tf"; then rm -f "$tf"; return 1; fi
  while IFS= read -r b64; do
    c=$(printf '%s' "$b64" | base64 -d 2>/dev/null) || continue
    harness_own_review_match "$(jq -r '.user.login // ""' <<<"$c" 2>/dev/null)" || continue
    body=$(jq -r '.body // ""' <<<"$c" 2>/dev/null)
    break
  done < <(jq -r --arg m "<!-- prequeue-invariant:$head:" \
      '[.[]? | select((.body // "") | contains($m))] | reverse | .[] | @base64' "$tf" 2>/dev/null)
  rm -f "$tf"
  [ -n "$body" ] || return 1
  awk '/^```text/ { f = 1; next } /^```/ { f = 0; next } f && NF { print }' <<<"$body"
}

# mtr_log_lines <log> — the failure lines of a failed-job log: suite result
#   lines and FAIL / not ok / rc=N lines. The whole tail when none match.
mtr_log_lines() {
  local log="${1:-}" hit
  [ -n "$log" ] || return 1
  hit=$(grep -E -- '(^|[[:space:]])(FAIL|FAILED|not ok)([^A-Za-z]|$)|rc=[1-9]|^--- failing' <<<"$log")
  if [ -n "$hit" ]; then printf '%s\n' "$hit"; else tail -n 40 <<<"$log"; fi
}

# mtr_rules <wt> <text> — one line per rule file of THIS repo that the failing
#   text points at. A rule file the repo does not have is never named.
mtr_rules() {
  local wt="$1" text="$2" f
  local -a out=()
  [[ "$text" =~ estate-limits|helper-def|flock-unchecked ]] && out+=(catalog/estate-limits.json)
  [[ "$text" =~ determinism|sigpipe|race-sleep|clock- ]] && out+=(docs/TEST-DETERMINISM.md catalog/determinism-lint.conf)
  [[ "$text" =~ render-split|render-rules|render-ci|render-hand-edit|rendered ]] && out+=(rules/topics/21-rendered-files.md catalog/splits.d)
  [[ "$text" =~ prompt-markers ]] && out+=(catalog/prompt-markers.json)
  for f in "${out[@]}"; do [ -e "$wt/$f" ] && printf '%s\n' "$f"; done
  return 0
}

# mtr_stop <p> <ck> <rkey> <reason> <url> <rec> <tkey> <why> [terminal] — end
#   the round before the agent call: drop the worktree and the round branch
#   (the br_fix_round no-brief path), and with `terminal` run br_fix_terminal.
mtr_stop() {
  say "$1/$3 [$4]: $8"
  br_wt_drop "$8"
  git -C "$REPOS/$1" branch -D "brfix/$2" >/dev/null 2>&1
  mc_git_auth_clear 2>/dev/null
  [ "${9:-}" = terminal ] && br_fix_terminal "$1" "$3" "$4" "$5" "$6" "$7"
  return 1
}

# mtr_round <p> <ck> <rkey> <reason> <url> <rec> <tkey> <slug> <head> <wt> —
#   called directly from br_fix_round (never in $( )), so it extends the
#   caller's `brief`. See the header for the steps and the rc.
mtr_round() {
  local p="$1" ck="$2" rkey="$3" reason="$4" url="$5" rec="$6" tkey="$7" slug="$8" head="$9" wt="${10}"
  local st cap k bytes raw num suites="" lines="" src="" log rules txt
  [ "${BR_MTR_RUNG:-1}" != 0 ] || return 0
  [ -n "$(mtr_class "$reason")" ] || return 0
  st=$(br_load "$p" "$ck")
  cap=$(mtr_int "${BR_MTR_HEAD_ATTEMPTS:-2}" 2 1 20)
  if [ -n "$head" ]; then
    k=$(jq -r --arg h "$head#" '[.mtr_heads[]? | select(startswith($h))] | length' <<<"$st" 2>/dev/null)
    case "$k" in ''|*[!0-9]*) k=0 ;; esac
    if [ "$k" -ge "$cap" ]; then
      mtr_stop "$p" "$ck" "$rkey" "$reason" "$url" "$rec" "$tkey" \
        "merged-tree-red: $k of $cap rounds already ran on ${head:0:8} (BR_MTR_HEAD_ATTEMPTS) — no round, the existing escalation runs" terminal
      return 1
    fi
    if ! br_push_field "$p" "$ck" mtr_heads "$head#$((k + 1))"; then
      mtr_stop "$p" "$ck" "$rkey" "$reason" "$url" "$rec" "$tkey" \
        "merged-tree-red: the attempt mark for ${head:0:8} could not be written — no round this tick, retried next tick"
      return 1
    fi
    br_event resolver_rung "$p" "$ck" "$reason" "merged-tree-red round $((k + 1)) of $cap on ${head:0:8}"
    k=$((k + 1))
  fi
  bytes=$(mtr_int "${BR_MTR_LINES_BYTES:-4000}" 4000 500 20000)
  raw=$(mtr_raw "$st" "$url")
  [ -n "$raw" ] && suites=$(mtr_suites "$raw")
  num="${url##*/}"
  case "$num" in ''|*[!0-9]*) num="" ;; esac
  if [ -n "$num" ] && [ -n "$slug" ] && lines=$(mtr_comment_lines "$slug" "$num" "$head") && [ -n "$lines" ]; then
    src="the pre-queue invariant comment on this PR for ${head:0:8}"
  elif command -v br_ci_log >/dev/null 2>&1; then
    log=$(br_ci_log "$slug" "$head" "$num")
    lines=$(mtr_log_lines "$log") && src="the failed-job log of this head, or of the newest red merge-queue batch that carries this PR"
  fi
  [ -n "$suites" ] || suites=$(grep -oE 'tests/[A-Za-z0-9._/-]+\.sh' <<<"$lines" | awk '!s[$0]++')
  [ -n "$lines" ] && lines=$(head -c "$bytes" <<<"$lines")
  rules=$(mtr_rules "$wt" "$suites"$'\n'"$lines")
  txt="THE MERGED TREE IS RED (BH-11225). This PR's own checks are green. The tree the merge queue tests, this head merged with current main, fails."
  txt="$txt"$'\n'"FAILING SUITES: $(printf '%s' "${suites:-not named by the park; read the lines below}" | tr '\n' ' ')"
  txt="$txt"$'\n'"Do these steps in this order:"
  txt="$txt"$'\n'"1. Reproduce first: run \`git merge origin/main\` in this worktree, then run each failing suite with \`bash <suite>\`. Confirm the failure before you change code."
  if [ -n "$rules" ]; then
    txt="$txt"$'\n'"2. Read the rule that refused it before you change code: $(printf '%s' "$rules" | tr '\n' ' ')"
  else
    txt="$txt"$'\n'"2. Read the header of each failing suite, and the rule file it reads, before you change code."
  fi
  txt="$txt"$'\n'"3. Fix it in this PR's OWN files only: the files that \`git diff --name-only origin/main...HEAD\` lists. Do not change a file that only main changed."
  txt="$txt"$'\n'"4. Never weaken, skip or delete a test. Never raise a ratchet bound, a baseline or an allow list. Never edit a rendered file by hand: edit its fragment and run its render."
  txt="$txt"$'\n'"5. Run the failing suites again on the merged tree. Each must pass."
  if [ -n "$lines" ]; then
    txt="$txt"$'\n'"THE FAILING LINES ($src):"$'\n'"$lines"
  else
    txt="$txt"$'\n'"THE FAILING LINES: none could be read here. Reproduce them with step 1."
  fi
  brief="$brief"$'\n\n'"$txt"
  # ONE log line per round (BH-11225 fix): start, attempt n/cap, outcome. The
  # cap and mark stops above log through mtr_stop.
  say "$p/$rkey [$reason]: merged-tree-red round ${k:-0} of ${cap:-?} on ${head:0:8}: started, brief added (suites: $(printf '%s' "${suites:-none named}" | tr '\n' ' '); failing lines: ${src:-none read})"
  return 0
}
