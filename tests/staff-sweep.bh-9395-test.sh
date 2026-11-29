#!/bin/bash
# tests/staff-sweep.bh-9395-test.sh — BH-9395: staff agents, one row per
# finding. The sweep gate in the SHIPPED bin/staff.sh tick (step 7a), the
# completeness marker of the SHIPPED bin/staff/dispatcher-collect.sh, and the
# console's pure state formatter.
#
#   W1  marker + 2 new lines: one sweep POST, keep = both fps; the summary has
#       cleared=<the mock's answer>
#   W2  marker + 0 lines: one sweep POST with keep []; cleared=1 is logged
#   W3  marker, 1 suppressed + 1 other-agent line: keep holds both fps
#   W4  no marker: no sweep POST
#   W5  the sweep answers rc 1: one log line, the tick goes on to the model
#   W6  collector rc 3: no sweep
#   W7  a malformed line, or DEFERRED > 0: no sweep
#   W8  a claim rc 1, an answer with state "unrecorded", or an unknown 409:
#       no sweep
#   W9  the real dispatcher collector with every probe readable writes the
#       marker, and a real `staff.sh tick dispatcher` then sweeps
#   W10 one probe unreadable, or one invalid declaration: no marker
#   W11 the claim body carries severity from the collector line, null when absent
#   W12 console-ui/src/lib/staff-finding-state.js: the line the screen shows
#
# MUTATIONS (D1), each tried once by hand: drop the marker check -> W4 red;
# drop the CLAIMFAIL check -> W8 red; write the marker with UNREAD > 0 -> W10
# red; keep only new fps -> W3 red.
#
# The worker and the model are stubs in the STAFF_FIXTURE file (sourced by
# bin/staff.sh after its libs, sandbox only). curl and gh on PATH log and fail,
# so nothing here reaches the network.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/staff-sweep.bh-9395-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null 2>&1 || { echo "staff-sweep: jq is required"; exit 1; }
command -v node >/dev/null 2>&1 || { echo "staff-sweep: node is required"; exit 1; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3] got [$2]"; }
lines() { if [ -f "$1" ]; then grep -c . "$1"; else echo 0; fi; }

UI_LIB="$DIR/console-ui/src/lib/staff-finding-state.js"
for SRC in "$DIR/bin/staff.sh" "$DIR/bin/staff/dispatcher-collect.sh" "$UI_LIB"; do
  [ -r "$SRC" ] || bad "missing $SRC"
done

# ═════ the scratch harness ═══════════════════════════════════════════════════
H="$T/h"; FXT="$T/fx"
mkdir -p "$H/prompts/staff" "$H/catalog/prompts" "$T/fakebin"
scratch_install_closure bin/staff.sh "$H" >/dev/null || bad "scratch_install_closure bin/staff.sh failed"
scratch_install_closure bin/jobs-client.sh "$H" >/dev/null || bad "scratch_install_closure bin/jobs-client.sh failed"
scratch_install_closure bin/staff/dispatcher-collect.sh "$H" >/dev/null || bad "scratch_install_closure dispatcher-collect.sh failed"
cp "$DIR/bin/staff-core.mjs" "$H/bin/"
cp -r "$DIR/agent-core" "$H/agent-core"
cp "$DIR/prompts/staff/watchman-soul.md" "$DIR/prompts/staff/dispatcher-soul.md" "$H/prompts/staff/"
cp "$DIR/catalog/prompts/staff-tick.md" "$H/catalog/prompts/"
rm -f "$H/bin/agent-call.sh" "$H/bin/lane-alert.sh"
cat > "$H/bin/agent-call.sh" <<'SH'
#!/bin/bash
printf '%s|%s\n' "$1" "${STAFF_AGENT:-}" >> "$FXT/ac.log"
pf="${6#@}"
sed -n '/^## Items$/,$p' "$pf" | sed 1d \
  | jq -c '{decisions: [.[] | {fingerprint, action: "file a ticket", title: "Fixture title", body: "Fixture body."}]}' > "$5"
