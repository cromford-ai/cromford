#!/bin/bash
# bin/suite-fold.sh — fold the per-ticket shell suites of one topic into one
# topic suite (BH-10685, wave 1 of BH-10665).
#
#   bin/suite-fold.sh plan [--repo DIR] [--project P] [--prs FILE]
#   bin/suite-fold.sh fold <topic> [--write] [--repo DIR] [--project P]
#                          [--prs FILE] [--quarantine FILE]
#
# A MEMBER is a top-level file tests/<topic>.bh-<n>[.<m>...]-test.sh. The
# topic is the name before the ticket key, the key is BH-<n>[.<m>...].
#
# plan: one row per topic, tab-separated: topic, suite count, total lines, the
#   open PRs that change a member (`-` none, `?` when the PR snapshot is not
#   usable). Rows sort by suites desc, lines desc, topic asc.
#
# fold <topic>: a report of which members fold and which are skipped, and why.
#   With --write it writes tests/<topic>-test.sh, rewrites the registry rows
#   (config/suite-fold.registries.tsv) and deletes the folded members from the
#   working tree. Without --write it changes 0 files. It never commits: the
#   caller commits the target, the registry edits and the deletes as one change.
#
# A member folds only when all of these hold. The first rule that fails is the
# SKIP reason:
#   name            the file name matches the member pattern for this topic
#   prs-<state>     the PR snapshot is usable (not unread, incomplete, stale)
#   open-pr #N      no open PR (number > 0) in the snapshot changes the file
#   no-scratch      the file sources lib/scratch.sh
#   top-level-exit  no column-0 `exit` outside heredocs, the lib source line
#                   (`. .../lib/x.sh || exit N`) and the last code line
#   self-path       no $0, ${0, BASH_SOURCE or LINENO other than in
#                   dirname "$0" / dirname "${BASH_SOURCE[0]}"
#   quarantined     the basename is not in the quarantine list (--quarantine
#                   FILE, the CI_QUARANTINE value); no list = quarantine-unread
#   registry <f>    no refuse-mode registry names it; a rewrite-mode registry
#                   names it only as tests/<basename> (else `bare-name`)
#   unplaced <f>    no other tracked file names its basename
#
# The open-PR source is the hub snapshot ${HARNESS}/state/overlap-guard/
# <project>-prs.json (bin/overlap-guard.sh --refresh). This tool makes 0
# GitHub calls and 0 model calls.
#
# The folded suite runs each member in its own ( ) subshell, in key order, with
# the member text byte for byte between `# >>> suite-fold BH-<n> <path>` and
# `# <<< suite-fold BH-<n>`. Every line the fold itself prints starts with
# `suite-fold: `, so a folded run minus those lines equals the members' runs.
#
# Exit: 0 report written (also with 0 members folded); 1 topic refused or a
# write failed (no file changed); 2 usage.
set -uo pipefail
export LC_ALL=C
SELF=$(cd "$(dirname "$0")/.." && pwd)

usage() { sed -n '4,6p' "$0" >&2; exit 2; }

VERB="${1:-}"; [ $# -gt 0 ] && shift
case "$VERB" in plan|fold) ;; -h|--help) sed -n '2,47p' "$0"; exit 0 ;; *) usage ;; esac
TOPIC=""
if [ "$VERB" = fold ]; then
  TOPIC="${1:-}"; [ $# -gt 0 ] && shift
  [[ "$TOPIC" =~ ^[a-z0-9][a-z0-9._-]*$ ]] || { echo "suite-fold: fold needs a topic ([a-z0-9][a-z0-9._-]*)" >&2; usage; }
fi
# BH-10668: the default project is the harness's own, read from HARNESS_REPO
# (its default lives in the deployment defaults home), never a literal.
# shellcheck source=bin/lib/deployment.sh
. "${HARNESS_DEPLOYMENT_FILE-$SELF/bin/lib/deployment.sh}" || exit 2
REPO="$SELF"; PROJECT="${HARNESS_REPO##*/}"; PRS=""; QFILE=""; QSET=0; WRITE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --repo)       [ $# -ge 2 ] || usage; REPO="$2"; shift ;;
    --project)    [ $# -ge 2 ] || usage; PROJECT="$2"; shift ;;
    --prs)        [ $# -ge 2 ] || usage; PRS="$2"; shift ;;
    --quarantine) [ "$VERB" = fold ] && [ $# -ge 2 ] || usage; QFILE="$2"; QSET=1; shift ;;
    --write)      [ "$VERB" = fold ] || usage; WRITE=1 ;;
    *) echo "suite-fold: unknown argument $1" >&2; usage ;;
  esac
  shift
