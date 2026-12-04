#!/bin/bash
# tests/dora-digest-terms.bh-11369-test.sh — the DORA digest's terms block
# (BH-11369, Part 3 of BH-10209): per project, week against week, merged PRs,
# build jobs per merged PR, model calls per job, tokens per call and USD per
# PR, plus a second USD per PR at the model prices of a fixed date.
#
#   P1-P6  bin/dora_terms.py price_at: the rates of a model at a date.
#   T1     hand-counted figures for one project (jobs, calls, tokens, USD).
#   T2     the four terms multiply back to USD per PR within 1%.
#   T3     the window edge: 1 s before the cur start is prior, 1 s after is cur.
#   T4     a model with no price at the date: that project's constant figure
#          is n/a and names the model; a project with all prices has a number.
#   T5     a row with cost and 0 tokens keeps its recorded cost.
#   T6     0 merged: every per-PR figure is n/a, never $0.00.
#   T7     a header without job_id: status error; no file: status absent.
#   T8     a conductor log that starts inside the prior window: prior merged n/a.
#   T9     a bad price date or a capped audit read: constant figure n/a only.
#   T10    the text lines: 1 fleet line + at most max_rows project lines.
#   W1-W4  bin/dora-digest.sh DRIVEN on a scratch root with a stub worker.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/day-boundary.sh" || exit 1
clear_boundary 86400 60 || exit 1
# TEST-CHANGE BH-6052: W1-W4 read today's UTC date (the digest's file name);
# the guard above keeps the run inside one UTC day.
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: expected '$3', got '$2'"; fi; }
command -v jq >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 || { echo "jq/python3 missing — skipping"; exit 0; }
[ -r "$DIR/bin/dora_terms.py" ] || { echo "FAIL: bin/dora_terms.py is missing"; echo "dora-digest-terms.bh-11369: 0 passed, 1 failed"; exit 1; }

