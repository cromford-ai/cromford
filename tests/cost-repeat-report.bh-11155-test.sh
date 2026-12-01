#!/bin/bash
# tests/cost-repeat-report.bh-11155-test.sh — BH-11155 T2: bin/cost-repeat-report.sh.
#
# The repeat measure counts only a real repeat: same stage, same guard_fp,
# another session, an earlier PAID row inside the window. P1-P5 are the rows
# the old measure counted and must not; P6 is the one real repeat; P7 reads
# 1,200 rows through the real cost_rows_fetch pager (two pages) and the pair
# on page 2 still counts; P8 is the session double count; P9 is an unreadable
# table (exit 1, no measure line, never 0 USD).
# No network: --csv fixtures, and a _jobs_req stub for the fetch path.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
R="$DIR/bin/cost-repeat-report.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
export HARNESS="$T" LANE_GATE_DISABLE=1 COST_REPEAT_WINDOW_MIN=60
mkdir -p "$T/logs"
U="bh11155"   # fixed id: every fixture is a private CSV in this run's scratch dir
HDR="ts,host,project,stage,runner,model,rc,duration_s,input_toks,output_toks,cache_read,cache_write,cost_usd,billing_mode,auth_fp,auth_account,session_id,row_source,result_usd,ticket,job_id,pr,run_id,note,lane_id,guard_fp"
# row <ts> <stage> <runner> <rc> <usd> <session> <note> <guard_fp>
row() { printf '%s,box,fixproj,%s,%s,m,%s,1,1,1,1,1,%s,sub,,,%s,transcript,,FX-1,,,,%s,lane,%s\n' "$1" "$2" "$3" "$4" "$5" "$6" "$7" "$8"; }
mk() { local f="$T/$1.csv"; { echo "$HDR"; cat; } > "$f"; printf '%s' "$f"; }
measure() { # measure <csv> <key> -> value from --json
  "$R" --csv "$1" --json | python3 -c "import json,sys;d=json.load(sys.stdin);k=sys.argv[1];print(d['failover_usd'][k] if k.startswith('alert=') else d[k])" "$2"
}

# P1 same-session pair -> 0
F=$(mk p1 <<EOF
$(row 2026-11-25T10:00:00Z execute claude 1 1.00 "s-$U-a" "" "FX-1:x$U")
$(row 2026-11-25T10:10:00Z execute claude 0 1.50 "s-$U-a" "" "FX-1:x$U")
EOF
)
v=$(measure "$F" repeat_usd); [ "$v" = 0.0 ] && ok || bad "P1 same-session pair counted as a repeat: $v"

# P2 plan then execute, same fp -> 0
F=$(mk p2 <<EOF
$(row 2026-11-25T10:00:00Z plan claude 0 1.00 "s-$U-b" "" "FX-1:x$U")
$(row 2026-11-25T10:10:00Z execute claude 0 3.00 "s-$U-c" "" "FX-1:x$U")
EOF
)
v=$(measure "$F" repeat_usd); [ "$v" = 0.0 ] && ok || bad "P2 plan/execute pair counted: $v"

# P3 earlier row 0 USD -> 0
F=$(mk p3 <<EOF
$(row 2026-11-25T10:00:00Z execute claude 1 0 "s-$U-d" "" "FX-1:x$U")
$(row 2026-11-25T10:10:00Z execute claude 0 3.00 "s-$U-e" "" "FX-1:x$U")
EOF
)
v=$(measure "$F" repeat_usd); [ "$v" = 0.0 ] && ok || bad "P3 a free earlier row made a repeat: $v"

# P4 61 min gap (window 60) -> 0
F=$(mk p4 <<EOF
$(row 2026-11-25T10:00:00Z execute claude 0 1.00 "s-$U-f" "" "FX-1:x$U")
$(row 2026-11-25T11:01:00Z execute claude 0 3.00 "s-$U-g" "" "FX-1:x$U")
EOF
)
v=$(measure "$F" repeat_usd); [ "$v" = 0.0 ] && ok || bad "P4 a 61-minute gap counted: $v"

