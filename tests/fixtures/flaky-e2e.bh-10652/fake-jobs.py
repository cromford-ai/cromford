#!/usr/bin/env python3
"""Stateful fake of the jobs worker routes bin/lib/flaky-e2e.sh and
bin/flaky-tier.sh call (tests/flaky-e2e-ledger.bh-10652-test.sh).

argv: <state dir> <calls log> <METHOD> <path> [json body]
rc 0 + body on stdout; rc 1 = transport failure; rc 2 = 404.
A file <state>/fail.<name> makes that route fail (rc 1)."""
import json, os, sys, urllib.parse

st, calls, method, path = sys.argv[1:5]
body = sys.argv[5] if len(sys.argv) > 5 else ""
NOW = "2026-11-28 12:00:00"
with open(calls, "a") as f:
    f.write("JOBS %s %s %s\n" % (method, path, body))


def load(name, default):
    p = os.path.join(st, name)
    if not os.path.exists(p):
        return default
    with open(p) as f:
        return json.load(f)


def save(name, v):
    with open(os.path.join(st, name), "w") as f:
        json.dump(v, f)


def fail(name):
    return os.path.exists(os.path.join(st, "fail." + name))


u = urllib.parse.urlsplit(path)
q = dict(urllib.parse.parse_qsl(u.query, keep_blank_values=True))
p = u.path

if method == "GET" and p.startswith("/api/settings/"):
    key = p[len("/api/settings/"):]
    if fail("settings") or fail("settings." + key):
        sys.exit(1)
    rows = {}
    sp = os.path.join(st, "settings.tsv")
    if os.path.exists(sp):
        for line in open(sp):
            if "\t" in line:
                k, v = line.rstrip("\n").split("\t", 1)
                rows[k] = v
    if key in rows:
        print(json.dumps({"setting": {"key": key, "value": rows[key]}}))
    else:
        print(json.dumps({"setting": None}))
    sys.exit(0)

if method == "GET" and p == "/api/metrics/flakes":
    if fail("flakes"):
        sys.exit(1)
    rows = load("flakes.json", [])
    out = [r for r in rows if (not q.get("repo") or r["repo"] == q["repo"]) and (not q.get("since") or r.get("day", "") >= q["since"])]
    out.sort(key=lambda r: r.get("day", ""), reverse=True)
    print(json.dumps({"flakes": out[: int(q.get("limit", "200"))]}))
    sys.exit(0)

if method == "PUT" and p == "/api/metrics/flakes":
    if fail("flake-put"):
        sys.exit(1)
    b = json.loads(body)
    rows = load("flakes.json", [])
    rows = [r for r in rows if (r["repo"], r["workflow"], r["test"], r["head"]) != (b["repo"], b["workflow"], b["test"], b["head"])]
    rows.append({"day": b.get("day", ""), "repo": b["repo"], "workflow": b["workflow"], "test": b["test"], "head": b["head"], "kind": b.get("kind", "red")})
    save("flakes.json", rows)
    print('{"upserted":1}')
    sys.exit(0)

if method == "GET" and p == "/api/metrics/flakes/quarantine/changes":
    if fail("changes"):
        sys.exit(1)
    ch = [c for c in load("changes.json", []) if c["repo"] == q.get("repo") and c["test"] == q.get("test")]
    print(json.dumps({"changes": list(reversed(ch))[: int(q.get("limit", "50"))]}))
    sys.exit(0)

if method == "GET" and p == "/api/metrics/flakes/quarantine":
    repo = q.get("repo", "")
    if fail("rows") or fail("rows." + repo.replace("/", "_")):
        sys.exit(1)
    rows = [r for r in load("q.json", []) if r["repo"] == repo]
    print(json.dumps({"rows": rows}))
    sys.exit(0)

if method == "PUT" and p == "/api/metrics/flakes/quarantine":
    if fail("qput"):
        sys.exit(1)
    b = json.loads(body)
    # BH-11760: the real route refuses an active=1 write with no owner.
    if b["active"] == 1 and not b.get("owner"):
        sys.exit(22)
    rows = load("q.json", [])
    before = None
    for r in rows:
        if r["repo"] == b["repo"] and r["test"] == b["test"]:
            before = r["active"]
    rows = [r for r in rows if not (r["repo"] == b["repo"] and r["test"] == b["test"])]
    rows.append({"repo": b["repo"], "test": b["test"], "active": b["active"], "actor": b["actor"], "reason": b["reason"], "updated_at": NOW, "owner": b.get("owner")})
    save("q.json", rows)
    ch = load("changes.json", [])
    ch.append({"repo": b["repo"], "test": b["test"], "before_active": before, "after_active": b["active"], "actor": b["actor"], "reason": b["reason"], "at": NOW})
    save("changes.json", ch)
    print('{"ok":true}')
    sys.exit(0)

if method == "GET" and p == "/api/ledger":
    if fail("ledger"):
        sys.exit(1)
    led = load("ledger.json", {})
    k = q.get("kind", "") + "|" + q.get("key", "")
    if k not in led:
        sys.exit(2)
    print(json.dumps({"ledger": led[k]}))
    sys.exit(0)

if method == "PUT" and p == "/api/ledger":
    if fail("ledger-put"):
        sys.exit(1)
    b = json.loads(body)
    led = load("ledger.json", {})
    led[b["kind"] + "|" + b["key"]] = {"status": b["status"], "detail": b.get("detail", "")}
    save("ledger.json", led)
    print('{"ok":true}')
    sys.exit(0)

# every other route (suite quarantine, nightly reads): not served
sys.exit(1)
