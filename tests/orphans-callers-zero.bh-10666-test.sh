#!/bin/bash
# tests/orphans-callers-zero.bh-10666-test.sh — BH-10666 acceptance 6 (slice
# C3, BH-11693): `bin/test-impact.sh orphans --callers` on this repo prints 0
# rows that nobody decided.
#
# The suite runs the REAL bin/test-impact.sh (bin/lib/orphans-callers.py)
# against this checkout with --root and judges every row:
#   Z1  test-impact must exit 0. rc 2 (no bin/, git read failed, bad knob) is
#       a FAIL; an empty answer is never read as "0 rows" unless rc is 0.
#   Z2  a row whose reason is not `expired:<date>` must be in PENDING, else
#       FAIL with the row and the three fixes.
#   Z3  an `expired:<date>` row is skipped with one note: the weekly
#       hotspot-split-ticket lane (bin/lib/oneoff-expire.sh) deletes it, and a
#       strict count would turn main red on the expiry date with no commit.
#   Z4  PENDING holds only the rows slices C1 (#11691: *-replay, *-report,
#       *-audit, *-study) and C2 (#11692: *-backfill, *-seed, *-enroll) still
#       own. An entry outside those suffixes is a FAIL. An entry the report no
#       longer prints is a note. With PENDING empty the suite is the strict
#       "0 rows" check.
#   Z5  one summary line, then PASS=<n> FAIL=<n>; exit 1 on any FAIL.
# F1-F5 prove the judge on fixture trees in the scratch dir (TI_TODAY pins the
# clock). No network: the suite runs local git and python3 only.
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/orphans-callers-zero.bh-10666-test.sh
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
TI="$DIR/bin/test-impact.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
command -v git >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 \
  || { echo "SKIP: git or python3 missing"; exit 0; }

# The C1/C2 rows still reported when this slice was built. Drop an entry when
# its slice decides it; never add a row of any other shape.
PENDING=(
  bin/always-eject-report.sh
  bin/cost-reprice-backfill.sh
  bin/cost-rows-acct-backfill.sh
  bin/data-lane-rereview-report.sh
  bin/decompose-overlap-report.sh
  bin/eject-clash-report.sh
  bin/group-findings-replay.sh
  bin/machine-enroll.sh
  bin/onboard-study.sh
  bin/patch-same-replay.sh
  bin/pool-never-wait-seed.sh
  bin/pr-owner-close-replay.sh
  bin/risk-tier-replay.sh
)

