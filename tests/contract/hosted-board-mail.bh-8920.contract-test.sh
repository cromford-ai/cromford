#!/bin/bash
# contract-test
# tests/contract/hosted-board-mail.bh-8920.contract-test.sh — the REAL Resend
# send through the hosted board's mail seam worker/jobs/src/lib/mail-seam.js
# (BH-8920; iron law BH-7563 rule 4). It is not in the PR loop
# `tests/*.sh tests/mc/*.sh`: .github/workflows/vendor-contract.yml runs it, one
# job at a time, on a push to main, nightly, and on a PR that touches
# tests/contract/**. No mail reaches a person: C3 and C4 send to Resend's test
# inbox delivered@resend.dev.
#   C1  a bad key answers {status:"failed", reason:"auth"}, and the output
#       does not hold the key
#   C2  the real key with to = not-an-address answers failed/rejected
#   C3  the real key with to = delivered@resend.dev answers sent with an id
#   C4  the same idempotencyKey twice: the same id, or the second is not a
#       new send (failed, no id)
#   C5  fake mode (MAIL_SEAM_MODE=fake) with a fetch that throws answers sent
#       and makes 0 fetch calls
# A vendor failure is not a code failure (rule 7): no RESEND_API_KEY, a
# network failure, a timeout, a 429 or a 5xx (seam reasons network, timeout,
# rate-limited, vendor) prints `SKIP vendor: <reason>`, writes one
# bin/lane-alert.sh --severity warn line (into the checkout's own logs/, never
# a live harness), prints a ::warning:: and exits 0.
# RESEND_CONTRACT_FROM sets the sender (default onboarding@resend.dev, the
# sender Resend allows with no verified domain).
# Run: RESEND_API_KEY=... bash tests/contract/hosted-board-mail.bh-8920.contract-test.sh
set -uo pipefail
DIR=$(cd "$(dirname "$0")/../.." && pwd)
SEAM="$DIR/worker/jobs/src/lib/mail-seam.js"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: expected '$3', got '$2'"; fi; }

skip() {
  echo "SKIP vendor: $1"
  HARNESS="$DIR" HARNESS_ENV_DIR="$DIR/env" "$DIR/bin/lane-alert.sh" --severity warn --id vendor-contract-hosted-board-mail \
    vendor-contract "hosted-board mail contract suite skipped: $1" >/dev/null 2>&1
  echo "::warning::hosted-board mail contract suite skipped: $1"
  exit 0
}

[ -n "${RESEND_API_KEY:-}" ] || skip "RESEND_API_KEY is not set"
command -v node >/dev/null 2>&1 || { echo "FAIL: node is not on PATH"; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "FAIL: jq is not on PATH"; exit 1; }
[ -f "$SEAM" ] || { echo "FAIL: $SEAM is missing"; exit 1; }
FROM="${RESEND_CONTRACT_FROM:-onboarding@resend.dev}"
# One id per CI run (BH-8920 round 3): fixed inside a run, new for each CI
# run and attempt. No wall clock, no pid, no random value (determinism lint).
RUN_ID="bh8920-contract-${GITHUB_RUN_ID:-local}-${GITHUB_RUN_ATTEMPT:-1}"

# seam_send <mode real|fake> <to> <idempotencyKey> — one seam.send call in
# node; prints the result as one JSON line, plus "fetchCalls" (the count of
# globalThis.fetch calls the seam made). The key travels in CT_KEY (env, never
# argv, so ps never shows it).
seam_send() {
  CT_SEAM="$SEAM" CT_MODE="$1" CT_TO="$2" CT_IDEM="$3" CT_FROM="$FROM" node --input-type=module -e '
    const { mailSeam } = await import(process.env.CT_SEAM);
    const fake = process.env.CT_MODE === "fake";
    let calls = 0;
    const realFetch = globalThis.fetch;
    globalThis.fetch = (...a) => {
      calls += 1;
      if (fake) throw new Error("contract C5: fetch must not be called in fake mode");
      return realFetch(...a);
    };
    const env = fake ? { MAIL_SEAM_MODE: "fake" } : { RESEND_API_KEY: process.env.CT_KEY || "" };
    const r = await mailSeam(env).send({
      to: process.env.CT_TO,
      subject: "cromford hosted-board mail contract",
      text: "Contract test. No reply is needed.",
      from: process.env.CT_FROM,
      idempotencyKey: process.env.CT_IDEM,
    });
    process.stdout.write(JSON.stringify({ ...r, fetchCalls: calls }) + "\n");
  ' 2>&1
}

