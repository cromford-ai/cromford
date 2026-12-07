#!/bin/bash
# tests/nightly-ticket-seam.bh-11535-test.sh — BH-11535: bin/nightly-ticket.sh
# files through the filer seam (bin/lib/trk-file.sh trk_file_once).
#
# Drives the REAL bin/nightly-ticket.sh against the shared fake gh
# (tests/lib/nightly-gh-fake.bh-11535.sh, through NT_GH). Each case has its own
# temp dir and its own tracker file. A `curl` stub and an empty
# HARNESS_ENV_DIR keep the jobs worker out; a `sleep` stub logs the pacing.
#   S1  one red suite, empty tracker: one create (POST issues --input) with the
#       per-suite title and ai-build, the title search before it, row `new`;
#       run 2 on the same tracker: 0 creates, 1 comment, row `comment`.
#   S2  an open marked issue #77: one comment on it, no create, no label call.
#   S3  run-level ticket: run 1 opens it, run 2 comments on it, 0 creates.
#   S4  the dedupe matcher: (a) exact title + marker, (b) a closed twin is
#       ignored, (c) the match deep in the answer, (c2) a full page with no
#       match files nothing; near misses that must create: (d) no marker,
#       (e) edited title, (f) another suite's issue, (g) a pull request,
#       (h) a closed issue, (i) the run-level title or marker; race: an issue
#       that appears between the dry and the live search gets the comment.
#   S5  tokens: the dry search is the workflow token; the create, its own
#       search and the label a dropped label needs are the App token; a comment
#       is the workflow token.
#   S6  no App token: 0 creates, the comment still posts, one refusal line,
#       one ::error::, rc 1.
#   S7  default pacing: every sleep is `2`, sleeps = seam calls - 1.
#   S8  NT_SEARCH_PACE_S abc, -1, 1.5: one stderr line naming it, sleeps of 2.
#   S9  NT_SEARCH_PACE_S=0: no sleep.
#   S10 the seam lib missing: rc 1, one stderr line, 0 gh calls.
#   S11 ticket-requests.tsv: new, comment, over-cap, skipped-unreadable and
#       run-level rows, 4 columns each.
#   S12 a rate-limited (403) or failed (500) search: skipped-unreadable, 0
#       creates, the suite named on the run-level ticket.
#   S13 0 network: the curl stub was never called, also for a fleet slug.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/nightly-ticket-seam.bh-11535-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
NT="$SRC/bin/nightly-ticket.sh"
FAKE="$SRC/tests/lib/nightly-gh-fake.bh-11535.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { local name="$1"; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }
command -v jq >/dev/null 2>&1 || { echo "nightly-ticket-seam: jq missing — skipping"; exit 0; }

mkdir -p "$T/stub" "$T/env-empty"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/curl.log"\nexit 7\n' "$T" > "$T/stub/curl"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/sleep.log"\nexit 0\n' "$T" > "$T/stub/sleep"
chmod +x "$T/stub/curl" "$T/stub/sleep"
: > "$T/curl.log"

TITLE_OF() { printf 'Nightly: %s red on main' "$1"; }
MARK_OF() { printf '<!-- harness-nightly-red:%s -->' "$1"; }
RTITLE="Nightly test tier is red on main"
RMARK="<!-- harness-nightly-red -->"

