#!/bin/bash
# bin/suite-fold-batch.sh — fold the per-ticket suite backlog in batches
# (BH-10687, wave 3 of BH-10665). A driver over bin/suite-fold.sh.
#
#   bin/suite-fold-batch.sh plan [--next] [--write] [--repo DIR] [--prs FILE]
#                                [--quarantine FILE]
#   bin/suite-fold-batch.sh run <batch-file> [--write] [--repo DIR] [--prs FILE]
#                               [--quarantine FILE] [--durations FILE]
#
# plan: the group partition of every member topic (bin/suite-fold.sh plan rows).
#   A GROUP is the topics that share the text before the first `-` of the topic
#   (the whole topic when it has none). A group is cut into CHUNKS: its exact
#   topics in name order, filled while a chunk holds at most SUITE_FOLD_GROUP_MAX_MEMBERS members and at most
#   SUITE_FOLD_BATCH_MAX_KB KB of member text. An exact topic is never split; a
#   chunk with fewer than 2 members is dropped. Chunk n of group g folds into
#   tests/<g>-fold-<nn>-test.sh; nn skips a name that is already a file in tests/
#   or a topic. A topic with its own fold target (tests/<topic>-test.sh with a
#   fold header) is left to the BH-10686 lane. Groups sort by members desc,
#   lines desc, name. Output: a `# knobs:` line, a `# partition:` line with the
#   projected suite count when every chunk folds, then one line per chunk:
#   `<target> <topic> [<topic>...]`.
#   --next: only the next batch. Each chunk from the top is dry-run with the
#   flags `run` uses (bin/suite-fold.sh fold, --prs and --quarantine passed on),
#   and only the members that would fold count. A chunk where fewer than 2 fold
#   is passed over (`# pass-over <target>: <k> of <m> members fold`), so a
#   chunk that cannot fold never blocks the backlog. Chunks are taken while the
#   batch holds at most SUITE_FOLD_BATCH_MAX_MEMBERS folding members and
#   SUITE_FOLD_BATCH_MAX_KB KB of their text (at least one chunk). --write (implies --next) writes it to the first file
#   config/suite-fold.d/bh-10687.b<NNN>.txt (NNN from 001) that is missing or
#   empty. A file that is not empty is never rewritten.
#
# run <batch-file>: refuses (rc 1, 0 files changed) a dirty tree, a batch over a
#   cap (a batch of one line may pass a cap: a chunk is the smallest unit), a
#   topic named twice, or a batch that folds 0 members. A line is a topic
#   (`fold <topic>`) or `<target> <topic>...` (`fold <target> --with <topic>...`).
#   Without --write it prints what would fold and changes 0 files. With --write:
#     1. runs every member that folds (bash tests/<member>, one at a time, a
#        private TMPDIR), and keeps its output and exit code. When every member
#        exits non-zero with 0 pass lines, it refuses (`vacuous-base`, 0 files
#        changed): two empty pass-line sets prove nothing;
#     2. runs bin/suite-fold.sh fold ... --allow-exit --allow-spec-refs
#        --rewrite-comment-refs --write for each line (the dry run passes the
#        same three flags), and marks each new target intent-to-add (git add
#        -N, undone after the last line), so a later line still sees a
#        reference in a folded member;
#     3. moved-bytes: each new block body equals `git show HEAD:<member>` minus
#        its first #! line, byte for byte;
#     4. runs each new target, and compares the PASS lines: an output line with
#        the word PASS or ok (not inside a longer word), minus `suite-fold: `
#        lines, the run's TMPDIR shown as <T>. The sets must be equal, the FAIL
#        counts must be equal (a non-zero exit counts as one), and each member's
#        exit code must equal its block's exit code;
#     5. prints the report for the PR body: suite counts, members folded and
#        skipped, pass-line counts, moved bytes, runner-minutes (from
#        --durations, a bin/ci-durations.sh fetch file; a file with 0 rows is
#        `not measured`), the wall seconds of steps 1 and 4 on this box, the
#        REG and REF rewrite lines and TEST-CHANGE lines.
#   It never commits. On a mismatch the working tree keeps the fold output.
#
# Knobs (catalog/lanes.d/_lib.suite-fold-batch.json): SUITE_FOLD_GROUP_MAX_MEMBERS
# (25, 2..100), SUITE_FOLD_BATCH_MAX_MEMBERS (150, 1..150), SUITE_FOLD_BATCH_MAX_KB
# (150, 10..400). Out of range or not a number: the fallback.
# 0 GitHub calls, 0 model calls: the PR snapshot and the durations are files.
#
# Exit: 0 ok; 1 refused or a compare failed; 2 usage, or bin/suite-fold.sh rc 2.
set -uo pipefail
export LC_ALL=C
SELF=$(cd "$(dirname "$0")/.." && pwd)
BATCH_PREFIX=bh-10687