PYOUT=$(python3 - "$DIR/bin" "$T" <<'PY'
import json, os, sys
sys.path.insert(0, sys.argv[1])
T = sys.argv[2]
import dora_terms as dt
P = F = 0
def check(name, got, want):
    global P, F
    if got == want:
        P += 1
    else:
        F += 1
        print("FAIL: %s: expected %r, got %r" % (name, want, got))
def near(name, got, want, rel=0.01):
    global P, F
    if got is not None and want and abs(got - want) <= rel * abs(want):
        P += 1
    else:
        F += 1
        print("FAIL: %s: expected %r within %g, got %r" % (name, want, rel, got))

R1 = {"prompt": 1e-6, "completion": 5e-6, "cache_read": 1e-7, "cache_write": 1.25e-6}
R2 = {"prompt": 2e-6, "completion": 1e-5, "cache_read": 2e-7, "cache_write": 2.5e-6}
R3 = {"prompt": 3e-6, "completion": 1.5e-5, "cache_read": 3e-7, "cache_write": 3.75e-6}
def arow(m, v, old, new, eff):
    return {"kind": "model", "key": m, "version": v, "old": old, "new": new,
            "source": "fixture", "effective_at": eff}
def rates(r):
    return None if r is None else {k: r[k] for k in ("prompt", "completion", "cache_read", "cache_write")}

# ── P1-P6: price_at ──────────────────────────────────────────────────────────
AUD = [arow("m-a-fixture", 3, R1, R2, "2026-11-20T08:00:00.000Z"),
       arow("m-a-fixture", 2, R3, R1, "2026-11-10T08:00:00Z")]
r, rule = dt.price_at("m-a-fixture", "2026-11-16", AUD, {})
check("P1 v2 new rates at 2026-11-16", (rates(r), rule), (R1, "audit-new"))
r, rule = dt.price_at("m-a-fixture", "2026-11-25", AUD, {})
check("P2 v3 new rates at 2026-11-25", (rates(r), rule), (R2, "audit-new"))
EDGE = [arow("m-e-fixture", 2, R3, R1, "2026-11-16T23:59:59Z")]
check("P3 eff at 23:59:59 of the date is in force", rates(dt.price_at("m-e-fixture", "2026-11-16", EDGE, {})[0]), R1)
EDGE2 = [arow("m-e-fixture", 2, R3, R1, "2026-11-17T00:00:00Z")]
r, rule = dt.price_at("m-e-fixture", "2026-11-16", EDGE2, {})
check("P3 eff 1 s after the date: the old rates (rule 2)", (rates(r), rule), (R3, "audit-old"))
r, rule = dt.price_at("m-n-fixture", "2026-11-16", [arow("m-n-fixture", 1, None, R1, "2026-11-20T00:00:00Z")], {"m-n-fixture": R2})
check("P4 only v1 (old null) after the date: no price", r, None)
r, rule = dt.price_at("m-c-fixture", "2026-11-16", AUD, {"m-c-fixture": dict(R2)})
check("P5 no audit row, current row without effective_at: current", (rates(r), rule), (R2, "current"))
r, rule = dt.price_at("m-c-fixture", "2026-11-16", AUD, {"m-c-fixture": dict(R2, effective_at="2026-11-17T00:00:00Z")})
check("P5 current row effective after the date: no price", r, None)
r, rule = dt.price_at("m-c-fixture", "2026-11-16", AUD, {"m-c-fixture": dict(R2, effective_at="2026-11-16T10:00:00Z")})
check("P5 current row effective before the date: current", rates(r), R2)
check("P6 a model in neither source: no price", dt.price_at("m-z-fixture", "2026-11-16", AUD, {"m-a-fixture": R1})[0], None)
check("P6 an audit row of another kind is not a model price",
      dt.price_at("m-k-fixture", "2026-11-16", [dict(arow("m-k-fixture", 1, None, R1, "2026-11-01T00:00:00Z"), kind="slug")], {})[0], None)

# ── fixtures for the block ───────────────────────────────────────────────────
HDR = ("ts,host,project,stage,runner,model,rc,duration_s,input_toks,output_toks,cache_read,"
       "cache_write,cost_usd,billing_mode,auth_fp,auth_account,session_id,row_source,result_usd,"
       "ticket,job_id,pr,run_id,note,lane_id,guard_fp")
def row(ts, p, model, i, o, cr, cw, c, job):
    return ("%s,box,%s,execute,claude,%s,0,10,%s,%s,%s,%s,%s,subscription,fp,acct,sid,transcript,"
            ",,%s,,,,,") % (ts, p, model, i, o, cr, cw, c, job)
def write(name, lines, hdr=HDR):
    p = os.path.join(T, name)
    with open(p, "w") as fh:
        fh.write(hdr + "\n" + "".join(l + "\n" for l in lines))
    return p
def mclog(name, lines):
    p = os.path.join(T, name)
    with open(p, "w") as fh:
        fh.write("".join(l + "\n" for l in lines))
    return p

U = "2026-11-26T12:00:00Z"   # cur = [11-19T12:00, U], prior = [11-12T12:00, 11-19T12:00)
CUR, PRI = "2026-11-25T08:00:00Z", "2026-11-15T08:00:00Z"
RP = {"Org/alpha": "alpha", "Org/beta": "beta", "Org/gamma": "gamma"}
AUDIT = {"status": "ok", "rows": [arow("m-a-fixture", 1, None, R1, "2026-11-01T00:00:00Z"),
                                  arow("m-a-fixture", 2, R1, R2, "2026-11-20T00:00:00Z")],
         "limit": 200, "reason": None}
PRICES = {"status": "ok", "per_token": {"m-a-fixture": dict(R2, version=2, effective_at="2026-11-20T00:00:00Z")},
          "path": "fixture"}
LOG = mclog("mc.log", [
    "2026-11-01 00:00:00Z conductor tick",
    "2026-11-25 08:00:00Z MERGED Org/alpha#1 by queue",
    "2026-11-25 09:00:00Z MERGED Org/alpha#2 by queue",
    "2026-11-25 10:00:00Z MERGED Org/alpha#3 by queue",
    "2026-11-25 11:00:00Z MERGED Org/alpha#4 by queue",
    "2026-11-25 11:05:00Z MERGED Org/alpha#4 by queue",
    "2026-11-15 08:00:00Z MERGED Org/alpha#5 by queue",
    "2026-11-15 09:00:00Z MERGED Org/alpha#6 by queue",
    "2026-11-24 09:00:00Z MERGED Org/beta#7 by queue",
    "2026-11-05 09:00:00Z MERGED Org/alpha#99 by queue",
])
alpha_cur = ([row(CUR, "alpha", "m-a-fixture", 1000, 200, 5000, 300, "0.50", "J1")] * 4
             + [row(CUR, "alpha", "m-a-fixture", 1000, 200, 5000, 300, "0.50", "J2")] * 4
             + [row(CUR, "alpha", "m-a-fixture", 1000, 200, 5000, 300, "0.50", "")]
             + [row(CUR, "alpha", "m-a-fixture", 1000, 200, 5000, 300, "0.50", "-")])
alpha_pri = [row(PRI, "alpha", "m-a-fixture", 2000, 100, 0, 0, "1.00", "J9"),
             row(PRI, "alpha", "m-a-fixture", 2000, 100, 0, 0, "1.00", "J9"),
             row(PRI, "alpha", "m-a-fixture", 2000, 100, 0, 0, "1.00", "J10")]
beta_cur = [row(CUR, "beta", "m-unknown-fixture", 100, 100, 0, 0, "0.30", "J3")]
old = [row("2026-11-01T08:00:00Z", "alpha", "m-a-fixture", 9, 9, 9, 9, "99", "J0")]
FC = write("fc.csv", alpha_cur + alpha_pri + beta_cur + old)
b = dt.block(FC, LOG, RP, U, 7, "2026-11-16", AUDIT, PRICES)

# ── T1: hand-counted figures ─────────────────────────────────────────────────
check("T1 status", b["status"], "ok")
check("T1 windows", (b["cur"], b["prior"]),
      ({"since": "2026-11-19T12:00:00Z", "until": U}, {"since": "2026-11-12T12:00:00Z", "until": "2026-11-19T12:00:00Z"}))  # determinism: ok the prior window end computed from the pinned U, not a deadline
a = b["projects"]["alpha"]["cur"]
check("T1 alpha merged (4 distinct, #4 twice)", a["merged"], 4)
check("T1 alpha calls (every row, with or without a job id)", a["calls"], 10)
check("T1 alpha jobs ('' and '-' are not a job id)", a["jobs"], 2)
check("T1 alpha jobs_per_pr", a["jobs_per_pr"], 0.5)
check("T1 alpha calls_per_job", a["calls_per_job"], 5.0)
check("T1 alpha tokens_per_call", a["tokens_per_call"],
      {"input": 1000.0, "output": 200.0, "cache_read": 5000.0, "cache_write": 300.0, "total": 6500.0})
check("T1 alpha usd", a["usd"], 5.0)
check("T1 alpha usd_per_pr", a["usd_per_pr"], 1.25)
near("T1 alpha usd_per_pr_at_date (v1 rates)", a["usd_per_pr_at_date"], 10 * 0.002875 / 4, rel=1e-6)
p = b["projects"]["alpha"]["prior"]
check("T1 alpha prior", (p["merged"], p["calls"], p["jobs"], p["jobs_per_pr"], p["calls_per_job"], p["usd_per_pr"]),
      (2, 3, 2, 1.0, 1.5, 1.5))
check("T1 the 3-week-old row and merge are in no window", b["fleet"]["cur"]["calls"] + b["fleet"]["prior"]["calls"], 14)
check("T1 fleet cur merged", b["fleet"]["cur"]["merged"], 5)
check("T1 every figure group names its source", all("source" in b[k] for k in ("fleet",)) and
      set(b["source"]) >= {"fleet_cost", "merges", "prices"}, True)
check("T1 source fleet_cost columns", b["source"]["fleet_cost"]["columns"],
      ["ts", "project", "model", "input_toks", "output_toks", "cache_read", "cache_write", "cost_usd", "job_id"])

# ── T2: the identity ─────────────────────────────────────────────────────────
for name, g in (("alpha cur", a), ("alpha prior", p), ("fleet cur", b["fleet"]["cur"])):
    prod = g["jobs_per_pr"] * g["calls_per_job"] * g["tokens_per_call"]["total"] * g["usd_per_mtok"] / 1e6
    near("T2 %s product = usd_per_pr" % name, prod, g["usd_per_pr"])

# ── T3: the window edge ──────────────────────────────────────────────────────
fc3 = write("t3.csv", [row("2026-11-19T11:59:59Z", "alpha", "m-a-fixture", 1, 0, 0, 0, "1", "JA"),
                       row("2026-11-19T12:00:01Z", "alpha", "m-a-fixture", 1, 0, 0, 0, "2", "JB")])
b3 = dt.block(fc3, LOG, RP, U, 7, "2026-11-16", AUDIT, PRICES)
check("T3 1 s before the cur start is prior", b3["projects"]["alpha"]["prior"]["usd"], 1.0)
check("T3 1 s after the cur start is cur", b3["projects"]["alpha"]["cur"]["usd"], 2.0)

# ── T4: unpriced model ───────────────────────────────────────────────────────
be = b["projects"]["beta"]["cur"]
check("T4 beta constant figure n/a", be["usd_per_pr_at_date"], None)
check("T4 the reason names the model", "m-unknown-fixture" in (be["at_date_unavailable"] or ""), True)
check("T4 beta usd_per_pr still a number", be["usd_per_pr"], 0.3)
check("T4 alpha (all priced) has a number", isinstance(a["usd_per_pr_at_date"], float), True)
check("T4 fleet constant figure n/a (beta's row is in it)", b["fleet"]["cur"]["usd_per_pr_at_date"], None)

# ── T5: cost with no tokens ──────────────────────────────────────────────────
fc5 = write("t5.csv", [row(CUR, "alpha", "", 0, 0, 0, 0, "2.00", "JE"),
                       row(CUR, "alpha", "m-a-fixture", 1000, 0, 0, 0, "0.01", "JE")])
b5 = dt.block(fc5, LOG, RP, U, 7, "2026-11-16", AUDIT, PRICES)
g5 = b5["projects"]["alpha"]["cur"]
check("T5 kept_recorded_rows", g5["kept_recorded_rows"], 1)
near("T5 the kept row keeps its cost", g5["usd_at_date"], 2.0 + 1000 * 1e-6, rel=1e-9)

# ── T6: 0 merged ─────────────────────────────────────────────────────────────
fc6 = write("t6.csv", [row(CUR, "delta", "m-a-fixture", 10, 10, 0, 0, "1.00", "JD")])
b6 = dt.block(fc6, LOG, RP, U, 7, "2026-11-16", AUDIT, PRICES)
g6 = b6["projects"]["delta"]["cur"]
check("T6 merged is 0 (the log covers the window)", g6["merged"], 0)
check("T6 per-PR figures None", (g6["jobs_per_pr"], g6["usd_per_pr"], g6["usd_per_pr_at_date"]), (None, None, None))
dl = [l for l in dt.text_lines(b6, 5) if l.startswith("terms delta ")]
check("T6 one delta line", len(dl), 1)
check("T6 the line says n/a, never $0.00", ("$0.00" not in dl[0]) and "$/PR n/a" in dl[0], True)

# ── T7: header without job_id, and no file ───────────────────────────────────
fc7 = write("t7.csv", ["%s,alpha,m,1,1,0,0,1" % CUR], hdr="ts,project,model,input_toks,output_toks,cache_read,cache_write,cost_usd")
b7 = dt.block(fc7, LOG, RP, U, 7, "2026-11-16", AUDIT, PRICES)
check("T7 status error", b7["status"], "error")
check("T7 no figure", (b7["fleet"], b7["projects"]), (None, None))
check("T7 one line naming the column", dt.text_lines(b7, 5), ["terms: n/a (state/cost/fleet-cost.csv header lacks job_id)"])
b7b = dt.block(os.path.join(T, "nope.csv"), LOG, RP, U, 7, "2026-11-16", AUDIT, PRICES)
check("T7 no file: absent", b7b["status"], "absent")
check("T7 no file: one n/a line", dt.text_lines(b7b, 5), ["terms: n/a (source state/cost/fleet-cost.csv absent)"])

# ── T8: the conductor log starts inside the prior window ─────────────────────
LOG8 = mclog("mc8.log", ["2026-11-15 00:00:00Z conductor tick",
                         "2026-11-25 08:00:00Z MERGED Org/alpha#1 by queue"])
b8 = dt.block(FC, LOG8, RP, U, 7, "2026-11-16", AUDIT, PRICES)
g8 = b8["projects"]["alpha"]
check("T8 prior merged None", g8["prior"]["merged"], None)
check("T8 prior says where the log starts", "log starts 2026-11-15T00:00:00Z" in (g8["prior"]["merged_unavailable"] or ""), True)
check("T8 prior usd_per_pr None", g8["prior"]["usd_per_pr"], None)
check("T8 cur intact", g8["cur"]["merged"], 1)
b8b = dt.block(FC, os.path.join(T, "no.log"), RP, U, 7, "2026-11-16", AUDIT, PRICES)
check("T8 no log: merged None", b8b["projects"]["alpha"]["cur"]["merged"], None)

# ── T9: bad date, capped audit ───────────────────────────────────────────────
for d in ("2026-13-99", "off", ""):
    b9 = dt.block(FC, LOG, RP, U, 7, d, AUDIT, PRICES)
    g9 = b9["projects"]["alpha"]["cur"]
    check("T9 date %r: constant figure n/a" % d, g9["usd_per_pr_at_date"], None)
    check("T9 date %r: other figures intact" % d, g9["usd_per_pr"], 1.25)
    check("T9 date %r: reason" % d, "price date" in (b9["source"]["prices"]["unavailable"] or ""), True)
filler = [arow("m-f%d-fixture" % i, 1, None, R1, "2026-11-01T00:00:00Z") for i in range(198)]
cap = dt.load_audit_doc({"rows": AUDIT["rows"] + filler, "limit": 200})
b9c = dt.block(FC, LOG, RP, U, 7, "2026-11-16", cap, PRICES)
check("T9 200 rows of limit 200: capped, n/a", b9c["projects"]["alpha"]["cur"]["usd_per_pr_at_date"], None)
check("T9 capped reason", "capped" in (b9c["source"]["prices"]["unavailable"] or ""), True)
near_cap = dt.load_audit_doc({"rows": AUDIT["rows"] + filler[:197], "limit": 200})
b9n = dt.block(FC, LOG, RP, U, 7, "2026-11-16", near_cap, PRICES)
check("T9 199 rows is not capped", isinstance(b9n["projects"]["alpha"]["cur"]["usd_per_pr_at_date"], float), True)
b9e = dt.block(FC, LOG, RP, U, 7, "2026-11-16", {"status": "error", "rows": None, "limit": None, "reason": "http 500"}, PRICES)
check("T9 audit error: n/a", b9e["projects"]["alpha"]["cur"]["usd_per_pr_at_date"], None)
b9p = dt.block(FC, LOG, RP, U, 7, "2026-11-16", AUDIT, {"status": "error", "per_token": None, "path": "x"})
check("T9 prices file unreadable: n/a", b9p["projects"]["alpha"]["cur"]["usd_per_pr_at_date"], None)
check("T9 load_audit capped", dt.load_audit_doc({"rows": cap["rows"], "limit": 200})["status"], "capped")
check("T9 load_audit 199 ok", dt.load_audit_doc({"rows": near_cap["rows"], "limit": 200})["status"], "ok")

# ── T10: the text lines ──────────────────────────────────────────────────────
fc10 = write("t10.csv", alpha_cur + alpha_pri + beta_cur + [row(CUR, "gamma", "m-a-fixture", 1, 1, 0, 0, "9.00", "JG")])
b10 = dt.block(fc10, LOG, RP, U, 7, "2026-11-16", AUDIT, PRICES)
L = dt.text_lines(b10, 2)
check("T10 1 fleet + 2 project lines", len(L), 3)
check("T10 fleet line first", L[0].startswith("terms (fleet) 7d (prior 7d): merged 5 (2),"), True)
check("T10 sorted by cur merged desc (alpha 4, beta 1, gamma 0)", [l.split(" ")[1] for l in L[1:]], ["alpha", "beta"])
for frag in ("jobs/PR", "calls/job", "tok/call in ", " out ", " cr ", " cw ", "$/PR ", "$/PR @2026-11-16 ",
             "[src fleet-cost.csv+merge-conductor.log+price_audit]"):
    check("T10 alpha line holds %r" % frag, frag in L[1], True)
check("T10 alpha line figures", L[1].split(", $/PR @")[0],
      "terms alpha 7d (prior 7d): merged 4 (2), jobs/PR 0.50 (1.00), calls/job 5.0 (1.5), "
      "tok/call in 1.0k out 200 cr 5.0k cw 300 (in 2.0k out 100 cr 0 cw 0), $/PR $1.25 ($1.50)")
check("T10 beta constant figure prints n/a", "$/PR @2026-11-16 n/a" in L[2], True)
print("PY %d %d" % (P, F))
PY
)
PYRC=$?
printf '%s\n' "$PYOUT" | grep '^FAIL\|Traceback\|Error' || true
PYP=$(printf '%s\n' "$PYOUT" | awk '/^PY /{print $2}'); PYF=$(printf '%s\n' "$PYOUT" | awk '/^PY /{print $3}')
if [ -z "$PYP" ]; then bad "the python cases did not finish (rc $PYRC): $(printf '%s\n' "$PYOUT" | tail -5)"; else PASS=$((PASS+PYP)); FAIL=$((FAIL+PYF)); fi

