#!/bin/bash
# tests/dora-waste-block.bh-10462-test.sh — the DORA digest's waste lines
# (BH-10462): bin/dora_waste.py reads state/waste/<date>.json, which
# bin/waste-lane.sh writes, and adds at most 3 lines to the digest.
#
#   D1  round trip: the lane writes the file, dora_waste reads it, and the
#       first line names the top pattern and USD of the JSON.
#   D2  5 priced patterns: exactly 3 lines, the 3 largest, largest first.
#   D3  an n/a pattern prints its unavailable text when a line is left.
#   D4  DORA_WASTE_LINES=9 still gives 3 lines; the file's WASTE_DIGEST_LINES
#       is read when the env says nothing; 1 gives 1.
#   D5  no file: status absent and one `waste: n/a (...)` line. A file older
#       than the age knob is absent too; a newer one past UNTIL is not read.
#   D6  bin/dora-digest.sh DRIVEN on a scratch root: a waste file prints the
#       waste lines; a broken file prints `waste: n/a` and the digest exits 0;
#       a root with no state/waste/ prints no waste line.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/day-boundary.sh" || exit 1
clear_boundary 86400 60 || exit 1
# TEST-CHANGE BH-6052: D6 reads today's UTC date (the digest's UNTIL and its
# file name); the guard above keeps the run inside one UTC day.
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: expected '$3', got '$2'"; fi; }
command -v jq >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 || { echo "jq/python3 missing — skipping"; exit 0; }
[ -r "$DIR/bin/dora_waste.py" ] || { echo "FAIL: bin/dora_waste.py is missing"; echo "dora-waste-block.bh-10462: 0 passed, 1 failed"; exit 1; }

HDR="ts,host,project,stage,runner,model,rc,duration_s,input_toks,output_toks,cache_read,cache_write,cost_usd,billing_mode,auth_fp,auth_account,session_id,row_source,result_usd,ticket,job_id,pr,run_id,note,lane_id,guard_fp"
row() { # row <ts> <project> <stage> <runner> <rc> <cost> <sid> <src> <ticket> <note> <fp>
  printf '%s,box-fixture,%s,%s,%s,m,%s,10,1,1,0,0,%s,subscription,afp,acct,%s,%s,,%s,,,,%s,,%s\n' "$@"; }
PRICES="$T/model-prices.json"
echo '{"per_token": {"top-model-fixture": {"prompt": 0.00001, "completion": 0.00005, "cache_read": 0.000001, "cache_write": 0.0000125}}}' > "$PRICES"

# ── D1: the lane writes, the block reads ────────────────────────────────────
DAY=2026-11-26
H="$T/d1"; mkdir -p "$H/logs" "$H/flags" "$H/state/cost" "$H/cfg"
{ echo "$HDR"
  row "${DAY}T10:00:00Z" alpha execute claude 0 1.00 s1 transcript BH-1 "" fp-a
  row "${DAY}T10:30:00Z" alpha execute claude 0 2.50 s2 transcript BH-1 "" fp-a
  row "${DAY}T11:00:00Z" beta review codex 1 7.25 c1 transcript BH-2 "" ""
} > "$H/state/cost/fleet-cost.csv"
HARNESS="$H" CLAUDE_CONFIG_DIR="$H/cfg" WASTE_PRICES_FILE="$PRICES" WASTE_HOST=box-fixture \
  "$DIR/bin/waste-lane.sh" --date "$DAY" > /dev/null 2>&1
eq "D1 the lane wrote the file" "$(jq -r .date "$H/state/waste/$DAY.json" 2>/dev/null)" "$DAY"

