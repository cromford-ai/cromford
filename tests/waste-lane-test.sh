#!/bin/bash
# tests/waste-lane-test.sh — the daily waste lane (BH-10462, Part 2 of BH-10209):
# bin/waste-lane.sh (the wrapper) and bin/waste_lane.py (the pricing core).
#
#   W1  one row of each CSV pattern plus transcript fixtures for the three
#       transcript patterns: each pattern's usd is the hand-computed figure,
#       by_project[p][stage] holds it, top[0].key is the row's key. Driven
#       through bin/waste-lane.sh into $H/state/waste/<date>.json.
#   W2  the same fixture with no repeat: repeat_prompt usd 0, others unchanged.
#   W3  a CSV with no header (and an empty file): rc 1, no file. W3b two bad
#       runs on one day write ONE alert line.
#   W4  no guard_fp column: rc 1, no file. W5 no CSV: rc 1, no file.
#   W6  the repeat_prompt YES/NO table. W10 error_call. W11 ceiling_kill.
#   W12 the transcript tables (cache rewrite, tool result, read-only subagent).
#   W7  the off switch (flags/lane-off-waste-lane, read by lane_gate_or_exit):
#       rc 0, no file, and a stub python3 records no call.
#   W8  a header-only CSV: rc 0, file written, CSV patterns usd 0 rows_read 0.
#   W9  no transcript on the box: the transcript patterns are n/a, usd null.
#   W13 retention: a 91-day-old file goes, an 89-day-old file stays.
#   W14 --dry-run writes and deletes nothing.
#   W15 every lane-row knob has a lane.waste-lane.* seed row, same default.
#   W16 no model call in the lane. W17 this ticket's commits touch no route,
#       effort or cap file (skipped when the range holds none of them).
#   W18 knobs: an operator row lane.waste-lane.<knob> is read and wins over
#       the env (BH-1511), a non-number falls back to the default, the
#       transcript cap is reported.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: expected '$3', got '$2'"; fi; }
command -v jq >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 || { echo "jq/python3 missing — skipping"; exit 0; }
for f in bin/waste_lane.py bin/waste-lane.sh catalog/lanes.d/waste-lane.json; do
  [ -r "$DIR/$f" ] || { echo "FAIL: $f is missing"; echo "waste-lane: 0 passed, 1 failed"; exit 1; }
done

DAY=2026-11-26
HDR="ts,host,project,stage,runner,model,rc,duration_s,input_toks,output_toks,cache_read,cache_write,cost_usd,billing_mode,auth_fp,auth_account,session_id,row_source,result_usd,ticket,job_id,pr,run_id,note,lane_id,guard_fp"
PRICES="$T/model-prices.json"
cat > "$PRICES" <<'JSON'
{"updated_at": "2026-11-20T00:00:00Z", "source": "fixture",
 "per_token": {
  "top-model-fixture": {"prompt": 0.00001, "completion": 0.00005, "cache_read": 0.000001, "cache_write": 0.0000125},
  "mid-model-fixture": {"prompt": 0.000002, "completion": 0.00001, "cache_read": 2e-7, "cache_write": 0.0000025}}}
JSON

