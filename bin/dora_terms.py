"""bin/dora_terms.py — the DORA digest's terms block.

The cost equation of a merged PR, per project and fleet, week against week:

  USD per PR = jobs per PR * calls per job * tokens per call * USD per token

Pure: it reads two files and two loaded documents and returns a dict.
bin/dora-digest.py calls block() and text_lines() and never lets an exception
out of this block.

SOURCES.
  state/cost/fleet-cost.csv   the hub rollup's cost rows, read BY HEADER NAME:
                              ts, project, model, input_toks, output_toks,
                              cache_read, cache_write, cost_usd, job_id.
  logs/merge-conductor.log    `MERGED <repo>#<n>` lines, DISTINCT <repo>#<n>,
                              mapped to a project through fleet.conf (an
                              unknown repo is its own row).
  GET /api/price-audit        the price versions (kind model), and
  state/model-prices.json     the current price table: together they give the
                              rates of each model at the price date.

WINDOWS. cur = [until - days, until]; prior = [until - 2*days, until - days).
A window that starts before the first stamped line of the conductor log has
merged = None: a short log is never read as a complete count.

FIGURES, per window:
  merged          DISTINCT merged PRs
  calls           cost rows (every row, with or without a job id)
  jobs            DISTINCT job_id values; '' and '-' are not a job id
  tokens          sums of input, output, cache read, cache write, and total
  usd             sum of cost_usd (an empty cost_usd adds $0, counted in
                  unpriced_rows)
  jobs_per_pr     jobs / merged
  calls_per_job   calls / jobs
  tokens_per_call each token sum / calls
  usd_per_mtok    usd / tokens.total * 1e6
  usd_per_pr      usd / merged
  usd_per_pr_at_date
                  each row's tokens at its model's list rates in force at the
                  end of the price date, summed, / merged. A row with 0 tokens
                  and a cost keeps its recorded cost (kept_recorded_rows).
A 0 or None denominator gives None, never 0. The four terms multiply back to
usd_per_pr (calls_per_job counts calls with no job id for that reason).

STATUS. ok; absent (no csv); error (a needed column is missing, or the read
failed). absent and error carry `unavailable = "n/a (...)"` and no figure.
"""
import csv
import datetime
import json
import os
import re

COLUMNS = ["ts", "project", "model", "input_toks", "output_toks", "cache_read",
           "cache_write", "cost_usd", "job_id"]
TOKEN_KEYS = [("input", "input_toks"), ("output", "output_toks"),
              ("cache_read", "cache_read"), ("cache_write", "cache_write")]
RATE_KEYS = [("input", "prompt"), ("output", "completion"),
             ("cache_read", "cache_read"), ("cache_write", "cache_write")]
SOURCE_NAME = "state/cost/fleet-cost.csv"
NOT_A_JOB = ("", "-")
UNATTRIB = "(unattributed)"
# The same two regexes as source 2 of bin/dora-digest.py.
RE_STAMP = re.compile(r"^(\d{4}-\d{2}-\d{2}) (\d{2}:\d{2}:\d{2})Z\s")
RE_MERGED = re.compile(r"(?:^|\s)MERGED ([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)#(\d+)\s")
PRICE_RULE = ("each row's own model at its list rates in force at <price_date>T23:59:59Z: "
              "the price_audit row with the highest version effective by then (new), else "
              "the lowest later version's old rates, else, for a model with no audit row, "
              "the current state/model-prices.json row when its effective_at is absent or "
              "by then; a null rate is 0 (as cost_price_tokens); no cliff, no 1h write")


def _norm_iso(s):
    """Any instant the rows carry -> 'YYYY-MM-DDTHH:MM:SSZ', or None."""
    if not s:
        return None
    s = str(s).strip()
    if s.endswith("+00:00"):
        s = s[:-6] + "Z"
    m = re.match(r"^(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2}:\d{2})(?:\.\d+)?Z?$", s)
    return "%sT%sZ" % (m.group(1), m.group(2)) if m else None