PYOUT=$(python3 - "$DIR/bin" "$T" "$H/state/waste" "$DAY" <<'PY'
import json, os, sys
sys.path.insert(0, sys.argv[1])
T, WD, DAY = sys.argv[2], sys.argv[3], sys.argv[4]
import dora_waste as dw
P = F = 0
def check(name, got, want):
    global P, F
    if got == want:
        P += 1
    else:
        F += 1
        print("FAIL: %s: expected %r, got %r" % (name, want, got))

UNTIL = "2026-11-27T06:00:00Z"
b = dw.block(WD, UNTIL)
check("D1 status", b["status"], "ok")
src = json.load(open(os.path.join(WD, DAY + ".json")))
lines = dw.text_lines(b, None)
check("D1 first line is the top pattern of the JSON", lines[0],
      "waste %s error_call: $%.2f (%d read; top %s $%.2f)"
      % (DAY, src["patterns"]["error_call"]["usd"], src["patterns"]["error_call"]["rows_read"],
         src["patterns"]["error_call"]["top"][0]["key"], src["patterns"]["error_call"]["top"][0]["usd"]))
check("D1 the figures", lines[0], "waste 2026-11-26 error_call: $7.25 (3 read; top BH-2|c1 $7.25)")
check("D1 second line", lines[1], "waste 2026-11-26 repeat_prompt: $2.50 (3 read; top fp-a $2.50)")
check("D1 at most 3 lines", len(lines) <= 3, True)

def wfile(d, name, doc):
    os.makedirs(d, exist_ok=True)
    with open(os.path.join(d, name), "w") as fh:
        fh.write(doc if isinstance(doc, str) else json.dumps(doc))
def pat(usd, rows=10, top=None, status="ok", unavailable=None):
    p = {"status": status, "usd": usd, "rows_read": rows, "by_project": {},
         "top": top if top is not None else ([{"key": "k", "project": "p", "stage": "s", "usd": usd, "rows": 1}] if usd else [])}
    if unavailable:
        p["unavailable"] = unavailable
    return p
def doc(patterns, knobs=None):
    return {"date": "2026-11-26", "status": "ok", "patterns": patterns, "knobs": knobs or {}}

# D2: five priced patterns.
d = os.path.join(T, "d2")
wfile(d, "2026-11-26.json", doc({"repeat_prompt": pat(1.0), "error_call": pat(5.0), "ceiling_kill": pat(3.0),
                                 "cache_rewrite_idle": pat(4.0), "tool_result_oversize": pat(2.0)}))
lines = dw.text_lines(dw.block(d, UNTIL), None)
check("D2 three lines", len(lines), 3)
check("D2 the largest first", [l.split(" ")[2] for l in lines], ["error_call:", "cache_rewrite_idle:", "ceiling_kill:"])

# D3: an n/a pattern.
d = os.path.join(T, "d3")
NA = "n/a (0 of 4 in-window claude sessions have a transcript on box-fixture)"
wfile(d, "2026-11-26.json", doc({"repeat_prompt": pat(0.0), "error_call": pat(2.0), "ceiling_kill": pat(0.0),
                                 "cache_rewrite_idle": pat(None, 0, status="n/a", unavailable=NA),
                                 "tool_result_oversize": pat(None, 0, status="n/a", unavailable=NA)}))
lines = dw.text_lines(dw.block(d, UNTIL), None)
check("D3 lines", lines, ["waste 2026-11-26 error_call: $2.00 (10 read; top k $2.00)",
                          "waste 2026-11-26 cache_rewrite_idle, tool_result_oversize: " + NA,
                          "waste 2026-11-26 repeat_prompt, ceiling_kill: $0.00 (10 read)"])
check("D3 an n/a pattern never prints $0", any("cache_rewrite_idle" in l and "$0" in l for l in lines), False)

# D4: the line knob.
d = os.path.join(T, "d2")
check("D4 9 is still 3", len(dw.text_lines(dw.block(d, UNTIL), 9)), 3)
check("D4 1 is 1", len(dw.text_lines(dw.block(d, UNTIL), 1)), 1)
d = os.path.join(T, "d4")
wfile(d, "2026-11-26.json", doc({"repeat_prompt": pat(1.0), "error_call": pat(5.0), "ceiling_kill": pat(3.0)},
                                knobs={"WASTE_DIGEST_LINES": 2}))
check("D4 the file's WASTE_DIGEST_LINES", len(dw.text_lines(dw.block(d, UNTIL), None)), 2)
check("D4 env over the file", len(dw.text_lines(dw.block(d, UNTIL), 1)), 1)

# D5: absent.
b = dw.block(os.path.join(T, "nope"), UNTIL)
check("D5 status", b["status"], "absent")
check("D5 one line", dw.text_lines(b, None), ["waste: n/a (no state/waste/<date>.json from 2026-11-25 to 2026-11-27)"])
d = os.path.join(T, "d5")
wfile(d, "2026-11-20.json", doc({"error_call": pat(5.0)}))
wfile(d, "2026-11-29.json", doc({"error_call": pat(9.0)}))
check("D5 a file older than the age knob is absent", dw.block(d, UNTIL)["status"], "absent")
check("D5 the age knob", dw.block(d, UNTIL, max_age_days=7)["date"], "2026-11-20")
d = os.path.join(T, "d5b")
wfile(d, "2026-11-25.json", doc({"error_call": pat(1.0)}))
wfile(d, "2026-11-26.json", doc({"error_call": pat(2.0)}))
check("D5 the newest file wins", dw.block(d, UNTIL)["date"], "2026-11-26")
d = os.path.join(T, "d5c")
wfile(d, "2026-11-26.json", "{not json")
b = dw.block(d, UNTIL)
check("D5 a broken file is error", b["status"], "error")
check("D5 a broken file line", dw.text_lines(b, None)[0].startswith("waste: n/a (state/waste/2026-11-26.json unreadable"), True)
print("PY %d %d" % (P, F))
PY
)
printf '%s\n' "$PYOUT" | grep '^FAIL' || true
PYP=$(printf '%s\n' "$PYOUT" | awk '/^PY /{print $2}'); PYF=$(printf '%s\n' "$PYOUT" | awk '/^PY /{print $3}')
if [ -z "$PYP" ]; then bad "the python cases did not finish: $PYOUT"; else PASS=$((PASS+PYP)); FAIL=$((FAIL+PYF)); fi

