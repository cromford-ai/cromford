#!/bin/bash
# tests/scratch-ambient-vendor-vars.bh-4112-test.sh — a suite that sources
# tests/lib/scratch.sh does not inherit the box session's OPENROUTER_API_KEY or
# the pool builder's JOB_ID (BH-4112).
#
# The hole: with the live key ambient, the real bin/agent-call.sh asks
# openrouter.ai/api/v1/key for headroom (openrouter_lane_down). With the live
# JOB_ID ambient, it heartbeats /api/jobs/<live id> on any JOBS_URL a suite set.
#
#   S1  key exported before the source: 0 requests to openrouter.ai.
#   S2  JOB_ID exported before the source: 0 requests to /api/jobs/.
#   S3  both exported before the source: neither name is set after it.
#   C1  control: the same child with both vars set AFTER the source sends at
#       least one openrouter.ai request and one /api/jobs/job-live-4112 request,
#       so S1/S2 are not green because the path stopped reaching curl.
#   B1  budget: S1-S3 send nothing to a host that is not a .invalid stub.
# Run from anywhere: tests/scratch-ambient-vendor-vars.bh-4112-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

# The fixture key has OpenRouter's prefix (openrouter_lane_down sends only that
# shape), built at run time so no key-shaped literal sits in the source.
K="sk-or""-fixture-4112"
JID=job-live-4112

# ---------------------------------------------------------------------------
# fixtures: recording curl (never a network), stub runners
# ---------------------------------------------------------------------------
mkdir -p "$T/fakebin"
cat > "$T/fakebin/curl" <<'CURL'
#!/bin/bash
printf '%s\n' "$*" >> "$CURL_SINK"
exit 7
CURL
cat > "$T/fakebin/claude" <<'STUB'
#!/bin/bash
printf '{"result":"ok","usage":{"input_tokens":10,"output_tokens":2},"total_cost_usd":0.01}\n'
STUB
cat > "$T/fakebin/codex" <<'STUB'
#!/bin/bash
echo ok
STUB
printf '#!/bin/bash\necho subscription\n' > "$T/fakebin/billing-mode.sh"
cat > "$T/fakebin/timeout" <<'STUB'
#!/bin/bash
[ "${1:-}" = "--kill-after" ] && shift 2
case "${1:-}" in --kill-after=*) shift ;; esac
shift
exec "$@"
STUB
chmod +x "$T/fakebin/"*
printf 'cromford\n' > "$T/fleet.conf"

mk_tree() {
  mkdir -p "$1/logs" "$1/locks" "$1/flags" "$1/state"
  scratch_install_closure bin/jobs-client.sh "$1" >/dev/null || bad "setup: closure install into $1"
  echo testbox > "$1/state/box-id"
}

# run_child <case> <pre-source-exports> <post-source-cmds>
# A child that does what a suite does: arrives with <pre> in its env, sources
# scratch.sh, points at a stub worker, and runs the real bin/agent-call.sh.
run_child() {
  local tree="$T/$1"
  mk_tree "$tree"; : > "$tree/sink"
  env $2 RC_TREE="$tree" RC_POST="$3" RC_DIR="$DIR" RC_T="$T" HARNESS_TEST_SANDBOX=1 bash -c '
    . "$RC_DIR/tests/lib/scratch.sh" || exit 1
    printf "%s|%s\n" "${OPENROUTER_API_KEY+set}" "${JOB_ID+set}" > "$RC_TREE/after-source.txt"
    unset HARNESS_TEST_SANDBOX OPENROUTER_KEY_URL
    export JOBS_URL=http://jobs-stub.invalid HARNESS_SECRET=x FLEET_CONF="$RC_T/fleet.conf"
    eval "$RC_POST"
    export PATH="$RC_T/fakebin:$PATH" HARNESS="$RC_TREE" HOME="$RC_TREE" CURL_SINK="$RC_TREE/sink" \
           RUNNER_REVIEW=openrouter CALL_GUARD=0 JOBS_RETRIES=0 JOBS_OVERLOAD_RETRIES=0 CONTEXT_BUDGETS="$RC_DIR/catalog/context-budgets.json"
    bash "$RC_DIR/bin/agent-call.sh" review lproj fixture-model 60 "$RC_TREE/out.txt" hello
  ' >"$tree/child.log" 2>&1
}

hits() { grep -c -- "$2" "$T/$1/sink" 2>/dev/null; }

# S1. the key ambient
run_child s1 "OPENROUTER_API_KEY=$K" ''
N=$(hits s1 'openrouter\.ai'); [ "$N" = 0 ] && ok \
  || bad "S1: agent-call sent $N request(s) to openrouter.ai with the key ambient: $(grep 'openrouter' "$T/s1/sink" | sort -u | tr '\n' ' ')"

# S2. JOB_ID ambient
run_child s2 "JOB_ID=$JID" ''
N=$(hits s2 '/api/jobs/'); [ "$N" = 0 ] && ok \
  || bad "S2: agent-call sent $N request(s) to /api/jobs/ with JOB_ID ambient: $(grep '/api/jobs/' "$T/s2/sink" | sort -u | tr '\n' ' ')"

# S3. both ambient: neither survives the source
run_child s3 "OPENROUTER_API_KEY=$K JOB_ID=$JID" ''
A3=$(cat "$T/s3/after-source.txt" 2>/dev/null)
[ "$A3" = "|" ] && ok || bad "S3: after sourcing scratch.sh OPENROUTER_API_KEY|JOB_ID is '$A3', want neither set ('|')"
N=$(hits s3 'openrouter\.ai\|/api/jobs/'); [ "$N" = 0 ] && ok \
  || bad "S3: $N request(s) to openrouter.ai or /api/jobs/ with both ambient"

# C1. control: set after the source, both leaks are seen
run_child c1 '' "export OPENROUTER_API_KEY=$K JOB_ID=$JID"
N=$(hits c1 'openrouter\.ai'); [ "${N:-0}" -ge 1 ] && ok \
  || bad "C1: no openrouter.ai request with the key set after the source, so S1 proves nothing: $(tail -n 3 "$T/c1/child.log" | tr '\n' ' ')"
N=$(hits c1 "/api/jobs/$JID"); [ "${N:-0}" -ge 1 ] && ok \
  || bad "C1: no /api/jobs/$JID request with JOB_ID set after the source, so S2 proves nothing: $(sort -u "$T/c1/sink" | tr '\n' ' ')"

# B1. budget: no host but a .invalid stub across S1-S3
for c in s1 s2 s3; do
  X=$(grep -oE 'https?://[^/ ]+' "$T/$c/sink" 2>/dev/null | grep -vE '\.invalid$' | sort -u)
  [ -z "$X" ] && ok || bad "B1: $c sent requests to non-stub host(s): $(tr '\n' ' ' <<<"$X")"
done

echo "scratch-ambient-vendor-vars.bh-4112-test: $PASS pass, $FAIL fail"
[ "$FAIL" = 0 ]
