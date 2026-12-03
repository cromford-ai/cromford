#!/usr/bin/env python3
"""bin/waste_lane.py — the pricing core of the daily waste lane (BH-10462).

bin/waste-lane.sh runs it once a day on the hub. No model call, no network.

SOURCE. state/cost/fleet-cost.csv (bin/cost-rollup.sh), read BY HEADER NAME,
and the claude transcripts on this box under $CLAUDE_CONFIG_DIR/projects/*/
(<session>.jsonl and <session>/subagents/agent-*.jsonl). Prices come from
catalog/model-prices.json (`per_token`). No model name is in this file.

WINDOW. One UTC day, [<date>T00:00:00Z, <date+1>T00:00:00Z).

PATTERNS (each counts its own rows; patterns overlap, so no total is given):
  repeat_prompt         a paid row with a guard_fp that a paid row of the same
                        guard_fp preceded by at most WASTE_REPEAT_WINDOW_S
                        seconds (the earlier row may sit before the window)
  error_call            rc is an integer, not 0, and cost_usd > 0
  ceiling_kill          the note carries a `context-kill:` token
  cache_rewrite_idle    a transcript response that wrote cache after a gap
                        longer than the session's cache TTL
  tool_result_oversize  a tool_result over WASTE_TOOL_RESULT_MAX_KB, priced as
                        bytes / WASTE_BYTES_PER_TOKEN tokens at the 5m
                        cache-write rate (an estimate)
  readonly_subagent_top a subagent file served only by the top model (the
                        highest completion price in the table) whose tool uses
                        are all in WASTE_READONLY_TOOLS
"paid" is bin/review-paid-unchanged.sh's rule: row_source is not refused,
settled or unbilled.

A transcript pattern with no transcript read is status n/a and usd null,
never 0. An unreadable CSV raises SourceError (the CLI exits 1, writes no
JSON).

CLI: waste_lane.py --csv <file> --date YYYY-MM-DD --prices <file>
     [--config-dir <dir>] [--host <name>]   (knobs from the WASTE_* env)
     rc 0 + JSON on stdout; rc 1 + one stderr line; rc 2 usage.
"""
import csv
import datetime
import glob
import json
import os
import re
import socket
import sys

CSV_COLUMNS = ["ts", "project", "stage", "runner", "rc", "cost_usd", "session_id",
               "row_source", "ticket", "note", "guard_fp"]
UNPAID = ("refused", "settled", "unbilled")
CSV_PATTERNS = ("repeat_prompt", "error_call", "ceiling_kill")
TX_PATTERNS = ("cache_rewrite_idle", "tool_result_oversize", "readonly_subagent_top")

# Fallbacks only. Each is the default of the knob of the same name in
# catalog/lanes.d/waste-lane.json and of its settings row
# lane.waste-lane.<name lowercased>; bin/waste-lane.sh passes the live value.
DEFAULT_KNOBS = {
    "WASTE_REPEAT_WINDOW_S": 3600,
    "WASTE_TOOL_RESULT_MAX_KB": 40,
    "WASTE_BYTES_PER_TOKEN": 4,
    "WASTE_CACHE_TTL_5M_S": 300,
    "WASTE_CACHE_TTL_1H_S": 3600,
    "WASTE_READONLY_TOOLS": "Read+Grep+Glob+LS",
    "WASTE_TOP_N": 3,
    "WASTE_TRANSCRIPT_MAX": 2000,
    "WASTE_KEEP_DAYS": 90,
    "WASTE_DIGEST_LINES": 3,
}
OVERLAP_NOTE = ("patterns overlap: a row can count in more than one (a ceiling kill is "
                "also an error call), so the pattern figures are not additive")

_KILL = re.compile(r"(?:^|[;.])context-kill:")
_INT = re.compile(r"^-?[0-9]+$")


class SourceError(Exception):
    """The cost CSV is absent, unreadable, or lacks a needed column."""


def default_knobs():
    return dict(DEFAULT_KNOBS)


