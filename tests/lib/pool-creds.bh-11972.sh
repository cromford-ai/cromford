#!/bin/bash
# tests/lib/pool-creds.bh-11972.sh — the two credentials a pool spawn needs, for
# a suite whose subject is something else (BH-11972). Sourced after
# tests/lib/scratch.sh, never run on its own.
#
#   pool_creds <scratch harness>
#     Call it once, after the fixture tree and its stubs are in place and before
#     the first bin/fly-pool.sh run. It adds only what is not there:
#       env/github-app.env   the hub is armed for App tokens
#       bin/lib/gh-app-auth.sh  and what it sources, for a hand-copied tree
#       bin/gh-token.sh      a stub that gives an App token with an expiry
#       REPO_SLUG            the suite's own fly-envbundle.sh stub still runs; a
#                            wrapper adds the line that the real one always writes
#     and it puts a local fake in place of the jobs worker: bin/lib/builder-token.sh
#     sources the REAL lib, and only bt_mint answers a fixture token with no
#     request. bt_apply is the real one, on a fixture address if the suite has
#     none.
#
# tests/fly-machine-token.bh-11951-test.sh drives the real mint, the real probe
# and each refusal, so nothing is lost by the fake here.
#   pool_creds <scratch harness> own-gh-token
#     The same, but the suite's App files and bin/gh-token.sh stay as they are,
#     the real one too: a suite whose subject is the App mint.
#   pool_creds_machine_token <scratch harness>
#     Only the fake bin/lib/builder-token.sh. For a launcher that needs no GitHub
#     token (the rollout smoke).
#   pool_creds_gh <scratch harness>
#     Only the App files. For a reset that removes them. It keeps a stub that is
#     there.
pool_creds_gh() {
  local h="${1:?pool_creds_gh: a scratch harness}" repo
  repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd) || exit 1
  [ -e "$h/env/github-app.env" ] || printf 'GH_APP_ID=1\n' > "$h/env/github-app.env"
  [ ! -e "$h/bin/gh-token.sh" ] || cmp -s "$h/bin/gh-token.sh" "$repo/bin/gh-token.sh" || return 0
  rm -f "$h/bin/gh-token.sh"
  cat > "$h/bin/gh-token.sh" <<'GT'
#!/bin/bash
case " $* " in
  *" --installation-id "*) echo 4242 ;;
  *" --expires-at "*) echo 2099-01-01T00:00:00Z ;;
  *) echo ghs_fixture-pool-creds ;;
esac
GT
  chmod +x "$h/bin/gh-token.sh"
}
pool_creds_machine_token() {
  local h="${1:?pool_creds_machine_token: a scratch harness}" repo
  repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd) || exit 1
  mkdir -p "$h/bin/lib"
  # A fixture that links to the checkout must never be written through.
  case "$(realpath "$h/bin/lib")/" in "$(realpath "$repo")"/*) echo "pool_creds: $h/bin/lib is the checkout"; exit 1 ;; esac
  rm -f "$h/bin/lib/builder-token.sh"
  cat > "$h/bin/lib/builder-token.sh" <<BT
. "$repo/bin/lib/builder-token.sh" || return 1
eval "_pc_\$(declare -f bt_apply)"
bt_mint() { BT_TOKEN=hmt1.fixture.pool-creds; BT_WHY=""; }
bt_apply() { JOBS_URL="\${JOBS_URL:-https://jobs.fixture.invalid}" _pc_bt_apply "\$@"; }
BT
}
pool_creds() {
  local h="${1:?pool_creds: a scratch harness}" repo eb
  repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd) || exit 1
  mkdir -p "$h/bin/lib" "$h/env"
  # A fixture that links to the checkout must never be written through.
  case "$(realpath "$h/bin/lib")/" in "$(realpath "$repo")"/*) echo "pool_creds: $h/bin/lib is the checkout"; exit 1 ;; esac
  [ "${2:-}" = own-gh-token ] || pool_creds_gh "$h"
  eb="$h/bin/fly-envbundle.sh"
  if [ -e "$eb" ] && [ ! -e "$h/bin/fly-envbundle.suite.sh" ] && ! cmp -s "$eb" "$repo/bin/fly-envbundle.sh"; then
    mv "$eb" "$h/bin/fly-envbundle.suite.sh"
    cat > "$eb" <<'EB'
#!/bin/bash
bash "$(dirname "$0")/fly-envbundle.suite.sh" "$@"; rc=$?
[ "$rc" != 0 ] || grep -qs '^REPO_SLUG=' "$2/$1.env" || printf 'REPO_SLUG=example-org/%s\n' "$1" >> "$2/$1.env"
exit "$rc"
EB
    chmod +x "$eb"
  fi
  scratch_install_closure bin/lib/gh-app-auth.sh "$h" >/dev/null || { echo "pool_creds: the closure of gh-app-auth.sh does not install"; exit 1; }
  # A fixture that runs the real bundler needs the libs that it sources.
  if cmp -s "$eb" "$repo/bin/fly-envbundle.sh"; then
    scratch_install_closure bin/fly-envbundle.sh "$h" >/dev/null || { echo "pool_creds: the closure of fly-envbundle.sh does not install"; exit 1; }
  fi
  pool_creds_machine_token "$h"
}
