#!/bin/bash
# bin/ci-shellcheck-warning.sh — the ShellCheck warning tier, for listed files
# only (BH-10700).
#
#   ci-shellcheck-warning.sh [--list-dir DIR] [--root DIR]
#
# THE TIER. The lint job checks the whole corpus at error severity
# (bin/ci-shellcheck.sh). Most scripts predate ShellCheck, so a higher severity
# over all of them is noise. This script holds a NAMED set of files to a higher
# bar: every path in config/shellcheck-warning.d/*.list. A wave that cleans
# some files adds its own list (one file per wave, so two builds never edit one
# file), and those files stay clean from then on. Every other file stays at the
# error tier only.
#
# THE FLAGS: --severity=info --exclude=SC1091 --format=gcc.
#   info, not warning: SC2086 (unquoted expansion), the most common real
#   footgun in this repo, is an info-level code. At --severity=warning it is not
#   reported at all. Style codes stay out.
#   SC1091 ("not following sourced file") fires on every `. "$H/bin/lib/x.sh"`
#   line. It reports the lint setup, not a defect in the file, so it is off.
#   gcc: one finding per line, easy to grep in a CI log.
# A finding the file means to keep is disabled in the file, with a reason:
#   # shellcheck disable=SC2086  # <why>
#
# NOT CACHED, ONE INVOCATION. bin/ci-shellcheck.sh caches per file, which is
# sound only at error severity: at warning and info, checks such as SC2128 use
# definitions from a sourced file (BH-1246). So this script hands every named
# file to ONE ShellCheck run and caches nothing. The named set is small.
#
# THE LIST FORMAT. One repo-relative path per line. Blank lines and lines that
# start with `#` are skipped. Whitespace around a path is trimmed. Only *.list
# files are read, in LC_ALL=C order. A path in two lists is checked once. An
# absolute path, a path with a `..` segment, or a path that is not a regular
# file under the root is a list defect: exit 2 with `<list>:<line>: <reason>`.
#
# THE BINARY. SHELLCHECK_BIN if set (it must be executable). Else `shellcheck`
# on PATH if bin/ci-tool-present.sh says it is at the pin. Else the cached copy
# step 060 leaves at
#   ${BH_SHELLCHECK_CACHE:-${RUNNER_TEMP:-/tmp}/bh-shellcheck-cache}/bin/shellcheck-<pin>/shellcheck
# The pin is the SHELLCHECK_PIN line of bin/ci-shellcheck.sh, so there is one
# pin. This script never downloads (step 060 already did), and no binary is
# exit 2, never a pass.
#
# EXIT CODES. 0 clean (or 0 files named). 1 findings, printed one per line.
# 2 cannot run: a bad argument, a bad list, no binary, or ShellCheck rc >= 2.
# It writes no file.
set -uo pipefail

DIR=$(cd "$(dirname "$0")/.." && pwd)

SC_FLAGS=(--severity=info --exclude=SC1091 --format=gcc)

die() { echo "ci-shellcheck-warning: $*" >&2; exit 2; }

LIST_DIR="$DIR/config/shellcheck-warning.d"
ROOT="$DIR"
while [ $# -gt 0 ]; do
  case "$1" in
    --list-dir) LIST_DIR="${2:?--list-dir needs a path}"; shift 2 ;;
    --root) ROOT="${2:?--root needs a path}"; shift 2 ;;
    *) die "unknown argument $1 — usage: ci-shellcheck-warning.sh [--list-dir DIR] [--root DIR]" ;;
  esac
done
[ -d "$ROOT" ] || die "root is not a directory: $ROOT"
ROOT=$(cd "$ROOT" && pwd)

# ── read the lists ──────────────────────────────────────────────────────────
FILES=(); NLISTS=0
declare -A SEEN=()
LISTS=()
if [ -d "$LIST_DIR" ]; then
  while IFS= read -r L; do
    LISTS+=("$L")
  done < <(cd "$LIST_DIR" && for f in *.list; do [ -f "$f" ] && printf '%s\n' "$f"; done | LC_ALL=C sort)
fi

for L in "${LISTS[@]+"${LISTS[@]}"}"; do
  NLISTS=$((NLISTS+1))
  N=0
  while IFS= read -r LINE || [ -n "$LINE" ]; do
    N=$((N+1))
    P="${LINE#"${LINE%%[![:space:]]*}"}"
    P="${P%"${P##*[![:space:]]}"}"
    [ -z "$P" ] && continue
    case "$P" in '#'*) continue ;; esac
    case "$P" in /*) die "$L:$N: absolute path, want repo-relative: $P" ;; esac
    case "/$P/" in */../*) die "$L:$N: path has a .. segment: $P" ;; esac
    [ -f "$ROOT/$P" ] || die "$L:$N: not a regular file under $ROOT: $P"
    [ -n "${SEEN[$P]+x}" ] && continue
    SEEN[$P]=1
    FILES+=("$P")
  done < "$LIST_DIR/$L"
done

if [ ${#FILES[@]} -eq 0 ]; then
  echo "ci-shellcheck-warning: 0 files named"
  exit 0
fi

# ── resolve the binary: env, PATH at the pin, then the step-060 cache ───────
PIN=$(sed -n '/^SHELLCHECK_PIN=/{s///p;q;}' "$DIR/bin/ci-shellcheck.sh")
[ -n "$PIN" ] || die "cannot read SHELLCHECK_PIN from $DIR/bin/ci-shellcheck.sh"
CACHE="${BH_SHELLCHECK_CACHE:-${RUNNER_TEMP:-/tmp}/bh-shellcheck-cache}"
if [ -n "${SHELLCHECK_BIN:-}" ]; then
  [ -x "$SHELLCHECK_BIN" ] || die "SHELLCHECK_BIN=$SHELLCHECK_BIN is not executable"
  SC="$SHELLCHECK_BIN"
elif "$DIR/bin/ci-tool-present.sh" shellcheck "$PIN" >/dev/null 2>&1; then
  SC=$(command -v shellcheck)
elif [ -x "$CACHE/bin/shellcheck-$PIN/shellcheck" ]; then
  SC="$CACHE/bin/shellcheck-$PIN/shellcheck"
else
  die "no ShellCheck $PIN: not in SHELLCHECK_BIN, not on PATH at the pin, not in $CACHE/bin/shellcheck-$PIN (step 060 fetches it)"
fi

# ── one run over every named file ───────────────────────────────────────────
OUT=$(cd "$ROOT" && "$SC" "${SC_FLAGS[@]}" -- "${FILES[@]}" 2>&1); RC=$?
[ -n "$OUT" ] && printf '%s\n' "$OUT"
if [ "$RC" -ge 2 ]; then
  die "ShellCheck failed to run (rc $RC), not a finding: ${#FILES[@]} files from $NLISTS lists"
fi
echo "ci-shellcheck-warning: ${#FILES[@]} files from $NLISTS lists, rc $RC"
exit "$RC"
