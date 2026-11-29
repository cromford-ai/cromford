#!/bin/bash
# tests/alert-flush.bh-10659-test.sh — the file pass of bin/alert-flush.sh keeps
# an overdue alert in state/alert-quarantine.jsonl until the console answers 2xx.
#
# Before BH-10659 the pass rewrote the queue to the not-overdue lines FIRST and
# then posted each overdue entry with a curl whose status nobody read: a console
# that answered 500, or was down, lost the alert with no record. Now:
#   * an entry leaves the queue only after curl rc 0 AND an HTTP 2xx;
#   * a failed post stores flush_attempts, flush_last and flush_key in the queued
#     payload, and the next attempt waits 60 s, then 300 s, then 900 s (knobs);
#   * the 5th failure moves the entry to state/alert-flush-dead/entries.jsonl and
#     writes ONE ALERTS line (bin/alert-line.sh) per run of the condition;
#   * every post carries the same flush_key (sha256 of the original line);
#   * the queue is rewritten once, temp file + rename, under $Q.lock;
#   * a second run at the same time does no file pass (flock -n run lock);
#   * the BH-2366 DB_OK rules (dbrow, resolved) and the re-mark block are kept.
#
# No network: a fake curl first on PATH logs each call and answers the status
# the case sets. A fake `date -u +%s` pins NOW so the backoff edges are exact.
# Every case builds its own tree under $T with unique markers.
#
# Run from anywhere: tests/alert-flush.bh-10659-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
NOW=$(date -u +%s)
OLD=$((NOW - 3000))      # overdue: older than the 45-minute cutoff
YOUNG=$((NOW - 60))      # not overdue
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

# SAFETY GATE (same as tests/alert-flush-ttl-test.sh): never drive a script that
# would flock and rewrite the live /root/harness quarantine.
if ! grep -q 'H="${HARNESS:-/root/harness}"' "$DIR/bin/alert-flush.sh"; then
  echo "FAIL: bin/alert-flush.sh is not HARNESS-relative — refusing to drive it"
  echo "alert-flush.bh-10659: 0 passed, 1 failed"
  exit 1
fi

REAL_DATE=$(command -v date)
mkdir -p "$T/fakebin"
export PATH="$T/fakebin:$PATH"

# Fake curl. Console beat: prints FAKE_CODE (token "none" = print nothing) and
# exits FAKE_RC; a FAKE_ROUTES file ("<marker> <code> <rc>" per line) overrides
# both for a body that contains <marker>. FAKE_SLEEP delays the beat answer;
# DRAIN_Q empties that file during the post (the hub drained the queue).
cat > "$T/fakebin/curl" <<'EOF'
#!/bin/bash
URL="${!#}"; BODY=""; METHOD=GET
while [ $# -gt 0 ]; do
  case "$1" in
    -X) METHOD="$2"; shift 2 ;;
    --data-binary|-d) BODY="$2"; shift 2 ;;
    -H|-o|-w|--max-time) shift 2 ;;
    *) shift ;;
  esac
done
[ -n "${CALLS:-}" ] && printf '%s %s %s\n' "$METHOD" "$URL" "$BODY" >> "$CALLS"
case "$METHOD $URL" in
  "POST "*console.invalid/api/beat)
    [ -n "${FAKE_SLEEP:-}" ] && sleep "$FAKE_SLEEP"
    [ -n "${DRAIN_Q:-}" ] && : > "$DRAIN_Q"
    code="${FAKE_CODE:-200}"; rc="${FAKE_RC:-0}"
    if [ -n "${FAKE_ROUTES:-}" ] && [ -s "$FAKE_ROUTES" ]; then
      while read -r mk c r; do
        case "$BODY" in *"$mk"*) code="$c"; rc="$r"; break ;; esac
      done < "$FAKE_ROUTES"
    fi
    [ "$code" = none ] || printf '%s' "$code"
    exit "$rc" ;;
  "POST "*/api/alerts/flush) printf '{"alerts":[],"as_of":"t"}\n200\n' ;;
  "PATCH "*/api/alerts/state) printf '{"alert":{"id":"r1","state":"new"}}\n200\n' ;;
  *) printf '{"error":"not found"}\n404\n' ;;