def _num(s):
    try:
        v = float(s)
    except (TypeError, ValueError):
        return None
    return v if v == v else None


def _shift(iso, days):
    u = datetime.datetime.strptime(iso, "%Y-%m-%dT%H:%M:%SZ")
    return (u + datetime.timedelta(days=days)).strftime("%Y-%m-%dT%H:%M:%SZ")


def _date_end(d):
    """'YYYY-MM-DD' -> 'YYYY-MM-DDT23:59:59Z', or None for anything else."""
    if not isinstance(d, str) or not re.match(r"^\d{4}-\d{2}-\d{2}$", d):
        return None
    try:
        datetime.datetime.strptime(d, "%Y-%m-%d")
    except ValueError:
        return None
    return d + "T23:59:59Z"


def _rates(doc):
    """A price document -> {prompt, completion, cache_read, cache_write}; a null rate is 0."""
    if not isinstance(doc, dict):
        return None
    out = {}
    for _, k in RATE_KEYS:
        v = doc.get(k)
        if v is None:
            out[k] = 0.0
        else:
            v = _num(v)
            if v is None:
                return None
            out[k] = v
    return out


def price_at(model, date, audit_rows, current):
    """The rates of `model` at the end of `date` ('YYYY-MM-DD'), and the rule that
    gave them: (rates, 'audit-new'|'audit-old'|'current') or (None, 'none')."""
    end = _date_end(date)
    if end is None:
        return None, "none"
    rows = [r for r in (audit_rows or [])
            if isinstance(r, dict) and r.get("kind") == "model" and r.get("key") == model]
    if rows:
        before = [r for r in rows if (_norm_iso(r.get("effective_at")) or "9999") <= end]
        if before:
            r = max(before, key=lambda x: int(x.get("version") or 0))
            rates = _rates(r.get("new"))
            return (rates, "audit-new") if rates else (None, "none")
        r = min(rows, key=lambda x: int(x.get("version") or 0))
        if r.get("old") is not None:
            rates = _rates(r.get("old"))
            return (rates, "audit-old") if rates else (None, "none")
        return None, "none"
    cur = (current or {}).get(model)
    if isinstance(cur, dict):
        eff = cur.get("effective_at")
        if eff is None or (_norm_iso(eff) or "9999") <= end:
            rates = _rates(cur)
            if rates:
                return rates, "current"
    return None, "none"


def load_audit_doc(doc):
    """A /api/price-audit answer -> {status, rows, limit, reason}. A page as long
    as the limit the worker applied is status capped: older versions may be cut."""
    if not isinstance(doc, dict) or not isinstance(doc.get("rows"), list):
        return {"status": "error", "rows": None, "limit": None,
                "reason": "the price_audit answer has no rows list"}
    rows, limit = doc["rows"], doc.get("limit")
    if not isinstance(limit, int) or limit <= 0:
        return {"status": "error", "rows": None, "limit": None,
                "reason": "the price_audit answer has no limit"}
    if len(rows) >= limit:
        return {"status": "capped", "rows": rows, "limit": limit,
                "reason": "the price_audit read is capped (%d rows of limit %d)" % (len(rows), limit)}
    return {"status": "ok", "rows": rows, "limit": limit, "reason": None}


def load_audit(path, status, why=""):
    """The shell's fetch status (ok|error|off) and file -> load_audit_doc's dict."""
    if status != "ok":
        return {"status": status or "off", "rows": None, "limit": None,
                "reason": "the price_audit read is %s%s" % (status or "off", " (%s)" % why if why else "")}
    try:
        with open(path, "r", errors="replace") as fh:
            return load_audit_doc(json.load(fh))
    except (OSError, ValueError) as exc:
        return {"status": "error", "rows": None, "limit": None,
                "reason": "the price_audit answer is unreadable (%s)" % type(exc).__name__}