usage() { sed -n '5,8p' "$0" >&2; exit 2; }

VERB="${1:-}"; [ $# -gt 0 ] && shift
case "$VERB" in plan|run) ;; -h|--help) sed -n '2,60p' "$0"; exit 0 ;; *) usage ;; esac
BFILE=""
if [ "$VERB" = run ]; then
  BFILE="${1:-}"; [ $# -gt 0 ] && shift
  case "$BFILE" in ''|-*) echo "suite-fold-batch: run needs a batch file" >&2; usage ;; esac
fi
REPO="$SELF"; PRS=""; QFILE=""; DFILE=""; NEXT=0; WRITE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --repo)       [ $# -ge 2 ] || usage; REPO="$2"; shift ;;
    --prs)        [ $# -ge 2 ] || usage; PRS="$2"; shift ;;
    --quarantine) [ $# -ge 2 ] || usage; QFILE="$2"; shift ;;
    --durations)  [ "$VERB" = run ] && [ $# -ge 2 ] || usage; DFILE="$2"; shift ;;
    --next)       [ "$VERB" = plan ] || usage; NEXT=1 ;;
    --write)      WRITE=1; [ "$VERB" = plan ] && NEXT=1 ;;
    *) echo "suite-fold-batch: unknown argument $1" >&2; usage ;;
  esac
  shift
done
[ -d "$REPO/tests" ] || { echo "suite-fold-batch: $REPO has no tests/ directory" >&2; exit 2; }
REPO=$(cd "$REPO" && pwd)

# The fold tool. Test seam: SUITE_FOLD_BATCH_TOOL, honored only under
# HARNESS_TEST_SANDBOX=1 (tests/suite-fold-batch.bh-10687-test.sh R5).
TOOL="$SELF/bin/suite-fold.sh"
if [ "${HARNESS_TEST_SANDBOX:-}" = 1 ] && [ -n "${SUITE_FOLD_BATCH_TOOL:-}" ]; then TOOL="$SUITE_FOLD_BATCH_TOOL"; fi
PRSARG=(); [ -n "$PRS" ] && PRSARG=(--prs "$PRS")

TMP=$(mktemp -d "${TMPDIR:-/tmp}/suite-fold-batch.XXXXXX") || exit 1
trap 'rm -rf "$TMP"' EXIT

# ── knobs ────────────────────────────────────────────────────────────────────
# Settings rows lib.suite-fold-batch.<NAME>; the fallbacks 25 / 150 / 150 below
# are the documented code fallbacks of those rows. Resolved the way
# bin/suite-fold.sh resolves its knob: lib_env_apply in a subshell, fd 3.
_knobs=$(
  exec 3>&1
  trap 'printf "%s %s %s" "${SUITE_FOLD_GROUP_MAX_MEMBERS:--}" "${SUITE_FOLD_BATCH_MAX_MEMBERS:--}" "${SUITE_FOLD_BATCH_MAX_KB:--}" >&3' EXIT
  command -v lib_env_apply >/dev/null 2>&1 || . "$SELF/bin/lib/lane-gate.sh" >/dev/null 2>&1 || exit 0
  if [ -z "${LANE_REGISTRY:-}" ] && [ ! -r "$(_lg_registry)" ] && . "$SELF/bin/lib/lanes-registry.sh" >/dev/null 2>&1; then
    LANE_REGISTRY=$(lanes_json_path "$SELF" 2>/dev/null) && export LANE_REGISTRY
  fi
  lib_env_apply suite-fold-batch >/dev/null 2>&1)
