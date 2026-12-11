#!/bin/bash
# tests/lane-alert-critical-batch.bh-9448-test.sh — the critical batch while
# the monitor is off (BH-9448). bin/lane-alert.sh --critical spools the DM in
# state/critical-spool/ (bin/lib/critical-batch.sh) and bin/alert-critical-flush.sh
# (the alert-critical-flush cron lane) sends it once the oldest line is
# alert.critical_batch_s old: one line as today's text, two or more as ONE
# "N items need you" digest. Immediate classes (alert.critical_immediate) skip
# the spool. A killed tick's inflight line is sent exactly once.
#
# Both production entry points run as processes: bin/lane-alert.sh and
# bin/alert-critical-flush.sh. curl and gh are PATH stubs that record each call
# as one JSON line; nothing reaches Telegram or GitHub. CB_NOW pins the clock.
# A settings row is a stub bin/jobs-client.sh in the scratch harness whose
# setting_get reads $T/rows.json (B9 only).
# Run from anywhere: tests/lane-alert-critical-batch.bh-9448-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$(dirname "$0")/lib/rendered.sh" || exit 1
export LANE_REGISTRY; LANE_REGISTRY=$(rendered_registry)
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
[ -f "$DIR/bin/lib/critical-batch.sh" ] && [ -f "$DIR/bin/alert-critical-flush.sh" ] || { echo "FAIL: bin/lib/critical-batch.sh or bin/alert-critical-flush.sh missing"; exit 1; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
mkdir -p "$T/bin" "$T/logs" "$T/flags" "$T/env" "$T/orc/flags" "$T/fakebin" "$T/state"
printf '#!/bin/bash\nprintf "%%s\\n" "$1" >> "$BEAT_SINK"\n' > "$T/bin/beat.sh"; chmod +x "$T/bin/beat.sh"
cat > "$T/fakebin/curl" <<'SH'
#!/bin/bash
cfg=""
for a in "$@"; do [ "$a" = "-K" ] && { cfg=$(cat); break; }; done
printf '%s\0' "$@" | jq -Rsc --arg cfg "$cfg" '{argv:(split("\u0000") | .[:-1]),cfg:$cfg}' >> "$CURL_SINK"
exit "${CURL_RC:-0}"
SH
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$GH_SINK"\nexit 1\n' > "$T/fakebin/gh"
chmod +x "$T/fakebin/curl" "$T/fakebin/gh"
echo 'TELEGRAM_BOT_TOKEN=tok-fixture-123' > "$T/env/global.env"
touch "$T/orc/flags/monitor-off"
SPOOL="$T/state/critical-spool"
NOWV=1000
fresh() { scratch_rm "$SPOOL"; scratch_rm "$T/state/alerts"; scratch_rm "$T/bin/jobs-client.sh"; : > "$T/curl.txt"; : > "$T/logs/ALERTS.log"; : > "$T/beats.txt"; }
run() { # run <script path> [args...] — one production entry point, sandboxed
  # Callers pass a literal path, so the impact map pins the two entry points
  # and not the whole directory (BH-8099 Z5).
  local s="$1"; shift
  ( export PATH="$T/fakebin:$PATH" HARNESS="$T" ORCHESTRATOR="$T/orc" BEAT_SINK="$T/beats.txt" \
      CURL_SINK="$T/curl.txt" GH_SINK="$T/gh.txt" CB_NOW="$NOWV"
    "$s" "$@" ) >/dev/null 2>&1
}
la() { run "$DIR/bin/lane-alert.sh" "$@"; }
fl() { run "$DIR/bin/alert-critical-flush.sh"; }
sends() { local n; n=$(grep -c . "$T/curl.txt" 2>/dev/null); printf '%s' "${n:-0}"; }
# text <n> — the text= field of the n-th send (1-based)
text() { sed -n "${1}p" "$T/curl.txt" | jq -r '.argv[] | select(startswith("text=")) | sub("^text=";"")'; }
npend() { local n; n=$(find "$SPOOL/pending" -name '*.json' 2>/dev/null | grep -c .); printf '%s' "${n:-0}"; }
: > "$T/gh.txt"

# B1 three lines in one window: 0 sends until the window, then ONE digest
fresh; NOWV=1000
la --critical --id b1-a tackler "card A needs a call https://github.com/example-org/x/pull/101"
NOWV=1010; la --critical --id b1-b tackler "card B needs a call https://github.com/example-org/x/pull/102"
NOWV=1020; la --critical --id b1-c merge-conductor "card C https://github.com/example-org/x/pull/103"$'\n'"RECOMMEND: merge it"
[ "$(sends)" = 0 ] && ok || bad "B1 no DM may go out inside the window (got $(sends))"
[ "$(npend)" = 3 ] && ok || bad "B1 three lines must be spooled (got $(npend))"
NOWV=1301; fl
[ "$(sends)" = 1 ] && ok || bad "B1 three lines in one window must be ONE send (got $(sends))"
B1T=$(text 1)
[ "$(head -n 1 <<<"$B1T")" = "3 items need you" ] && ok || bad "B1 the first line must be '3 items need you': $B1T"
for n in 101 102 103; do grep -qF "https://github.com/example-org/x/pull/$n" <<<"$B1T" && ok || bad "B1 the digest must hold the link to pull/$n: $B1T"; done
grep -qxF "[tackler] card A needs a call https://github.com/example-org/x/pull/101" <<<"$B1T" && ok || bad "B1 item line 1 is [lane] and the first text line: $B1T"
grep -qF "RECOMMEND: merge it" <<<"$B1T" && ok || bad "B1 the answer line must ride in the digest: $B1T"
[ "$(npend)" = 0 ] && [ -z "$(ls -A "$SPOOL/inflight" 2>/dev/null)" ] && ok || bad "B1 the spool must be empty after the flush"
[ "$(find "$SPOOL/sent" -type f | grep -c .)" = 3 ] && ok || bad "B1 each sent line leaves one sent/ marker"

# B2 one line: one send, text byte-identical to today's inline DM
fresh; NOWV=2000
la --critical --id b2-a pr254-gate "CI FAILED, project-5 stays unswept"
NOWV=2301; fl
[ "$(sends)" = 1 ] && ok || bad "B2 one line must be one send (got $(sends))"
[ "$(text 1)" = "CRITICAL [orchestrator/pr254-gate] CI FAILED, project-5 stays unswept"$'\n'"(monitor is off; DM sent directly by lane-alert.sh --critical)" ] \
  && ok || bad "B2 a lone line must keep today's text: $(text 1)"
grep -q 'chat_id=100000000' "$T/curl.txt" && ok || bad "B2 the DM goes to the registry chat"
# B2 the window is a real wait: at 299 s nothing is sent
fresh; NOWV=2000; la --critical --id b2-b l "x"; NOWV=2299; fl
[ "$(sends)" = 0 ] && ok || bad "B2 a line younger than the window must not be sent"

# B3 right after one --critical call: 0 sends, the ALERTS.log line is there
fresh; NOWV=3000
la --critical --id b3-a pr254-gate "CI FAILED"
[ "$(sends)" = 0 ] && ok || bad "B3 a batched critical must not DM inline (got $(sends))"
grep -qF "[orchestrator/pr254-gate] CI FAILED" "$T/logs/ALERTS.log" && ok || bad "B3 the ALERTS.log line must be written at once"
[ "$(npend)" = 1 ] && ok || bad "B3 the line must be in pending/"
# the next --critical call past the window flushes inline (the dead-man in lane-alert.sh)
NOWV=3400; la --critical --id b3-b other "second"
[ "$(sends)" = 1 ] && head -n 1 <<<"$(text 1)" | grep -qx "2 items need you" && ok || bad "B3 a due spool flushes on the next --critical call: $(text 1)"

# B4 an immediate class: sent inside the lane-alert.sh call, never spooled
fresh; NOWV=4000
la --critical main-red "main is red on example-org/x"
[ "$(sends)" = 1 ] && ok || bad "B4 main-red must be sent at once (got $(sends))"
[ "$(npend)" = 0 ] && ok || bad "B4 main-red must not be spooled"
[ "$(text 1)" = "CRITICAL [orchestrator/main-red] main is red on example-org/x"$'\n'"(monitor is off; DM sent directly by lane-alert.sh --critical)" ] \
  && ok || bad "B4 the immediate text is today's: $(text 1)"

# B5 hub-lease is immediate; the near miss main-redirect batches
fresh; NOWV=5000
la --critical --id hub-lease-fenced hub-lease "hub lease fenced"
[ "$(sends)" = 1 ] && [ "$(npend)" = 0 ] && ok || bad "B5 hub-lease/* must be sent at once"
la --critical main-redirect "redirect check"
[ "$(sends)" = 1 ] && [ "$(npend)" = 1 ] && ok || bad "B5 main-redirect is not main-red/* and must batch (sends $(sends), pending $(npend))"
la --critical --id hubsyncstall:hub pipeline-health "hub sync stalled"
la --critical --id cost-spend-cap cost-brake "spend over cap"
[ "$(sends)" = 3 ] && [ "$(npend)" = 1 ] && ok || bad "B5 hubsyncstall and *spend* must be immediate (sends $(sends))"

# B6 the cron lane: an empty spool sends nothing; a line 2 windows old is sent once
fresh; NOWV=6000; fl
[ "$(sends)" = 0 ] && ok || bad "B6 an empty spool (first tick after deploy) sends nothing"
la --critical --id b6-a l "old line"
NOWV=6601; fl
[ "$(sends)" = 1 ] && ok || bad "B6 a pending line 601 s old must be sent by bin/alert-critical-flush.sh (got $(sends))"
fl
[ "$(sends)" = 1 ] && ok || bad "B6 a second run must send nothing"

# B7 killed between move and send: the inflight line is sent once on the next run
fresh; NOWV=7000
la --critical --id b7-a l "killed mid-flush"
mkdir -p "$SPOOL/inflight"; mv "$SPOOL/pending/"*.json "$SPOOL/inflight/"
NOWV=7010; fl
[ "$(sends)" = 1 ] && grep -qF "killed mid-flush" <<<"$(text 1)" && ok || bad "B7 an inflight line with no sent marker must be sent on the next run (got $(sends))"
fl
[ "$(sends)" = 1 ] && ok || bad "B7 a third run must send 0"

# B8 killed after the send, before the cleanup: never sent twice
fresh; NOWV=8000
la --critical --id b8-a l "already sent"
mkdir -p "$SPOOL/inflight" "$SPOOL/sent"
F=$(ls "$SPOOL/pending/"*.json); AT=$(jq -r .at "$F")
mv "$F" "$SPOOL/inflight/"; touch "$SPOOL/sent/b8-a@$AT"
NOWV=8400; fl
[ "$(sends)" = 0 ] && ok || bad "B8 an inflight line WITH a sent marker must not be re-sent (got $(sends))"
[ -z "$(ls -A "$SPOOL/inflight")" ] && ok || bad "B8 the inflight copy must be removed"

# B9 the full texts are over alert.telegram_max_chars (row = 500) but the
# digest fits: ONE message, the digest alone (the ticket: "Two or more become
# ONE message"; follow-ups only when the digest itself is over the limit)
fresh; NOWV=9000
printf '{"alert.telegram_max_chars":"500"}' > "$T/rows.json"
cat > "$T/bin/jobs-client.sh" <<'SH'
# fixture jobs client: setting_get answers from $HARNESS/rows.json, nothing else
_jobs_req() { return 1; }
setting_get() { local v; v=$(jq -r --arg k "$1" '.[$k] // empty' "$HARNESS/rows.json" 2>/dev/null); [ -n "$v" ] || return 2; printf '%s' "$v"; }
SH
FILL=$(printf 'filler text %.0s' $(seq 1 25))
for n in 1 2 3; do la --critical --id "b9-$n" tackler "card $n https://github.com/example-org/x/pull/90$n"$'\n'"$FILL"; done
NOWV=9301; fl
[ "$(sends)" = 1 ] && ok || bad "B9 the digest fits the limit: exactly one message (got $(sends))"
B9T=$(text 1)
[ "$(head -n 1 <<<"$B9T")" = "3 items need you" ] && ok || bad "B9 the one send is the digest: $B9T"
for n in 1 2 3; do grep -qF "pull/90$n" <<<"$B9T" && ok || bad "B9 the digest holds the link to pull/90$n"; done
[ "${#B9T}" -le 500 ] && ok || bad "B9 the digest must fit the row's limit (${#B9T} chars)"
grep -qF "filler" <<<"$B9T" && bad "B9 the over-limit full texts stay out of the digest" || ok

# B9b the digest ITSELF is over the limit (row = 120): the digest
# goes first (chunked), then each full text follows as its own message
fresh; NOWV=9500
printf '{"alert.telegram_max_chars":"120"}' > "$T/rows.json"
cat > "$T/bin/jobs-client.sh" <<'SH'
# fixture jobs client: setting_get answers from $HARNESS/rows.json, nothing else
_jobs_req() { return 1; }
setting_get() { local v; v=$(jq -r --arg k "$1" '.[$k] // empty' "$HARNESS/rows.json" 2>/dev/null); [ -n "$v" ] || return 2; printf '%s' "$v"; }
SH
for n in 1 2 3; do la --critical --id "b9b-$n" tackler "card $n https://github.com/example-org/x/pull/91$n"; done
NOWV=9801; fl
N9=$(sends)
[ "$N9" -ge 5 ] && ok || bad "B9b a digest over 120 chars is chunked and followed by 3 full texts (got $N9 sends)"
[ "$(head -n 1 <<<"$(text 1)")" = "3 items need you" ] && ok || bad "B9b the first send is the digest: $(text 1)"
for n in 1 2 3; do
  TI=$(text $(( N9 - 3 + n )))
  [ "$TI" = "CRITICAL [orchestrator/tackler] card $n https://github.com/example-org/x/pull/91$n" ] && ok || bad "B9b follow-up $n must be the full text of card $n: $TI"
done

# B10 nothing but api.telegram.org was called, and the token is never in argv or a log
HOSTS=$(cat "$T"/curl.txt 2>/dev/null)
fresh; NOWV=10000; la --critical --id b10-a l "x"; NOWV=10301; fl
HOSTS="$HOSTS"$'\n'"$(cat "$T/curl.txt")"
BAD=$(jq -r '(.argv[] | select(test("^https?://"))), (.cfg | capture("url = \"(?<u>[^\"]+)\"").u // empty)' <<<"$(grep . <<<"$HOSTS")" | grep -v '^https://api\.telegram\.org/' || true)
[ -z "$BAD" ] && ok || bad "B10 a curl call to a host other than api.telegram.org: $BAD"
grep -qF 'url = "https://api.telegram.org/bottok-fixture-123/sendMessage"' <<<"$(jq -r .cfg "$T/curl.txt")" && ok || bad "B10 the token rides curl's stdin config"
grep -q tok-fixture <<<"$(jq -r '.argv[]' "$T/curl.txt")" && bad "B10 the token is on curl's argv" || ok
grep -rq tok-fixture "$T/logs" "$T/beats.txt" "$SPOOL" && bad "B10 the token leaked into a log or the spool" || ok
[ ! -s "$T/gh.txt" ] && ok || bad "B10 the gh stub was called: $(cat "$T/gh.txt")"

# B11 a failed curl: one ALERTS line, the marker is written, no retry storm
fresh; NOWV=11000; la --critical --id b11-a l "y"
NOWV=11301; ( export CURL_RC=7; fl )
grep -qF -- "--critical DM FAILED (curl)" "$T/logs/ALERTS.log" && ok || bad "B11 a failed send must write the FAILED ALERTS line"
NOWV=11400; fl
[ "$(sends)" = 1 ] && ok || bad "B11 a failed send is not retried every minute (got $(sends))"

# B12 the seeded alert.critical_immediate row parses, and through the row
# (stub jobs client) main-red/x is immediate while merge-conductor/x batches
fresh; NOWV=12000
SEED="$DIR/worker/jobs/schema.d/202612101720-bh-9448-critical-page-settings.sql"
SEEDV=$(sed -n "s/^.*('alert\.critical_immediate','\([^']*\)'.*$/\1/p" "$SEED" 2>/dev/null)
[ -n "$SEEDV" ] && jq -e 'type == "array" and length > 0' <<<"$SEEDV" >/dev/null 2>&1 && ok || bad "B12 the seed row alert.critical_immediate must be a JSON array (got: $SEEDV)"
jq -nc --arg v "$SEEDV" '{"alert.critical_immediate":$v}' > "$T/rows.json"
cat > "$T/bin/jobs-client.sh" <<'SH'
# fixture jobs client: setting_get answers from $HARNESS/rows.json, nothing else
_jobs_req() { return 1; }
setting_get() { local v; v=$(jq -r --arg k "$1" '.[$k] // empty' "$HARNESS/rows.json" 2>/dev/null); [ -n "$v" ] || return 2; printf '%s' "$v"; }
SH
la --critical --id x main-red "main is red (seed row)"
[ -n "$SEEDV" ] && [ "$(sends)" = 1 ] && [ "$(npend)" = 0 ] && ok || bad "B12 with the seed row main-red/x must be sent at once (sends $(sends), pending $(npend))"
la --critical --id y merge-conductor "a conductor page (seed row)"
[ "$(sends)" = 1 ] && [ "$(npend)" = 1 ] && ok || bad "B12 with the seed row merge-conductor/y must batch (sends $(sends), pending $(npend))"

# B13 alert.critical_batch_s = 0 (env) is today's inline send
fresh; NOWV=13000
( export ALERT_CRITICAL_BATCH_S=0; la --critical --id b13-a l "inline" )
[ "$(sends)" = 1 ] && [ "$(npend)" = 0 ] && ok || bad "B13 a window of 0 sends inline (sends $(sends), pending $(npend))"

# B14 monitor ON: no DM and no spool (the monitor relays), as today
fresh; rm -f "$T/orc/flags/monitor-off"; NOWV=14000
la --critical --id b14-a l "monitor on"
[ "$(sends)" = 0 ] && [ "$(npend)" = 0 ] && ok || bad "B14 with the monitor on nothing is spooled or sent"
touch "$T/orc/flags/monitor-off"

echo "lane-alert-critical-batch: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