# ── W1-W4: bin/dora-digest.sh driven ────────────────────────────────────────
TODAY=$(date -u +%F)
IN_TS=$(date -u -d '2 hours ago' '+%Y-%m-%dT%H:%M:%SZ')
PRI_TS=$(date -u -d '9 days ago' '+%Y-%m-%dT%H:%M:%SZ')
LOG_START=$(date -u -d '30 days ago' '+%Y-%m-%d %H:%M:%SZ')
IN_LOG=$(date -u -d '3 hours ago' '+%Y-%m-%d %H:%M:%SZ')
PRI_LOG=$(date -u -d '9 days ago' '+%Y-%m-%d %H:%M:%SZ')
AUD_TS=$(date -u -d '60 days ago' '+%Y-%m-%dT%H:%M:%SZ')
HDR="ts,host,project,stage,runner,model,rc,duration_s,input_toks,output_toks,cache_read,cache_write,cost_usd,billing_mode,auth_fp,auth_account,session_id,row_source,result_usd,ticket,job_id,pr,run_id,note,lane_id,guard_fp"
# crow <ts> <project> <cost> <job>
crow() { printf '%s,box,%s,execute,claude,m-a-fixture,0,10,1000,200,0,0,%s,subscription,fp,acct,sid,transcript,,,%s,,,,,\n' "$1" "$2" "$3" "$4"; }
printf 'alpha  Org/alpha  https://alpha.test  /api/board  1 box-a 192.0.2.1\n' > "$T/fleet.conf"
# root <name> [dora-digest.sh path] — a scratch harness with the fixture and the stub worker.
root() {
  local h="$T/$1"
  mkdir -p "$h/bin/lib" "$h/logs" "$h/flags" "$h/state/cost" "$h/state/quota"
  printf '#!/bin/bash\nexit 0\n' > "$h/bin/beat.sh"; chmod +x "$h/bin/beat.sh"
  { echo "$HDR"
    crow "$IN_TS" alpha 2.00 J1; crow "$IN_TS" alpha 2.00 J1; crow "$IN_TS" alpha 2.00 J2
    crow "$PRI_TS" alpha 3.00 J9
  } > "$h/state/cost/fleet-cost.csv"
  { echo "$LOG_START conductor tick"
    echo "$IN_LOG MERGED Org/alpha#1 by queue"
    echo "$IN_LOG MERGED Org/alpha#2 by queue"
    echo "$PRI_LOG MERGED Org/alpha#3 by queue"
  } > "$h/logs/merge-conductor.log"
  printf '{"per_token":{"m-a-fixture":{"prompt":0.000001,"completion":0.000005,"cache_read":0.0000001,"cache_write":0.00000125,"version":1,"effective_at":"%s"}}}\n' "$AUD_TS" > "$h/state/model-prices.json"
  printf '{"rows":[{"kind":"model","key":"m-a-fixture","version":1,"old":null,"new":{"prompt":0.000001,"completion":0.000005,"cache_read":0.0000001,"cache_write":0.00000125},"source":"fixture","effective_at":"%s"}],"limit":200}\n' "$AUD_TS" > "$h/price-audit.json"
  # The stub worker: /api/settings from $h/settings.json, /api/price-audit from
  # $h/price-audit.json (rc 1 when STUB_AUDIT_FAIL is set), every other path rc 1.
  cat > "$h/bin/jobs-client.sh" <<'SH'
_jobs_req() {
  echo "$*" >> "$HARNESS/calls"
  case "$2" in
    /api/settings) if [ -f "$HARNESS/settings.json" ]; then cat "$HARNESS/settings.json"; else printf '{"settings":[]}'; fi ;;
    /api/price-audit\?*) [ -n "${STUB_AUDIT_FAIL:-}" ] && { JOBS_HTTP=500; return 1; }; cat "$HARNESS/price-audit.json" ;;
    *) return 1 ;;
  esac
}
SH
  printf 'gh_rest() { echo "$*" >> "$HARNESS/gh-calls"; GH_REST_STATUS=404; return 44; }\n' > "$h/bin/lib/gh-rest.sh"
  printf '%s' "$h"
}
digest() { # digest <root> [env k=v...]
  local h="$1"; shift
  ( for kv in "$@"; do export "${kv?}"; done
    HARNESS="$h" FLEET_CONF="$T/fleet.conf" DORA_LEDGER=1 DORA_GH_BUDGET=0 \
      "${DIGEST:-$DIR/bin/dora-digest.sh}" --no-send --print --out-dir "$h/state/dora" > "$h/stdout" 2> "$h/stderr" )
}
tj() { jq -r "$2" "$1/state/dora/$TODAY.json" 2>/dev/null; }