esac
EOF
cat > "$T/fakebin/date" <<EOF
#!/bin/bash
if [ -n "\${FAKE_NOW:-}" ] && [ "\$*" = "-u +%s" ]; then echo "\$FAKE_NOW"; exit 0; fi
exec "$REAL_DATE" "\$@"
EOF
chmod +x "$T/fakebin/curl" "$T/fakebin/date"

mk() { # mk <case> -> prints the tree dir
  local d="$T/$1" s
  mkdir -p "$d/bin/lib/jobs" "$d/logs" "$d/state" "$d/flags" "$d/env"
  for s in jobs-client.sh alert_family.py; do ln -sf "$DIR/bin/$s" "$d/bin/$s"; done
  ln -sf "$DIR/bin/lib/alert-state.sh" "$d/bin/lib/alert-state.sh"
  ln -sf "$DIR/bin/lib/env-path.sh" "$d/bin/lib/env-path.sh"
  # scratch-closure-allow: the closure brings bin/lib/lane-gate.sh, whose gate and lane_env_apply would read the fake worker; this suite drives the file pass without the lane gate, like tests/alert-flush-ttl-test.sh, and sets knobs through env
  cp "$DIR"/bin/lib/jobs/*.sh "$d/bin/lib/jobs/"
  # The alert writer, faked: it records its arguments as one ALERTS.log line.
  printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$HARNESS/logs/ALERTS.log"\n' > "$d/bin/alert-line.sh"
  chmod +x "$d/bin/alert-line.sh"
  printf 'CONSOLE_URL=https://console.invalid\nHARNESS_SECRET=secret-fixture-1\nJOBS_URL=https://jobs.invalid\nBOX_NAME=%s\n' \
    "$1" > "$d/env/global.env"
  printf '%s\n' "$1" > "$d/state/box-name"
  : > "$d/calls"
  printf '%s' "$d"
}
run() { # run <dir> [VAR=value ...]
  local d="$1"; shift
  env HARNESS="$d" CALLS="$d/calls" FAKE_NOW="${FAKE_NOW_OVERRIDE:-$NOW}" "$@" \
    "$DIR/bin/alert-flush.sh" >/dev/null 2>&1
}
qe() { # qe <dir> <ts> <marker> [jq-extra]  — one queue line
  local p
  p=$(jq -nc --arg m "$3" '{kind:"fleet_alert",akey:("k-"+$m),project:"p",line:($m+" broke")}' \
      | jq -c "${4:-.}")
  printf '%s\t%s\n' "$2" "$p" >> "$1/state/alert-quarantine.jsonl"
}
Q()      { printf '%s' "$1/state/alert-quarantine.jsonl"; }
countof() { local n; n=$(grep -c -F -- "$1" "$2" 2>/dev/null); printf '%s' "${n:-0}"; }
qhas()   { countof "\"$2 broke\"" "$(Q "$1")"; }           # queue lines for marker
qline()  { grep -F -m1 -- "\"$2 broke\"" "$(Q "$1")" 2>/dev/null; }
qfield() { qline "$1" "$2" | cut -f2- | jq -r "$3" 2>/dev/null; }
callsof() { local n; n=$(grep -F -- "$2 broke" "$1/calls" 2>/dev/null | grep -c '^POST https://console.invalid/api/beat'); printf '%s' "${n:-0}"; }
bodies() { grep -F -- "$2 broke" "$1/calls" | grep '^POST https://console.invalid/api/beat' | sed 's/^[^ ]* [^ ]* //'; }
alerts() { countof . "$1/logs/ALERTS.log"; }
setlast() { # setlast <dir> <marker> <epoch> — rewrite flush_last of that entry
  local q l ts p np; q=$(Q "$1"); l=$(qline "$1" "$2"); ts=$(cut -f1 <<<"$l"); p=$(cut -f2- <<<"$l")
  np=$(jq -c --argjson t "$3" '.flush_last=$t' <<<"$p")
  QL="$l" QN="$ts	$np" awk '{ print ($0 == ENVIRON["QL"] ? ENVIRON["QN"] : $0) }' "$q" > "$q.t" && mv "$q.t" "$q"
}
routes() { local d="$1"; shift; printf '%s\n' "$@" > "$d/routes"; printf '%s' "$d/routes"; }

echo "--- a1: a 500 keeps the entry with flush_attempts=1; a 200 control in the same run is dropped"
D=$(mk a1); qe "$D" "$OLD" a1-tgt; qe "$D" "$OLD" a1-ctl
run "$D" FAKE_CODE=500 FAKE_ROUTES="$(routes "$D" 'a1-ctl 200 0')"
[ "$(qhas "$D" a1-tgt)" = 1 ] && ok || bad "a1: the 500 entry is not in the queue (lines: $(qhas "$D" a1-tgt))"
[ "$(qfield "$D" a1-tgt .flush_attempts)" = 1 ] && ok || bad "a1: flush_attempts='$(qfield "$D" a1-tgt .flush_attempts)', want 1"
[ "$(qfield "$D" a1-tgt .flush_last)" = "$NOW" ] && ok || bad "a1: flush_last='$(qfield "$D" a1-tgt .flush_last)', want $NOW"
[ "$(qline "$D" a1-tgt | cut -f1)" = "$OLD" ] && ok || bad "a1: TS changed to '$(qline "$D" a1-tgt | cut -f1)'"
[ "$(qhas "$D" a1-ctl)" = 0 ] && ok || bad "a1: the 200 control entry is still queued"
[ "$(callsof "$D" a1-tgt)" = 1 ] && [ "$(callsof "$D" a1-ctl)" = 1 ] && ok || bad "a1: calls tgt=$(callsof "$D" a1-tgt) ctl=$(callsof "$D" a1-ctl), want 1 and 1"

echo "--- a2: a timeout (curl rc 28, 000) keeps the entry like a 500"
D=$(mk a2); qe "$D" "$OLD" a2-tgt; qe "$D" "$OLD" a2-ctl
run "$D" FAKE_CODE=000 FAKE_RC=28 FAKE_ROUTES="$(routes "$D" 'a2-ctl 200 0')"
[ "$(qfield "$D" a2-tgt .flush_attempts)" = 1 ] && ok || bad "a2: flush_attempts='$(qfield "$D" a2-tgt .flush_attempts)', want 1"
[ "$(qfield "$D" a2-tgt .flush_last)" = "$NOW" ] && ok || bad "a2: flush_last not set"
[ "$(qhas "$D" a2-ctl)" = 0 ] && ok || bad "a2: the 200 control entry is still queued"

echo "--- a3: the 5th failure dead-letters the entry and writes ONE ALERTS line; a 6th run adds none"
D=$(mk a3); qe "$D" "$OLD" a3-tgt
for i in 1 2 3 4 5; do
  run "$D" FAKE_CODE=500
  [ "$(qhas "$D" a3-tgt)" = 1 ] && setlast "$D" a3-tgt $((NOW - 1000))
done
[ "$(callsof "$D" a3-tgt)" = 5 ] && ok || bad "a3: $(callsof "$D" a3-tgt) posts, want 5"
[ "$(qhas "$D" a3-tgt)" = 0 ] && ok || bad "a3: the entry is still in the queue after 5 failures"
[ "$(countof '"a3-tgt broke"' "$D/state/alert-flush-dead/entries.jsonl")" = 1 ] && ok || bad "a3: the entry is not in the dead-letter file once"
[ "$(cut -f2- "$D/state/alert-flush-dead/entries.jsonl" | jq -r .flush_attempts 2>/dev/null)" = 5 ] && ok || bad "a3: dead-letter line has no flush_attempts=5"
[ "$(alerts "$D")" = 1 ] && ok || bad "a3: $(alerts "$D") ALERTS lines, want 1"
grep -q -- '--id alert-flush-dead-letter' "$D/logs/ALERTS.log" 2>/dev/null && ok || bad "a3: the ALERTS line is not written through alert-line.sh --id alert-flush-dead-letter"
grep -q -- '1 alert(s)' "$D/logs/ALERTS.log" 2>/dev/null && ok || bad "a3: the ALERTS line does not name the count: $(cat "$D/logs/ALERTS.log" 2>/dev/null)"
qe "$D" "$OLD" a3-new
run "$D" FAKE_CODE=200
[ "$(callsof "$D" a3-new)" = 1 ] && ok || bad "a3: the 6th run did not post the new entry"
[ "$(alerts "$D")" = 1 ] && ok || bad "a3: the 6th run added ALERTS lines (now $(alerts "$D"))"

echo "--- a4: a 200 drops the entry; the body carries flush_key = sha256 of the original line"
D=$(mk a4); qe "$D" "$OLD" a4-tgt
ORIG=$(qline "$D" a4-tgt); KEY=$(printf '%s' "$ORIG" | sha256sum | cut -c1-64)
run "$D" FAKE_CODE=200
[ "$(qhas "$D" a4-tgt)" = 0 ] && ok || bad "a4: the 200 entry is still queued"
[ "$(callsof "$D" a4-tgt)" = 1 ] && ok || bad "a4: $(callsof "$D" a4-tgt) posts, want 1"
B=$(bodies "$D" a4-tgt)
[ "$(jq -r .flush_key <<<"$B" 2>/dev/null)" = "$KEY" ] && ok || bad "a4: flush_key='$(jq -r .flush_key <<<"$B" 2>/dev/null)', want $KEY"
[ "$(jq -r 'has("flush_attempts")' <<<"$B" 2>/dev/null)" = false ] && ok || bad "a4: the body carries flush_attempts"
[ "$(jq -r .line <<<"$B" 2>/dev/null)" = "[UNTRIAGED 45m] a4-tgt broke" ] && ok || bad "a4: line='$(jq -r .line <<<"$B" 2>/dev/null)'"
[ "$(jq -r .triaged <<<"$B" 2>/dev/null)" = true ] && ok || bad "a4: triaged is not true"

echo "--- a5: two failed posts of one entry carry the same flush_key"
D=$(mk a5); qe "$D" "$OLD" a5-tgt
KEY=$(printf '%s' "$(qline "$D" a5-tgt)" | sha256sum | cut -c1-64)
run "$D" FAKE_CODE=500; setlast "$D" a5-tgt $((NOW - 1000)); run "$D" FAKE_CODE=500
K=$(bodies "$D" a5-tgt | jq -r .flush_key 2>/dev/null | sort -u)
[ "$(callsof "$D" a5-tgt)" = 2 ] && ok || bad "a5: $(callsof "$D" a5-tgt) posts, want 2"
[ "$K" = "$KEY" ] && ok || bad "a5: keys across posts: '$K', want one key $KEY"
[ "$(qfield "$D" a5-tgt .flush_attempts)" = 2 ] && ok || bad "a5: flush_attempts='$(qfield "$D" a5-tgt .flush_attempts)', want 2"

echo "--- a6: an entry inside its backoff is not posted; a due entry in the same run is"
D=$(mk a6); qe "$D" "$OLD" a6-wait '.flush_attempts=1 | .flush_last='$((NOW - 10))' | .flush_key="kk"'; qe "$D" "$OLD" a6-due
BEFORE=$(qline "$D" a6-wait)
run "$D" FAKE_CODE=200
[ "$(callsof "$D" a6-wait)" = 0 ] && ok || bad "a6: the waiting entry was posted"
[ "$(qline "$D" a6-wait)" = "$BEFORE" ] && ok || bad "a6: the waiting entry changed"
[ "$(callsof "$D" a6-due)" = 1 ] && [ "$(qhas "$D" a6-due)" = 0 ] && ok || bad "a6: the due entry was not posted and dropped"

echo "--- a7: a failed rename leaves the queue byte-identical and no temp file"
D=$(mk a7); qe "$D" "$OLD" a7-tgt; qe "$D" "$YOUNG" a7-young
cp "$(Q "$D")" "$D/before"
mkdir -p "$D/mvbin"
cat > "$D/mvbin/mv" <<'EOF'
#!/bin/bash
case "${!#}" in */alert-quarantine.jsonl) exit 1 ;; esac
exec /bin/mv "$@"
EOF
chmod +x "$D/mvbin/mv"
run "$D" FAKE_CODE=200 PATH="$D/mvbin:$PATH"
[ "$(callsof "$D" a7-tgt)" = 1 ] && ok || bad "a7: the entry was not posted"
cmp -s "$D/before" "$(Q "$D")" && ok || bad "a7: the queue changed although the rename failed"
LEFT=$(find "$D/state" -maxdepth 1 -name 'alert-quarantine.jsonl.*' ! -name '*.lock' | wc -l)
[ "$LEFT" = 0 ] && ok || bad "a7: $LEFT temp file(s) left beside the queue"