exit 0
SH
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$FXT/beats.log"\nexit 0\n' > "$H/bin/lane-alert.sh"
chmod +x "$H/bin/agent-call.sh" "$H/bin/lane-alert.sh"
for b in curl gh; do
  printf '#!/bin/bash\necho "%s $*" >> "%s/net.log"\nexit 7\n' "$b" "$T" > "$T/fakebin/$b"
  chmod +x "$T/fakebin/$b"
done
mkdir -p "$H/bin/staff"
rm -f "$H/bin/staff/watchman-collect.sh"
cat > "$H/bin/staff/watchman-collect.sh" <<'SH'
#!/bin/bash
cat "$FXT/items.jsonl" 2>/dev/null
[ -f "$FXT/marker" ] && [ -n "${STAFF_COLLECT_COMPLETE:-}" ] && : > "$STAFF_COLLECT_COMPLETE"
exit "$(cat "$FXT/collect.rc" 2>/dev/null || echo 0)"
SH
chmod +x "$H/bin/staff/watchman-collect.sh"

# The worker stub. Claim answers by item id: $FXT/claim/<id> holds a mode,
# else `new`. Modes: new | other | suppressed | fail | unrecorded | odd409.
# The fingerprint is sha256 of the id. The sweep answers $FXT/sweep.cleared
# (default 0) with rc $FXT/sweep.rc (default 0).
cat > "$T/fx.sh" <<'SH'
fx_fp() { printf '%s' "$1" | sha256sum | cut -c1-64; }
_jobs_req() {
  printf '%s %s\n' "$1" "$2" >> "$FXT/req.log"
  case "$1 $2" in
    "GET /api/staff/agent?name="*)
      local n=${2#*name=}
      printf '{"agent":{"name":"%s","autonomy":"automation","cap":"augmentation","status":"active","soul":"prompts/staff/%s-soul.md"}}' "$n" "$n"
      return 0 ;;
    "GET /api/ledger?kind=deploy&"*) echo '{"ledgers":[]}'; return 0 ;;
    "GET /api/fx/"*)
      local k; k=$(printf '%s' "$2" | tr '/?=&' '____')
      [ -f "$FXT/p/$k.fail" ] && return 1
      [ -f "$FXT/p/$k" ] || return 2
      cat "$FXT/p/$k"; return 0 ;;
  esac
  return 2
}
_jobs_req_file() {
  printf '%s %s %s\n' "$1" "$2" "$(jq -c . "$3")" >> "$FXT/req.log"
  local id fp mode
  case "$2" in
    /api/staff/findings/claim)
      id=$(jq -r '.item.id // (.item | tojson)' "$3"); fp=$(fx_fp "$id")
      mode=$(cat "$FXT/claim/$id" 2>/dev/null || echo new)
      case "$mode" in
        new) printf '{"claimed":true,"fingerprint":"%s","finding":{"id":1,"agent":"%s","status":"claimed"},"state":{"state":"on"}}' "$fp" "$(jq -r .agent "$3")"; return 0 ;;
        unrecorded) printf '{"claimed":true,"fingerprint":"%s","finding":{"id":1,"agent":"watchman","status":"claimed"},"state":"unrecorded"}' "$fp"; return 0 ;;
        other) printf '{"claimed":false,"error":"already_claimed","fingerprint":"%s","finding":{"id":1,"agent":"inspector","status":"claimed"}}' "$fp"; return 9 ;;
        suppressed) printf '{"claimed":false,"error":"suppressed","fingerprint":"%s"}' "$fp"; return 9 ;;
        odd409) printf '{"claimed":false,"error":"something_else","fingerprint":"%s"}' "$fp"; return 9 ;;
        fail) return 1 ;;
      esac ;;
    /api/staff/findings/sweep)
      cp "$3" "$FXT/sweep-$(( $(lines_of "$FXT/sweeps") + 1 )).json"; printf 'x\n' >> "$FXT/sweeps"
      local src; src=$(cat "$FXT/sweep.rc" 2>/dev/null || echo 0)
      [ "$src" = 0 ] || return "$src"
      printf '{"cleared":%s,"fingerprints":[]}' "$(cat "$FXT/sweep.cleared" 2>/dev/null || echo 0)"; return 0 ;;
    /api/staff/chat/take) printf '{"notes":[],"failed":[]}'; return 0 ;;
    /api/staff/findings/record) printf '{"ok":true}'; return 0 ;;
    /api/staff/ticks) return 0 ;;
  esac
  return 1
}
lines_of() { if [ -f "$1" ]; then grep -c . "$1"; else echo 0; fi; }
lane_role_model() { printf 'stub-model\n'; }
SH