def knobs_from_env(env):
    """The knobs from WASTE_* env values; a bad number keeps the fallback."""
    k = default_knobs()
    for name, dflt in DEFAULT_KNOBS.items():
        v = env.get(name)
        if v is None or v == "":
            continue
        if isinstance(dflt, int):
            try:
                k[name] = int(v)
            except ValueError:
                pass
        else:
            k[name] = v
    return k


def is_ceiling_kill(note):
    return bool(note) and bool(_KILL.search(note))


def _norm_iso(s):
    if not s:
        return None
    s = s.strip()
    if s.endswith("+00:00"):
        s = s[:-6] + "Z"
    m = re.match(r"^(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2}:\d{2})(?:\.\d+)?Z?$", s)
    return "%sT%sZ" % (m.group(1), m.group(2)) if m else None


def _epoch(iso):
    if not iso:
        return None
    try:
        d = datetime.datetime.fromisoformat(str(iso).replace("Z", "+00:00"))
    except ValueError:
        return None
    if d.tzinfo is None:
        d = d.replace(tzinfo=datetime.timezone.utc)
    return d.timestamp()


def _num(s):
    try:
        v = float(s)
    except (TypeError, ValueError):
        return None
    return v if v == v else None


# ── prices ──────────────────────────────────────────────────────────────────
class Prices:
    def __init__(self, path):
        self.per_token = {}
        try:
            with open(path) as fh:
                self.per_token = json.load(fh).get("per_token") or {}
        except (OSError, ValueError):
            self.per_token = {}
        comp = [float(v.get("completion") or 0) for v in self.per_token.values() if isinstance(v, dict)]
        self.top_completion = max(comp) if comp else None

    def row(self, model):
        """The price row of a model, or None. Same lookup as bin/transcript-cost.sh."""
        if not model:
            return None
        cands = [model, model.lower(), "anthropic/" + model, model.replace(".", "-"),
                 model.replace("-", ".")]
        parts = model.rsplit("-", 1)
        if len(parts) == 2 and parts[1].isdigit() and len(parts[1]) == 8:
            cands += [parts[0], "anthropic/" + parts[0]]
        for c in cands:
            if isinstance(self.per_token.get(c), dict):
                return self.per_token[c]
        return None

    def is_top(self, model):
        r = self.row(model)
        return (r is not None and self.top_completion is not None
                and float(r.get("completion") or 0) >= self.top_completion > 0)

    def top_models(self):
        return sorted(k for k, v in self.per_token.items()
                      if isinstance(v, dict) and self.top_completion
                      and float(v.get("completion") or 0) >= self.top_completion)

    def cw_rate(self, model, ttl):
        """The cache-write rate per token for a TTL, as bin/transcript-cost.sh prices it."""
        r = self.row(model)
        if r is None:
            return None
        g = lambda k: float(r.get(k) or 0)
        r5 = g("cache_write")
        if ttl == "1h":
            return g("cache_write_1h") or (g("prompt") * 2.0 if g("prompt") else r5 * 1.6)
        return r5

    def usage_usd(self, model, u):
        """The dollars of one usage object, or None when the model is unpriced."""
        r = self.row(model)
        if r is None:
            return None
        g = lambda k: float(r.get(k) or 0)
        w5, w1 = split_cw(u)
        return (int(u.get("input_tokens") or 0) * g("prompt")
                + int(u.get("output_tokens") or 0) * g("completion")
                + int(u.get("cache_read_input_tokens") or 0) * g("cache_read")
                + w5 * self.cw_rate(model, "5m") + w1 * self.cw_rate(model, "1h"))


def split_cw(u):
    """(5m tokens, 1h tokens) of one usage object's cache write."""
    cw = int(u.get("cache_creation_input_tokens") or 0)
    cc = u.get("cache_creation")
    if isinstance(cc, dict) and (cc.get("ephemeral_5m_input_tokens") is not None
                                 or cc.get("ephemeral_1h_input_tokens") is not None):
        w5 = int(cc.get("ephemeral_5m_input_tokens") or 0)
        w1 = int(cc.get("ephemeral_1h_input_tokens") or 0)
        rest = cw - w5 - w1
        if rest > 0:
            w5 += rest
        return w5, w1
    return cw, 0