done
[ -d "$REPO/tests" ] || { echo "suite-fold: $REPO has no tests/ directory" >&2; exit 2; }
REPO=$(cd "$REPO" && pwd)
[ -n "$PRS" ] || PRS="${HARNESS:-/root/harness}/state/overlap-guard/$PROJECT-prs.json"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/suite-fold.XXXXXX") || exit 1
trap 'rm -rf "$TMP"' EXIT

# ── knob ─────────────────────────────────────────────────────────────────────
# SUITE_FOLD_PRS_MAX_AGE_S: settings row lib.suite-fold.SUITE_FOLD_PRS_MAX_AGE_S; 3600 is its fallback.
# Resolved the way bin/lib/pr-snapshot.sh resolves its knobs: lib_env_apply in
# a subshell, handing the value back on fd 3. Empty or not a number: 3600.
_sf_max_age=$(
  exec 3>&1
  command -v lib_env_apply >/dev/null 2>&1 || . "$SELF/bin/lib/lane-gate.sh" >/dev/null 2>&1 || exit 0
  if [ -z "${LANE_REGISTRY:-}" ] && [ ! -r "$(_lg_registry)" ] && . "$SELF/bin/lib/lanes-registry.sh" >/dev/null 2>&1; then
    LANE_REGISTRY=$(lanes_json_path "$SELF" 2>/dev/null) && export LANE_REGISTRY
  fi
  trap 'printf "%s" "${SUITE_FOLD_PRS_MAX_AGE_S:-}" >&3' EXIT
  lib_env_apply suite-fold >/dev/null 2>&1)