echo "--- W1. bin/dora-digest.sh driven"
W1=$(root w1); digest "$W1"; RC=$?
eq "W1 rc" "$RC" 0
eq "W1 status" "$(tj "$W1" .fleet.terms.status)" ok
eq "W1 days" "$(tj "$W1" .fleet.terms.days)" 7
eq "W1 alpha cur merged" "$(tj "$W1" .fleet.terms.projects.alpha.cur.merged)" 2
eq "W1 alpha cur jobs_per_pr" "$(tj "$W1" '.fleet.terms.projects.alpha.cur.jobs_per_pr == 1')" true
eq "W1 alpha cur calls_per_job" "$(tj "$W1" .fleet.terms.projects.alpha.cur.calls_per_job)" 1.5
eq "W1 alpha cur usd_per_pr" "$(tj "$W1" '.fleet.terms.projects.alpha.cur.usd_per_pr == 3')" true
eq "W1 alpha prior usd_per_pr" "$(tj "$W1" '.fleet.terms.projects.alpha.prior.usd_per_pr == 3')" true
eq "W1 audit read ok" "$(tj "$W1" .fleet.terms.source.prices.audit_status)" ok
eq "W1 constant figure is a number" "$(tj "$W1" '.fleet.terms.projects.alpha.cur.usd_per_pr_at_date | type')" number
tj "$W1" .fleet.terms.source.fleet_cost.path | grep -q 'fleet-cost.csv$' && ok || bad "W1 source path: $(tj "$W1" .fleet.terms.source.fleet_cost.path)"
eq "W1 the merges source names the log" "$(tj "$W1" .fleet.terms.source.merges.path)" "$W1/logs/merge-conductor.log"
eq "W1 one fleet line" "$(grep -c '^terms (fleet) 7d (prior 7d): ' "$W1/state/dora/latest.txt")" 1
eq "W1 one alpha line" "$(grep -c '^terms alpha 7d (prior 7d): merged 2 (1), jobs/PR 1.00 (1.00), calls/job 1.5 (1.0), ' "$W1/state/dora/latest.txt")" 1
grep -q '^terms alpha .*\$/PR @2026-11-16 \$' "$W1/stdout" && ok || bad "W1 --print shows the constant figure: $(grep '^terms alpha' "$W1/stdout")"
eq "W1 one price-audit read" "$(grep -c '^GET /api/price-audit?kind=model&limit=200$' "$W1/calls")" 1

