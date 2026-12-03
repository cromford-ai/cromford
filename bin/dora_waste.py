"""bin/dora_waste.py — the DORA digest's waste block (BH-10462).

Reads the newest state/waste/<YYYY-MM-DD>.json that bin/waste-lane.sh wrote,
dated on or before the digest's UNTIL day and at most `max_age_days` days
before it, and returns at most 3 text lines. Pure: it reads files and returns
values. bin/dora-digest.py never lets an exception out of this block.

STATUS. ok; absent (no file in the age window); error (the file is not a
waste document). absent and error carry `unavailable = "n/a (...)"`.

LINES (text_lines), at most min(max_lines, 3):
  1. the priced patterns (usd > 0), largest first:
     waste <date> <pattern>: $<usd> (<rows_read> read; top <key> $<usd>)
  2. if a line is left: the n/a patterns, one line per unavailable text
  3. if a line is left: the patterns priced at $0.00, one line
absent and error give one line: waste: n/a (<reason>).
max_lines None reads the file's knobs.WASTE_DIGEST_LINES, then 3.
"""
import datetime
import json
import os
import re

MAX_LINES = 3          # the ticket's "at most 3 lines"; no knob raises it
# Fallbacks only: the settings rows conf.dora-digest.dora_waste_max_age_days
# and lane.waste-lane.waste_digest_lines carry the live values.
DEFAULT_MAX_AGE_DAYS = 2
DEFAULT_LINES = 3
_NAME = re.compile(r"^(\d{4}-\d{2}-\d{2})\.json$")


def _day(until_iso):
    return datetime.datetime.strptime(str(until_iso)[:10], "%Y-%m-%d").date()


def block(waste_dir, until_iso, max_age_days=None):
    """The waste block of the digest. Never raises for a bad file."""
    age = DEFAULT_MAX_AGE_DAYS if max_age_days is None else int(max_age_days)
    until = _day(until_iso)
    since = until - datetime.timedelta(days=age)
    out = {"status": "absent", "date": None, "path": None, "max_age_days": age,
           "patterns": None, "knobs": None,
           "unavailable": "n/a (no state/waste/<date>.json from %s to %s)" % (since, until)}
    try:
        names = os.listdir(waste_dir) if waste_dir else []
    except OSError:
        names = []
    days = sorted((m.group(1) for m in map(_NAME.match, names) if m), reverse=True)
    days = [d for d in days if since.isoformat() <= d <= until.isoformat()]
    if not days:
        return out
    d = days[0]
    path = os.path.join(waste_dir, d + ".json")
    out.update(date=d, path=path)
    try:
        with open(path) as fh:
            doc = json.load(fh)
        if not isinstance(doc, dict) or not isinstance(doc.get("patterns"), dict):
            raise ValueError("no patterns map")
    except (OSError, ValueError) as exc:
        out.update(status="error", unavailable="n/a (state/waste/%s.json unreadable: %s)"
                   % (d, type(exc).__name__))
        return out
    out.update(status="ok", unavailable=None, patterns=doc["patterns"],
               knobs=doc.get("knobs") or {}, source=doc.get("source"))
    return out


def _int(v):
    try:
        return int(v)
    except (TypeError, ValueError):
        return None


def _usd(v):
    return "$%.2f" % float(v)


def text_lines(b, max_lines):
    """At most min(max_lines, 3) lines; see the module doc."""
    n = _int(max_lines)
    if n is None:
        n = _int((b.get("knobs") or {}).get("WASTE_DIGEST_LINES"))
    if n is None:
        n = DEFAULT_LINES
    n = max(0, min(n, MAX_LINES))
    if n == 0:
        return []
    if b.get("status") != "ok":
        return ["waste: " + (b.get("unavailable") or "n/a (%s)" % b.get("status"))][:n]
    d = b.get("date")
    pats = b.get("patterns") or {}
    priced, zero, na = [], [], {}
    for pid, p in pats.items():
        if not isinstance(p, dict):
            continue
        if p.get("status") == "ok" and isinstance(p.get("usd"), (int, float)):
            (priced if p["usd"] > 0 else zero).append((pid, p))
        else:
            na.setdefault(p.get("unavailable") or "n/a (%s)" % p.get("status"), []).append(pid)
    priced.sort(key=lambda kv: (-kv[1]["usd"], kv[0]))
    lines = []
    for pid, p in priced:
        top = (p.get("top") or [None])[0]
        tail = "; top %s %s" % (top.get("key"), _usd(top.get("usd") or 0)) if isinstance(top, dict) else ""
        lines.append("waste %s %s: %s (%s read%s)" % (d, pid, _usd(p["usd"]), p.get("rows_read"), tail))
    for why, pids in na.items():
        lines.append("waste %s %s: %s" % (d, ", ".join(pids), why))
    if zero:
        lines.append("waste %s %s: $0.00 (%s read)" % (d, ", ".join(pid for pid, _p in zero),
                                                        zero[0][1].get("rows_read")))
    return lines[:n]