echo "--- a8: two runs at the same time post each of 3 entries exactly once"
D=$(mk a8); qe "$D" "$OLD" a8-x; qe "$D" "$OLD" a8-y; qe "$D" "$OLD" a8-z
run "$D" FAKE_CODE=200 FAKE_SLEEP=1 & P1=$!
run "$D" FAKE_CODE=200 FAKE_SLEEP=1 & P2=$!
wait "$P1" "$P2"
N=$(grep -c '^POST https://console.invalid/api/beat' "$D/calls")
[ "$N" = 3 ] && ok || bad "a8: $N beat calls, want 3"
[ "$(countof . "$(Q "$D")")" = 0 ] && ok || bad "a8: the queue is not empty"

echo "--- a9: DB_OK=1: an overdue resolved entry is dropped unsent, young kept, plain posted"
D=$(mk a9); touch "$D/flags/alerts-db"
qe "$D" "$OLD" a9-res '.resolved=true'; qe "$D" "$YOUNG" a9-young; qe "$D" "$OLD" a9-plain
run "$D" FAKE_CODE=200
[ "$(callsof "$D" a9-res)" = 0 ] && [ "$(qhas "$D" a9-res)" = 0 ] && ok || bad "a9: resolved entry calls=$(callsof "$D" a9-res) queued=$(qhas "$D" a9-res), want 0 and 0"
[ "$(qhas "$D" a9-young)" = 1 ] && [ "$(callsof "$D" a9-young)" = 0 ] && ok || bad "a9: the young entry is not kept unsent"
[ "$(callsof "$D" a9-plain)" = 1 ] && [ "$(qhas "$D" a9-plain)" = 0 ] && ok || bad "a9: the plain overdue entry was not posted and dropped"

