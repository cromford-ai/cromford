#!/bin/bash
# tests/tracker-direct-classes.bh-11621-test.sh — BH-11621 (slice C3 of #11453,
# "the final allowlist"): every path on the BH-7919 tracker-direct allowlist
# (tests/fixtures/tracker-direct-allowlist.txt) has a class, and the
# ticket-targeting class is empty.
#
# THE CLASS TABLE tests/fixtures/tracker-direct-allowlist.classes.tsv holds one
# row per allowlist path: `<path> TAB <class> TAB <reason>`. `#` lines and blank
# lines are comments. The class vocabulary is closed:
#   probe-only     the file only checks that a tracker answers, or defines the
#                  fleet.conf board_prefix field. The set is pinned below.
#   pr-surface     every scanned line aims the /issues endpoint at a PULL
#                  REQUEST (labels, comments, search with is:pr / type:pr).
#   owned-by #<n>  the file reads or writes a TICKET directly, and ticket #n is
#                  the work that moves it onto bin/lib/tracker.sh.
# A ticket-targeting file with no owner has no class. `ticket`, an empty class
# or any other value fails: that is the pin "the ticket-targeting class is
# empty".
#
# The scan is the BH-7919 ratchet's own tdc_scan, read out of that suite at run
# time, so the two suites can never scan differently.
#
#   P1  this checkout: every allowlist path has exactly one row
#   P2  the vocabulary: good values pass, bad values fail and name the row
#   P3  the real table has 0 rows outside the vocabulary; a `ticket` row fails
#   P4  pr-surface is refused for a file whose scan holds a ticket-shaped line
#   P5  a row whose path left the allowlist is a NOTE, not a failure
#   P6  the probe-only set is pinned; a new probe-only row fails
#   P7  the table's shape: sorted, unique, three fields, a short reason, bin/
#   P8  the seven #7922 C2 files, while listed, are owned-by #7922
#   P9  no network call, and nothing written outside the scratch tree
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/tracker-direct-classes.bh-11621-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
ALLOW="$SRC/tests/fixtures/tracker-direct-allowlist.txt"
CLASSES="$SRC/tests/fixtures/tracker-direct-allowlist.classes.tsv"
RATCHET="$SRC/tests/tracker-direct-calls-ratchet.bh-7919-test.sh"

# P9: a gh or curl call anywhere below is recorded, never sent.
NETLOG="$T/net.log"; : > "$NETLOG"
gh()   { printf 'gh %s\n' "$*" >> "$NETLOG"; return 1; }
curl() { printf 'curl %s\n' "$*" >> "$NETLOG"; return 1; }
export -f gh curl; export NETLOG
git_state() { git -C "$SRC" status --porcelain --untracked-files=all 2>/dev/null; }
BEFORE=$(git_state)

# The BH-7919 scan, taken from its suite so the two cannot drift.
eval "$(sed -n '/^tdc_scan() {/,/^}/p' "$RATCHET")"
if [ "$(type -t tdc_scan)" != function ]; then
  echo "FAIL: tdc_scan was not found in $RATCHET"; exit 1
fi

# The probe-only set (#7923: the conformance probe, the gh-shim guard; plus the
# smoke probe of the machine bootstrap and the files that define the field).
TDCC_PROBE_DEFAULT="bin/board-conformance.sh
bin/bootstrap-machine.sh
bin/fleet-conf.sh
bin/lib/gh-shim/followup-guard.sh
bin/lib/registry.sh
bin/registry-export.sh
bin/registry-seed.sh
bin/registry.sh"
# The #7922 C2 files (comment 7189551257 of #7923).
TDCC_7922_C2="bin/decompose-parent-close.sh
bin/lib/file-children.sh
bin/lib/rollout-refusal.sh
bin/lib/slice-closeout.sh
bin/lib/slice-remainder.sh
bin/run-decompose.sh
bin/run-rollout.sh"

