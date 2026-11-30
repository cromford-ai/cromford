#!/bin/bash
# tests/mergify-project-3-conf.bh-10653-test.sh — config/mergify/repos/project-3.conf
# matches the live example-org/project-3 .mergify.yml (BH-10653, 2026-11-28):
# batch 10 (project-3 #1863, 2026-11-26), 6 batches in parallel (project-3 #1788),
# wait 2 min, and an explicit batch_failure_attempts=3 (bisect on, default
# queue only). Without this the next `bin/mergify-sync.sh apply` would take the
# live queue back to batch 4 x 3.
#
# Every render goes through a scratch copy of the real CLI and config/mergify
# tree. Values are read from the PARSED YAML (python3 + PyYAML -> json -> jq),
# never grepped from the text. Without jq or PyYAML the suite skips when CI is
# not "true" and fails when it is.
#
# Run from anywhere: tests/mergify-project-3-conf.bh-10653-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
T=$SCRATCH
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

if ! command -v jq >/dev/null || ! python3 -c 'import yaml' 2>/dev/null; then
  if [ "${CI:-}" = true ]; then echo "FAIL: jq or PyYAML missing in CI"; exit 1; fi
  echo "SKIP: jq or PyYAML missing"; exit 0
fi

R="$T/repo"
mkdir -p "$R/bin" "$R/config"
cp "$DIR/bin/mergify-template.sh" "$R/bin/"
cp -R "$DIR/config/mergify" "$R/config/"
BIN="$R/bin/mergify-template.sh"
CONF="$R/config/mergify/repos/project-3.conf"

tojson() { python3 -c 'import sys,yaml,json; json.dump(yaml.safe_load(open(sys.argv[1])), sys.stdout)' "$1" 2>/dev/null; }

"$BIN" render "$CONF" > "$T/r.yml" 2>"$T/r.err"; rc=$?
if [ "$rc" != 0 ] || ! tojson "$T/r.yml" > "$T/r.json"; then
  echo "FAIL: render of project-3.conf rc $rc: $(head -c 300 "$T/r.err")"; exit 1
fi
J="$T/r.json"
q() { jq -e "$1" "$J" >/dev/null; }
dq() { jq -e --arg n "$1" ".queue_rules[] | select(.name == \$n) | $2" "$J" >/dev/null; }

# B1: 6 batches checked in parallel (project-3 #1788).
q '.merge_queue.max_parallel_checks == 6' && ok \
  || bad "B1 max_parallel_checks != 6 (got $(jq -c '.merge_queue' "$J"))"

# B2: the default queue batches 10 (project-3 #1863).
dq default '.batch_size == 10' && ok \
  || bad "B2 default batch_size != 10 ($(jq -c '.queue_rules[] | select(.name=="default") | .batch_size' "$J"))"

# B3: the default queue waits 2 min for a batch to fill.
dq default '.batch_max_wait_time == "2 min"' && ok \
  || bad "B3 default batch_max_wait_time != 2 min ($(jq -c '.queue_rules[] | select(.name=="default") | .batch_max_wait_time' "$J"))"

# B4: bisect is explicit on the default queue: 3 failure-resolution attempts.
dq default '.batch_max_failure_resolution_attempts == 3' && ok \
  || bad "B4 default batch_max_failure_resolution_attempts != 3 ($(jq -c '.queue_rules[] | select(.name=="default") | .batch_max_failure_resolution_attempts' "$J"))"

# B5: the hotfix queue carries no failure-resolution key (default queue only).
dq hotfix 'has("batch_max_failure_resolution_attempts") | not' && ok \
  || bad "B5 hotfix queue has batch_max_failure_resolution_attempts"

# B6: the value is an explicit conf line, not a template default.
n=$(grep -c '^batch_failure_attempts=3$' "$CONF")
[ "$n" = 1 ] && ok || bad "B6 project-3.conf has $n 'batch_failure_attempts=3' lines (want 1)"

# B7: the conf comment names the live-file PRs and the date.
for s in '#1863' '#1788' '2026-11-26'; do
  grep -q "^#.*$s" "$CONF" && ok || bad "B7 project-3.conf comment does not name $s"
done

# B8: near miss: the ceiling of 10 still guards this conf: 11 renders rc 2.
sed 's/^batch_size=.*/batch_size=11/' "$CONF" > "$T/at11.conf"
grep -q '^batch_size=11$' "$T/at11.conf" || bad "B8 the scratch conf did not take 11"
"$BIN" render "$T/at11.conf" > /dev/null 2>"$T/at11.err"; rc=$?
[ "$rc" = 2 ] && ok || bad "B8 render at batch_size=11: rc $rc (want 2)"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