# newcase <name> [open.json content] — D is the case dir, with its tracker.
newcase() {
  D="$T/$1"; scratch_rm "$D"; mkdir -p "$D/v"
  printf '%s\n' "${2:-[]}" > "$D/open.json"
}
# red <suite>... — one finished shard 0 with each suite rc=1.
red() {
  local s
  printf 'tests=%s\nfailed=%s\nhits=0\npure=fail\ntrace=clean\n' "$#" "$#" > "$D/v/shard-0.txt"
  : > "$D/v/shard-0.log"
  for s in "$@"; do printf -- '--- %s rc=1 1s\nFAIL: fixture %s\n' "$s" "$s" >> "$D/v/shard-0.log"; done
}
# nt [VAR=value ...] — run the script on $D; PACE_DEFAULT=1 leaves NT_SEARCH_PACE_S unset.
nt() {
  local -a pace=(NT_SEARCH_PACE_S=0)
  [ "${PACE_DEFAULT:-0}" = 1 ] && pace=()
  : > "$D/sink"; : > "$D/sink.events"; : > "$T/sleep.log"
  env -u HARNESS -u GITHUB_ACTIONS -u NT_SEARCH_PACE_S -u HARNESS_SECRET PATH="$T/stub:$PATH" \
      HARNESS_ENV_DIR="$T/env-empty" JOBS_URL= \
      NT_GH="$FAKE" FAKE_SINK="$D/sink" FAKE_OPEN="$D/open.json" FAKE_BODIES="$D/bodies" \
      GH_TOKEN=wf-tok NT_APP_TOKEN=app-tok NT_REPO=o/r NT_SHA=abc123 NT_LAST_GREEN=def456 \
      NT_RUN_URL=https://example.invalid/run/1 NT_PLAN_RESULT=success NT_PLAN_N=1 \
      ${pace[@]+"${pace[@]}"} "$@" bash "${NT_UNDER_TEST:-$NT}" "$D/v" > "$D/out" 2> "$D/err"
  RC=$?
}
ev() { grep -c "^$1"$'\t'"${2:-}" "$D/sink.events"; }      # ev <kind> [arg-prefix]
creates() { ev create; }
comments_on() { grep -cx "comment"$'\t'"$1" "$D/sink.events"; }
rows() { awk -F'\t' -v a="$1" '$3 == a' "$D/v/ticket-requests.tsv" 2>/dev/null | wc -l; }
sleeps() { grep -c . "$T/sleep.log"; }
dump() { printf '%s | err: %s | sink: %s' "$(cat "$D/v/ticket-requests.tsv" 2>/dev/null)" "$(cat "$D/err")" "$(cat "$D/sink")"; }

# ── S1 one red suite, empty tracker; run 2 finds what run 1 opened ───────────
S=tests/a-test.sh
newcase s1; red "$S"
nt
check "S1 rc 0" [ "$RC" = 0 ]
check "S1 one create" [ "$(creates)" = 1 ]
check "S1 the create goes through the seam (POST issues --input)" \
  [ "$(grep -cE $'\tapi -i -X POST repos/o/r/issues --input ' "$D/sink")" = 1 ]
grep -qxF "create"$'\t'"$(TITLE_OF "$S")" "$D/sink.events" && ok "S1 per-suite title" || bad "S1 per-suite title: $(cat "$D/sink.events")"
jq -e '.[0].labels | map(.name) | index("ai-build") != null' "$D/open.json" >/dev/null && ok "S1 ai-build in the payload" || bad "S1 ai-build: $(cat "$D/open.json")"
LS=$(grep -n $'\tapi -i -X GET search/issues ' "$D/sink" | head -1 | cut -d: -f1)
LC=$(grep -n $'\tapi -i -X POST repos/o/r/issues --input ' "$D/sink" | head -1 | cut -d: -f1)
[ -n "$LS" ] && [ -n "$LC" ] && [ "$LS" -lt "$LC" ] && ok "S1 the title search comes before the create" || bad "S1 search line $LS, create line $LC"
jq -e --arg m "$(MARK_OF "$S")" '.[0].body | contains($m)' "$D/open.json" >/dev/null && ok "S1 body carries the marker" || bad "S1 marker"
check "S1 one new row" [ "$(rows new)" = 1 ]
grep -qxF "$(printf '%s\tdef456..abc123\tnew\thttps://github.com/o/r/issues/200' "$S")" "$D/v/ticket-requests.tsv" \
  && ok "S1 new row names suite, range, url" || bad "S1 row: $(dump)"
grep -q '^nightly-ticket: opened #200$' "$D/out" && ok "S1 says opened #200" || bad "S1 stdout: $(cat "$D/out")"
grep -q 'filed 1 new, 0 comments, 0 over cap' "$D/err" && ok "S1 summary" || bad "S1 summary: $(cat "$D/err")"
nt
check "S1 run 2 rc 0" [ "$RC" = 0 ]
check "S1 run 2 creates nothing" [ "$(creates)" = 0 ]
check "S1 run 2 comments once on #200" [ "$(comments_on 200)" = 1 ]
check "S1 run 2 row comment" [ "$(rows comment)" = 1 ]