# tdcc_rows <classes> — the data rows, comments and blank lines dropped.
tdcc_rows() { grep -vE '^[[:space:]]*(#|$)' "$1"; }
# tdcc_trim <s> — leading and trailing blanks removed.
tdcc_trim() { local s="$1"; s="${s#"${s%%[![:space:]]*}"}"; printf '%s' "${s%"${s##*[![:space:]]}"}"; }

# tdcc_check <tree> <allowlist> <classes> — rc 0 when every rule holds.
# Prints `class: FAIL <why>` for each failure and `class: NOTE <why>` for each
# note. TDCC_PROBE (newline list) overrides the pinned probe-only set.
tdcc_check() {
  local tree="$1" list="$2" cls="$3" rc=0 rows listed scan p c why n k seen=""
  local probe="${TDCC_PROBE:-$TDCC_PROBE_DEFAULT}"
  fail() { printf 'class: FAIL %s\n' "$1"; rc=1; }
  rows=$(tdcc_rows "$cls")
  [ -n "$rows" ] || { fail "the class table $cls has no rows"; return 1; }
  listed=$(sed -e 's/[[:space:]]*$//' "$list" | grep -vE '^[[:space:]]*(#|$)' | LC_ALL=C sort -u)
  scan=$(tdc_scan "$tree")
  # P7 shape: sorted and unique by path.
  k=$(cut -f1 <<<"$rows")
  [ "$k" = "$(LC_ALL=C sort -u <<<"$k")" ] || fail "the table is not sorted (LC_ALL=C) and unique by path"
  while IFS= read -r line; do
    n=$(awk -F'\t' '{print NF}' <<<"$line")
    # cut, not read: IFS=$'\t' would fold an empty class into the next field.
    p=$(cut -f1 <<<"$line"); c=$(cut -f2 <<<"$line"); why=$(cut -f3 <<<"$line")
    if [ "$n" != 3 ]; then fail "row '$line' has $n fields, not 3 (path TAB class TAB reason)"; continue; fi
    case "$p" in bin/*) ;; *) fail "row $p: the path is not under bin/" ;; esac
    [ -n "$(tdcc_trim "$why")" ] || fail "row $p: the reason is empty"
    [ "${#why}" -le 120 ] || fail "row $p: the reason is ${#why} characters, more than 120"
    # P2/P3 vocabulary: the ticket-targeting class (no owner) must be empty.
    c=$(tdcc_trim "$c")
    if ! [[ "$c" =~ ^(probe-only|pr-surface|owned-by\ \#[0-9]+)$ ]]; then
      fail "row $p: class '$c' is not probe-only, pr-surface or owned-by #<n> (a ticket-targeting file needs an owner)"
      continue
    fi
    # P5 stale row.
    grep -qxF -- "$p" <<<"$listed" || printf 'class: NOTE %s is no longer on the allowlist; remove its row\n' "$p"
    case "$c" in
      pr-surface)
        # P4: a PR-surface file has no ticket-shaped scan line.
        local hit
        hit=$(awk -F'\t' -v p="$p" '$1 == p' <<<"$scan" | cut -f2- | awk '
          /(^|[^A-Za-z0-9_])board_prefix([^A-Za-z0-9_]|$)/ ||
          /(^|[^A-Za-z0-9_-])gh issue([^A-Za-z0-9_]|$)/ ||
          (/curl/ && (/\/tickets/ || /\/boards/)) { sub(/^[[:space:]]*/, ""); print; exit }')
        [ -z "$hit" ] || fail "row $p: pr-surface, but the scan holds a ticket-shaped line: $hit"
        ;;
      probe-only)
        # P6: the probe-only set is pinned.
        grep -qxF -- "$p" <<<"$probe" || fail "row $p: probe-only, but it is not in the pinned probe-only set"
        ;;
    esac
    # P8: the #7922 C2 remainder keeps its owner.
    if grep -qxF -- "$p" <<<"$TDCC_7922_C2" && grep -qxF -- "$p" <<<"$listed" && [ "$c" != "owned-by #7922" ]; then
      fail "row $p: a #7922 C2 file must be owned-by #7922, not '$c'"
    fi
  done <<<"$rows"
  # P1 coverage: every listed path has a row.
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    grep -qxF -- "$p" <<<"$k" || fail "allowlist path $p has no row in the class table"
  done <<<"$listed"
  # P6: a pinned probe-only path that is not classed probe-only is a NOTE.
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    awk -F'\t' -v p="$p" '$1 == p { sub(/[[:space:]]+$/, "", $2); if ($2 == "probe-only") f = 1 } END { exit !f }' <<<"$rows" \
      || printf 'class: NOTE pinned probe-only path %s has no probe-only row\n' "$p"
  done <<<"$probe"
  return "$rc"
}

