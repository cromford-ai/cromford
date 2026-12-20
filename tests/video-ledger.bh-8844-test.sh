#!/bin/bash
# hub-load: writes local stubs of bin/jobs-client.sh, bin/agent-call.sh and bin/beat.sh into the scratch tree and installs the bin/lane-alert.sh closure there; it tests bin/lib/video-ledger.sh, no hub logic
# tests/video-ledger.bh-8844-test.sh — the fleet video ledger and the
# paid-result store (BH-8844, bin/lib/video-ledger.sh).
# The jobs client is a scratch stub ($H/bin/jobs-client.sh, written BEFORE
# scratch_install_closure): a file-backed once-ledger and content store in $T,
# with the worker's claim rule (taken when absent, or not terminal and either
# another status or older than stale_s). JOBS_URL is a .invalid host and no
# curl runs. Each case uses its own media key.
#   L1   keys: share, embed, no-www, ?sid= and ?t= forms of one Loom id give
#        one key loom:<id>, with no `?` and no `https`
#   L2   replay: box A claims, stores the partial record at transcript time
#        (ledger ok, by and stored in the detail), then the complete record;
#        box B (an empty cache) replays context.json and claims nothing. A
#        partial record replays transcript.json + meta.json. The PUT body has
#        exactly {key, complete, context, project, ticket} (W8)
#   L3   empty: 0 lines -> ledger empty; the next prepare replays (no claim)
#   L4   failed: fail, fail, fail -> retry attempts=1, retry attempts=2,
#        failed; then terminal with the reason. ok is refused while
#        transcript.json is absent
#   L5   unavailable: terminal at once with the reason; the next prepare is
#        terminal with `unavailable: <reason>`
#   L6   busy: a working row 10 s old from another box -> busy,
#        in-progress-elsewhere; older than video.claim_stale_s -> claimed,
#        attempt counted
#   L7   ledger down in fleet mode: state down, one `problem <key> ledger` line
#   L8   mode none (no JOBS_URL): state none, no ledger file written
#   L10  cost row: 26 fields, stage/runner/model, priced from the knob, the
#        media key in the note; a failed call writes 0 and unbilled
#   L11  ask once: CLAIMED rc 0, ALREADY rc 3, DOWN rc 1, bad key rc 2; the
#        stub claim refuses stale_s outside the worker's 30..86400 (a 400)
#   L13  a failed store PUT never writes ok: the row stays working until
#        vl_settle writes retry reason=store with one `store` alert; another
#        box claims (never stored-context-missing); the same box re-PUTs from
#        its cache and writes ok stored=1. video.claim_stale_s 0 and 999999
#        are clamped into the worker's range
#   L12  replay-only: no row -> unread and no claim written; a terminal row
#        still reads as terminal
#   L11c, L12c (T7) the same through the real CLI: --replay-only on a key with
#        no row is unread with no claim and no download; --prompt-block triage
#        prints the block (not JSON) and one ASK: line for an unavailable video
#        whose ask is open, none after --ask-claim printed CLAIMED (rc 0);
#        ALREADY rc 3, DOWN rc 1, bad key rc 2
#   End to end through the real bin/ticket-video-context.sh --build (T4: the
#   fallback calls the ledger BEFORE the download; fake yt-dlp and Deepgram
#   seeds, real ffmpeg, stub points call and local transcriber; a "box B" is
#   the same harness with its state/video-cache removed):
#   E2   box A pays (ledger ok, complete record, dg-0.json, transcript.txt,
#        1 cost row, title); box B replays: 0 downloads, 0 transcripts, 0 cost
#        rows, 0 model calls, the same lines, stills not on this box are null
#   E2p  points fail on box A after the transcript: ledger ok and a partial
#        record; box B downloads for the stills only, 0 Deepgram, completes
#   E3   Deepgram silence: ledger empty, 1 priced row; next box: 0 spend
#   E4   download fails: retry 1, retry 2, failed; run 4: no download
#   E5   unavailable: status unavailable with the reason, no alert; run 2: no
#        download; the block counts it as a problem
#   E6   busy elsewhere: 0 downloads, 0 cost rows, in-progress-elsewhere
#   E7   ledger down: no dg-*.json, no Deepgram row, local ran, one alert line
#   E8   mode none: the BH-10112 path runs and the Deepgram row is written
#   E9   the cap: step 0 Deepgram, step 1 local, capped, mixed, 12 s; a
#        failed local step past the cap leaves 7 s transcribed, not a problem
#   E10  the cost row priced from metadata.duration; a Deepgram 500 writes an
#        unbilled 0 row and the local transcriber runs
#   E13  the store PUT fails on box A: status ready, ledger retry reason=store,
#        one store alert, 1 cost row; run 2 on box A (store back): cache-hit
#        repair, ledger ok stored=1, record complete, 0 new cost rows; box B
#        then replays with 0 spend
#   E12  VC_REPLAY_ONLY=1: no row -> unread, no claim, no download; a terminal
#        row reads as unavailable
# Run: HARNESS_TEST_SANDBOX=1 HARNESS_VENDOR_FAKE=1 bash tests/video-ledger.bh-8844-test.sh
set -uo pipefail
# BH-11826: a stub or step in this suite reads stdin. The impact gate feeds its suite list on stdin, so a read here ate the next suite name. Read nothing from the caller.
exec </dev/null
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
FIX="$DIR/tests/fixtures/video/bh-8844"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: expected '$3', got '$2'"; fi; }
has() { if grep -qF -- "$3" <<<"$2"; then ok; else bad "$1: '$3' not in: $2"; fi; }
hasnt() { if grep -qF -- "$3" <<<"$2"; then bad "$1: '$3' must not be in: $2"; else ok; fi; }
export HARNESS_VENDOR_FAKE=1