# P5 empty guard_fp -> 0
F=$(mk p5 <<EOF
$(row 2026-11-25T10:00:00Z execute claude 0 1.00 "s-$U-h" "" "")
$(row 2026-11-25T10:10:00Z execute claude 0 3.00 "s-$U-i" "" "")
EOF
)
v=$(measure "$F" repeat_usd); [ "$v" = 0.0 ] && ok || bad "P5 empty guard_fp counted: $v"

# P6 all of the above plus one real repeat (2.50) -> 2.5 only
F=$(mk p6 <<EOF
$(row 2026-11-25T10:00:00Z execute claude 1 1.00 "s-$U-a" "" "FX-1:x$U")
$(row 2026-11-25T10:10:00Z execute claude 0 1.50 "s-$U-a" "" "FX-1:x$U")
$(row 2026-11-25T12:00:00Z plan claude 0 1.00 "s-$U-b" "" "FX-2:x$U")
$(row 2026-11-25T12:10:00Z execute claude 0 3.00 "s-$U-c" "" "FX-2:x$U")
$(row 2026-11-25T14:00:00Z execute claude 1 0 "s-$U-d" "" "FX-3:x$U")
$(row 2026-11-25T14:10:00Z execute claude 0 3.00 "s-$U-e" "" "FX-3:x$U")
$(row 2026-11-25T16:00:00Z review claude 0 0.80 "s-$U-j" "" "FX-4:x$U")
$(row 2026-11-25T16:30:00Z review claude 0 2.50 "s-$U-k" "" "FX-4:x$U")
EOF
)
v=$(measure "$F" repeat_usd); [ "$v" = 2.5 ] && ok || bad "P6 repeat_usd is $v, want 2.5 (the real repeat only)"
out=$("$R" --csv "$F"); rc=$?
[ "$rc" = 0 ] && grep -q '^repeat_usd=2.50 rows=1 window_min=60$' <<<"$out" && ok || bad "P6 text line wrong (rc $rc): $out"

# P7 1,200 rows read through the real pager (COST_ROWS_READ_LIMIT=1000 -> two
# pages); the one repeat pair is the two OLDEST rows, so it lives on page 2.
cat > "$T/fakedb.py" <<'PY'
import hashlib, json, sys, urllib.parse
rows_path, q = sys.argv[1], sys.argv[2]
qs = urllib.parse.parse_qs(q.split("?", 1)[1]) if "?" in q else {}
one = lambda k: (qs.get(k) or [""])[0]
lim = int(one("limit") or 2000)
out = []
with open(rows_path) as fh:
    for ln in fh:
        ln = ln.rstrip("\n")
        ts = ln.split(",", 1)[0]
        out.append({"ts": ts, "box": "box", "raw": ln, "row_hash": hashlib.sha256(ln.encode()).hexdigest()})
if one("since"):
    out = [r for r in out if r["ts"] >= one("since")]
if one("until"):
    out = [r for r in out if r["ts"] <= one("until")]
out.sort(key=lambda r: r["ts"], reverse=True)
print(json.dumps({"cost_rows": out[:lim]}))
PY
python3 - "$T/rows.raw" "$U" <<'PY'
import datetime, sys
path, u = sys.argv[1], sys.argv[2]
base = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(days=2)
def row(t, stage, usd, sid, fp):
    return "%s,box,fixproj,%s,claude,m,0,1,1,1,1,1,%s,sub,,,%s,transcript,,FX-9,,,,,lane,%s" % (
        t.strftime("%Y-%m-%dT%H:%M:%SZ"), stage, usd, sid, fp)
with open(path, "w") as f:
    f.write(row(base, "execute", "1.00", "s-%s-p0" % u, "FX-9:x%s" % u) + "\n")
    f.write(row(base + datetime.timedelta(minutes=5), "execute", "4.25", "s-%s-p1" % u, "FX-9:x%s" % u) + "\n")
    for i in range(1198):
        f.write(row(base + datetime.timedelta(minutes=10 + i), "triage", "0.01", "s-%s-%d" % (u, i), "T-%d:%s" % (i, u)) + "\n")