# ---- P1/P3/P4/P7/P8: this checkout --------------------------------------------------------
if [ -r "$CLASSES" ]; then ok; else bad "P1 the class table $CLASSES is missing"; fi
if [ -r "$CLASSES" ]; then
  out=$(tdcc_check "$SRC" "$ALLOW" "$CLASSES"); rc=$?
  if [ "$rc" = 0 ]; then ok; else bad "P1 the class table does not pass on this checkout:"; grep 'class: FAIL' <<<"$out"; fi
  grep 'class: NOTE' <<<"$out" | sed 's/^/NOTE: /'
  # P1: exactly one row per allowlist path, and no more paths than rows.
  nl=$(grep -cvE '^[[:space:]]*(#|$)' "$ALLOW"); nr=$(tdcc_rows "$CLASSES" | wc -l | tr -d ' ')
  [ "$nl" = "$nr" ] && ok || bad "P1 the allowlist lists $nl paths, the class table has $nr rows"
  # P3: the real table has 0 rows outside the vocabulary.
  outside=$(tdcc_rows "$CLASSES" | cut -f2 | sed -e 's/[[:space:]]*$//' | grep -cvE '^(probe-only|pr-surface|owned-by #[0-9]+)$')
  [ "$outside" = 0 ] && ok || bad "P3 the real table has $outside rows outside the vocabulary"
  # P3b: one row of a copy of the real table changed to `ticket` fails and is named.
  victim=$(tdcc_rows "$CLASSES" | awk -F'\t' '$2 ~ /^owned-by/ {print $1; exit}')
  awk -F'\t' -v OFS='\t' -v v="$victim" '$1 == v {$2 = "ticket"} {print}' "$CLASSES" > "$T/p3b.tsv"
  out=$(tdcc_check "$SRC" "$ALLOW" "$T/p3b.tsv"); rc=$?
  [ "$rc" != 0 ] && ok || bad "P3b a 'ticket' row in a copy of the real table must fail"
  grep -qF "class: FAIL row $victim: class 'ticket'" <<<"$out" && ok || bad "P3b the failure must name $victim: $out"
fi

# ---- scratch tree for P2, P4-P8 ------------------------------------------------------------
X="$T/x"; mkdir -p "$X/bin"
printf '#!/bin/bash\ngh api -X DELETE "repos/$slug/issues/$num/labels/x"\n' > "$X/bin/x-pr.sh"
printf '#!/bin/bash\ngh_rest GET "repos/$r/issues/$n"\n' > "$X/bin/x-ticket.sh"
printf '#!/bin/bash\nbp=$(fleet-conf.sh "$p" board_prefix)\n' > "$X/bin/x-probe.sh"
printf 'bin/x-pr.sh\nbin/x-probe.sh\nbin/x-ticket.sh\n' > "$T/allow.txt"
# table <pr class> <probe class> <ticket class> — a scratch table in $T/t.tsv.
table() {
  printf '# comment\n\n' > "$T/t.tsv"
  printf 'bin/x-pr.sh\t%s\tL3 labels on the PR\n' "$1" >> "$T/t.tsv"
  printf 'bin/x-probe.sh\t%s\tL1 probe\n' "$2" >> "$T/t.tsv"
  printf 'bin/x-ticket.sh\t%s\tL5 the ticket\n' "$3" >> "$T/t.tsv"
}
export TDCC_PROBE="bin/x-probe.sh"