read -r _k1 _k2 _k3 <<<"$_knobs"
# knob <value> <fallback> <min> <max>
knob() { case "$1" in ''|*[!0-9]*) echo "$2" ;; *) if [ "$((10#$1))" -ge "$3" ] && [ "$((10#$1))" -le "$4" ]; then echo "$((10#$1))"; else echo "$2"; fi ;; esac; }
GMAX=$(knob "${_k1:-}" 25 2 100)     # SUITE_FOLD_GROUP_MAX_MEMBERS
BMAX=$(knob "${_k2:-}" 150 1 150)    # SUITE_FOLD_BATCH_MAX_MEMBERS
KBMAX=$(knob "${_k3:-}" 150 10 400)  # SUITE_FOLD_BATCH_MAX_KB
KNOBLINE="# knobs: group_max_members=$GMAX batch_max_members=$BMAX batch_max_kb=$KBMAX"

MEMBER_RE='^tests/([a-z0-9][a-z0-9._-]*)\.bh-([0-9]+(\.[0-9]+)*)-test\.sh$'
TOPIC_RE='^[a-z0-9][a-z0-9._-]*$'
suite_count() { local n=0 f; for f in "$REPO"/tests/*.sh; do [ -f "$f" ] && n=$((n + 1)); done; echo "$n"; }

# next_file — the first config/suite-fold.d/<prefix>.b<NNN>.txt that is missing or empty
next_file() {
  local i f
  for ((i = 1; ; i++)); do
    f=$(printf 'config/suite-fold.d/%s.b%03d.txt' "$BATCH_PREFIX" "$i")
    [ -s "$REPO/$f" ] || { echo "$f"; return 0; }
  done
  return 1
}

# ── plan ─────────────────────────────────────────────────────────────────────
if [ "$VERB" = plan ]; then
  "$TOOL" plan --repo "$REPO" "${PRSARG[@]}" > "$TMP/plan.out" 2> "$TMP/plan.err" || {
    echo "suite-fold-batch: bin/suite-fold.sh plan failed: $(head -1 "$TMP/plan.err")" >&2; exit 2; }
  # topic -> bytes of its member text
  : > "$TMP/bytes"
  for f in "$REPO"/tests/*.bh-*-test.sh; do
    [ -f "$f" ] || continue
    rel="tests/${f##*/}"
    [[ "$rel" =~ $MEMBER_RE ]] || continue
    printf '%s\t%s\n' "${BASH_REMATCH[1]}" "$(stat -c %s "$f")" >> "$TMP/bytes"
  done
  # names a target may not take: every tests/*-test.sh stem, every topic
  : > "$TMP/taken"; : > "$TMP/owntarget"
  for f in "$REPO"/tests/*-test.sh; do
    [ -f "$f" ] || continue
    b=${f##*/}; printf '%s\n' "${b%-test.sh}" >> "$TMP/taken"
    case "$b" in *.bh-*) continue ;; esac
    t=${b%-test.sh}
    grep -qxF "# suite-fold: topic=$t" "$f" && printf '%s\n' "$t" >> "$TMP/owntarget"
  done
  grep -v '^#' "$TMP/plan.out" | sed 1d | cut -f1 >> "$TMP/taken"
  # rows: topic, suites, lines, bytes; a topic with its own fold target is left out
  grep -v '^#' "$TMP/plan.out" | sed 1d | awk -F'\t' -v OFS='\t' '
    FILENAME == ARGV[1] { b[$1] += $2; next }
    FILENAME == ARGV[2] { own[$1] = 1; next }
    !($1 in own) { print $1, $2, $3, b[$1] + 0 }' "$TMP/bytes" "$TMP/owntarget" - | sort -t$'\t' -k1,1 > "$TMP/topics"
  awk -F'\t' -v OFS='\t' '{ g = $1; sub(/-.*/, "", g); m[g] += $2; l[g] += $3 } END { for (g in m) print g, m[g], l[g] }' \
    "$TMP/topics" | sort -t$'\t' -k2,2nr -k3,3nr -k1,1 > "$TMP/groups"
  # chunks: target, members, bytes, topics (space-joined), in group order
  awk -F'\t' -v gmax="$GMAX" -v kbmax="$((KBMAX * 1024))" '
    FILENAME == ARGV[1] { taken[$1] = 1; next }
    FILENAME == ARGV[2] { order[++ng] = $1; next }
    { g = $1; sub(/-.*/, "", g); n = ++cnt[g]; tn[g, n] = $1; tm[g, n] = $2; tb[g, n] = $4 }
    function flush(g) {
      if (cm >= 2) {
        do { nn++; name = g "-fold-" sprintf("%02d", nn) } while (name in taken)
        taken[name] = 1
        printf "%s\t%d\t%d\t%s\n", name, cm, cb, ct
      }
      cm = 0; cb = 0; ct = ""
    }
    END {
      for (i = 1; i <= ng; i++) {
        g = order[i]; nn = 0; cm = 0; cb = 0; ct = ""
        for (j = 1; j <= cnt[g]; j++) {
          if (cm > 0 && (cm + tm[g, j] > gmax || cb + tb[g, j] > kbmax)) flush(g)
          cm += tm[g, j]; cb += tb[g, j]; ct = ct (ct == "" ? "" : " ") tn[g, j]
        }
        flush(g)
      } }' "$TMP/taken" "$TMP/groups" "$TMP/topics" > "$TMP/chunks"
  echo "$KNOBLINE"
  if [ "$NEXT" = 0 ]; then
    NOW=$(suite_count)
    awk -F'\t' -v now="$NOW" '{ g = $1; sub(/-fold-[0-9]+$/, "", g); gs[g] = 1; m += $2; c++ }
      END { ng = 0; for (g in gs) ng++
            printf "# partition: %d groups, %d chunks, %d members; suites now %d, after every chunk folds %d\n", ng, c, m, now, now - m + c }' "$TMP/chunks"
    awk -F'\t' '{ print $1 " " $4 }' "$TMP/chunks"
    exit 0
  fi
  # dry-run each chunk in order; count only the members that would fold
  QARG=(); [ -n "$QFILE" ] && QARG=(--quarantine "$QFILE")
  : > "$TMP/batch"; : > "$TMP/passover"; BM=0; BB=0
  while IFS=$'\t' read -r tgt cm _ tops; do
    a=("$tgt"); for w in $tops; do a+=(--with "$w"); done
    "$TOOL" fold "${a[@]}" --allow-exit --allow-spec-refs --rewrite-comment-refs --repo "$REPO" "${PRSARG[@]}" "${QARG[@]}" > "$TMP/dry" 2>&1
    [ $? = 2 ] && { echo "suite-fold-batch: bin/suite-fold.sh usage on $tgt:" >&2; cat "$TMP/dry" >&2; exit 2; }
    k=0; kb=0
    while read -r _ rel _; do k=$((k + 1)); kb=$((kb + $(stat -c %s "$REPO/$rel"))); done < <(grep '^FOLD ' "$TMP/dry")
    if [ "$k" -lt 2 ]; then echo "# pass-over $tgt: $k of $cm members fold" >> "$TMP/passover"; continue; fi
    if [ -s "$TMP/batch" ] && { [ $((BM + k)) -gt "$BMAX" ] || [ $((BB + kb)) -gt $((KBMAX * 1024)) ]; }; then break; fi
    BM=$((BM + k)); BB=$((BB + kb))
    printf '%s\t%s\t%s\t%s\n' "$tgt" "$k" "$kb" "$tops" >> "$TMP/batch"
  done < "$TMP/chunks"
  cat "$TMP/passover"
  if [ ! -s "$TMP/batch" ]; then echo "# batch: 0 chunks (no chunk has 2 members that fold)"; exit 0; fi
  NF_=$(next_file) || { echo "suite-fold-batch: no free batch file name" >&2; exit 1; }
  {
    awk -F'\t' -v f="$NF_" '{ c++; m += $2; b += $3 }
      END { printf "# batch %s: %d chunks, %d members, %d KB\n", f, c, m, int((b + 1023) / 1024) }' "$TMP/batch"
    awk -F'\t' '{ print $1 " " $4 }' "$TMP/batch"
  } > "$TMP/batch.txt"
  cat "$TMP/batch.txt"
  [ "$WRITE" = 1 ] || exit 0
  mkdir -p "$REPO/config/suite-fold.d"
  [ -s "$REPO/$NF_" ] && { echo "suite-fold-batch: $NF_ is not empty, not rewritten" >&2; exit 1; }
  cp "$TMP/batch.txt" "$REPO/$NF_" || exit 1
  echo "suite-fold-batch: wrote $NF_"
  exit 0