item() { # item <id> [severity] -> one collector JSONL line
  jq -cn --arg id "$1" --arg sv "${2:-}" '{item: {id: $id}, title: ("Fixture finding " + $id),
    source: {kind: "fixture", url: ("https://example.com/fx/" + $id), labels: []},
    observedAt: "2026-11-10T00:00:00Z"} + (if $sv == "" then {} else {severity: $sv} end)'
}
fp() { printf '%s' "$1" | sha256sum | cut -c1-64; }
reset() {
  local d
  for d in "$H/state" "$H/logs" "$H/locks" "$FXT"; do scratch_rm "$d" || exit 1; done
  mkdir -p "$FXT/claim" "$FXT/p"
  : > "$FXT/req.log"; : > "$FXT/ac.log"; : > "$FXT/beats.log"
}
tick() { # tick [agent] — the shipped entry point, sandboxed
  env HARNESS="$H" FXT="$FXT" STAFF_FIXTURE="$T/fx.sh" DSP_FIXTURE="$T/fx.sh" HARNESS_TEST_SANDBOX=1 \
    LANE_GATE_DISABLE=1 STAFF_TIMED=1 JOBS_URL= CONSOLE_URL= PATH="$T/fakebin:$PATH" "${EXTRA[@]}" \
    bash "$H/bin/staff.sh" tick "${1:-watchman}" >"$T/out.txt" 2>&1
}
EXTRA=()
sweeps() { lines "$FXT/sweeps"; }
keep_of() { jq -c '.keep | sort' "$FXT/sweep-${1:-1}.json" 2>/dev/null; }
summary_line() { grep 'collected=' "$H/logs/staff.log" 2>/dev/null | tail -n 1; }

# ═════ W1: marker + 2 new lines ══════════════════════════════════════════════
reset; { item a1; item a2; } > "$FXT/items.jsonl"; touch "$FXT/marker"; echo 2 > "$FXT/sweep.cleared"
tick; rc=$?
eq "W1 rc" "$rc" 0
eq "W1 sweeps" "$(sweeps)" 1
eq "W1 keep" "$(keep_of)" "$(jq -cn --arg a "$(fp a1)" --arg b "$(fp a2)" '[$a, $b] | sort')"
eq "W1 agent" "$(jq -r .agent "$FXT/sweep-1.json" 2>/dev/null)" watchman
[[ $(jq -r .tick_key "$FXT/sweep-1.json" 2>/dev/null) =~ ^watchman-[0-9]{8}t[0-9]{6}z-[0-9]+$ ]] && ok || bad "W1 tick_key: $(cat "$FXT/sweep-1.json")"
case "$(summary_line)" in *" cleared=2"*) ok ;; *) bad "W1 summary: $(summary_line)" ;; esac
# The sweep comes before the model call.
sw=$(grep -n 'findings/sweep' "$FXT/req.log" | head -n1 | cut -d: -f1)
rec=$(grep -n 'findings/record' "$FXT/req.log" | head -n1 | cut -d: -f1)
[ -n "$sw" ] && [ -n "$rec" ] && [ "$sw" -lt "$rec" ] && ok || bad "W1: the sweep did not come before the record (sweep=$sw record=$rec)"
eq "W1 agent-calls" "$(lines "$FXT/ac.log")" 1

# ═════ W2: marker + 0 lines ══════════════════════════════════════════════════
reset; : > "$FXT/items.jsonl"; touch "$FXT/marker"; echo 1 > "$FXT/sweep.cleared"
tick
eq "W2 sweeps" "$(sweeps)" 1
eq "W2 keep" "$(keep_of)" '[]'
case "$(summary_line)" in *" cleared=1"*) ok ;; *) bad "W2 summary: $(summary_line)" ;; esac
eq "W2 agent-calls" "$(lines "$FXT/ac.log")" 0
# Nothing cleared and nothing new: still no log line (a quiet tick stays quiet).
reset; : > "$FXT/items.jsonl"; touch "$FXT/marker"
tick
eq "W2b sweeps" "$(sweeps)" 1
eq "W2b staff.log lines" "$(lines "$H/logs/staff.log")" 0