# ---- P2: the vocabulary --------------------------------------------------------------------
table pr-surface probe-only 'owned-by #11452'
out=$(tdcc_check "$X" "$T/allow.txt" "$T/t.tsv"); rc=$?
[ "$rc" = 0 ] && ok || bad "P2 probe-only, pr-surface and owned-by #11452 must pass: $out"
table 'pr-surface ' probe-only 'owned-by #7923'
out=$(tdcc_check "$X" "$T/allow.txt" "$T/t.tsv"); rc=$?
[ "$rc" = 0 ] && ok || bad "P2 a trailing space on a class must be trimmed: $out"
for v in 'owned-by' 'owned-by 11452' 'owned-by #' 'owned-by #11452 extra' 'PR-surface' '' 'ticket' 'owned-by #12a'; do
  table pr-surface probe-only "$v"
  out=$(tdcc_check "$X" "$T/allow.txt" "$T/t.tsv"); rc=$?
  [ "$rc" != 0 ] && ok || bad "P2 class '$v' must fail"
  grep -qF "class: FAIL row bin/x-ticket.sh: class '$v'" <<<"$out" && ok || bad "P2 the failure for '$v' must name the row: $out"
done
table PR-surface probe-only 'owned-by #1'
out=$(tdcc_check "$X" "$T/allow.txt" "$T/t.tsv"); rc=$?
[ "$rc" != 0 ] && grep -qF "row bin/x-pr.sh: class 'PR-surface'" <<<"$out" && ok || bad "P2 'PR-surface' (case) must fail on its row: $out"

# ---- P4: pr-surface against the scan --------------------------------------------------------
cp "$X/bin/x-pr.sh" "$T/x-pr.orig"
for extra in 'bp=$(fleet-conf.sh "$p" board_prefix)' 'curl -s "$base/boards/$b/tickets"' 'gh issue comment "$n" --body x'; do
  cp "$T/x-pr.orig" "$X/bin/x-pr.sh"; printf '%s\n' "$extra" >> "$X/bin/x-pr.sh"
  table pr-surface probe-only 'owned-by #7923'
  out=$(tdcc_check "$X" "$T/allow.txt" "$T/t.tsv"); rc=$?
  [ "$rc" != 0 ] && ok || bad "P4 pr-surface must fail for a file with: $extra"
  grep -qF "class: FAIL row bin/x-pr.sh: pr-surface, but the scan holds a ticket-shaped line: $extra" <<<"$out" && ok \
    || bad "P4 the failure must name the row and the line '$extra': $out"
done
cp "$T/x-pr.orig" "$X/bin/x-pr.sh"
# The same file classed owned-by passes (a ticket line may sit in an owned file).
printf 'gh issue comment "$n" --body x\n' >> "$X/bin/x-pr.sh"
table 'owned-by #7923' probe-only 'owned-by #7923'
out=$(tdcc_check "$X" "$T/allow.txt" "$T/t.tsv"); rc=$?
[ "$rc" = 0 ] && ok || bad "P4 an owned-by row with a ticket line must pass: $out"
cp "$T/x-pr.orig" "$X/bin/x-pr.sh"