# ── D6: bin/dora-digest.sh driven ───────────────────────────────────────────
TODAY=$(date -u +%F)
H="$T/h"
mkdir -p "$H/bin" "$H/logs" "$H/env" "$H/flags" "$H/state/cost" "$H/state/quota" "$H/state/waste"
printf '#!/bin/bash\nexit 0\n' > "$H/bin/beat.sh"; chmod +x "$H/bin/beat.sh"
printf 'alpha  Org/alpha  https://alpha.test  /api/board  1 box-a 192.0.2.1\n' > "$T/fleet.conf"
echo "$HDR" > "$H/state/cost/fleet-cost.csv"
jq -n --arg d "$TODAY" '{date: $d, status: "ok", knobs: {WASTE_DIGEST_LINES: 3},
  patterns: {error_call: {status: "ok", usd: 4.5, rows_read: 12, by_project: {}, top: [{key: "BH-5|sx", project: "alpha", stage: "execute", usd: 4.5, rows: 1}]},
             repeat_prompt: {status: "ok", usd: 1.25, rows_read: 12, by_project: {}, top: [{key: "fp-z", project: "alpha", stage: "execute", usd: 1.25, rows: 1}]}}}' \
  > "$H/state/waste/$TODAY.json"
digest() {
  ( unset DORA_WASTE_LINES DORA_WASTE_MAX_AGE_DAYS DORA_WASTE_DIR
    HARNESS="$H" FLEET_CONF="$T/fleet.conf" DORA_LEDGER=0 DORA_GH_BUDGET=0 \
      "$DIR/bin/dora-digest.sh" --no-send --print --out-dir "$H/state/dora" > "$H/stdout" 2> "$H/stderr" )
}
echo "--- D6. bin/dora-digest.sh driven"
digest; RC=$?
eq "D6 rc" "$RC" 0
grep -qx "waste $TODAY error_call: \$4.50 (12 read; top BH-5|sx \$4.50)" "$H/stdout" \
  && ok || bad "D6 --print must show the top waste line: $(grep -i waste "$H/stdout")"
eq "D6 two waste lines" "$(grep -c '^waste ' "$H/state/dora/latest.txt" 2>/dev/null)" 2
eq "D6 json fleet.waste.status" "$(jq -r .fleet.waste.status "$H/state/dora/$TODAY.json" 2>/dev/null)" ok
echo '{broken' > "$H/state/waste/$TODAY.json"
digest; RC=$?
eq "D6 broken file rc" "$RC" 0
grep -q '^waste: n/a (' "$H/stdout" && ok || bad "D6 a broken file prints waste: n/a: $(grep -i waste "$H/stdout")"
eq "D6 broken json status" "$(jq -r .fleet.waste.status "$H/state/dora/$TODAY.json" 2>/dev/null)" error
scratch_rm "$H/state/waste"
digest; RC=$?
eq "D6 no waste dir rc" "$RC" 0
eq "D6 no waste dir, no waste line" "$(grep -c '^waste' "$H/stdout")" 0

echo "dora-waste-block.bh-10462: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