def load_prices(path):
    """state/model-prices.json -> {status, per_token, path}."""
    try:
        with open(path, "r", errors="replace") as fh:
            doc = json.load(fh)
        pt = doc.get("per_token") if isinstance(doc, dict) else None
        if isinstance(pt, dict):
            return {"status": "ok", "per_token": pt, "path": path}
        return {"status": "error", "per_token": None, "path": path}
    except (OSError, ValueError, TypeError):
        return {"status": "error", "per_token": None, "path": path}


def _bucket():
    return {"merged": None, "merged_unavailable": None, "calls": 0, "_jobs": set(),
            "tokens": {"input": 0, "output": 0, "cache_read": 0, "cache_write": 0},
            "usd": 0.0, "unpriced_rows": 0,
            "usd_at_date": 0.0, "kept_recorded_rows": 0, "_no_price": {}}


def _div(a, b):
    if a is None or b is None or not b:
        return None
    return round(a / b, 9)


def _finish(b, merged, merged_why, price_why):
    b["merged"], b["merged_unavailable"] = merged, merged_why
    jobs = len(b.pop("_jobs"))
    no_price = b.pop("_no_price")
    b["jobs"] = jobs
    b["tokens"]["total"] = sum(b["tokens"].values())
    b["usd"] = round(b["usd"], 6)
    b["jobs_per_pr"] = _div(jobs, merged)
    b["calls_per_job"] = _div(b["calls"], jobs)
    b["tokens_per_call"] = {k: _div(v, b["calls"]) for k, v in b["tokens"].items()}
    b["usd_per_mtok"] = _div(b["usd"] * 1e6, b["tokens"]["total"])
    b["usd_per_pr"] = _div(b["usd"], merged)
    why = price_why
    if why is None and no_price:
        names = sorted(no_price, key=lambda m: (-no_price[m], m))
        why = "no price at the date for %s (%d row(s))" % (
            ", ".join(n or "(no model)" for n in names[:3]) + (" and %d more" % (len(names) - 3) if len(names) > 3 else ""),
            sum(no_price.values()))
    if why is None and merged is None:
        why = "merged is n/a"
    if why is None and not merged:
        why = "0 merged"
    if why is None:
        b["usd_at_date"] = round(b["usd_at_date"], 6)
        b["usd_per_pr_at_date"] = _div(b["usd_at_date"], merged)
    else:
        b["usd_at_date"] = None
        b["usd_per_pr_at_date"] = None
    b["at_date_unavailable"] = why
    return b


def _merges(mc_log, repo_proj, windows):
    """-> ({window: {project: set(pr)}} or None, why, log_starts, lines_in_window)."""
    if not mc_log or not os.path.exists(mc_log):
        return None, "logs/merge-conductor.log absent", None, 0
    first = None
    seen = 0
    out = {w: {} for w in windows}
    with open(mc_log, "r", errors="replace") as fh:
        for line in fh:
            m = RE_STAMP.match(line)
            if not m:
                continue
            ts = "%sT%sZ" % (m.group(1), m.group(2))
            if first is None or ts < first:
                first = ts
            for w, (since, until, incl) in windows.items():
                if since <= ts and (ts <= until if incl else ts < until):
                    seen += 1
                    g = RE_MERGED.search(line)
                    if g:
                        p = repo_proj.get(g.group(1)) or g.group(1)
                        out[w].setdefault(p, set()).add("%s#%s" % (g.group(1), g.group(2)))
    return out, None, first, seen


