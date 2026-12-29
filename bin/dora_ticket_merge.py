"""bin/dora_ticket_merge.py — the DORA digest's ticket-to-merge block (BH-11921).

Reads the `ticket_to_merge` keys that GET /api/metrics/dora?ticket_to_merge=1
puts in each project and in `totals` (worker/jobs/src/lib/ticket-to-merge.js):
ticket created to merge, p50 and p90 in seconds, n measured merges and
unmeasured_n merges with no usable stamp. Pure: it returns values and never
reads a clock or a file.

STATUS. ok, or absent (the ledger was not read, or the worker did not send the
key). An empty sample is not absent: it is n = 0, and the text says "no data".
"""

ABSENT = "n/a (source /api/metrics/dora ticket_to_merge absent)"
_KEYS = ("p50_s", "p90_s", "n", "unmeasured_n")


def _pick(m):
    m = m if isinstance(m, dict) else {}
    out = {k: m.get(k) for k in _KEYS}
    out["n"] = out["n"] or 0
    out["unmeasured_n"] = out["unmeasured_n"] or 0
    if not out["n"]:
        out["p50_s"] = out["p90_s"] = None
    return out


def block(payload, projects):
    """payload: the route's answer or None. projects: the fleet.conf names; each
    one is in the block, also when the worker does not name it."""
    payload = payload if isinstance(payload, dict) else {}
    total = (payload.get("totals") or {}).get("ticket_to_merge")
    if not isinstance(total, dict):
        return {"status": "absent", "unavailable": ABSENT, "total": None, "projects": {}, "fleet": []}
    per = {p: _pick(None) for p in projects}
    for row in payload.get("projects") or []:
        if row.get("project"):
            per[row["project"]] = _pick(row.get("ticket_to_merge"))
    return {"status": "ok", "unavailable": None, "basis": total.get("basis"),
            "source": "ledger /api/metrics/dora ticket_to_merge: %s" % total.get("evidence"),
            "total": _pick(total), "projects": per,
            "fleet": sorted(projects) or sorted(per)}


def text_lines(b, max_rows, dur):
    """dur: the digest's own seconds-to-text function."""
    if b.get("status") != "ok":
        return ["ticket to merge: " + (b.get("unavailable") or ABSENT)]
    per = b["projects"]
    have = sorted((p for p in per if per[p]["n"]), key=lambda p: (-per[p]["n"], p))
    lines = ["ticket to merge %s: p50 %s p90 %s (n=%d of %d merges)"
             % (p, dur(per[p]["p50_s"]), dur(per[p]["p90_s"]), per[p]["n"],
                per[p]["n"] + per[p]["unmeasured_n"]) for p in have[:max_rows]]
    if len(have) > max_rows:
        lines.append("ticket to merge: +%d more in the json" % (len(have) - max_rows))
    none = [p for p in b["fleet"] if not per[p]["n"]]
    if none:
        lines.append("ticket to merge: no data: " + ", ".join(none))
    return lines
