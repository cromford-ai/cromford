# shellcheck shell=bash
# bin/lib/soak-select.sh — which test files of a diff the soak checks judge.
# Sourced, never executed. Functions only.
#
# Two callers share it, so their file lists cannot differ: bin/soak-gate.sh
# (the CI step) and rp_soak_static in bin/lib/rules-pack-checks.sh (the
# rules-pack component a build runs before its PR). The rules are in the
# "Selection" part of the bin/soak-gate.sh header. Both functions read the
# repo of the current directory.

# soak_is_test <path> — rc 0 when the path is a test file the gate soaks.
soak_is_test() {
  local p="$1"
  case "$p" in
    *.md) return 1 ;;
    tests/lib/*|tests/fixtures/*) return 1 ;;
  esac
  case "$p" in
    tests/mc/*.sh)  [[ "${p#tests/mc/}" != */* ]] ;;
    tests/*.sh)     [[ "${p#tests/}" != */* ]] ;;
    tests/*.test.js|tests/*.test.ts) return 0 ;;
    worker/jobs/test/*.test.js) [[ "${p#worker/jobs/test/}" != */* ]] ;;
    console-ui/*.test.js) return 0 ;;
    *) return 1 ;;
  esac
}

# soak_select <base> — print one selected path per line, in diff order.
# --raw -z records: ":<om> <nm> <osha> <nsha> <status>" NUL <path> NUL, and a
# rename carries two paths (old, new). --no-abbrev keeps the full blob shas.
# rc 2 when git could not read the diff: the list is then not complete, and an
# empty one must not read as "no test files". Git's own rc is lost in the
# process substitution, so a last record `end` says that the read was complete.
soak_select() {
  local base="$1" meta path old_path status osha nsha whole=0
  while IFS= read -r -d '' meta; do
    [ "$meta" = end ] && { whole=1; break; }
    meta="${meta#:}"
    # shellcheck disable=SC2086 # field split of the fixed raw header on purpose
    set -- $meta
    osha="$3"; nsha="$4"; status="$5"
    case "$status" in
      R*|C*) IFS= read -r -d '' old_path || break
             IFS= read -r -d '' path || break ;;
      *)     IFS= read -r -d '' path || break ;;
    esac
    case "$status" in
      A|R*) ;;
      M) [ "$osha" = "$nsha" ] && continue ;;   # mode-only change
      *) continue ;;
    esac
    soak_is_test "$path" && printf '%s\n' "$path"
  done < <(git diff --raw -z -M --no-abbrev --diff-filter=AMR "$base...HEAD" && printf 'end\0')
  [ "$whole" = 1 ] || return 2
}