def block(fc_path, mc_log, repo_proj, until_iso, days, price_date, audit, prices):
    """The terms block. Never raises for a bad file: status says why."""
    until = _norm_iso(until_iso) or until_iso
    days = int(days)
    out = {"status": "ok", "days": days, "price_date": price_date,
           "cur": None, "prior": None, "fleet": None, "projects": None, "unavailable": None,
           "source": {
               "fleet_cost": {"path": fc_path, "name": SOURCE_NAME, "columns": COLUMNS,
                              "rows_read": 0, "rows_in_window": 0},
               "merges": {"path": mc_log, "regex": RE_MERGED.pattern, "lines_in_window": 0,
                          "log_starts": None,
                          "counted_by": "DISTINCT <repo>#<pr> of 'MERGED <repo>#<n>' lines; "
                                        "repo -> project by fleet.conf"},
               "prices": {"audit_status": (audit or {}).get("status") or "off",
                          "audit_rows": len((audit or {}).get("rows") or []),
                          "prices_file": (prices or {}).get("path"),
                          "prices_status": (prices or {}).get("status") or "absent",
                          "rule": PRICE_RULE, "unavailable": None},
           }}
    try:
        cur_since, prior_since = _shift(until, -days), _shift(until, -2 * days)
    except (TypeError, ValueError):
        out.update(status="error", unavailable="n/a (the window end %r is not a timestamp)" % until_iso)
        return out
    out["cur"] = {"since": cur_since, "until": until}
    out["prior"] = {"since": prior_since, "until": cur_since}
    windows = {"cur": (cur_since, until, True), "prior": (prior_since, cur_since, False)}

    if not fc_path or not os.path.exists(fc_path):
        out.update(status="absent", unavailable="n/a (source %s absent)" % SOURCE_NAME)
        return out

    # The constant-price figure needs every one of these; the first that fails
    # makes it n/a for every bucket, with the reason.
    price_why = None
    if _date_end(price_date) is None:
        price_why = "the price date %r is not YYYY-MM-DD" % (price_date,)
    elif (audit or {}).get("status") != "ok":
        price_why = (audit or {}).get("reason") or "the price_audit read is off"
    elif (prices or {}).get("status") != "ok":
        price_why = "state/model-prices.json is unreadable"
    out["source"]["prices"]["unavailable"] = price_why
    price_cache = {}

    def rates_of(model):
        if model not in price_cache:
            price_cache[model] = price_at(model, price_date, audit["rows"], prices["per_token"])[0]
        return price_cache[model]

    fleet = {w: _bucket() for w in windows}
    projects = {}
    try:
        with open(fc_path, "r", errors="replace", newline="") as fh:
            rd = csv.DictReader(fh)
            missing = [c for c in COLUMNS if c not in (rd.fieldnames or [])]
            if missing:
                out.update(status="error",
                           unavailable="n/a (%s header lacks %s)" % (SOURCE_NAME, ",".join(missing)))
                return out
            for row in rd:
                out["source"]["fleet_cost"]["rows_read"] += 1
                ts = _norm_iso(row.get("ts"))
                if not ts:
                    continue
                if cur_since <= ts <= until:
                    w = "cur"
                elif prior_since <= ts < cur_since:
                    w = "prior"
                else:
                    continue
                out["source"]["fleet_cost"]["rows_in_window"] += 1
                p = (row.get("project") or "").strip() or UNATTRIB
                model = (row.get("model") or "").strip()
                job = (row.get("job_id") or "").strip()
                c = _num(row.get("cost_usd"))
                toks = {k: int(_num(row.get(col)) or 0) for k, col in TOKEN_KEYS}
                ttot = sum(toks.values())
                at = None
                if price_why is None:
                    if ttot == 0:
                        at = c or 0.0
                    else:
                        r = rates_of(model)
                        if r is not None:
                            at = sum(toks[k] * r[rk] for k, rk in RATE_KEYS)
                for b in (fleet[w], projects.setdefault(p, {x: _bucket() for x in windows})[w]):
                    b["calls"] += 1
                    if job not in NOT_A_JOB:
                        b["_jobs"].add(job)
                    for k in toks:
                        b["tokens"][k] += toks[k]
                    if c is None:
                        b["unpriced_rows"] += 1
                    else:
                        b["usd"] += c
                    if price_why is None:
                        if ttot == 0 and c:
                            b["kept_recorded_rows"] += 1
                        if at is None:
                            b["_no_price"][model] = b["_no_price"].get(model, 0) + 1
                        else:
                            b["usd_at_date"] += at
    except (OSError, csv.Error) as exc:
        out.update(status="error", unavailable="n/a (%s unreadable: %s)" % (SOURCE_NAME, type(exc).__name__))
        return out

    merges, mwhy, first, seen = _merges(mc_log, repo_proj or {}, windows)
    out["source"]["merges"].update(lines_in_window=seen, log_starts=first)
    for p in (merges or {}).get("cur", {}).keys() | (merges or {}).get("prior", {}).keys():
        projects.setdefault(p, {x: _bucket() for x in windows})

    def merged_of(w, p):
        if merges is None:
            return None, "n/a (%s)" % mwhy
        if first is None or first > windows[w][0]:
            return None, "n/a (log starts %s)" % (first or "never")
        if p is None:
            return sum(len(v) for v in merges[w].values()), None
        return len(merges[w].get(p, ())), None

    out["fleet"] = {w: _finish(fleet[w], *merged_of(w, None), price_why) for w in windows}
    out["fleet"]["source"] = ("fleet-cost.csv rows + merge-conductor.log merges + "
                              "price_audit/model-prices.json at the price date")
    out["projects"] = {p: {w: _finish(v[w], *merged_of(w, p), price_why) for w in windows}
                       for p, v in sorted(projects.items())}
    return out


