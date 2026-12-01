#!/bin/bash
# bin/cost-repeat-report.sh [--days N] [--window-min M] [--csv FILE] [--json]
# — BH-11155 T2: the spend that the agent-call dedup ledger does not see.
# Read-only. It reads cost rows and prints four measures:
#
#   repeat_usd       the cost of rows R for which an EARLIER row E exists with
#                    the same stage AND the same non-empty guard_fp, E is at
#                    most window_min minutes older than R, E is from ANOTHER
#                    session, and E cost more than 0 USD. A plan row and an
#                    execute row of one ticket differ by stage and never pair.
#                    Two legs of one session never pair (that is the double
#                    count below, not a repeat). A free earlier row (0 USD) is
#                    not a purchase, so the row after it is not a repeat.
#   session_dup_usd  per (session_id, stage, runner) with 2 or more cumulative
#                    rows: sum minus max. A row that carries `resumed:base_usd=`
#                    (bin/agent-call.sh cost_row_source, BH-11155 T1) is
#                    already one leg's own cost: it counts in the sum and never
#                    in this measure. A `resumed:base=unread` row is still the
#                    whole-session number and uses the sum-minus-max rule.
#   rc_nonzero_usd   the cost of rows whose rc is not 0.
#   failover_usd     the cost of rows whose note has the token
#                    `failover=<from>><to>:ratio=<r>:alert=<0|1>` (the failover
#                    cost cap, bin/lib/failover-cost-cap.sh), split alert=0 and
#                    alert=1.
#
# Unpaid rows (row_source refused, settled or unbilled) count in no measure.
#
# Input. Default: cost_rows_fetch (bin/lib/cost-rows-read.sh) for the last
# --days UTC days (default 7). The reader pages the table itself, so a window
# past one page is read whole. --csv FILE reads a COST_ROW_HDR csv instead (a
# fixture, or an offline copy) and takes every row in it. A row the table
# reconstructed with no `raw` line has no lane_id or guard_fp, so it can never
# be a repeat; it still counts in the other measures.
#
# Output: one `name=value` line per measure, or one JSON object with --json.
# rc 0 = the measures; rc 1 = the rows could not be read (one line
# `cost-repeat-report: cost_rows unreadable`, no measure: an unread table is
# never 0 USD); rc 2 = usage.
#
# The same repeat definition as SQL over D1 cost_rows (#9126) is in
# docs/notes/2026-11-30-BH-11155-spend-gaps.md.
set -uo pipefail
_CRR_ROOT=$(cd "$(dirname "$0")/.." && pwd)
HARNESS="${HARNESS:-$_CRR_ROOT}"

usage() { echo "usage: bin/cost-repeat-report.sh [--days N] [--window-min M] [--csv FILE] [--json]" >&2; exit 2; }
DAYS=7; WMIN=""; CSV=""; JSON=0
while [ $# -gt 0 ]; do
  case "$1" in
    --days) DAYS="${2:-}"; shift 2 || usage ;;
    --window-min) WMIN="${2:-}"; shift 2 || usage ;;
    --csv) CSV="${2:-}"; shift 2 || usage ;;
    --json) JSON=1; shift ;;
    -h|--help) sed -n '2,40p' "$0"; exit 0 ;;
    *) usage ;;
  esac
done
[[ "$DAYS" =~ ^[0-9]+$ ]] && [ "$((10#$DAYS))" -ge 1 ] || { echo "cost-repeat-report: --days '$DAYS' is not a whole number >= 1" >&2; exit 2; }

# The knob, fail-open: an unreachable worker leaves the registry default.
if [ -z "$WMIN" ]; then
  # In a subshell: the lane gate sources its own jobs client, and that must not
  # replace the one cost_rows_fetch uses below.
  WMIN=$(
    # shellcheck disable=SC1091
    { . "$_CRR_ROOT/bin/lib/lane-gate.sh" && lib_env_apply cost-repeat-report; } >/dev/null 2>&1
    # Fallback 60 (the #9126 window): settings row lib.cost-repeat-report.cost_repeat_window_min.
    printf '%s' "${COST_REPEAT_WINDOW_MIN:-60}")
fi
[[ "$WMIN" =~ ^[0-9]+$ ]] && [ "$((10#$WMIN))" -ge 1 ] || { echo "cost-repeat-report: window '$WMIN' is not a whole number of minutes >= 1" >&2; exit 2; }

TMPF=""
cleanup() { [ -n "$TMPF" ] && rm -f "$TMPF" "$TMPF.boxes"; }
trap cleanup EXIT
SRC=csv
if [ -n "$CSV" ]; then
  [ -r "$CSV" ] && [ -f "$CSV" ] || { echo "cost-repeat-report: cost_rows unreadable ($CSV is not a readable file)"; exit 1; }
