#!/bin/bash
# tests/fly-pool-skip-closed-row.bh-9027-test.sh — BH-9027: the pool reap closes
# a `BUILD_REFUSED SKIP_CLOSED ...` build's queue row `done` with the reason
# `skipped:issue-closed <rest of line 1>`, so the worker's reason_deferred
# filter (`%REFUSED%`) and the watchdog's own `*REFUSED*` case never return the
# row for a requeue. Every other RESULT keeps today's status and reason.
#
# HOW IT DRIVES: the `# >>> reap row close (BH-614)` block and the real QROW are
# extracted verbatim from bin/fly-pool.sh (as tests/pr-create-failed-owned.bh-614-test.sh
# does) and run with a recording `queue_done`. No network.
#
#   P1  SKIP_CLOSED (GitHub shape) -> done, "skipped:issue-closed #3583 — ..."
#   P2  the reason has no `refused` (any case), no BUILD_DEFERRED, <= 200 bytes;
#       the Jira shape gives "skipped:issue-closed CRO-12 ..."
#   P3  PR_CREATED, PR_CREATE_FAILED, SKIP_ACTOR keep today's status and reason
#       byte for byte; the RESULT file is not changed
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/fly-pool-skip-closed-row.bh-9027-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

FP="$DIR/bin/fly-pool.sh"
ROWCLOSE="$T/rowclose.sh"; QROWSH="$T/qrow.sh"
awk -v s='# >>> reap row close (BH-614)' -v e='# <<< reap row close' \
  'index($0,s){f=1;next} index($0,e){f=0} f' "$FP" > "$ROWCLOSE"
sed -n '/^QROW() {/,/^}$/p' "$FP" > "$QROWSH"
[ -s "$ROWCLOSE" ] && ok || bad "extract: the reap row close block is missing from bin/fly-pool.sh"
[ -s "$QROWSH" ]   && ok || bad "extract: QROW is missing from bin/fly-pool.sh"

cat > "$T/drive.sh" <<'DRIVE'
#!/bin/bash
set -uo pipefail
queue_done() { printf '%s\t%s\t%s\t%s\n' "${1:-}" "${2:-}" "${3:-}" "$(printf '%s' "${4:-}" | tr '\n' ' ')" >> "$REC"; }
. "$QROWSH"
. "$ROWCLOSE"
DRIVE

REC="$T/row.rec"; LOCAL="$T/build"
row() { # row <RESULT text> -> the recorded queue_done line(s)
  : > "$REC"
  scratch_rm "$LOCAL"; mkdir -p "$LOCAL"
  printf '%s' "$1" > "$LOCAL/RESULT"
  REC="$REC" QROWSH="$QROWSH" ROWCLOSE="$ROWCLOSE" LOCAL="$LOCAL" P=project-6-os KEY=TK-3583 \
    bash "$T/drive.sh" >/dev/null 2>&1
  cat "$REC"
}
status_of() { cut -f3 <<<"$1"; }
reason_of() { cut -f4 <<<"$1"; }

# P1
L1="BUILD_REFUSED SKIP_CLOSED #3583 — issue is CLOSED on example-org/project-6; nothing enqueued, nothing built"
R=$(row "$L1"$'\n'"tail line two")
[ "$(grep -c . <<<"$R")" = 1 ] && ok || bad "P1 expected one row close, got: $R"
[ "$(cut -f1,2 <<<"$R")" = "project-6-os	TK-3583" ] && ok || bad "P1 project/key: $R"
[ "$(status_of "$R")" = done ] && ok || bad "P1 status: $(status_of "$R")"
[ "$(reason_of "$R")" = "skipped:issue-closed #3583 — issue is CLOSED on example-org/project-6; nothing enqueued, nothing built" ] \
  && ok || bad "P1 reason: $(reason_of "$R")"
[ "$(cat "$LOCAL/RESULT")" = "$L1"$'\n'"tail line two" ] && ok || bad "P1 the RESULT file was changed"

# P2
grep -qi refused <<<"$(reason_of "$R")" && bad "P2 the reason carries 'refused'" || ok
grep -q BUILD_DEFERRED <<<"$(reason_of "$R")" && bad "P2 the reason carries BUILD_DEFERRED" || ok
R=$(row "BUILD_REFUSED SKIP_CLOSED CRO-12 — the ticket is closed on jira; nothing enqueued, nothing built")
[ "$(reason_of "$R")" = "skipped:issue-closed CRO-12 — the ticket is closed on jira; nothing enqueued, nothing built" ] \
  && ok || bad "P2 the Jira shape: $(reason_of "$R")"
LONG="BUILD_REFUSED SKIP_CLOSED #7 — $(printf 'x%.0s' $(seq 1 400))"
R=$(row "$LONG")
[ "$(reason_of "$R" | wc -c)" -le 201 ] && ok || bad "P2 the reason is over 200 bytes: $(reason_of "$R" | wc -c)"
reason_of "$R" | grep -q '^skipped:issue-closed #7 — xxx' && ok || bad "P2 a long line lost its head: $(reason_of "$R" | head -c 60)"

# P3
for line in "PR_CREATED https://github.com/example-org/project-6/pull/9" \
            "PR_CREATE_FAILED: gh said no" \
            "BUILD_REFUSED SKIP_ACTOR bob is not allowed"; do
  R=$(row "$line")
  want=done; case "$line" in PR_CREATE_FAILED*) want=failed ;; esac
  [ "$(status_of "$R")" = "$want" ] && ok || bad "P3 '$line' status: $(status_of "$R")"
  [ "$(reason_of "$R")" = "$line" ] && ok || bad "P3 '$line' reason changed: $(reason_of "$R")"
done

echo "fly-pool-skip-closed-row (BH-9027): $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