echo "--- d1: post result decision table"
D=$(mk d1)
for c in ok200 ok204 f500 f404 f302 f000 f7 fempty; do qe "$D" "$OLD" "d1-$c"; done
R=$(routes "$D" 'd1-ok200 200 0' 'd1-ok204 204 0' 'd1-f500 500 0' 'd1-f404 404 0' \
  'd1-f302 302 0' 'd1-f000 000 28' 'd1-f7 none 7' 'd1-fempty none 0')
run "$D" FAKE_ROUTES="$R"
for c in ok200 ok204; do
  [ "$(qhas "$D" "d1-$c")" = 0 ] && ok || bad "d1: $c was not dropped"
done
for c in f500 f404 f302 f000 f7 fempty; do
  [ "$(qfield "$D" "d1-$c" .flush_attempts)" = 1 ] && ok || bad "d1: $c flush_attempts='$(qfield "$D" "d1-$c" .flush_attempts)', want 1"
done

echo "--- d2: backoff due / not-due table"
D=$(mk d2)
qe "$D" "$OLD" d2-a0
qe "$D" "$OLD" d2-a1e   ".flush_attempts=1 | .flush_last=$((NOW - 60))"
qe "$D" "$OLD" d2-a3e   ".flush_attempts=3 | .flush_last=$((NOW - 900))"
qe "$D" "$OLD" d2-a1n   ".flush_attempts=1 | .flush_last=$((NOW - 59))"
qe "$D" "$OLD" d2-a2n   ".flush_attempts=2 | .flush_last=$((NOW - 299))"
qe "$D" "$OLD" d2-a2e   ".flush_attempts=2 | .flush_last=$((NOW - 300))"
qe "$D" "$OLD" d2-a4n   ".flush_attempts=4 | .flush_last=$((NOW - 899))"
run "$D" FAKE_CODE=200
for c in a0 a1e a3e a2e; do [ "$(callsof "$D" "d2-$c")" = 1 ] && ok || bad "d2: $c not posted (due)"; done
for c in a1n a2n a4n; do [ "$(callsof "$D" "d2-$c")" = 0 ] && ok || bad "d2: $c posted (not due)"; done
# The knob moves the edge: BACKOFF_1 = 30 makes a 59-second-old attempt due.
D=$(mk d2k); qe "$D" "$OLD" d2k-a1 ".flush_attempts=1 | .flush_last=$((NOW - 59))"
run "$D" FAKE_CODE=200 ALERT_FLUSH_BACKOFF_1_S=30
[ "$(callsof "$D" d2k-a1)" = 1 ] && ok || bad "d2: ALERT_FLUSH_BACKOFF_1_S=30 is not read"

