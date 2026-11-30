#!/usr/bin/env python3
"""Fake `gh api` for tests/flaky-e2e-ledger.bh-10652-test.sh. No network.

env FE_FX = the state dir, FE_CALLS = the call log, FE_ADMIN = the admin
fixture token (a call carrying it logs tok=admin).
Routes (any owner/repo):
  actions/workflows/<file>/runs   gh/runs.<file>.json: a list of runs; filters
                                  branch, event, status (completed | success),
                                  per_page, page; newest created_at first
  actions/runs                    every workflow (bin/flaky-detect.sh's own
                                  listing): empty
  actions/runs/<id>/artifacts     gh/arts.<id>.json (a list), none = []
  actions/artifacts/<id>/zip      the bytes of gh/zip.<id>
  compare/<a>...<b>               gh/compare.<a>.<b>.json
  actions/variables[/<name>]      `-i` GET/POST/PATCH over gh/var.<repo>.<name>
A file gh/<name>.fail makes that read fail. Anything else: GH-UNKNOWN, rc 1."""
import json, os, re, subprocess, sys

fx = os.environ["FE_FX"]
calls = os.environ["FE_CALLS"]
tok = "admin" if os.environ.get("GH_TOKEN", "") == os.environ.get("FE_ADMIN", "-") else "other"
args = sys.argv[1:]
if not args or args[0] != "api":
    open(calls, "a").write("GH-UNKNOWN %s\n" % " ".join(args))
    sys.exit(1)
args = args[1:]
inc = False; method = None; fields = {}; jqf = None; path = None
i = 0
while i < len(args):
    a = args[i]
    if a == "-i":
        inc = True
    elif a == "-X":
        method = args[i + 1]; i += 1
    elif a in ("-f", "-F", "--raw-field", "--field"):
        k, _, v = args[i + 1].partition("="); fields[k] = v; i += 1
    elif a == "-q":
        jqf = args[i + 1]; i += 1
    elif a == "-H":
        i += 1
    elif path is None and not a.startswith("-"):
        path = a
    i += 1
method = method or ("POST" if fields and not jqf else "GET")
open(calls, "a").write("GH %s %s tok=%s | %s\n" % (method, path, tok, " ".join("%s=%s" % kv for kv in sorted(fields.items()))))
G = os.path.join(fx, "gh")


def gfile(name):
    return os.path.join(G, name)


def out(obj):
    text = json.dumps(obj)
    if jqf:
        r = subprocess.run(["jq", "-r", jqf], input=text, capture_output=True, text=True)
        if r.returncode != 0:
            sys.exit(1)
        sys.stdout.write(r.stdout)
    else:
        sys.stdout.write(text + "\n")
    sys.exit(0)


def reply(code, body=""):
    sys.stdout.write("HTTP/2 %d X\r\n\r\n%s\n" % (code, body))
    sys.exit(0 if code < 400 else 1)


m = re.match(r"^repos/([^/]+/[^/]+)/(.*)$", path or "")
if not m:
    open(calls, "a").write("GH-UNKNOWN %s\n" % path); sys.exit(1)
repo, rest = m.group(1), m.group(2)

mm = re.match(r"^actions/workflows/([^/]+)/runs$", rest)
if mm:
    wf = mm.group(1)
    if os.path.exists(gfile("runs.%s.fail" % wf)):
        sys.exit(1)
    runs = json.load(open(gfile("runs.%s.json" % wf))) if os.path.exists(gfile("runs.%s.json" % wf)) else []
    if "branch" in fields: runs = [r for r in runs if r.get("head_branch") == fields["branch"]]
    if "event" in fields: runs = [r for r in runs if r.get("event") == fields["event"]]
    if fields.get("status") == "completed": runs = [r for r in runs if r.get("status") == "completed"]
    if fields.get("status") == "success": runs = [r for r in runs if r.get("conclusion") == "success"]
    runs.sort(key=lambda r: r.get("created_at", ""), reverse=True)
    per = int(fields.get("per_page", "30")); page = int(fields.get("page", "1"))
    out({"workflow_runs": runs[(page - 1) * per: page * per]})

if rest == "actions/runs":
    out({"workflow_runs": []})

mm = re.match(r"^actions/runs/([0-9]+)/artifacts$", rest)
if mm:
    rid = mm.group(1)
    if os.path.exists(gfile("arts.%s.fail" % rid)):
        sys.exit(1)
    arts = json.load(open(gfile("arts.%s.json" % rid))) if os.path.exists(gfile("arts.%s.json" % rid)) else []
    out({"total_count": len(arts), "artifacts": arts})

mm = re.match(r"^actions/artifacts/([0-9]+)/zip$", rest)
if mm:
    z = gfile("zip.%s" % mm.group(1))
    if not os.path.exists(z):
        sys.exit(1)
    sys.stdout.buffer.write(open(z, "rb").read())
    sys.exit(0)

mm = re.match(r"^compare/([0-9a-f]+)\.\.\.([0-9a-f]+)$", rest)
if mm:
    c = gfile("compare.%s.%s.json" % (mm.group(1), mm.group(2)))
    if not os.path.exists(c):
        sys.exit(1)
    out(json.load(open(c)))

mm = re.match(r"^actions/variables(?:/([A-Za-z0-9_]+))?$", rest)
if mm and inc:
    if os.path.exists(gfile("var.fail")):
        reply(500, "{}")
    name = mm.group(1) or fields.get("name", "")
    vf = gfile("var.%s.%s" % (repo.replace("/", "_"), name))
    if method == "GET":
        if os.path.exists(vf):
            reply(200, json.dumps({"name": name, "value": open(vf).read()}))
        reply(404, '{"message":"Not Found"}')
    if method in ("POST", "PATCH"):
        open(vf, "w").write(fields.get("value", ""))
        reply(201 if method == "POST" else 204, "{}")

open(calls, "a").write("GH-UNKNOWN %s %s\n" % (method, path))
if inc:
    reply(404, '{"message":"Not Found"}')
sys.exit(1)