# ═════ W3: suppressed + other agent's line are both kept ═════════════════════
reset; { item b1; item b2; } > "$FXT/items.jsonl"; touch "$FXT/marker"
echo suppressed > "$FXT/claim/b1"; echo other > "$FXT/claim/b2"
tick
eq "W3 sweeps" "$(sweeps)" 1
eq "W3 keep" "$(keep_of)" "$(jq -cn --arg a "$(fp b1)" --arg b "$(fp b2)" '[$a, $b] | sort')"

# ═════ W4: no marker, no sweep ═══════════════════════════════════════════════
reset; item c1 > "$FXT/items.jsonl"
tick
eq "W4 sweeps" "$(sweeps)" 0
eq "W4 claims" "$(grep -c 'findings/claim' "$FXT/req.log")" 1

# ═════ W5: the sweep fails: one log line, the tick goes on ═══════════════════
reset; item d1 > "$FXT/items.jsonl"; touch "$FXT/marker"; echo 1 > "$FXT/sweep.rc"
tick; rc=$?
eq "W5 rc" "$rc" 0
eq "W5 sweeps" "$(sweeps)" 1
eq "W5 sweep-failed lines" "$(grep -c 'sweep failed' "$H/logs/staff.log" 2>/dev/null)" 1
eq "W5 agent-calls" "$(lines "$FXT/ac.log")" 1
case "$(summary_line)" in *" cleared="*) bad "W5: a failed sweep logged cleared=: $(summary_line)" ;; *) ok ;; esac

# ═════ W6: collector rc 3 ════════════════════════════════════════════════════
reset; item e1 > "$FXT/items.jsonl"; touch "$FXT/marker"; echo 3 > "$FXT/collect.rc"
tick
eq "W6 sweeps" "$(sweeps)" 0

# ═════ W7: a malformed line; DEFERRED > 0 ════════════════════════════════════
reset; { item f1; echo 'not json'; } > "$FXT/items.jsonl"; touch "$FXT/marker"
tick
eq "W7 malformed sweeps" "$(sweeps)" 0
reset; { item g1; item g2; item g3; } > "$FXT/items.jsonl"; touch "$FXT/marker"
EXTRA=(STAFF_MAX_ITEMS=2); tick; EXTRA=()
eq "W7 deferred claims" "$(grep -c 'findings/claim' "$FXT/req.log")" 2
eq "W7 deferred sweeps" "$(sweeps)" 0

# ═════ W8: a failed, unrecorded or unknown claim answer ══════════════════════
for M in fail unrecorded odd409; do
  reset; { item h1; item h2; } > "$FXT/items.jsonl"; touch "$FXT/marker"; echo "$M" > "$FXT/claim/h2"
  tick
  eq "W8 $M sweeps" "$(sweeps)" 0
done

# ═════ W11: severity rides the claim body ════════════════════════════════════
reset; { item s1 high; item s2; } > "$FXT/items.jsonl"
tick
eq "W11 severity high" "$(grep 'findings/claim' "$FXT/req.log" | grep '"id":"s1"' | sed 's/^POST [^ ]* //' | jq -r .severity)" high
eq "W11 severity absent" "$(grep 'findings/claim' "$FXT/req.log" | grep '"id":"s2"' | sed 's/^POST [^ ]* //' | jq -c .severity)" null