fi

# ── run ──────────────────────────────────────────────────────────────────────
[ -r "$BFILE" ] || { echo "suite-fold-batch: cannot read $BFILE" >&2; exit 2; }
refuse() { echo "suite-fold-batch: REFUSE $1"; echo "suite-fold-batch: files changed 0"; exit 1; }

git -C "$REPO" rev-parse --verify -q HEAD >/dev/null || refuse "not-a-git-repo $REPO"
[ -z "$(git -C "$REPO" status --porcelain 2>&1)" ] || refuse "dirty tree: commit or clean $REPO first"

# lines: one per batch line, the tool arguments joined by spaces
: > "$TMP/lines"; : > "$TMP/seen"
while read -r -a F; do
  [ "${#F[@]}" -gt 0 ] || continue
  case "${F[0]}" in '#'*) continue ;; esac
  for w in "${F[@]}"; do [[ "$w" =~ $TOPIC_RE ]] || refuse "bad-line ${F[*]}"; done
  if [ "${#F[@]}" = 1 ]; then tops=("${F[0]}"); args="${F[0]}"
  else tops=("${F[@]:1}"); args="${F[0]}"; for w in "${tops[@]}"; do args="$args --with $w"; done; fi
  for w in "${tops[@]}"; do
    grep -qxF "$w" "$TMP/seen" && refuse "topic-twice $w"
    printf '%s\n' "$w" >> "$TMP/seen"
  done
  printf '%s\n' "$args" >> "$TMP/lines"
