#!/bin/bash
# hub-load: the real bin/fly-envbundle.sh is the script under test; the case is what the whole bundle holds
# tests/fly-envbundle-app-token.c2.bh-11972-test.sh — the bundle that
# bin/fly-dispatch.sh asks for (no third argument) holds no GitHub token and no
# fleet bearer, and the bundler asks bin/gh-token.sh for nothing (BH-11972).
#
#   C1 the box has a PAT in each place that `gh-token.sh --pat` reads, and an
#      admin PAT: the bundle builds, and none of them is in it or in the output.
#   C2 the box has no PAT: the bundle is the same, byte for byte.
#   C3 bin/gh-token.sh is never run, and neither is gh.
#   C4 the bearer and the console address are in neither file.
#
# Real bundler, a local extract. Run from anywhere:
#   HARNESS_TEST_SANDBOX=1 bash tests/fly-envbundle-app-token.c2.bh-11972-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
# make <hub>: a harness that owns the project, with stubs that record a call.
make() {
  local h="$T/$1"
  mkdir -p "$h/bin/lib" "$h/env" "$h/fake"
  scratch_install_closure bin/fly-envbundle.sh "$h" >/dev/null || { echo "closure install failed"; exit 1; }
  printf '#!/bin/bash\ncase "$1" in --tailnet-ip) echo local ;; *) echo example-org/proj ;; esac\n' > "$h/bin/fleet-conf.sh"
  printf '#!/bin/bash\necho "$0 $*" >> "%s/calls"\necho ghp_fixture-asked\n' "$h" > "$h/bin/gh-token.sh"
  cp "$h/bin/gh-token.sh" "$h/fake/gh"
  chmod +x "$h/bin/"*.sh "$h/fake/gh"
  printf 'CLAUDE_CODE_OAUTH_TOKEN=fixture-claude\nHARNESS_SECRET=fixture-bearer\nCONSOLE_URL=https://console.example.com\n' > "$h/env/global.env"
  printf 'QA_NOTE=kept\n' > "$h/env/proj.env"
}
# build <hub> [VAR=val]...: the call of bin/fly-dispatch.sh.
build() {
  local h="$T/$1"; shift
  env -i PATH="$h/fake:/usr/bin:/bin" HOME="$h" HARNESS="$h" HARNESS_ENV_DIR="$h/env" "$@" \
    bash "$h/bin/fly-envbundle.sh" proj "$h/out" > "$h/said" 2>&1
}
make pat; make none
printf 'GH_TOKEN=ghp_fixture-global\n' >> "$T/pat/env/global.env"
printf 'GH_PAT=ghp_fixture-file\n' > "$T/pat/env/gh-pat"
printf 'GH_ADMIN_TOKEN=ghp_fixture-admin\n' > "$T/pat/env/github-admin.env"
build pat GH_TOKEN=ghp_fixture-process && ok || bad "C1 the bundle must build: $(cat "$T/pat/said")"
build none && ok || bad "C2 a box with no PAT must build: $(cat "$T/none/said")"
grep -qx 'CLAUDE_CODE_OAUTH_TOKEN=fixture-claude' "$T/pat/out/global.env" && grep -qx 'QA_NOTE=kept' "$T/pat/out/proj.env" \
  && grep -qx 'REPO_SLUG=example-org/proj' "$T/pat/out/proj.env" && ok || bad "C1 the rest of the bundle must be there"
L=$(grep -rlE 'GH_TOKEN|GH_PAT|GH_ADMIN|ghp_' "$T/pat/out" "$T/pat/said" 2>/dev/null)
[ -z "$L" ] && ok || bad "C1 a PAT or its name is in: $L"
for f in global.env proj.env; do cmp -s "$T/pat/out/$f" "$T/none/out/$f" && ok || bad "C2 $f depends on the PAT of the box"; done
for h in pat none; do
  [ ! -e "$T/$h/calls" ] && ok || bad "C3 [$h] a token was asked for: $(cat "$T/$h/calls")"
  grep -rqE 'HARNESS_SECRET|CONSOLE_URL|fixture-bearer' "$T/$h/out" && bad "C4 [$h] the bearer or the console address is in the bundle" || ok
done
echo "fly-envbundle-app-token.c2.bh-11972: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
