# shellcheck shell=bash
# bin/lib/soak-groups.sh — how the new-test soak is split over CI jobs, and the
# fan-in verdict (BH-12035). Sourced by bin/soak-gate.sh, never executed. Pure
# functions: they read their arguments and print, nothing else.

# soak_group_count <selected> <jobs> — the number of groups: the smaller one.
soak_group_count() { if [ "$1" -lt "$2" ]; then echo "$1"; else echo "$2"; fi; }

# soak_groups_json <n> — ["1","2",...,"n"], the matrix list; [] for 0.
soak_groups_json() {
  local i out=""
  for ((i = 1; i <= $1; i++)); do out="$out${out:+,}\"$i\""; done
  printf '[%s]\n' "$out"
}

# soak_in_group <index from 0> <i> <n> — rc 0 when the file at that index of
#   the selection belongs to group i of n (round robin).
soak_in_group() { [ $(($1 % $3 + 1)) -eq "$2" ]; }

# soak_judge <plan result> <state> <n> <soak result> — one line and rc 0 (not
#   red) or 1 (red). The results are GitHub's: success, failure, cancelled,
#   skipped. Only the three combinations below are not red; every other one,
#   an empty value included, is.
soak_judge() {
  local plan="${1:-}" state="${2:-}" n="${3:-}" soak="${4:-}"
  case "$plan/$state/$n/$soak" in
    success/none/0/skipped)
      echo "soak: no suite ran (the plan selected none; see the job \"New-test soak plan\")"; return 0 ;;
    success/could-not-run/0/skipped)
      echo "::warning title=new-test soak::could not run (see the job \"New-test soak plan\")"; return 0 ;;
  esac
  if [ "$plan/$state/$soak" = success/planned/success ] && [[ "$n" =~ ^[1-9][0-9]*$ ]]; then
    echo "soak: passed (no red suite in $n group(s); a group that could not run has a warning in its own job)"
    return 0
  fi
  echo "soak: red (plan=${plan:-none} state=${state:-none} groups=${n:-none} soak=${soak:-none}). Open the red job \"New-test soak (group i/n)\", or \"New-test soak plan\" when the plan is not a success: its log names the suite"
  return 1
}