# ── the figures ─────────────────────────────────────────────────────────────
class Pattern:
    def __init__(self):
        self.usd = 0.0
        self.by_project = {}
        self.offenders = {}   # key -> [usd, rows, project, stage]

    def add(self, key, project, stage, usd):
        self.usd += usd
        st = self.by_project.setdefault(project, {})
        st[stage] = st.get(stage, 0.0) + usd
        o = self.offenders.setdefault(key, [0.0, 0, project, stage])
        o[0] += usd
        o[1] += 1

    def out(self, rows_read, top_n):
        top = sorted(self.offenders.items(), key=lambda kv: (-kv[1][0], kv[0]))[:max(0, top_n)]
        return {"status": "ok", "rows_read": rows_read, "usd": round(self.usd, 6),
                "by_project": {p: {s: round(v, 6) for s, v in sorted(st.items())}
                               for p, st in sorted(self.by_project.items())},
                "top": [{"key": k, "project": v[2], "stage": v[3], "usd": round(v[0], 6), "rows": v[1]}
                        for k, v in top]}


def _read_csv(path):
    if not path or not os.path.exists(path):
        raise SourceError("%s absent" % (path or "(no path)"))
    try:
        with open(path, "r", errors="replace", newline="") as fh:
            rd = csv.DictReader(fh)
            if not rd.fieldnames:
                raise SourceError("%s has no header" % path)
            missing = [c for c in CSV_COLUMNS if c not in rd.fieldnames]
            if missing:
                raise SourceError("%s header lacks %s" % (path, ",".join(missing)))
            return list(rd)
    except (OSError, csv.Error) as exc:
        raise SourceError("%s unreadable: %s" % (path, type(exc).__name__))


def _key(row):
    return "%s|%s" % ((row.get("ticket") or "").strip(), (row.get("session_id") or "").strip())


def _where(row):
    return ((row.get("project") or "").strip() or "(unattributed)",
            (row.get("stage") or "").strip() or "(none)")


def _jsonl(path):
    out = []
    try:
        with open(path, errors="ignore") as fh:
            for line in fh:
                try:
                    o = json.loads(line)
                except ValueError:
                    continue
                if isinstance(o, dict):
                    out.append(o)
    except OSError:
        return None
    return out


def _responses(entries):
    """Assistant responses with usage, one per message id, in file order:
    (epoch, model, usage, tool names). A response written as one entry per
    content block counts once; its tool names are the union."""
    order, seen = [], {}
    for o in entries:
        m = o.get("message")
        if o.get("type") != "assistant" or not isinstance(m, dict) or not isinstance(m.get("usage"), dict):
            continue
        key = m.get("id") or o.get("requestId") or o.get("uuid")
        names = [c.get("name") for c in (m.get("content") or [])
                 if isinstance(c, dict) and c.get("type") == "tool_use"]
        if key is not None and key in seen:
            seen[key][3].extend(names)
            continue
        r = [_epoch(o.get("timestamp")), m.get("model") or "", m.get("usage"), list(names)]
        order.append(r)
        if key is not None:
            seen[key] = r
    return order


def _tool_result_bytes(entries):
    """The byte size of every tool_result block's text, in file order."""
    sizes = []
    for o in entries:
        m = o.get("message")
        if o.get("type") != "user" or not isinstance(m, dict) or not isinstance(m.get("content"), list):
            continue
        for c in m["content"]:
            if not isinstance(c, dict) or c.get("type") != "tool_result":
                continue
            body = c.get("content")
            if isinstance(body, str):
                text = body
            elif isinstance(body, list):
                text = "".join(x.get("text") or "" for x in body if isinstance(x, dict))
            else:
                text = ""
            sizes.append(len(text.encode("utf-8")))
    return sizes


def _find_session(cfg_dir, sid):
    """(main file, [subagent files]) of a session, or (None, [])."""
    if not sid or not re.match(r"^[A-Za-z0-9_.-]+$", sid):
        return None, []
    for main in sorted(glob.glob(os.path.join(cfg_dir, "projects", "*", sid + ".jsonl"))):
        subs = sorted(glob.glob(os.path.join(os.path.dirname(main), sid, "subagents", "agent-*.jsonl")))
        return main, subs
    return None, []