PY
# T is not exported (scratch.sh), so the stub carries the paths literally.
eval "_jobs_req() { [ \"\${DB_DOWN:-0}\" = 1 ] && return 1; python3 '$T/fakedb.py' '$T/rows.raw' \"\$2\"; }"
export -f _jobs_req
export JOBS_URL=https://jobs.test COST_ROWS_READ_LIMIT=1000
j=$("$R" --days 7 --json); rc=$?
v=$(python3 -c "import json,sys;d=json.loads(sys.argv[1]);print(d['repeat_usd'],d['rows'],d['source'])" "$j" 2>/dev/null)
[ "$rc" = 0 ] && [ "$v" = "4.25 1200 cost_rows" ] && ok || bad "P7 paged read: rc $rc, got '$v' want '4.25 1200 cost_rows'"

# P8 session double count: a cumulative 3-row session (1, 2, 3) = 3.00; the
# same rows marked resumed:base_usd= (per-leg) = 0; a resumed:base=unread
# session still uses sum minus max.
F=$(mk p8 <<EOF
$(row 2026-11-25T10:00:00Z execute claude 143 1.00 "s-$U-cum" "" "")
$(row 2026-11-25T10:20:00Z execute claude 143 2.00 "s-$U-cum" "" "")
$(row 2026-11-25T10:40:00Z execute claude 0 3.00 "s-$U-cum" "" "")
EOF
)
v=$(measure "$F" session_dup_usd); [ "$v" = 3.0 ] && ok || bad "P8 cumulative session_dup_usd $v, want 3.0"
F=$(mk p8b <<EOF
$(row 2026-11-25T10:00:00Z execute claude 143 1.00 "s-$U-leg" "" "")
$(row 2026-11-25T10:20:00Z execute claude 143 1.00 "s-$U-leg" "resumed:base_usd=1.000000" "")
$(row 2026-11-25T10:40:00Z execute claude 0 1.00 "s-$U-leg" "resumed:base_usd=2.000000" "")
$(row 2026-11-25T11:00:00Z execute claude 0 2.00 "s-$U-unr" "" "")
$(row 2026-11-25T11:20:00Z execute claude 0 5.00 "s-$U-unr" "resumed:base=unread" "")
EOF
)
v=$(measure "$F" session_dup_usd); [ "$v" = 2.0 ] && ok || bad "P8 per-leg rows must add 0 and the unread pair 2.0; got $v"
# rc and failover measures from the same kind of rows
F=$(mk p8c <<EOF
$(row 2026-11-25T10:00:00Z triage claude 1 0.50 "s-$U-x1" "" "")
$(row 2026-11-25T10:01:00Z triage codex 0 9.00 "s-$U-x2" "failover=claude>codex:ratio=18.00:alert=1;end=none/-/-" "")
$(row 2026-11-25T10:02:00Z triage codex 0 0.70 "s-$U-x3" "failover=claude>codex:ratio=2.00:alert=0" "")
$(row 2026-11-25T10:03:00Z triage codex 0 5.00 "s-$U-x4" "" "")
EOF
)
v=$(measure "$F" rc_nonzero_usd); [ "$v" = 0.5 ] && ok || bad "rc_nonzero_usd $v, want 0.5"
v=$(measure "$F" alert=1); [ "$v" = 9.0 ] && ok || bad "failover_usd alert=1 $v, want 9.0"
v=$(measure "$F" alert=0); [ "$v" = 0.7 ] && ok || bad "failover_usd alert=0 $v, want 0.7"

# P9 the fetch fails -> exit 1, the unreadable line, no measure line
out=$(DB_DOWN=1 "$R" --days 7 2>/dev/null); rc=$?
[ "$rc" = 1 ] && grep -q '^cost-repeat-report: cost_rows unreadable' <<<"$out" && ! grep -q 'usd' <<<"$out" \
  && ok || bad "P9 a failed fetch must exit 1 with no measure (rc $rc): $out"
out=$("$R" --csv "$T/no-such.csv"); rc=$?
[ "$rc" = 1 ] && ! grep -q 'usd=' <<<"$out" && ok || bad "P9 a missing --csv must exit 1 (rc $rc): $out"

echo "cost-repeat-report: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
