#!/bin/bash
# tests/nightly-ticket-test.sh — a red nightly run files a ticket
# (bin/nightly-ticket.sh, 2026-09-28).
#
# The nightly and guard tiers left the merge-queue batch on the promise that a
# red night is seen. This drives that promise against the shared fake gh
# (tests/lib/nightly-gh-fake.bh-11535.sh; BH-11535: the filer seam). Since BH-6838
# a failing suite gets its OWN issue (tests/nightly-ticket-split.bh-6838-test.sh
# pins that in depth); the run-level ticket below is for the reds that are not
# a suite (a trace hit, a shard with no verdict, a failed plan, strict):
#   N1  no open ticket: the failing suite gets its own issue, and the run-level
#       ticket is OPENED naming the suite, the trace hit and the shard that
#       left no verdict — and not the suite that passed
#   N2  open tickets carrying the markers: each gets a COMMENT, no new issue
#       (a pull request carrying the marker text is not that ticket)
#   N2b the open tickets are found by title among 150 other open items
#   N3  a failed plan with no logs still files, and says the plan failed
#   N7  a red strict ratchet pass is quoted; a dead strict job is named
#   N4  GitHub refusing the read or the write is rc 1, never a quiet 0
#   N5  usage: no verdict dir or no NT_REPO is rc 2
#   N8  0 network: no jobs-worker (curl) call
# Run from anywhere: tests/nightly-ticket-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
NT="$DIR/bin/nightly-ticket.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
has() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }
command -v jq >/dev/null 2>&1 || { echo "nightly-ticket-test: jq missing — skipping"; exit 0; }

# The shared fake gh (tests/lib/nightly-gh-fake.bh-11535.sh, BH-11535): the
# filer seam's title search, marker read, `--input` create and comment. Every
# call is `<GH_TOKEN>\t<argv>` in $T/sink, one normalized event in
# $T/sink.events, and each body sent is copied to $T/bodies/<k>.md (its path in
# <k>.path). A create appends to the run's copy of the tracker. A `curl` stub
# and an empty env dir keep the jobs worker out (0 network).
FAKE="$DIR/tests/lib/nightly-gh-fake.bh-11535.sh"
mkdir -p "$T/bin" "$T/env-empty"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/curl.log"\nexit 7\n' "$T" > "$T/bin/curl"
chmod +x "$T/bin/curl"

mkdir -p "$T/v"
printf 'tests=3\nfailed=1\nhits=1\npure=fail\ntrace=dirty\n' > "$T/v/shard-0.txt"
cat > "$T/v/shard-0.log" <<'EOF'
--- tests/a-slow-test.sh rc=1 12s
FAIL: something real
--- tests/b-slow-test.sh rc=0 3s
HIT c-slow-test.sh unlink OUTSIDE-A-TEMP-ROOT (fixture line, nothing ran)
--- tests/c-slow-test.sh rc=0 2s
EOF
MARK='<!-- harness-nightly-red -->'
SMARK='<!-- harness-nightly-red:tests/a-slow-test.sh -->'
RTITLE='Nightly test tier is red on main'
STITLE='Nightly: tests/a-slow-test.sh red on main'
printf '[]\n' > "$T/none.json"
# BH-6838: the failing suite's own open issue (#78) sits next to the run-level one.
jq -n --arg m "$MARK" --arg sm "$SMARK" --arg rt "$RTITLE" --arg st "$STITLE" \
  '[{number:5,title:$rt,body:("pr " + $m),pull_request:{url:"x"}},{number:77,title:$rt,body:("old " + $m)},{number:78,title:$st,body:("suite " + $sm)},{number:9,title:"other",body:"other"}]' > "$T/open.json"