# ---- P5: a stale row --------------------------------------------------------------------------
table pr-surface probe-only 'owned-by #11619'
printf 'bin/x-pr.sh\nbin/x-probe.sh\n' > "$T/allow-short.txt"
out=$(tdcc_check "$X" "$T/allow-short.txt" "$T/t.tsv"); rc=$?
[ "$rc" = 0 ] && ok || bad "P5 a stale row must not fail: $out"
grep -qxF 'class: NOTE bin/x-ticket.sh is no longer on the allowlist; remove its row' <<<"$out" && ok || bad "P5 the stale NOTE is missing: $out"
# The reverse: a listed path with no row fails and is named.
printf 'bin/x-gone.sh\n' >> "$T/allow.txt"
out=$(tdcc_check "$X" "$T/allow.txt" "$T/t.tsv"); rc=$?
[ "$rc" != 0 ] && grep -qxF 'class: FAIL allowlist path bin/x-gone.sh has no row in the class table' <<<"$out" && ok \
  || bad "P1 a listed path with no row must fail and be named: $out"
printf 'bin/x-pr.sh\nbin/x-probe.sh\nbin/x-ticket.sh\n' > "$T/allow.txt"

# ---- P6: the probe-only pin ------------------------------------------------------------------
printf '#!/bin/bash\nbp=$(fleet-conf.sh "$p" board_prefix)\n' > "$X/bin/x-new.sh"
printf 'bin/x-new.sh\nbin/x-pr.sh\nbin/x-probe.sh\nbin/x-ticket.sh\n' > "$T/allow-new.txt"
table pr-surface probe-only 'owned-by #7923'
{ printf 'bin/x-new.sh\tprobe-only\tL1 a new probe\n'; grep -v '^#' "$T/t.tsv" | grep .; } > "$T/t-new.tsv"
out=$(tdcc_check "$X" "$T/allow-new.txt" "$T/t-new.tsv"); rc=$?
[ "$rc" != 0 ] && grep -qxF 'class: FAIL row bin/x-new.sh: probe-only, but it is not in the pinned probe-only set' <<<"$out" && ok \
  || bad "P6 a new probe-only row outside the pinned set must fail: $out"
out=$(TDCC_PROBE=$'bin/x-probe.sh\nbin/x-left.sh' tdcc_check "$X" "$T/allow.txt" "$T/t.tsv"); rc=$?
[ "$rc" = 0 ] && grep -qxF 'class: NOTE pinned probe-only path bin/x-left.sh has no probe-only row' <<<"$out" && ok \
  || bad "P6 a pinned path with no row must be a NOTE, not a failure: $out"
# The real table's probe-only set is exactly the pinned set.
if [ -r "$CLASSES" ]; then
  got=$(tdcc_rows "$CLASSES" | awk -F'\t' '$2 ~ /^probe-only[[:space:]]*$/ {print $1}')
  [ "$got" = "$TDCC_PROBE_DEFAULT" ] && ok || bad "P6 the real probe-only set is '$got', the pinned set is '$TDCC_PROBE_DEFAULT'"
fi