# ── the pure core: W1, W2, W6, W9-W12 ────────────────────────────────────────
PYOUT=$(python3 - "$DIR/bin" "$T" "$PRICES" <<'PY'
import json, os, sys
sys.path.insert(0, sys.argv[1])
T, PRICES = sys.argv[2], sys.argv[3]
import waste_lane as wl
P = F = 0
def check(name, got, want):
    global P, F
    if got == want:
        P += 1
    else:
        F += 1
        print("FAIL: %s: expected %r, got %r" % (name, want, got))

HDR = ("ts,host,project,stage,runner,model,rc,duration_s,input_toks,output_toks,cache_read,"
       "cache_write,cost_usd,billing_mode,auth_fp,auth_account,session_id,row_source,result_usd,"
       "ticket,job_id,pr,run_id,note,lane_id,guard_fp")
def row(ts, project="alpha", stage="execute", runner="claude", rc="0", cost="1.00", sid="",
        src="transcript", ticket="", note="", fp=""):
    return ("%s,box-fixture,%s,%s,%s,m,%s,10,1,1,0,0,%s,subscription,afp,acct,%s,%s,,%s,,,,%s,,%s"
            % (ts, project, stage, runner, rc, cost, sid, src, ticket, note, fp))
N = [0]
def csvfile(rows, hdr=HDR):
    N[0] += 1
    p = os.path.join(T, "c%d.csv" % N[0])
    with open(p, "w") as fh:
        fh.write(hdr + "\n" + "".join(r + "\n" for r in rows))
    return p
def cfgdir():
    N[0] += 1
    d = os.path.join(T, "cfg%d" % N[0])
    os.makedirs(os.path.join(d, "projects", "-repo-fixture"))
    return d
def jl(path, entries):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as fh:
        for e in entries:
            fh.write(json.dumps(e) + "\n")
def asst(ts, mid, model="top-model-fixture", inp=0, out=0, cr=0, cw=0, ttl="5m", tools=()):
    u = {"input_tokens": inp, "output_tokens": out, "cache_read_input_tokens": cr,
         "cache_creation_input_tokens": cw}
    if cw:
        u["cache_creation"] = {"ephemeral_5m_input_tokens": cw if ttl == "5m" else 0,
                               "ephemeral_1h_input_tokens": cw if ttl == "1h" else 0}
    content = [{"type": "tool_use", "id": "tu-%s-%d" % (mid, i), "name": n, "input": {}}
               for i, n in enumerate(tools)] or [{"type": "text", "text": "ok"}]
    return {"type": "assistant", "timestamp": ts, "requestId": "req-" + mid,
            "message": {"id": mid, "model": model, "role": "assistant", "content": content, "usage": u}}
def tool_result(ts, nbytes):
    return {"type": "user", "timestamp": ts,
            "message": {"role": "user", "content": [
                {"type": "tool_result", "tool_use_id": "tu-x", "content": "a" * nbytes}]}}
def text_user(ts, nbytes):
    return {"type": "user", "timestamp": ts,
            "message": {"role": "user", "content": [{"type": "text", "text": "b" * nbytes}]}}
def session(cfg, sid, entries, subagents=None):
    jl(os.path.join(cfg, "projects", "-repo-fixture", sid + ".jsonl"), entries)
    for name, ents in (subagents or {}).items():
        jl(os.path.join(cfg, "projects", "-repo-fixture", sid, "subagents", name + ".jsonl"), ents)
KN = wl.default_knobs()
def run(csvp, cfg=None, knobs=None):
    k = dict(KN); k.update(knobs or {})
    return wl.price(csvp, "2026-11-26", k, cfg or os.path.join(T, "no-cfg"), PRICES, host="box-fixture")
def usd(out, pid):
    return out["patterns"][pid]["usd"]
D = "2026-11-26T"

# W1: one row of each CSV pattern; transcripts for session S1.
W1_ROWS = [
    row(D + "10:00:00Z", sid="s1-fixture", ticket="BH-1", fp="fp-a", cost="1.00"),
    row(D + "10:30:00Z", sid="s1b-fixture", ticket="BH-1", fp="fp-a", cost="2.50"),
    row(D + "11:00:00Z", project="beta", stage="review", runner="codex", rc="1", cost="0.75",
        sid="codex-1", ticket="BH-2"),
    row(D + "12:00:00Z", project="gamma", rc="143", cost="4.00", sid="s4-fixture", ticket="BH-3",
        src="killed", note="sub_usd:1.2;context-kill:ceiling=500000:total=510000:tk=BH-3:fp=x"),
    row("2026-11-25T10:00:00Z", project="old", rc="1", cost="9.00", ticket="BH-9"),
]
cfg = cfgdir()
session(cfg, "s1-fixture", [
    asst(D + "10:00:00Z", "m1", inp=10, out=5, cw=1000),
    tool_result(D + "10:01:00Z", 40 * 1024 + 1),
    asst(D + "10:05:01Z", "m2", cw=2000),
], {"agent-a1": [asst(D + "10:02:00Z", "s1", inp=100, out=200, tools=("Read", "Grep"))]})
o = run(csvfile(W1_ROWS), cfg)
check("W1 status", o["status"], "ok")
check("W1 window", o["window"], {"from": "2026-11-26T00:00:00Z", "to": "2026-11-27T00:00:00Z"})
check("W1 rows_read (in-window rows)", o["source"]["rows_read"], 4)
check("W1 transcripts_read", o["source"]["transcripts_read"], 1)
check("W1 transcripts_missing", o["source"]["transcripts_missing"], 2)
check("W1 repeat_prompt usd", usd(o, "repeat_prompt"), 2.5)
check("W1 repeat_prompt top key", o["patterns"]["repeat_prompt"]["top"][0]["key"], "fp-a")
check("W1 repeat_prompt by_project", o["patterns"]["repeat_prompt"]["by_project"], {"alpha": {"execute": 2.5}})
check("W1 error_call usd (the kill row is an error row too)", usd(o, "error_call"), 4.75)
check("W1 error_call top", [(t["key"], t["usd"]) for t in o["patterns"]["error_call"]["top"]],
      [("BH-3|s4-fixture", 4.0), ("BH-2|codex-1", 0.75)])
check("W1 error_call by_project", o["patterns"]["error_call"]["by_project"],
      {"beta": {"review": 0.75}, "gamma": {"execute": 4.0}})
check("W1 ceiling_kill usd", usd(o, "ceiling_kill"), 4.0)
check("W1 ceiling_kill top key", o["patterns"]["ceiling_kill"]["top"][0]["key"], "BH-3|s4-fixture")
check("W1 cache_rewrite_idle usd (2000 x 5m write)", usd(o, "cache_rewrite_idle"), 0.025)
check("W1 cache_rewrite_idle by_project", o["patterns"]["cache_rewrite_idle"]["by_project"], {"alpha": {"execute": 0.025}})
check("W1 cache_rewrite_idle top key", o["patterns"]["cache_rewrite_idle"]["top"][0]["key"], "BH-1|s1-fixture")
check("W1 tool_result_oversize usd (40961/4 tok x 5m write)", usd(o, "tool_result_oversize"), round(40961 / 4.0 * 0.0000125, 6))
check("W1 tool_result_oversize is an estimate", o["patterns"]["tool_result_oversize"].get("estimate"), True)
check("W1 readonly_subagent_top usd", usd(o, "readonly_subagent_top"), 0.011)
check("W1 readonly_subagent_top top key", o["patterns"]["readonly_subagent_top"]["top"][0]["key"], "BH-1|s1-fixture")
check("W1 transcript rows_read", o["patterns"]["cache_rewrite_idle"]["rows_read"], 1)
check("W1 csv rows_read", o["patterns"]["error_call"]["rows_read"], 4)
check("W1 the overlap is stated", "overlap" in (o.get("overlap_note") or ""), True)
check("W1 the top model comes from the price table", o["top_model"]["models"], ["top-model-fixture"])

# W2: no repeat.
W2_ROWS = list(W1_ROWS)
W2_ROWS[1] = row(D + "10:30:00Z", sid="s1b-fixture", ticket="BH-1", fp="fp-b", cost="2.50")
o2 = run(csvfile(W2_ROWS), cfg)
check("W2 repeat_prompt usd 0", usd(o2, "repeat_prompt"), 0.0)
check("W2 repeat_prompt no top", o2["patterns"]["repeat_prompt"]["top"], [])
for pid in ("error_call", "ceiling_kill", "cache_rewrite_idle", "tool_result_oversize", "readonly_subagent_top"):
    check("W2 %s unchanged" % pid, usd(o2, pid), usd(o, pid))

# W9: no transcript on the box.
o9 = run(csvfile(W1_ROWS), cfgdir())
for pid in ("cache_rewrite_idle", "tool_result_oversize", "readonly_subagent_top"):
    p = o9["patterns"][pid]
    check("W9 %s status" % pid, p["status"], "n/a")
    check("W9 %s usd null" % pid, p["usd"], None)
    check("W9 %s unavailable" % pid, p.get("unavailable"),
          "n/a (0 of 3 in-window claude sessions have a transcript on box-fixture)")
check("W9 csv patterns still priced", usd(o9, "repeat_prompt"), 2.5)

# W6: repeat_prompt.
def rp(rows):
    return usd(run(csvfile(rows)), "repeat_prompt")
check("W6 YES 30 min later", rp([row(D + "10:00:00Z", fp="k", cost="1"), row(D + "10:30:00Z", fp="k", cost="2")]), 2.0)
check("W6 YES 59:59 later", rp([row(D + "10:00:00Z", fp="k", cost="1"), row(D + "10:59:59Z", fp="k", cost="2")]), 2.0)
check("W6 YES earlier row the day before", rp([row("2026-11-25T23:30:00Z", fp="k", cost="1"), row(D + "00:10:00Z", fp="k", cost="3")]), 3.0)
check("W6 NO 61 min later", rp([row(D + "10:00:00Z", fp="k", cost="1"), row(D + "11:01:00Z", fp="k", cost="2")]), 0.0)
check("W6 NO empty fp twice", rp([row(D + "10:00:00Z", fp="", cost="1"), row(D + "10:10:00Z", fp="", cost="2")]), 0.0)
check("W6 NO an earlier refused row", rp([row(D + "10:00:00Z", fp="k", src="refused", cost="0"), row(D + "10:10:00Z", fp="k", cost="2")]), 0.0)
check("W6 NO an earlier unbilled row", rp([row(D + "10:00:00Z", fp="k", src="unbilled", cost="1"), row(D + "10:10:00Z", fp="k", cost="2")]), 0.0)
check("W6 NO a refused repeat", rp([row(D + "10:00:00Z", fp="k", cost="1"), row(D + "10:10:00Z", fp="k", src="settled", cost="2")]), 0.0)
check("W6 NO different fp", rp([row(D + "10:00:00Z", fp="k1", cost="1"), row(D + "10:10:00Z", fp="k2", cost="2")]), 0.0)
check("W6 NO first call", rp([row(D + "10:00:00Z", fp="k", cost="1")]), 0.0)
check("W6 NO both rows the day before", rp([row("2026-11-25T23:00:00Z", fp="k", cost="1"), row("2026-11-25T23:30:00Z", fp="k", cost="2")]), 0.0)
check("W6 the window is a knob", usd(run(csvfile([row(D + "10:00:00Z", fp="k", cost="1"), row(D + "10:30:00Z", fp="k", cost="2")]),
                                          knobs={"WASTE_REPEAT_WINDOW_S": 600}), "repeat_prompt"), 0.0)

# W10: error_call.
def ec(rc, cost):
    return usd(run(csvfile([row(D + "10:00:00Z", rc=rc, cost=cost)])), "error_call")
for rc, cost, want in [("1", "0.50", 0.5), ("143", "2", 2.0), ("124", "1", 1.0),
                       ("0", "3", 0.0), ("", "3", 0.0), ("1", "0", 0.0), ("1", "", 0.0), ("x", "3", 0.0)]:
    check("W10 error_call rc=%r cost=%r" % (rc, cost), ec(rc, cost), want)

# W11: ceiling_kill.
for note, want in [("context-kill:ceiling=1:total=2", True), ("sub_usd:1.2;context-kill:ceiling=1", True),
                   ("x.context-kill:ceiling=1", True), ("cliff-avoided:ceiling=1:total=2", False),
                   ("no-context-kill", False), ("context-killer:x", False), ("", False), (None, False)]:
    check("W11 is_ceiling_kill(%r)" % note, wl.is_ceiling_kill(note), want)
check("W11 a cliff-avoided row is no kill", usd(run(csvfile([row(D + "10:00:00Z", rc="143", cost="2", src="killed",
      note="cliff-avoided:ceiling=1:total=2")])), "ceiling_kill"), 0.0)

# W12: the transcript tables. One claude row per session.
def tx(entries, subagents=None, knobs=None):
    c = cfgdir()
    session(c, "sx-fixture", entries, subagents)
    return run(csvfile([row(D + "10:00:00Z", sid="sx-fixture", ticket="BH-7")]), c, knobs)
def cr(gap_s, cw, ttl):
    import datetime
    t0 = datetime.datetime(2026, 11, 26, 9, 0, 0)
    t1 = t0 + datetime.timedelta(seconds=gap_s)
    f = lambda t: t.strftime("%Y-%m-%dT%H:%M:%SZ")
    return usd(tx([asst(f(t0), "c1", cw=10, ttl=ttl), asst(f(t1), "c2", cw=cw, ttl=ttl)]), "cache_rewrite_idle")
check("W12 cache YES gap 301 s, 5m", cr(301, 1000, "5m"), 0.0125)
check("W12 cache YES gap 3601 s, 1h (priced at 2x prompt)", cr(3601, 1000, "1h"), 0.02)
check("W12 cache NO gap 299 s", cr(299, 1000, "5m"), 0.0)
check("W12 cache NO gap 1000 s on a 1h session", cr(1000, 1000, "1h"), 0.0)
check("W12 cache NO gap 400 s with 0 write tokens", cr(400, 0, "5m"), 0.0)
check("W12 cache NO the first entry of a file",
      usd(tx([asst(D + "09:00:00Z", "c1", cw=5000)]), "cache_rewrite_idle"), 0.0)
check("W12 cache NO one response repeated per content block",
      usd(tx([asst(D + "09:00:00Z", "c1", cw=10), asst(D + "09:00:00Z", "c1", cw=10)]), "cache_rewrite_idle"), 0.0)
def tr(entries):
    return usd(tx([asst(D + "09:00:00Z", "t1")] + entries), "tool_result_oversize")
check("W12 tool result YES 40 KB + 1 byte", tr([tool_result(D + "09:01:00Z", 40 * 1024 + 1)]), round(40961 / 4.0 * 0.0000125, 6))
check("W12 tool result YES 200 KB", tr([tool_result(D + "09:01:00Z", 200 * 1024)]), round(200 * 1024 / 4.0 * 0.0000125, 6))
check("W12 tool result NO exactly 40 KB", tr([tool_result(D + "09:01:00Z", 40 * 1024)]), 0.0)
check("W12 tool result NO 39 KB", tr([tool_result(D + "09:01:00Z", 39 * 1024)]), 0.0)
check("W12 tool result NO a 100 KB text block", tr([text_user(D + "09:01:00Z", 100 * 1024)]), 0.0)
check("W12 tool result size is a knob", usd(tx([asst(D + "09:00:00Z", "t1"), tool_result(D + "09:01:00Z", 39 * 1024)],
      knobs={"WASTE_TOOL_RESULT_MAX_KB": 10}), "tool_result_oversize"), round(39 * 1024 / 4.0 * 0.0000125, 6))
def ro(sub_entries, main_tools=()):
    return usd(tx([asst(D + "09:00:00Z", "r0", tools=main_tools)], {"agent-x": sub_entries}), "readonly_subagent_top")
check("W12 readonly YES top model, Read+Grep",
      ro([asst(D + "09:01:00Z", "r1", inp=100, out=200, tools=("Read", "Grep"))]), 0.011)
check("W12 readonly NO top model with one Bash",
      ro([asst(D + "09:01:00Z", "r1", inp=100, out=200, tools=("Read", "Bash"))]), 0.0)
check("W12 readonly NO a cheaper model, Read only",
      ro([asst(D + "09:01:00Z", "r1", model="mid-model-fixture", inp=100, out=200, tools=("Read",))]), 0.0)
check("W12 readonly NO top model, 0 tool uses",
      ro([asst(D + "09:01:00Z", "r1", inp=100, out=200)]), 0.0)
check("W12 readonly NO a main-session file",
      usd(tx([asst(D + "09:00:00Z", "r0", inp=100, out=200, tools=("Read",))]), "readonly_subagent_top"), 0.0)
check("W12 readonly NO one turn on the top model, one on a cheaper one",
      ro([asst(D + "09:01:00Z", "r1", inp=100, out=200, tools=("Read",)),
          asst(D + "09:02:00Z", "r2", model="mid-model-fixture", inp=100, out=200, tools=("Grep",))]), 0.0)

# W12 the in-window rule: a session whose rows are all the day before is not read.
c = cfgdir()
session(c, "old-fixture", [asst(D + "09:00:00Z", "o1"), asst(D + "10:00:00Z", "o2", cw=1000)])
o = run(csvfile([row("2026-11-25T10:00:00Z", sid="old-fixture")]), c)
check("W12 an out-of-window session is not read", o["patterns"]["cache_rewrite_idle"]["status"], "n/a")

# W18 (core): the transcript cap is reported, newest sessions first.
c = cfgdir()
session(c, "new-fixture", [asst(D + "09:00:00Z", "n1"), asst(D + "09:10:00Z", "n2", cw=1000)])
session(c, "older-fixture", [asst(D + "09:00:00Z", "q1"), asst(D + "09:10:00Z", "q2", cw=4000)])
o = run(csvfile([row(D + "08:00:00Z", sid="older-fixture"), row(D + "11:00:00Z", sid="new-fixture")]), c,
        {"WASTE_TRANSCRIPT_MAX": 1})
check("W18 the cap reads the newest session", usd(o, "cache_rewrite_idle"), 0.0125)
check("W18 the cap is reported", o["source"]["sessions_capped"], 1)
check("W18 the cap makes the pattern incomplete", o["patterns"]["cache_rewrite_idle"].get("incomplete"), True)

# Source errors.
for name, p in [("no header", csvfile(["2026-11-26T10:00:00Z,box,alpha"], hdr="2026-11-26T09:00:00Z,box,beta")),
                ("no guard_fp", csvfile([], hdr=HDR.replace(",guard_fp", ""))),
                ("absent", os.path.join(T, "nope.csv"))]:
    try:
        run(p)
        check("source error %s raises" % name, "no raise", "SourceError")
    except wl.SourceError as exc:
        check("source error %s raises" % name, bool(str(exc)), True)
print("PY %d %d" % (P, F))
PY
)
printf '%s\n' "$PYOUT" | grep '^FAIL' || true
PYP=$(printf '%s\n' "$PYOUT" | awk '/^PY /{print $2}'); PYF=$(printf '%s\n' "$PYOUT" | awk '/^PY /{print $3}')
if [ -z "$PYP" ]; then bad "the python cases did not finish: $PYOUT"; else PASS=$((PASS+PYP)); FAIL=$((FAIL+PYF)); fi