# ── S2 an open marked issue ─────────────────────────────────────────────────
newcase s2 "$(jq -nc --arg t "$(TITLE_OF "$S")" --arg m "$(MARK_OF "$S")" '[{number:77,title:$t,body:("x " + $m),state:"open"}]')"
red "$S"; nt
check "S2 rc 0" [ "$RC" = 0 ]
check "S2 no create" [ "$(creates)" = 0 ]
check "S2 one comment POST on #77" [ "$(grep -cE $'\tapi -i -X POST repos/o/r/issues/77/comments ' "$D/sink")" = 1 ]
check "S2 no label call" [ "$(ev label)" = 0 ]
grep -q '^nightly-ticket: updated #77$' "$D/out" && ok "S2 says updated #77" || bad "S2 stdout: $(cat "$D/out")"
CB=$(cat "$D/bodies"/*.md 2>/dev/null)
case "$CB" in *"Still red on \`abc123\`"*"$S"*) ok "S2 comment body" ;; *) bad "S2 comment body: $CB" ;; esac

# ── S3 the run-level ticket ─────────────────────────────────────────────────
newcase s3
nt NT_PLAN_RESULT=failure
check "S3 run 1 rc 0" [ "$RC" = 0 ]
grep -qxF "create"$'\t'"$RTITLE" "$D/sink.events" && ok "S3 run 1 opens the run-level ticket" || bad "S3 run 1: $(dump)"
check "S3 run 1 one create" [ "$(creates)" = 1 ]
check "S3 run 1 run-level row" [ "$(rows run-level)" = 1 ]
check "S3 run 1 the create goes through the seam (POST issues --input)" \
  [ "$(grep -cE $'\tapi -i -X POST repos/o/r/issues --input ' "$D/sink")" = 1 ]
check "S3 run 1 a title search for the run-level title" [ "$(grep -cxF "search"$'\t'"$RTITLE" "$D/sink.events")" -ge 1 ]
check "S3 run 1 no full open-issue list read" [ "$(ev oldlist)" = 0 ]
nt NT_PLAN_RESULT=failure
check "S3 run 2 rc 0" [ "$RC" = 0 ]
check "S3 run 2 creates nothing" [ "$(creates)" = 0 ]
check "S3 run 2 comments on #200" [ "$(comments_on 200)" = 1 ]
check "S3 run 2 the comment goes through tracker_comment (gh_rest POST .../comments -F body=@)" \
  [ "$(grep -cE $'\tapi -i -X POST repos/o/r/issues/200/comments -F body=@' "$D/sink")" = 1 ]
check "S3 run 2 no full open-issue list read" [ "$(ev oldlist)" = 0 ]
grep -q '^nightly-ticket: updated #200$' "$D/out" && ok "S3 run 2 says updated #200" || bad "S3 run 2 stdout: $(cat "$D/out")"

# ── S4 the dedupe matcher ───────────────────────────────────────────────────
S=tests/x-test.sh; TT=$(TITLE_OF "$S"); MM=$(MARK_OF "$S")
row_() { jq -nc --argjson n "$1" --arg t "$2" --arg b "$3" --arg s "${4:-open}" '{number:$n,title:$t,body:$b,state:$s}'; }
s4() { # s4 <case> <open.json content> <comment:N|create|unreadable> [suite]
  newcase "s4$1" "$2"; red "${4:-$S}"; nt
  case "$3" in
    comment:*) { [ "$RC" = 0 ] && [ "$(creates)" = 0 ] && [ "$(ev comment)" = 1 ] && [ "$(comments_on "${3#comment:}")" = 1 ]; } \
                 && ok "S4($1) comments on #${3#comment:}" || bad "S4($1) expected a comment on #${3#comment:}: $(dump)" ;;
    create) { [ "$RC" = 0 ] && [ "$(creates)" = 1 ] && [ "$(ev comment)" = 0 ]; } \
                 && ok "S4($1) files a new ticket" || bad "S4($1) expected one create, no comment: $(dump)" ;;
    unreadable) { [ "$(ev create "$(TITLE_OF "${4:-$S}")")" = 0 ] && [ "$(rows comment)" = 0 ] && [ "$(rows skipped-unreadable)" = 1 ]; } \
                 && ok "S4($1) files nothing" || bad "S4($1) expected skipped-unreadable: $(dump)" ;;
  esac
}
s4 a "[$(row_ 77 "$TT" "b $MM")]" comment:77
s4 b "[$(row_ 70 "$TT" "b $MM" closed),$(row_ 77 "$TT" "b $MM")]" comment:77
DEEP=$(jq -nc --arg t "$TT" --arg m "$MM" '[range(0;45) | {number:(100+.),title:($t + " (old " + (.|tostring) + ")"),body:$m,state:"open"}]
  | .[40] = {number:140,title:$t,body:("b " + $m),state:"open"}')
s4 c "$DEEP" comment:140
FULL=$(jq -nc --arg t "$TT" --arg m "$MM" '[range(0;100) | {number:(1000+.),title:($t + " (old " + (.|tostring) + ")"),body:$m,state:"open"}]
  | .[80] = {number:1080,title:$t,body:("b " + $m),state:"open"}')
s4 c2 "$FULL" unreadable
s4 d "[$(row_ 77 "$TT" "filed by hand, no marker")]" create
s4 e "[$(row_ 77 "$TT (flaky?)" "b $MM")]" create
s4 f "[$(row_ 77 "Nightly: tests/x-two red on main" "b <!-- harness-nightly-red:tests/x-two -->")]" create tests/x
s4 g "[$(jq -nc --arg t "$TT" --arg m "$MM" '{number:77,title:$t,body:$m,state:"open",pull_request:{url:"x"}}')]" create
s4 h "[$(row_ 77 "$TT" "b $MM" closed)]" create
s4 i "[$(row_ 77 "$RTITLE" "b $MM"),$(row_ 78 "$TT" "b $RMARK")]" create
newcase s4race; red "$S"
nt FAKE_INSERT_ON_SEARCH=2 FAKE_INSERT_ROW="$(row_ 90 "$TT" "b $MM")"
{ [ "$RC" = 0 ] && [ "$(creates)" = 0 ] && [ "$(comments_on 90)" = 1 ] && [ "$(rows comment)" = 1 ]; } \
  && ok "S4(race) an issue that appears between the dry and the live search gets the comment" || bad "S4(race): $(dump)"

# ── S5 tokens ───────────────────────────────────────────────────────────────
newcase s5 "$(jq -nc --arg t "$(TITLE_OF tests/old-test.sh)" --arg m "$(MARK_OF tests/old-test.sh)" '[{number:77,title:$t,body:$m,state:"open"}]')"
# FAKE_DROP_LABELS: GitHub drops the label on create, so the seam adds it once.
red tests/new-test.sh tests/old-test.sh; nt FAKE_DROP_LABELS=1
check "S5 rc 0" [ "$RC" = 0 ]
tok() { grep -E $'\tapi -i -X '"$1" "$D/sink" | sed -n "${2:-1}p" | cut -f1; }
check "S5 the first search is the workflow token" [ "$(tok 'GET search/issues ')" = wf-tok ]
check "S5 the create is the App token" [ "$(tok 'POST repos/o/r/issues --input ')" = app-tok ]
LC=$(grep -n $'\tapi -i -X POST repos/o/r/issues --input ' "$D/sink" | cut -d: -f1)
LB=$(grep -n $'^app-tok\tapi -i -X GET search/issues ' "$D/sink" | head -1 | cut -d: -f1)
[ -n "$LB" ] && [ -n "$LC" ] && [ "$LB" -lt "$LC" ] && ok "S5 the create's own search is the App token, before it" || bad "S5 app search $LB, create $LC: $(cat "$D/sink")"
check "S5 the label add is the App token" [ "$(tok 'POST repos/o/r/issues/200/labels ')" = app-tok ]
check "S5 the comment is the workflow token" [ "$(tok 'POST repos/o/r/issues/77/comments ')" = wf-tok ]
check "S5 the App token makes no comment" [ "$(grep -cE $'^app-tok\tapi -i -X POST [^ ]*/comments ' "$D/sink")" = 0 ]

# ── S6 no App token ─────────────────────────────────────────────────────────
newcase s6 "$(jq -nc --arg t "$(TITLE_OF tests/old-test.sh)" --arg m "$(MARK_OF tests/old-test.sh)" '[{number:77,title:$t,body:$m,state:"open"}]')"
red tests/new1-test.sh tests/new2-test.sh tests/old-test.sh
nt NT_APP_TOKEN= GITHUB_ACTIONS=true NT_PLAN_RESULT=failure
check "S6 rc 1" [ "$RC" = 1 ]
check "S6 no create" [ "$(creates)" = 0 ]
check "S6 the comment still posts" [ "$(comments_on 77)" -ge 1 ]
check "S6 one refusal line" [ "$(grep -c '^nightly-ticket: no App token; refusing' "$D/err")" = 1 ]
check "S6 one ::error::" [ "$(grep -c '^::error::' "$D/err")" = 1 ]
check "S6 no App-token call" [ "$(grep -c '^app-tok' "$D/sink")" = 0 ]

# ── S7-S9 pacing ────────────────────────────────────────────────────────────
newcase s7; red tests/p1-test.sh tests/p2-test.sh
PACE_DEFAULT=1 nt NT_PLAN_RESULT=failure
N7=$(ev search); SL=$(sleeps)
{ [ "$N7" -ge 4 ] && [ "$SL" = $((N7 - 1)) ]; } && ok "S7 sleeps = seam calls - 1 ($SL of $N7)" || bad "S7 $SL sleeps for $N7 seam calls"
check "S7 every sleep is 2 (the default)" [ "$(grep -cvx 2 "$T/sleep.log")" = 0 ]
check "S7 the default prints no knob line" [ "$(grep -c NT_SEARCH_PACE_S "$D/err")" = 0 ]
check "S7 rc 0" [ "$RC" = 0 ]
for v in abc -1 1.5; do
  newcase "s8$v"; red tests/p1-test.sh
  nt NT_SEARCH_PACE_S="$v"
  check "S8 '$v': one stderr line names it" [ "$(grep -cF "NT_SEARCH_PACE_S='$v'" "$D/err")" = 1 ]
  { [ "$(sleeps)" -ge 1 ] && [ "$(grep -cvx 2 "$T/sleep.log")" = 0 ]; } && ok "S8 '$v': sleeps of 2" || bad "S8 '$v': sleeps $(cat "$T/sleep.log")"
done
newcase s9; red tests/p1-test.sh tests/p2-test.sh
nt NT_SEARCH_PACE_S=0 NT_PLAN_RESULT=failure
{ [ "$(ev search)" -ge 4 ] && [ "$(sleeps)" = 0 ]; } && ok "S9 0 turns pacing off" || bad "S9 sleeps: $(cat "$T/sleep.log")"

# ── S10 the seam lib missing ────────────────────────────────────────────────
newcase s10; red tests/a-test.sh
mkdir -p "$D/bin"; cp "$NT" "$D/bin/nightly-ticket.sh"
NT_UNDER_TEST="$D/bin/nightly-ticket.sh" nt
check "S10 rc 1" [ "$RC" = 1 ]
check "S10 one stderr line" [ "$(grep -c . "$D/err")" = 1 ]
grep -q 'trk-file.sh' "$D/err" && ok "S10 the line names the lib" || bad "S10 err: $(cat "$D/err")"
check "S10 no gh call" [ ! -s "$D/sink" ]

# ── S11 the request file ────────────────────────────────────────────────────
newcase s11 "$(jq -nc --arg t "$(TITLE_OF tests/a-test.sh)" --arg m "$(MARK_OF tests/a-test.sh)" '[{number:77,title:$t,body:$m,state:"open"}]')"
red tests/a-test.sh tests/b-test.sh tests/c-test.sh tests/d-test.sh
nt NT_MAX_NEW=1 FAKE_SEARCH_FAIL_TITLE=tests/d-test.sh
for a in new comment over-cap skipped-unreadable run-level; do check "S11 one $a row" [ "$(rows "$a")" = 1 ]; done
awk -F'\t' 'NF != 4 { b = 1 } END { exit b }' "$D/v/ticket-requests.tsv" && ok "S11 4 columns a row" || bad "S11 columns: $(dump)"
awk -F'\t' '$3 !~ /^(new|comment|over-cap|skipped-unreadable|run-level)$/ { b = 1 } END { exit b }' "$D/v/ticket-requests.tsv" \
  && ok "S11 action vocabulary" || bad "S11 actions: $(dump)"
check "S11 rc 0" [ "$RC" = 0 ]

# ── S12 a rate-limited or failed search ─────────────────────────────────────
for st in 403 500; do
  newcase "s12-$st"; red tests/r-test.sh
  nt FAKE_SEARCH_FAIL_TITLE=tests/r-test.sh FAKE_SEARCH_FAIL_STATUS="$st"
  check "S12 $st: skipped-unreadable row" [ "$(rows skipped-unreadable)" = 1 ]
  check "S12 $st: no per-suite create" [ "$(grep -c $'^create\tNightly: tests/r-test.sh' "$D/sink.events")" = 0 ]
  check "S12 $st: no comment" [ "$(ev comment)" = 0 ]
  RB=$(grep -l -F "$RMARK" "$D/bodies"/*.md 2>/dev/null | head -1)
  { [ -n "$RB" ] && grep -q 'tests/r-test.sh' "$RB"; } && ok "S12 $st: the suite is named on the run-level ticket" || bad "S12 $st: $(dump)"
done

# ── S13 no network ──────────────────────────────────────────────────────────
newcase s13; red tests/a-test.sh
nt NT_REPO=example-org/cromford
{ [ "$RC" = 0 ] && grep -qE $'\tapi -i -X POST repos/example-org/cromford/issues --input ' "$D/sink"; } \
  && ok "S13 a fleet slug files through the seam" || bad "S13 fleet slug: $(dump)"
check "S13 no curl call in any case" [ ! -s "$T/curl.log" ]

echo "nightly-ticket-seam.bh-11535: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