echo "--- d3: dead-letter edges"
D=$(mk d3)
qe "$D" "$OLD" d3-a3f ".flush_attempts=3 | .flush_last=$((NOW - 1000)) | .flush_key=\"k3\""
qe "$D" "$OLD" d3-a4ok ".flush_attempts=4 | .flush_last=$((NOW - 1000)) | .flush_key=\"k4\""
printf '%s\t%s\n' "$OLD" 'd3-rawf broke not json' "$OLD" 'd3-rawok broke not json' >> "$(Q "$D")"
run "$D" FAKE_ROUTES="$(routes "$D" 'd3-a3f 500 0' 'd3-a4ok 200 0' 'd3-rawf 500 0' 'd3-rawok 200 0')"
DL="$D/state/alert-flush-dead/entries.jsonl"
[ "$(qfield "$D" d3-a3f .flush_attempts)" = 4 ] && ok || bad "d3: a=3 + fail -> attempts '$(qfield "$D" d3-a3f .flush_attempts)', want 4 (kept)"
[ "$(qfield "$D" d3-a3f .flush_key)" = k3 ] && ok || bad "d3: the stored flush_key was not reused"
[ "$(qhas "$D" d3-a4ok)" = 0 ] && [ "$(countof d3-a4ok "$DL")" = 0 ] && ok || bad "d3: a=4 + 200 was not dropped cleanly"
[ "$(countof 'd3-rawf broke' "$(Q "$D")")" = 0 ] && [ "$(countof 'd3-rawf broke' "$DL")" = 1 ] && ok || bad "d3: non-JSON + 500 was not dead-lettered"
[ "$(countof 'd3-rawok broke' "$(Q "$D")")" = 0 ] && [ "$(countof 'd3-rawok broke' "$DL")" = 0 ] && ok || bad "d3: non-JSON + 200 was not dropped"
[ "$(alerts "$D")" = 1 ] && ok || bad "d3: $(alerts "$D") ALERTS lines, want 1"

