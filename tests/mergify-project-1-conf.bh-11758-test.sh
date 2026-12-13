#!/bin/bash
# tests/mergify-project-1-conf.bh-11758-test.sh — the Mergify queue conf of
# example-org/project-1 (BH-11758): config/mergify/repos/project-1.conf.
#
# Every render goes through the real CLI (bin/mergify-template.sh render).
# Values are read out of the PARSED YAML (python3 + PyYAML), never grepped from
# the text. Without PyYAML the YAML cases print `SKIP (no PyYAML): <case>`.
#
#   C1 render rc 0, no @@ token left
#   C2 slug; queue_conditions and merge_conditions hold check-success=guardrails
#   C3 negative: no condition names E2E or Vercel (post-deploy, not PR-head checks)
#   C4 every queue's queue_conditions hold the lead-verdict|harness-verdict gate
#   C5 the `merge-queue` label rule queues into default, paused PRs excluded
#   C6 default queue values = the template defaults (4, 3 min, 45 min, 3, 0)
#   C7 provider flip: mc_queue_mergify_enabled on the rendered file is rc 0;
#      GitHub's 404 (the file is missing today) is rc 1; a file with only
#      pull_request_rules is rc 1. No network: gh_rest is a local stub.
#
# Run from anywhere: tests/mergify-project-1-conf.bh-11758-test.sh (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
BIN="$DIR/bin/mergify-template.sh"
CONF="${PROJECT_1_CONF:-$DIR/config/mergify/repos/project-1.conf}"
T=$(mktemp -d "${TMPDIR:-/tmp}/mergify-project-1.XXXXXX") || exit 1
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

# --- C1 render ---------------------------------------------------------------
"$BIN" render "$CONF" > "$T/m.yml" 2> "$T/m.err"; rc=$?
if [ "$rc" = 0 ] && [ -s "$T/m.yml" ]; then ok; else bad "C1 render rc=$rc: $(cat "$T/m.err")"; fi
if grep -q '@@' "$T/m.yml"; then bad "C1 @@ token left in render"; else ok; fi

# --- YAML cases --------------------------------------------------------------
if python3 -c 'import yaml' 2>/dev/null; then
  python3 - "$T/m.yml" "$CONF" > "$T/yaml.out" 2>&1 <<'PY'
import sys, yaml
doc = yaml.safe_load(open(sys.argv[1], encoding="utf-8")) or {}
conf = open(sys.argv[2], encoding="utf-8").read()
fails = []
def need(cond, msg):
    if not cond: fails.append(msg)
queues = {q.get("name"): q for q in doc.get("queue_rules") or []}
d = queues.get("default") or {}
# C2
need("slug=example-org/project-1" in conf.splitlines(), "C2 slug is not example-org/project-1")
need("check-success=guardrails" in (d.get("queue_conditions") or []), "C2 default queue_conditions lack check-success=guardrails")
need("check-success=guardrails" in (d.get("merge_conditions") or []), "C2 default merge_conditions lack check-success=guardrails")
need("check-success=guardrails" in ((queues.get("hotfix") or {}).get("merge_conditions") or []), "C2 hotfix merge_conditions lack check-success=guardrails")
# C3
def walk(o):
    if isinstance(o, dict):
        for v in o.values(): yield from walk(v)
    elif isinstance(o, list):
        for v in o: yield from walk(v)
    elif isinstance(o, str):
        yield o
for q in queues.values():
    for s in walk([q.get("queue_conditions"), q.get("merge_conditions")]):
        need("e2e" not in s.lower() and "vercel" not in s.lower(), "C3 queue %s names a deploy check: %s" % (q.get("name"), s))
# C4
need(queues, "C4 no queue_rules")
for name, q in queues.items():
    qc = q.get("queue_conditions") or []
    need("check-success~=^(lead-verdict|harness-verdict)$" in qc, "C4 queue %s lacks the verdict any-of" % name)
    need("-check-failure=lead-verdict" in qc and "-check-failure=harness-verdict" in qc, "C4 queue %s lacks the verdict failure guards" % name)
# C5
rule = [r for r in doc.get("pull_request_rules") or []
        if "label=merge-queue" in (r.get("conditions") or [])
        and ((r.get("actions") or {}).get("queue") or {}).get("name") == "default"]
need(len(rule) == 1, "C5 want 1 merge-queue -> default rule, got %d" % len(rule))
if rule:
    need("-label=merge-queue-paused" in rule[0]["conditions"], "C5 merge-queue rule lacks -label=merge-queue-paused")
# C6
need(d.get("batch_size") == 4, "C6 batch_size=%r" % d.get("batch_size"))
need(d.get("batch_max_wait_time") == "3 min", "C6 batch_max_wait_time=%r" % d.get("batch_max_wait_time"))
need(d.get("checks_timeout") == "45 min", "C6 checks_timeout=%r" % d.get("checks_timeout"))
need(d.get("max_checks_retries") == 0, "C6 max_checks_retries=%r" % d.get("max_checks_retries"))
need((doc.get("merge_queue") or {}).get("max_parallel_checks") == 3, "C6 max_parallel_checks=%r" % (doc.get("merge_queue") or {}).get("max_parallel_checks"))
need(d.get("merge_method") == "squash", "C6 merge_method=%r" % d.get("merge_method"))
for f in fails: print("FAIL: " + f)
print("CHECKS %d" % 18)
sys.exit(1 if fails else 0)
PY
  yrc=$?
  if [ "$yrc" = 0 ]; then PASS=$((PASS+18)); else
    while IFS= read -r l; do case "$l" in FAIL:*) bad "${l#FAIL: }" ;; esac; done < "$T/yaml.out"
    grep -q '^FAIL:' "$T/yaml.out" || bad "yaml cases rc=$yrc: $(cat "$T/yaml.out")"
  fi
else
  echo "SKIP (no PyYAML): C2-C6"
fi

# --- C7 provider flip, through the production reader -------------------------
# mc_queue_mergify_enabled -> mc_policy_get -> mc_rest_var -> gh_rest (stubbed).
probe() { # probe <mode> <yaml-file> -> prints rc of mc_queue_mergify_enabled
  MC_H="$T/h" STUB_MODE="$1" STUB_YML="$2" STUB_CALLS="$T/calls" bash -c '
    set -u
    . "$0/bin/lib/mc/queue.sh" || exit 9
    unset -f gh_policy_read 2>/dev/null
    gh_rest() {
      echo "$*" >> "$STUB_CALLS"
      case "$STUB_MODE" in
        file) printf "{\"content\":\"%s\"}" "$(base64 -w0 < "$STUB_YML")" ;;
        404)  return 44 ;;
      esac
    }
    mc_queue_mergify_enabled example-org/project-1; echo "rc=$?"' "$DIR"
}
mkdir -p "$T/h/tmp"
out=$(probe file "$T/m.yml")
[ "$out" = "rc=0" ] && ok || bad "C7 rendered file: want rc=0, got [$out]"
grep -q 'repos/example-org/project-1/contents/.mergify.yml' "$T/calls" 2>/dev/null && ok \
  || bad "C7 reader did not ask for project-1 .mergify.yml: $(cat "$T/calls" 2>/dev/null)"
out=$(probe 404 /dev/null)
[ "$out" = "rc=1" ] && ok || bad "C7 404 (file missing): want rc=1, got [$out]"
printf 'pull_request_rules:\n  - name: x\n    conditions: []\n' > "$T/prr.yml"
out=$(probe file "$T/prr.yml")
[ "$out" = "rc=1" ] && ok || bad "C7 pull_request_rules only: want rc=1, got [$out]"

echo "mergify-project-1-conf: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
