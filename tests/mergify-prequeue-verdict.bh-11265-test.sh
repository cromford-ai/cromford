#!/bin/bash
# tests/mergify-prequeue-verdict.bh-11265-test.sh — BH-11265: no head enters
# the default Mergify queue without a `prequeue-verdict` = success status.
#
#   P1  the committed cromford.conf renders `check-success=prequeue-verdict`
#       once, in the default queue's queue_conditions; the committed
#       .mergify.yml carries it once there too
#   P2  no other queue's queue_conditions and no merge_conditions carries it
#       (hotfix, solo and flake-fix keep their rules)
#   P3  a fake queue provider evaluates the committed default queue_conditions:
#       a head with `merge-queue`, the 3 fast checks and lead-verdict success,
#       but no prequeue-verdict, is NOT admitted; the same head with
#       prequeue-verdict success IS admitted; prequeue-verdict failure is not
#   P4  the Mac fixture (lead-verdict success + prequeue-verdict success) is
#       admitted; harness-verdict + prequeue-verdict is admitted;
#       a paused head is refused
# Local files only: 0 network calls (a gh/curl stub on PATH fails the run).
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/mergify-prequeue-verdict.bh-11265-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v python3 >/dev/null || { echo "python3 missing — skipping"; exit 0; }
python3 -c 'import yaml' 2>/dev/null || { echo "PyYAML missing — skipping"; exit 0; }

mkdir -p "$T/fakebin"
for s in gh curl; do
  printf '#!/bin/bash\nprintf "%%s %%s\\n" "%s" "$*" >> "%s/net.txt"\nexit 1\n' "$s" "$T" > "$T/fakebin/$s"; chmod +x "$T/fakebin/$s"
done
: > "$T/net.txt"
export PATH="$T/fakebin:$PATH"

CONF="$DIR/config/mergify/repos/cromford.conf"
YML="$DIR/.mergify.yml"
HARNESS_TEST_SANDBOX=1 MERGIFY_QUEUE_LANES=off bash "$DIR/bin/mergify-template.sh" render "$CONF" > "$T/render.yml" 2>"$T/render.err" \
  || bad "setup: the committed conf must render ($(head -3 "$T/render.err"))"

# where <yaml> -> one line per prequeue-verdict condition: <queue> <field>
where() {
  python3 - "$1" <<'PY'
import re, sys, yaml
doc = yaml.safe_load(open(sys.argv[1]))
for q in doc.get("queue_rules") or []:
    for field in ("queue_conditions", "merge_conditions"):
        for c in q.get(field) or []:
            if isinstance(c, str) and "prequeue-verdict" in c:
                print(q.get("name"), field, re.sub(r"\s+", "", c))
PY
}

# ── P1 / P2 ─────────────────────────────────────────────────────────────────
for src in render committed; do
  f="$T/render.yml"; [ "$src" = committed ] && f="$YML"
  out=$(where "$f")
  [ "$out" = "default queue_conditions check-success=prequeue-verdict" ] && ok \
    || bad "P1/P2 ($src): exactly one prequeue-verdict condition, in default.queue_conditions (got: ${out:-none})"
done

# ── P3 / P4: the fake queue provider ────────────────────────────────────────
# admit <labels-csv> <statuses: ctx=state,...> -> prints admitted | refused
admit() {
  python3 - "$YML" "$1" "$2" <<'PY'
import re, sys, yaml
doc = yaml.safe_load(open(sys.argv[1]))
labels = [x for x in sys.argv[2].split(",") if x]
st = dict(kv.split("=", 1) for kv in sys.argv[3].split(",") if kv)
for c in ("Syntax + shellcheck + config integrity", "Test determinism lint", "Prompt replay evals (prompts/** only)"):
    st.setdefault(c, "success")
q = [q for q in doc["queue_rules"] if q.get("name") == "default"][0]
def holds(cond):
    neg = cond.startswith("-")
    body = cond[1:] if neg else cond
    m = re.match(r"^\s*([a-z#-]+)\s*(~=|=)\s*(.*?)\s*$", body)
    if not m:
        raise SystemExit("unknown condition: %r" % cond)
    attr, op, val = m.groups()
    val = val.strip('"')
    if attr == "base":
        r = val == "main"
    elif attr == "#changes-requested-reviews-by" and op == "=":
        r = int(val) == 0  # the fixture head has no change request
    elif attr == "label":
        r = val in labels
    elif attr == "check-success" and op == "=":
        r = st.get(val) == "success"
    elif attr == "check-success" and op == "~=":
        r = any(re.search(val, k) and v == "success" for k, v in st.items())
    elif attr == "check-failure" and op == "=":
        r = st.get(val) in ("failure", "error")
    else:
        raise SystemExit("unknown condition: %r" % cond)
    return (not r) if neg else r
print("admitted" if all(holds(c) for c in q["queue_conditions"]) else "refused")
PY
}
r=$(admit merge-queue "lead-verdict=success" 2>&1)
[ "$r" = refused ] && ok || bad "P3: a hand-labelled head with no prequeue-verdict is refused (got: $r)"
r=$(admit merge-queue "lead-verdict=success,prequeue-verdict=success" 2>&1)
[ "$r" = admitted ] && ok || bad "P3: the same head with prequeue-verdict success is admitted (got: $r)"
r=$(admit merge-queue "lead-verdict=success,prequeue-verdict=failure" 2>&1)
[ "$r" = refused ] && ok || bad "P3: prequeue-verdict failure is refused (got: $r)"
r=$(admit merge-queue "lead-verdict=success,prequeue-verdict=pending" 2>&1)
[ "$r" = refused ] && ok || bad "P3: prequeue-verdict pending is refused (got: $r)"
# P4: the Mac fixture: its own lead verdict plus the pre-queue status.
r=$(admit merge-queue "lead-verdict=success,prequeue-verdict=success" 2>&1)
[ "$r" = admitted ] && ok || bad "P4: the Mac fixture is admitted (got: $r)"
r=$(admit merge-queue "harness-verdict=success,prequeue-verdict=success" 2>&1)
[ "$r" = admitted ] && ok || bad "P4: a builder clearance plus prequeue-verdict is admitted (got: $r)"
r=$(admit merge-queue-paused,merge-queue "lead-verdict=success,prequeue-verdict=success" 2>&1)
[ "$r" = refused ] && ok || bad "P4: a paused head is still refused (got: $r)"

[ -s "$T/net.txt" ] && bad "no network: $(cat "$T/net.txt")" || ok
echo "mergify-prequeue-verdict.bh-11265-test: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