done < "$BFILE"
[ -s "$TMP/lines" ] || refuse "empty batch $BFILE"

QARG=(); [ -n "$QFILE" ] && QARG=(--quarantine "$QFILE")
# fold_line <n> <mode-arg...> — runs the tool for line n; output to $TMP/<tag>.<n>
fold_line() {
  local n="$1" tag="$2"; shift 2
  local -a a; read -r -a a <<<"$(sed -n "${n}p" "$TMP/lines")"
  "$TOOL" fold "${a[@]}" --allow-exit --allow-spec-refs --rewrite-comment-refs --repo "$REPO" "${PRSARG[@]}" "${QARG[@]}" "$@" > "$TMP/$tag.$n" 2>&1
}

# 1. dry run of every line
NL=$(wc -l < "$TMP/lines")
: > "$TMP/dry.fold"; : > "$TMP/skips"
for ((n = 1; n <= NL; n++)); do
  fold_line "$n" dry; rc=$?
  [ "$rc" = 2 ] && { echo "suite-fold-batch: bin/suite-fold.sh usage on line $n:"; cat "$TMP/dry.$n"; exit 2; }
  [ "$rc" = 1 ] && grep '^REFUSE ' "$TMP/dry.$n" >> "$TMP/skips"
  awk -v n="$n" '$1 == "FOLD" { print n "\t" $2 "\t" $3 }' "$TMP/dry.$n" >> "$TMP/dry.fold"
  grep '^SKIP ' "$TMP/dry.$n" >> "$TMP/skips"