def _f(v, fmt):
    return "n/a" if v is None else fmt % v


def _usd(v):
    return "n/a" if v is None else "$%.2f" % v


def _tok(v):
    if v is None:
        return "n/a"
    if v >= 1e6:
        return "%.1fM" % (v / 1e6)
    if v >= 1e3:
        return "%.1fk" % (v / 1e3)
    return "%d" % round(v)


def _toks(t):
    return "in %s out %s cr %s cw %s" % (_tok(t["input"]), _tok(t["output"]),
                                        _tok(t["cache_read"]), _tok(t["cache_write"]))


def _line(name, b, days, date):
    c, p = b["cur"], b["prior"]
    s = ("terms %s %dd (prior %dd): merged %s (%s), jobs/PR %s (%s), calls/job %s (%s), "
         "tok/call %s (%s), $/PR %s (%s), $/PR @%s %s (%s)"
         % (name, days, days, _f(c["merged"], "%d"), _f(p["merged"], "%d"),
            _f(c["jobs_per_pr"], "%.2f"), _f(p["jobs_per_pr"], "%.2f"),
            _f(c["calls_per_job"], "%.1f"), _f(p["calls_per_job"], "%.1f"),
            _toks(c["tokens_per_call"]), _toks(p["tokens_per_call"]),
            _usd(c["usd_per_pr"]), _usd(p["usd_per_pr"]),
            date, _usd(c["usd_per_pr_at_date"]), _usd(p["usd_per_pr_at_date"])))
    kept = c["kept_recorded_rows"] + p["kept_recorded_rows"]
    if kept:
        s += ", %d row(s) kept at recorded cost" % kept
    return s + " [src fleet-cost.csv+merge-conductor.log+price_audit]"


def text_lines(b, max_rows):
    """One fleet line and at most max_rows project lines, by cur merged then cur $."""
    if b.get("status") != "ok":
        return ["terms: " + (b.get("unavailable") or "n/a (%s)" % b.get("status"))]
    days, date = b["days"], b["price_date"]
    L = [_line("(fleet)", b["fleet"], days, date)]
    projs = sorted(b["projects"].items(),
                   key=lambda kv: (-(kv[1]["cur"]["merged"] if kv[1]["cur"]["merged"] is not None else -1),
                                   -kv[1]["cur"]["usd"], kv[0]))
    for k, v in projs[:max(0, int(max_rows))]:
        L.append(_line(k, v, days, date))
    return L