H="$T/h"
mkdir -p "$H/bin" "$H/logs" "$H/state" "$T/store"
# The jobs client stub. State: $STUB_STORE/<kind>/<sha>.json, ctx/<sha>.json.
cat > "$H/bin/jobs-client.sh" <<'STUB'
# stub bin/jobs-client.sh (tests/video-ledger.bh-8844-test.sh)
_stub_f() { printf '%s/%s/%s.json' "$STUB_STORE" "$1" "$(printf '%s' "$2" | sha256sum | cut -c1-16)"; }
_stub_now() { printf '%s' "${STUB_NOW:-$(date +%s)}"; }
_stub_down() { [ -e "$STUB_STORE/down" ]; }
job_ledger_row() {
  echo "row $1 $2" >> "$STUB_STORE/calls.log"
  _stub_down && return 1
  local f; f=$(_stub_f "$1" "$2")
  [ -s "$f" ] || return 2
  jq -c '{status, detail}' "$f"
}
job_ledger_put() {
  echo "put $1 $2 $3 $4" >> "$STUB_STORE/calls.log"
  _stub_down && return 1
  local f; f=$(_stub_f "$1" "$2"); mkdir -p "${f%/*}"
  jq -nc --arg s "$3" --arg d "${4:-}" --argjson at "$(_stub_now)" --arg a "${JOBS_BOX:-box}" \
    '{status: $s, detail: $d, at: $at, actor: $a}' > "$f"
}
job_ledger_claim() {
  echo "claim $1 $2 $3 $4 $5 $6" >> "$STUB_STORE/calls.log"
  _stub_down && return 1
  # The worker refuses stale_s outside 30..86400 (HTTP 400 -> _jobs_req rc 1).
  [[ "$4" =~ ^[0-9]+$ ]] && [ "$4" -ge 30 ] && [ "$4" -le 86400 ] || { echo "claim-400 $1 $2 $4" >> "$STUB_STORE/calls.log"; return 1; }
  local f st at; f=$(_stub_f "$1" "$2"); mkdir -p "${f%/*}"
  if [ -s "$f" ]; then
    st=$(jq -r .status "$f"); at=$(jq -r .at "$f")
    if [[ ",$5," == *",$st,"* ]] || { [ "$st" = "$3" ] && [ $(( $(_stub_now) - at )) -le "$4" ]; }; then
      printf '%s' "$st"; return 3
    fi
  fi
  jq -nc --arg s "$3" --arg d "${6:-}" --argjson at "$(_stub_now)" --arg a "${JOBS_BOX:-box}" \
    '{status: $s, detail: $d, at: $at, actor: $a}' > "$f"
  printf '%s' "$3"
}
_jobs_req() {
  echo "req $1 $2" >> "$STUB_STORE/calls.log"
  _stub_down && return 1
  local k f
  case "$1 $2" in
    "GET /api/video-contexts?key="*)
      k=${2#*key=}; k=${k//%3A/:}; f=$(_stub_f ctx "$k")
      [ -s "$f" ] || return 2
      cat "$f" ;;
    "PUT /api/video-contexts")
      [ -e "$STUB_STORE/put-down" ] && { echo "put-503" >> "$STUB_STORE/calls.log"; return 1; }
      printf '%s\n' "$3" >> "$STUB_STORE/puts.log"
      k=$(jq -r .key <<<"$3"); f=$(_stub_f ctx "$k"); mkdir -p "${f%/*}"
      if [ -s "$f" ] && [ "$(jq -r .complete "$f")" = 1 ] && [ "$(jq -r .complete <<<"$3")" != 1 ]; then
        printf '{"key":"%s","stored":false}' "$k"; return 0
      fi
      jq -c '{key, complete, context, updated_at: "2026-12-15T00:00:00Z"}' <<<"$3" > "$f"
      printf '{"key":"%s","stored":true}' "$k" ;;
    *) return 1 ;;
  esac
}
STUB
# The end-to-end stubs (T4): written before the closure, which never
# overwrites a file that exists. agent-call.sh fails when STUB_POINTS_FAIL=1;
# transcribe.sh (the free local transcriber) fails when STUB_LOCAL_FAIL=1.
cat > "$H/bin/agent-call.sh" <<'EOF'
#!/bin/bash
echo "$1 $2 $3" >> "$HARNESS/agent-calls.log"
[ "${STUB_POINTS_FAIL:-0}" = 1 ] && exit 1
printf '[{"atSec": 1, "text": "Point one.", "kind": "look"}]\n' > "$5"
exit 0
EOF
cat > "$H/bin/transcribe.sh" <<'EOF'
#!/bin/bash
echo "$*" >> "$HARNESS/transcribe-calls.log"
[ "${STUB_LOCAL_FAIL:-0}" = 1 ] && exit 1
printf '0.5\tlocal words one\n'
EOF
printf '#!/bin/bash\nexit 0\n' > "$H/bin/beat.sh"
chmod +x "$H/bin/agent-call.sh" "$H/bin/transcribe.sh" "$H/bin/beat.sh"
scratch_install_closure bin/lane-alert.sh "$H" >/dev/null || bad "install lane-alert closure"
mkdir -p "$H/prompts" && cp "$DIR/prompts/video-points.md" "$H/prompts/" || bad "install the points prompt"
: > "$T/alerts.conf"; export ALERTS_CONF="$T/alerts.conf"
scratch_install_closure bin/ticket-video-context.sh "$H" >/dev/null || bad "install closure"
[ -f "$H/bin/lib/video-ledger.sh" ] || bad "the closure has no bin/lib/video-ledger.sh"
bash -n "$DIR/bin/lib/video-ledger.sh" || bad "bin/lib/video-ledger.sh does not parse"
export STUB_STORE="$T/store" JOBS_BOX=box-a
FLEET_URL="https://jobs.fixture.invalid"; FLEET_SECRET="secret-fixture-1"
export JOBS_URL="$FLEET_URL" HARNESS_SECRET="$FLEET_SECRET" HARNESS="$H"
# shellcheck source=/dev/null
. "$H/bin/jobs-client.sh" || exit 1
# shellcheck source=../bin/lib/video-context.sh
. "$H/bin/lib/video-context.sh" || { echo "FAIL: cannot source video-context.sh"; exit 1; }

newkey() { printf 'loom:%s' "$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"; }
lrow() { local f; f="$STUB_STORE/video_media/$(printf '%s' "$1" | sha256sum | cut -c1-16).json"; [ -s "$f" ] && jq -r '.status + " " + .detail' "$f"; }
claims() { grep -c "^claim $1 $2 " "$STUB_STORE/calls.log" 2>/dev/null || true; }
cache() { local d="$T/cache-$1-$(printf '%s' "$2" | sha256sum | cut -c1-8)"; mkdir -p "$d"; printf '%s' "$d"; }

