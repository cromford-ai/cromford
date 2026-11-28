#!/bin/bash
# tests/suite-reuse-pool-url.bh-9778-test.sh — BH-9778 item 5: a pool machine
# carries HARNESS_SECRET but no JOBS_URL line (bin/fly-envbundle.sh passes only
# what the box's global.env has). bin/suite-reuse.sh then takes the fleet
# fallback URL that bin/lib/jobs/req.sh builds from HARNESS_WORKERS_SUBDOMAIN,
# so `plan` asks the ledger (class builder) instead of `off (no ledger url)`.
#
# PINNED:
#   U1  HARNESS_SECRET set, JOBS_URL UNSET, HARNESS_WORKERS_SUBDOMAIN=fixture:
#       `plan --class builder` reaches the SUITE_REUSE_CURL fake with class
#       builder and prints no `off (no ledger url)`
#   U2  JOBS_URL="" (explicit empty, BH-1957: no worker here) -> `off (no
#       ledger url)` as before, the fake never called
#   U3  SUITE_LEDGER_URL + SUITE_LEDGER_TOKEN still win (class ci)
#   U4  no credential -> `off (no credential)`
#   U5  no subdomain and no deployment file to build the fallback from ->
#       `off (no ledger url)`
#   U6  0 real network calls: the fake is the only transport (curl on PATH is
#       a tripwire that records any call)
# Run from anywhere: bash tests/suite-reuse-pool-url.bh-9778-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v git >/dev/null || { echo "git missing — skipping"; exit 0; }

R="$T/repo"; mkdir -p "$R"
for s in bin/suite-reuse.sh bin/test-impact.sh bin/fast-lints.sh; do
  scratch_install_closure "$s" "$R" > /dev/null || { echo "cannot install $s"; exit 1; }
done
mkdir -p "$R/tests/lib" "$R/catalog"
printf '# scratch lib\n' > "$R/tests/lib/scratch.sh"
printf '#!/bin/bash\necho a\n' > "$R/tests/a.sh"
printf '#!/bin/bash\necho c\n' > "$R/tests/c.sh"
printf 'tests/c.sh\n' > "$R/catalog/test-impact-always.txt"
G() { GIT_COMMITTER_DATE=2026-11-24T00:00:00Z GIT_AUTHOR_DATE=2026-11-24T00:00:00Z git -C "$R" -c user.email=t@t -c user.name=t "$@"; }
G init -q && G add -A && G commit -qm init || { echo "cannot build the scratch checkout"; exit 1; }
printf 'tests/a.sh\n' > "$T/in"

# The ledger fake: logs `<method> <path> <class>` and answers "no hits".
cat > "$T/fake-ledger.sh" <<EOF
#!/bin/bash
echo "\$1 \$2 \$4" >> "$T/ledger-calls"
printf '{"reuse":"on","hits":[]}\n200\n'
EOF
mkdir -p "$T/trip"
printf '#!/bin/bash\necho "curl $*" >> "%s/net-calls"\nexit 7\n' "$T" > "$T/trip/curl"
chmod +x "$T/fake-ledger.sh" "$T/trip/curl"

# plan <tag> [ENV=val ...] -> $T/<tag>.out, PRC; JOBS_URL is UNSET unless passed
plan() {
  local tag="$1"; shift
  rm -f "$T/ledger-calls"
  ( cd "$R" && env -i PATH="$T/trip:$PATH" HOME="$T" SUITE_REUSE_CURL="$T/fake-ledger.sh" HARNESS_WORKERS_SUBDOMAIN=fixture "$@" \
      "$R/bin/suite-reuse.sh" plan --class "${CLASS:-builder}" --repo scratch/repo --ctx isolated --suites "$T/in" \
      --run "$T/$tag.run" --reused "$T/$tag.reused" --fingerprints "$T/$tag.fp" ) > "$T/$tag.out" 2> "$T/$tag.err"
  PRC=$?
}
calls() { cat "$T/ledger-calls" 2>/dev/null; }

plan u1 HARNESS_SECRET=fixture-secret
[ "$PRC" = 0 ] && grep -q '^POST /api/suite-results/lookup builder$' <<<"$(calls)" && ! grep -q 'no ledger url' "$T/u1.out" && ok \
  || bad "U1: JOBS_URL unset + HARNESS_SECRET -> the ledger is asked with class builder: rc=$PRC calls=[$(calls)] out=$(cat "$T/u1.out" "$T/u1.err")"
plan u2 HARNESS_SECRET=fixture-secret JOBS_URL=
[ "$PRC" = 0 ] && grep -qx 'suite-reuse: off (no ledger url)' "$T/u2.out" && [ -z "$(calls)" ] && cmp -s "$T/u2.run" "$T/in" && ok \
  || bad "U2: an explicit empty JOBS_URL stays 'no ledger url': rc=$PRC calls=[$(calls)] out=$(cat "$T/u2.out")"
CLASS=ci plan u3 HARNESS_SECRET=fixture-secret SUITE_LEDGER_URL=https://ledger.invalid SUITE_LEDGER_TOKEN=tok-fixture-1
[ "$PRC" = 0 ] && grep -q '^POST /api/suite-results/lookup ci$' <<<"$(calls)" && ok \
  || bad "U3: SUITE_LEDGER_URL + TOKEN still win (class ci): calls=[$(calls)] out=$(cat "$T/u3.out" "$T/u3.err")"
plan u4
[ "$PRC" = 0 ] && grep -qx 'suite-reuse: off (no credential)' "$T/u4.out" && [ -z "$(calls)" ] && ok \
  || bad "U4: no credential -> off (no credential): out=$(cat "$T/u4.out")"
plan u5 HARNESS_SECRET=fixture-secret HARNESS_WORKERS_SUBDOMAIN= HARNESS_DEPLOYMENT_FILE="$T/no-deployment.sh"
[ "$PRC" = 0 ] && grep -qx 'suite-reuse: off (no ledger url)' "$T/u5.out" && [ -z "$(calls)" ] && ok \
  || bad "U5: no subdomain to build the fallback from -> 'no ledger url': out=$(cat "$T/u5.out")"
[ ! -s "$T/net-calls" ] && ok || bad "U6: 0 real network calls, the fake is the only transport: $(cat "$T/net-calls")"

echo "suite-reuse-pool-url (BH-9778): $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