done
PRSWORD=$(sed -n '1s/.* prs=\(.*\) mode=.*/\1/p' "$TMP/dry.1")
DM=$(wc -l < "$TMP/dry.fold")
DB=0; while IFS=$'\t' read -r _ rel _; do DB=$((DB + $(stat -c %s "$REPO/$rel"))); done < "$TMP/dry.fold"
DKB=$(( (DB + 1023) / 1024 ))
DL=$(cut -f1 "$TMP/dry.fold" | sort -u | wc -l)
echo "suite-fold-batch run ${BFILE#"$REPO"/}: mode=$([ "$WRITE" = 1 ] && echo write || echo dry-run) prs=$PRSWORD"
echo "$KNOBLINE"
if [ "$DM" = 0 ]; then cat "$TMP/skips"; refuse "nothing folded (0 members fold; see the SKIP lines)"; fi
if [ "$DL" -gt 1 ]; then
  [ "$DM" -le "$BMAX" ] || refuse "over-cap members $DM > $BMAX"
  [ "$DB" -le "$((KBMAX * 1024))" ] || refuse "over-cap kb $DKB > $KBMAX"
fi
if [ "$WRITE" = 0 ]; then
  awk -F'\t' '{ print "FOLD " $2 " " $3 }' "$TMP/dry.fold"
  cat "$TMP/skips"
  echo "would fold $DM members in $DL lines ($DKB KB), skip $(grep -c '^SKIP ' "$TMP/skips")"
  exit 0
fi

BEFORE=$(suite_count)
git -C "$REPO" ls-tree --name-only HEAD tests/ tests/mc/ | grep -E '^tests/(mc/)?[^/]+\.sh$' > "$TMP/base.suites"
PRIV="$TMP/run"; mkdir -p "$PRIV/base" "$PRIV/fold"

# norm <dir> — the run's TMPDIR (and the first path part under it) as <T>
norm() { awk -v d="$1" '{ while ((p = index($0, d)) > 0) { r = substr($0, p + length(d)); sub(/^\/[^\/ ]*/, "", r); $0 = substr($0, 1, p - 1) "<T>" r } print }'; }
PASS_RE='(^|[^A-Za-z])(PASS|ok)([^A-Za-z]|$)'
FAIL_RE='(^|[^A-Za-z])FAIL([^A-Za-z]|$)'