# ── the wrapper, driven ──────────────────────────────────────────────────────
# lane <harness> <args...>: bin/waste-lane.sh from the repo with a scratch root.
# No jobs client under the scratch root, so no settings or flags request leaves
# the box; the registry is this lane's row alone; the price table and
# transcripts are fixtures.
REGF="$T/lanes.json"
jq -n --slurpfile l "$DIR/catalog/lanes.d/waste-lane.json" '{lanes: $l}' > "$REGF"
lane() {
  local h="$1"; shift
  HARNESS="$h" LANE_REGISTRY="$REGF" CLAUDE_CONFIG_DIR="$h/cfg" WASTE_PRICES_FILE="$PRICES" WASTE_HOST=box-fixture \
    "$DIR/bin/waste-lane.sh" "$@"
}
mkroot() { mkdir -p "$1/logs" "$1/flags" "$1/state/cost" "$1/cfg/projects/-repo-fixture"; }
row() { # row <ts> <project> <stage> <runner> <rc> <cost> <sid> <src> <ticket> <note> <fp>
  printf '%s,box-fixture,%s,%s,%s,m,%s,10,1,1,0,0,%s,subscription,afp,acct,%s,%s,,%s,,,,%s,,%s\n' "$@"; }

echo "--- W1. the wrapper writes the priced day"
H="$T/w1"; mkroot "$H"
{ echo "$HDR"
  row "${DAY}T10:00:00Z" alpha execute claude 0 1.00 s1-fixture transcript BH-1 "" fp-a
  row "${DAY}T10:30:00Z" alpha execute claude 0 2.50 s1b-fixture transcript BH-1 "" fp-a
  row "${DAY}T11:00:00Z" beta review codex 1 0.75 codex-1 transcript BH-2 "" ""
} > "$H/state/cost/fleet-cost.csv"
lane "$H" --date "$DAY" > "$H/out" 2> "$H/err"; RC=$?
eq "W1 rc" "$RC" 0
WF="$H/state/waste/$DAY.json"
[ -s "$WF" ] && ok || bad "W1 $WF must be written: $(cat "$H/err")"
eq "W1 date" "$(jq -r .date "$WF" 2>/dev/null)" "$DAY"
eq "W1 repeat_prompt usd" "$(jq -r .patterns.repeat_prompt.usd "$WF" 2>/dev/null)" 2.5
eq "W1 repeat_prompt top key" "$(jq -r '.patterns.repeat_prompt.top[0].key' "$WF" 2>/dev/null)" fp-a
eq "W1 error_call by project and stage" "$(jq -c .patterns.error_call.by_project "$WF" 2>/dev/null)" '{"beta":{"review":0.75}}'
eq "W1 rows_read" "$(jq -r .source.rows_read "$WF" 2>/dev/null)" 3
eq "W1 the knobs used" "$(jq -r .knobs.WASTE_TOP_N "$WF" 2>/dev/null)" 3
eq "W1 no tmp file left" "$(find "$H/state/waste" -name '*.tmp' | wc -l)" 0
grep -q "^.*\[waste-lane\] $DAY: rows_read=3 transcripts_read=0 .*repeat_prompt=2.50 .*deleted=0$" "$H/logs/waste-lane.log" 2>/dev/null \
  && ok || bad "W1 one log line: $(cat "$H/logs/waste-lane.log" 2>/dev/null)"
