#!/bin/bash
# tests/nightly-ticket-label.bh-3411-test.sh — the nightly ticket is opened
# labelled `ai-build` (BH-3411), so a red nightly reaches a builder.
#
# Drives the real bin/nightly-ticket.sh against the shared fake gh
# (tests/lib/nightly-gh-fake.bh-11535.sh, BH-11535: the filer seam):
#   L1  no open ticket, create answers with ai-build: rc 0, the create call
#       (`POST issues --input`) carries labels:["ai-build"], stdout `opened #101`
#   L2  an open ticket with the marker: `updated #77`, no call mentions labels
#       (a ticket someone unlabelled stays unlabelled)
#   L3  the create answer has no labels (GitHub dropped them): exactly one
#       POST repos/o/r/issues/101/labels with labels[]=ai-build, rc 0
#   L4  the create answer already carries ai-build: no /labels POST
#   L5  labels dropped AND the labels endpoint refuses: rc 1, stderr names it
# Run from anywhere: tests/nightly-ticket-label.bh-3411-test.sh (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
NT="$DIR/bin/nightly-ticket.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null 2>&1 || { echo "nightly-ticket-label: jq missing — skipping"; exit 0; }

# The shared fake gh (tests/lib/nightly-gh-fake.bh-11535.sh, BH-11535): every
# call is `<GH_TOKEN>\t<argv>` in $T/sink; a create appends its row (labels
# from the --input JSON) to the run's tracker copy, numbered from 101.
# FAKE_DROP_LABELS=1 answers the create with no labels, =nokey with no labels
# key; FAKE_LABEL_STATUS refuses the .../labels POST. A `curl` stub and an
# empty env dir keep the jobs worker out (0 network).
FAKE="$DIR/tests/lib/nightly-gh-fake.bh-11535.sh"
mkdir -p "$T/bin" "$T/env-empty"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/curl.log"\nexit 7\n' "$T" > "$T/bin/curl"
chmod +x "$T/bin/curl"

mkdir -p "$T/v"
printf 'tests=1\nfailed=1\n' > "$T/v/shard-0.txt"
printf -- '--- tests/a-test.sh rc=1 1s\n' > "$T/v/shard-0.log"
MARK='<!-- harness-nightly-red:tests/a-test.sh -->'
printf '[]\n' > "$T/none.json"
jq -n --arg m "$MARK" '[{number:77,title:"Nightly: tests/a-test.sh red on main",body:("old " + $m)}]' > "$T/open.json"
# How the create answers: with its ai-build label, with none, with no labels key.
LABELLED=FAKE_DROP_LABELS=0
DROPPED=FAKE_DROP_LABELS=1
NOKEY=FAKE_DROP_LABELS=nokey

run() { # run <open.json> <LABELLED|DROPPED|NOKEY> [VAR=value ...]
  local open="$1" create="$2"; shift 2
  : > "$T/sink"; rm -f "$T/open-run.json"*; cp "$open" "$T/open-run.json"
  OUT=$(env -u HARNESS -u HARNESS_SECRET PATH="$T/bin:$PATH" HARNESS_ENV_DIR="$T/env-empty" JOBS_URL= NT_SEARCH_PACE_S=0 \
          NT_GH="$FAKE" FAKE_SINK="$T/sink" FAKE_OPEN="$T/open-run.json" FAKE_FIRST=101 "$create" \
          NT_REPO=o/r NT_SHA=abc NT_PLAN_RESULT=success NT_PLAN_N=1 NT_APP_TOKEN=app-tok-fixture "$@" \
          bash "$NT" "$T/v" 2>"$T/err"); RC=$?
  ERR=$(cat "$T/err")
}
labels_posts() { grep -cP '\tapi -i -X POST repos/o/r/issues/101/labels ' "$T/sink"; }
# the labels the create asked for: the row it appended to the tracker copy
# (FAKE_DROP_LABELS=0 keeps the --input JSON's labels as sent)
created_labels() { jq -r '.[] | select(.number == 101) | [(.labels // [])[].name] | join(",")' "$T/open-run.json"; }

# L1
run "$T/none.json" "$LABELLED"
[ "$RC" = 0 ] && ok || bad "L1: rc $RC (err: $ERR)"
{ grep -qP '\tapi -i -X POST repos/o/r/issues --input ' "$T/sink" && [ "$(created_labels)" = ai-build ]; } \
  && ok || bad "L1: the create call must carry labels:[\"ai-build\"] (labels '$(created_labels)'; $(cat "$T/sink"))"
[ "$OUT" = "nightly-ticket: opened #101" ] && ok || bad "L1: stdout was '$OUT'"

# L2
run "$T/open.json" "$LABELLED"
[ "$RC" = 0 ] && ok || bad "L2: rc $RC"
[ "$OUT" = "nightly-ticket: updated #77" ] && ok || bad "L2: stdout was '$OUT'"
grep -q labels "$T/sink" && bad "L2: updating an existing ticket must not touch labels ($(cat "$T/sink"))" || ok

# L3
run "$T/none.json" "$DROPPED"
[ "$RC" = 0 ] && ok || bad "L3: rc $RC (err: $ERR)"
[ "$(labels_posts)" = 1 ] && ok || bad "L3: expected exactly one labels POST, got $(labels_posts)"
grep -P '\tapi -i -X POST repos/o/r/issues/101/labels ' "$T/sink" | grep -q 'labels\[\]=ai-build' \
  && ok || bad "L3: the fallback must add ai-build"
[ "$OUT" = "nightly-ticket: opened #101" ] && ok || bad "L3: stdout was '$OUT'"

# L3b: a create answer with no labels key at all is "not labelled", not a jq error
run "$T/none.json" "$NOKEY"
[ "$RC" = 0 ] && [ "$(labels_posts)" = 1 ] && ok || bad "L3b: rc $RC, labels POSTs $(labels_posts)"

# L4
run "$T/none.json" "$LABELLED"
[ "$(labels_posts)" = 0 ] && ok || bad "L4: a labelled create must not POST labels again"

# L5
run "$T/none.json" "$DROPPED" FAKE_LABEL_STATUS=422
[ "$RC" = 1 ] && ok || bad "L5: rc must be 1 when the label cannot be applied (got $RC)"
case "$ERR" in *"opened #101 but could not label it ai-build"*) ok ;; *) bad "L5: stderr was '$ERR'" ;; esac
case "$OUT" in *"opened #101"*) bad "L5: must not report a clean open (stdout '$OUT')" ;; *) ok ;; esac

[ ! -s "$T/curl.log" ] && ok || bad "N8: a run called the jobs worker (curl): $(cat "$T/curl.log")"

echo "nightly-ticket-label: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