# vendor_skip <case> <json> — SKIP when the seam answered a vendor-side reason.
vendor_skip() {
  local reason
  jq -e 'type == "object"' >/dev/null 2>&1 <<<"$2" || { bad "$1: the seam answer is not JSON: $2"; return 0; }
  reason=$(jq -r '.reason // empty' <<<"$2")
  case "$reason" in network|timeout|rate-limited|vendor) skip "$1: the seam answered failed/$reason" ;; esac
}

# C1 — a bad key is refused as auth, and the key is not in the output.
BAD_KEY='re_bad_fixture_key_bh8920'
out=$(CT_KEY="$BAD_KEY" seam_send real "delivered@resend.dev" "$RUN_ID-c1"); rc=$?
[ "$rc" = 0 ] || { bad "C1 node rc $rc: $out"; out='{}'; }
vendor_skip "C1 bad-key call" "$out"
eq "C1 bad key status" "$(jq -r '.status' <<<"$out")" failed
eq "C1 bad key reason" "$(jq -r '.reason' <<<"$out")" auth
case "$out" in *"$BAD_KEY"*) bad "C1 the bad key is in the output" ;; *) ok ;; esac

# C2 — the body reaches Resend: an invalid recipient is refused.
out=$(CT_KEY="$RESEND_API_KEY" seam_send real "not-an-address" "$RUN_ID-c2"); rc=$?
[ "$rc" = 0 ] || { bad "C2 node rc $rc: $out"; out='{}'; }
vendor_skip "C2 invalid-to call" "$out"
eq "C2 invalid to status" "$(jq -r '.status' <<<"$out")" failed
eq "C2 invalid to reason" "$(jq -r '.reason' <<<"$out")" rejected
case "$out" in *"$RESEND_API_KEY"*) bad "C2 the key is in the output" ;; *) ok ;; esac

# C3 — a valid send to Resend's test inbox answers sent with an id.
out=$(CT_KEY="$RESEND_API_KEY" seam_send real "delivered@resend.dev" "$RUN_ID-c3"); rc=$?
[ "$rc" = 0 ] || { bad "C3 node rc $rc: $out"; out='{}'; }
vendor_skip "C3 send call" "$out"
eq "C3 send status" "$(jq -r '.status' <<<"$out")" sent
[ -n "$(jq -r '.id // empty' <<<"$out")" ] && ok || bad "C3 send has no id: $out"
case "$out" in *"$RESEND_API_KEY"*) bad "C3 the key is in the output" ;; *) ok ;; esac

# C4 — the same idempotencyKey twice is one send.
first=$(CT_KEY="$RESEND_API_KEY" seam_send real "delivered@resend.dev" "$RUN_ID-c4"); rc=$?
[ "$rc" = 0 ] || { bad "C4 first node rc $rc: $first"; first='{}'; }
vendor_skip "C4 first call" "$first"
eq "C4 first status" "$(jq -r '.status' <<<"$first")" sent
id1=$(jq -r '.id // empty' <<<"$first")
second=$(CT_KEY="$RESEND_API_KEY" seam_send real "delivered@resend.dev" "$RUN_ID-c4"); rc=$?
[ "$rc" = 0 ] || { bad "C4 second node rc $rc: $second"; second='{}'; }
# A 409 (Resend: the key is in use) maps to failed/vendor; here that is "not a
# new send", so only network, timeout and rate-limited SKIP.
case "$(jq -r '.reason // empty' <<<"$second" 2>/dev/null)" in
  network|timeout|rate-limited) skip "C4 second call: the seam answered failed/$(jq -r '.reason' <<<"$second")" ;;
esac
s2=$(jq -r '.status' <<<"$second"); id2=$(jq -r '.id // empty' <<<"$second")
if [ "$s2" = sent ] && [ -n "$id1" ] && [ "$id2" = "$id1" ]; then ok
elif [ "$s2" != sent ] && [ -z "$id2" ]; then ok
else bad "C4 the second send is a new send: first=$first second=$second"; fi

# C5 — fake mode sends nothing on the network.
out=$(seam_send fake "delivered@resend.dev" "$RUN_ID-c5"); rc=$?
eq "C5 node rc" "$rc" 0
eq "C5 fake status" "$(jq -r '.status' <<<"$out" 2>/dev/null)" sent
eq "C5 fake id" "$(jq -r '.id' <<<"$out" 2>/dev/null)" fake-mail-1
eq "C5 fake fetch calls" "$(jq -r '.fetchCalls' <<<"$out" 2>/dev/null)" 0

echo "hosted-board-mail.contract: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
