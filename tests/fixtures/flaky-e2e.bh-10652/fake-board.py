#!/usr/bin/env python3
"""Fake `curl` for tests/flaky-e2e-ledger.bh-10652-test.sh: the product board
at https://board.example/api/board, the routes bin/lib/tracker/board.sh calls.
No network: any other URL is logged CURL-OTHER and fails like curl -f (22).

env FE_FX = the state dir (board.json), FE_CALLS = the call log.
  GET  /boards                -> [{"id":"b1"}]
  GET  /boards/b1/tickets     -> every ticket
  POST /boards/b1/tickets     -> a new ticket t<N> / FX-<N>, status todo; a
                                 replayed Idempotency-Key answers the same one.
                                 board.create.fail = HTTP 500
  GET  /tickets/<id>          -> {"ticket": ...}; board.read.fail = HTTP 500
Each POST logs its Idempotency-Key and X-Origin headers."""
import json, os, sys

fx = os.environ["FE_FX"]; calls = os.environ["FE_CALLS"]
args = sys.argv[1:]
method = "GET"; headers = {}; data = None; url = None
i = 0
while i < len(args):
    a = args[i]
    if a == "-X":
        method = args[i + 1]; i += 1
    elif a == "-H":
        k, _, v = args[i + 1].partition(":"); headers[k.strip().lower()] = v.strip(); i += 1
    elif a == "--data-binary":
        data = args[i + 1]; i += 1
    elif a == "--max-time":
        i += 1
    elif a.startswith("http"):
        url = a
    i += 1
BASE = "https://board.example/api/board"
if not url or not url.startswith(BASE + "/"):
    open(calls, "a").write("CURL-OTHER %s %s\n" % (method, url)); sys.exit(22)
route = url[len(BASE):]
open(calls, "a").write("CURL %s %s idem=%s origin=%s\n" % (method, route, headers.get("idempotency-key", "-"), headers.get("x-origin", "-")))
bf = os.path.join(fx, "board.json")
st = json.load(open(bf)) if os.path.exists(bf) else {"tickets": [], "next": 1}


def save():
    json.dump(st, open(bf, "w"))


def show(t):
    return {k: t[k] for k in ("id", "key", "title", "status")}


if method == "GET" and route == "/boards":
    print('[{"id":"b1"}]'); sys.exit(0)
if method == "GET" and route == "/boards/b1/tickets":
    print(json.dumps([show(t) for t in st["tickets"]])); sys.exit(0)
if method == "POST" and route == "/boards/b1/tickets":
    if os.path.exists(os.path.join(fx, "board.create.fail")):
        sys.exit(22)
    idem = headers.get("idempotency-key", "")
    for t in st["tickets"]:
        if idem and t.get("idem") == idem:
            print(json.dumps({"id": t["id"], "key": t["key"]})); sys.exit(0)
    body = json.load(open(data[1:]))
    n = st["next"]; st["next"] = n + 1
    t = {"id": "t%d" % n, "key": "FX-%d" % n, "title": body.get("title", ""), "status": "todo", "idem": idem,
         "description": body.get("description", "")}
    st["tickets"].append(t); save()
    print(json.dumps({"id": t["id"], "key": t["key"]})); sys.exit(0)
if method == "GET" and route.startswith("/tickets/"):
    if os.path.exists(os.path.join(fx, "board.read.fail")):
        sys.exit(22)
    tid = route[len("/tickets/"):]
    for t in st["tickets"]:
        if t["id"] == tid:
            print(json.dumps({"ticket": dict(show(t), description=t.get("description", ""))})); sys.exit(0)
    sys.exit(22)
open(calls, "a").write("CURL-UNKNOWN %s %s\n" % (method, route))
sys.exit(22)
