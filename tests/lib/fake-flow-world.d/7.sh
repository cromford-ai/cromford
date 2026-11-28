# tests/lib/fake-flow-world.d/7.sh: fake-world additions for the parent slices (#9957).
# owner: BH-9924.7
#   ffw_slice_record <h> <p> <PARENT-KEY> <plan-file> <pr-url> [result-word]
#                  a build record <h>/builds/<p>-<PARENT-KEY>-202611010000/
#                  with RESULT `<result-word, default PR_MERGED> <pr-url>` and
#                  the plan. Prints the record dir.
#   ffw_fake_settle <h>   slice_remainder_settle in <h> records its argv in
#                  $T/ffw-settle.log and prints $T/ffw-settle.out (default
#                  remainder-filed:#a). slice_remainder_parse stays the real one.
ffw_slice_record() {
  local d="$1/builds/$2-$3-202611010000"
  mkdir -p "$d"
  printf '%s %s\n' "${6:-PR_MERGED}" "$5" > "$d/RESULT"
  cp "$4" "$d/plan.md"
  printf '%s\n' "$d"
}
ffw_fake_settle() {
  local l="$1/bin/lib"
  [ -f "$l/slice-remainder.real.sh" ] || mv "$l/slice-remainder.sh" "$l/slice-remainder.real.sh"
  : > "$T/ffw-settle.log"
  cat > "$l/slice-remainder.sh" <<SR
#!/bin/bash
# fixture (tests/lib/fake-flow-world.d/7.sh): the real parse, a recording settle
. "\$(dirname "\${BASH_SOURCE[0]}")/slice-remainder.real.sh"
slice_remainder_settle() { echo "\$*" >> "$T/ffw-settle.log"; cat "$T/ffw-settle.out" 2>/dev/null || echo "remainder-filed:#a"; }
SR
}