echo "--- d4: DB_OK=0 posts dbrow and resolved entries; resolved:false with DB_OK=1 is posted"
D=$(mk d4)
qe "$D" "$OLD" d4-dbrow '.dbrow=true'; qe "$D" "$OLD" d4-res '.resolved=true'
run "$D" FAKE_CODE=200
[ "$(callsof "$D" d4-dbrow)" = 1 ] && ok || bad "d4: dbrow entry not posted with DB_OK=0"
[ "$(callsof "$D" d4-res)" = 1 ] && ok || bad "d4: resolved entry not posted with DB_OK=0"
D=$(mk d4b); touch "$D/flags/alerts-db"
qe "$D" "$OLD" d4b-nres '.resolved=false'; qe "$D" "$OLD" d4b-dbrow '.dbrow=true'
run "$D" FAKE_CODE=200
[ "$(callsof "$D" d4b-nres)" = 1 ] && ok || bad "d4: resolved:false not posted with DB_OK=1"
[ "$(callsof "$D" d4b-dbrow)" = 0 ] && [ "$(qhas "$D" d4b-dbrow)" = 0 ] && ok || bad "d4: dbrow entry not dropped unsent with DB_OK=1"

echo "--- d5: the queue drained during the post gets no line back"
D=$(mk d5); qe "$D" "$OLD" d5-tgt ".flush_attempts=4 | .flush_last=$((NOW - 1000))"
run "$D" FAKE_CODE=500 DRAIN_Q="$(Q "$D")"
[ "$(callsof "$D" d5-tgt)" = 1 ] && ok || bad "d5: the entry was not posted"
[ "$(countof . "$(Q "$D")")" = 0 ] && ok || bad "d5: a line came back to the drained queue"
[ "$(countof d5-tgt "$D/state/alert-flush-dead/entries.jsonl")" = 0 ] && ok || bad "d5: a drained line was dead-lettered"