# ---- P7: shape --------------------------------------------------------------------------------
table pr-surface probe-only 'owned-by #7923'
{ grep -v 'x-pr' "$T/t.tsv"; grep 'x-pr' "$T/t.tsv"; } > "$T/t-unsorted.tsv"
out=$(tdcc_check "$X" "$T/allow.txt" "$T/t-unsorted.tsv"); rc=$?
[ "$rc" != 0 ] && grep -qF 'not sorted (LC_ALL=C) and unique' <<<"$out" && ok || bad "P7 an unsorted table must fail: $out"
{ cat "$T/t.tsv"; printf 'bin/x-ticket.sh\towned-by #7923\tdup\n'; } > "$T/t-dup.tsv"
out=$(tdcc_check "$X" "$T/allow.txt" "$T/t-dup.tsv"); rc=$?
[ "$rc" != 0 ] && grep -qF 'not sorted (LC_ALL=C) and unique' <<<"$out" && ok || bad "P7 a duplicate path must fail: $out"
sed 's/\tL5 the ticket$//' "$T/t.tsv" > "$T/t-2f.tsv"
out=$(tdcc_check "$X" "$T/allow.txt" "$T/t-2f.tsv"); rc=$?
[ "$rc" != 0 ] && grep -qF 'has 2 fields, not 3' <<<"$out" && ok || bad "P7 a two-field row must fail: $out"
long=$(printf 'r%.0s' $(seq 121))
sed "s/\tL5 the ticket\$/\t$long/" "$T/t.tsv" > "$T/t-long.tsv"
out=$(tdcc_check "$X" "$T/allow.txt" "$T/t-long.tsv"); rc=$?
[ "$rc" != 0 ] && grep -qF 'row bin/x-ticket.sh: the reason is 121 characters' <<<"$out" && ok || bad "P7 a 121-character reason must fail: $out"
sed 's/\tL5 the ticket$/\t  /' "$T/t.tsv" > "$T/t-empty.tsv"
out=$(tdcc_check "$X" "$T/allow.txt" "$T/t-empty.tsv"); rc=$?
[ "$rc" != 0 ] && grep -qF 'row bin/x-ticket.sh: the reason is empty' <<<"$out" && ok || bad "P7 an empty reason must fail: $out"
{ printf 'aaa/x.sh\towned-by #7923\tnot bin\n'; grep -v '^#' "$T/t.tsv" | grep .; } > "$T/t-nobin.tsv"
out=$(tdcc_check "$X" "$T/allow.txt" "$T/t-nobin.tsv"); rc=$?
[ "$rc" != 0 ] && grep -qF 'row aaa/x.sh: the path is not under bin/' <<<"$out" && ok || bad "P7 a path outside bin/ must fail: $out"
printf '# only comments\n\n' > "$T/t-none.tsv"
out=$(tdcc_check "$X" "$T/allow.txt" "$T/t-none.tsv"); rc=$?
[ "$rc" != 0 ] && ok || bad "P7 a table with no rows must fail (an empty table is not a pass)"

# ---- P8: the #7922 C2 remainder ------------------------------------------------------------
mkdir -p "$X/bin/lib"
printf '#!/bin/bash\nprefix=$("$fcs" "$project" board_prefix)\n' > "$X/bin/lib/file-children.sh"
printf 'bin/lib/file-children.sh\nbin/x-pr.sh\nbin/x-probe.sh\nbin/x-ticket.sh\n' > "$T/allow-c2.txt"
for v in 'owned-by #7922' 'owned-by #7923'; do
  table pr-surface probe-only 'owned-by #7923'
  { printf 'bin/lib/file-children.sh\t%s\tL2 child filing\n' "$v"; grep -v '^#' "$T/t.tsv" | grep .; } > "$T/t-c2.tsv"
  out=$(tdcc_check "$X" "$T/allow-c2.txt" "$T/t-c2.tsv"); rc=$?
  if [ "$v" = 'owned-by #7922' ]; then
    [ "$rc" = 0 ] && ok || bad "P8 a C2 file owned-by #7922 must pass: $out"
  else
    [ "$rc" != 0 ] && grep -qF "row bin/lib/file-children.sh: a #7922 C2 file must be owned-by #7922, not 'owned-by #7923'" <<<"$out" && ok \
      || bad "P8 a C2 file owned by another ticket must fail: $out"
  fi
done
if [ -r "$CLASSES" ]; then
  while IFS= read -r p; do
    grep -qxF -- "$p" < <(grep -vE '^[[:space:]]*(#|$)' "$ALLOW") || continue
    c=$(awk -F'\t' -v p="$p" '$1 == p {print $2}' "$CLASSES")
    [ "$c" = 'owned-by #7922' ] && ok || bad "P8 the real row of $p is '$c', not owned-by #7922"
  done <<<"$TDCC_7922_C2"
fi
unset TDCC_PROBE

# ---- P9: hygiene ---------------------------------------------------------------------------
[ ! -s "$NETLOG" ] && ok || bad "P9 the suite made a network call: $(cat "$NETLOG")"
[ "$(git_state)" = "$BEFORE" ] && ok || bad "P9 the suite changed the checkout: $(diff <(printf '%s\n' "$BEFORE") <(git_state))"

echo "tracker-direct-classes.bh-11621: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