case "$_sf_max_age" in ''|*[!0-9]*) MAX_AGE=3600 ;; *) MAX_AGE=$((10#$_sf_max_age)) ;; esac

# ── the PR snapshot ──────────────────────────────────────────────────────────
# $TMP/pairs: `path<TAB>#number` for every open PR (number > 0). PRS_STATE is
# ok | unread (<why>) | incomplete | stale (age Ns > max Ms).
: > "$TMP/pairs"
PRS_STATE=ok
if [ ! -r "$PRS" ]; then
  PRS_STATE="unread (missing)"
elif ! jq -r 'if type == "array" then . else error("not an array") end
              | .[] | select(((.number // 0) | tonumber? // 0) > 0) | .number as $n
              | (.files // [])[] | (.path // empty) | [., "#\($n)"] | @tsv' "$PRS" > "$TMP/pairs" 2>/dev/null; then
  PRS_STATE="unread (jq)"; : > "$TMP/pairs"
elif [ -e "${PRS%.json}.incomplete" ]; then
  PRS_STATE=incomplete
else
  _mt=$(stat -c %Y "$PRS" 2>/dev/null) || _mt=0
  _age=$(( $(date +%s) - _mt ))
  [ "$_age" -le "$MAX_AGE" ] || PRS_STATE="stale (age ${_age}s > max ${MAX_AGE}s)"
fi
PRS_WORD=${PRS_STATE%% *}

# prs_of <path> — the open PRs that change <path>, `#a,#b` (numeric order), or empty
prs_of() {
  awk -F'\t' -v p="$1" '$1 == p { print substr($2, 2) }' "$TMP/pairs" | sort -un | sed 's/^/#/' | paste -sd, -
}

MEMBER_RE='^tests/([a-z0-9][a-z0-9._-]*)\.bh-([0-9]+(\.[0-9]+)*)-test\.sh$'

# sortkey <n[.m...]> — zero-padded so plain sort is numeric per part
sortkey() { awk -F. '{ s = ""; for (i = 1; i <= NF; i++) s = s sprintf("%010d.", $i); print s }' <<<"$1"; }

# ── plan ─────────────────────────────────────────────────────────────────────
if [ "$VERB" = plan ]; then
  : > "$TMP/members"
  for f in "$REPO"/tests/*.bh-*-test.sh; do
    [ -f "$f" ] || continue
    rel="tests/${f##*/}"
    [[ "$rel" =~ $MEMBER_RE ]] || continue
    n=$(awk 'END { print NR }' "$f")
    if [ "$PRS_STATE" = ok ]; then p=$(prs_of "$rel"); else p="?"; fi
    printf '%s\t%s\t%s\n' "${BASH_REMATCH[1]}" "$n" "${p}" >> "$TMP/members"
  done
  awk -F'\t' '
    { c[$1]++; l[$1] += $2
      if ($3 == "?") q[$1] = 1
      else if ($3 != "") { k = split($3, a, ","); for (i = 1; i <= k; i++) pr[$1, a[i]] = 1; has[$1] = 1 } }
    END {
      for (t in c) {
        s = ""
        if (t in q) s = "?"
        else if (t in has) { for (key in pr) { split(key, b, SUBSEP); if (b[1] == t) s = s (s == "" ? "" : "\n") b[2] } }
        else s = "-"
        gsub(/\n/, " ", s)
        printf "%s\t%d\t%d\t%s\n", t, c[t], l[t], s
      } }' "$TMP/members" > "$TMP/rows"
  # the PR column of a topic: numeric order, comma-joined
  while IFS=$'\t' read -r t c l s; do
    case "$s" in '-'|'?') ;; *) s=$(tr ' ' '\n' <<<"$s" | sed 's/^#//' | sort -un | sed 's/^/#/' | paste -sd, -) ;; esac
    printf '%s\t%s\t%s\t%s\n' "$t" "$c" "$l" "$s"
  done < "$TMP/rows" | sort -t$'\t' -k2,2nr -k3,3nr -k1,1 > "$TMP/sorted"
  echo "suite-fold plan: $(awk 'END { print NR }' "$TMP/sorted") topics, $(awk 'END { print NR }' "$TMP/members") suites, prs=$PRS_STATE"
  printf '# topic\tsuites\tlines\topen_prs\n'
  cat "$TMP/sorted"
  exit 0
fi

# ── fold ─────────────────────────────────────────────────────────────────────
TARGET="tests/$TOPIC-test.sh"
HEADER_LINE="# suite-fold: topic=$TOPIC"
MODE=dry-run; [ "$WRITE" = 1 ] && MODE=write
echo "suite-fold fold $TOPIC: target $TARGET prs=$PRS_STATE mode=$MODE"
refuse() { echo "REFUSE $TARGET $1"; echo "suite-fold: $TOPIC refused ($1), files changed 0"; exit 1; }

if [ -e "$REPO/$TARGET" ] && ! grep -qxF "$HEADER_LINE" "$REPO/$TARGET"; then refuse target-not-fold; fi
if [ "$PRS_STATE" = ok ]; then tp=$(prs_of "$TARGET"); [ -z "$tp" ] || refuse "target-open-pr $tp"; fi

# the registry table: <path or glob> TAB <rewrite|refuse> TAB <why>
REGTAB="$REPO/config/suite-fold.registries.tsv"
[ -r "$REGTAB" ] || refuse registries-unread
: > "$TMP/reg"
while IFS=$'\t' read -r g m _; do
  case "$g" in ''|'#'*) continue ;; esac
  case "$m" in rewrite|refuse) ;; *) refuse "registries-bad-mode $g" ;; esac
  # shellcheck disable=SC2086 # the glob is the point
  for f in $(cd "$REPO" && compgen -G "$g"); do [ -f "$REPO/$f" ] && printf '%s\t%s\n' "$f" "$m" >> "$TMP/reg"; done