echo "--- d6: a line after one failure is still the TS<TAB>JSON shape with its fields"
D=$(mk d6); qe "$D" "$OLD" d6-tgt
run "$D" FAKE_CODE=500
L=$(qline "$D" d6-tgt)
[ "$(cut -f1 <<<"$L")" = "$OLD" ] && ok || bad "d6: TS is '$(cut -f1 <<<"$L")'"
[ "$(cut -f2- <<<"$L" | jq -r '.line + "|" + .akey' 2>/dev/null)" = "d6-tgt broke|k-d6-tgt" ] && ok || bad "d6: .line/.akey changed: $L"

echo "--- d7: an emptied dead-letter clears the marker; the next dead entry writes one more line"
D=$(mk d7); qe "$D" "$OLD" d7-a ".flush_attempts=4 | .flush_last=$((NOW - 1000))"
run "$D" FAKE_CODE=500
[ "$(alerts "$D")" = 1 ] && [ -f "$D/state/alert-flush-dead/alerted" ] && ok || bad "d7: first dead entry: $(alerts "$D") lines, marker $(ls "$D/state/alert-flush-dead" 2>/dev/null | tr '\n' ' ')"
: > "$D/state/alert-flush-dead/entries.jsonl"
qe "$D" "$OLD" d7-ctl
run "$D" FAKE_CODE=200
[ ! -e "$D/state/alert-flush-dead/alerted" ] && ok || bad "d7: the marker survived an empty dead-letter"
[ "$(callsof "$D" d7-ctl)" = 1 ] && ok || bad "d7: the control entry was not posted"
qe "$D" "$OLD" d7-b ".flush_attempts=4 | .flush_last=$((NOW - 1000))"
run "$D" FAKE_CODE=500
[ "$(alerts "$D")" = 2 ] && ok || bad "d7: $(alerts "$D") ALERTS lines after the second run of the condition, want 2"

echo "--- d8: no curl --retry in the script"
[ "$(grep -c -- '--retry' "$DIR/bin/alert-flush.sh")" = 0 ] && ok || bad "d8: bin/alert-flush.sh uses curl --retry"

echo "alert-flush.bh-10659: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