def price(csv_path, day, knobs, cfg_dir, prices_path, host=None):
    """The waste document of one UTC day. Raises SourceError for a bad CSV."""
    host = host or socket.gethostname()
    d0 = datetime.datetime.strptime(day, "%Y-%m-%d").replace(tzinfo=datetime.timezone.utc)
    start, end = d0.timestamp(), (d0 + datetime.timedelta(days=1)).timestamp()
    rows = _read_csv(csv_path)
    prices = Prices(prices_path)
    top_n = int(knobs["WASTE_TOP_N"])
    pats = {p: Pattern() for p in CSV_PATTERNS + TX_PATTERNS}

    # ── the CSV patterns ─────────────────────────────────────────────────────
    win = int(knobs["WASTE_REPEAT_WINDOW_S"])
    timed = []
    for i, r in enumerate(rows):
        ep = _epoch(_norm_iso(r.get("ts")))
        if ep is not None and start - win <= ep < end:
            timed.append((ep, i, r))
    timed.sort(key=lambda t: (t[0], t[1]))
    in_window = [t for t in timed if t[0] >= start]
    last_paid = {}
    for ep, _i, r in timed:
        fp = (r.get("guard_fp") or "").strip()
        paid = (r.get("row_source") or "").strip() not in UNPAID
        if not fp or not paid:
            continue
        prev = last_paid.get(fp)
        last_paid[fp] = ep
        if ep >= start and prev is not None and ep - prev <= win:
            p, s = _where(r)
            pats["repeat_prompt"].add(fp, p, s, _num(r.get("cost_usd")) or 0.0)
    for ep, _i, r in in_window:
        p, s = _where(r)
        cost = _num(r.get("cost_usd"))
        rc = (r.get("rc") or "").strip()
        if _INT.match(rc) and int(rc) != 0 and cost is not None and cost > 0:
            pats["error_call"].add(_key(r), p, s, cost)
        if is_ceiling_kill(r.get("note")):
            pats["ceiling_kill"].add(_key(r), p, s, cost or 0.0)

    # ── the transcript patterns ──────────────────────────────────────────────
    sessions = {}   # sid -> (newest epoch, row)
    for ep, _i, r in in_window:
        sid = (r.get("session_id") or "").strip()
        if (r.get("runner") or "").strip() != "claude" or not sid:
            continue
        if sid not in sessions or ep > sessions[sid][0]:
            sessions[sid] = (ep, r)
    cap = int(knobs["WASTE_TRANSCRIPT_MAX"])
    ordered = sorted(sessions.items(), key=lambda kv: (-kv[1][0], kv[0]))
    capped = max(0, len(ordered) - max(0, cap))
    ordered = ordered[:max(0, cap)]
    ttl5, ttl1 = int(knobs["WASTE_CACHE_TTL_5M_S"]), int(knobs["WASTE_CACHE_TTL_1H_S"])
    max_bytes = int(knobs["WASTE_TOOL_RESULT_MAX_KB"]) * 1024
    bpt = max(1, int(knobs["WASTE_BYTES_PER_TOKEN"]))
    ro_tools = set(t for t in re.split(r"[+,]", str(knobs["WASTE_READONLY_TOOLS"])) if t)
    read = missing = unpriced = 0
    for sid, (_ep, r) in ordered:
        main, subs = _find_session(cfg_dir, sid)
        main_entries = _jsonl(main) if main else None
        if main_entries is None:
            missing += 1
            continue
        read += 1
        key, (p, s) = _key(r), _where(r)
        files = [(main_entries, False)] + [(_jsonl(f) or [], True) for f in subs]
        parsed = [(_responses(e), e, sub) for e, sub in files]
        one_hour = any(split_cw(u)[1] > 0 for resp, _e, _s in parsed for _t, _m, u, _n in resp)
        ttl_s, ttl = (ttl1, "1h") if one_hour else (ttl5, "5m")
        session_model = next((m for resp, _e, _s in parsed for _t, m, _u, _n in resp if m), "")
        for resp, entries, sub in parsed:
            prev = None
            for t, model, u, _names in resp:
                w5, w1 = split_cw(u)
                if (w5 + w1) > 0 and prev is not None and t is not None and t - prev > ttl_s:
                    rate = prices.cw_rate(model or session_model, ttl)
                    if rate is None:
                        unpriced += 1
                    else:
                        pats["cache_rewrite_idle"].add(key, p, s, (w5 + w1) * rate)
                if t is not None:
                    prev = t
            big = [b for b in _tool_result_bytes(entries) if b > max_bytes]
            if big:
                rate = prices.cw_rate(session_model, "5m")
                if rate is None:
                    unpriced += 1
                else:
                    for b in big:
                        pats["tool_result_oversize"].add(key, p, s, b / float(bpt) * rate)
            if sub and resp:
                names = [n for _t, _m, _u, ns in resp for n in ns]
                if (names and all(n in ro_tools for n in names)
                        and all(prices.is_top(m) for _t, m, _u, _n in resp)):
                    usd = sum(prices.usage_usd(m, u) or 0.0 for _t, m, u, _n in resp)
                    pats["readonly_subagent_top"].add(key, p, s, usd)

    out = {
        "date": day,
        "window": {"from": d0.strftime("%Y-%m-%dT%H:%M:%SZ"),
                   "to": (d0 + datetime.timedelta(days=1)).strftime("%Y-%m-%dT%H:%M:%SZ")},
        "status": "ok",
        "source": {"csv": csv_path, "rows_read": len(in_window), "rows_in_file": len(rows),
                   "sessions_in_window": len(sessions), "sessions_capped": capped,
                   "transcripts_read": read, "transcripts_missing": missing,
                   "transcripts_unpriced": unpriced, "config_dir": cfg_dir, "host": host,
                   "prices": prices_path},
        "top_model": {"rule": "the highest completion price in the price table",
                      "models": prices.top_models()},
        "patterns": {},
        "knobs": dict(knobs),
        "overlap_note": OVERLAP_NOTE,
    }
    for pid in CSV_PATTERNS:
        out["patterns"][pid] = pats[pid].out(len(in_window), top_n)
    for pid in TX_PATTERNS:
        if read == 0:
            out["patterns"][pid] = {
                "status": "n/a", "rows_read": 0, "usd": None, "by_project": {}, "top": [],
                "unavailable": "n/a (%d of %d in-window claude sessions have a transcript on %s)"
                               % (read, len(sessions), host)}
        else:
            out["patterns"][pid] = pats[pid].out(read, top_n)
            if capped or missing:
                out["patterns"][pid]["incomplete"] = True
                out["patterns"][pid]["coverage"] = "%d of %d in-window claude sessions read" % (
                    read, len(sessions))
    out["patterns"]["tool_result_oversize"]["estimate"] = True
    return out


def main(argv):
    import argparse
    ap = argparse.ArgumentParser(prog="waste_lane.py", add_help=True)
    ap.add_argument("--csv", required=True)
    ap.add_argument("--date", required=True)
    ap.add_argument("--prices", required=True)
    ap.add_argument("--config-dir", default=os.environ.get("CLAUDE_CONFIG_DIR")
                    or os.path.join(os.path.expanduser("~"), ".claude"))
    ap.add_argument("--host", default=None)
    try:
        a = ap.parse_args(argv)
        datetime.datetime.strptime(a.date, "%Y-%m-%d")
    except SystemExit:
        return 2
    except ValueError:
        sys.stderr.write("waste_lane: --date %r is not YYYY-MM-DD\n" % a.date)
        return 2
    try:
        doc = price(a.csv, a.date, knobs_from_env(os.environ), a.config_dir, a.prices, a.host)
    except SourceError as exc:
        sys.stderr.write("waste_lane: %s\n" % exc)
        return 1
    json.dump(doc, sys.stdout, indent=1)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