# ── L1: one key for every form of one Loom id ───────────────────────────────
keys=$(vc_scan_links "$FIX/gh-issue-loom-forms.json" | cut -f1)
eq "L1 one key" "$keys" "loom:bh8844fixturevideo00000000000001"
hasnt "L1 no ? in the key" "$keys" "?"
hasnt "L1 no https in the key" "$keys" "https"
# L1-knobs (T5): each new vc_knob fallback equals its seed in the BH-8844 fragment.
SEEDF=$(ls "$DIR"/worker/jobs/schema.d/*-bh-8844-video-contexts.sql 2>/dev/null)
eq "L1-knobs one fragment" "$(printf '%s\n' "$SEEDF" | grep -c .)" 1
for kn in max_attempts claim_stale_s deepgram_cap_s deepgram_usd_per_min block_budget_pct; do
  seed=$(grep -o "('video\.$kn', '[^']*'" "$SEEDF" | sed "s/.*, '//; s/'\$//")
  eq "L1-knobs $kn seed = fallback" "$(env -u "VIDEO_${kn^^}" bash -c '. "$1"; vc_knob "$2" ""' _ "$H/bin/lib/video-context.sh" "$kn" 2>/dev/null)" "$seed"
done

# ── L2: box A pays, box B replays ───────────────────────────────────────────
eq "L2 mode" "$(vl_mode)" fleet
K=$(newkey); CA=$(cache a "$K")
vl_prepare proj TK-1 "$K" "$CA"
eq "L2 A claimed" "$VL_STATE" claimed
has "L2 A working row" "$(lrow "$K")" "working attempts=1;"
printf '[{"atSec":0.5,"text":"S0: one"},{"atSec":4,"text":"S1: two"}]\n' > "$CA/transcript.json"
printf '{"title":"Walk-through","durationSec":12,"transcribedSec":12,"capped":false,"transcriber":"deepgram"}\n' > "$CA/meta.json"
vl_transcript_done "$K" "$CA" deepgram; rc=$?
eq "L2 transcript_done rc" "$rc" 0
eq "L2 ledger ok" "$(lrow "$K")" "ok attempts=1;reason=;by=deepgram;stored=1"
part=$(tail -1 "$STUB_STORE/puts.log")
eq "L2 W8 body keys" "$(jq -c 'keys' <<<"$part")" '["complete","context","key","project","ticket"]'
eq "L2 partial complete" "$(jq -r .complete <<<"$part")" 0
eq "L2 partial lines" "$(jq -c '.context.lines | length' <<<"$part")" 2
eq "L2 partial title" "$(jq -r '.context.title' <<<"$part")" "Walk-through"
eq "L2 partial project+ticket" "$(jq -r '.project + " " + .ticket' <<<"$part")" "proj TK-1"
# a partial record replays the transcript on another box
CP=$(cache p "$K")
JOBS_BOX=box-p vl_prepare proj TK-1 "$K" "$CP"
eq "L2 partial replay state" "$VL_STATE" replayed-partial
eq "L2 partial replay transcript" "$(jq -c . "$CP/transcript.json" 2>/dev/null)" "$(jq -c . "$CA/transcript.json")"
eq "L2 partial replay meta" "$(jq -r .transcriber "$CP/meta.json" 2>/dev/null)" deepgram
# box A finishes the context
jq -nc --arg k "$K" '{key:$k, kind:"loom", url:"https://www.loom.com/share/x", durationSec:12, title:"Walk-through",
  lines:[{atSec:0.5,text:"S0: one"},{atSec:4,text:"S1: two"}], frames:[{atSec:0,file:"stills/still-0.jpg"}],
  points:[{atSec:1,text:"p",kind:"look"}]}' > "$CA/context.json"
vl_context_done "$K" "$CA"; eq "L2 context_done rc" "$?" 0
eq "L2 complete stored" "$(tail -1 "$STUB_STORE/puts.log" | jq -r .complete)" 1
# box B: an empty cache, the same fleet store
CB=$(cache b "$K"); nclaims=$(claims video_media "$K")
JOBS_BOX=box-b vl_prepare proj TK-1 "$K" "$CB"
eq "L2 B replayed" "$VL_STATE" replayed
# TEST-CHANGE (BH-11826): compare the 8 context keys this test wrote, not the whole document; every value written is still compared.
CTX_FIELDS='{key, kind, url, durationSec, title, lines, frames, points}'
eq "L2 B context" "$(jq -cS "$CTX_FIELDS" "$CB/context.json" 2>/dev/null)" "$(jq -cS "$CTX_FIELDS" "$CA/context.json")"
eq "L2 B no claim" "$(claims video_media "$K")" "$nclaims"
has "L2 B log line" "$(cat "$H/logs/video-context.log")" "ledger $K replayed"
# a partial PUT after the complete one never replaces it
vl_store_put "$K" 0 '{"lines":[]}'; eq "L2 late partial rc" "$?" 0
eq "L2 complete kept" "$(vl_store_get "$K" | jq -r .complete)" 1

# ── L3: empty is terminal ───────────────────────────────────────────────────
K=$(newkey); C=$(cache a "$K")
vl_prepare proj TK-3 "$K" "$C"; eq "L3 claimed" "$VL_STATE" claimed
printf '[]\n' > "$C/transcript.json"
vl_transcript_done "$K" "$C" deepgram
has "L3 ledger empty" "$(lrow "$K")" "empty attempts=1;"
n=$(claims video_media "$K")
vl_prepare proj TK-3 "$K" "$(cache b "$K")"
eq "L3 second prepare replays" "$VL_STATE" replayed-partial
eq "L3 no second claim" "$(claims video_media "$K")" "$n"

# ── L4: three failures, then terminal ───────────────────────────────────────
K=$(newkey); C=$(cache a "$K")
for i in 1 2 3; do
  vl_prepare proj TK-4 "$K" "$C"; eq "L4 run $i claimed" "$VL_STATE" claimed
  if [ "$i" = 1 ]; then
    vl_transcript_done "$K" "$C" deepgram; eq "L4 ok refused rc" "$?" 1
    has "L4 still working" "$(lrow "$K")" "working "
  fi
  vl_finish "$K" fail "download: rc 1"
  case "$i" in
    1) eq "L4 run 1 row" "$(lrow "$K")" "retry attempts=1;reason=download: rc 1;by=none;stored=0" ;;
    2) eq "L4 run 2 row" "$(lrow "$K")" "retry attempts=2;reason=download: rc 1;by=none;stored=0" ;;
    3) eq "L4 run 3 row" "$(lrow "$K")" "failed attempts=3;reason=download: rc 1;by=none;stored=0" ;;
  esac
done
n=$(claims video_media "$K")
vl_prepare proj TK-4 "$K" "$C"
eq "L4 run 4 terminal" "$VL_STATE" terminal
eq "L4 run 4 reason" "$VL_REASON" "download: rc 1"
eq "L4 run 4 no claim" "$(claims video_media "$K")" "$n"
# a finish by a process that does not hold the claim writes nothing
vl_finish "$K" fail "late"; has "L4 no write without the claim" "$(lrow "$K")" "failed attempts=3;"

# ── L5: unavailable is terminal at once ─────────────────────────────────────
K5=$(newkey); C=$(cache a "$K5")
vl_prepare proj TK-5 "$K5" "$C"; eq "L5 claimed" "$VL_STATE" claimed
vl_finish "$K5" unavailable "This video is private"
has "L5 ledger" "$(lrow "$K5")" "unavailable attempts=1;reason=This video is private;"
vl_prepare proj TK-5 "$K5" "$(cache b "$K5")"
eq "L5 terminal" "$VL_STATE" terminal
eq "L5 reason" "$VL_REASON" "unavailable: This video is private"
if [ -s "$H/logs/ALERTS.log" ] && grep -q "$K5" "$H/logs/ALERTS.log"; then bad "L5 an ALERTS line"; else ok; fi
# a reason with the detail's separators cannot break the detail
K=$(newkey); vl_prepare proj TK-5 "$K" "$(cache a "$K")"; vl_finish "$K" fail "a;b=c"
has "L5 reason cleaned" "$(lrow "$K")" "reason=a,b:c;by="

# ── L6: busy, then stale ────────────────────────────────────────────────────
K=$(newkey); NOW=$(date +%s)
STUB_NOW=$((NOW - 10)) JOBS_BOX=box-other job_ledger_put video_media "$K" working "attempts=1;reason=;by=none;stored=0"
STUB_NOW=$NOW vl_prepare proj TK-6 "$K" "$(cache a "$K")"
eq "L6 busy" "$VL_STATE" busy
eq "L6 reason" "$VL_REASON" in-progress-elsewhere
has "L6 row unchanged" "$(lrow "$K")" "working attempts=1;"
STUB_NOW=$((NOW + 7300)) vl_prepare proj TK-6 "$K" "$(cache a "$K")"
eq "L6 stale claimed" "$VL_STATE" claimed
eq "L6 attempt counted" "$VL_ATTEMPTS" 2
VIDEO_CLAIM_STALE_S=30 STUB_NOW=$((NOW + 7340)) vl_prepare proj TK-6 "$K" "$(cache a "$K")"
eq "L6 knob read (30 s, a 40 s claim)" "$VL_STATE" claimed

# ── L7: ledger down ─────────────────────────────────────────────────────────
K=$(newkey); : > "$STUB_STORE/down"
vl_prepare proj TK-7 "$K" "$(cache a "$K")"
eq "L7 down" "$VL_STATE" down
eq "L7 one alert line" "$(grep -c "^problem $K ledger" "$H/logs/video-context.log")" 1
# a down store makes no ledger write
vl_finish "$K" fail x; vl_transcript_done "$K" "$(cache a "$K")"
eq "L7 no writes" "$(grep -c "^put video_media $K " "$STUB_STORE/calls.log")" 0
rm -f "$STUB_STORE/down"

# ── L8: mode none ───────────────────────────────────────────────────────────
K=$(newkey)
JOBS_URL="" vl_prepare proj TK-8 "$K" "$(cache a "$K")"
eq "L8 state none" "$VL_STATE" none
eq "L8 mode none" "$(JOBS_URL="" vl_mode)" none
eq "L8 no ledger call" "$(grep -c " $K" "$STUB_STORE/calls.log")" 0

# ── L10: the cost row ───────────────────────────────────────────────────────
rm -f "$H/logs/cost.csv"
VIDEO_DEEPGRAM_USD_PER_MIN=0.006 vl_cost_row proj TK-10 "loom:abc10" 0 30 0
VIDEO_DEEPGRAM_USD_PER_MIN=0.006 vl_cost_row proj TK-10 "loom:abc10" 1 12 1
eq "L10 header" "$(head -1 "$H/logs/cost.csv")" "$COST_ROW_HDR"
r1=$(sed -n 2p "$H/logs/cost.csv"); r2=$(sed -n 3p "$H/logs/cost.csv")
eq "L10 fields" "$(awk -F, '{print NF}' <<<"$r1")" 26
eq "L10 stage runner model" "$(awk -F, '{print $4" "$5" "$6}' <<<"$r1")" "video-transcript deepgram nova-3"
eq "L10 cost" "$(awk -F, '{print $13}' <<<"$r1")" 0.003000
eq "L10 billed" "$(awk -F, '{print $8}' <<<"$r1")" 30
eq "L10 source" "$(awk -F, '{print $18}' <<<"$r1")" vendor
eq "L10 ticket" "$(awk -F, '{print $20}' <<<"$r1")" TK-10
has "L10 note" "$(awk -F, '{print $24}' <<<"$r1")" "media=loom:abc10 step=0 billed_s=30"
eq "L10 lane" "$(awk -F, '{print $25}' <<<"$r1")" video-context
eq "L10 failed cost" "$(awk -F, '{print $13" "$18" "$7}' <<<"$r2")" "0 unbilled 1"
eq "L10 reader sum" "$(awk -F, '$4=="video-transcript"{s+=$13} END{printf "%.6f", s}' "$H/logs/cost.csv")" 0.003000
# the knob fallback prices the row when no override is set
VIDEO_DEEPGRAM_USD_PER_MIN="" vl_cost_row proj TK-10 "loom:abc10" 2 60 0
eq "L10 fallback rate" "$(tail -1 "$H/logs/cost.csv" | awk -F, '{print $13}')" 0.006300
# billed seconds: the raw answer's metadata.duration, else the fallback
printf '{"metadata":{"duration":42.5}}\n' > "$T/raw.json"
eq "L10 billed from raw" "$(vl_billed_s "$T/raw.json" 600)" 42.5
eq "L10 billed fallback" "$(vl_billed_s "$T/none.json" 600)" 600

# ── L11: ask once ───────────────────────────────────────────────────────────
out=$(vl_ask_claim "$K5"); rc=$?
eq "L11 first" "$out $rc" "CLAIMED 0"
out=$(vl_ask_claim "$K5"); rc=$?
eq "L11 second" "$out $rc" "ALREADY 3"
out=$(STUB_NOW=$(( $(date +%s) + 86400 )) vl_ask_claim "$K5"); rc=$?
eq "L11 a day later" "$out $rc" "ALREADY 3"
eq "L11 state" "$(vl_ask_state "$K5")" asked
eq "L11 open state" "$(vl_ask_state "$(newkey)")" open
: > "$STUB_STORE/down"
out=$(vl_ask_claim "$(newkey)"); rc=$?
eq "L11 down" "$out $rc" "DOWN 1"
eq "L11 down state" "$(vl_ask_state "$K5")" down
rm -f "$STUB_STORE/down"
vl_ask_claim "https://www.loom.com/share/x" >/dev/null; eq "L11 bad key rc" "$?" 2
eq "L11 no claim was a 400" "$(grep -c '^claim-400 ' "$STUB_STORE/calls.log")" 0
eq "L11 ask stale_s in range" "$(grep "^claim video_media_ask $K5 " "$STUB_STORE/calls.log" | head -1 | cut -d' ' -f5)" 7200

# ── L13: a failed store PUT never writes ok ─────────────────────────────────
K=$(newkey); CA=$(cache l13a "$K")
vl_prepare proj TK-13 "$K" "$CA"
eq "L13 claimed" "$VL_STATE" claimed
printf '[{"atSec":0.5,"text":"S0: one"}]\n' > "$CA/transcript.json"
printf '{"title":"t","durationSec":5,"transcribedSec":5,"capped":false,"transcriber":"deepgram"}\n' > "$CA/meta.json"
: > "$STUB_STORE/put-down"
vl_transcript_done "$K" "$CA" deepgram; eq "L13 transcript_done rc" "$?" 0
has "L13 row still working" "$(lrow "$K")" "working attempts=1;"
[ -f "$CA/store-pending" ] && ok || bad "L13 store-pending marker"
eq "L13 held status" "$VL_PENDING_STATUS" ok
jq -nc --arg k "$K" '{key:$k, kind:"loom", url:"u", durationSec:5, lines:[{atSec:0.5,text:"S0: one"}], frames:[], points:[], transcriber:"deepgram"}' > "$CA/context.json"
vl_context_done "$K" "$CA"; eq "L13 context_done rc on a failed PUT" "$?" 1
vl_settle "$K"
eq "L13 settled retry" "$(lrow "$K")" "retry attempts=1;reason=store;by=deepgram;stored=0"
has "L13 store alert" "$(cat "$H/logs/video-context.log")" "problem $K store"
CB=$(cache l13b "$K")
JOBS_BOX=box-b vl_prepare proj TK-13 "$K" "$CB"
eq "L13 box B claims, never stored-missing" "$VL_STATE" claimed
JOBS_BOX=box-b vl_finish "$K" fail download
rm -f "$STUB_STORE/put-down"
vl_repair proj TK-13 "$K" "$CA"
eq "L13 repair writes ok" "$(lrow "$K")" "ok attempts=3;reason=;by=deepgram;stored=1"
[ -f "$CA/store-pending" ] && bad "L13 marker left after the repair" || ok
CC=$(cache l13c "$K")
JOBS_BOX=box-c vl_prepare proj TK-13 "$K" "$CC"
eq "L13 box C replays" "$VL_STATE" replayed
eq "L13 box C lines" "$(jq -c .lines "$CC/context.json")" '[{"atSec":0.5,"text":"S0: one"}]'
# the same box with only transcript.json re-PUTs on the next claim
K=$(newkey); CA=$(cache l13d "$K")
vl_prepare proj TK-13 "$K" "$CA"
printf '[]\n' > "$CA/transcript.json"
: > "$STUB_STORE/put-down"; vl_transcript_done "$K" "$CA" deepgram; vl_settle "$K"; rm -f "$STUB_STORE/put-down"
eq "L13 empty held then retry" "$(lrow "$K")" "retry attempts=1;reason=store;by=deepgram;stored=0"
vl_prepare proj TK-13 "$K" "$CA"; vl_transcript_done "$K" "$CA" deepgram
eq "L13 same box re-PUT" "$(lrow "$K")" "empty attempts=2;reason=;by=deepgram;stored=1"
# the stale knob is clamped into the worker's range
for v in 0 999999; do
  K=$(newkey); VIDEO_CLAIM_STALE_S=$v vl_prepare proj TK-13 "$K" "$(cache "l13s$v" "$K")"
  eq "L13 claim_stale_s $v still claims" "$VL_STATE" claimed
done
eq "L13 no 400 after the clamp" "$(grep -c '^claim-400 ' "$STUB_STORE/calls.log")" 0

# ── L12: replay-only never claims ───────────────────────────────────────────
K=$(newkey)
vl_prepare proj TK-12 "$K" "$(cache a "$K")" replay-only
eq "L12 unread" "$VL_STATE" unread
eq "L12 no claim" "$(claims video_media "$K")" 0
eq "L12 no row" "$(lrow "$K")" ""
vl_prepare proj TK-12 "$K5" "$(cache c "$K5")" replay-only
eq "L12 terminal still read" "$VL_STATE" terminal

# ── L11, L12 through the real bin/ticket-video-context.sh (T7) ──────────────
# No --build and no download, so these cases need no ffmpeg.
cli() { env HARNESS="$H" bash "$H/bin/ticket-video-context.sh" proj TK-C "$@" 2>/dev/null; }
iss() { local f="$T/iss-${1#loom:}.json"; jq -nc --arg u "https://www.loom.com/share/${1#loom:}" '{title:"t", body:("watch " + $u), comments:[]}' > "$f"; printf '%s' "$f"; }
KC=$(newkey); ndl=$(grep -c "^download " "$H/logs/video-context.log" 2>/dev/null || true)
out=$(cli --json-in "$(iss "$KC")" --replay-only); rc=$?
eq "L12 cli rc" "$rc" 0
eq "L12 cli unread" "$(jq -r '.videos[0].status' <<<"$out" 2>/dev/null)" unread
eq "L12 cli no claim" "$(claims video_media "$KC")" 0
eq "L12 cli no row" "$(lrow "$KC")" ""
eq "L12 cli 0 downloads" "$(grep -c "^download " "$H/logs/video-context.log" 2>/dev/null || true)" "$ndl"
pb=$(cli --json-in "$(iss "$KC")" --replay-only --prompt-block triage); rc=$?
eq "L12 block rc" "$rc" 0
eq "L12 block first line" "$(head -1 <<<"$pb")" "## Video context"
has "L12 block unread" "$pb" "not read yet"
hasnt "L12 no ASK for unread" "$pb" "ASK:"
KU=$(newkey)
JOBS_BOX=box-other job_ledger_put video_media "$KU" unavailable "attempts=1;reason=This video is private;by=none;stored=0"
pb=$(cli --json-in "$(iss "$KU")" --replay-only --prompt-block triage)
has "L12 block unavailable" "$pb" "status unavailable: This video is private."
eq "L12 one ASK line" "$(grep -c '^ASK: ' <<<"$pb")" 1
has "L12 ASK command" "$pb" "ASK: $H/bin/ticket-video-context.sh proj TK-C --ask-claim $KU"
hasnt "L12 the block is not JSON" "$pb" '"videos":'
eq "L12 ask not claimed by the read" "$(vl_ask_state "$KU")" open
out=$(cli --ask-claim "$KU"); rc=$?
eq "L11 cli first" "$out $rc" "CLAIMED 0"
out=$(cli --ask-claim "$KU"); rc=$?
eq "L11 cli second" "$out $rc" "ALREADY 3"
pb=$(cli --json-in "$(iss "$KU")" --replay-only --prompt-block triage)
hasnt "L12 no ASK after the claim" "$pb" "ASK:"
has "L12 still unavailable after the claim" "$pb" "status unavailable"
: > "$STUB_STORE/down"
out=$(cli --ask-claim "$(newkey)"); rc=$?
eq "L11 cli down" "$out $rc" "DOWN 1"
rm -f "$STUB_STORE/down"
cli --ask-claim "https://www.loom.com/share/x" >/dev/null; eq "L11 cli bad key rc" "$?" 2
cli --json-in "$(iss "$KU")" --prompt-block execute >/dev/null; eq "L12 bad lane rc" "$?" 2
printf '{"title":"t","body":"no video here","comments":[]}\n' > "$T/iss-none.json"
pb=$(cli --json-in "$T/iss-none.json" --replay-only --prompt-block triage); rc=$?
eq "L12 no video, no block" "$(printf '%s' "$pb" | wc -c) $rc" "0 0"

# ═══ End to end through bin/ticket-video-context.sh (T4) ═══════════════════
if ! command -v ffmpeg >/dev/null 2>&1; then
  echo "video-ledger: SKIP the end-to-end cases E2-E12: ffmpeg is not installed on this box"
else
mkdir -p "$T/stub"
printf '#!/bin/bash\necho "curl $*" >> "%s/curl-calls.log"\nexit 7\n' "$T" > "$T/stub/curl"; chmod +x "$T/stub/curl"
ffmpeg -hide_banner -loglevel error -f lavfi -i "color=c=red:s=160x120:d=6:r=10" -f lavfi -i "color=c=blue:s=160x120:d=6:r=10" \
  -f lavfi -i "sine=f=440:d=12" -filter_complex "[0][1]concat=n=2:v=1:a=0[v]" \
  -map "[v]" -map 2 -c:v mpeg4 -c:a aac -shortest -y "$T/sample.mp4" || bad "could not build the mp4"
DG_OK='{"transcribe":{"metadata":{"request_id":"fx"},"results":{"utterances":[{"start":0.5,"transcript":"This screen is the members list.","speaker":0},{"start":4.0,"transcript":"Make the total match.","speaker":1}]}}}'
# fakedir <name> <ytdlp-fetch-json> <deepgram-json> — one seed dir per case.
fakedir() {
  local d="$T/fake-$1"; mkdir -p "$d"; cp "$T/sample.mp4" "$d/sample.mp4"
  printf '{"fetch":%s}\n' "$2" > "$d/ytdlp.json"; printf '%s\n' "$3" > "$d/deepgram.json"
  printf '%s' "$d"
}
# issue <key> — a GitHub issue JSON that links loom:<id>.
issue() { local f="$T/issue-${1#loom:}.json"; jq -nc --arg u "https://www.loom.com/share/${1#loom:}" '{title:"t", body:("watch " + $u), comments:[]}' > "$f"; printf '%s' "$f"; }
# e2e <fake-dir> <key> <build> [env...] — one real CLI run (fleet mode, key set).
e2e() {
  local fd="$1" k="$2" b="$3"; shift 3
  env PATH="$T/stub:$PATH" HARNESS="$H" HARNESS_VENDOR_FAKE_DIR="$fd" VIDEO_POINTS_MODEL=fixture-model \
    DEEPGRAM_API_KEY=dg-fixture-key "$@" bash "$H/bin/ticket-video-context.sh" proj TK-E --json-in "$(issue "$k")" --build "$b" 2>/dev/null
}
vcache() { printf '%s/state/video-cache/%s' "$H" "$(printf '%s' "$1" | sha256sum | cut -c1-64)"; }
reset_logs() { rm -f "$H/agent-calls.log" "$H/transcribe-calls.log" "$H/logs/video-context.log"; }
vcl() { local n=0; [ -f "$H/logs/video-context.log" ] && n=$(grep -c -- "^$1 $2" "$H/logs/video-context.log"); echo "$n"; }
costs() { local n=0; [ -f "$H/logs/cost.csv" ] && n=$(grep -c -- "media=$1 " "$H/logs/cost.csv"); echo "$n"; }
lines_of() { [ -f "$1" ] && grep -c . "$1" || echo 0; }
ctxrec() { local f; f="$STUB_STORE/ctx/$(printf '%s' "$1" | sha256sum | cut -c1-16).json"; [ -s "$f" ] && cat "$f"; }

# ── E2: box A pays, box B replays ───────────────────────────────────────────
K=$(newkey); FD=$(fakedir e2 '{"path":"sample.mp4","title":"Walk-through"}' "$DG_OK"); reset_logs
out=$(e2e "$FD" "$K" "$T/e2a"); C=$(vcache "$K")
eq "E2 A status" "$(jq -r '.videos[0].status' <<<"$out")" ready
eq "E2 A title" "$(jq -r '.videos[0].title' <<<"$out")" "Walk-through"
eq "E2 A capped" "$(jq -r '.videos[0].capped' <<<"$out")" false
has "E2 A ledger ok" "$(lrow "$K")" "ok attempts=1;reason=;by=deepgram;stored=1"
eq "E2 A record complete" "$(ctxrec "$K" | jq -r .complete)" 1
eq "E2 A record transcriber" "$(ctxrec "$K" | jq -r .context.transcriber)" deepgram
[ -s "$C/dg-0.json" ] && ok || bad "E2 A dg-0.json beside the media"
eq "E2 A dg-0.json is the answer" "$(jq -r .metadata.request_id "$C/dg-0.json" 2>/dev/null)" fx
eq "E2 A transcript.txt" "$(head -1 "$C/transcript.txt" 2>/dev/null)" "[0:00] S0: This screen is the members list."
eq "E2 A one cost row" "$(costs "$K")" 1
eq "E2 A claim before the download" "$(grep -n -m1 -e "^ledger $K claimed" -e "^download $K" "$H/logs/video-context.log" | cut -d' ' -f1 | cut -d: -f2)" ledger
linesA=$(jq -c '.videos[0].lines' <<<"$out")
scratch_rm "$H/state/video-cache"; reset_logs
out=$(JOBS_BOX=box-b e2e "$FD" "$K" "$T/e2b")
eq "E2 B status" "$(jq -r '.videos[0].status' <<<"$out")" ready
eq "E2 B 0 downloads" "$(vcl download "$K")" 0
eq "E2 B 0 transcripts" "$(vcl transcript "$K")" 0
eq "E2 B 0 new cost rows" "$(costs "$K")" 1
eq "E2 B 0 model calls" "$(lines_of "$H/agent-calls.log")" 0
eq "E2 B same lines" "$(jq -c '.videos[0].lines' <<<"$out")" "$linesA"
eq "E2 B replayed line" "$(vcl ledger "$K replayed")" 1
eq "E2 B points replayed" "$(jq -r '.videos[0].points[0].id' <<<"$out")" V1-P1
eq "E2 B stills not on this box are null" "$(jq -c '[.videos[0].frames[].file] | unique' <<<"$out")" "[null]"
eq "E2 B title" "$(jq -r '.videos[0].title' <<<"$out")" "Walk-through"

# ── E2p: a partial record finishes on another box ──────────────────────────
K=$(newkey); FD=$(fakedir e2p '{"path":"sample.mp4"}' "$DG_OK"); reset_logs
out=$(e2e "$FD" "$K" "$T/e2pa" STUB_POINTS_FAIL=1)
eq "E2p A status" "$(jq -r '.videos[0].status + " " + .videos[0].statusReason' <<<"$out")" "problem points"
has "E2p A ledger ok" "$(lrow "$K")" "ok attempts=1;"
eq "E2p A record partial" "$(ctxrec "$K" | jq -r .complete)" 0
scratch_rm "$H/state/video-cache"; reset_logs
out=$(JOBS_BOX=box-b e2e "$FD" "$K" "$T/e2pb")
eq "E2p B status" "$(jq -r '.videos[0].status' <<<"$out")" ready
eq "E2p B 1 download (stills)" "$(vcl download "$K")" 1
eq "E2p B 0 transcripts" "$(vcl transcript "$K")" 0
eq "E2p B 0 new cost rows" "$(costs "$K")" 1
eq "E2p B record complete" "$(ctxrec "$K" | jq -r .complete)" 1
has "E2p B ledger still ok" "$(lrow "$K")" "ok attempts=1;"

# ── E3: Deepgram silence is empty, billed and terminal ──────────────────────
K=$(newkey); FD=$(fakedir e3 '{"path":"sample.mp4"}' '{"transcribe":{"metadata":{"duration":12.0},"results":{"utterances":[]}}}'); reset_logs
out=$(e2e "$FD" "$K" "$T/e3a")
has "E3 ledger empty" "$(lrow "$K")" "empty attempts=1;"
eq "E3 one priced row" "$(grep -- "media=$K " "$H/logs/cost.csv" | awk -F, '{print $13" "$18}')" "0.001260 vendor"
scratch_rm "$H/state/video-cache"; reset_logs
out=$(e2e "$FD" "$K" "$T/e3b")
eq "E3 next box 0 downloads" "$(vcl download "$K")" 0
eq "E3 next box 0 cost rows" "$(costs "$K")" 1

# ── E4: three failed downloads, then terminal ───────────────────────────────
K=$(newkey); FD=$(fakedir e4 '{"path":"missing.mp4"}' "$DG_OK"); reset_logs
for i in 1 2 3; do e2e "$FD" "$K" "$T/e4-$i" >/dev/null; done
has "E4 failed after 3" "$(lrow "$K")" "failed attempts=3;reason=download: rc 1;"
eq "E4 3 downloads" "$(vcl download "$K")" 3
out=$(e2e "$FD" "$K" "$T/e4-4")
eq "E4 run 4 no download" "$(vcl download "$K")" 3
eq "E4 run 4 problem" "$(jq -r '.videos[0].status + " " + .videos[0].statusReason' <<<"$out")" "problem download: rc 1"
[ "$(jq -r .videoCheck <<<"$out")" = problem ] && ok || bad "E4 videoCheck"

# ── E5: unavailable ─────────────────────────────────────────────────────────
KE5=$(newkey); FD=$(fakedir e5 '{"unavailable":"This video is private"}' "$DG_OK"); reset_logs
out=$(e2e "$FD" "$KE5" "$T/e5a")
eq "E5 status" "$(jq -r '.videos[0].status' <<<"$out")" unavailable
has "E5 reason" "$(jq -r '.videos[0].statusReason' <<<"$out")" "unavailable: This video is private"
has "E5 ledger" "$(lrow "$KE5")" "unavailable attempts=1;reason=This video is private;"
eq "E5 videoCheck" "$(jq -r .videoCheck <<<"$out")" problem
has "E5 note" "$(jq -r .note <<<"$out")" "unavailable"
if [ -s "$H/logs/ALERTS.log" ] && grep -q -- "${KE5#loom:}" "$H/logs/ALERTS.log"; then bad "E5 an ALERTS line"; else ok; fi
eq "E5 no problem line" "$(vcl problem "$KE5")" 0
out=$(e2e "$FD" "$KE5" "$T/e5b")
eq "E5 run 2 one download in all" "$(vcl download "$KE5")" 1
eq "E5 run 2 status" "$(jq -r '.videos[0].status' <<<"$out")" unavailable

# ── E6: busy on another box ─────────────────────────────────────────────────
K=$(newkey); FD=$(fakedir e6 '{"path":"sample.mp4"}' "$DG_OK"); reset_logs
STUB_NOW=$(( $(date +%s) - 10 )) JOBS_BOX=box-other job_ledger_put video_media "$K" working "attempts=1;reason=;by=none;stored=0"
out=$(e2e "$FD" "$K" "$T/e6")
eq "E6 0 downloads" "$(vcl download "$K")" 0
eq "E6 0 cost rows" "$(costs "$K")" 0
eq "E6 status" "$(jq -r '.videos[0].status + " " + .videos[0].statusReason' <<<"$out")" "problem in-progress-elsewhere"

# ── E7: ledger down ─────────────────────────────────────────────────────────
K=$(newkey); FD=$(fakedir e7 '{"path":"sample.mp4"}' "$DG_OK"); reset_logs; : > "$STUB_STORE/down"
out=$(e2e "$FD" "$K" "$T/e7")
rm -f "$STUB_STORE/down"
eq "E7 no dg-*.json" "$(find "$(vcache "$K")" -name 'dg-*.json' | wc -l)" 0
eq "E7 no Deepgram row" "$(costs "$K")" 0
eq "E7 local ran" "$(lines_of "$H/transcribe-calls.log")" 1
eq "E7 one ledger alert" "$(vcl problem "$K ledger")" 1
eq "E7 status" "$(jq -r '.videos[0].status' <<<"$out")" ready
eq "E7 transcriber" "$(jq -r .transcriber "$(vcache "$K")/context.json")" local

# ── E8: mode none ───────────────────────────────────────────────────────────
K=$(newkey); FD=$(fakedir e8 '{"path":"sample.mp4"}' "$DG_OK"); reset_logs
out=$(e2e "$FD" "$K" "$T/e8" JOBS_URL=)
eq "E8 status" "$(jq -r '.videos[0].status' <<<"$out")" ready
eq "E8 Deepgram row" "$(costs "$K")" 1
eq "E8 no ledger call" "$(grep -c -- " $K" "$STUB_STORE/calls.log")" 0
[ -s "$(vcache "$K")/transcript.txt" ] && ok || bad "E8 transcript.txt"

# ── E9: the Deepgram cap ────────────────────────────────────────────────────
K=$(newkey); FD=$(fakedir e9 '{"path":"sample.mp4"}' "$DG_OK"); reset_logs
out=$(e2e "$FD" "$K" "$T/e9" VIDEO_STEP_S=7 VIDEO_DEEPGRAM_CAP_S=7)
C=$(vcache "$K")
eq "E9 one Deepgram row" "$(costs "$K")" 1
eq "E9 local ran once" "$(lines_of "$H/transcribe-calls.log")" 1
eq "E9 capped" "$(jq -r .capped "$C/context.json")" true
eq "E9 transcribedSec" "$(jq -r '.transcribedSec | floor' "$C/context.json")" 12
eq "E9 transcriber" "$(jq -r .transcriber "$C/context.json")" mixed
eq "E9 object capped" "$(jq -r '.videos[0].capped' <<<"$out")" true
has "E9 ledger by" "$(lrow "$K")" "by=mixed;"
[ -s "$C/dg-0.json" ] && [ ! -e "$C/dg-1.json" ] && ok || bad "E9 dg-0 only"
K=$(newkey); reset_logs
out=$(e2e "$FD" "$K" "$T/e9b" VIDEO_STEP_S=7 VIDEO_DEEPGRAM_CAP_S=7 STUB_LOCAL_FAIL=1)
C=$(vcache "$K")
eq "E9b status" "$(jq -r '.videos[0].status' <<<"$out")" ready
eq "E9b transcribedSec" "$(jq -r .transcribedSec "$C/context.json")" 7
eq "E9b capped" "$(jq -r .capped "$C/context.json")" true
eq "E9b transcriber" "$(jq -r .transcriber "$C/context.json")" deepgram

# ── E10: the cost row from metadata.duration; a Deepgram 500 ────────────────
K=$(newkey); FD=$(fakedir e10 '{"path":"sample.mp4"}' '{"transcribe":{"metadata":{"duration":30},"results":{"utterances":[{"start":1,"transcript":"x"}]}}}'); reset_logs
e2e "$FD" "$K" "$T/e10" VIDEO_DEEPGRAM_USD_PER_MIN=0.006 >/dev/null
r=$(grep -- "media=$K " "$H/logs/cost.csv")
eq "E10 26 fields" "$(awk -F, '{print NF}' <<<"$r")" 26
eq "E10 row" "$(awk -F, '{print $4" "$5" "$6" "$13" "$18}' <<<"$r")" "video-transcript deepgram nova-3 0.003000 vendor"
has "E10 note" "$(awk -F, '{print $24}' <<<"$r")" "media=$K step=0 billed_s=30"
K=$(newkey); FD=$(fakedir e10b '{"path":"sample.mp4"}' '{"transcribe":{"http":500}}'); reset_logs
out=$(e2e "$FD" "$K" "$T/e10b")
r=$(grep -- "media=$K " "$H/logs/cost.csv")
eq "E10 500 row" "$(awk -F, '{print $13" "$18}' <<<"$r")" "0 unbilled"
eq "E10 500 local ran" "$(lines_of "$H/transcribe-calls.log")" 1
eq "E10 500 status" "$(jq -r '.videos[0].status' <<<"$out")" ready
has "E10 500 ledger by local" "$(lrow "$K")" "by=local;"

# ── E13: a failed store PUT on box A, repaired on its next run ──────────────
K=$(newkey); FD=$(fakedir e13 '{"path":"sample.mp4"}' "$DG_OK"); reset_logs
: > "$STUB_STORE/put-down"
out=$(e2e "$FD" "$K" "$T/e13a")
rm -f "$STUB_STORE/put-down"
eq "E13 A status" "$(jq -r '.videos[0].status' <<<"$out")" ready
has "E13 A ledger retry store" "$(lrow "$K")" "retry attempts=1;reason=store;by=deepgram;stored=0"
eq "E13 A one store alert" "$(vcl problem "$K store")" 1
eq "E13 A one cost row" "$(costs "$K")" 1
eq "E13 A no record" "$(ctxrec "$K" | wc -c)" 0
reset_logs
out=$(e2e "$FD" "$K" "$T/e13a2")
eq "E13 A2 status" "$(jq -r '.videos[0].status' <<<"$out")" ready
has "E13 A2 ledger ok" "$(lrow "$K")" "ok attempts=2;reason=;by=deepgram;stored=1"
eq "E13 A2 record complete" "$(ctxrec "$K" | jq -r .complete)" 1
eq "E13 A2 0 downloads" "$(vcl download "$K")" 0
eq "E13 A2 0 transcripts" "$(vcl transcript "$K")" 0
eq "E13 A2 0 new cost rows" "$(costs "$K")" 1
scratch_rm "$H/state/video-cache"; reset_logs
out=$(JOBS_BOX=box-b e2e "$FD" "$K" "$T/e13b")
eq "E13 B status" "$(jq -r '.videos[0].status' <<<"$out")" ready
eq "E13 B replayed" "$(vcl ledger "$K replayed")" 1
eq "E13 B 0 new cost rows" "$(costs "$K")" 1

# ── E12: replay-only never claims or downloads ──────────────────────────────
K=$(newkey); FD=$(fakedir e12 '{"path":"sample.mp4"}' "$DG_OK"); reset_logs
out=$(e2e "$FD" "$K" "$T/e12" VC_REPLAY_ONLY=1)
eq "E12 unread" "$(jq -r '.videos[0].status' <<<"$out")" unread
eq "E12 no claim" "$(claims video_media "$K")" 0
eq "E12 0 downloads" "$(vcl download "$K")" 0
has "E12 note" "$(jq -r .note <<<"$out")" "not read yet"
out=$(e2e "$FD" "$KE5" "$T/e12b" VC_REPLAY_ONLY=1)
eq "E12 terminal reads unavailable" "$(jq -r '.videos[0].status' <<<"$out")" unavailable
K=$(newkey); reset_logs
out=$(e2e "$FD" "$K" "$T/e12c" VC_REPLAY_ONLY=1 JOBS_URL=)
eq "E12 mode none unread" "$(jq -r '.videos[0].status' <<<"$out")" unread
eq "E12 mode none 0 downloads" "$(vcl download "$K")" 0
eq "E12 0 curl" "$(lines_of "$T/curl-calls.log")" 0
fi

echo "video-ledger.bh-8844: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