# wall-clock seconds between two $EPOCHREALTIME reads, to 0.1 s
secs() { awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f", b - a }'; }

# 2. base runs, one at a time
: > "$TMP/base.all"; : > "$TMP/base.rc"
T0=$EPOCHREALTIME
while IFS=$'\t' read -r _ rel _; do
  ( cd "$REPO" && TMPDIR="$PRIV/base" bash "$rel" ) > "$TMP/one.raw" 2>&1; rc=$?
  norm "$PRIV/base" < "$TMP/one.raw" > "$TMP/one.out"
  np=$(grep -E "$PASS_RE" "$TMP/one.out" | grep -vc '^suite-fold: ')
  printf '%s\t%s\t%s\n' "$rel" "$rc" "$np" >> "$TMP/base.rc"
  cat "$TMP/one.out" >> "$TMP/base.all"
done < "$TMP/dry.fold"
BASE_S=$(secs "$T0" "$EPOCHREALTIME")
# A base where every member exited non-zero with 0 pass lines proves nothing:
# the compare would say equal=yes on two empty sets. The usual cause is a guard
# that stops a suite at once (tests/lib/scratch.sh as root without
# HARNESS_TEST_SANDBOX=1). Refuse before any file changes.
if ! awk -F'\t' '$2 == 0 || $3 != 0 { live = 1 } END { exit !live }' "$TMP/base.rc"; then
  head -3 "$TMP/base.all" | sed 's/^/  base output: /'
  refuse "vacuous-base: all $DM members exited non-zero with 0 pass lines on the base (a guard stopped them? tests/lib/scratch.sh needs HARNESS_TEST_SANDBOX=1 as root)"
fi

# 3. the fold
: > "$TMP/folded"; : > "$TMP/report.tool"; : > "$TMP/ita"
for ((n = 1; n <= NL; n++)); do
  fold_line "$n" write --write; rc=$?
  [ "$rc" = 2 ] && { echo "suite-fold-batch: bin/suite-fold.sh usage on line $n:"; cat "$TMP/write.$n"; exit 2; }
  [ "$rc" = 1 ] && echo "suite-fold-batch: line $n refused: $(grep -m1 '^REFUSE ' "$TMP/write.$n")"
  tgt=$(sed -n '1s/^suite-fold fold [^ ]*: target \([^ ]*\) .*/\1/p' "$TMP/write.$n")
  # Intent-to-add the new target: the unplaced rule of the next line greps
  # tracked files, and the text of this line's members now lives in it.
  # Undone after the last line: the run leaves the index as it found it.
  if [ -n "$tgt" ] && [ -e "$REPO/$tgt" ] && ! git -C "$REPO" ls-files --error-unmatch -- "$tgt" >/dev/null 2>&1; then
    git -C "$REPO" add -N -- "$tgt" && printf '%s\n' "$tgt" >> "$TMP/ita"
  fi
  awk -v t="$tgt" '$1 == "FOLD" { print t "\t" $2 "\t" $3 }' "$TMP/write.$n" >> "$TMP/folded"
  grep -E '^(REG  |REF  |TEST-CHANGE: )' "$TMP/write.$n" >> "$TMP/report.tool"
done
[ -s "$TMP/ita" ] && xargs -r -d '\n' git -C "$REPO" reset -q -- < "$TMP/ita"
BAD=0
K=$(wc -l < "$TMP/folded")
while IFS=$'\t' read -r _ rel _; do
  grep -qF "$(printf '%s\t' "$rel")" "$TMP/base.rc" || { echo "no-base-run: $rel folded but did not run on the base"; BAD=1; }
done < "$TMP/folded"

# 4. moved bytes
SAME=0
while IFS=$'\t' read -r tgt rel key; do
  awk -v open="# >>> suite-fold $key $rel" -v close_="# <<< suite-fold $key" '
    $0 == open { on = 1; n = 0; first = 1; next }
    on && first { first = 0; if ($0 != "(") bad = 1; next }
    on && $0 == close_ { on = 0; for (i = 1; i <= n - 2; i++) print L[i]; done = 1; next }
    on { L[++n] = $0 }
    END { if (!done || bad) exit 1 }' "$REPO/$tgt" > "$TMP/block" || { echo "moved-bytes: MISMATCH $rel (block not found in $tgt)"; BAD=1; continue; }
  git -C "$REPO" show "HEAD:$rel" | awk 'NR == 1 && /^#!/ { next } { print }' > "$TMP/head"
  if cmp -s "$TMP/block" "$TMP/head"; then SAME=$((SAME + 1)); else echo "moved-bytes: MISMATCH $rel"; BAD=1; fi
done < "$TMP/folded"

# 5. folded runs, one target at a time
: > "$TMP/fold.all"
T0=$EPOCHREALTIME
for tgt in $(cut -f1 "$TMP/folded" | sort -u); do
  ( cd "$REPO" && TMPDIR="$PRIV/fold" bash "$tgt" ) > "$TMP/one.raw" 2>&1
  norm "$PRIV/fold" < "$TMP/one.raw" >> "$TMP/fold.all"
done
FOLD_S=$(secs "$T0" "$EPOCHREALTIME")
grep -E "$PASS_RE" "$TMP/base.all" | grep -v '^suite-fold: ' > "$TMP/base.pass"
grep -E "$PASS_RE" "$TMP/fold.all" | grep -v '^suite-fold: ' > "$TMP/fold.pass"
sort -u "$TMP/base.pass" > "$TMP/base.set"; sort -u "$TMP/fold.pass" > "$TMP/fold.set"
EQ=yes; cmp -s "$TMP/base.set" "$TMP/fold.set" || { EQ=no; BAD=1; }
BF=$(( $(grep -E "$FAIL_RE" "$TMP/base.all" | grep -vc '^suite-fold: ') + $(awk -F'\t' '$2 != 0' "$TMP/base.rc" | wc -l) ))
FF=$(( $(grep -E "$FAIL_RE" "$TMP/fold.all" | grep -vc '^suite-fold: ') + $(grep -c '^suite-fold: FAIL BH-' "$TMP/fold.all") ))
[ "$BF" = "$FF" ] || BAD=1
# each member's exit code against its block's
while IFS=$'\t' read -r _ rel key; do
  b=$(awk -F'\t' -v r="$rel" '$1 == r { print $2 }' "$TMP/base.rc")
  f=$(sed -n "s/^suite-fold: FAIL $key ($(sed 's/[.[\*^$/]/\\&/g' <<<"$rel")) exit \([0-9]*\)$/\1/p" "$TMP/fold.all" | head -1)
  f=${f:-0}
  [ "${b:-x}" = "$f" ] || { echo "exit-mismatch: $rel base ${b:-none} folded $f"; BAD=1; }
  np=$(awk -F'\t' -v r="$rel" '$1 == r { print $3 }' "$TMP/base.rc")
  [ "${np:-0}" = 0 ] && echo "no-pass-lines: $rel exit base ${b:-none} folded $f"
  [ "${b:-0}" != 0 ] && echo "red-on-base: $rel exit $b (red before the fold too)"
done < "$TMP/folded"
AFTER=$(suite_count)

# 6. runner-minutes
if [ -z "$DFILE" ]; then
  RM="runner-minutes (merge-queue corpus): not measured (no --durations file)"
elif [ ! -r "$DFILE" ]; then
  RM="runner-minutes (merge-queue corpus): not measured (durations file $DFILE unreadable)"
else
  for f in "$REPO"/tests/*.sh "$REPO"/tests/mc/*.sh; do [ -f "$f" ] && echo "${f#"$REPO"/}"; done > "$TMP/after.suites"
  RM=$(awk -F'\t' '
    FILENAME == ARGV[1] { if ($0 ~ /^# source: /) { if (src == "") { src = $0; sub(/^# source: /, "", src) } next }
                          if ($0 ~ /^#/ || NF < 2) next; d[$1] = $2 + 0; next }
    FILENAME == ARGV[2] { est[$1] += ($2 in d) ? d[$2] : 0; next }
    FILENAME == ARGV[3] { if ($1 in d) before += d[$1]; else u++; next }
    { if ($1 in d) after += d[$1]; else if ($1 in est) after += est[$1] }
    END { if (length(d) == 0) { printf "runner-minutes (merge-queue corpus): not measured (the durations file has 0 rows; source: %s)", (src == "" ? "-" : src); exit }
          printf "runner-minutes (merge-queue corpus): before %.1f after %.1f (estimate; %d suites with no duration row; source: %s)", before / 60, after / 60, u, (src == "" ? "-" : src) }' \
    "$DFILE" <(cut -f1,2 "$TMP/folded") "$TMP/base.suites" "$TMP/after.suites")
fi

# 7. the report
echo "suite count tests/*.sh: before $BEFORE after $AFTER"
echo "members folded $K, skipped $(grep -c '^SKIP ' "$TMP/skips")"
sed 's/^/  /' "$TMP/skips"
echo "pass lines: base $(wc -l < "$TMP/base.pass") folded $(wc -l < "$TMP/fold.pass") equal=$EQ"
if [ "$EQ" = no ]; then
  comm -23 "$TMP/base.set" "$TMP/fold.set" | sed 's/^/only-base: /'
  comm -13 "$TMP/base.set" "$TMP/fold.set" | sed 's/^/only-folded: /'
fi
echo "fails: base $BF folded $FF"
echo "moved-bytes: $SAME blocks identical"
echo "$RM"
echo "wall seconds on this box (one suite at a time): folded members on the base $BASE_S, their folded targets $FOLD_S"
cat "$TMP/report.tool"
if [ "$BAD" = 0 ]; then echo "suite-fold-batch: ok, nothing committed"; exit 0; fi
echo "suite-fold-batch: COMPARE FAILED; the working tree keeps the fold output for reading, nothing committed"
exit 1