else
  SRC=cost_rows
  # shellcheck source=bin/lib/cost-rows-read.sh
  . "$_CRR_ROOT/bin/lib/cost-rows-read.sh" 2>/dev/null || { echo "cost-repeat-report: cost_rows unreadable (no bin/lib/cost-rows-read.sh)"; exit 1; }
  cost_rows_db_enabled || { echo "cost-repeat-report: cost_rows unreadable (the DB read is switched off)"; exit 1; }
  TMPF=$(mktemp "${TMPDIR:-/tmp}/cost-repeat.XXXXXX") || exit 1
  SINCE=$(date -u -d "@$(( $(date -u +%s) - 10#$DAYS * 86400 ))" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null) || SINCE=""
  cost_rows_fetch "$TMPF" "$SINCE" || { echo "cost-repeat-report: cost_rows unreadable"; exit 1; }
  CSV="$TMPF"
fi

python3 - "$CSV" "$((10#$WMIN))" "$JSON" "$SRC" <<'PY'
import csv, datetime, json, re, sys

path, wmin, as_json, src = sys.argv[1], int(sys.argv[2]), sys.argv[3] == "1", sys.argv[4]
UNPAID = ("refused", "settled", "unbilled")
FO = re.compile(r"(?:^|[;\s])failover=[^;\s]*?:alert=([01])(?:$|[;\s])")
UTC = datetime.timezone.utc

def epoch(ts):
    ts = (ts or "").strip()
    if not ts:
        return None
    if ts.endswith("Z"):
        ts = ts[:-1] + "+00:00"
    try:
        d = datetime.datetime.fromisoformat(ts.replace(" ", "T", 1))
    except ValueError:
        return None
    if d.tzinfo is None:
        d = d.replace(tzinfo=UTC)
    return d.timestamp()

def usd(r):
    try:
        return float((r.get("cost_usd") or "").strip() or 0)
    except ValueError:
        return 0.0

try:
    with open(path, newline="", errors="replace") as fh:
        rd = csv.DictReader(fh)
        if not rd.fieldnames or "cost_usd" not in rd.fieldnames:
            print("cost-repeat-report: cost_rows unreadable (no cost_usd column)")
            sys.exit(1)
        rows = list(rd)
except (OSError, csv.Error) as e:
    print("cost-repeat-report: cost_rows unreadable (%s)" % e)
    sys.exit(1)

paid, bad_ts = [], 0
for i, r in enumerate(rows):
    if (r.get("row_source") or "").strip() in UNPAID:
        continue
    t = epoch(r.get("ts"))
    if t is None:
        bad_ts += 1
        continue
    paid.append((t, i, r))
paid.sort(key=lambda x: (x[0], x[1]))

# repeat_usd: group by (stage, guard_fp), walk back inside the window.
groups = {}
for t, i, r in paid:
    fp = (r.get("guard_fp") or "").strip()
    if not fp:
        continue
    groups.setdefault(((r.get("stage") or "").strip(), fp), []).append((t, r))
repeat_usd, repeat_rows = 0.0, 0
for seq in groups.values():
    for k in range(1, len(seq)):
        t, r = seq[k]
        sid = (r.get("session_id") or "").strip()
        j = k - 1
        while j >= 0 and t - seq[j][0] <= wmin * 60:
            et, e = seq[j]
            esid = (e.get("session_id") or "").strip()
            same = bool(sid) and sid == esid
            if not same and usd(e) > 0:
                repeat_usd += usd(r)
                repeat_rows += 1
                break
            j -= 1

# session_dup_usd: sum minus max of the cumulative rows of one session leg set.
sess = {}
for t, i, r in paid:
    sid = (r.get("session_id") or "").strip()
    if not sid:
        continue
    if "resumed:base_usd=" in (r.get("note") or ""):
        continue
    sess.setdefault((sid, (r.get("stage") or "").strip(), (r.get("runner") or "").strip()), []).append(usd(r))
dup_usd, dup_sessions = 0.0, 0
for v in sess.values():
    if len(v) >= 2:
        d = sum(v) - max(v)
        if d > 0:
            dup_usd += d
            dup_sessions += 1

rc_usd, fo = 0.0, {"0": 0.0, "1": 0.0}
for t, i, r in paid:
    rc = (r.get("rc") or "").strip()
    if rc and rc != "0":
        rc_usd += usd(r)
    m = FO.search(r.get("note") or "")
    if m:
        fo[m.group(1)] += usd(r)

out = {
    "repeat_usd": round(repeat_usd, 2), "repeat_rows": repeat_rows,
    "session_dup_usd": round(dup_usd, 2), "session_dup_sessions": dup_sessions,
    "rc_nonzero_usd": round(rc_usd, 2),
    "failover_usd": {"alert=0": round(fo["0"], 2), "alert=1": round(fo["1"], 2)},
    "window_min": wmin, "rows": len(rows), "bad_ts": bad_ts, "source": src,
}
if as_json:
    print(json.dumps(out, sort_keys=True))
else:
    print("repeat_usd=%.2f rows=%d window_min=%d" % (repeat_usd, repeat_rows, wmin))
    print("session_dup_usd=%.2f sessions=%d" % (dup_usd, dup_sessions))
    print("rc_nonzero_usd=%.2f" % rc_usd)
    print("failover_usd alert=0 %.2f alert=1 %.2f" % (fo["0"], fo["1"]))
    print("rows=%d bad_ts=%d source=%s" % (len(rows), bad_ts, src))
PY
