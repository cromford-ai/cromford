#!/bin/bash
# contract-test
# tests/contract/deepgram.bh-10112.contract-test.sh — the REAL Deepgram call
# through the seam bin/lib/vendor/deepgram.sh deepgram_transcribe (BH-10112;
# iron law BH-7563 rule 4). Not in the PR loop `tests/*.sh tests/mc/*.sh`:
# .github/workflows/vendor-contract.yml runs it, one job at a time, on a push
# to main, nightly, and on a PR that touches bin/lib/vendor/** or
# tests/contract/**. The audio is 1 s of silence made here (python wave), so
# no ffmpeg is needed.
#   C1  a bad key: rc 1, and the output does not hold the key
#   C2  the real key and 1 s of silence: rc 0, no utterance line
#   C3  the real key and a file that is not audio: rc 1 (Deepgram answers 4xx)
#   C4  each real call writes one VENDOR_CALL_LOG line
#   C5  fake mode answers the seed lines and writes 0 VENDOR_CALL_LOG lines
# A vendor failure is not a code failure (rule 7): no DEEPGRAM_API_KEY, a curl
# failure, a 429 or a 5xx prints `SKIP vendor: <reason>`, writes one
# bin/lane-alert.sh --severity warn line (into the checkout's own logs/), prints
# a ::warning:: and exits 0.
# Run: DEEPGRAM_API_KEY=... bash tests/contract/deepgram.bh-10112.contract-test.sh
set -uo pipefail
DIR=$(cd "$(dirname "$0")/../.." && pwd)
. "$DIR/bin/lib/vendor/deepgram.sh" || exit 1
export HARNESS_VENDOR_FAKE=0
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: expected '$3', got '$2'"; fi; }
W=$(mktemp -d "${TMPDIR:-/tmp}/dg-contract.XXXXXX") || exit 1
trap 'rm -rf "$W"' EXIT

skip() {
  echo "SKIP vendor: $1"
  HARNESS="$DIR" HARNESS_ENV_DIR="$DIR/env" "$DIR/bin/lane-alert.sh" --severity warn --id vendor-contract-deepgram \
    vendor-contract "deepgram contract suite skipped: $1" >/dev/null 2>&1
  echo "::warning::deepgram contract suite skipped: $1"
  exit 0
}
# vendor_error <stderr> — print why, rc 0, when the failure is the vendor's.
vendor_error() {
  case "$1" in
    *"http 000"*) echo "no answer (curl)"; return 0 ;;
    *"http 429"*|*"http 5"[0-9][0-9]*) echo "Deepgram answered ${1##*http }"; return 0 ;;
  esac
  return 1
}

[ -n "${DEEPGRAM_API_KEY:-}" ] || skip "DEEPGRAM_API_KEY is not set"
python3 -I -c 'import sys, wave
w = wave.open(sys.argv[1], "wb"); w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000)
w.writeframes(b"\0\0" * 16000); w.close()' "$W/silence.wav" || { echo "FAIL: could not write the wav"; exit 1; }
printf 'this is not audio\n' > "$W/not-audio.wav"
export VENDOR_CALL_LOG="$W/calls.log"; : > "$VENDOR_CALL_LOG"

# C1 — a bad key.
DG_BAD='dg_bad_fixture_key_0000'
out=$(deepgram_transcribe DG_BAD "$W/silence.wav" 60 2>&1); rc=$?
why=$(vendor_error "$out") && skip "bad-key call: $why"
eq "C1 bad key rc" "$rc" 1
case "$out" in *"$DG_BAD"*) bad "C1 the bad key is in the output" ;; *) ok ;; esac

# C2 — silence.
out=$(deepgram_transcribe DEEPGRAM_API_KEY "$W/silence.wav" 60 2>"$W/err"); rc=$?
why=$(vendor_error "$(cat "$W/err")") && skip "silence call: $why"
eq "C2 silence rc" "$rc" 0
eq "C2 no utterance" "$(grep -c . <<<"$out")" 0

# C3 — not audio.
out=$(deepgram_transcribe DEEPGRAM_API_KEY "$W/not-audio.wav" 60 2>"$W/err"); rc=$?
why=$(vendor_error "$(cat "$W/err")") && skip "not-audio call: $why"
eq "C3 not audio rc" "$rc" 1
grep -q 'http 4[0-9][0-9]' "$W/err" && ok || bad "C3 a 4xx: $(cat "$W/err")"

# C4 — one log line per real call (C1, C2, C3).
eq "C4 three real calls logged" "$(grep -c ' deepgram transcribe$' "$VENDOR_CALL_LOG")" 3

# C5 — fake mode: the seed, no call.
: > "$VENDOR_CALL_LOG"
out=$(HARNESS_VENDOR_FAKE=1 deepgram_transcribe DEEPGRAM_API_KEY "$W/silence.wav" 60 2>&1); rc=$?
eq "C5 fake rc" "$rc" 0
grep -qF 'members list' <<<"$out" && ok || bad "C5 the seed lines: $out"
eq "C5 no real call" "$(grep -c . "$VENDOR_CALL_LOG")" 0

echo "deepgram-contract: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