eq "W1 one log line only" "$(wc -l < "$H/logs/waste-lane.log")" 1

echo "--- W3. no header: rc 1, no file, one alert a day"
H="$T/w3"; mkroot "$H"
row "${DAY}T10:00:00Z" alpha execute claude 0 1.00 s fixture BH-1 "" fp > "$H/state/cost/fleet-cost.csv"
lane "$H" --date "$DAY" > /dev/null 2> "$H/err"; RC=$?
eq "W3 rc" "$RC" 1
eq "W3 no file" "$(find "$H/state" -path "$H/state/waste/*" -name '*.json*' | wc -l)" 0
grep -q "\[waste-lane\] $DAY: source unreadable: " "$H/logs/waste-lane.log" 2>/dev/null \
  && ok || bad "W3 the log line: $(cat "$H/logs/waste-lane.log" 2>/dev/null)"
lane "$H" --date "$DAY" > /dev/null 2>&1; RC=$?
eq "W3b second run rc" "$RC" 1
eq "W3b one alert line for two runs" "$(grep -c 'waste lane source unreadable' "$H/logs/ALERTS.log" 2>/dev/null)" 1
: > "$H/state/cost/fleet-cost.csv"
lane "$H" --date "$DAY" > /dev/null 2>&1; RC=$?
eq "W3 an empty file rc" "$RC" 1
eq "W3 an empty file writes no file" "$(find "$H/state" -path "$H/state/waste/*" -name '*.json*' | wc -l)" 0

echo "--- W4/W5. a missing column, a missing file"
H="$T/w4"; mkroot "$H"
echo "${HDR%,guard_fp}" > "$H/state/cost/fleet-cost.csv"
lane "$H" --date "$DAY" > /dev/null 2>&1; RC=$?
eq "W4 rc" "$RC" 1
eq "W4 no file" "$(find "$H/state" -path "$H/state/waste/*" -name '*.json*' | wc -l)" 0
H="$T/w5"; mkroot "$H"
lane "$H" --date "$DAY" > /dev/null 2>&1; RC=$?
eq "W5 rc" "$RC" 1
eq "W5 no file" "$(find "$H/state" -path "$H/state/waste/*" -name '*.json*' | wc -l)" 0
H="$T/w5b"; mkroot "$H"; echo "$HDR" > "$T/w5b-elsewhere.csv"
lane "$H" --date "$DAY" --csv "$T/w5b-elsewhere.csv" > /dev/null 2>&1; RC=$?
eq "W5 --csv names the source" "$RC" 0

echo "--- W7. the off switch stops the run before any read"
H="$T/w7"; mkroot "$H"; mkdir -p "$H/stub"
echo "$HDR" > "$H/state/cost/fleet-cost.csv"
touch "$H/flags/lane-off-waste-lane"
printf '#!/bin/bash\necho "$*" >> "%s/python-calls"\nexit 0\n' "$H" > "$H/stub/python3"; chmod +x "$H/stub/python3"
PATH="$H/stub:$PATH" lane "$H" --date "$DAY" > /dev/null 2>&1; RC=$?
eq "W7 rc" "$RC" 0
eq "W7 no file" "$(find "$H/state" -path "$H/state/waste/*" -name '*.json*' | wc -l)" 0
[ -s "$H/python-calls" ] && bad "W7 python3 ran: $(cat "$H/python-calls")" || ok
[ -s "$H/logs/waste-lane.log" ] && bad "W7 the lane logged a run: $(cat "$H/logs/waste-lane.log")" || ok
rm -f "$H/flags/lane-off-waste-lane"
PATH="$H/stub:$PATH" lane "$H" --date "$DAY" > /dev/null 2>&1
[ -s "$H/python-calls" ] && ok || bad "W7 control: with the switch off the stub must see the call"

echo "--- W8. a header-only CSV"
H="$T/w8"; mkroot "$H"
echo "$HDR" > "$H/state/cost/fleet-cost.csv"
lane "$H" --date "$DAY" > /dev/null 2>&1; RC=$?
eq "W8 rc" "$RC" 0
WF="$H/state/waste/$DAY.json"
for p in repeat_prompt error_call ceiling_kill; do
  eq "W8 $p usd is 0, not null" "$(jq -r ".patterns.$p.usd == 0" "$WF" 2>/dev/null)" true
  eq "W8 $p rows_read" "$(jq -r ".patterns.$p.rows_read" "$WF" 2>/dev/null)" 0
done
eq "W8 transcript pattern n/a" "$(jq -r .patterns.cache_rewrite_idle.status "$WF" 2>/dev/null)" n/a

echo "--- W13/W14. retention and --dry-run"
H="$T/w13"; mkroot "$H"; mkdir -p "$H/state/waste"
echo "$HDR" > "$H/state/cost/fleet-cost.csv"
OLD=$(date -u -d "$DAY - 91 days" +%F); KEEP=$(date -u -d "$DAY - 89 days" +%F)
echo '{}' > "$H/state/waste/$OLD.json"; echo '{}' > "$H/state/waste/$KEEP.json"
echo keep > "$H/state/waste/notes.txt"
lane "$H" --date "$DAY" --dry-run > "$H/out" 2>&1; RC=$?
eq "W14 rc" "$RC" 0
[ -e "$H/state/waste/$DAY.json" ] && bad "W14 --dry-run wrote the file" || ok
[ -e "$H/state/waste/$OLD.json" ] && ok || bad "W14 --dry-run deleted $OLD"
grep -q "would delete .*$OLD.json" "$H/out" && ok || bad "W14 --dry-run names the delete: $(cat "$H/out")"
grep -q '"date": "'"$DAY"'"' "$H/out" && ok || bad "W14 --dry-run prints the JSON"
[ -s "$H/logs/waste-lane.log" ] && bad "W14 --dry-run wrote a log line" || ok
lane "$H" --date "$DAY" > /dev/null 2>&1; RC=$?
eq "W13 rc" "$RC" 0
[ -e "$H/state/waste/$OLD.json" ] && bad "W13 the 91-day-old file must go" || ok
[ -e "$H/state/waste/$KEEP.json" ] && ok || bad "W13 the 89-day-old file must stay"
[ -e "$H/state/waste/$DAY.json" ] && ok || bad "W13 today's file must stay"
[ -e "$H/state/waste/notes.txt" ] && ok || bad "W13 a file without a date name must stay"
grep -q "deleted=1$" "$H/logs/waste-lane.log" && ok || bad "W13 the log line counts the delete: $(cat "$H/logs/waste-lane.log")"

echo "--- W18. knobs: an operator row, row over env, a bad value"
H="$T/w18"; mkroot "$H"
{ echo "$HDR"
  row "${DAY}T10:00:00Z" alpha execute codex 1 1.00 a fixture BH-1 "" ""
  row "${DAY}T10:01:00Z" alpha execute codex 1 2.00 b fixture BH-2 "" ""
} > "$H/state/cost/fleet-cost.csv"
FETCHED=1764115200  # a fixed stamp: with no jobs client the cache is read at any age
printf '{"fetched_at":%s,"values":{"lane.waste-lane.waste_top_n":"1"}}\n' "$FETCHED" > "$H/state/settings-cache.json"
lane "$H" --date "$DAY" > /dev/null 2>&1
WF="$H/state/waste/$DAY.json"
eq "W18 the row sets WASTE_TOP_N" "$(jq -r .knobs.WASTE_TOP_N "$WF" 2>/dev/null)" 1
eq "W18 the row cuts top" "$(jq -r '.patterns.error_call.top | length' "$WF" 2>/dev/null)" 1
WASTE_TOP_N=2 lane "$H" --date "$DAY" > /dev/null 2>&1
eq "W18 the row wins over the env" "$(jq -r '.patterns.error_call.top | length' "$WF" 2>/dev/null)" 1
rm -f "$H/state/settings-cache.json"
WASTE_TOP_N=2 lane "$H" --date "$DAY" > /dev/null 2>&1
eq "W18 no row: the env is read" "$(jq -r '.patterns.error_call.top | length' "$WF" 2>/dev/null)" 2
WASTE_KEEP_DAYS=abc lane "$H" --date "$DAY" > /dev/null 2>&1
eq "W18 a bad value falls back" "$(jq -r .knobs.WASTE_KEEP_DAYS "$WF" 2>/dev/null)" 90
grep -q "WASTE_KEEP_DAYS='abc' is not a number — using 90" "$H/logs/waste-lane.log" \
  && ok || bad "W18 the fallback is logged: $(cat "$H/logs/waste-lane.log")"

echo "--- W15. every lane knob has a seed row with the same default"
SQL=$(ls "$DIR"/worker/jobs/schema.d/*-bh-10462-waste-lane-knobs.sql 2>/dev/null | head -1)
[ -r "$SQL" ] && ok || bad "W15 the knob seed file is missing"
NK=0
while IFS=$'\t' read -r K V; do
  NK=$((NK+1))
  KEY="lane.waste-lane.$(printf '%s' "$K" | tr '[:upper:]' '[:lower:]')"
  grep -q "('$KEY','$V'," "$SQL" 2>/dev/null && ok || bad "W15 no seed row ('$KEY','$V',...) in $SQL"
  grep -q "$K" "$DIR/bin/waste-lane.sh" "$DIR/bin/waste_lane.py" "$DIR/bin/dora_waste.py" && ok || bad "W15 $K is read by no code"
done < <(jq -r '.knobs[] | select(.settable != false) | [.env, (.default|tostring)] | @tsv' "$DIR/catalog/lanes.d/waste-lane.json")
[ "$NK" -ge 10 ] && ok || bad "W15 expected at least 10 knobs, saw $NK"

echo "--- W16. no model call"
for f in bin/waste-lane.sh bin/waste_lane.py bin/dora_waste.py; do
  S=$(grep -nE 'agent-call|claude +-p|api\.anthropic|import anthropic|curl |openrouter' "$DIR/$f")
  [ -z "$S" ] && ok || bad "W16 $f reaches a model: $S"
done

echo "--- W17. this ticket's commits touch no route, effort or cap file"
ticket_files() {
  local c
  # pr-scoped: ok — the subject is this ticket's own commits; empty after merge, then skipped
  c=$(git -C "$DIR" log --format=%H --grep='BH-10462' origin/main..HEAD 2>/dev/null)
  [ -z "$c" ] && return 0
  printf '%s\n' "$c" | while read -r h; do git -C "$DIR" show --name-only --format= "$h"; done | sort -u
}
TF=$(ticket_files)
if [ -z "$TF" ]; then
  echo "W17 skip: no BH-10462 commit in origin/main..HEAD (merged, or not built yet)"; ok
else
  S=$(grep -E 'session-profile|model-routes|model_routes|cost-caps' <<<"$TF")
  [ -z "$S" ] && ok || bad "W17 the ticket touches: $S"
fi

echo "waste-lane: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