# pending_shape <path> — rc 0 when the path has a C1/C2 suffix.
pending_shape() {
  case "$1" in
    bin/*-replay.sh|bin/*-report.sh|bin/*-audit.sh|bin/*-study.sh|bin/*-backfill.sh|bin/*-seed.sh|bin/*-enroll.sh) return 0 ;;
  esac
  return 1
}

# judge <root> <pending...> — run the report on <root> and judge every row.
# Prints its findings; rc 0 = no undecided row, rc 1 = at least one FAIL.
judge() {
  local root="$1"; shift
  local out err rc path reason p live=0 pend=0 exp=0 bad_n=0 seen
  local -a pend_list=("$@")
  err=$(mktemp "$T/judge-err.XXXXXX")
  out=$(bash "$TI" --root "$root" orphans --callers 2>"$err"); rc=$?
  if [ "$rc" != 0 ]; then
    echo "judge: test-impact orphans --callers rc=$rc (not 0): $(cat "$err")"
    return 1
  fi
  for p in "${pend_list[@]}"; do
    pending_shape "$p" || { echo "judge: PENDING entry outside the C1/C2 suffixes: $p"; bad_n=$((bad_n+1)); }
  done
  while IFS=$'\t' read -r path reason; do
    [ -n "$path" ] || continue
    case "$reason" in
      expired:*) exp=$((exp+1)); echo "  note expired skipped (weekly lane deletes it): $path $reason"; continue ;;
    esac
    seen=0
    for p in "${pend_list[@]}"; do [ "$p" = "$path" ] && seen=1 && break; done
    if [ "$seen" = 1 ]; then pend=$((pend+1)); continue; fi
    live=$((live+1)); bad_n=$((bad_n+1))
    echo "judge: undecided row: $path ($reason). Fix one of: give it a production caller; add '# OPERATOR-TOOL: <reason>' in its first 30 lines; move it to bin/oneoff/ with '# EXPIRES: YYYY-MM-DD'."
  done <<<"$out"
  for p in "${pend_list[@]}"; do
    grep -q "^$p	" <<<"$out" || echo "  note pending done: $p"
  done
  echo "orphans-callers-zero: $live live rows, $pend pending (C1 #11691 / C2 #11692), $exp expired skipped"
  [ "$bad_n" = 0 ]
}

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
G() { git -c user.name=fixture -c user.email=fixture@example.com -c commit.gpgsign=false -c init.defaultBranch=main "$@"; }
# repo <name> — a fresh fixture git tree with one empty commit.
repo() {
  local r="$T/$1"
  mkdir -p "$r/bin" "$r/tests" "$r/docs" "$r/catalog"
  G -C "$r" init -q && G -C "$r" commit -q --allow-empty -m init >/dev/null || { echo "setup: git init $r" >&2; return 1; }
  printf '%s' "$r"
}
w() { local r="$1" p="$2"; shift 2; mkdir -p "$(dirname "$r/$p")"; printf '%s\n' "$@" > "$r/$p"; }

# ── R0 + Z4: the real repo ───────────────────────────────────────────────────
for p in "${PENDING[@]}"; do
  pending_shape "$p" || bad "Z4 PENDING entry outside the C1/C2 suffixes: $p"
done
ok "Z4 PENDING has ${#PENDING[@]} entries, all checked against the C1/C2 suffixes"
unset TI_TODAY
R0=$(judge "$DIR" "${PENDING[@]}"); RC=$?
echo "$R0"
[ "$RC" = 0 ] && grep -q '^orphans-callers-zero: 0 live rows' <<<"$R0" \
  && ok "R0 the real repo: orphans --callers prints 0 undecided rows" \
  || bad "R0 the real repo has undecided rows (rc=$RC), see the judge lines above"

# ── F1-F5: the judge on fixtures ─────────────────────────────────────────────
export TI_TODAY=2026-12-11
F=$(repo f1)
w "$F" bin/zz-new.sh '#!/bin/bash' 'echo new'
OUT=$(judge "$F" "${PENDING[@]}"); RC=$?
[ "$RC" = 1 ] && grep -q 'undecided row: bin/zz-new.sh' <<<"$OUT" && grep -q 'OPERATOR-TOOL' <<<"$OUT" && grep -q 'bin/oneoff/' <<<"$OUT" \
  && grep -q 'production caller' <<<"$OUT" \
  && ok "F1 an uncalled bin/zz-new.sh: rc 1, names the row and the 3 fixes" || bad "F1 rc=$RC out=$OUT"
w "$F" bin/zz-new.sh '#!/bin/bash' '# OPERATOR-TOOL: x' 'echo new'
OUT=$(judge "$F" "${PENDING[@]}"); RC=$?
[ "$RC" = 0 ] && grep -q '^orphans-callers-zero: 0 live rows' <<<"$OUT" \
  && ok "F2 the same script with '# OPERATOR-TOOL: x': rc 0" || bad "F2 rc=$RC out=$OUT"
w "$F" bin/oneoff/old.sh '#!/bin/bash' '# EXPIRES: 2024-01-01'
OUT=$(judge "$F" "${PENDING[@]}"); RC=$?
[ "$RC" = 0 ] && grep -q 'note expired skipped.*bin/oneoff/old.sh expired:2024-01-01' <<<"$OUT" \
  && grep -q '1 expired skipped' <<<"$OUT" \
  && ok "F3 bin/oneoff/old.sh EXPIRES 2024-01-01 on 2026-12-11: skipped, rc 0" || bad "F3 rc=$RC out=$OUT"
w "$F" bin/zz-report.sh '#!/bin/bash' 'echo r'
OUT=$(judge "$F" "${PENDING[@]}"); RC=$?
[ "$RC" = 1 ] && grep -q 'undecided row: bin/zz-report.sh' <<<"$OUT" \
  && ok "F4 a C1-shaped bin/zz-report.sh not in PENDING: rc 1" || bad "F4 rc=$RC out=$OUT"
OUT=$(judge "$F" bin/zz-report.sh); RC=$?
[ "$RC" = 0 ] && grep -q '1 pending' <<<"$OUT" \
  && ok "F4 the same row in PENDING: rc 0, counted pending" || bad "F4-pending rc=$RC out=$OUT"
OUT=$(judge "$F" bin/zz-report.sh bin/zz-new.sh); RC=$?
[ "$RC" = 1 ] && grep -q 'PENDING entry outside the C1/C2 suffixes: bin/zz-new.sh' <<<"$OUT" \
  && ok "Z4 a PENDING entry with no C1/C2 suffix: rc 1" || bad "Z4-shape rc=$RC out=$OUT"
mkdir -p "$T/nobin"
OUT=$(judge "$T/nobin" "${PENDING[@]}"); RC=$?
[ "$RC" = 1 ] && grep -q 'rc=2' <<<"$OUT" && ! grep -q 'live rows' <<<"$OUT" \
  && ok "F5 a root with no bin/: test-impact rc 2 is a FAIL, no row count printed" || bad "F5 rc=$RC out=$OUT"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
