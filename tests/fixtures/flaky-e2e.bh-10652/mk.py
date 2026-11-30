#!/usr/bin/env python3
"""Fixture builder for tests/flaky-e2e-ledger.bh-10652-test.sh.

  mk.py record <out.json> <shape a|b> <entry>...
      entry = <file>|<title>|<status>|<attempt statuses, comma list>
      shape a: {"tests":[{id, file, title, status, attempts:[{status}]}]}
      shape b: [{location:{file}, title, outcome, results:[{status}]}]
      an entry whose file is `-` has no id, no file and no title
  mk.py run <state dir> <workflow file> <id> <sha> <branch> <event> <conclusion> <created> <record.json|->...
      appends a completed run to gh/runs.<workflow>.json and one artifact
      e2e-result-shard-<n> per record (a zip holding record.json); `-` = an
      artifact whose zip holds a record.json that is not JSON"""
import json, os, sys, zipfile

cmd = sys.argv[1]
if cmd == "record":
    out, shape = sys.argv[2], sys.argv[3]
    ents = []
    for e in sys.argv[4:]:
        f, t, s, att = (e.split("|") + ["", "", "", ""])[:4]
        atts = [{"status": x} for x in att.split(",") if x]
        if f == "-":
            ents.append({"status": s, "attempts": atts} if shape == "a" else {"outcome": s, "results": atts})
        elif shape == "a":
            ents.append({"id": "%s > %s" % (f, t), "file": f, "title": t, "status": s, "attempts": atts})
        else:
            ents.append({"location": {"file": f, "line": 3}, "title": t, "outcome": s, "results": atts})
    json.dump({"tests": ents} if shape == "a" else ents, open(out, "w"))
elif cmd == "run":
    st, wf, rid, sha, br, ev, co, cr = sys.argv[2:10]
    recs = sys.argv[10:]
    g = os.path.join(st, "gh"); os.makedirs(g, exist_ok=True)
    rf = os.path.join(g, "runs.%s.json" % wf)
    runs = json.load(open(rf)) if os.path.exists(rf) else []
    runs.append({"id": int(rid), "run_attempt": 1, "head_sha": sha, "head_branch": br, "event": ev,
                 "status": "completed", "conclusion": co, "created_at": cr})
    json.dump(runs, open(rf, "w"))
    arts = []
    for n, r in enumerate(recs, 1):
        aid = int(rid) * 10 + n
        arts.append({"id": aid, "name": "e2e-result-shard-%d" % n, "expired": False})
        with zipfile.ZipFile(os.path.join(g, "zip.%d" % aid), "w") as z:
            z.writestr("record.json", "not json {" if r == "-" else open(r).read())
    arts.append({"id": int(rid) * 10 + 9, "name": "playwright-report", "expired": False})
    json.dump(arts, open(os.path.join(g, "arts.%s.json" % rid), "w"))