done < "$REGTAB"
sort -u -o "$TMP/reg" "$TMP/reg"

# tokscan <basename> <file> — `bare` when the file names the basename other than
# as tests/<basename>, `path` when only as tests/<basename>, nothing otherwise.
# A name character (A-Za-z0-9._-) on either side means another name, not this one.
tokscan() {
  awk -v b="$1" '
    function nm(ch) { return ch != "" && ch ~ /[A-Za-z0-9._-]/ }
    { s = $0; off = 0
      while ((p = index(s, b)) > 0) {
        at = off + p
        pre = (at > 1) ? substr($0, at - 1, 1) : ""
        post = substr($0, at + length(b), 1)
        if (!nm(pre) && !nm(post)) {
          if (at > 6 && substr($0, at - 6, 6) == "tests/") found = 1; else bare = 1
        }
        s = substr(s, p + 1); off = at
      } }
    END { if (bare) print "bare"; else if (found) print "path" }' "$2"
}

# The member scan: the first column-0 `exit` line and the first self-path line.
read -r -d '' AWK_SCAN <<'AWK'
function selfpath(c,  t) {
  t = c
  gsub(/dirname[ \t]+(--[ \t]+)?"?(\$0|\$\{0\}|\$\{BASH_SOURCE\[0\]\}|\$\{BASH_SOURCE\}|\$BASH_SOURCE)"?/, "", t)
  return (t ~ /\$0|\$\{0|\$\{#0|BASH_SOURCE|LINENO/)
}
function topexit(c) {
  if (c ~ /^exit([ \t;]|$)/) return 1
  if (c ~ /(\|\||&&|;|\{)[ \t]*exit([ \t;}]|$)/) {
    if (c ~ /^(\.|source)[ \t].*lib\/[A-Za-z0-9._-]+\.sh"?[ \t]*\|\|[ \t]*exit[ \t]+[0-9]+[ \t]*(#.*)?$/) return 0
    return 1
  }
  return 0
}
{ L[NR] = $0 }
END {
  last = 0
  for (i = NR; i >= 1; i--) if (L[i] !~ /^[ \t]*(#.*)?$/) { last = i; break }
  hd = ""; ex = 0; sp = 0
  for (i = 1; i <= NR; i++) {
    l = L[i]
    if (hd != "") {
      t = l; if (hdtab) sub(/^\t+/, "", t)
      if (t == hd) { hd = ""; continue }
      if (!hdq && !sp && selfpath(l)) sp = i
      continue
    }
    if (l ~ /^[ \t]*#/) continue
    c = l; gsub(/'[^']*'/, "''", c)
    if (!sp && selfpath(c)) sp = i
    if (!ex && i != last && c ~ /^[^ \t#]/ && topexit(c)) ex = i
    h = l; gsub(/<<<+/, "   ", h)
    if (match(h, /<<-?[ \t]*\\?['"]?[A-Za-z_][A-Za-z0-9_]*['"]?/)) {
      tok = substr(h, RSTART, RLENGTH)
      hdtab = (tok ~ /^<<-/); hdq = (tok ~ /['"\\]/)
      sub(/^<<-?[ \t]*/, "", tok); gsub(/['"\\]/, "", tok)
      hd = tok
    }
  }
  print ex "\t" sp
}
AWK

QTOK=""
if [ "$QSET" = 1 ] && [ -r "$QFILE" ]; then
  QTOK=$(tr ', \t' '\n\n\n' < "$QFILE" | awk 'NF { n = split($1, a, "/"); print a[n] }' | sort -u)
  QREAD=1
else
  QREAD=0
fi

# ── members ──────────────────────────────────────────────────────────────────
: > "$TMP/list"
shopt -s nocaseglob
for f in "$REPO"/tests/"$TOPIC".bh-*-test.sh; do
  [ -f "$f" ] || continue
  rel="tests/${f##*/}"
  if [[ "$rel" =~ $MEMBER_RE ]] && [ "${BASH_REMATCH[1]}" = "$TOPIC" ]; then
    printf '%s\t%s\tBH-%s\n' "$(sortkey "${BASH_REMATCH[2]}")" "$rel" "${BASH_REMATCH[2]}" >> "$TMP/list"
  else
    printf '%s\t%s\t-\n' "~$rel" "$rel" >> "$TMP/list"
  fi
done
shopt -u nocaseglob
sort -o "$TMP/list" "$TMP/list"

# Pass 1: rules 1-7 per member. Pass 2: rule 8 (one git grep for all members).
: > "$TMP/verdict"
while IFS=$'\t' read -r _ rel key; do
  base=${rel#tests/}; why=""
  if [ "$key" = - ]; then why=name
  elif [ "$PRS_STATE" != ok ]; then why="prs-$PRS_WORD"
  else
    p=$(prs_of "$rel"); [ -z "$p" ] || why="open-pr $p"
  fi
  if [ -z "$why" ] && ! grep -qE '^[[:space:]]*(\.|source)[[:space:]].*lib/scratch\.sh' "$REPO/$rel"; then why=no-scratch; fi
  if [ -z "$why" ]; then
    IFS=$'\t' read -r ex sp < <(awk "$AWK_SCAN" "$REPO/$rel")
    if [ "${ex:-0}" != 0 ]; then why="top-level-exit line $ex"
    elif [ "${sp:-0}" != 0 ]; then why="self-path line $sp"; fi
  fi
  if [ -z "$why" ]; then
    if [ "$QREAD" = 0 ]; then why=quarantine-unread
    elif grep -qxF "$base" <<<"$QTOK"; then why=quarantined; fi
  fi
  if [ -z "$why" ]; then
    while IFS=$'\t' read -r rf rm_; do
      r=$(tokscan "$base" "$REPO/$rf")
      [ -n "$r" ] || continue
      if [ "$rm_" = refuse ]; then why="registry $rf"; break; fi
      if [ "$r" = bare ]; then why="registry $rf bare-name"; break; fi
    done < "$TMP/reg"
  fi
  printf '%s\t%s\t%s\n' "$rel" "$key" "$why" >> "$TMP/verdict"
done < "$TMP/list"

# rule 8: a tracked file outside the member, the target and the registries
mapfile -t CAND < <(awk -F'\t' '$3 == "" { print $1 }' "$TMP/verdict")
if [ "${#CAND[@]}" -gt 0 ]; then
  gargs=(); for rel in "${CAND[@]}"; do gargs+=(-e "${rel#tests/}"); done
  git -C "$REPO" grep -lF "${gargs[@]}" > "$TMP/hits" 2>/dev/null
  grc=$?
  if [ "$grc" -gt 1 ]; then
    # not a git repo, or git failed: nothing can be proven placed
    awk -F'\t' 'BEGIN { OFS = "\t" } $3 == "" { $3 = "unplaced git-grep-failed" } { print }' "$TMP/verdict" > "$TMP/v2" && mv "$TMP/v2" "$TMP/verdict"
  else
    awk -F'\t' '{ print $1 }' "$TMP/reg" > "$TMP/regfiles"
    : > "$TMP/v2"
    while IFS=$'\t' read -r rel key why; do
      if [ -z "$why" ]; then
        base=${rel#tests/}
        while IFS= read -r hf; do
          [ "$hf" = "$rel" ] || [ "$hf" = "$TARGET" ] && continue
          grep -qxF "$hf" "$TMP/regfiles" && continue
          [ -n "$(tokscan "$base" "$REPO/$hf")" ] && { why="unplaced $hf"; break; }
        done < "$TMP/hits"
      fi
      printf '%s\t%s\t%s\n' "$rel" "$key" "$why" >> "$TMP/v2"
    done < "$TMP/verdict"
    mv "$TMP/v2" "$TMP/verdict"
  fi
fi

# ── compose ──────────────────────────────────────────────────────────────────
# Old blocks (re-fold) are kept byte for byte, keyed by their sort key.
mkdir -p "$TMP/blocks"
if [ -e "$REPO/$TARGET" ]; then
  awk -v d="$TMP/blocks" '
    function sk(k,   n, a, i, s) { n = split(k, a, "."); s = ""; for (i = 1; i <= n; i++) s = s sprintf("%010d.", a[i]); return s }
    /^# >>> suite-fold BH-[0-9.]+ / { if (cur != "") bad = 1; k = $4; sub(/^BH-/, "", k); cur = d "/" sk(k); printf "" > cur }
    cur != "" { print >> cur }
    /^# <<< suite-fold BH-[0-9.]+$/ { if (cur == "") bad = 1; close(cur); cur = "" }
    END { if (cur != "" || bad) exit 1 }' "$REPO/$TARGET" || refuse target-malformed
fi
FOLDED=0; SKIPPED=0
while IFS=$'\t' read -r rel key why; do
  if [ -n "$why" ]; then SKIPPED=$((SKIPPED + 1)); continue; fi
  sk=$(sortkey "${key#BH-}")
  if [ -e "$TMP/blocks/$sk" ]; then
    awk -F'\t' -v r="$rel" 'BEGIN { OFS = "\t" } $1 == r { $3 = "in-target" } { print }' "$TMP/verdict" > "$TMP/v2" && mv "$TMP/v2" "$TMP/verdict"
    SKIPPED=$((SKIPPED + 1)); continue
  fi
  FOLDED=$((FOLDED + 1))
  {
    printf '# >>> suite-fold %s %s\n(\n' "$key" "$rel"
    awk 'NR == 1 && /^#!/ { next } { print }' "$REPO/$rel"
    printf ')\n_suite_fold_done %s %s $?\n# <<< suite-fold %s\n' "$key" "$rel" "$key"
  } > "$TMP/blocks/$sk"
done < <(cat "$TMP/verdict")

NBLOCKS=$(find "$TMP/blocks" -type f | wc -l)
{
  printf '#!/bin/bash\n'
  printf '# %s — generated by bin/suite-fold.sh (BH-10665) from the\n' "$TARGET"
  printf '# per-ticket suites of topic %s. Each block is one former suite, run in its\n' "$TOPIC"
  printf '# own subshell, so blocks share no state. Edit a block in place.\n'
  printf '%s\n' "$HEADER_LINE"
  printf 'SUITE_FOLD_FAIL=0\nSUITE_FOLD_FAILED=""\n'
  # shellcheck disable=SC2016 # the line is written verbatim into the folded suite
  printf '%s\n' '_suite_fold_done() { if [ "$3" -ne 0 ]; then SUITE_FOLD_FAIL=$((SUITE_FOLD_FAIL+1)); SUITE_FOLD_FAILED="$SUITE_FOLD_FAILED $1"; echo "suite-fold: FAIL $1 ($2) exit $3"; fi; }'
  for b in $(find "$TMP/blocks" -type f -printf '%f\n' | sort); do printf '\n'; cat "$TMP/blocks/$b"; done
  printf '\n'
  # shellcheck disable=SC2016
  printf 'echo "suite-fold: %s %s blocks, $SUITE_FOLD_FAIL failed${SUITE_FOLD_FAILED}"\n' "$TOPIC" "$NBLOCKS"
  # shellcheck disable=SC2016
  printf '%s\n' '[ "$SUITE_FOLD_FAIL" -eq 0 ]'
} > "$TMP/target"
if [ "$FOLDED" -gt 0 ]; then bash -n "$TMP/target" 2>/dev/null || refuse bash-n; fi

# ── registry rewrite (into temp copies) ──────────────────────────────────────
NEWTOK="$TARGET"
: > "$TMP/regchanged"; : > "$TMP/regreport"
while IFS=$'\t' read -r rf rm_; do
  [ "$rm_" = rewrite ] || continue
  cp "$REPO/$rf" "$TMP/r.cur"
  while IFS=$'\t' read -r rel key why; do
    [ -z "$why" ] || continue
    [ "$(tokscan "${rel#tests/}" "$TMP/r.cur")" = path ] || continue
    awk -v old="$rel" -v new="$NEWTOK" '
      function nm(ch) { return ch != "" && ch ~ /[A-Za-z0-9._-]/ }
      { out = ""; s = $0; changed = 0
        while ((p = index(s, old)) > 0) {
          pre = (p > 1) ? substr(s, p - 1, 1) : (out == "" ? "" : substr(out, length(out), 1))
          post = substr(s, p + length(old), 1)
          if (!nm(pre) && !nm(post)) { out = out substr(s, 1, p - 1) new; changed = 1 }
          else out = out substr(s, 1, p - 1 + length(old))
          s = substr(s, p + length(old))
        }
        out = out s
        if (changed && (out in seen)) next
        seen[out] = 1; print out }' "$TMP/r.cur" > "$TMP/r.next" || refuse "write-failed $rf"
    mv "$TMP/r.next" "$TMP/r.cur"
    printf 'REG  %s %s -> %s\n' "$rf" "$rel" "$NEWTOK" >> "$TMP/regreport"
  done < "$TMP/verdict"
  if ! cmp -s "$TMP/r.cur" "$REPO/$rf"; then
    n=$(wc -l < "$TMP/regchanged")
    cp "$TMP/r.cur" "$TMP/reg.$n"
    printf '%s\n' "$rf" >> "$TMP/regchanged"
  fi
done < "$TMP/reg"

# ── report and write ─────────────────────────────────────────────────────────
while IFS=$'\t' read -r rel key why; do
  if [ -z "$why" ]; then echo "FOLD $rel $key"
  elif [ "$key" = - ]; then echo "SKIP $rel $why"
  else echo "SKIP $rel $key $why"; fi
done < "$TMP/verdict"
cat "$TMP/regreport"
while IFS=$'\t' read -r rel _ why; do
  [ -z "$why" ] && echo "TEST-CHANGE: $rel — folded into $TARGET; cases moved, no assertion changed"
done < "$TMP/verdict"

WOULD=0
[ "$FOLDED" -gt 0 ] && ! cmp -s "$TMP/target" "$REPO/$TARGET" && WOULD=$((WOULD + 1))
WOULD=$((WOULD + $(wc -l < "$TMP/regchanged") + FOLDED))
if [ "$WRITE" = 0 ]; then
  echo "suite-fold: $TOPIC folded $FOLDED, skipped $SKIPPED, files changed 0, would change $WOULD"
  exit 0
fi

CHANGED=0
if [ "$FOLDED" -gt 0 ] && ! cmp -s "$TMP/target" "$REPO/$TARGET"; then
  cp "$TMP/target" "$REPO/$TARGET.suite-fold.tmp" && chmod 755 "$REPO/$TARGET.suite-fold.tmp" \
    && mv -f "$REPO/$TARGET.suite-fold.tmp" "$REPO/$TARGET" \
    || { rm -f "$REPO/$TARGET.suite-fold.tmp"; refuse "write-failed $TARGET"; }
  CHANGED=$((CHANGED + 1))
fi
n=0
while IFS= read -r rf; do
  cp "$TMP/reg.$n" "$REPO/$rf.suite-fold.tmp" && mv -f "$REPO/$rf.suite-fold.tmp" "$REPO/$rf" \
    || { rm -f "$REPO/$rf.suite-fold.tmp"; echo "suite-fold: write failed on $rf after $CHANGED file(s) changed" >&2; exit 1; }
  CHANGED=$((CHANGED + 1)); n=$((n + 1))
done < "$TMP/regchanged"
while IFS=$'\t' read -r rel _ why; do
  [ -z "$why" ] || continue
  rm -f "$REPO/$rel" || { echo "suite-fold: delete failed on $rel after $CHANGED file(s) changed" >&2; exit 1; }
  CHANGED=$((CHANGED + 1))
done < "$TMP/verdict"
echo "suite-fold: $TOPIC folded $FOLDED, skipped $SKIPPED, files changed $CHANGED"
exit 0