run_in() { # run_in <verdict-dir> <open.json> [VAR=value ...]
  local v="$1" open="$2"; shift 2
  scratch_rm "$T/bodies"; mkdir -p "$T/bodies"; : > "$T/sink"; : > "$T/sink.events"
  rm -f "$T/open-run.json"*; cp "$open" "$T/open-run.json"
  OUT=$(env -u HARNESS -u HARNESS_SECRET -u GITHUB_ACTIONS PATH="$T/bin:$PATH" HARNESS_ENV_DIR="$T/env-empty" JOBS_URL= \
          NT_GH="$FAKE" FAKE_SINK="$T/sink" FAKE_BODIES="$T/bodies" FAKE_OPEN="$T/open-run.json" FAKE_FIRST=101 \
          GH_TOKEN=wf-tok-fixture NT_SEARCH_PACE_S=0 NT_REPO=o/r NT_SHA=abc123 \
          NT_RUN_URL=https://example.invalid/run/1 NT_PLAN_RESULT=success NT_PLAN_N=2 NT_APP_TOKEN=app-tok-fixture "$@" \
          bash "$NT" "$v" 2>&1); RC=$?
  # SINK: the calls, then each POST path and the body it carried.
  SINK=$(cat "$T/sink"; for f in "$T/bodies"/*.path; do [ -e "$f" ] || continue; printf '== POST %s\n' "$(cat "$f")"; cat "${f%.path}.md"; done)
}
run() { run_in "$T/v" "$@"; }
created() { grep -qxF "$(printf 'create\t%s' "$1")" "$T/sink.events"; } # created <title>
creates() { grep -c $'^create\t' "$T/sink.events"; }
posts() { grep -E $'\tapi (-i )?-X POST ' "$T/sink"; } # the writes (a read of a thread is not a comment)
commented() { grep -qxF "$(printf 'comment\t%s' "$1")" "$T/sink.events"; } # commented <n>
# The run-level ticket's body: the POST body that carries the run-level marker.
rbody() { local f; for f in "$T/bodies"/*.md; do [ -e "$f" ] || continue; grep -qxF "$MARK" "$f" && cat "$f"; done; }

# N1. first red night: one new issue.
run "$T/none.json"
[ "$RC" = 0 ] && ok || bad "N1: filing must exit 0 (rc=$RC): $OUT"
grep -qE $'\tapi -i -X POST repos/o/r/issues --input ' "$T/sink" && ok || bad "N1: no issue was opened: $SINK"
has "/comments" "$(posts)" && bad "N1: there was no ticket to comment on: $SINK" || ok
created "$RTITLE" && ok || bad "N1: the issue must carry the fixed title: $SINK"
RB=$(rbody)
has "$MARK" "$RB" && ok || bad "N1: the body must carry the marker the next night finds: $SINK"
has 'tests/a-slow-test.sh` (rc 1)' "$RB" && ok || bad "N1: the failing suite must be named: $RB"
has 'tests/b-slow-test.sh' "$SINK" && bad "N1: a suite that passed must not be named: $SINK" || ok
has 'c-slow-test.sh' "$RB" && ok || bad "N1: the trace hit must be named: $RB"
has 'Shard(s) 1 left no verdict' "$RB" && ok || bad "N1: the shard with no verdict must be named: $RB"
has 'https://example.invalid/run/1' "$RB" && ok || bad "N1: the run must be linked: $RB"
has "opened #101" "$OUT" && ok || bad "N1: it must say what it opened: $OUT"
# BH-6838: the failing suite has its own issue, with its own marker and title.
created "$STITLE" && ok || bad "N1: the failing suite must get its own issue: $SINK"
has "$SMARK" "$SINK" && ok || bad "N1: the suite's issue must carry its own marker: $SINK"

# N2. an open ticket: a comment on it, never a second issue.
run "$T/open.json"
[ "$RC" = 0 ] && ok || bad "N2: commenting must exit 0 (rc=$RC): $OUT"
has "== POST repos/o/r/issues/77/comments" "$SINK" && ok || bad "N2: the open ticket #77 must get the comment: $SINK"
[ "$(creates)" = 0 ] && ok || bad "N2: a second issue was opened: $SINK"
has "issues/5/comments" "$SINK" && bad "N2: a pull request is not the ticket: $SINK" || ok
has "updated #77" "$OUT" && ok || bad "N2: it must say what it updated: $OUT"
has "== POST repos/o/r/issues/78/comments" "$SINK" && ok || bad "N2: the suite's open issue #78 must get the comment: $SINK"

# N2b. the open tickets are found by their title search among 150 other open
# items (issues and PRs, newer than the tickets): commented on, never duplicated.
jq -n --arg m "$MARK" --arg sm "$SMARK" --arg rt "$RTITLE" --arg st "$STITLE" \
  '[range(0;150) | {number:(1000+.), title:("unrelated " + tostring), body:"unrelated", pull_request:(if . % 2 == 0 then {url:"x"} else null end)}]
   + [{number:12,title:$rt,body:("old " + $m)},{number:13,title:$st,body:("suite " + $sm)}]' > "$T/page1.json"
run "$T/page1.json"
[ "$RC" = 0 ] && ok || bad "N2b: rc=$RC: $OUT"
commented 12 && ok || bad "N2b: the ticket among 150 other open items must get the comment: $SINK"
commented 13 && ok || bad "N2b: the suite's issue among 150 other open items must get the comment: $SINK"
[ "$(creates)" = 0 ] && ok || bad "N2b: a second ticket was opened because the first was behind 150 others: $SINK"

# N3. the plan failed and nothing ran: still a ticket, saying so.
mkdir -p "$T/empty"
run_in "$T/empty" "$T/none.json" NT_PLAN_RESULT=failure NT_PLAN_N=0
{ [ "$RC" = 0 ] && created "$RTITLE" && has "plan job did not succeed (failure)" "$SINK"; } && ok \
  || bad "N3: a failed plan must still file, and say the plan failed (rc=$RC): $SINK"

# N7. a red strict ratchet pass is quoted in the ticket; a strict job that
# died with no summary is still named.
mkdir -p "$T/vs"; cp "$T/v/shard-0.txt" "$T/v/shard-0.log" "$T/vs/"
printf '### `tests/gh-graphql-reads-lint.bh-1585-test.sh` (strict mode, rc 1)\n```\nFAIL: bin/x.sh: 2 GraphQL reads over its allowlisted 1\n```\n' > "$T/vs/strict.md"
run_in "$T/vs" "$T/none.json" NT_PLAN_N=1 NT_STRICT_RESULT=failure
{ [ "$RC" = 0 ] && has "Strict ratchets" "$SINK" && has "2 GraphQL reads over its allowlisted 1" "$SINK"; } && ok \
  || bad "N7: the strict summary must be in the ticket (rc=$RC): $SINK"
rm -f "$T/vs/strict.md"
run_in "$T/vs" "$T/none.json" NT_PLAN_N=1 NT_STRICT_RESULT=failure
has "strict ratchet pass did not succeed (failure)" "$SINK" && ok || bad "N7: a dead strict job must be named: $SINK"

# N4. GitHub refusing is loud.
run "$T/none.json" FAKE_SEARCH_STATUS=500
[ "$RC" = 1 ] && ok || bad "N4: an unreadable issue list must be rc 1 (rc=$RC): $OUT"
run "$T/none.json" FAKE_CREATE_STATUS=422
[ "$RC" = 1 ] && ok || bad "N4: a refused create must be rc 1 (rc=$RC): $OUT"
run "$T/open.json" FAKE_COMMENT_STATUS=422
[ "$RC" = 1 ] && ok || bad "N4: a refused comment must be rc 1 (rc=$RC): $OUT"

# N5. usage.
OUT=$(env -u NT_REPO bash "$NT" "$T/v" 2>&1); RC=$?
[ "$RC" = 2 ] && ok || bad "N5: no NT_REPO must be rc 2 (rc=$RC): $OUT"
OUT=$(NT_REPO=o/r bash "$NT" 2>&1); RC=$?
[ "$RC" = 2 ] && ok || bad "N5: no verdict dir must be rc 2 (rc=$RC): $OUT"

# N8. 0 network: no jobs-worker (curl) call in any run.
[ ! -s "$T/curl.log" ] && ok || bad "N8: a run called curl: $(cat "$T/curl.log")"

echo "nightly-ticket-test: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