echo "--- W2. a bad DORA_TERMS_DAYS, and a module that raises"
W2=$(root w2); digest "$W2" DORA_TERMS_DAYS=abc; RC=$?
eq "W2 rc" "$RC" 0
grep -q "DORA_TERMS_DAYS='abc' is not a number — using 7" "$W2/logs/dora-digest.log" 2>/dev/null \
  && ok || bad "W2 the fallback must be logged: $(tail -3 "$W2/logs/dora-digest.log" 2>/dev/null)"
eq "W2 the fallback window" "$(tj "$W2" .fleet.terms.days)" 7
mkdir -p "$T/w2root"
scratch_install_closure bin/dora-digest.sh "$T/w2root" >/dev/null || bad "W2 closure of bin/dora-digest.sh"
scratch_install_closure bin/fleet-conf.sh "$T/w2root" >/dev/null || bad "W2 closure of bin/fleet-conf.sh"
cp "$DIR/bin/dora-digest.py" "$DIR"/bin/dora_*.py "$T/w2root/bin/"
printf 'def block(*a, **k):\n    raise RuntimeError("fixture")\n\ndef text_lines(*a, **k):\n    raise RuntimeError("fixture")\n\ndef load_audit(*a, **k):\n    raise RuntimeError("fixture")\n\ndef load_prices(*a, **k):\n    raise RuntimeError("fixture")\n' > "$T/w2root/bin/dora_terms.py"
W2B=$(root w2b); DIGEST="$T/w2root/bin/dora-digest.sh" digest "$W2B"; RC=$?
eq "W2 a raising module: rc 0" "$RC" 0
eq "W2 a raising module: status error" "$(tj "$W2B" .fleet.terms.status)" error
eq "W2 a raising module: one n/a line" "$(grep -c '^terms: n/a (the terms block failed: RuntimeError)$' "$W2B/state/dora/latest.txt")" 1
eq "W2 the rest of the digest is written" "$(tj "$W2B" '.fleet | has("subagent_share")')" true