# ═════ W9/W10: the real dispatcher collector ═════════════════════════════════
NOW=1793966400   # 2026-11-06T12:00:00Z, pinned (D60)
DECL="$H/catalog/staff-feeds.d"
feed() { # feed <id> <max_age_h>
  mkdir -p "$DECL"
  jq -n --arg id "$1" --argjson w "$2" \
    '{id: $id, kind: "feed", lane: $id, max_age_h: $w, probe: {path: ("/api/fx/" + $id + "?limit=1"), at: ".rows[0].ts"}, note: "fixture"}' > "$DECL/$1.json"
}
answer_at() { printf '{"rows":[{"ts":"%s"}]}\n' "$(date -u -d "@$2" +%Y-%m-%dT%H:%M:%SZ)" > "$FXT/p/$(printf '%s' "/api/fx/$1?limit=1" | tr '/?=&' '____')"; }
dsp() { # dsp — the collector as shipped, with a marker path
  rm -f "$T/marker"
  env HARNESS="$H" FXT="$FXT" DSP_FIXTURE="$T/fx.sh" HARNESS_TEST_SANDBOX=1 DSP_NOW="$NOW" LANE_GATE_DISABLE=1 \
    JOBS_URL= CONSOLE_URL= PATH="$T/fakebin:$PATH" STAFF_COLLECT_COMPLETE="$T/marker" \
    bash "$H/bin/staff/dispatcher-collect.sh" > "$T/dsp.out" 2>/dev/null
  RC=$?
}
reset; scratch_rm "$DECL" || exit 1
feed healthy 24; answer_at healthy $((NOW - 3600))
feed stale 24; answer_at stale $((NOW - 100 * 3600))
dsp
eq "W9 rc" "$RC" 0
eq "W9 lines" "$(lines "$T/dsp.out")" 1
[ -e "$T/marker" ] && ok || bad "W9: every probe read, but no marker"
# No STAFF_COLLECT_COMPLETE: the collector writes nothing and still answers rc 0.
env HARNESS="$H" FXT="$FXT" DSP_FIXTURE="$T/fx.sh" HARNESS_TEST_SANDBOX=1 DSP_NOW="$NOW" LANE_GATE_DISABLE=1 \
  JOBS_URL= CONSOLE_URL= PATH="$T/fakebin:$PATH" bash "$H/bin/staff/dispatcher-collect.sh" > /dev/null 2>&1
eq "W9 no marker var rc" "$?" 0
# The real collector into the real gate: staff.sh tick dispatcher sweeps.
EXTRA=(DSP_NOW="$NOW"); tick dispatcher; EXTRA=()
eq "W9 tick sweeps" "$(sweeps)" 1
eq "W9 tick keep" "$(jq -r '.keep | length' "$FXT/sweep-1.json" 2>/dev/null)" 1
eq "W9 tick agent" "$(jq -r .agent "$FXT/sweep-1.json" 2>/dev/null)" dispatcher

# W10: one probe unreadable -> no marker.
reset; scratch_rm "$DECL" || exit 1
feed healthy 24; answer_at healthy $((NOW - 3600))
feed broken 24; touch "$FXT/p/$(printf '%s' "/api/fx/broken?limit=1" | tr '/?=&' '____').fail"
dsp
eq "W10 unreadable rc" "$RC" 0
[ -e "$T/marker" ] && bad "W10: a probe was unreadable, but the marker was written" || ok
EXTRA=(DSP_NOW="$NOW"); tick dispatcher; EXTRA=()
eq "W10 unreadable tick sweeps" "$(sweeps)" 0
# W10b: one invalid declaration -> no marker.
reset; scratch_rm "$DECL" || exit 1
feed healthy 24; answer_at healthy $((NOW - 3600))
echo '{"id":"bad one"}' > "$DECL/bad-one.json"
dsp
eq "W10b invalid rc" "$RC" 0
[ -e "$T/marker" ] && bad "W10b: a declaration was invalid, but the marker was written" || ok

# ═════ W12: the console's pure formatter ═════════════════════════════════════
out=$(node --input-type=module -e "
  const m = await import(process.argv[1]);
  console.log(m.stateLine({ state: 'on', last_checked_at: '2026-11-10T14:05:09Z', seen_count: 3, first_seen_at: '2026-11-10T13:00:00Z' }));
  console.log(m.stateLine({ state: 'off', state_at: '2026-11-10T15:30:00Z' }));
" "$UI_LIB" 2>&1)
eq "W12 on line" "$(sed -n 1p <<<"$out")" "— still on, last checked 14:05Z (seen 3 times since 2026-11-10 13:00Z)"
eq "W12 off line" "$(sed -n 2p <<<"$out")" "— off, cleared at 15:30Z"

[ -f "$T/net.log" ] && bad "a stub network call ran: $(cat "$T/net.log")" || ok
echo "staff-sweep: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
