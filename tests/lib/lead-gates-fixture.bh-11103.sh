#!/bin/bash
# tests/lib/lead-gates-fixture.bh-11103.sh — the layer the BH-11103 suites
# (tests/selfcheck-repair.bh-11103-test.sh, tests/selfcheck-fallback.bh-11103-test.sh)
# add on top of tests/lib/lead-worklist-fixture.bh-4956.sh,
# lead-gates-fixture.bh-5875.sh and lead-gates-fixture.bh-5876.sh. Sourced
# after all three, never run.
# lg11_setup (after lg6_setup) puts in front of the gh stub:
#   PATCH repos/<r>/pulls/<n>  the argv to $T/log/gh, one line to
#       $T/log/patch.<n> (every attempt, the failed ones too), and the
#       `body=@<file>` text to $FX/body.<n>, so the next GET pulls/<n> answers
#       the patched body. $FX/patchfail = HTTP 500 and the body is not changed.
#   everything else goes to the BH-5876 gh (gh.5876).
# Helpers:
#   lg11_head <pr> <base|-> <path> <content> [<path> <content>]...  one commit
#       on <base> (`-` = the main lg6_setup found) writing every path; published
#       as refs/pull/<pr>/head and fetched into the cromford clone; prints
#       its sha.
#   lg11_patches <pr>   the PATCH attempts on <pr>.
#   lg11_patched <pr>   the newest body PATCHed onto <pr> (empty when none).

lg11_setup() {
  mv "$T/fakebin/gh" "$T/fakebin/gh.5876"
  cat > "$T/fakebin/gh" <<EOF
#!/bin/bash
a="\$*"
if [[ "\$a" =~ -X\ PATCH\ repos/[^/]+/[^/]+/pulls/([0-9]+)(\ |\$) ]]; then
  n="\${BASH_REMATCH[1]}"
  printf '%s\n' "\$a" >> "$T/log/gh"
  echo PATCH >> "$T/log/patch.\$n"
  if [ -e "$FX/patchfail" ]; then printf 'HTTP/2 500\r\n\r\n{"message":"fixture outage"}'; exit 1; fi
  f=\$(printf '%s' "\$a" | sed -n 's/.*body=@\([^ ]*\).*/\1/p')
  cat "\$f" > "$FX/body.\$n" 2>/dev/null
  cp "\$f" "$T/log/patched.\$n" 2>/dev/null
  printf 'HTTP/2 200\r\n\r\n{}'; exit 0
fi
exec "$T/fakebin/gh.5876" "\$@"
EOF
  chmod +x "$T/fakebin/gh"
}

lg11_head() {
  local gc=(git -C "$W" -c user.email=t@example.invalid -c user.name=t) s pr="$1" base="$2"
  [ "$base" = - ] && base="$LG6_MAIN0"
  shift 2
  "${gc[@]}" checkout -q --detach "$base" || return 1
  while [ "$#" -ge 2 ]; do
    mkdir -p "$W/$(dirname "$1")"; printf '%s\n' "$2" > "$W/$1"
    shift 2
  done
  "${gc[@]}" add -A; "${gc[@]}" commit -qm "pr $pr: change" || return 1
  s=$("${gc[@]}" rev-parse HEAD)
  git -C "$W" push -qf "$O" "$s:refs/pull/$pr/head" || return 1
  git -C "$T/repos/cromford" fetch -q origin "refs/pull/$pr/head" || return 1
  printf '%s\n' "$s"
}

lg11_patches() { lwf_cnt '^PATCH$' "$T/log/patch.$1"; }
lg11_patched() { cat "$T/log/patched.$1" 2>/dev/null; }