echo "--- W3. the price-audit read fails"
W3=$(root w3); digest "$W3" STUB_AUDIT_FAIL=1; RC=$?
eq "W3 rc" "$RC" 0
eq "W3 audit_status error" "$(tj "$W3" .fleet.terms.source.prices.audit_status)" error
eq "W3 constant figure null" "$(tj "$W3" .fleet.terms.projects.alpha.cur.usd_per_pr_at_date)" null
eq "W3 other terms present" "$(tj "$W3" '.fleet.terms.projects.alpha.cur.usd_per_pr == 3')" true
grep -q '^terms alpha .*\$/PR @2026-11-16 n/a' "$W3/state/dora/latest.txt" && ok || bad "W3 the line: $(grep '^terms alpha' "$W3/state/dora/latest.txt")"
W3B=$(root w3b); HARNESS="$W3B" FLEET_CONF="$T/fleet.conf" DORA_LEDGER=0 DORA_GH_BUDGET=0 \
  "$DIR/bin/dora-digest.sh" --no-send --out-dir "$W3B/state/dora" >/dev/null 2>&1
eq "W3 DORA_LEDGER=0: audit_status off" "$(tj "$W3B" .fleet.terms.source.prices.audit_status)" off
eq "W3 DORA_LEDGER=0: no price-audit read" "$(grep -c 'price-audit' "$W3B/calls" 2>/dev/null || true)" 0

echo "--- W4. the settings row conf.dora-digest.dora_terms_days"
W4=$(root w4)
printf '{"settings":[{"key":"conf.dora-digest.dora_terms_days","value":"3","actor":"api"},{"key":"conf.dora-digest.dora_terms_price_date","value":"2026-11-20","actor":"api"}]}' > "$W4/settings.json"
digest "$W4"; RC=$?
eq "W4 rc" "$RC" 0
eq "W4 days from the row" "$(tj "$W4" .fleet.terms.days)" 3
eq "W4 price date from the row" "$(tj "$W4" .fleet.terms.price_date)" 2026-11-20
eq "W4 the 9-day-old row is out of both 3-day windows" "$(tj "$W4" .fleet.terms.projects.alpha.prior.calls)" 0

echo "dora-digest-terms.bh-11369: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
